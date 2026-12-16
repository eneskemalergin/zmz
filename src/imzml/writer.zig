//! Writes an imzML pair: the document through the mzML writer, and the arrays into the binary
//! file, each array's place written into the document as it goes.
//!
//! The document goes to a positional file writer, as `mzml.Writer.initFile` takes, because the
//! binary file's checksum is known only at the end and belongs near the document's start: it is
//! written as a placeholder and patched by `finish`. The binary file goes to any writer, forward
//! only. Both sinks are borrowed until deinit and are the caller's to flush and close, after
//! `finish` too. Arguments are borrowed only until each call returns.
//!
//! The caller's nodes are written as given, except for what makes them a pair: the UUID, the
//! storage mode, and the checksum in `fileContent`; an entry for the imaging vocabulary in
//! `cvList` when it has none; a spectrum's position when one is passed; and each array's place,
//! with the mzML lengths set to zero and the `binary` element empty. A term that is already in
//! effect through a parameter group is left there, so a pair read and written keeps its groups.
//!
//! This writer's own checks of a call run before the call's first byte goes to either file, so a
//! call it refuses leaves both files and the writer as they were, and `diagnostic()` reports it
//! until the next call. A failure of the mzML writer or of an output stops the writer: later
//! calls return `FailedState`, `diagnostic()` keeps the failure, and the pair is not complete.
//! A call made while another runs, from the binary file's writer or the allocator, returns
//! `InvalidState` and changes nothing, `diagnostic()` included.

const std = @import("std");
const cv = @import("../cv/source.zig");
const arrays = @import("../binary/arrays.zig");
const encoding = @import("../binary/encoding.zig");
const model = @import("../mzml/model.zig");
const MzmlWriter = @import("../mzml/writer.zig");
const Sha1 = @import("../binary/sha1.zig").Sha1;
const Diagnostic = @import("diagnostic.zig");
const External = @import("external.zig");
const Ibd = @import("ibd.zig");
const parameters = @import("parameters.zig");
const Terms = parameters.Terms;
const Uuid = @import("uuid.zig").Uuid;

const Writer = @This();

pub const Options = struct {
    /// What the document declares. In `continuous` the first spectrum's m/z array is written once
    /// and every later spectrum must pass the same values, which get the same place.
    mode: parameters.Mode = .processed,
    /// The checksum written for the binary file: SHA-1 or MD5, the two kinds imzML 1.1 names
    /// (`sha256` is `InvalidOptions`).
    checksum: Ibd.ChecksumKind = .sha1,
    /// The pair's UUID; null draws a random one (version 4) from the document writer's `std.Io`.
    uuid: ?Uuid = null,
    limits: MzmlWriter.Limits = .{},
};

pub const Error = MzmlWriter.Error || External.Error || std.Io.Writer.Error || std.mem.Allocator.Error ||
    error{ TypeMismatch, ConflictingParameter, RepeatedArray, LengthOverflow };

/// The `cv` entry added to a `cvList` that declares no imaging vocabulary.
const VOCABULARY = [_]model.Attribute{
    .{ .name = "id", .value = "IMS" },
    .{ .name = "fullName", .value = "Mass Spectrometry Imaging Ontology" },
    .{ .name = "version", .value = "1.1.0" },
    .{ .name = "URI", .value = "https://raw.githubusercontent.com/imzML/imzML/master/imagingMS.obo" },
};

allocator: std.mem.Allocator,
inner: MzmlWriter,
binary: *std.Io.Writer,
options: Options,
id: Uuid,
// Edited copies of the caller's nodes, for one call.
scratch: std.heap.ArenaAllocator,
hasher: Hasher,
// Bytes written to the binary file so far, which is where the next array starts.
written: u64 = 0,
// In continuous mode, the first spectrum's m/z array: its place and its bytes, to compare with.
shared: ?External = null,
shared_bytes: std.ArrayList(u8) = .empty,
spectra: usize = 0,
phase: enum { initial, header, spectra, done } = .initial,
// The failure that stopped the writer, and the last call this writer refused itself.
failure: ?Diagnostic = null,
refusal: ?Diagnostic = null,
/// Set while a public call runs, so that a call made from the caller's code it runs is refused.
active: bool = false,

