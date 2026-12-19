//! Finds the spectra of an imzML pair by pixel and reads their arrays from the binary file alone.
//!
//! `build` reads the document once and keeps, for every spectrum, its position and the places of
//! its m/z array and its intensity array: 51 bytes a spectrum. A lookup is a binary search, and a
//! read is one positional read for each array. Arrays of other roles, chromatograms, and arrays
//! kept in the document as Base64 text are not in the index; `record` returns a spectrum's
//! metadata, from which they can be read.
//!
//! The index borrows both sources until deinit. Do not copy it, and do not use one index from
//! two threads at once: reads share its report and the binary file's. A read or `record` made
//! while another runs, from the caller's allocator, returns `InvalidState` and changes nothing,
//! the report included.

const std = @import("std");
const cv = @import("../cv/source.zig");
const seekable = @import("../input.zig");
const model = @import("../mzml/model.zig");
const owned = @import("../mzml/owned.zig");
const StreamReader = @import("../mzml/stream_reader.zig").StreamReader;
const MzmlIndex = @import("../mzml/indexed_reader.zig");
const MzmlDiagnostic = @import("../mzml/diagnostic.zig");
const DecodedArrays = @import("../mzml/decoded_arrays.zig");
const Diagnostic = @import("diagnostic.zig");
const External = @import("external.zig");
const Ibd = @import("ibd.zig");
const parameters = @import("parameters.zig");
const Position = parameters.Position;

const IndexedReader = @This();

/// Immutable bytes or a regular-file handle.
pub const Source = seekable.Source;

pub const Options = struct {
    /// Whether the document's UUID must equal the binary file's first 16 bytes, as the forward
    /// reader checks it.
    uuid: enum { check, ignore } = .check,
    /// The most spectra the index holds.
    records: usize = 4_000_000,
    /// Bounds the index's rows, 51 bytes a spectrum.
    index_bytes: usize = 256 * 1024 * 1024,
    /// The document's limits. `payload` and `array_selector` are not used: every array's terms
    /// are read.
    reader: StreamReader.Options = .{},
};

/// The array of a spectrum that the index holds a place for.
pub const Role = enum { mz, intensity };

/// The smallest and largest coordinates among the spectra that have a position; `z` is null when
/// none of them has one.
pub const Bounds = struct { x: [2]u32, y: [2]u32, z: ?[2]u32 };

pub const Error = StreamReader.Error || MzmlIndex.Error || Ibd.ReadError || External.Error || owned.Error ||
    error{ PairMismatch, RepeatedArray };

/// Bytes charged to `index_bytes` for one spectrum: its row and its place in the search order.
pub const ROW_BYTES = 51;

// One spectrum. Each array's place is three columns and a byte that packs its storage and
// compression, so a row has no padding.
const Row = struct {
    x: u32,
    y: u32,
    z: u32,
    flags: Flags,
    mz_offset: u64,
    mz_count: u32,
    mz_encoded: u32,
    mz_kind: Kind,
    intensity_offset: u64,
    intensity_count: u32,
    intensity_encoded: u32,
    intensity_kind: Kind,
};

const Flags = packed struct(u8) { position: bool = false, z: bool = false, mz: bool = false, intensity: bool = false, _: u4 = 0 };

const Kind = packed struct(u8) {
    storage: External.Storage = .float32,
    zlib: bool = false,
    has_encoded: bool = false,
    _: u3 = 0,
};

allocator: std.mem.Allocator,
document: Source,
document_stamp: ?std.Io.File.Stat,
options: Options,
binary: Ibd,
rows: std.MultiArrayList(Row) = .empty,
// The spectra that have a position, sorted by x, y, z (none first), and document order.
order: []u32 = &.{},
extent: ?Bounds = null,
metadata: ?owned.Header = null,
// The mzML index of the document, built by the first `record` call.
records: ?MzmlIndex = null,
failure: ?Diagnostic = null,
/// Set while a read or `record` runs, so that one made from the allocator it calls is refused.
active: bool = false,

/// Reads the document once and opens the binary file. A spectrum whose position cannot be read,
/// whose array terms cannot be read, or that has two m/z or two intensity arrays
/// (`RepeatedArray`) fails the build: a pixel missing from the index would be a wrong answer.
/// Places are not checked against the binary file here; each read checks its own.
pub fn build(allocator: std.mem.Allocator, document: Source, binary: Source, options: Options) Error!IndexedReader {
    var failure: ?Diagnostic = null;
    return buildWithDiagnostic(allocator, document, binary, options, &failure);
}

