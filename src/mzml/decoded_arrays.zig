//! The decoded arrays of one record: from reads that decode (`nextDecodedRecord`, `byIdDecoded`,
//! and the like), from records that kept their text, and from text read as events.
//!
//! Buffers are used again from record to record, so slices last until the next decode into this
//! owner, `reset`, or `deinit`, and results show only once the whole record succeeds. While a read
//! decodes into an owner, its decode calls return `InvalidState` and `reset` does nothing. It must
//! not be copied. Every pipeline but Zstandard decodes as the text arrives, and an error in the
//! text comes before one in the bytes it holds.
//!
//! Internal, for the readers: `beginArray`, `decodeText`, `addRole`, `complete`, `busy`, and
//! `failure`; for `zmz.imzml`: `beginValues`, `payloadScratch`, `releaseScratch`, `decodeRetained`,
//! and `snapshotRanges`.

const std = @import("std");
const cv = @import("../cv/source.zig");
const arrays = @import("../binary/arrays.zig");
const base64 = @import("../binary/base64.zig");
const numpress = @import("../binary/numpress.zig");
const zlib = @import("../binary/zlib.zig");
const zstd = @import("../binary/zstd.zig");
const model = @import("model.zig");
const Diagnostic = @import("diagnostic.zig");

const DecodedArrays = @This();

pub const Error = model.EncodingError || cv.ValueError || arrays.DecodeError || std.mem.Allocator.Error ||
    base64.Decoder.Error || numpress.Decoder.Error || zlib.Decompressor.Error ||
    error{ LimitExceeded, InvalidState, MissingAttribute, PayloadNotRetained };
pub const Values = arrays.Values;
pub const Array = struct {
    source_position: usize,
    encoding: model.Encoding,
    role: ?model.ArrayRole,
    values: Values,
    text: base64.Counts,
};

pub const Options = struct {
    array_bytes: usize = 192 * 1024 * 1024,
    record_array_bytes: usize = 512 * 1024 * 1024,
    numpress_precision: enum { decoded, declared } = .decoded,
};

allocator: std.mem.Allocator,
options: Options,
outputs: std.ArrayList(Output) = .empty,
window: std.ArrayList(u8) = .empty,
decompressor: ?zlib.Decompressor = null,
zstd_decoder: ?zstd.Decoder = null,
gathered: std.ArrayList(u8) = .empty,
unpacked: std.ArrayList(u8) = .empty,
count: usize = 0,
record_bytes: usize = 0,
held_bytes: usize = 0,
ranges: std.ArrayList(Range) = .empty,
ready: bool = false,
decoder: base64.Decoder = undefined,
values: numpress.Decoder = undefined,
deferred: ?numpress.Decoder.Error = null,
failure: ?struct { stage: Diagnostic.Stage, detail: Diagnostic.Detail = .none } = null,
report: ?Diagnostic = null,
position: usize = 0,
busy: bool = false,

pub fn init(allocator: std.mem.Allocator, options: Options) DecodedArrays {
    return .{ .allocator = allocator, .options = options };
}

pub fn deinit(self: *DecodedArrays) void {
    for (self.outputs.items) |*output| output.words.deinit(self.allocator);
    self.outputs.deinit(self.allocator);
    self.ranges.deinit(self.allocator);
    self.window.deinit(self.allocator);
    self.gathered.deinit(self.allocator);
    self.unpacked.deinit(self.allocator);
    if (self.decompressor) |*decompressor| decompressor.deinit();
    if (self.zstd_decoder) |*decoder| decoder.deinit();
    self.* = undefined;
}

pub fn reset(self: *DecodedArrays) void {
    if (self.busy) return;
    self.count = 0;
    self.record_bytes = 0;
    self.ready = false;
    self.failure = null;
}

pub fn len(self: *const DecodedArrays) usize {
    return if (self.ready) self.count else 0;
}

pub fn get(self: *const DecodedArrays, position: usize) ?Array {
    if (position >= self.len()) return null;
    const output = &self.outputs.items[position];
    return .{
        .source_position = output.source_position,
        .encoding = output.encoding,
        .role = output.role,
        .values = switch (output.primitive()) {
            inline else => |kind| .of(kind.Type(), output.values(kind.Type())),
        },
        .text = output.text,
    };
}

