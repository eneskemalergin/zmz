//! Finds single records by ID or position, in bytes or a regular file that must not change
//! meanwhile.
//!
//! Opening reads the header and the file's own index; a damaged or missing index is an error, never
//! a silent rebuild. Rebuilding is its own policy and reads the file once. A lookup reads one
//! record's bytes, parses them behind the saved opening tags of its ancestors, and returns a copy
//! that the caller owns. A failed one does not affect the next.
//!
//! An index must not be copied and serves one thread; a lookup made inside another returns
//! `InvalidState`.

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

pub const Source = seekable.Source;

pub const Policy = enum { rebuild, open_embedded };

pub const Options = struct {
    policy: Policy = .open_embedded,
    records: usize = 4_000_000,
    index_bytes: usize = 256 * 1024 * 1024,
    record_span_bytes: usize = 256 * 1024 * 1024,
    tail_bytes: usize = 64 * 1024,
    reader: StreamReader.Options = .{},
};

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
ids: [2]IdIndex = .{ .{}, .{} },
pending_id: std.ArrayList(u8) = .empty,
pending: ?IdIndex.Prepared = null,
entry_id: std.ArrayList(u8) = .empty,
chromatograms_first: bool = false,
metadata: ?owned.Header = null,
contexts: [2]?FragmentAncestors = .{ null, null },
counts: [2]usize = .{ 0, 0 },
lookup_reader: ?Engine = null,
fragment_buffer: []u8 = &.{},
active: bool = false,
lookup_kind: ?model.Kind = null,
failure: ?Diagnostic = null,

pub fn build(allocator: std.mem.Allocator, source: Source, options: Options) Error!IndexedReader {
    var failure: ?Diagnostic = null;
    return buildWithDiagnostic(allocator, source, options, &failure);
}

pub fn buildWithDiagnostic(allocator: std.mem.Allocator, source: Source, options: Options, failure: *?Diagnostic) Error!IndexedReader {
    failure.* = null;
    errdefer |err| {
        if (failure.* == null) failure.* = Diagnostic.init(err, .open_index, .index, .none);
        failure.*.?.operation = if (options.policy == .rebuild) .rebuild_index else .open_index;
    }
    if (options.policy == .open_embedded and options.tail_bytes == 0)
        return error.InvalidOptions;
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
    const buffer_bytes: usize = if (options.policy == .open_embedded) HEADER_BUFFER_BYTES else BUFFER_BYTES;
    const buffer: []u8 = if (source == .file) try allocator.alloc(u8, buffer_bytes) else &.{};
    defer allocator.free(buffer);
    var input: seekable.Stream = .init(source, buffer);
    var reader_options = options.reader;
    reader_options.payload = .skip;
    reader_options.retain_index = false;
    var reader = try Engine.init(allocator, input.reader(), reader_options);
    defer reader.deinit();
    errdefer if (self.failure == null) {
        self.failure = reader.diagnostic();
    };
    const source_header = try reader.readHeader();
    if (options.policy == .open_embedded and !source_header.indexed) return error.MissingIndex;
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
    self.entry_list.shrinkAndFree(allocator, self.entry_list.items.len);
    for (&self.ids) |*ids| ids.trim(allocator) catch |err| return try self.idError(err);
    self.metadata = owned.Header.init(
        allocator,
        source_header.*,
        .{ .bytes = options.reader.limits.header_bytes },
    ) catch |err| return try self.headerCopyError(err);
    try self.checkSource();
    return self;
}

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

pub fn entryCount(self: *const IndexedReader) usize {
    return self.entry_list.items.len;
}

pub fn entryAt(self: *IndexedReader, position: usize) ?Entry {
    if (position >= self.entry_list.items.len) return null;
    var entry = self.spanAt(position);
    entry.id = self.ids[kindIndex(entry.kind)].idAt(entry.ordinal, self.entry_id.allocatedSlice());
    return entry;
}

pub fn header(self: *const IndexedReader) *const model.Header {
    return &self.metadata.?.value;
}

pub fn diagnostic(self: *const IndexedReader) ?Diagnostic {
    return self.failure;
}

pub fn byId(self: *IndexedReader, allocator: std.mem.Allocator, id: []const u8) Error!?owned.Record {
    return self.lookup(allocator, .{ .id = id }, null);
}