/// Like `build`, filling `failure` with the report when it fails.
pub fn buildWithDiagnostic(
    allocator: std.mem.Allocator,
    document: Source,
    binary: Source,
    options: Options,
    failure: *?Diagnostic,
) Error!IndexedReader {
    failure.* = null;
    errdefer |err| if (failure.* == null) {
        failure.* = Diagnostic.init(err, .build_index, .document, .none);
    };
    // A row's ordinal and its place in the search order are 32 bits.
    if (options.records > std.math.maxInt(u32)) return error.InvalidOptions;
    const stamp = try seekable.documentStamp(document);
    var opened = Ibd.open(binary) catch |err| {
        failure.* = Diagnostic.init(err, .open, .binary, .none);
        return @as(Error!IndexedReader, err);
    };
    var self: IndexedReader = .{
        .allocator = allocator,
        .document = document,
        .document_stamp = stamp,
        .options = options,
        .binary = undefined,
    };
    errdefer self.deinit();

    const buffer: []u8 = if (document == .file) try allocator.alloc(u8, BUFFER_BYTES) else &.{};
    defer allocator.free(buffer);
    var fixed = std.Io.Reader.fixed(if (document == .bytes) document.bytes else &.{});
    var file_reader: std.Io.File.Reader = undefined;
    const input = switch (document) {
        .bytes => &fixed,
        .file => |file| input: {
            file_reader = file.handle.reader(file.io, buffer);
            file_reader.mode = .positional_simple;
            break :input &file_reader.interface;
        },
    };
    var reader_options = options.reader;
    reader_options.payload = .retain;
    reader_options.array_selector = null;
    var reader = try StreamReader.init(allocator, input, reader_options);
    defer reader.deinit();
    const source_header = reader.readHeader() catch |err| {
        if (reader.diagnostic()) |report| failure.* = Diagnostic.ofDocument(report, .build_index);
        return @as(Error!IndexedReader, err);
    };
    if (options.uuid == .check) {
        if (try parameters.uuid(source_header)) |declared| {
            opened.expect(declared) catch |err| {
                failure.* = opened.diagnostic();
                return @as(Error!IndexedReader, err);
            };
        } else {
            failure.* = Diagnostic.init(error.PairMismatch, .open, .document, .{ .pair = .{ .declared = null, .found = opened.uuid() } });
            return error.PairMismatch;
        }
    }
    self.binary = opened;

    var positioned: usize = 0;
    // Where the first spectrum starts.
    var first: u64 = 0;
    while (reader.nextRecord() catch |err| {
        if (reader.diagnostic()) |report| failure.* = Diagnostic.ofDocument(report, .build_index);
        return @as(Error!IndexedReader, err);
    }) |spectrum| {
        if (spectrum.node.kind != .spectrum) continue;
        errdefer |err| {
            if (failure.* == null) failure.* = Diagnostic.init(err, .build_index, .document, .none);
            failure.*.?.record = .of(.spectrum, self.rows.len);
        }
        if (self.rows.len == options.records) return try limit(failure, .records, options.records, null);
        const needed = std.math.mul(usize, self.rows.len + 1, ROW_BYTES) catch return error.LimitExceeded;
        if (needed > options.index_bytes) return try limit(failure, .index_bytes, options.index_bytes, needed);
        const row = try rowOf(spectrum, source_header.groups, failure);
        positioned += @intFromBool(row.flags.position);
        if (self.rows.len == 0) first = spectrum.node.start_offset;
        if (self.rows.len == self.rows.capacity) {
            const declared = if (source_header.spectrum_list) |list| list.declared_count else null;
            const end = spectrum.node.end_offset;
            const more = moreRows(self.rows.len, declared, end - first, seekable.size(document, stamp) -| end);
            try self.rows.setCapacity(allocator, self.rows.len + @min(more, options.records - self.rows.len, options.index_bytes / ROW_BYTES - self.rows.len));
        }
        self.rows.appendAssumeCapacity(row);
    }
    if (self.rows.len != self.rows.capacity) self.rows.shrinkAndFree(allocator, self.rows.len);
    self.metadata = try owned.Header.init(allocator, source_header.*, .{ .bytes = options.reader.limits.header_bytes });
    try self.sort(positioned);
    try seekable.check(document, stamp);
    return self;
}

pub fn deinit(self: *IndexedReader) void {
    if (self.records) |*records| records.deinit();
    if (self.metadata) |*metadata| metadata.deinit();
    self.allocator.free(self.order);
    self.rows.deinit(self.allocator);
    self.* = undefined;
}