const Hasher = union(enum) {
    md5: std.crypto.hash.Md5,
    sha1: Sha1,

    fn update(self: *Hasher, bytes: []const u8) void {
        switch (self.*) {
            inline else => |*state| state.update(bytes),
        }
    }

    // The digest as lower-case hexadecimal digits.
    fn finalText(self: *Hasher, text: *[40]u8) []const u8 {
        switch (self.*) {
            .md5 => |*state| {
                var digest: [16]u8 = undefined;
                state.final(&digest);
                text[0..32].* = std.fmt.bytesToHex(digest, .lower);
                return text[0..32];
            },
            .sha1 => |*state| {
                text.* = std.fmt.bytesToHex(state.finalResult(), .lower);
                return text;
            },
        }
    }
};

/// Takes the document's file writer, at offset zero of an empty file, and the binary file's
/// writer. Nothing is written until `writeHeader`. Call deinit even after a failure.
pub fn init(allocator: std.mem.Allocator, document: *std.Io.File.Writer, binary: *std.Io.Writer, options: Options) (std.mem.Allocator.Error || error{InvalidOptions})!Writer {
    if (options.checksum == .sha256) return error.InvalidOptions;
    const id = options.uuid orelse random: {
        var bytes: [16]u8 = undefined;
        document.io.random(&bytes);
        // Version 4, variant 1 of RFC 4122.
        bytes[6] = (bytes[6] & 0x0f) | 0x40;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;
        break :random Uuid{ .bytes = bytes };
    };
    return .{
        .allocator = allocator,
        .inner = try MzmlWriter.initFile(allocator, document, options.limits, null),
        .binary = binary,
        .options = options,
        .id = id,
        .scratch = .init(allocator),
        .hasher = if (options.checksum == .md5) .{ .md5 = .init(.{}) } else .{ .sha1 = .{} },
    };
}

/// Neither finishes nor flushes either output.
pub fn deinit(self: *Writer) void {
    self.inner.deinit();
    self.scratch.deinit();
    self.shared_bytes.deinit(self.allocator);
    self.* = undefined;
}

/// The pair's UUID: the one given, or the one drawn.
pub fn uuid(self: *const Writer) Uuid {
    return self.id;
}

/// Returns the failure that stopped the writer, or else the report of the last call it refused;
/// a call that succeeds clears a refusal.
pub fn diagnostic(self: *const Writer) ?Diagnostic {
    return self.failure orelse self.refusal;
}