pub fn decodeRecord(self: *DecodedArrays, record: model.Record, groups: []const cv.Group) Error!void {
    return self.decodeNodes(record.binaryArrays(), record.default_array_length, groups);
}

pub fn decodeArray(self: *DecodedArrays, node: model.Node, default_length: ?usize, groups: []const cv.Group) Error!Values {
    try self.decodeNodes(&.{node}, default_length, groups);
    return self.get(0).?.values;
}

pub fn decodeArrayText(self: *DecodedArrays, encoding: model.Encoding, length: usize, source: anytype) !Values {
    if (self.busy) return error.InvalidState;
    self.report = null;
    self.reset();
    errdefer self.reset();
    self.busy = true;
    defer self.busy = false;
    errdefer |err| self.keepReport(err);
    self.position = 0;
    try self.beginArrayWith(encoding, length, 0);
    try self.decodeText(source);
    self.complete();
    return self.get(0).?.values;
}

pub fn diagnostic(self: *const DecodedArrays) ?Diagnostic {
    return self.report;
}

pub fn beginArray(
    self: *DecodedArrays,
    node: model.Node,
    default_length: ?usize,
    groups: []const cv.Group,
    source_position: usize,
) Error!void {
    errdefer |err| if (self.failure == null) {
        self.failure = .{ .stage = .array, .detail = switch (@as(anyerror, err)) {
            error.MissingAttribute, error.EmptyValue, error.InvalidValue, error.Overflow => .{ .attribute = .array_length },
            else => .none,
        } };
    };
    const array = try model.BinaryArray.init(node, default_length, groups);
    try self.beginArrayWith(array.encoding, array.length, source_position);
    self.outputs.items[self.count - 1].role = try model.arrayRole(node, groups);
}

pub fn decodeText(self: *DecodedArrays, source: anytype) !void {
    if (self.count == 0) return error.InvalidState;
    const output = &self.outputs.items[self.count - 1];
    switch (output.encoding.pipeline.compression()) {
        .zlib => try self.decompressText(source),
        .zstd => try self.gatherText(source),
        .none => {
            while (try source.next()) |bytes| try self.text(bytes);
            try self.finishArray();
        },
    }
    if (self.options.numpress_precision == .declared and output.encoding.pipeline.isNumpress() and output.encoding.primitive == .float32) {
        const wide = output.values(f64);
        const narrow = std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(output.words.items))[0..output.length];
        for (narrow, 0..) |*value, i| value.* = @floatCast(wide[i]);
        output.narrowed = true;
        output.bytes = output.length * @sizeOf(f32);
    }
}

pub fn complete(self: *DecodedArrays) void {
    self.ready = true;
}

pub fn addRole(self: *DecodedArrays, role: model.ArrayRole) void {
    const held = &self.outputs.items[self.count - 1].role.?;
    if (@intFromEnum(role) < @intFromEnum(held.*)) held.* = role;
}

pub fn beginValues(
    self: *DecodedArrays,
    encoding: model.Encoding,
    length: usize,
    role: model.ArrayRole,
    source_position: usize,
) Error![]u8 {
    self.position = source_position;
    try self.beginArrayWith(.{ .primitive = encoding.primitive, .pipeline = .none }, length, source_position);
    const output = &self.outputs.items[self.count - 1];
    output.encoding = encoding;
    output.role = role;
    output.text = .{};
    return std.mem.sliceAsBytes(output.words.items)[0..output.bytes];
}

pub fn payloadScratch(self: *DecodedArrays, bytes: usize) Error![]u8 {
    if (bytes > self.options.array_bytes) return self.limitError(.array_bytes, self.options.array_bytes, bytes);
    self.gathered.clearRetainingCapacity();
    try self.gathered.ensureTotalCapacityPrecise(self.allocator, bytes);
    self.gathered.items.len = bytes;
    return self.gathered.items;
}

pub fn releaseScratch(self: *DecodedArrays) void {
    if (self.gathered.capacity > RETAINED_BYTES) self.gathered.clearAndFree(self.allocator);
}

