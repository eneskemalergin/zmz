//! Builds explicit record indexes over stable bytes or a borrowed regular file.
//!
//! Opening reads only the header and the embedded index, and a damaged or missing index is an
//! error, never a silent rebuild; rebuilding is its own policy and parses the file once. Each
//! lookup reads one record span using saved ancestor opening tags. Keep the source unchanged.

const std = @import("std");
const cv = @import("../cv/source.zig");
const xml = @import("../xml/mzml_adapter.zig");
const model = @import("model.zig");
const owned = @import("owned.zig");
const StreamReader = @import("stream_reader.zig").StreamReader;
const DecodedArrays = @import("decoded_arrays.zig");
const Diagnostic = @import("diagnostic.zig");
const Engine = @import("internal/reader_engine.zig");
const IdIndex = @import("../id_index.zig").IdIndex;
const text_table = @import("../text_table.zig");
const seekable = @import("../input.zig");

const IndexedReader = @This();

/// Immutable bytes or a regular-file handle, borrowed until `deinit`.
pub const Source = seekable.Source;

pub const Policy = enum { rebuild, open_embedded };

/// Bounds index storage and trailer parsing separately from header and record storage.
pub const Options = struct {
    policy: Policy = .open_embedded,
    /// Each kind's IDs are kept compactly: an index holds about 30 bytes a record for IDs that are
    /// fixed text around integers, and about the ID's length more for others.
    records: usize = 4_000_000,
    index_bytes: usize = 256 * 1024 * 1024,
    /// Largest raw XML record span a lookup reads.
    record_span_bytes: usize = 256 * 1024 * 1024,
    /// Bounded backward search for `indexListOffset` when opening an embedded index. The search
    /// also takes a bounded number of steps for each of these bytes, and a tail that uses them up
    /// is `MissingIndex`.
    tail_bytes: usize = 64 * 1024,
    /// Applies to headers and returned records; index building skips payload text.
    reader: StreamReader.Options = .{},
};

/// Physical span and ID. `ordinal` is the zero-based lookup position within the record kind (as
/// `at` takes it), not the source record's index. With `open_embedded`, start may precede XML
/// whitespace and end bounds the span at the next target or trailer.
pub const Entry = struct { kind: model.Kind, id: []const u8, ordinal: usize, start: u64, end: u64 };

pub const Error = StreamReader.Error || owned.Error || std.Io.File.StatError || std.Io.File.ReadPositionalError || error{
    MissingIndex,
    InvalidIndex,
    DuplicateId,
    AmbiguousId,
    StaleSource,
    UnsupportedSource,
    TruncatedSource,
};

allocator: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
source: Source,
options: Options,
size: u64,
stamp: ?std.Io.File.Stat = null,
remaining: usize,
entry_list: std.ArrayList(Stored) = .empty,
// Each kind's IDs, at the entry's ordinal within its kind.
ids: [2]IdIndex = .{ .{}, .{} },
// The ID of the entry being added, copied before the index parser moves on, and how it is kept.
pending_id: std.ArrayList(u8) = .empty,
pending: ?IdIndex.Prepared = null,
// Where entryAt decodes an ID, as long as the longest.
entry_id: std.ArrayList(u8) = .empty,
// The embedded index listed chromatograms before spectra, so its entries are rotated.
chromatograms_first: bool = false,
metadata: ?owned.Header = null,
contexts: [2]?FragmentAncestors = .{ null, null },
counts: [2]usize = .{ 0, 0 },
lookup_reader: ?Engine = null,
// Each record fragment is read through this buffer, as large as the lookups so far needed; on the
// heap rather than the stack, opening and lookups fit small thread stacks.
fragment_buffer: []u8 = &.{},
active: bool = false,
lookup_kind: ?model.Kind = null,
failure: ?Diagnostic = null,

/// Builds an index under `options.policy`, keeping metadata but no payloads. Do not copy the
/// returned reader: a copy and the original would free the same storage on deinit.
pub fn build(allocator: std.mem.Allocator, source: Source, options: Options) Error!IndexedReader {
    var failure: ?Diagnostic = null;
    return buildWithDiagnostic(allocator, source, options, &failure);
}