/// Writes the UUID to the binary file and the header to the document, with the pair's three
/// terms in `fileContent` in place of any the header carries. The header must have a `cvList`
/// and a `fileDescription` with its `fileContent`, as mzML requires (`InvalidStructure`); one of
/// the three terms reaching `fileContent` through a parameter group is `ConflictingParameter`,
/// since the group cannot be changed from here.
pub fn writeHeader(self: *Writer, header: model.Header) Error!void {
    try self.enter();
    defer self.active = false;
    if (self.failure != null) return error.FailedState;
    self.refusal = null;
    errdefer |err| self.refuse(err, .write_header, null);
    if (self.phase != .initial) return error.InvalidState;
    defer _ = self.scratch.reset(.retain_capacity);
    const arena = self.scratch.allocator();

    var placeholder: [40]u8 = @splat('0');
    const digits = placeholder[0 .. 2 * self.options.checksum.size()];
    const checksum_term = if (self.options.checksum == .md5) Terms.IBD_MD5 else Terms.IBD_SHA1;
    const id_text = self.id.text();
    const pair = [_]cv.Entry{
        term(Terms.UUID, "universally unique identifier", &id_text),
        if (self.options.mode == .continuous) term(Terms.CONTINUOUS, "continuous", null) else term(Terms.PROCESSED, "processed", null),
        term(checksum_term, if (self.options.checksum == .md5) "ibd MD5" else "ibd SHA-1", digits),
    };
    var edited = header;
    var description_seen = false;
    var list_seen = false;
    const children = try arena.dupe(model.Node, header.document.children);
    for (children) |*child| switch (child.kind) {
        .file_description => {
            const nodes = try arena.dupe(model.Node, child.children);
            for (nodes) |*node| {
                if (node.kind != .file_content or description_seen) continue;
                description_seen = true;
                node.* = try replaceParams(arena, node.*, header.groups, &.{
                    Terms.UUID, Terms.CONTINUOUS, Terms.PROCESSED, Terms.IBD_MD5, Terms.IBD_SHA1, Terms.IBD_SHA256,
                }, &pair);
            }
            child.children = nodes;
        },
        .cv_list => {
            if (list_seen) continue;
            list_seen = true;
            child.* = try withVocabulary(arena, child.*);
        },
        else => {},
    };
    if (!description_seen or !list_seen) return error.InvalidStructure;
    edited.document.children = children;

    self.inner.value_mark = .{ .accession = checksum_term.raw };
    // The mzML writer checks the header before it writes; the UUID follows a header it accepted.
    self.inner.writeHeader(edited) catch |err| return try self.failDocument(err, .write_header);
    self.append(&self.id.bytes) catch |err| return try self.fail(err, .write_header, .binary);
    self.phase = .header;
}

/// Opens the spectrum list. A null count is filled in by `finish`.
pub fn beginSpectra(self: *Writer, count: ?usize, processing_ref: []const u8) Error!void {
    try self.enter();
    defer self.active = false;
    if (self.failure != null) return error.FailedState;
    self.refusal = null;
    errdefer |err| self.refuse(err, .write_header, null);
    if (self.phase != .header) return error.InvalidState;
    self.inner.beginList(.spectrum_list, count, processing_ref) catch |err| return try self.failDocument(err, .write_header);
    self.phase = .spectra;
}