pub fn snapshotRanges(self: *DecodedArrays) std.mem.Allocator.Error!void {
    self.ranges.clearRetainingCapacity();
    try self.ranges.ensureTotalCapacity(self.allocator, self.outputs.items.len + 3);
    for ([_][]u8{ self.window.allocatedSlice(), self.gathered.allocatedSlice(), self.unpacked.allocatedSlice() }) |buffer|
        self.addRange(buffer);
    for (self.outputs.items) |output| self.addRange(std.mem.sliceAsBytes(output.words.allocatedSlice()));
    std.mem.sort(Range, self.ranges.items, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.start < b.start;
        }
    }.less);
}

pub fn decodeRetained(
    self: *DecodedArrays,
    node: model.Node,
    default_length: ?usize,
    groups: []const cv.Group,
    source_position: usize,
) Error!void {
    self.position = source_position;
    const retained = if (node.child(.binary)) |binary| binary.text else null;
    if (retained) |bytes| if (self.ownsBytes(bytes)) return error.OverlappingBuffers;
    try self.beginArray(node, default_length, groups, source_position);
    var source = RetainedText{ .text = retained orelse return error.PayloadNotRetained };
    try self.decodeText(&source);
}

const RETAINED_BYTES = 1024 * 1024;

const WINDOW = 64 * 1024;

fn decodeNodes(self: *DecodedArrays, nodes: []const model.Node, default_length: ?usize, groups: []const cv.Group) Error!void {
    if (self.busy) return error.InvalidState;
    self.report = null;
    self.reset();
    errdefer self.reset();
    self.busy = true;
    defer self.busy = false;
    errdefer |err| self.keepReport(err);
    try self.snapshotRanges();
    for (nodes, 0..) |node, position| try self.decodeRetained(node, default_length, groups, position);
    self.complete();
}

const Range = struct { start: usize, end: usize };

fn addRange(self: *DecodedArrays, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const start = @intFromPtr(bytes.ptr);
    self.ranges.appendAssumeCapacity(.{ .start = start, .end = start + bytes.len });
}

fn ownsBytes(self: *const DecodedArrays, bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    const start = @intFromPtr(bytes.ptr);
    const ranges = self.ranges.items;
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (ranges[mid].end <= start) low = mid + 1 else high = mid;
    }
    return low < ranges.len and ranges[low].start < start + bytes.len;
}

fn keepReport(self: *DecodedArrays, err: anyerror) void {
    const stage: Diagnostic.Stage = if (self.failure) |failure| failure.stage else .array;
    const detail: Diagnostic.Detail = if (self.failure) |failure| failure.detail else .none;
    var report = Diagnostic.initAny(err, .decode_array, stage, detail);
    report.element = .binary_data_array;
    report.array_position = self.position;
    self.report = report;
}

const RetainedText = struct {
    text: ?[]const u8,

    pub fn next(self: *RetainedText) error{}!?[]const u8 {
        defer self.text = null;
        return self.text;
    }
};

fn text(self: *DecodedArrays, bytes: []const u8) Error!void {
    errdefer if (self.failure == null) {
        self.failure = .{ .stage = .base64 };
    };
    const pipeline = self.outputs.items[self.count - 1].encoding.pipeline;
    if (pipeline.isNumpress()) return self.numpressText(bytes);
    self.decoder.update(bytes) catch |err| {
        if (err != error.OutputTooSmall) return err;
        self.failure = .{ .stage = .array };
        return error.DecodedSizeMismatch;
    };
}

fn limitError(self: *DecodedArrays, name: Diagnostic.Limit, maximum: usize, needed: usize) error{LimitExceeded} {
    self.failure = .{ .stage = .array, .detail = .{ .limit = .{ .name = name, .maximum = maximum, .needed = needed } } };
    return error.LimitExceeded;
}

fn numpressText(self: *DecodedArrays, bytes: []const u8) Error!void {
    const piece = base64.Decoder.pieceFor(WINDOW);
    var rest = bytes;
    while (rest.len != 0) {
        const part = rest[0..@min(rest.len, piece)];
        try self.decoder.update(part);
        self.feed(self.decoder.take());
        rest = rest[part.len..];
    }
}

