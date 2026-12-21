//! Composes the steps between typed values and an array's text: primitive bytes, the shuffle, or
//! MS-Numpress, then zlib or Zstandard, then Base64. "Wire" bytes are those before Base64.
//!
//! Only `Encoder` allocates. What it returns lasts until its `reset`, and it must not be copied.
//! The free functions work in the caller's buffers, which must not overlap (`OverlappingBuffers`),
//! except that `decodeWire` can convert plain values in place; after a failure they hold garbage.
//! `Source` is borrowed values that a writer encodes while it writes.
//!
//! `Encoder.reuses` is internal.

const std = @import("std");
const base64 = @import("base64.zig");
const zlib = @import("zlib.zig");
const zstd = @import("zstd.zig");
const numpress = @import("numpress.zig");
const encoding = @import("encoding.zig");
const overlaps = @import("core.zig").overlaps;

pub const Pipeline = encoding.Pipeline;

pub const Scratch = struct {
    wire: []u8,
    transformed: []u8,
};

pub const EncodeOptions = struct {
    pipeline: Pipeline = .none,
    fixed_point: ?f64 = null,
};

pub const Values = union(encoding.Primitive) {
    float32: []const f32,
    float64: []const f64,
    int32: []const i32,
    int64: []const i64,

    pub fn of(comptime T: type, values: []const T) Values {
        return @unionInit(Values, @tagName(encoding.Primitive.of(T)), values);
    }
};

pub const Compressor = union(enum) {
    zlib: *zlib.Compressor,
    zstd: *zstd.Compressor,
};

pub const Source = struct {
    values: Values,
    options: EncodeOptions,
    encoder: ?*Encoder = null,

    pub fn of(comptime T: type, values: []const T, options: EncodeOptions, encoder: ?*Encoder) Source {
        return .{ .values = .of(T, values), .options = options, .encoder = encoder };
    }

    pub fn check(self: Source) OptionsError!void {
        switch (self.values) {
            inline else => |values| try checkOptions(
                @typeInfo(@TypeOf(values)).pointer.child,
                values.len,
                self.options,
                self.encoder != null,
            ),
        }
    }

    pub fn wireSize(self: Source) ?usize {
        if (self.options.pipeline != .none) return null;
        return switch (self.values) {
            inline else => |values| values.len * @sizeOf(@typeInfo(@TypeOf(values)).pointer.child),
        };
    }

    pub fn writeTo(self: Source, writer: *std.Io.Writer) WriteError!void {
        try self.check();
        switch (self.values) {
            inline else => |values| {
                if (overlaps(writer.buffer, std.mem.sliceAsBytes(values))) return error.OverlappingBuffers;
                const T = @typeInfo(@TypeOf(values)).pointer.child;
                const encoder = self.encoder orelse return writeWire(T, values, self.options, writer);
                switch (try encoder.compressorFor(self.options.pipeline) orelse return writeWire(T, values, self.options, writer)) {
                    inline else => |compressor, kind| {
                        const compressed = if (kind == .zstd)
                            try compressor.startWriter(writer, plainSize(T, values.len, self.options.pipeline))
                        else
                            try compressor.startWriter(writer);
                        errdefer compressor.cancel();
                        try writeWire(T, values, self.options, compressed);
                        try compressor.finishWriter();
                    },
                }
            },
        }
    }
};

pub const DecodeError = base64.DecodeError || WireDecodeError;
pub const WireDecodeError = zlib.DecompressError || numpress.DecodeError || error{TypeMismatch};
pub const OptionsError = error{ TypeMismatch, MissingFixedPoint, UnexpectedFixedPoint, MissingCompressor, InvalidFixedPoint };

pub const EncodeError = base64.EncodeError || zlib.Compressor.Error || zstd.Compressor.Error || numpress.EncodeError || OptionsError;
pub const WriteError = OptionsError || numpress.WriteError || std.mem.Allocator.Error || error{InvalidState};

const FIRST_BYTES = 16 * 1024;