/// Writes one spectrum: its node to the document and its arrays to the binary file.
///
/// `node` is a `spectrum` whose `binaryDataArrayList` has one `binaryDataArray` for each slice
/// of `values`, in order (`CountMismatch` otherwise); `groups` are the header's, through which
/// each array's terms are judged. An array's type term must be absent, in which case it is
/// added, or name the slice's type (`TypeMismatch`; the two narrow integer types of the imaging
/// vocabulary are not written); its compression term must be absent or say none
/// (`UnsupportedEncoding`). A second array with the m/z or the intensity role is
/// `RepeatedArray`, since a pixel is read by one of each. Each array is written little-endian and
/// uncompressed where the file ends, and gets its offset, array length, and encoded length.
///
/// The spectrum's `index` is set to its ordinal in this document and its `defaultArrayLength` to
/// zero.
///
/// A non-null `position` replaces the position terms on the spectrum's first scan, or adds a
/// scan list with one scan to a spectrum that has none. A null one leaves the scans as given.
/// Positions are written as passed: readers count from 1.
pub fn writeSpectrum(
    self: *Writer,
    node: model.Node,
    groups: []const cv.Group,
    position: ?parameters.Position,
    values: []const arrays.Values,
) Error!void {
    try self.enter();
    defer self.active = false;
    if (self.failure != null) return error.FailedState;
    self.refusal = null;
    var failing_array: ?usize = null;
    errdefer |err| self.refuse(err, .write_record, failing_array);
    if (self.phase != .spectra) return error.InvalidState;
    defer _ = self.scratch.reset(.retain_capacity);
    const arena = self.scratch.allocator();
    if (node.kind != .spectrum) return error.InvalidStructure;

    var edited = node;
    edited.attributes = try withAttribute(arena, node.attributes, "defaultArrayLength", "0", null);
    // The spectrum's place in this document, whatever place it had in another.
    edited.attributes = try withAttribute(arena, edited.attributes, "index", try std.fmt.allocPrint(arena, "{d}", .{self.spectra}), null);
    const children = try arena.dupe(model.Node, node.children);
    edited.children = children;
    var list: ?*model.Node = null;
    var scans: ?*model.Node = null;
    for (children) |*child| switch (child.kind) {
        .binary_data_array_list => if (list == null) {
            list = child;
        },
        .scan_list => if (scans == null) {
            scans = child;
        },
        else => {},
    };
    const array_nodes: []const model.Node = if (list) |found| found.children else &.{};
    if (array_nodes.len != values.len) return error.CountMismatch;

    if (position) |place| {
        var terms: [3]cv.Entry = undefined;
        var term_count: usize = 0;
        inline for (.{ place.x, place.y, place.z }, .{ Terms.POSITION_X, Terms.POSITION_Y, Terms.POSITION_Z }, .{ "position x", "position y", "position z" }) |coordinate, accession, name| {
            if (@as(?u32, coordinate)) |value| {
                terms[term_count] = term(accession, name, try std.fmt.allocPrint(arena, "{d}", .{value}));
                term_count += 1;
            }
        }
        const written_terms = terms[0..term_count];
        const removed = [_]cv.Accession{ Terms.POSITION_X, Terms.POSITION_Y, Terms.POSITION_Z };
        if (scans) |scan_list| {
            const scan_nodes = try arena.dupe(model.Node, scan_list.children);
            const first = for (scan_nodes) |*scan| {
                if (scan.kind == .scan) break scan;
            } else return error.InvalidStructure;
            first.* = try replaceParams(arena, first.*, groups, &removed, written_terms);
            scan_list.children = scan_nodes;
        } else {
            // A scan list comes before the lists that may follow it in a spectrum.
            if (node.content != null) return error.InvalidStructure;
            const scan_list: model.Node = .{
                .kind = .scan_list,
                .attributes = try arena.dupe(model.Attribute, &.{.{ .name = "count", .value = "1" }}),
                .children = try arena.dupe(model.Node, &.{.{ .kind = .scan, .params = try arena.dupe(cv.Entry, written_terms) }}),
            };
            const at = for (children, 0..) |child, i| switch (child.kind) {
                .precursor_list, .product_list, .binary_data_array_list => break i,
                else => {},
            } else children.len;
            const grown = try arena.alloc(model.Node, children.len + 1);
            @memcpy(grown[0..at], children[0..at]);
            grown[at] = scan_list;
            @memcpy(grown[at + 1 ..], children[at..]);
            edited.children = grown;
            // The array list moved with its siblings.
            if (list != null) list = for (grown) |*child| {
                if (child.kind == .binary_data_array_list) break child;
            } else unreachable;
        }
    }

    // Each array's place, before anything is written.
    var offset = self.written;
    var share: ?struct { index: usize, place: External } = null;
    // Whether each array's bytes go to the file: all but a continuous pair's repeated m/z array.
    const stored = try arena.alloc(bool, values.len);
    if (list) |found| {
        const placed = try arena.dupe(model.Node, found.children);
        // A pixel is read by one m/z and one intensity array: the index refuses a second.
        var roles: [2]bool = .{ false, false };
        for (placed, values, stored, 0..) |*array, slice, *goes, index| {
            failing_array = index;
            goes.* = true;
            const bytes = bytesOf(slice);
            const primitive: model.Primitive = std.meta.activeTag(slice);
            const declared = try External.declared(array.*, groups);
            if (declared.failure) |err| return @as(Error!void, err);
            if (declared.role == .mz or declared.role == .intensity) {
                const role = &roles[@intFromBool(declared.role == .intensity)];
                if (role.*) return error.RepeatedArray;
                role.* = true;
            }
            if (declared.storage) |storage| {
                if (storage.size() < 4 or storage.primitive() != primitive) return error.TypeMismatch;
            }
            if (declared.compression) |compression| if (compression != .none) return error.UnsupportedEncoding;

            var place: External = .{
                .offset = offset,
                .count = bytes.len / primitive.size(),
                .encoded_length = bytes.len,
                .storage = storageOf(primitive),
                .compression = .none,
                .role = declared.role,
            };
            if (self.options.mode == .continuous and declared.role == .mz) {
                if (self.shared) |first| {
                    // The mode promises one m/z array for every spectrum.
                    if (first.storage != place.storage or !std.mem.eql(u8, self.shared_bytes.items, bytes)) return error.InvalidOptions;
                    place = first;
                    goes.* = false;
                } else {
                    share = .{ .index = index, .place = place };
                }
            }
            if (goes.*) offset = std.math.add(u64, offset, bytes.len) catch return error.LengthOverflow;

            var texts: [3][]const u8 = undefined;
            for ([_]u64{ place.offset, place.count, place.encoded_length.? }, &texts) |number, *text| {
                text.* = try std.fmt.allocPrint(arena, "{d}", .{number});
            }
            var added: [6]cv.Entry = undefined;
            var count: usize = 0;
            if (declared.storage == null) {
                const type_term = encoding.primitiveTerm(primitive);
                added[count] = .{ .cv = .{ .cv_ref = "MS", .accession = .{ .raw = type_term.accession }, .name = type_term.name } };
                count += 1;
            }
            if (declared.compression == null) {
                const none = encoding.codecTerm(.none);
                added[count] = .{ .cv = .{ .cv_ref = "MS", .accession = .{ .raw = none.accession }, .name = none.name } };
                count += 1;
            }
            // External data that says true is kept wherever it is; any other value is replaced on
            // the array, or refused when it comes through a group.
            const stated = if (declared.external_data) |param| cv.parseBoolean(param.value) catch false else false;
            if (!stated) {
                added[count] = term(Terms.EXTERNAL_DATA, "external data", "true");
                count += 1;
            }
            added[count..][0..3].* = .{
                term(Terms.EXTERNAL_OFFSET, "external offset", texts[0]),
                term(Terms.EXTERNAL_ARRAY_LENGTH, "external array length", texts[1]),
                term(Terms.EXTERNAL_ENCODED_LENGTH, "external encoded length", texts[2]),
            };
            count += 3;
            const replaced = [_]cv.Accession{ Terms.EXTERNAL_OFFSET, Terms.EXTERNAL_ARRAY_LENGTH, Terms.EXTERNAL_ENCODED_LENGTH, Terms.EXTERNAL_DATA };
            var result = try replaceParams(arena, array.*, groups, replaced[0..if (stated) 3 else 4], added[0..count]);
            result.attributes = try withAttribute(arena, result.attributes, "encodedLength", "0", "arrayLength");
            // One empty binary element, whatever text the node carried.
            const kept = try arena.alloc(model.Node, result.children.len + 1);
            var kept_count: usize = 0;
            var emptied = false;
            for (result.children) |child| {
                if (child.kind == .binary) {
                    if (emptied) continue;
                    emptied = true;
                    kept[kept_count] = .{ .kind = .binary, .text = "" };
                } else kept[kept_count] = child;
                kept_count += 1;
            }
            if (!emptied) {
                if (result.content != null) return error.InvalidStructure;
                kept[kept_count] = .{ .kind = .binary, .text = "" };
                kept_count += 1;
            }
            result.children = kept[0..kept_count];
            array.* = result;
        }
        found.children = placed;
    }
    failing_array = null;
    // Kept before anything is written, so that running out of memory here refuses the call.
    if (share) |found| {
        self.shared_bytes.clearRetainingCapacity();
        try self.shared_bytes.appendSlice(self.allocator, bytesOf(values[found.index]));
    }

    self.inner.writeRecord(edited) catch |err| return try self.failDocument(err, .write_record);
    for (values, stored) |slice, goes| {
        if (goes) self.append(bytesOf(slice)) catch |err| return try self.fail(err, .write_record, .binary);
    }
    if (share) |found| self.shared = found.place;
    self.spectra += 1;
}