fn feed(self: *DecodedArrays, bytes: []const u8) void {
    if (self.deferred != null) return;
    self.values.update(bytes) catch |err| {
        self.deferred = err;
    };
}

fn beginArrayWith(self: *DecodedArrays, encoding: model.Encoding, length: usize, source_position: usize) Error!void {
    errdefer if (self.failure == null) {
        self.failure = .{ .stage = .array };
    };
    if (self.count == self.outputs.items.len) try self.outputs.append(self.allocator, .{});
    const output = &self.outputs.items[self.count];
    self.count += 1;
    output.source_position = source_position;
    output.encoding = encoding;
    output.role = null;
    output.narrowed = false;
    output.length = 0;
    output.bytes = 0;
    const bytes = std.math.mul(usize, length, output.primitive().size()) catch return error.LengthOverflow;
    if (bytes > self.options.array_bytes) return self.limitError(.array_bytes, self.options.array_bytes, bytes);
    const words = bytes / 8 + @intFromBool(bytes % 8 != 0);
    const whole = words *| 8;
    const record_bytes = self.record_bytes +| whole;
    if (record_bytes > self.options.record_array_bytes)
        return self.limitError(.record_array_bytes, self.options.record_array_bytes, record_bytes);
    const slot_bytes = output.words.capacity * 8;
    if (slot_bytes < whole) {
        self.held_bytes -= slot_bytes;
        output.words.clearAndFree(self.allocator);
        if (self.held_bytes +| whole > self.options.record_array_bytes) {
            for (self.outputs.items[self.count..]) |*slot| {
                self.held_bytes -= slot.words.capacity * 8;
                slot.words.clearAndFree(self.allocator);
            }
        }
        if (self.held_bytes +| whole > self.options.record_array_bytes) {
            for (self.outputs.items[0 .. self.count - 1]) |*slot| {
                const before = slot.words.capacity;
                if (before == slot.words.items.len) continue;
                slot.words.shrinkAndFree(self.allocator, slot.words.items.len);
                self.held_bytes -= (before - slot.words.capacity) * 8;
            }
        }
        try output.words.ensureTotalCapacityPrecise(self.allocator, words);
        self.held_bytes += whole;
    }
    output.words.items.len = words;
    self.record_bytes = record_bytes;
    output.length = length;
    output.bytes = bytes;
    const pipeline = encoding.pipeline;
    if (pipeline.hasZstd()) {
        self.decoder = base64.Decoder.init(&.{});
        return;
    }
    if (pipeline != .none) {
        try self.window.ensureTotalCapacityPrecise(self.allocator, WINDOW);
        self.window.items.len = WINDOW;
    }
    if (pipeline.transform()) |transform| {
        self.values = numpress.Decoder.initExact(transform, output.values(f64));
        self.deferred = null;
    }
    self.decoder = base64.Decoder.init(if (pipeline == .none) std.mem.sliceAsBytes(output.words.items)[0..bytes] else self.window.items);
}

fn finishArray(self: *DecodedArrays) Error!void {
    const counts = self.decoder.finish() catch |err| {
        self.failure = .{ .stage = .base64 };
        return err;
    };
    const output = &self.outputs.items[self.count - 1];
    output.text = counts;
    errdefer |err| {
        self.failure = .{ .stage = .array };
        if (err == error.DecodedSizeMismatch and output.encoding.pipeline == .none)
            self.failure.?.detail = .{ .size = .{ .expected = output.bytes, .actual = counts.decoded_bytes, .unit = .bytes } };
    }
    if (output.encoding.pipeline.isNumpress()) return self.finishNumpress();
    if (counts.decoded_bytes != output.bytes) return error.DecodedSizeMismatch;
}

fn finishNumpress(self: *DecodedArrays) Error!void {
    if (self.deferred) |err| return err;
    _ = try self.values.finish();
}