pub fn at(self: *IndexedReader, allocator: std.mem.Allocator, kind: model.Kind, ordinal: usize) Error!?owned.Record {
    return self.lookup(allocator, .{ .ordinal = .{ .kind = kind, .ordinal = ordinal } }, null);
}

pub fn byIdDecoded(self: *IndexedReader, allocator: std.mem.Allocator, id: []const u8, output: *DecodedArrays) Error!?owned.Record {
    return self.lookup(allocator, .{ .id = id }, output);
}

pub fn atDecoded(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    kind: model.Kind,
    ordinal: usize,
    output: *DecodedArrays,
) Error!?owned.Record {
    return self.lookup(allocator, .{ .ordinal = .{ .kind = kind, .ordinal = ordinal } }, output);
}

const BUFFER_BYTES = 64 * 1024;
const HEADER_BUFFER_BYTES = 32 * 1024;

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

fn entryId(self: *IndexedReader, kind: model.Kind, id: []const u8) Error!void {
    if (self.entry_list.items.len == self.options.records) return try self.limitError(.records, self.options.records, null);
    const prepared = self.ids[kindIndex(kind)].prepare(id);
    try self.charge(@sizeOf(Stored) + 16 + prepared.length);
    self.pending_id.clearRetainingCapacity();
    try self.pending_id.appendSlice(self.allocator, id);
    self.pending = prepared;
}

fn addEntry(self: *IndexedReader, kind: model.Kind, start: u64, end: u64) Error!void {
    const k = kindIndex(kind);
    if (self.entry_list.items.len == 0) self.chromatograms_first = kind == .chromatogram;
    try self.entry_list.ensureUnusedCapacity(self.allocator, 1);
    try self.entry_id.ensureTotalCapacity(self.allocator, @max(self.ids[k].longest, self.pending_id.items.len));
    self.ids[k].add(self.allocator, self.pending_id.items, self.pending.?) catch |err| return try self.idError(err);
    self.pending = null;
    self.entry_list.appendAssumeCapacity(.of(start, end));
    self.counts[k] += 1;
}

const SAMPLE = 16;

fn expectEntries(self: *IndexedReader, k: usize, more: u64) Error!void {
    const room = self.options.records - self.entry_list.items.len;
    const expected = @min(more, room, self.remaining / (@sizeOf(Stored) + 16));
    try self.entry_list.ensureTotalCapacityPrecise(self.allocator, self.entry_list.items.len + expected);
    self.ids[k].expect(self.allocator, expected) catch |err| return try self.idError(err);
}