/// Closes the spectrum list and the document, and writes the binary file's checksum over its
/// placeholder. The caller then flushes both sinks. Can succeed only once.
pub fn finish(self: *Writer) Error!void {
    try self.enter();
    defer self.active = false;
    if (self.failure != null) return error.FailedState;
    self.refusal = null;
    errdefer |err| self.refuse(err, .finish, null);
    if (self.phase != .header and self.phase != .spectra) return error.InvalidState;
    if (self.phase == .spectra) self.inner.endList() catch |err| return try self.failDocument(err, .finish);
    var text: [40]u8 = undefined;
    self.inner.patchMarked(self.hasher.finalText(&text)) catch |err| return try self.failDocument(err, .finish);
    self.inner.finish() catch |err| return try self.failDocument(err, .finish);
    self.phase = .done;
}

fn enter(self: *Writer) error{InvalidState}!void {
    if (self.active) return error.InvalidState;
    self.active = true;
}

fn append(self: *Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try self.binary.writeAll(bytes);
    self.hasher.update(bytes);
    self.written += bytes.len;
}

fn bytesOf(values: arrays.Values) []const u8 {
    return switch (values) {
        inline else => |slice| std.mem.sliceAsBytes(slice),
    };
}

fn storageOf(primitive: model.Primitive) External.Storage {
    return switch (primitive) {
        .float32 => .float32,
        .float64 => .float64,
        .int32 => .int32,
        .int64 => .int64,
    };
}