/// How many spectra the document has; ordinals run from zero in document order.
pub fn len(self: *const IndexedReader) usize {
    return self.rows.len;
}

/// The document's header, valid until deinit.
pub fn header(self: *const IndexedReader) *const model.Header {
    return &self.metadata.?.value;
}

/// The binary file: its UUID, and `verify` for a declared checksum.
pub fn ibd(self: *IndexedReader) *Ibd {
    return &self.binary;
}

/// The last failure of a read or of `record`; each call clears it first.
pub fn diagnostic(self: *const IndexedReader) ?Diagnostic {
    return self.failure;
}

/// The ordinal of a spectrum at a position, or null when there is none. With `z` given, the
/// spectrum's z must be written and equal. Without it any spectrum at x and y matches, and the
/// one returned has the lowest z, a spectrum without z before any with one. Of several equal
/// matches the first in the document is returned; `count` says how many there are.
pub fn find(self: *const IndexedReader, wanted: Position) ?usize {
    const range = self.matches(wanted);
    return if (range.len == 0) null else range[0];
}

/// How many spectra `find` could have returned for this position.
pub fn count(self: *const IndexedReader, wanted: Position) usize {
    return self.matches(wanted).len;
}

/// The position of a spectrum, or null when it has none or `at` is past the end.
pub fn position(self: *const IndexedReader, at: usize) ?Position {
    if (at >= self.rows.len) return null;
    const flags = self.rows.items(.flags)[at];
    if (!flags.position) return null;
    return .{ .x = self.rows.items(.x)[at], .y = self.rows.items(.y)[at], .z = if (flags.z) self.rows.items(.z)[at] else null };
}

/// The place of a spectrum's m/z or intensity array, or null when it has no such array in the
/// binary file or `at` is past the end.
pub fn place(self: *const IndexedReader, at: usize, role: Role) ?External {
    if (at >= self.rows.len) return null;
    const flags = self.rows.items(.flags)[at];
    const kind: Kind, const offset: u64, const values: u32, const encoded: u32 = switch (role) {
        .mz => .{ self.rows.items(.mz_kind)[at], self.rows.items(.mz_offset)[at], self.rows.items(.mz_count)[at], self.rows.items(.mz_encoded)[at] },
        .intensity => .{ self.rows.items(.intensity_kind)[at], self.rows.items(.intensity_offset)[at], self.rows.items(.intensity_count)[at], self.rows.items(.intensity_encoded)[at] },
    };
    if (!(if (role == .mz) flags.mz else flags.intensity)) return null;
    return .{
        .offset = offset,
        .count = values,
        .encoded_length = if (kind.has_encoded) encoded else null,
        .storage = kind.storage,
        .compression = if (kind.zlib) .zlib else .none,
        .role = if (role == .mz) .mz else .intensity,
    };
}

/// The smallest and largest coordinates the index holds; null when no spectrum has a position.
pub fn bounds(self: *const IndexedReader) ?Bounds {
    return self.extent;
}

/// Reads a spectrum's m/z array and its intensity array, in that order, into `output`, replacing
/// its earlier results; a spectrum that lacks one gives the other alone. `source_position` is 0
/// for the m/z array and 1 for the intensity array, not their positions in the document. An
/// ordinal past the end, and a failure, leave `output` empty. Checks and limits are `Ibd.read`'s.
pub fn read(self: *IndexedReader, at: usize, output: *DecodedArrays) Error!void {
    return self.readRoles(at, &.{ .mz, .intensity }, output);
}

/// Reads one array of a spectrum and returns its values, which `output.get(0)` also holds; null
/// when the spectrum has no such array in the binary file or `at` is past the end.
pub fn readArray(self: *IndexedReader, at: usize, role: Role, output: *DecodedArrays) Error!?DecodedArrays.Values {
    try self.readRoles(at, &.{role}, output);
    return if (output.get(0)) |array| array.values else null;
}