fn decompressText(self: *DecodedArrays, source: anytype) !void {
    const output = &self.outputs.items[self.count - 1];
    var input = Base64Input(@TypeOf(source)).init(source, self.window.items);
    if (!output.encoding.pipeline.isNumpress()) {
        input.fill();
        if (input.failure) |err| return input.fail(self, err);
        if (input.ended) return self.decompressWhole(output, input.reader.buffered(), input.decoder.counts);
    }
    if (self.decompressor == null) self.decompressor = try zlib.Decompressor.init(self.allocator);
    const decompressor = &self.decompressor.?;
    decompressor.startReader(&input.reader);
    var short: ?usize = null;
    const inflated = self.decompressInto(decompressor, output, &short);
    if (input.failure) |err| return input.fail(self, err);
    input.drain() catch |err| return input.fail(self, err);
    output.text = input.decoder.counts;
    inflated catch |err| {
        self.failure = .{ .stage = .array, .detail = output.shortDetail(short) };
        return err;
    };
    if (output.encoding.pipeline.isNumpress()) {
        errdefer self.failure = .{ .stage = .array };
        return self.finishNumpress();
    }
}

fn growCapped(list: *std.ArrayList(u8), allocator: std.mem.Allocator, needed: usize, cap: usize) !void {
    if (list.capacity >= needed) return;
    try list.ensureTotalCapacityPrecise(allocator, @max(needed, @min(std.ArrayList(u8).growCapacity(needed), cap)));
}

fn gatherText(self: *DecodedArrays, source: anytype) !void {
    const output = &self.outputs.items[self.count - 1];
    self.gathered.clearRetainingCapacity();
    defer {
        self.releaseScratch();
        if (self.unpacked.capacity > RETAINED_BYTES) self.unpacked.clearAndFree(self.allocator);
    }
    while (try source.next()) |bytes| {
        const room = @min(bytes.len / 4 * 3 + 3, (self.options.array_bytes -| self.gathered.items.len) +| 1);
        try growCapped(&self.gathered, self.allocator, self.gathered.items.len + room, self.options.array_bytes +| 1);
        self.decoder.retarget(self.gathered.unusedCapacitySlice()[0..room]);
        self.decoder.update(bytes) catch |err| {
            if (err != error.OutputTooSmall) {
                self.failure = .{ .stage = .base64 };
                return err;
            }
            return self.limitError(.array_bytes, self.options.array_bytes, self.gathered.items.len +| room +| 1);
        };
        self.gathered.items.len += self.decoder.take().len;
        if (self.gathered.items.len > self.options.array_bytes)
            return self.limitError(.array_bytes, self.options.array_bytes, self.gathered.items.len);
    }
    output.text = self.decoder.finish() catch |err| {
        self.failure = .{ .stage = .base64 };
        return err;
    };
    errdefer if (self.failure == null) {
        self.failure = .{ .stage = .array };
    };
    const pipeline = output.encoding.payloadPipeline(output.length, output.text.significant_bytes == 0);
    const wire = self.gathered.items;
    if (pipeline == .none) {
        const bytes = std.mem.sliceAsBytes(output.words.items)[0..output.bytes];
        if (wire.len != bytes.len) {
            self.failure = .{ .stage = .array, .detail = .{ .size = .{ .expected = output.bytes, .actual = wire.len, .unit = .bytes } } };
            return error.DecodedSizeMismatch;
        }
        return @memcpy(bytes, wire);
    }
    if (self.zstd_decoder == null) self.zstd_decoder = try zstd.Decoder.init(self.allocator);
    const decoder = &self.zstd_decoder.?;
    if (pipeline.isShuffled()) return self.unshuffleGathered(output, decoder);
    if (pipeline.isNumpress()) {
        const bound = try arrays.wireBound(f64, output.length, pipeline);
        try growCapped(&self.unpacked, self.allocator, bound, self.options.array_bytes);
        self.unpacked.items.len = bound;
    }
    switch (output.encoding.decodedPrimitive()) {
        inline else => |kind| arrays.decodeWireWith(
            kind.Type(),
            output.values(kind.Type()),
            wire,
            pipeline,
            self.unpacked.items,
            decoder,
        ) catch |err| {
            const short = if (err == error.DecodedSizeMismatch and pipeline == .zstd)
                if (decoder.decode(std.mem.sliceAsBytes(output.words.items)[0..output.bytes], wire)) |decoded| decoded.len else |_| null
            else
                null;
            self.failure = .{ .stage = .array, .detail = output.shortDetail(short) };
            return err;
        },
    }
}