pub const Encoder = struct {
    allocator: std.mem.Allocator,
    preset: zlib.Preset,
    compressor_state: ?zlib.Compressor = null,
    zstd_state: ?zstd.Compressor = null,
    outputs: std.ArrayList(std.ArrayList(u8)) = .empty,
    used: usize = 0,

    pub fn init(allocator: std.mem.Allocator, preset: zlib.Preset) Encoder {
        return .{ .allocator = allocator, .preset = preset };
    }

    pub fn deinit(self: *Encoder) void {
        if (self.compressor_state) |*state| state.deinit();
        if (self.zstd_state) |*state| state.deinit();
        for (self.outputs.items) |*output| output.deinit(self.allocator);
        self.outputs.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn reset(self: *Encoder) void {
        self.used = 0;
    }

    pub fn encode(
        self: *Encoder,
        comptime T: type,
        values: []const T,
        options: EncodeOptions,
    ) (EncodeError || std.mem.Allocator.Error)![]const u8 {
        try checkOptions(T, values.len, options, true);
        const bound = try wireBound(T, values.len, options.pipeline);
        const compressed = options.pipeline.compression() != .none;
        if (!compressed and !options.pipeline.isNumpress())
            return encodeWire(T, values, options, .{ .wire = &.{}, .transformed = &.{} }, null);
        const output = try self.nextOutput();
        output.clearRetainingCapacity();
        const first = if (compressed) @min(compressBound(options.pipeline, bound), FIRST_BYTES) else bound;
        try output.ensureTotalCapacity(self.allocator, first);
        if (!compressed) return encodeWire(T, values, options, .{ .wire = &.{}, .transformed = output.allocatedSlice()[0..bound] }, null);
        var writer: std.Io.Writer.Allocating = .fromArrayList(self.allocator, output);
        defer output.* = writer.toArrayList();
        Source.of(T, values, options, self).writeTo(&writer.writer) catch |err| return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => |other| other,
        };
        return writer.written();
    }

    pub fn encodeSource(self: *Encoder, source: Source) (EncodeError || std.mem.Allocator.Error)![]const u8 {
        return switch (source.values) {
            inline else => |values| self.encode(@typeInfo(@TypeOf(values)).pointer.child, values, source.options),
        };
    }

    pub fn compressor(self: *Encoder) std.mem.Allocator.Error!*zlib.Compressor {
        if (self.compressor_state == null) self.compressor_state = try zlib.Compressor.init(self.allocator, self.preset);
        return &self.compressor_state.?;
    }

    pub fn zstdCompressor(self: *Encoder) std.mem.Allocator.Error!*zstd.Compressor {
        if (self.zstd_state == null) self.zstd_state = try zstd.Compressor.init(self.allocator, self.preset);
        return &self.zstd_state.?;
    }

    pub fn compressorFor(self: *Encoder, pipeline: Pipeline) std.mem.Allocator.Error!?Compressor {
        return switch (pipeline.compression()) {
            .none => null,
            .zlib => .{ .zlib = try self.compressor() },
            .zstd => .{ .zstd = try self.zstdCompressor() },
        };
    }

    pub fn reuses(self: *const Encoder, bytes: []const u8) bool {
        if (self.used == self.outputs.items.len) return false;
        return overlaps(self.outputs.items[self.used].allocatedSlice(), bytes);
    }

    fn nextOutput(self: *Encoder) std.mem.Allocator.Error!*std.ArrayList(u8) {
        if (self.used == self.outputs.items.len) try self.outputs.append(self.allocator, .empty);
        defer self.used += 1;
        return &self.outputs.items[self.used];
    }
};

pub fn decode(
    comptime T: type,
    output: []T,
    source: []const u8,
    pipeline: Pipeline,
    scratch: Scratch,
) DecodeError!void {
    _ = encoding.Primitive.of(T);
    try checkBuffers(std.mem.sliceAsBytes(output), source, scratch);
    if (pipeline.isNumpress() and T != f64) return error.TypeMismatch;
    const destination = if (pipeline == .none) std.mem.sliceAsBytes(output) else scratch.wire;
    const wire = base64.decode(destination, source) catch |err| {
        if (err != error.OutputTooSmall) return err;
        if (pipeline == .none) return error.DecodedSizeMismatch;
        if (pipeline.isNumpress() and pipeline.compression() == .none and scratch.wire.len >= try wireBound(T, output.len, pipeline))
            return error.DecodedSizeMismatch;
        return err;
    };
    try decodeWireInner(T, output, wire, pipeline, scratch.transformed, null);
}

pub fn decodeWire(
    comptime T: type,
    output: []T,
    source: []const u8,
    pipeline: Pipeline,
    transformed: []u8,
) WireDecodeError!void {
    _ = encoding.Primitive.of(T);
    const bytes = std.mem.sliceAsBytes(output);
    const in_place = pipeline == .none and bytes.ptr == source.ptr;
    try checkBuffers(bytes, if (in_place) &.{} else source, .{ .wire = &.{}, .transformed = transformed });
    if (in_place) try checkBuffers(transformed, source, .{ .wire = &.{}, .transformed = &.{} });
    if (pipeline.isNumpress() and T != f64) return error.TypeMismatch;
    try decodeWireInner(T, output, source, pipeline, transformed, null);
}