/// Returns a spectrum's metadata as an independent owner, or null past the end. The first call
/// reads the document a second time to index its records, and keeps that index; a document that
/// no longer holds the spectra the index was built from is `StaleSource`.
pub fn record(self: *IndexedReader, allocator: std.mem.Allocator, at: usize) Error!?owned.Record {
    try self.enter();
    defer self.active = false;
    self.failure = null;
    if (at >= self.rows.len) return null;
    if (self.records == null) {
        errdefer |err| if (self.failure == null) {
            self.failure = Diagnostic.init(err, .lookup, .document, .none);
        };
        try seekable.check(self.document, self.document_stamp);
        var report: ?MzmlDiagnostic = null;
        var records = MzmlIndex.buildWithDiagnostic(self.allocator, self.document, .{
            .policy = .rebuild,
            .records = std.math.maxInt(u32),
            .index_bytes = @min(self.options.index_bytes, std.math.maxInt(u32)),
            .reader = self.options.reader,
        }, &report) catch |err| {
            if (report) |value| self.failure = Diagnostic.ofDocument(value, .lookup);
            return @as(Error!?owned.Record, err);
        };
        errdefer records.deinit();
        var spectra: usize = 0;
        for (0..records.entryCount()) |entry| spectra += @intFromBool(records.entryAt(entry).?.kind == .spectrum);
        if (spectra != self.rows.len) return error.StaleSource;
        self.records = records;
    }
    return self.records.?.at(allocator, .spectrum, at) catch |err| {
        self.failure = if (self.records.?.diagnostic()) |report| Diagnostic.ofDocument(report, .lookup) else Diagnostic.init(err, .lookup, .document, .none);
        return @as(Error!?owned.Record, err);
    };
}

const BUFFER_BYTES = 64 * 1024;

fn enter(self: *IndexedReader) error{InvalidState}!void {
    if (self.active) return error.InvalidState;
    self.active = true;
}

fn readRoles(self: *IndexedReader, at: usize, roles: []const Role, output: *DecodedArrays) Error!void {
    try self.enter();
    defer self.active = false;
    self.failure = null;
    self.binary.failure = null;
    if (output.busy) return error.InvalidState;
    output.reset();
    if (at >= self.rows.len) return;
    errdefer output.reset();
    output.busy = true;
    defer output.busy = false;
    errdefer |err| {
        self.failure = self.binary.diagnostic() orelse Diagnostic.init(err, .lookup, .binary, .none);
        self.failure.?.operation = .lookup;
        self.failure.?.record = .of(.spectrum, at);
    }
    for (roles) |role| {
        const found = self.place(at, role) orelse continue;
        errdefer self.binary.failure.?.array_position = @intFromEnum(role);
        try self.binary.fill(found, output, @intFromEnum(role));
    }
    try self.binary.check(.lookup);
    output.complete();
}

// The spectra `wanted` matches, in the order `find` prefers them.
fn matches(self: *const IndexedReader, wanted: Position) []const u32 {
    const Key = struct { index: *const IndexedReader, wanted: Position };
    const range = std.sort.equalRange(u32, self.order, Key{ .index = self, .wanted = wanted }, struct {
        // Orders the wanted position against a row: by x, then y, and with a z wanted, by z, a
        // row without one sorting before any z.
        fn order(key: Key, ordinal: u32) std.math.Order {
            const rows = &key.index.rows;
            const x = rows.items(.x)[ordinal];
            const y = rows.items(.y)[ordinal];
            if (key.wanted.x != x) return std.math.order(key.wanted.x, x);
            if (key.wanted.y != y) return std.math.order(key.wanted.y, y);
            const z = key.wanted.z orelse return .eq;
            if (!rows.items(.flags)[ordinal].z) return .gt;
            return std.math.order(z, rows.items(.z)[ordinal]);
        }
    }.order);
    return self.order[range[0]..range[1]];
}

// Rows to make room for when `held` are full and one more spectrum ends `taken` bytes after the first
// began, with `left` bytes after it: SAMPLE at first, then for all that are to come. The spectra of
// an image are much alike, so SAMPLE of them tell, and rows are copied whenever the list grows.
fn moreRows(held: usize, declared: ?usize, taken: u64, left: u64) usize {
    if (held == 0) return @max(1, @min(declared orelse SAMPLE, SAMPLE));
    return @intCast(@max(held / 8, seekable.recordsToCome(held + 1, declared, taken, left)) + 1);
}
const SAMPLE = 64;