fn term(accession: cv.Accession, name: []const u8, value: ?[]const u8) cv.Entry {
    return .{ .cv = .{ .cv_ref = "IMS", .accession = accession, .name = name, .value = value } };
}

// A copy of `node` without its own parameters of the `removed` accessions and with `added` after
// the rest. A removed term that still reaches the node through a group is `ConflictingParameter`.
fn replaceParams(
    arena: std.mem.Allocator,
    node: model.Node,
    groups: []const cv.Group,
    removed: []const cv.Accession,
    added: []const cv.Entry,
) (std.mem.Allocator.Error || cv.ExpansionError || error{ ConflictingParameter, InvalidStructure })!model.Node {
    const params = try arena.alloc(cv.Entry, node.params.len + added.len);
    var kept: usize = 0;
    var result = node;
    if (node.content) |content| {
        // The node orders its parameters among its children in runs; each run keeps what is left
        // of it, and the added parameters are a run of their own at the end.
        const runs = try arena.alloc(model.Content.Item, content.items.len + 1);
        var run_count: usize = 0;
        var source: usize = 0;
        for (content.items) |item| {
            if (item != .params) {
                runs[run_count] = item;
                run_count += 1;
                continue;
            }
            if (item.params > node.params.len - source) return error.InvalidStructure;
            const before = kept;
            for (node.params[source..][0..item.params]) |entry| {
                if (isOneOf(entry, removed)) continue;
                params[kept] = entry;
                kept += 1;
            }
            source += item.params;
            if (kept != before) {
                runs[run_count] = .{ .params = kept - before };
                run_count += 1;
            }
        }
        if (source != node.params.len) return error.InvalidStructure;
        if (added.len != 0) {
            runs[run_count] = .{ .params = added.len };
            run_count += 1;
        }
        const edited = try arena.create(model.Content);
        edited.* = .{ .items = runs[0..run_count] };
        result.content = edited;
    } else for (node.params) |entry| {
        if (isOneOf(entry, removed)) continue;
        params[kept] = entry;
        kept += 1;
    }
    for (removed) |accession| {
        if (try cv.findOne(params[0..kept], groups, accession) != .missing) return error.ConflictingParameter;
    }
    @memcpy(params[kept..][0..added.len], added);
    result.params = params[0 .. kept + added.len];
    return result;
}