fn unshuffleGathered(self: *DecodedArrays, output: *Output, decoder: *zstd.Decoder) Error!void {
    const bytes = std.mem.sliceAsBytes(output.words.items)[0..output.bytes];
    const planes = decoder.decode(bytes, self.gathered.items) catch |err| {
        self.failure = .{ .stage = .array };
        return if (err == error.OutputTooSmall) error.DecodedSizeMismatch else err;
    };
    if (planes.len != bytes.len) {
        self.failure = .{ .stage = .array, .detail = output.shortDetail(planes.len) };
        return error.DecodedSizeMismatch;
    }
    self.gathered.clearRetainingCapacity();
    try growCapped(&self.gathered, self.allocator, bytes.len, self.options.array_bytes);
    self.gathered.appendSliceAssumeCapacity(bytes);
    switch (output.encoding.primitive.size()) {
        inline 4, 8 => |width| try arrays.unshuffle(width, bytes, self.gathered.items),
        else => unreachable,
    }
}

fn decompressWhole(self: *DecodedArrays, output: *Output, wire: []const u8, counts: base64.Counts) Error!void {
    output.text = counts;
    const pipeline = output.encoding.payloadPipeline(output.length, counts.significant_bytes == 0);
    switch (output.primitive()) {
        inline else => |kind| arrays.decodeWire(kind.Type(), output.values(kind.Type()), wire, pipeline, &.{}) catch |err| {
            const bytes = std.mem.sliceAsBytes(output.words.items)[0..output.bytes];
            const short = if (err == error.DecodedSizeMismatch and pipeline == .zlib)
                if (zlib.decompress(bytes, wire)) |inflated| inflated.len else |_| null
            else
                null;
            self.failure = .{ .stage = .array, .detail = output.shortDetail(short) };
            return err;
        },
    }
}

fn decompressInto(self: *DecodedArrays, decompressor: *zlib.Decompressor, output: *Output, short: *?usize) Error!void {
    if (output.encoding.pipeline.isNumpress()) {
        const bound = try arrays.wireBound(f64, output.length, output.encoding.pipeline);
        var total: usize = 0;
        while (true) {
            const piece = try decompressor.next(bound - total + 1) orelse return;
            total += piece.len;
            if (total > bound) return error.DecodedSizeMismatch;
            self.feed(piece);
        }
    }
    const bytes = std.mem.sliceAsBytes(output.words.items)[0..output.bytes];
    const length = if (try decompressor.read(bytes)) |piece| piece.len else 0;
    if (length != bytes.len) {
        short.* = length;
        return error.DecodedSizeMismatch;
    }
    var extra: [1]u8 = undefined;
    if (try decompressor.read(&extra) != null) return error.DecodedSizeMismatch;
}