// Lists the spectra that have a position in search order, and takes their extent.
fn sort(self: *IndexedReader, positioned: usize) std.mem.Allocator.Error!void {
    self.order = try self.allocator.alloc(u32, positioned);
    var next: usize = 0;
    for (self.rows.items(.flags), self.rows.items(.x), self.rows.items(.y), self.rows.items(.z), 0..) |flags, x, y, z, ordinal| {
        if (!flags.position) continue;
        self.order[next] = @intCast(ordinal);
        next += 1;
        var extent: Bounds = self.extent orelse .{ .x = .{ x, x }, .y = .{ y, y }, .z = null };
        extent.x = .{ @min(extent.x[0], x), @max(extent.x[1], x) };
        extent.y = .{ @min(extent.y[0], y), @max(extent.y[1], y) };
        if (flags.z) extent.z = if (extent.z) |range| .{ @min(range[0], z), @max(range[1], z) } else .{ z, z };
        self.extent = extent;
    }
    std.mem.sortUnstable(u32, self.order, self, struct {
        fn less(index: *const IndexedReader, a: u32, b: u32) bool {
            const xs = index.rows.items(.x);
            const ys = index.rows.items(.y);
            if (xs[a] != xs[b]) return xs[a] < xs[b];
            if (ys[a] != ys[b]) return ys[a] < ys[b];
            const flags = index.rows.items(.flags);
            if (flags[a].z != flags[b].z) return !flags[a].z;
            const zs = index.rows.items(.z);
            if (flags[a].z and zs[a] != zs[b]) return zs[a] < zs[b];
            return a < b;
        }
    }.less);
}

fn rowOf(spectrum: model.Record, groups: []const cv.Group, failure: *?Diagnostic) Error!Row {
    var row: Row = .{
        .x = 0,
        .y = 0,
        .z = 0,
        .flags = .{},
        .mz_offset = 0,
        .mz_count = 0,
        .mz_encoded = 0,
        .mz_kind = .{},
        .intensity_offset = 0,
        .intensity_count = 0,
        .intensity_encoded = 0,
        .intensity_kind = .{},
    };
    if (try parameters.position(spectrum, groups)) |found| {
        row.flags.position = true;
        row.x = found.x;
        row.y = found.y;
        if (found.z) |z| {
            row.flags.z = true;
            row.z = z;
        }
    }
    for (spectrum.binaryArrays(), 0..) |node, array_position| {
        errdefer |err| if (failure.* == null) {
            failure.* = Diagnostic.init(err, .build_index, .document, .none);
            failure.*.?.array_position = array_position;
        };
        const found = try External.read(node, groups) orelse continue;
        // Two sources of values for one array cannot both be right.
        if (node.child(.binary)) |element| if (element.text) |text| {
            if (std.mem.trim(u8, text, cv.XML_WHITESPACE).len != 0) return error.InvalidStructure;
        };
        if (found.role != .mz and found.role != .intensity) continue;
        const values = std.math.cast(u32, found.count) orelse return error.LimitExceeded;
        // A zlib array's encoded length is the bytes to read. An uncompressed array's decides
        // nothing, so one that does not fit is not kept.
        const encoded: ?u32 = if (found.encoded_length) |length| std.math.cast(u32, length) else null;
        if (found.compression == .zlib and found.encoded_length != null and encoded == null) return error.LimitExceeded;
        const kind: Kind = .{ .storage = found.storage, .zlib = found.compression == .zlib, .has_encoded = encoded != null };
        if (found.role == .mz) {
            if (row.flags.mz) return error.RepeatedArray;
            row.flags.mz = true;
            row.mz_offset = found.offset;
            row.mz_count = values;
            row.mz_encoded = encoded orelse 0;
            row.mz_kind = kind;
        } else {
            if (row.flags.intensity) return error.RepeatedArray;
            row.flags.intensity = true;
            row.intensity_offset = found.offset;
            row.intensity_count = values;
            row.intensity_encoded = encoded orelse 0;
            row.intensity_kind = kind;
        }
    }
    return row;
}

fn limit(failure: *?Diagnostic, name: Diagnostic.Limit, maximum: usize, needed: ?usize) error{LimitExceeded}!noreturn {
    failure.* = Diagnostic.init(error.LimitExceeded, .build_index, .document, .{ .limit = .{ .name = name, .maximum = maximum, .needed = needed } });
    return error.LimitExceeded;
}

// --- Tests ---

test "[unit] - [imzML index]: makes room for a few rows, then for all that are to come" {
    try std.testing.expectEqual(SAMPLE, moreRows(0, null, 500, 1 << 30));
    try std.testing.expectEqual(9, moreRows(0, 9, 500, 1 << 30));
    try std.testing.expectEqual(1, moreRows(0, 0, 500, 1 << 30));
    // 64 rows of 100 spectra as long as one another, of a longer list, and after one long spectrum.
    try std.testing.expectEqual(36, moreRows(64, 100, 65 * 500, 35 * 500));
    try std.testing.expectEqual(38, moreRows(64, 5000, 65 * 500, 35 * 500));
    try std.testing.expectEqual(101, moreRows(800, null, 1 << 30, 100 * 500));
}