fn isOneOf(entry: cv.Entry, accessions: []const cv.Accession) bool {
    if (entry != .cv) return false;
    const own = entry.cv.accession orelse return false;
    for (accessions) |accession| if (accession.eql(own)) return true;
    return false;
}

// A copy of the attributes with the unqualified `name` set to `value`, and without `dropped`.
fn withAttribute(
    arena: std.mem.Allocator,
    attributes: []const model.Attribute,
    name: []const u8,
    value: []const u8,
    dropped: ?[]const u8,
) std.mem.Allocator.Error![]const model.Attribute {
    const result = try arena.alloc(model.Attribute, attributes.len + 1);
    var count: usize = 0;
    var set = false;
    for (attributes) |attribute| {
        if (attribute.namespace_uri == null) {
            if (dropped) |gone| if (std.mem.eql(u8, attribute.name, gone)) continue;
            if (std.mem.eql(u8, attribute.name, name)) {
                result[count] = .{ .name = name, .value = value };
                count += 1;
                set = true;
                continue;
            }
        }
        result[count] = attribute;
        count += 1;
    }
    if (!set) {
        result[count] = .{ .name = name, .value = value };
        count += 1;
    }
    return result[0..count];
}

// A copy of a `cvList` that declares the imaging vocabulary as `IMS`, with its count kept right.
fn withVocabulary(arena: std.mem.Allocator, list: model.Node) (std.mem.Allocator.Error || error{InvalidStructure})!model.Node {
    for (list.children) |child| {
        if (child.kind == .cv) if (child.attribute("id")) |id| {
            if (std.mem.eql(u8, cv.idKey(id), "IMS")) return list;
        };
    }
    // Entries ordered among other XML would need their runs rewritten; no writer produces that.
    if (list.content != null) return error.InvalidStructure;
    var result = list;
    const children = try arena.alloc(model.Node, list.children.len + 1);
    @memcpy(children[0..list.children.len], list.children);
    children[list.children.len] = .{ .kind = .cv, .attributes = &VOCABULARY };
    result.children = children;
    var buffer: [20]u8 = undefined;
    const count = try arena.dupe(u8, buffer[0..std.fmt.printInt(&buffer, children.len, 10, .lower, .{})]);
    result.attributes = try withAttribute(arena, list.attributes, "count", count, null);
    return result;
}

// An output failure: the writer stops.
fn fail(self: *Writer, err: Error, operation: Diagnostic.Operation, file: Diagnostic.File) Error!noreturn {
    if (self.failure == null) {
        self.failure = Diagnostic.init(err, operation, file, .none);
        if (operation == .write_record) self.failure.?.record = .of(.spectrum, self.spectra);
    }
    return err;
}

// A failure of the mzML writer, which stops it whatever the cause, and so stops this writer.
fn failDocument(self: *Writer, err: MzmlWriter.Error, operation: Diagnostic.Operation) Error!noreturn {
    if (self.failure == null) {
        self.failure = if (self.inner.diagnostic()) |report| Diagnostic.ofDocument(report, operation) else Diagnostic.init(err, operation, .document, .none);
        if (operation == .write_record) self.failure.?.record = .of(.spectrum, self.spectra);
    }
    return err;
}

// The report of a call this writer refused before writing anything; a failure that stopped the
// writer is kept in its place.
fn refuse(self: *Writer, err: anyerror, operation: Diagnostic.Operation, array: ?usize) void {
    if (self.failure != null) return;
    self.refusal = Diagnostic.init(err, operation, .document, .none);
    if (operation == .write_record) self.refusal.?.record = .of(.spectrum, self.spectra);
    self.refusal.?.array_position = array;
}