fn Base64Input(comptime Source: type) type {
    const SourceError = @typeInfo(@typeInfo(@TypeOf(std.meta.Child(Source).next)).@"fn".return_type.?).error_union.error_set;
    return struct {
        const Self = @This();
        const Failure = SourceError || base64.Decoder.Error;

        reader: std.Io.Reader,
        source: Source,
        decoder: base64.Decoder,
        pending: []const u8 = &.{},
        ended: bool = false,
        failure: ?Failure = null,
        base64_failed: bool = false,

        const vtable: std.Io.Reader.VTable = .{ .stream = stream };

        fn init(source: Source, window: []u8) Self {
            return .{
                .reader = .{ .vtable = &vtable, .buffer = window, .seek = 0, .end = 0 },
                .source = source,
                .decoder = base64.Decoder.init(&.{}),
            };
        }

        fn stream(r: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            try @as(*Self, @alignCast(@fieldParentPtr("reader", r))).produce();
            return 0;
        }

        fn produce(self: *Self) error{ EndOfStream, ReadFailed }!void {
            const r = &self.reader;
            if (self.failure != null) return error.ReadFailed;
            if (r.seek != 0) {
                std.mem.copyForwards(u8, r.buffer[0 .. r.end - r.seek], r.buffer[r.seek..r.end]);
                r.end -= r.seek;
                r.seek = 0;
            }
            const before = r.end;
            while (r.end == before) {
                if (self.ended) return error.EndOfStream;
                if (self.pending.len == 0) {
                    const next = self.source.next() catch |err| return self.stop(err, false);
                    self.pending = next orelse {
                        _ = self.decoder.finish() catch |err| return self.stop(err, true);
                        self.ended = true;
                        continue;
                    };
                    continue;
                }
                const room = r.buffer.len - r.end;
                if (room < 6) return;
                const part = self.pending[0..@min(self.pending.len, base64.Decoder.pieceFor(room))];
                self.decoder.retarget(r.buffer[r.end..]);
                self.decoder.update(part) catch |err| return self.stop(err, true);
                r.end += self.decoder.take().len;
                self.pending = self.pending[part.len..];
            }
        }

        fn stop(self: *Self, err: Failure, from_base64: bool) error{ReadFailed} {
            self.failure = err;
            self.base64_failed = from_base64;
            return error.ReadFailed;
        }

        fn fill(self: *Self) void {
            const r = &self.reader;
            while (!self.ended and self.failure == null and r.buffer.len - r.end >= 6) self.produce() catch return;
        }

        fn drain(self: *Self) Failure!void {
            while (true) {
                self.reader.seek = self.reader.end;
                self.produce() catch |err| switch (err) {
                    error.EndOfStream => return,
                    error.ReadFailed => return self.failure.?,
                };
            }
        }

        fn fail(self: *const Self, owner: *DecodedArrays, err: Failure) Failure {
            if (self.base64_failed and owner.failure == null) owner.failure = .{ .stage = .base64 };
            return err;
        }
    };
}

const Output = struct {
    words: std.ArrayList(u64) = .empty,
    source_position: usize = 0,
    encoding: model.Encoding = undefined,
    role: ?model.ArrayRole = null,
    narrowed: bool = false,
    length: usize = 0,
    bytes: usize = 0,
    text: base64.Counts = .{},

    fn shortDetail(self: *const Output, short: ?usize) Diagnostic.Detail {
        const actual = short orelse return .none;
        return .{ .size = .{ .expected = self.bytes, .actual = actual, .unit = .bytes } };
    }

    fn primitive(self: *const Output) model.Primitive {
        return if (self.narrowed) .float32 else self.encoding.decodedPrimitive();
    }

    fn values(self: *const Output, comptime T: type) []T {
        return std.mem.bytesAsSlice(T, std.mem.sliceAsBytes(self.words.items))[0..self.length];
    }
};

// --- Tests ---

test "[unit] - [mzML decoded arrays]: the window for compressed text is allocated at its fixed size" {
    var output = DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    for ([_]arrays.Pipeline{ .none, .zlib, .linear, .zlib }) |pipeline| {
        const before = output.window.capacity;
        try output.beginArrayWith(.{ .primitive = .float64, .pipeline = pipeline }, 3, 0);
        try std.testing.expectEqual(if (pipeline == .none) before else WINDOW, output.window.capacity);
    }
}

test "[failure] - [mzML decoded arrays]: refuses text before its array and leaves a limit-stopped array empty" {
    const int32 = cv.Entry{ .cv = .{ .accession = .{ .raw = "MS:1000519" }, .name = "32-bit integer" } };
    const plain = cv.Entry{ .cv = .{ .accession = .{ .raw = "MS:1000576" }, .name = "no compression" } };
    const node: model.Node = .{
        .kind = .binary_data_array,
        .params = &.{ int32, plain },
        .children = &.{.{ .kind = .binary, .text = "QUFBQUFBQUE=" }},
    };
    const Empty = struct {
        fn next(_: *@This()) error{}!?[]const u8 {
            return null;
        }
    };
    var output = DecodedArrays.init(std.testing.allocator, .{ .array_bytes = 64 });
    defer output.deinit();
    var empty: Empty = .{};
    try std.testing.expectError(error.InvalidState, output.decodeText(&empty));
    try std.testing.expectError(error.LimitExceeded, output.beginArray(node, 1000, &.{}, 0));
    output.complete();
    try std.testing.expectEqual(@as(usize, 0), output.get(0).?.values.int32.len);
}