/// Clears failure on entry and fills it before cleanup if opening fails. The report
/// contains no borrowed data; its pointer is not kept by the returned reader.
pub fn buildWithDiagnostic(allocator: std.mem.Allocator, source: Source, options: Options, failure: *?Diagnostic) Error!IndexedReader {
    failure.* = null;
    errdefer |err| {
        if (failure.* == null) failure.* = Diagnostic.init(err, .open_index, .index, .none);
        failure.*.?.operation = if (options.policy == .rebuild) .rebuild_index else .open_index;
    }
    if (options.policy == .open_embedded and options.tail_bytes == 0)
        return error.InvalidOptions;
    // Entry positions and ID offsets are 32 bits.
    if (options.records > std.math.maxInt(u32) or options.index_bytes > std.math.maxInt(u32))
        return error.InvalidOptions;
    const stamp = try seekable.documentStamp(source);
    var self: IndexedReader = .{
        .allocator = allocator,
        .arena = .init(allocator),
        .source = source,
        .options = options,
        .size = seekable.size(source, stamp),
        .stamp = stamp,
        .remaining = options.index_bytes,
    };
    errdefer self.deinit();
    errdefer failure.* = self.failure;
    if (self.size > std.math.maxInt(u48)) return error.LimitExceeded;
    // A file is read through a heap buffer; bytes need none. Only the header is read through it
    // when the file's own index gives the rest.
    const buffer_bytes: usize = if (options.policy == .open_embedded) HEADER_BUFFER_BYTES else BUFFER_BYTES;
    const buffer: []u8 = if (source == .file) try allocator.alloc(u8, buffer_bytes) else &.{};
    defer allocator.free(buffer);
    var fixed = std.Io.Reader.fixed(if (source == .bytes) source.bytes else &.{});
    var file_reader: std.Io.File.Reader = undefined;
    const input = switch (source) {
        .bytes => &fixed,
        .file => |file| blk: {
            file_reader = file.handle.reader(file.io, buffer);
            file_reader.mode = .positional_simple;
            break :blk &file_reader.interface;
        },
    };
    var reader_options = options.reader;
    reader_options.payload = .skip;
    reader_options.retain_index = false;
    var reader = try Engine.init(allocator, input, reader_options);
    defer reader.deinit();
    errdefer if (self.failure == null) {
        self.failure = reader.diagnostic();
    };
    const source_header = try reader.readHeader();
    if (options.policy != .rebuild and !source_header.indexed) return error.MissingIndex;
    // Where the first record of the current list starts.
    var first: u64 = 0;
    if (options.policy == .open_embedded) {
        try self.openEmbedded(&reader);
    } else while (try reader.nextIndexRecord()) |record| {
        errdefer |err| {
            self.capture(err, .index, .none);
            self.failure.?.record = Diagnostic.RecordPosition.of(record.node.kind, self.counts[kindIndex(record.node.kind)]);
            self.failure.?.location = .{ .input_event = record.node.start_offset };
            self.failure.?.element = record.node.kind;
        }
        const k = kindIndex(record.node.kind);
        if (record.node.start_offset >= record.node.end_offset or record.node.end_offset > self.size)
            return error.InvalidIndex;
        if (self.contexts[k] == null) {
            self.contexts[k] = try self.captureAncestors(&reader, k);
            first = record.node.start_offset;
        }
        if (self.entry_list.items.len == self.entry_list.capacity) {
            const list = if (k == 0) source_header.spectrum_list else source_header.chromatogram_list;
            const end = record.node.end_offset;
            const coming = seekable.recordsToCome(self.counts[k] + 1, list.?.declared_count, end - first, self.size - end);
            try self.expectEntries(k, IdIndex.roomFor(self.counts[k], coming));
        }
        try self.entryId(record.node.kind, record.id);
        try self.addEntry(record.node.kind, record.node.start_offset, record.node.end_offset);
    }
    // All entries are in: what the lists and tables left for more goes back.
    self.entry_list.shrinkAndFree(allocator, self.entry_list.items.len);
    for (&self.ids) |*ids| ids.trim(allocator) catch return try self.limitError(.id_search, text_table.MAX_STEPS, null);
    self.metadata = owned.Header.init(
        allocator,
        source_header.*,
        .{ .bytes = options.reader.limits.header_bytes },
    ) catch |err| return try self.headerCopyError(err);
    try self.checkSource();
    return self;
}

// Input buffer size for the source file and, at most, for a fragment.
const BUFFER_BYTES = 64 * 1024;
// Input buffer size when only the source's header is read.
const HEADER_BUFFER_BYTES = 32 * 1024;

// A buffer for `len` bytes of input, or for part of them at a time when they are more than
// BUFFER_BYTES. Its size is a power of two, so records of about one size share one buffer.
fn fragmentBuffer(self: *IndexedReader, len: usize) Error![]u8 {
    const wanted = @max(4, @min(BUFFER_BYTES, len));
    if (self.fragment_buffer.len < wanted) {
        self.releaseFragmentBuffer();
        self.fragment_buffer = try self.allocator.alloc(u8, std.math.ceilPowerOfTwoAssert(usize, @max(4096, wanted)));
    }
    return self.fragment_buffer[0..wanted];
}

fn releaseFragmentBuffer(self: *IndexedReader) void {
    self.allocator.free(self.fragment_buffer);
    self.fragment_buffer = &.{};
}

/// Leaves the source and returned records alive.
pub fn deinit(self: *IndexedReader) void {
    if (self.lookup_reader) |*reader| reader.deinit();
    self.allocator.free(self.fragment_buffer);
    if (self.metadata) |*metadata| metadata.deinit();
    self.entry_list.deinit(self.allocator);
    for (&self.ids) |*ids| ids.deinit(self.allocator);
    self.pending_id.deinit(self.allocator);
    self.entry_id.deinit(self.allocator);
    self.arena.deinit();
    self.* = undefined;
}

/// Returns how many entries the index holds, spectra first.
pub fn entryCount(self: *const IndexedReader) usize {
    return self.entry_list.items.len;
}

/// Returns the entry at a zero-based position, spectra first, or null at or past `entryCount`.
/// IDs are kept encoded, so the entry's ID is decoded into this reader and valid until the next
/// `entryAt` call or deinit; lookups leave it alone.
pub fn entryAt(self: *IndexedReader, position: usize) ?Entry {
    if (position >= self.entry_list.items.len) return null;
    var entry = self.spanAt(position);
    entry.id = self.ids[kindIndex(entry.kind)].idAt(entry.ordinal, self.entry_id.allocatedSlice());
    return entry;
}

// An entry without its ID.
fn spanAt(self: *const IndexedReader, position: usize) Entry {
    const stored = self.entry_list.items[position].span();
    const chromatogram = position >= self.counts[0];
    return .{
        .kind = if (chromatogram) .chromatogram else .spectrum,
        .id = &.{},
        .ordinal = if (chromatogram) position - self.counts[0] else position,
        .start = stored.start,
        .end = stored.end,
    };
}

/// Returns the header, valid until deinit. With `open_embedded`, list observed counts stay zero;
/// the index gives the record counts.
pub fn header(self: *const IndexedReader) *const model.Header {
    return &self.metadata.?.value;
}

/// Returns the last lookup failure. Each new lookup clears it, including an absent
/// target. A failure does not prevent later lookups; header access leaves it intact.
pub fn diagnostic(self: *const IndexedReader) ?Diagnostic {
    return self.failure;
}

/// Finds an exact ID and returns an independent record owner, or null when absent.
/// Returns `AmbiguousId` when both a spectrum and a chromatogram use this ID.
/// Lookups reuse parser storage: concurrent lookups on one reader are a data race, and a lookup
/// made inside another returns `InvalidState`.
pub fn byId(self: *IndexedReader, allocator: std.mem.Allocator, id: []const u8) Error!?owned.Record {
    return self.lookup(allocator, .{ .id = id }, null);
}

/// Looks up a zero-based ordinal within spectra or chromatograms; other kinds are
/// `InvalidOptions`.
pub fn at(self: *IndexedReader, allocator: std.mem.Allocator, kind: model.Kind, ordinal: usize) Error!?owned.Record {
    return self.lookup(allocator, .{ .ordinal = .{ .kind = kind, .ordinal = ordinal } }, null);
}