pub fn decodeWireWith(
    comptime T: type,
    output: []T,
    source: []const u8,
    pipeline: Pipeline,
    transformed: []u8,
    decoder: *zstd.Decoder,
) WireDecodeError!void {
    _ = encoding.Primitive.of(T);
    try checkBuffers(std.mem.sliceAsBytes(output), source, .{ .wire = &.{}, .transformed = transformed });
    if (pipeline.isNumpress() and T != f64) return error.TypeMismatch;
    try decodeWireInner(T, output, source, pipeline, transformed, decoder);
}

pub fn encode(
    comptime T: type,
    output: []u8,
    values: []const T,
    options: EncodeOptions,
    scratch: Scratch,
    compressor: ?Compressor,
) EncodeError![]u8 {
    try checkBuffers(output, std.mem.sliceAsBytes(values), scratch);
    return base64.encode(output, try encodeWire(T, values, options, scratch, compressor));
}

pub fn encodeWire(
    comptime T: type,
    values: []const T,
    options: EncodeOptions,
    scratch: Scratch,
    compressor: ?Compressor,
) EncodeError![]const u8 {
    _ = encoding.Primitive.of(T);
    try checkBuffers(&.{}, std.mem.sliceAsBytes(values), scratch);
    const matching = if (compressor) |selected| switch (options.pipeline.compression()) {
        .none => true,
        .zlib => selected == .zlib,
        .zstd => selected == .zstd,
    } else false;
    try checkOptions(T, values.len, options, matching);
    if (options.pipeline.compression() != .none) switch (compressor.?) {
        inline else => |state, kind| {
            const writer = if (kind == .zstd)
                try state.start(scratch.wire, plainSize(T, values.len, options.pipeline))
            else
                try state.start(scratch.wire);
            errdefer state.cancel();
            writeWire(T, values, options, writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutputTooSmall,
                else => |e| return e,
            };
            return state.finish();
        },
    };

    if (options.pipeline.transform()) |transform| {
        if (T != f64 and T != f32) return error.TypeMismatch;
        return scratch.transformed[0..try numpress.encode(transform, values, options.fixed_point orelse 0, scratch.transformed)];
    }
    return std.mem.sliceAsBytes(values);
}

pub fn wireBound(comptime T: type, count: usize, pipeline: Pipeline) error{ LengthOverflow, TypeMismatch }!usize {
    _ = encoding.Primitive.of(T);
    const transform = pipeline.transform() orelse
        return std.math.mul(usize, count, @sizeOf(T)) catch error.LengthOverflow;
    if (T != f64 and T != f32) return error.TypeMismatch;
    return numpress.encodedBound(transform, count);
}

pub fn compressBound(pipeline: Pipeline, bound: usize) usize {
    return switch (pipeline.compression()) {
        .none => bound,
        .zlib => zlib.compressBound(bound),
        .zstd => zstd.compressBound(bound),
    };
}

fn decodeWireInner(
    comptime T: type,
    output: []T,
    source: []const u8,
    pipeline: Pipeline,
    transformed: []u8,
    decoder: ?*zstd.Decoder,
) WireDecodeError!void {
    const array_bytes = std.math.mul(usize, output.len, @sizeOf(T)) catch return error.LengthOverflow;
    var wire = source;
    if (pipeline.compression() != .none) {
        const maximum = try wireBound(T, output.len, pipeline);
        const into_scratch = pipeline.isNumpress() or pipeline.isShuffled();
        const inflated = if (into_scratch) transformed[0..@min(maximum, transformed.len)] else std.mem.sliceAsBytes(output);
        const result = if (pipeline.hasZlib())
            zlib.decompress(inflated, wire)
        else if (decoder) |tables|
            tables.decode(inflated, wire)
        else
            zstd.decompress(inflated, wire);
        wire = result catch |err|
            return if (err == error.OutputTooSmall and inflated.len == maximum) error.DecodedSizeMismatch else err;
    }
    if (pipeline.transform()) |transform| {
        if (T != f64) return error.TypeMismatch;
        return numpress.decodeExact(transform, wire, output);
    }
    if (wire.len != array_bytes) return error.DecodedSizeMismatch;
    const bytes = std.mem.sliceAsBytes(output);
    if (pipeline.isShuffled()) return unshuffle(@sizeOf(T), bytes, wire);
    if (bytes.ptr != wire.ptr) @memcpy(bytes, wire);
}

fn plainSize(comptime T: type, count: usize, pipeline: Pipeline) ?u64 {
    if (pipeline.isNumpress()) return null;
    return std.math.mul(u64, count, @sizeOf(T)) catch null;
}

