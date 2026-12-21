//! Writes an imzML pair: the document through the mzML writer, and the arrays into the binary file,
//! with each array's place written into the document. The document needs a positional file writer,
//! since the checksum of the binary file belongs near its start and is known only at the end.
//!
//! The caller's nodes are written as given, except for what makes them a pair: the UUID, the mode,
//! the checksum, the vocabulary's declaration, positions, and places. Both sinks are borrowed until
//! `deinit`, and the caller flushes and closes them.
//!
//! A call that this writer refuses writes nothing, and the writer goes on; a failure of the mzML
//! writer or of an output stops it. A call made while another runs returns `InvalidState` and
//! changes nothing.

const std = @import("std");
const cv = @import("../cv/source.zig");
const formatInteger = @import("../number.zig").formatInteger;
const arrays = @import("../binary/arrays.zig");
const encoding = @import("../binary/encoding.zig");
const model = @import("../mzml/model.zig");
const MzmlWriter = @import("../mzml/writer.zig");
const Diagnostic = @import("diagnostic.zig");
const External = @import("external.zig");
const Ibd = @import("ibd.zig");
const parameters = @import("parameters.zig");
const Terms = parameters.Terms;
const Uuid = @import("uuid.zig").Uuid;

const Writer = @This();

pub const Options = struct {
    mode: parameters.Mode = .processed,
    checksum: Ibd.ChecksumKind = .sha1,
    uuid: ?Uuid = null,
    limits: MzmlWriter.Limits = .{},
};

pub const Error = MzmlWriter.Error || External.Error || std.Io.Writer.Error || std.mem.Allocator.Error ||
    error{ TypeMismatch, ConflictingParameter, RepeatedArray, LengthOverflow };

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
scratch: std.heap.ArenaAllocator,
hasher: Ibd.Hasher,
written: u64 = 0,
shared: ?External = null,
shared_bytes: std.ArrayList(u8) = .empty,
spectra: usize = 0,
phase: enum { initial, header, spectra, done } = .initial,
failure: ?Diagnostic = null,
refusal: ?Diagnostic = null,
active: bool = false,

pub fn init(
    allocator: std.mem.Allocator,
    document: *std.Io.File.Writer,
    binary: *std.Io.Writer,
    options: Options,
) (std.mem.Allocator.Error || error{InvalidOptions})!Writer {
    if (options.checksum == .sha256) return error.InvalidOptions;
    const id = options.uuid orelse random: {
        var bytes: [16]u8 = undefined;
        document.io.random(&bytes);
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
        .hasher = .init(options.checksum),
    };
}

pub fn deinit(self: *Writer) void {
    self.inner.deinit();
    self.scratch.deinit();
    self.shared_bytes.deinit(self.allocator);
    self.* = undefined;
}

pub fn uuid(self: *const Writer) Uuid {
    return self.id;
}

pub fn diagnostic(self: *const Writer) ?Diagnostic {
    return self.failure orelse self.refusal;
}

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
    self.inner.writeHeader(edited) catch |err| return try self.failDocument(err, .write_header);
    self.append(&self.id.bytes) catch |err| return try self.fail(err, .write_header, .binary);
    self.phase = .header;
}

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
    edited.attributes = try withAttribute(arena, edited.attributes, "index", try std.fmt.allocPrint(arena, "{d}", .{self.spectra}), null);
    const given: []const model.Node = if (node.child(.binary_data_array_list)) |list| list.children else &.{};
    if (given.len != values.len) return error.CountMismatch;
    const children = if (position) |place|
        try withPosition(arena, node, groups, place)
    else
        try arena.dupe(model.Node, node.children);
    edited.children = children;

    var places: Places = .{ .next = self.written };
    const stored = try arena.alloc(bool, values.len);
    for (children) |*list| {
        if (list.kind != .binary_data_array_list) continue;
        const placed = try arena.dupe(model.Node, list.children);
        for (placed, values, stored, 0..) |*array, slice, *goes, index| {
            failing_array = index;
            goes.* = try self.placeArray(arena, array, groups, slice, index, &places);
        }
        list.children = placed;
        break;
    }
    failing_array = null;
    if (places.shared) |found| {
        self.shared_bytes.clearRetainingCapacity();
        try self.shared_bytes.appendSlice(self.allocator, bytesOf(values[found.index]));
    }

    self.inner.writeRecord(edited) catch |err| return try self.failDocument(err, .write_record);
    for (values, stored) |slice, goes| {
        if (goes) self.append(bytesOf(slice)) catch |err| return try self.fail(err, .write_record, .binary);
    }
    if (places.shared) |found| self.shared = found.place;
    self.spectra += 1;
}