/// Like `byId`, decoding the selected arrays into output as `StreamReader.nextDecodedRecord` does,
/// without their binary text. An absent ID or a failure leaves output empty.
pub fn byIdDecoded(self: *IndexedReader, allocator: std.mem.Allocator, id: []const u8, output: *DecodedArrays) Error!?owned.Record {
    return self.lookup(allocator, .{ .id = id }, output);
}

/// Uses `byIdDecoded`'s storage and failure rules for a zero-based spectrum or chromatogram
/// ordinal.
pub fn atDecoded(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    kind: model.Kind,
    ordinal: usize,
    output: *DecodedArrays,
) Error!?owned.Record {
    return self.lookup(allocator, .{ .ordinal = .{ .kind = kind, .ordinal = ordinal } }, output);
}

// Charges an entry and its ID against the index budget and keeps the ID for addEntry. Each ID
// also costs its share of the table, 10 to 15 bytes, charged as 16.
fn entryId(self: *IndexedReader, kind: model.Kind, id: []const u8) Error!void {
    if (self.entry_list.items.len == self.options.records) return try self.limitError(.records, self.options.records, null);
    const prepared = self.ids[kindIndex(kind)].prepare(id);
    try self.charge(@sizeOf(Stored) + 16 + prepared.length);
    self.pending_id.clearRetainingCapacity();
    try self.pending_id.appendSlice(self.allocator, id);
    self.pending = prepared;
}

// Adds an entry whose ID entryId kept, unique within its kind.
fn addEntry(self: *IndexedReader, kind: model.Kind, start: u64, end: u64) Error!void {
    const k = kindIndex(kind);
    if (self.entry_list.items.len == 0) self.chromatograms_first = kind == .chromatogram;
    try self.entry_list.ensureUnusedCapacity(self.allocator, 1);
    try self.entry_id.ensureTotalCapacity(self.allocator, @max(self.ids[k].longest, self.pending_id.items.len));
    self.ids[k].add(self.allocator, self.pending_id.items, self.pending.?) catch |err| switch (err) {
        error.LimitExceeded => return try self.limitError(.id_search, text_table.MAX_STEPS, null),
        else => |other| return @as(Error!void, other),
    };
    self.pending = null;
    self.entry_list.appendAssumeCapacity(.of(start, end));
    self.counts[k] += 1;
}

// Entries of an embedded index whose length tells about how many it holds.
const SAMPLE = 16;