fn captureAncestors(self: *IndexedReader, reader: *Engine, k: usize) Error!FragmentAncestors {
    const current_scopes = reader.scopes[0..reader.scope_count];
    var scopes: [4]Engine.Scope = undefined;
    @memcpy(scopes[0..current_scopes.len], current_scopes);
    scopes[0].start = 0;
    scopes[current_scopes.len] = reader.list_scopes[k].?;
    const count = current_scopes.len + 1;
    var length: usize = 0;
    for (scopes[0..count]) |scope| length += scope.end - scope.start;
    const prefix = try self.alloc(length);
    var position: usize = 0;
    for (scopes[0..count]) |scope| {
        const size = scope.end - scope.start;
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
    defer self.releaseFragmentBuffer();
    const scopes = reader.scopes[0..reader.scope_count];
    const prefix_len = scopes[0].end;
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
    const trailer_len = self.size - start;
    if (trailer_len > self.options.index_bytes) return try self.limitError(.index_bytes, self.options.index_bytes, trailer_len);
    var input = FragmentInput.init(self, prefix, start, trailer_len, &.{}, try self.fragmentBuffer(prefix_len + trailer_len));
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
        try self.findChromatogramList(reader);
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

fn findChromatogramList(self: *IndexedReader, reader: *Engine) Error!void {
    if (reader.active_list != .spectrum_list) return error.InvalidIndex;
    if (self.counts[0] == 0) {
        return reader.finishEmptySpectrumList() catch |err| switch (err) {
            error.InvalidStructure => {
                self.capture(error.InvalidIndex, .index, .none);
                return error.InvalidIndex;
            },
            else => |other| return other,
        };
    }
    const last = self.entry_list.items[self.counts[0] - 1].span();
    const context = self.contexts[0] orelse return error.InvalidIndex;
    const span = last.end - last.start;
    if (span > self.options.record_span_bytes) return try self.limitError(.record_span_bytes, self.options.record_span_bytes, span);
    const buffer = try self.fragmentBuffer(context.prefix.len + span);
    var fragment = FragmentInput.init(self, context.prefix, last.start, span, &.{}, buffer);
    reader.resumeFollowingList(&fragment.interface, context.ancestors, last.start, context.prefix.len) catch |err| {
        self.failure = reader.diagnostic();
        if (self.failure) |*report| report.translate(last.start, span, context.prefix.len);
        return try self.inputError(&fragment, err);
    };
}

fn findIndex(self: *IndexedReader, prefix: []const u8, endian: ?std.builtin.Endian) Error!?u64 {
    const prefix_len = prefix.len;
    const tail = try self.allocator.alloc(u8, @min(self.size, self.options.tail_bytes));
    defer self.allocator.free(tail);
    const tail_start = self.size - tail.len;
    try self.readAt(tail, tail_start);
    var search_end = tail.len;
    var trailer_options = self.options.reader;
    trailer_options.limits = self.trailerLimits();
    var work: usize = tail.len *| TAIL_WORK;
    while (work != 0) {
        const start = offsetTag(tail[0..search_end], endian, &work) orelse break;
        search_end = start;
        const physical_start = tail_start + start;
        if (physical_start < prefix_len) continue;
        if (!footerShape(tail, start, endian, &work)) continue;
        const length = prefix_len + tail.len - start;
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
        self.capture(err, if (cursor.failure != null and err != error.InvalidIndex) .xml else .index, Diagnostic.xmlDetail(&cursor));
        self.failure.?.location = .{ .input_event = cursor.offset };
        self.failure.?.translate(index_start, self.size - index_start, prefix_length);
    }
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.allocator);
    try cursor.advance(false);
    _ = try indexStart(&cursor, .indexed_mzml);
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
    if (self.counts[0] != 0 and self.counts[1] != 0 and self.chromatograms_first) {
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
        end = before;
    }
    return null;
}

const TAIL_WORK = 8;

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
    work: *usize,

    fn width(self: *const FooterShape) usize {
        return if (self.endian != null) 2 else 1;
    }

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

    fn skipPast(self: *FooterShape, end: []const u8) bool {
        while (self.peek(0) != null) : (self.skip(1)) {
            if (self.startsWith(end)) {
                self.skip(end.len);
                return true;
            }
        }
        return false;
    }

    fn space(self: *FooterShape) bool {
        while (self.peek(0)) |unit| {
            if (unit == ' ' or unit == '\t' or unit == '\r' or unit == '\n') {
                self.skip(1);
            } else if (self.startsWith("<!--")) {
                self.skip(4);
                if (!self.skipPast("-->")) return false;
            } else if (self.startsWith("<?")) {
                self.skip(2);
                if (!self.skipPast("?>")) return false;
            } else break;
        }
        return true;
    }

    fn element(self: *FooterShape, name: []const u8) bool {
        switch (self.tag(false, name)) {
            .none => return false,
            .empty => return true,
            .open => {},
        }
        while (self.peek(0)) |unit| : (self.skip(1)) if (unit == '<') break;
        return self.tag(true, name) != .none;
    }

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
    try self.readAt(signature[0..@min(4, self.size)], 0);
    return if (signature[0] == 0xff or (signature[0] == '<' and signature[1] == 0))
        .little
    else if (signature[0] == 0xfe or (signature[0] == 0 and signature[1] == '<'))
        .big
    else
        null;
}

const Target = union(enum) { id: []const u8, ordinal: struct { kind: model.Kind, ordinal: usize } };

fn lookup(self: *IndexedReader, allocator: std.mem.Allocator, target: Target, output: ?*DecodedArrays) Error!?owned.Record {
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
    const span = entry.end - entry.start;
    const maximum = self.options.record_span_bytes;
    const open_end = self.options.policy == .open_embedded and position + 1 == self.entry_list.items.len;
    if (span > maximum and !open_end) return try self.limitError(.record_span_bytes, maximum, span);
    const length = @min(span, maximum);
    const buffer = try self.fragmentBuffer(context.prefix.len + length + context.suffix.len);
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
        self.lookup_reader.?.cursor.detachFragment();
    }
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

noinline fn idError(self: *IndexedReader, err: IdIndex.AddError) Error!noreturn {
    if (err == error.LimitExceeded) return self.limitError(.id_search, text_table.MAX_STEPS, null);
    return err;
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