pub fn finish(self: *Writer) Error!void {
    try self.enter();
    defer self.active = false;
    if (self.failure != null) return error.FailedState;
    self.refusal = null;
    errdefer |err| self.refuse(err, .finish, null);
    if (self.phase != .header and self.phase != .spectra) return error.InvalidState;
    if (self.phase == .spectra) self.inner.endList() catch |err| return try self.failDocument(err, .finish);
    var digest: [32]u8 = undefined;
    var text: [2 * digest.len]u8 = undefined;
    const checksum = std.fmt.bufPrint(&text, "{x}", .{self.hasher.final(&digest)}) catch unreachable;
    self.inner.patchMarked(checksum) catch |err| return try self.failDocument(err, .finish);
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

fn term(accession: cv.Accession, name: []const u8, value: ?[]const u8) cv.Entry {
    return .{ .cv = .{ .cv_ref = "IMS", .accession = accession, .name = name, .value = value } };
}

fn withPosition(arena: std.mem.Allocator, node: model.Node, groups: []const cv.Group, position: parameters.Position) Error![]model.Node {
    const accessions = [_]cv.Accession{ Terms.POSITION_X, Terms.POSITION_Y, Terms.POSITION_Z };
    const names = [_][]const u8{ "position x", "position y", "position z" };
    var terms: [3]cv.Entry = undefined;
    var count: usize = 0;
    for ([_]?u32{ position.x, position.y, position.z }, accessions, names) |coordinate, accession, name| {
        const value = coordinate orelse continue;
        terms[count] = term(accession, name, try std.fmt.allocPrint(arena, "{d}", .{value}));
        count += 1;
    }
    const children = try arena.dupe(model.Node, node.children);
    for (children) |*list| {
        if (list.kind != .scan_list) continue;
        const scans = try arena.dupe(model.Node, list.children);
        list.children = scans;
        for (scans) |*scan| {
            if (scan.kind != .scan) continue;
            scan.* = try replaceParams(arena, scan.*, groups, &accessions, terms[0..count]);
            return children;
        }
        return error.InvalidStructure;
    }
    if (node.content != null) return error.InvalidStructure;
    const at = for (children, 0..) |child, i| switch (child.kind) {
        .precursor_list, .product_list, .binary_data_array_list => break i,
        else => {},
    } else children.len;
    const grown = try arena.alloc(model.Node, children.len + 1);
    @memcpy(grown[0..at], children[0..at]);
    grown[at] = .{
        .kind = .scan_list,
        .attributes = try arena.dupe(model.Attribute, &.{.{ .name = "count", .value = "1" }}),
        .children = try arena.dupe(model.Node, &.{.{ .kind = .scan, .params = try arena.dupe(cv.Entry, terms[0..count]) }}),
    };
    @memcpy(grown[at + 1 ..], children[at..]);
    return grown;
}

const Places = struct {
    next: u64,
    seen: [2]bool = .{ false, false },
    shared: ?struct { index: usize, place: External } = null,
};

fn placeArray(
    self: *const Writer,
    arena: std.mem.Allocator,
    array: *model.Node,
    groups: []const cv.Group,
    values: arrays.Values,
    index: usize,
    places: *Places,
) Error!bool {
    const bytes = bytesOf(values);
    const primitive: model.Primitive = values;
    const declared = try External.declared(array.*, groups);
    if (declared.failure) |err| return err;
    if (declared.role == .mz or declared.role == .intensity) {
        const seen = &places.seen[@intFromBool(declared.role == .intensity)];
        if (seen.*) return error.RepeatedArray;
        seen.* = true;
    }
    if (declared.storage) |storage| {
        if (storage.size() < 4 or storage.primitive() != primitive) return error.TypeMismatch;
    }
    if (declared.compression) |compression| if (compression != .none) return error.UnsupportedEncoding;
    const place: External = .{
        .offset = places.next,
        .count = bytes.len / primitive.size(),
        .encoded_length = bytes.len,
        .storage = External.storageOf(primitive),
        .compression = .none,
        .role = declared.role,
    };
    if (self.options.mode == .continuous and declared.role == .mz) {
        if (self.shared) |first| {
            if (first.storage != place.storage or !std.mem.eql(u8, self.shared_bytes.items, bytes)) return error.InvalidOptions;
            array.* = try withPlace(arena, array.*, groups, &declared, first);
            return false;
        }
        places.shared = .{ .index = index, .place = place };
    }
    places.next = std.math.add(u64, places.next, bytes.len) catch return error.LengthOverflow;
    array.* = try withPlace(arena, array.*, groups, &declared, place);
    return true;
}

fn withPlace(
    arena: std.mem.Allocator,
    array: model.Node,
    groups: []const cv.Group,
    declared: *const External.Declared,
    place: External,
) Error!model.Node {
    var added: [6]cv.Entry = undefined;
    var count: usize = 0;
    if (declared.storage == null) {
        const stored = encoding.primitiveTerm(place.storage.primitive());
        added[count] = .{ .cv = .{ .cv_ref = "MS", .accession = .{ .raw = stored.accession }, .name = stored.name } };
        count += 1;
    }
    if (declared.compression == null) {
        const none = encoding.codecTerm(.none);
        added[count] = .{ .cv = .{ .cv_ref = "MS", .accession = .{ .raw = none.accession }, .name = none.name } };
        count += 1;
    }
    const stated = if (declared.external_data) |param| cv.parseBoolean(param.value) catch false else false;
    if (!stated) {
        added[count] = term(Terms.EXTERNAL_DATA, "external data", "true");
        count += 1;
    }
    added[count..][0..3].* = .{
        term(Terms.EXTERNAL_OFFSET, "external offset", try std.fmt.allocPrint(arena, "{d}", .{place.offset})),
        term(Terms.EXTERNAL_ARRAY_LENGTH, "external array length", try std.fmt.allocPrint(arena, "{d}", .{place.count})),
        term(Terms.EXTERNAL_ENCODED_LENGTH, "external encoded length", try std.fmt.allocPrint(arena, "{d}", .{place.encoded_length.?})),
    };
    count += 3;
    const replaced = [_]cv.Accession{
        Terms.EXTERNAL_OFFSET, Terms.EXTERNAL_ARRAY_LENGTH, Terms.EXTERNAL_ENCODED_LENGTH, Terms.EXTERNAL_DATA,
    };
    var result = try replaceParams(arena, array, groups, replaced[0..if (stated) 3 else 4], added[0..count]);
    result.attributes = try withAttribute(arena, result.attributes, "encodedLength", "0", "arrayLength");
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
    return result;
}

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

fn withVocabulary(arena: std.mem.Allocator, list: model.Node) (std.mem.Allocator.Error || error{InvalidStructure})!model.Node {
    for (list.children) |child| {
        if (child.kind == .cv) if (child.attribute("id")) |id| {
            if (std.mem.eql(u8, cv.idKey(id), "IMS")) return list;
        };
    }
    if (list.content != null) return error.InvalidStructure;
    var result = list;
    const children = try arena.alloc(model.Node, list.children.len + 1);
    @memcpy(children[0..list.children.len], list.children);
    children[list.children.len] = .{ .kind = .cv, .attributes = &VOCABULARY };
    result.children = children;
    var buffer: [20]u8 = undefined;
    const count = try arena.dupe(u8, formatInteger(&buffer, children.len));
    result.attributes = try withAttribute(arena, list.attributes, "count", count, null);
    return result;
}

fn fail(self: *Writer, err: Error, operation: Diagnostic.Operation, file: Diagnostic.File) Error!noreturn {
    if (self.failure == null) {
        self.failure = Diagnostic.init(err, operation, file, .none);
        if (operation == .write_record) self.failure.?.record = .of(.spectrum, self.spectra);
    }
    return err;
}

fn failDocument(self: *Writer, err: MzmlWriter.Error, operation: Diagnostic.Operation) Error!noreturn {
    if (self.failure == null) {
        self.failure = if (self.inner.diagnostic()) |report|
            Diagnostic.ofDocument(report, operation)
        else
            Diagnostic.init(err, operation, .document, .none);
        if (operation == .write_record) self.failure.?.record = .of(.spectrum, self.spectra);
    }
    return err;
}

fn refuse(self: *Writer, err: anyerror, operation: Diagnostic.Operation, array: ?usize) void {
    if (self.failure != null) return;
    self.refusal = Diagnostic.init(err, operation, .document, .none);
    if (operation == .write_record) self.refusal.?.record = .of(.spectrum, self.spectra);
    self.refusal.?.array_position = array;
}