fn writeShuffled(comptime T: type, values: []const T, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const width = @sizeOf(T);
    const bytes = std.mem.sliceAsBytes(values);
    var buffer: [4096]u8 = undefined;
    for (0..width) |plane| {
        var start: usize = 0;
        while (start < values.len) {
            const count = @min(buffer.len, values.len - start);
            for (buffer[0..count], start..) |*byte, value| byte.* = bytes[value * width + plane];
            try writer.writeAll(buffer[0..count]);
            start += count;
        }
    }
}

fn zip(comptime E: type, a: @Vector(16 / @sizeOf(E), E), b: @Vector(16 / @sizeOf(E), E), comptime high: bool) @Vector(16 / @sizeOf(E), E) {
    const n = 16 / @sizeOf(E);
    const mask = comptime mask: {
        var m: [n]i32 = undefined;
        const base = if (high) n / 2 else 0;
        for (0..n / 2) |i| {
            m[2 * i] = base + i;
            m[2 * i + 1] = ~@as(i32, base + i);
        }
        break :mask m;
    };
    return @shuffle(E, a, b, mask);
}

fn as(comptime E: type, vector: anytype) @Vector(16 / @sizeOf(E), E) {
    return @bitCast(vector);
}

pub fn unshuffle(comptime width: usize, output: []u8, planes: []const u8) error{ DecodedSizeMismatch, OverlappingBuffers }!void {
    if (planes.len != output.len or output.len % width != 0) return error.DecodedSizeMismatch;
    if (overlaps(output, planes)) return error.OverlappingBuffers;
    const count = output.len / width;
    var value: usize = 0;
    while (value + 16 <= count) : (value += 16) {
        var rows: [width]@Vector(16, u8) = undefined;
        inline for (0..width) |plane| rows[plane] = planes[plane * count + value ..][0..16].*;
        const out = output[value * width ..][0 .. width * 16];
        var pairs: [width]@Vector(8, u16) = undefined;
        inline for (0..width / 2) |k| {
            pairs[2 * k] = as(u16, zip(u8, rows[2 * k], rows[2 * k + 1], false));
            pairs[2 * k + 1] = as(u16, zip(u8, rows[2 * k], rows[2 * k + 1], true));
        }
        var quads: [width]@Vector(4, u32) = undefined;
        inline for (0..width / 4) |k| {
            inline for (0..2) |half| {
                const low = pairs[4 * k + half];
                const next = pairs[4 * k + 2 + half];
                quads[4 * k + 2 * half] = as(u32, zip(u16, low, next, false));
                quads[4 * k + 2 * half + 1] = as(u32, zip(u16, low, next, true));
            }
        }
        if (width == 4) {
            inline for (0..4) |group| out[group * 16 ..][0..16].* = @bitCast(quads[group]);
        } else {
            inline for (0..4) |group| {
                out[group * 32 ..][0..16].* = @bitCast(zip(u32, quads[group], quads[4 + group], false));
                out[group * 32 + 16 ..][0..16].* = @bitCast(zip(u32, quads[group], quads[4 + group], true));
            }
        }
    }
    for (value..count) |rest| {
        inline for (0..width) |plane| output[rest * width + plane] = planes[plane * count + rest];
    }
}

fn writeWire(
    comptime T: type,
    values: []const T,
    options: EncodeOptions,
    writer: *std.Io.Writer,
) (numpress.WriteError || error{TypeMismatch})!void {
    if (options.pipeline.transform()) |transform| {
        if (T != f64 and T != f32) return error.TypeMismatch;
        _ = try numpress.encodeTo(transform, values, options.fixed_point orelse 0, writer);
    } else if (options.pipeline.isShuffled()) {
        try writeShuffled(T, values, writer);
    } else try writer.writeAll(std.mem.sliceAsBytes(values));
}

fn checkOptions(comptime T: type, count: usize, options: EncodeOptions, has_compressor: bool) OptionsError!void {
    const selected = options.pipeline.transform();
    if (selected != null and T != f64 and T != f32) return error.TypeMismatch;
    if (options.pipeline.compression() != .none and !has_compressor) return error.MissingCompressor;
    if (selected == .linear or selected == .slof) {
        try numpress.validateFixedPoint(options.fixed_point orelse return error.MissingFixedPoint, count == 0);
    } else if (options.fixed_point != null) return error.UnexpectedFixedPoint;
}

fn checkBuffers(output: []u8, source: []const u8, scratch: Scratch) error{OverlappingBuffers}!void {
    const buffers = [_][]const u8{ output, source, scratch.wire, scratch.transformed };
    for (buffers, 0..) |a, i| {
        for (buffers[i + 1 ..]) |b| {
            if (overlaps(a, b)) return error.OverlappingBuffers;
        }
    }
}