// Makes room for `more` entries of a kind, an estimate; an embedded index holds as many as fit the
// rest of it when all are as long as its first SAMPLE, mostly some percent too many. Room left over
// goes back once the index is read.
fn expectEntries(self: *IndexedReader, k: usize, more: u64) Error!void {
    const room = self.options.records - self.entry_list.items.len;
    const expected = @min(std.math.cast(usize, more) orelse room, room, self.remaining / (@sizeOf(Stored) + 16));
    try self.entry_list.ensureTotalCapacityPrecise(self.allocator, self.entry_list.items.len + expected);
    self.ids[k].expect(self.allocator, expected) catch |err| switch (err) {
        error.LimitExceeded => return try self.limitError(.id_search, text_table.MAX_STEPS, null),
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn captureAncestors(self: *IndexedReader, reader: *Engine, k: usize) Error!FragmentAncestors {
    const current_scopes = reader.scopes[0..reader.scope_count];
    var scopes: [4]Engine.Scope = undefined;
    @memcpy(scopes[0..current_scopes.len], current_scopes);
    scopes[0].start = 0;
    scopes[current_scopes.len] = reader.list_scopes[k].?;
    const count = current_scopes.len + 1;
    var length: usize = 0;
    for (scopes[0..count]) |scope| {
        const span = std.math.cast(usize, scope.end - scope.start) orelse return error.LimitExceeded;
        length = std.math.add(usize, length, span) catch return error.LimitExceeded;
    }
    const prefix = try self.alloc(length);
    var position: usize = 0;
    for (scopes[0..count]) |scope| {
        const size: usize = @intCast(scope.end - scope.start);
        try self.readAt(prefix[position..][0..size], scope.start);
        position += size;
    }
    var suffix: std.Io.Writer.Allocating = .init(self.allocator);
    defer suffix.deinit();
    for (0..count) |i| suffix.writer.print("</{s}>", .{scopes[count - i - 1].name}) catch return error.OutOfMemory;
    const endian = try self.encoding();
    if (endian) |order| {
        const units = std.unicode.utf8ToUtf16LeAlloc(self.allocator, suffix.written()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return error.InvalidXml,
        };
        defer self.allocator.free(units);
        const encoded = try self.alloc(units.len * 2);
        for (units, 0..) |unit, i| std.mem.writeInt(u16, encoded[i * 2 ..][0..2], unit, order);
        return .{ .prefix = prefix, .suffix = encoded, .ancestors = count };
    }
    return .{ .prefix = prefix, .suffix = try self.copy(suffix.written()), .ancestors = count };
}

// An entry as stored: kind and ordinal follow from its position, and its ID is in `ids`.
// An offset takes 48 bits, which `buildWithDiagnostic` checks the source's size against.
const Stored = struct {
    bytes: [12]u8,

    const Span = struct { start: u64, end: u64 };

    fn of(start: u64, end: u64) Stored {
        return .{ .bytes = @bitCast(@as(u96, @as(u48, @intCast(end))) << 48 | @as(u48, @intCast(start))) };
    }

    fn span(self: Stored) Span {
        const both: u96 = @bitCast(self.bytes);
        return .{ .start = @as(u48, @truncate(both)), .end = @intCast(both >> 48) };
    }
};

const FragmentAncestors = struct { prefix: []const u8, suffix: []const u8, ancestors: usize };

fn openEmbedded(self: *IndexedReader, reader: *Engine) Error!void {
    // The index needs a large buffer once; a lookup takes one of its record's size.
    defer self.releaseFragmentBuffer();
    const scopes = reader.scopes[0..reader.scope_count];
    const prefix_len = std.math.cast(usize, scopes[0].end) orelse return error.LimitExceeded;
    if (prefix_len > self.options.reader.limits.header_bytes)
        return try self.limitError(.header_bytes, self.options.reader.limits.header_bytes, prefix_len);
    const prefix = try self.allocator.alloc(u8, prefix_len);
    defer self.allocator.free(prefix);
    try self.readAt(prefix, 0);
    const endian = try self.encoding();
    const start = try self.findIndex(prefix, endian) orelse return error.MissingIndex;
    const final_scope = scopes[scopes.len - 1];
    if (start < final_scope.end or start >= self.size or start > std.math.maxInt(i64) or
        (endian != null and start % 2 != 0)) return error.InvalidIndex;
    const trailer_len = std.math.cast(usize, self.size - start) orelse return error.LimitExceeded;
    if (trailer_len > self.options.index_bytes) return try self.limitError(.index_bytes, self.options.index_bytes, trailer_len);
    const bytes_len = std.math.add(usize, prefix_len, trailer_len) catch return error.LimitExceeded;
    var input = FragmentInput.init(self, prefix, start, trailer_len, &.{}, try self.fragmentBuffer(bytes_len));
    self.readEmbeddedEntries(
        &input.interface,
        start,
        prefix_len,
        final_scope.end,
        endian,
    ) catch |err| return try self.inputError(&input, err);
    for (self.entry_list.items, 0..) |*entry, i| {
        var span = entry.span();
        if (i + 1 < self.entry_list.items.len) span.end = self.entry_list.items[i + 1].span().start;
        if (span.start >= span.end) return error.InvalidIndex;
        entry.* = .of(span.start, span.end);
    }
    if (reader.list_scopes[0] != null) self.contexts[0] = try self.captureAncestors(reader, 0);
    if (reader.list_scopes[1] != null) self.contexts[1] = try self.captureAncestors(reader, 1);
    if (self.counts[1] != 0 and self.contexts[1] == null) {
        // Chromatograms listed in the index must follow an open spectrum list.
        if (reader.active_list != .spectrum_list) return error.InvalidIndex;
        if (self.counts[0] == 0) {
            // A spectrum list that still holds a spectrum is the index's fault: it lists none.
            reader.finishEmptySpectrumList() catch |err| switch (err) {
                error.InvalidStructure => {
                    self.capture(error.InvalidIndex, .index, .none);
                    return error.InvalidIndex;
                },
                else => |other| return other,
            };
        } else {
            const last = self.entry_list.items[self.counts[0] - 1].span();
            const context = self.contexts[0] orelse return error.InvalidIndex;
            const span = std.math.cast(usize, last.end - last.start) orelse return error.LimitExceeded;
            if (span > self.options.record_span_bytes) return try self.limitError(.record_span_bytes, self.options.record_span_bytes, span);
            const fragment_len = std.math.add(usize, context.prefix.len, span) catch return error.LimitExceeded;
            var fragment = FragmentInput.init(
                self,
                context.prefix,
                last.start,
                span,
                &.{},
                try self.fragmentBuffer(fragment_len),
            );
            reader.resumeFollowingList(&fragment.interface, context.ancestors, last.start, context.prefix.len) catch |err| {
                self.failure = reader.diagnostic();
                if (self.failure) |*report| report.translate(last.start, span, context.prefix.len);
                return try self.inputError(&fragment, err);
            };
        }
        self.contexts[1] = try self.captureAncestors(reader, 1);
    }
    const source_header = &reader.header;
    for ([_]?model.RecordList{ source_header.spectrum_list, source_header.chromatogram_list }, 0..) |list, k| {
        if (list != null) {
            if (self.counts[k] != 0) {
                const first = self.entry_list.items[if (k == 0) 0 else self.counts[0]].span();
                if (first.start < reader.list_scopes[k].?.end) return error.InvalidIndex;
            }
        } else if (self.counts[k] != 0) return error.InvalidIndex;
    }
}

// The offset the file's footer gives for its index, or null without a footer in the tail.
fn findIndex(self: *IndexedReader, prefix: []const u8, endian: ?std.builtin.Endian) Error!?u64 {
    const prefix_len = prefix.len;
    const tail_len: usize = @intCast(@min(self.size, self.options.tail_bytes));
    const tail = try self.allocator.alloc(u8, tail_len);
    defer self.allocator.free(tail);
    const tail_start = self.size - tail.len;
    try self.readAt(tail, tail_start);
    var search_end = tail.len;
    var trailer_options = self.options.reader;
    trailer_options.limits = self.trailerLimits();
    // One allowance for every candidate, spent by walking back to its tag, by checking a footer's
    // shape, and by parsing one, so the search costs a fixed multiple of the tail whatever the
    // tail holds.
    var work: usize = tail.len *| TAIL_WORK;
    while (work != 0) {
        const start = offsetTag(tail[0..search_end], endian, &work) orelse break;
        search_end = start;
        const physical_start = tail_start + start;
        if (physical_start < prefix_len) continue;
        if (!footerShape(tail, start, endian, &work)) continue;
        const length = std.math.add(usize, prefix_len, tail.len - start) catch return error.LimitExceeded;
        work -|= length;
        const bytes = try self.allocator.alloc(u8, length);
        defer self.allocator.free(bytes);
        @memcpy(bytes[0..prefix_len], prefix);
        @memcpy(bytes[prefix_len..], tail[start..]);
        var footer_failure: ?Diagnostic = null;
        var parsed = Engine.parseFooter(
            self.allocator,
            bytes,
            trailer_options,
            physical_start,
            prefix_len,
            &footer_failure,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.LimitExceeded => {
                self.failure = footer_failure;
                if (self.failure) |*report| if (report.detail == .limit and report.detail.limit.name == .header_bytes) {
                    report.detail.limit.name = .index_bytes;
                };
                return err;
            },
            else => continue,
        };
        defer parsed.arena.deinit();
        return cv.parseInteger(u64, parsed.nodes[0].text) catch continue;
    }
    return null;
}

fn trailerLimits(self: *const IndexedReader) StreamReader.Limits {
    var limits = self.options.reader.limits;
    limits.header_bytes = self.options.index_bytes;
    limits.list_entries = @max(2, self.options.records);
    limits.nodes = self.options.records +| 5;
    return limits;
}

fn readEmbeddedEntries(
    self: *IndexedReader,
    input: *std.Io.Reader,
    index_start: u64,
    prefix_length: usize,
    minimum: u64,
    endian: ?std.builtin.Endian,
) Error!void {
    const limits = self.options.reader.limits;
    var cursor = try xml.Cursor.init(self.allocator, input, limits.attributes, limits.attribute_bytes);
    defer cursor.deinit();
    errdefer |err| {
        // An index fault keeps the XML rule broken at the stored offset, when one was, as its detail.
        self.capture(err, if (cursor.failure != null and err != error.InvalidIndex) .xml else .index, Diagnostic.xmlDetail(&cursor));
        self.failure.?.location = .{ .input_event = cursor.offset };
        self.failure.?.translate(index_start, self.size - index_start, prefix_length);
    }
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.allocator);
    try cursor.advance(false);
    _ = try indexStart(&cursor, .indexed_mzml);
    // The stored offset must lead to the index list's opening tag. Text, another element, or
    // markup that does not parse there is the offset's fault, not the document's.
    cursor.advance(false) catch |err| return switch (err) {
        error.InvalidXml, error.InvalidEncoding => error.InvalidIndex,
        else => err,
    };
    _ = indexStart(&cursor, .index_list) catch |err| return switch (err) {
        error.InvalidStructure, error.UnexpectedEnd => error.InvalidIndex,
        else => err,
    };
    var seen = [_]bool{ false, false };
    try cursor.advance(false);
    while ((cursor.current orelse return error.UnexpectedEnd).data == .start_element) {
        const index = try indexStart(&cursor, .index);
        const name = (index.attribute(null, "name") orelse return try self.attributeError(.name)).value;
        const kind: model.Kind = if (std.mem.eql(u8, name, "spectrum"))
            .spectrum
        else if (std.mem.eql(u8, name, "chromatogram"))
            .chromatogram
        else
            return error.InvalidIndex;
        const k = kindIndex(kind);
        if (seen[k]) return error.InvalidIndex;
        seen[k] = true;
        var previous: u64 = 0;
        var first: u64 = 0;
        try cursor.advance(false);
        while ((cursor.current orelse return error.UnexpectedEnd).data == .start_element) {
            const offset = try indexStart(&cursor, .offset);
            if (self.counts[k] == 0) first = cursor.offset;
            errdefer |err| {
                self.capture(err, if (cursor.failure != null) .xml else .index, Diagnostic.xmlDetail(&cursor));
                self.failure.?.element = .offset;
                self.failure.?.record = Diagnostic.RecordPosition.of(kind, self.counts[k]);
            }
            // The attribute is borrowed from the cursor, so it is copied before reading on.
            try self.entryId(kind, (offset.attribute(null, "idRef") orelse return try self.attributeError(.id_ref)).value);
            const target = try cv.parseInteger(u64, try self.indexText(&cursor, &text, .offset));
            if (target <= previous or target >= index_start or target < minimum or
                (endian != null and target % 2 != 0) or target > std.math.maxInt(i64)) return error.InvalidIndex;
            previous = target;
            try self.addEntry(kind, target, index_start);
            if (self.counts[k] == SAMPLE) {
                const rest = prefix_length + (self.size - index_start) - cursor.offset;
                try self.expectEntries(k, rest / ((cursor.offset - first) / SAMPLE));
            }
        }
        try indexEnd(&cursor, .index);
    }
    try indexEnd(&cursor, .index_list);
    _ = try indexStart(&cursor, .index_list_offset);
    if (try cv.parseInteger(u64, try self.indexText(&cursor, &text, .index_list_offset)) != index_start) return error.InvalidIndex;
    _ = try indexStart(&cursor, .file_checksum);
    _ = try self.indexText(&cursor, &text, .file_checksum);
    try indexEnd(&cursor, .indexed_mzml);
    if (cursor.current != null) return error.InvalidStructure;
    // Each kind is already ordered. Rotate only when the two index elements are reversed.
    if (self.counts[0] != 0 and self.counts[1] != 0 and self.chromatograms_first) {
        // IDs are kept per kind by ordinal, so only the spans move.
        std.mem.rotate(Stored, self.entry_list.items, self.counts[1]);
    }
}

fn indexStart(cursor: *const xml.Cursor, kind: model.Kind) Error!xml.StartElement {
    const event = cursor.current orelse return error.UnexpectedEnd;
    if (event.data != .start_element or
        !event.data.start_element.name.eql(cursor.mzml_namespace, kind.xmlName())) return error.InvalidStructure;
    return event.data.start_element;
}

fn indexEnd(cursor: *xml.Cursor, kind: model.Kind) Error!void {
    const event = cursor.current orelse return error.UnexpectedEnd;
    if (event.data != .end_element or
        !event.data.end_element.name.eql(cursor.mzml_namespace, kind.xmlName())) return error.InvalidStructure;
    try cursor.advance(false);
}

fn indexText(self: *IndexedReader, cursor: *xml.Cursor, text: *std.ArrayList(u8), kind: model.Kind) Error![]const u8 {
    text.clearRetainingCapacity();
    try cursor.advance(true);
    while (cursor.current) |event| {
        if (event.data != .text) break;
        const fragment = event.data.text.bytes;
        const maximum = self.options.reader.limits.binary_text_bytes;
        if (fragment.len > maximum -| text.items.len)
            return try self.limitError(.binary_text_bytes, maximum, text.items.len +| fragment.len);
        try text.appendSlice(self.allocator, fragment);
        try cursor.advance(true);
    }
    try indexEnd(cursor, kind);
    return text.items;
}

// This only finds candidates. The XML cursor parses the candidate and complete trailer. Each
// code unit walked back over a prefix takes one step from `work`, and the search ends when none
// is left.
fn offsetTag(bytes: []const u8, endian: ?std.builtin.Endian, work: *usize) ?usize {
    const name = "indexListOffset";
    var encoded: [name.len * 2]u8 = undefined;
    const width: usize = if (endian != null) 2 else 1;
    const needle = if (endian) |order| blk: {
        for (name, 0..) |byte, i| std.mem.writeInt(u16, encoded[i * 2 ..][0..2], byte, order);
        break :blk encoded[0..];
    } else name;
    var end = bytes.len;
    while (std.mem.lastIndexOf(u8, bytes[0..end], needle)) |position| {
        end = position;
        if (position < width) continue;
        var before = position - width;
        const preceding = codeUnit(bytes, before, endian);
        if (preceding == '<') return before;
        if (preceding != ':') continue;
        while (before >= width) {
            if (work.* == 0) return null;
            work.* -= 1;
            before -= width;
            const unit = codeUnit(bytes, before, endian);
            if (unit == '<') return before;
            if (unit == '/' or unit == '>' or unit <= ' ') break;
        }
        // The walk met no '<', so a name it passed over would walk to the same place and be
        // refused too: the search goes on before it, and each byte is walked once.
        end = before;
    }
    return null;
}

// The steps the embedded-index search may spend per byte of the tail it searches. A file's own
// footer is checked in one pass over what follows it, and a stray candidate fails at its first
// wrong tag, so the allowance runs out only on a tail built to be searched again and again; the
// search then ends without an index.
const TAIL_WORK = 8;

// Whether the tail from an indexListOffset candidate has the only shape a footer can have:
// the offset, fileChecksum, and the end of indexedmzML, apart only by whitespace, comments, and
// processing instructions, then nothing else. Each code unit passed takes one step from `work`,
// which every candidate shares, and the check fails when none is left; the parse that follows
// still decides.
fn footerShape(bytes: []const u8, start: usize, endian: ?std.builtin.Endian, work: *usize) bool {
    var shape: FooterShape = .{ .bytes = bytes, .endian = endian, .position = start, .work = work };
    return shape.element("indexListOffset") and shape.space() and
        shape.element("fileChecksum") and shape.space() and
        shape.tag(true, "indexedmzML") != .none and shape.space() and shape.position == bytes.len;
}

const FooterShape = struct {
    bytes: []const u8,
    endian: ?std.builtin.Endian,
    position: usize,
    // Steps left, shared with the other candidates of the search.
    work: *usize,

    fn width(self: *const FooterShape) usize {
        return if (self.endian != null) 2 else 1;
    }

    // Null at the end of the input, and once no steps are left, which ends every scan.
    fn peek(self: *const FooterShape, ahead: usize) ?u16 {
        const offset = self.position + ahead * self.width();
        if (self.work.* == 0 or offset + self.width() > self.bytes.len) return null;
        return codeUnit(self.bytes, offset, self.endian);
    }

    fn skip(self: *FooterShape, units: usize) void {
        self.position += units * self.width();
        self.work.* -|= units;
    }

    fn startsWith(self: *const FooterShape, text: []const u8) bool {
        for (text, 0..) |byte, i| if (self.peek(i) != byte) return false;
        return true;
    }

    // Skips to just past end; false when the input ends first.
    fn skipPast(self: *FooterShape, end: []const u8) bool {
        while (self.peek(0) != null) : (self.skip(1)) {
            if (self.startsWith(end)) {
                self.skip(end.len);
                return true;
            }
        }
        return false;
    }

    // Whitespace, comments, and processing instructions.
    fn space(self: *FooterShape) bool {
        while (self.peek(0)) |unit| {
            if (unit == ' ' or unit == '\t' or unit == '\r' or unit == '\n') {
                self.skip(1);
            } else if (self.startsWith("<!--")) {
                // From past the opener: the text of "<!-->" has not ended.
                self.skip(4);
                if (!self.skipPast("-->")) return false;
            } else if (self.startsWith("<?")) {
                self.skip(2);
                if (!self.skipPast("?>")) return false;
            } else break;
        }
        return true;
    }

    // An element with text and no children, or its empty form.
    fn element(self: *FooterShape, name: []const u8) bool {
        switch (self.tag(false, name)) {
            .none => return false,
            .empty => return true,
            .open => {},
        }
        while (self.peek(0)) |unit| : (self.skip(1)) if (unit == '<') break;
        return self.tag(true, name) != .none;
    }

    // A start or end tag whose local name is name, with any prefix and, for a start, attributes.
    fn tag(self: *FooterShape, closing: bool, name: []const u8) enum { none, open, empty } {
        if (self.peek(0) != '<') return .none;
        self.skip(1);
        if (closing) {
            if (self.peek(0) != '/') return .none;
            self.skip(1);
        }
        const name_start = self.position;
        while (self.peek(0)) |unit| : (self.skip(1)) {
            if (unit == '>' or unit == '/' or unit == '<' or unit == ' ' or unit == '\t' or unit == '\r' or unit == '\n') break;
        }
        const units = (self.position - name_start) / self.width();
        if (units < name.len) return .none;
        const local = name_start + (units - name.len) * self.width();
        for (name, 0..) |byte, i| if (codeUnit(self.bytes, local + i * self.width(), self.endian) != byte) return .none;
        if (local != name_start and codeUnit(self.bytes, local - self.width(), self.endian) != ':') return .none;
        while (self.peek(0)) |unit| : (self.skip(1)) {
            if (unit == '<') return .none;
            if (unit == '>') {
                const empty = !closing and self.position >= self.width() and
                    codeUnit(self.bytes, self.position - self.width(), self.endian) == '/';
                self.skip(1);
                return if (empty) .empty else .open;
            }
        }
        return .none;
    }
};

fn codeUnit(bytes: []const u8, start: usize, endian: ?std.builtin.Endian) u16 {
    return if (endian) |order| std.mem.readInt(u16, bytes[start..][0..2], order) else bytes[start];
}

fn encoding(self: *const IndexedReader) Error!?std.builtin.Endian {
    var signature: [4]u8 = @splat(0);
    try self.readAt(signature[0..@intCast(@min(4, self.size))], 0);
    return if (signature[0] == 0xff or (signature[0] == '<' and signature[1] == 0))
        .little
    else if (signature[0] == 0xfe or (signature[0] == 0 and signature[1] == '<'))
        .big
    else
        null;
}

const Target = union(enum) { id: []const u8, ordinal: struct { kind: model.Kind, ordinal: usize } };

fn lookup(self: *IndexedReader, allocator: std.mem.Allocator, target: Target, output: ?*DecodedArrays) Error!?owned.Record {
    // Caller code runs inside a lookup (selection callbacks, the allocator, the source's Io);
    // it must leave the lookup and its output alone.
    if (self.active) return error.InvalidState;
    if (output) |decoded| if (decoded.busy) return error.InvalidState;
    self.active = true;
    defer self.active = false;
    self.failure = null;
    errdefer |err| self.capture(err, .index, .none);
    if (output) |decoded| decoded.reset();
    errdefer if (output) |decoded| decoded.reset();
    if (output) |decoded| decoded.busy = true;
    defer if (output) |decoded| {
        decoded.busy = false;
    };
    const position = try switch (target) {
        .id => |id| self.idPosition(id),
        .ordinal => |ordinal| self.ordinalPosition(ordinal.kind, ordinal.ordinal),
    } orelse return null;
    const record = try self.readEntry(allocator, position, output);
    if (output) |decoded| decoded.complete();
    return record;
}

fn idPosition(self: *IndexedReader, id: []const u8) Error!?usize {
    try self.checkSource();
    const spectrum = self.ids[0].find(id);
    const chromatogram = self.ids[1].find(id);
    if (spectrum != null and chromatogram != null) return error.AmbiguousId;
    if (spectrum) |ordinal| return ordinal;
    if (chromatogram) |ordinal| return self.counts[0] + ordinal;
    return null;
}

fn ordinalPosition(self: *IndexedReader, kind: model.Kind, ordinal: usize) Error!?usize {
    if (kind != .spectrum and kind != .chromatogram) return error.InvalidOptions;
    try self.checkSource();
    if (ordinal >= self.counts[kindIndex(kind)]) return null;
    return ordinal + if (kind == .spectrum) @as(usize, 0) else self.counts[0];
}

fn readEntry(self: *IndexedReader, allocator: std.mem.Allocator, position: usize, output: ?*DecodedArrays) Error!owned.Record {
    var entry = self.spanAt(position);
    entry.id = self.ids[kindIndex(entry.kind)].get(entry.ordinal);
    errdefer |err| {
        self.capture(err, .index, .none);
        self.failure.?.record = Diagnostic.RecordPosition.of(entry.kind, entry.ordinal);
    }
    const context = self.contexts[kindIndex(entry.kind)].?;
    // An embedded index gives no end for the last record it lists: that span runs to the index,
    // over whatever follows the record. It is read up to the limit; any other is refused unread.
    const span = entry.end - entry.start;
    const maximum = self.options.record_span_bytes;
    const open_end = self.options.policy == .open_embedded and position + 1 == self.entry_list.items.len;
    if (span > maximum and !open_end) return try self.limitError(.record_span_bytes, maximum, std.math.cast(usize, span));
    const length: usize = @intCast(@min(span, maximum));
    const prefix_end = std.math.add(usize, context.prefix.len, length) catch return error.LimitExceeded;
    const total = std.math.add(usize, prefix_end, context.suffix.len) catch return error.LimitExceeded;
    const buffer = try self.fragmentBuffer(total);
    const reuse_ancestors = self.lookup_kind == entry.kind;
    self.lookup_kind = null;
    var input = FragmentInput.init(
        self,
        if (reuse_ancestors) &.{} else context.prefix,
        entry.start,
        length,
        context.suffix,
        buffer,
    );
    input.cut = length < span;
    if (self.lookup_reader == null) {
        var empty_input = std.Io.Reader.fixed(&.{});
        self.lookup_reader = try Engine.init(self.allocator, &empty_input, self.options.reader);
        self.lookup_reader.?.cursor.resetEmpty();
    }
    // The lookup reader borrows the index's groups and the decoded output for this fragment only.
    const fragment_reader = &self.lookup_reader.?;
    const groups = self.header().groups;
    fragment_reader.header.groups = groups;
    fragment_reader.reference_groups = groups;
    fragment_reader.decoded_arrays = output;
    defer {
        fragment_reader.header.groups = &.{};
        fragment_reader.reference_groups = &.{};
        fragment_reader.decoded_arrays = null;
    }
    var record = fragment_reader.readFragment(
        allocator,
        &input.interface,
        context.ancestors,
        entry.start,
        context.prefix.len,
        self.options.policy != .open_embedded,
        reuse_ancestors,
        .{ .kind = entry.kind, .id = entry.id },
    ) catch |err| {
        self.failure = fragment_reader.diagnostic();
        if (self.failure) |*report| report.translate(entry.start, length, context.prefix.len);
        return try self.inputError(&input, err);
    };
    errdefer record.deinit();
    if (record.value.node.end_offset > entry.end or
        (self.options.policy == .rebuild and
            (record.value.node.start_offset != entry.start or record.value.node.end_offset != entry.end))) return error.InvalidIndex;
    try self.checkSource();
    self.lookup_kind = entry.kind;
    return record;
}

const FragmentInput = struct {
    index: *const IndexedReader,
    prefix: []const u8,
    offset: u64,
    remaining: usize,
    suffix: []const u8,
    // `record_span_bytes` ends the span early: the source goes on past `remaining`.
    cut: bool = false,
    failure: ?Error = null,
    interface: std.Io.Reader,

    fn init(index: *const IndexedReader, prefix: []const u8, offset: u64, length: usize, suffix: []const u8, buffer: []u8) FragmentInput {
        return .{
            .index = index,
            .prefix = prefix,
            .offset = offset,
            .remaining = length,
            .suffix = suffix,
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *FragmentInput = @fieldParentPtr("interface", reader);
        if (self.failure != null) return error.ReadFailed;
        if (limit == .nothing) return 0;
        if (self.prefix.len != 0) {
            const n = try writer.write(limit.sliceConst(self.prefix));
            self.prefix = self.prefix[n..];
            return n;
        }
        if (self.remaining != 0) {
            const output = limit.min(.limited(self.remaining)).slice(try writer.writableSliceGreedy(1));
            self.index.readAt(output, self.offset) catch |err| {
                self.failure = err;
                return error.ReadFailed;
            };
            self.offset += output.len;
            self.remaining -= output.len;
            writer.advance(output.len);
            return output.len;
        }
        if (self.cut) {
            self.failure = error.LimitExceeded;
            return error.ReadFailed;
        }
        if (self.suffix.len != 0) {
            const n = try writer.write(limit.sliceConst(self.suffix));
            self.suffix = self.suffix[n..];
            return n;
        }
        return error.EndOfStream;
    }

    fn originalError(self: *const FragmentInput, err: Error) Error {
        return if (err == error.ReadFailed) self.failure orelse err else err;
    }
};

fn capture(self: *IndexedReader, err: Error, stage: Diagnostic.Stage, detail: Diagnostic.Detail) void {
    if (self.failure == null) self.failure = Diagnostic.init(err, .lookup_record, stage, detail);
}

fn limitError(self: *IndexedReader, name: Diagnostic.Limit, maximum: usize, needed: ?usize) Error!noreturn {
    self.capture(error.LimitExceeded, .index, .{ .limit = .{ .name = name, .maximum = maximum, .needed = needed } });
    return error.LimitExceeded;
}

fn attributeError(self: *IndexedReader, attribute: Diagnostic.Attribute) Error!noreturn {
    self.capture(error.MissingAttribute, .index, .{ .attribute = attribute });
    return error.MissingAttribute;
}

fn headerCopyError(self: *IndexedReader, err: owned.Error) Error!noreturn {
    self.capture(
        err,
        .metadata,
        if (err == error.LimitExceeded) .{
            .limit = .{ .name = .header_bytes, .maximum = self.options.reader.limits.header_bytes },
        } else .none,
    );
    return err;
}

fn inputError(self: *IndexedReader, input: *const FragmentInput, err: Error) Error!noreturn {
    const original = input.originalError(err);
    if (input.failure != null and err == error.ReadFailed) {
        // Reading a span fails with LimitExceeded only where the limit cut it.
        self.failure = Diagnostic.init(original, .lookup_record, .index, if (original == error.LimitExceeded) .{
            .limit = .{ .name = .record_span_bytes, .maximum = self.options.record_span_bytes },
        } else .none);
    }
    return original;
}

fn checkSource(self: *const IndexedReader) Error!void {
    try seekable.check(self.source, self.stamp);
}

fn readAt(self: *const IndexedReader, output: []u8, offset: u64) Error!void {
    try seekable.readAt(self.source, self.size, output, offset);
}

fn charge(self: *IndexedReader, bytes: usize) Error!void {
    if (bytes > self.remaining)
        return try self.limitError(.index_bytes, self.options.index_bytes, self.options.index_bytes - self.remaining +| bytes);
    self.remaining -= bytes;
}

fn alloc(self: *IndexedReader, bytes: usize) Error![]u8 {
    try self.charge(bytes);
    return self.arena.allocator().alloc(u8, bytes);
}

fn copy(self: *IndexedReader, bytes: []const u8) Error![]const u8 {
    const result = try self.alloc(bytes.len);
    @memcpy(result, bytes);
    return result;
}

fn kindIndex(kind: model.Kind) usize {
    return if (kind == .spectrum) 0 else 1;
}

// --- Tests ---

test "[regression] - [mzML index]: leaves the build reader's cursor on no input once the chromatogram list is found" {
    // An embedded index with a spectrum and a chromatogram: the chromatogram list is found by
    // reading on from the last spectrum, through an input that lives only for that step.
    const head = "<indexedmzML xmlns='http://psi.hupo.org/ms/mzml'><mzML xmlns='http://psi.hupo.org/ms/mzml'><run id='r'><spectrumList count='1'>";
    const spectrum = "<spectrum id='s' index='0' defaultArrayLength='0'/>";
    const between = "</spectrumList><chromatogramList count='1'>";
    const chromatogram = "<chromatogram id='c' index='0' defaultArrayLength='0'/>";
    const close = "</chromatogramList></run></mzML>";
    const document = head ++ spectrum ++ between ++ chromatogram ++ close ++ std.fmt.comptimePrint(
        "<indexList count='2'><index name='spectrum'><offset idRef='s'>{d}</offset></index>" ++
            "<index name='chromatogram'><offset idRef='c'>{d}</offset></index></indexList>" ++
            "<indexListOffset>{d}</indexListOffset><fileChecksum>0000000000000000000000000000000000000000</fileChecksum></indexedmzML>",
        .{ head.len, head.len + spectrum.len + between.len, head.len + spectrum.len + between.len + chromatogram.len + close.len },
    );
    const allocator = std.testing.allocator;
    var self: IndexedReader = .{
        .allocator = allocator,
        .arena = .init(allocator),
        .source = .{ .bytes = document },
        .options = .{},
        .size = document.len,
        .remaining = (Options{}).index_bytes,
    };
    defer self.deinit();
    var input = std.Io.Reader.fixed(document);
    var reader = try Engine.init(allocator, &input, .{ .payload = .skip });
    defer reader.deinit();
    _ = try reader.readHeader();
    try self.openEmbedded(&reader);
    try std.testing.expectEqual(@as(usize, 2), self.entryCount());
    try std.testing.expectEqual(model.Kind.chromatogram, self.entryAt(1).?.kind);
    // The step's input is gone; a cursor still pointing at it would read freed stack.
    try std.testing.expect(reader.cursor.source.reader == null);
}

test "[unit] - [mzML index]: an open index holds no read buffer, and a lookup takes one of its record's size" {
    const allocator = std.testing.allocator;
    const head = "<mzML xmlns='http://psi.hupo.org/ms/mzml'><run id='r'><spectrumList count='3'>";
    const long = "<spectrum id='long' index='1' defaultArrayLength='0'><!--" ++ @as([20_000]u8, @splat('c')) ++ "--></spectrum>";
    const longer = "<spectrum id='longer' index='2' defaultArrayLength='0'><!--" ++ @as([100_000]u8, @splat('c')) ++ "--></spectrum>";
    const document = head ++ "<spectrum id='short' index='0' defaultArrayLength='0'/>" ++ long ++ longer ++ "</spectrumList></run></mzML>";
    var index = try IndexedReader.build(allocator, .{ .bytes = document }, .{ .policy = .rebuild });
    defer index.deinit();
    // Its size follows the longest record looked up so far, up to BUFFER_BYTES.
    try std.testing.expectEqual(0, index.fragment_buffer.len);
    for ([_][]const u8{ "short", "long", "short", "longer", "long" }, [_]usize{ 4096, 32 * 1024, 32 * 1024, BUFFER_BYTES, BUFFER_BYTES }) |id, size| {
        var found = (try index.byId(allocator, id)).?;
        defer found.deinit();
        try std.testing.expectEqualStrings(id, found.value.id);
        try std.testing.expectEqual(size, index.fragment_buffer.len);
    }
}

test "[unit] - [mzML index]: a stored span gives back any two offsets of 48 bits" {
    const last = std.math.maxInt(u48);
    for ([_][2]u64{ .{ 0, 0 }, .{ 0, last }, .{ last, last }, .{ last - 1, last }, .{ 0x0123_4567_89ab, 0xfedc_ba98_7654 } }) |offsets|
        try std.testing.expectEqual(Stored.Span{ .start = offsets[0], .end = offsets[1] }, Stored.of(offsets[0], offsets[1]).span());
}
