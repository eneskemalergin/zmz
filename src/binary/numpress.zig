//! Encodes and decodes the three MS-Numpress transforms, Linear, PIC, and SLOF, with the bytes and
//! values of C++ ms-numpress and numpress-rs.
//!
//! Nothing allocates. Linear and SLOF are lossy; PIC is exact for whole numbers from zero to
//! `maxInt(u32)`. Output must not overlap input (`OverlappingBuffers`), and after an error its
//! contents are unspecified. `InvalidData` is about encoded input, `InvalidValue` and
//! `ValueOutOfRange` about the numbers to encode.
//!
//! One engine encodes a block of values at a time and leaves what it cannot take to the checked
//! encoders, so errors come from one place. One `Decoder` takes a payload in fragments, so every
//! split of it gives the same values and errors. SLOF's `exp` and `log` give the bits of glibc's.

const std = @import("std");
const builtin = @import("builtin");
const libm = @import("libm_data.zig");
const overlaps = @import("core.zig").overlaps;

pub const EncodeError = error{
    InvalidFixedPoint,
    InvalidValue,
    LengthOverflow,
    OutputTooSmall,
    OverlappingBuffers,
    ValueOutOfRange,
};
pub const WriteError = std.Io.Writer.Error || error{ InvalidFixedPoint, InvalidValue, OverlappingBuffers, ValueOutOfRange };
pub const DecodeError = error{
    DecodedSizeMismatch,
    InvalidData,
    InvalidFixedPoint,
    LengthOverflow,
    OutputTooSmall,
    OverlappingBuffers,
};

pub const Transform = enum { linear, pic, slof };

pub fn encodedBound(transform: Transform, value_count: usize) error{LengthOverflow}!usize {
    return switch (transform) {
        .linear => linearEncodedBound(value_count),
        .pic => picEncodedBound(value_count),
        .slof => slofEncodedSize(value_count),
    };
}

pub fn encode(transform: Transform, input: anytype, fixed_point: f64, output: []u8) EncodeError!usize {
    return switch (transform) {
        .linear => encodeLinear(input, fixed_point, output),
        .pic => encodePic(input, output),
        .slof => encodeSlof(input, fixed_point, output),
    };
}

pub fn encodeTo(transform: Transform, input: anytype, fixed_point: f64, writer: *std.Io.Writer) WriteError!usize {
    return switch (transform) {
        .linear => encodeLinearTo(input, fixed_point, writer),
        .pic => encodePicTo(input, writer),
        .slof => encodeSlofTo(input, fixed_point, writer),
    };
}

pub fn decodeExact(transform: Transform, input: []const u8, output: []f64) DecodeError!void {
    _ = try decodeWhole(transform, true, input, output);
}

pub fn linearEncodedBound(value_count: usize) error{LengthOverflow}!usize {
    const initial_count: usize = @min(value_count, 2);
    const tail_count = value_count - initial_count;
    const tail_bytes = try maxNibbleBytes(tail_count);
    const initial_bytes = initial_count * 4;
    return std.math.add(usize, 8 + initial_bytes, tail_bytes) catch error.LengthOverflow;
}

pub fn picEncodedBound(value_count: usize) error{LengthOverflow}!usize {
    return maxNibbleBytes(value_count);
}

pub fn slofEncodedSize(value_count: usize) error{LengthOverflow}!usize {
    const body_len = std.math.mul(usize, value_count, 2) catch return error.LengthOverflow;
    return std.math.add(usize, 8, body_len) catch error.LengthOverflow;
}

fn maxNibbleBytes(value_count: usize) error{LengthOverflow}!usize {
    const pair_bytes = std.math.mul(usize, value_count / 2, 9) catch
        return error.LengthOverflow;
    const odd_bytes: usize = if (value_count % 2 == 0) 0 else 5;
    return std.math.add(usize, pair_bytes, odd_bytes) catch error.LengthOverflow;
}

// --- Fixed-point selection ---

pub fn optimalLinearFixedPoint(input: anytype) error{ InvalidFixedPoint, InvalidValue, ValueOutOfRange }!f64 {
    const values = slice(input);
    if (values.len == 0) return 0;
    for (values) |value| try validateNonnegative(value);

    if (values.len == 1) return fixedPointForMaximum(valueAt(values, 0));

    var residual: f64 = 0;
    var index: usize = 2;
    if (values.len >= 64) {
        residual = try linearMaximumVector(values, index, residual, &index);
    }
    residual = try linearMaximumScalar(values, index, residual);
    if (!std.math.isFinite(residual)) return error.ValueOutOfRange;
    return fixedPointForMaximum(@max(@max(valueAt(values, 0), valueAt(values, 1)), @ceil(residual)));
}

pub fn linearFixedPointForAbsoluteError(
    input: anytype,
    max_abs_error: f64,
) error{ InvalidFixedPoint, InvalidValue, ToleranceUnattainable, ValueOutOfRange }!f64 {
    const values = slice(input);
    if (!std.math.isFinite(max_abs_error) or max_abs_error <= 0) {
        return error.InvalidValue;
    }
    if (values.len == 0) return 0;

    const required = 0.5 / max_abs_error;
    if (!std.math.isFinite(required) or required <= 0) {
        return error.ToleranceUnattainable;
    }
    const maximum = try optimalLinearFixedPoint(values);
    if (required > maximum) return error.ToleranceUnattainable;
    return required;
}

pub fn optimalSlofFixedPoint(input: anytype) error{ InvalidFixedPoint, InvalidValue }!f64 {
    const values = slice(input);
    if (values.len == 0) return 0;

    var maximum: f64 = 1;
    for (0..values.len) |index| {
        const value = valueAt(values, index);
        try validateNonnegative(value);
        maximum = @max(maximum, logLibm(value + 1.0));
    }
    const fixed_point = @floor(65_535.0 / maximum);
    if (fixed_point < 1) return error.InvalidFixedPoint;
    return fixed_point;
}

fn linearMaximumVector(
    values: anytype,
    start: usize,
    initial_maximum: f64,
    end: *usize,
) error{ InvalidValue, ValueOutOfRange }!f64 {
    const finite_limit: F64s = @splat(std.math.floatMax(f64));
    const one: F64s = @splat(1.0);
    var maximum = initial_maximum;
    var index = start;
    while (values.len - index >= LANES) : (index += LANES) {
        const current = load(LANES, values, index);
        const previous_1 = load(LANES, values, index - 1);
        const previous_2 = load(LANES, values, index - 2);
        const extrapolated = previous_1 + (previous_1 - previous_2);
        if (!@reduce(.And, @abs(extrapolated) <= finite_limit)) {
            return error.ValueOutOfRange;
        }
        maximum = @max(maximum, @reduce(.Max, @abs(current - extrapolated) + one));
    }
    end.* = index;
    return maximum;
}

fn linearMaximumScalar(
    values: anytype,
    start: usize,
    initial_maximum: f64,
) error{ InvalidValue, ValueOutOfRange }!f64 {
    var maximum = initial_maximum;
    for (start..values.len) |index| {
        const extrapolated = valueAt(values, index - 1) + (valueAt(values, index - 1) - valueAt(values, index - 2));
        if (!std.math.isFinite(extrapolated)) return error.ValueOutOfRange;
        maximum = @max(maximum, @abs(valueAt(values, index) - extrapolated) + 1.0);
    }
    return maximum;
}

fn fixedPointForMaximum(maximum: f64) error{ InvalidFixedPoint, InvalidValue }!f64 {
    if (!std.math.isFinite(maximum) or maximum < 0) return error.InvalidValue;
    if (maximum == 0) return @floatFromInt(std.math.maxInt(i32));
    const fixed_point = @floor(@as(f64, @floatFromInt(std.math.maxInt(i32))) / maximum);
    if (!std.math.isFinite(fixed_point) or fixed_point < 1) return error.InvalidFixedPoint;
    return fixed_point;
}

// --- Encoding ---

pub noinline fn encodePic(input: anytype, output: []u8) error{ InvalidValue, OutputTooSmall, OverlappingBuffers, ValueOutOfRange }!usize {
    const values = slice(input);
    if (overlaps(output, std.mem.sliceAsBytes(values))) return error.OverlappingBuffers;
    const bound = picEncodedBound(values.len) catch return encodePicChecked(values, output);
    if (output.len < bound) return encodePicChecked(values, output);
    var writer = std.Io.Writer.fixed(output);
    return encodePicTo(values, &writer) catch |err| switch (err) {
        error.WriteFailed => encodePicChecked(values, output),
        else => |e| e,
    };
}

pub noinline fn encodeLinear(
    input: anytype,
    fixed_point: f64,
    output: []u8,
) error{ InvalidFixedPoint, InvalidValue, OutputTooSmall, OverlappingBuffers, ValueOutOfRange }!usize {
    const values = slice(input);
    if (overlaps(output, std.mem.sliceAsBytes(values))) return error.OverlappingBuffers;
    const bound = linearEncodedBound(values.len) catch
        return encodeLinearChecked(values, fixed_point, output);
    if (output.len < bound) return encodeLinearChecked(values, fixed_point, output);
    var writer = std.Io.Writer.fixed(output);
    return encodeLinearTo(values, fixed_point, &writer) catch |err| switch (err) {
        error.WriteFailed => encodeLinearChecked(values, fixed_point, output),
        else => |e| e,
    };
}

pub noinline fn encodeSlof(input: anytype, fixed_point: f64, output: []u8) EncodeError!usize {
    const values = slice(input);
    if (overlaps(output, std.mem.sliceAsBytes(values))) return error.OverlappingBuffers;
    const encoded_len = slofEncodedSize(values.len) catch
        return encodeSlofChecked(values, fixed_point, output);
    if (output.len < encoded_len) return encodeSlofChecked(values, fixed_point, output);
    var writer = std.Io.Writer.fixed(output);
    return encodeSlofTo(values, fixed_point, &writer) catch |err| switch (err) {
        error.WriteFailed => encodeSlofChecked(values, fixed_point, output),
        else => |e| e,
    };
}

pub fn encodePicTo(
    input: anytype,
    writer: *std.Io.Writer,
) (std.Io.Writer.Error || error{ InvalidValue, OverlappingBuffers, ValueOutOfRange })!usize {
    const values = slice(input);
    try checkDestination(values, writer);
    var blocks: Blocks = .{ .writer = writer };
    var sink: RawSink = .{ .out = &.{} };
    var codes: [BLOCK]u32 = undefined;
    var leading: [BLOCK]u32 = undefined;
    var i: usize = 0;
    while (i < values.len) {
        const n: usize = @min(BLOCK, values.len - i);
        try blocks.start(&sink, n);
        switch (roundPicBlock(values[i..][0..n], codes[0..n], leading[0..n])) {
            .simple => sink.putAllLeading(codes[0..n], leading[0..n]),
            .wide => sink.putAll(codes[0..n]),
            .invalid => {
                for (values[i..][0..n], codes[0..n]) |value, *code| code.* = try roundedPic(value);
                sink.putAll(codes[0..n]);
            },
        }
        try blocks.commit(&sink);
        i += n;
    }
    try blocks.finish(&sink);
    return blocks.written;
}

pub fn encodeLinearTo(input: anytype, fixed_point: f64, writer: *std.Io.Writer) WriteError!usize {
    const values = slice(input);
    try checkDestination(values, writer);
    try validateFixedPoint(fixed_point, values.len == 0);
    var header: [16]u8 = undefined;
    writeFixedPoint(header[0..8], fixed_point);
    if (values.len == 0) {
        try writer.writeAll(header[0..8]);
        return 8;
    }
    var scaled: [BLOCK + 2]i64 = undefined;
    scaled[0] = try scaleLinearInitial(values[0], fixed_point);
    std.mem.writeInt(u32, header[8..12], @intCast(scaled[0]), .little);
    if (values.len == 1) {
        try writer.writeAll(header[0..12]);
        return 12;
    }
    scaled[1] = try scaleLinearInitial(values[1], fixed_point);
    std.mem.writeInt(u32, header[12..16], @intCast(scaled[1]), .little);
    try writer.writeAll(&header);
    var blocks: Blocks = .{ .writer = writer, .written = 16 };
    var sink: RawSink = .{ .out = &.{} };
    var residuals: [BLOCK]u32 = undefined;
    var heads: [BLOCK]u32 = undefined;
    var leading: [BLOCK]u32 = undefined;
    var i: usize = 2;
    while (i < values.len) {
        const n: usize = @min(BLOCK, values.len - i);
        if (scaled[0] < 1 << 62 and scaled[1] < 1 << 62 and
            scaleLinearBlock(values[i..][0..n], fixed_point, scaled[2..][0..n]) and
            linearResiduals(scaled[0 .. n + 2], residuals[0..n], heads[0..n], leading[0..n]))
        {
            try blocks.start(&sink, n);
            if (comptime FAST_CLZ) sink.putAll(residuals[0..n]) else sink.putAllHeads(residuals[0..n], heads[0..n], leading[0..n]);
        } else {
            for (0..n) |j| {
                scaled[j + 2] = try scaleLinear(values[i + j], fixed_point);
                residuals[j] = @bitCast(try linearResidual(scaled[j + 2], scaled[j], scaled[j + 1]));
            }
            try blocks.start(&sink, n);
            sink.putAll(residuals[0..n]);
        }
        try blocks.commit(&sink);
        scaled[0] = scaled[n];
        scaled[1] = scaled[n + 1];
        i += n;
    }
    try blocks.finish(&sink);
    return blocks.written;
}

pub fn encodeSlofTo(input: anytype, fixed_point: f64, writer: *std.Io.Writer) WriteError!usize {
    const values = slice(input);
    try checkDestination(values, writer);
    try validateFixedPoint(fixed_point, values.len == 0);
    var header: [8]u8 = undefined;
    writeFixedPoint(&header, fixed_point);
    try writer.writeAll(&header);
    const guard = slofGuard(fixed_point);
    var blocks: Blocks = .{ .writer = writer, .written = 8 };
    var i: usize = 0;
    while (i < values.len) {
        const n: usize = @min(BLOCK, values.len - i);
        const out = try blocks.room(2 * n);
        var j: usize = 0;
        while (n - j >= SLOF_LANES) : (j += SLOF_LANES) {
            const block = values[i + j ..][0..SLOF_LANES];
            var codes: SlofCodes = undefined;
            if (slofBlock(block, fixed_point, guard)) |fast| {
                codes = fast;
            } else {
                inline for (0..SLOF_LANES) |lane| codes[lane] = try slofCode(block[lane], fixed_point);
            }
            storeCodes(out[2 * j ..][0 .. 2 * SLOF_LANES], codes);
        }
        for (values[i + j .. i + n], j..) |value, k| {
            std.mem.writeInt(u16, out[2 * k ..][0..2], try slofCode(value, fixed_point), .little);
        }
        try blocks.advance(out, 2 * n);
        i += n;
    }
    return blocks.written;
}

const BLOCK = 128;
const BLOCK_BYTES = 9 * BLOCK / 2 + 16;

const LANES = std.simd.suggestVectorLength(f64) orelse 1;

fn Input(comptime Values: type) type {
    const T = std.meta.Elem(Values);
    if (T != f64 and T != f32) @compileError("Numpress encodes f32 or f64 values, not " ++ @typeName(T));
    return T;
}

inline fn valueAt(values: anytype, index: usize) f64 {
    _ = Input(@TypeOf(values));
    return values[index];
}

fn Slice(comptime Values: type) type {
    const info = @typeInfo(Values);
    if (info == .pointer) {
        const child = info.pointer.child;
        if (info.pointer.size == .slice and child == f32) return []const f32;
        if (info.pointer.size == .one and @typeInfo(child) == .array and @typeInfo(child).array.child == f32) return []const f32;
    }
    return []const f64;
}

inline fn slice(values: anytype) Slice(@TypeOf(values)) {
    return values;
}

inline fn load(comptime N: usize, values: anytype, index: usize) @Vector(N, f64) {
    const T = Input(@TypeOf(values));
    const v: @Vector(N, T) = values[index..][0..N].*;
    return if (T == f64) v else @floatCast(v);
}

const F64s = @Vector(LANES, f64);
const I64s = @Vector(LANES, i64);
const U32s = @Vector(LANES, u32);
const U64s = @Vector(LANES, u64);

const Blocks = struct {
    writer: *std.Io.Writer,
    written: usize = 0,
    staged: [BLOCK_BYTES]u8 = undefined,

    inline fn room(self: *Blocks, needed: usize) std.Io.Writer.Error![]u8 {
        const writer = self.writer;
        if (writer.buffer.len - writer.end >= needed) return writer.buffer[writer.end..];
        if (writer.buffer.len >= BLOCK_BYTES) return writer.writableSliceGreedy(needed);
        return &self.staged;
    }

    inline fn advance(self: *Blocks, out: []const u8, length: usize) std.Io.Writer.Error!void {
        if (out.ptr == &self.staged) try self.writer.writeAll(self.staged[0..length]) else self.writer.advance(length);
        self.written += length;
    }

    inline fn start(self: *Blocks, sink: *RawSink, n: usize) std.Io.Writer.Error!void {
        sink.out = try self.room((sink.bits + 36 * n + 7) / 8);
        sink.pos = 0;
        sink.swapped = 0;
    }

    inline fn commit(self: *Blocks, sink: *RawSink) std.Io.Writer.Error!void {
        try self.advance(sink.out, sink.pos);
    }

    inline fn finish(self: *Blocks, sink: *RawSink) std.Io.Writer.Error!void {
        if (sink.bits == 0) return;
        try self.start(sink, 0);
        _ = sink.finish();
        try self.commit(sink);
    }
};

noinline fn encodePicChecked(values: anytype, output: []u8) !usize {
    var writer = NibbleWriter.init(output);
    for (values) |value| try writer.writeInt(try roundedPic(value));
    return writer.finish();
}

noinline fn encodeLinearChecked(values: anytype, fixed_point: f64, output: []u8) !usize {
    try validateFixedPoint(fixed_point, values.len == 0);
    if (output.len < 8) return error.OutputTooSmall;
    writeFixedPoint(output[0..8], fixed_point);
    if (values.len == 0) return 8;

    var previous_2 = try scaleLinearInitial(values[0], fixed_point);
    if (output.len < 12) return error.OutputTooSmall;
    std.mem.writeInt(u32, output[8..12], @intCast(previous_2), .little);
    if (values.len == 1) return 12;

    var previous_1 = try scaleLinearInitial(values[1], fixed_point);
    if (output.len < 16) return error.OutputTooSmall;
    std.mem.writeInt(u32, output[12..16], @intCast(previous_1), .little);

    var writer = NibbleWriter.init(output[16..]);
    for (values[2..]) |value| {
        const current = try scaleLinear(value, fixed_point);
        try writer.writeInt(@bitCast(try linearResidual(current, previous_2, previous_1)));
        previous_2 = previous_1;
        previous_1 = current;
    }
    return 16 + writer.finish();
}

noinline fn encodeSlofChecked(values: anytype, fixed_point: f64, output: []u8) EncodeError!usize {
    try validateFixedPoint(fixed_point, values.len == 0);
    const encoded_len = try slofEncodedSize(values.len);
    if (output.len < encoded_len) return error.OutputTooSmall;
    writeFixedPoint(output[0..8], fixed_point);
    for (values, 0..) |value, index| {
        std.mem.writeInt(u16, output[8 + 2 * index ..][0..2], try slofCode(value, fixed_point), .little);
    }
    return encoded_len;
}

const Rounded = enum { simple, wide, invalid };

fn roundPicBlock(values: anytype, codes: []u32, leading: []u32) Rounded {
    const regular_maximum = @as(f64, @floatFromInt(std.math.maxInt(u32))) - 0.5;
    const filled_minimum = 0xf000_0000 - 0.5;
    const limit: F64s = @splat(regular_maximum);
    const filled: F64s = @splat(filled_minimum);
    const zero: F64s = @splat(0);
    var any_filled = false;
    var i: usize = 0;
    while (values.len - i >= LANES) : (i += LANES) {
        const v = load(LANES, values, i);
        if (!@reduce(.And, (v >= zero) & (v < limit))) return .invalid;
        any_filled = any_filled or @reduce(.Or, v >= filled);
        const shifted = v + @as(F64s, @splat(0.5));
        codes[i..][0..LANES].* = @as(U32s, @intFromFloat(shifted));
        const exponent = @as(U64s, @bitCast(shifted)) >> @splat(52);
        leading[i..][0..LANES].* = @as(U32s, @truncate((@as(U64s, @splat(1054)) - exponent) >> @splat(2)));
    }
    while (i < values.len) : (i += 1) {
        const v = valueAt(values, i);
        if (!(v >= 0 and v < regular_maximum)) return .invalid;
        any_filled = any_filled or v >= filled_minimum;
        const shifted = v + 0.5;
        codes[i] = @intFromFloat(shifted);
        leading[i] = @truncate((1054 - (@as(u64, @bitCast(shifted)) >> 52)) >> 2);
    }
    return if (any_filled) .wide else .simple;
}

fn scaleLinearBlock(values: anytype, fixed_point: f64, out: []i64) bool {
    const fp: F64s = @splat(fixed_point);
    const half: F64s = @splat(0.5);
    const limit: F64s = @splat(0x1p62);
    const zero: F64s = @splat(0);
    var i: usize = 0;
    while (values.len - i >= LANES) : (i += LANES) {
        const v = load(LANES, values, i);
        const scaled = v * fp + half;
        if (!@reduce(.And, (v >= zero) & (scaled < limit))) return false;
        out[i..][0..LANES].* = @as(I64s, @intFromFloat(scaled));
    }
    while (i < values.len) : (i += 1) {
        const value = valueAt(values, i);
        const scaled = value * fixed_point + 0.5;
        if (!(value >= 0 and scaled < 0x1p62)) return false;
        out[i] = @intFromFloat(scaled);
    }
    return true;
}

const FAST_CLZ = switch (builtin.cpu.arch) {
    .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .lzcnt),
    else => true,
};

fn linearResiduals(scaled: []const i64, out: []u32, heads: []u32, leading: []u32) bool {
    const n = out.len;
    const bias: U64s = @splat(1 << 31);
    var wide: U64s = @splat(0);
    var j: usize = 0;
    while (n - j >= LANES) : (j += LANES) {
        const a: I64s = scaled[j..][0..LANES].*;
        const b: I64s = scaled[j + 1 ..][0..LANES].*;
        const c: I64s = scaled[j + 2 ..][0..LANES].*;
        const r: U64s = @bitCast(c - (b + b - a));
        wide |= (r +% bias) >> @splat(32);
        const v: U32s = @truncate(r);
        out[j..][0..LANES].* = v;
        if (comptime FAST_CLZ) continue;
        const filled = (v >> @splat(28)) == @as(U32s, @splat(0xf));
        const t = @select(u32, filled, ~v, v);
        const shifted = @as(F64s, @floatFromInt(t)) + @as(F64s, @splat(0.5));
        const exponent = @as(U64s, @bitCast(shifted)) >> @splat(52);
        const count: U32s = @truncate((@as(U64s, @splat(1054)) - exponent) >> @splat(2));
        const lead = @select(u32, filled, @min(count, @as(U32s, @splat(7))), count);
        leading[j..][0..LANES].* = lead;
        heads[j..][0..LANES].* = lead + (@as(U32s, @intFromBool(filled)) << @splat(3));
    }
    var tail_wide: u64 = 0;
    while (j < n) : (j += 1) {
        const r: u64 = @bitCast(scaled[j + 2] - (scaled[j + 1] + scaled[j + 1] - scaled[j]));
        tail_wide |= (r +% (1 << 31)) >> 32;
        out[j] = @truncate(r);
        if (comptime FAST_CLZ) continue;
        const w = nibbleWord(out[j]);
        leading[j] = @intCast(9 - w.nibbles);
        heads[j] = @intCast(w.word & 0xf);
    }
    return @reduce(.Or, wide) | tail_wide == 0;
}

const SLOF_LANES = if (LANES == 1) 1 else 16;
const SlofF64s = @Vector(SLOF_LANES, f64);
const SlofCodes = @Vector(SLOF_LANES, u16);

inline fn slofBlock(values: anytype, fixed_point: f64, guard: f64) ?SlofCodes {
    const v = load(SLOF_LANES, values, 0);
    const valid = (v >= @as(SlofF64s, @splat(0))) & (v <= @as(SlofF64s, @splat(std.math.floatMax(f64))));
    if (!@reduce(.And, valid)) return null;
    const scaled = logAtLeastOne(SLOF_LANES, v + @as(SlofF64s, @splat(1.0))) * @as(SlofF64s, @splat(fixed_point));
    if (!@reduce(.And, scaled <= @as(SlofF64s, @splat(65_535.0 - guard)))) return null;
    const shifted = scaled + @as(SlofF64s, @splat(0.5));
    const truncated: @Vector(SLOF_LANES, i32) = @intFromFloat(shifted);
    const fraction = shifted - @as(SlofF64s, @floatFromInt(truncated));
    const stable = (fraction > @as(SlofF64s, @splat(guard))) &
        (fraction < @as(SlofF64s, @splat(1.0 - guard)));
    var codes: SlofCodes = @intCast(truncated);
    if (!@reduce(.And, stable)) {
        inline for (0..SLOF_LANES) |lane| {
            if (!stable[lane]) codes[lane] = @intFromFloat(logLibm(valueAt(values, lane) + 1.0) * fixed_point + 0.5);
        }
    }
    return codes;
}

fn slofGuard(fixed_point: f64) f64 {
    const eps = std.math.floatEps(f64);
    return 16.0 * 710.0 * eps * fixed_point + 2.0 * eps * 65_535.0;
}

inline fn loadCodes(bytes: *const [2 * SLOF_LANES]u8) SlofCodes {
    return @bitCast(bytes.*);
}

inline fn storeCodes(bytes: *[2 * SLOF_LANES]u8, codes: SlofCodes) void {
    bytes.* = @bitCast(codes);
}

// --- Decoding ---

pub const Decoder = struct {
    pub const Error = DecodeError || error{ AlreadyFinished, FailedState };

    transform: Transform,
    output: []f64,
    exact: bool,
    count: usize = 0,
    total: usize = 0,
    stage: [STAGE_BYTES]u8 = undefined,
    stage_len: usize = 0,
    parity: usize = 0,
    header: [16]u8 = undefined,
    header_len: usize = 0,
    fixed_point: f64 = 0,
    started: bool = false,
    previous_2: i64 = 0,
    previous_1: i64 = 0,
    codes: usize = 0,
    odd: ?u8 = null,
    nonfinite: bool = false,
    failed: bool = false,
    finished: bool = false,

    pub fn init(transform: Transform, output: []f64) Decoder {
        return .{ .transform = transform, .output = output, .exact = false };
    }

    pub fn initExact(transform: Transform, output: []f64) Decoder {
        return .{ .transform = transform, .output = output, .exact = true };
    }

    pub noinline fn update(self: *Decoder, bytes: []const u8) Error!void {
        if (self.failed) return error.FailedState;
        if (self.finished) return error.AlreadyFinished;
        errdefer self.failed = true;
        if (overlaps(std.mem.sliceAsBytes(self.output), bytes)) return error.OverlappingBuffers;
        self.total = std.math.add(usize, self.total, bytes.len) catch return error.LengthOverflow;
        self.consume(bytes) catch |err| return self.mapped(err);
    }

    pub fn finish(self: *Decoder) Error!usize {
        if (self.failed) return error.FailedState;
        if (self.finished) return error.AlreadyFinished;
        errdefer self.failed = true;
        const count = self.finishInner() catch |err| return self.mapped(err);
        if (self.exact and count != self.output.len) return error.DecodedSizeMismatch;
        self.finished = true;
        return count;
    }

    fn mapped(self: *const Decoder, err: DecodeError) DecodeError {
        return if (self.exact and err == error.OutputTooSmall) error.DecodedSizeMismatch else err;
    }

    fn consume(self: *Decoder, bytes: []const u8) DecodeError!void {
        var input = bytes;
        switch (self.transform) {
            .pic => return self.nibbles(input),
            .linear => {
                if (!self.started) {
                    if (!self.gatherHeader(&input, 16)) return;
                    try self.startLinear();
                }
                return self.nibbles(input);
            },
            .slof => {
                if (self.header_len < 8) {
                    if (!self.gatherHeader(&input, 8)) return;
                    self.fixed_point = readFixedPoint(self.header[0..8]);
                }
                self.slofCodes(input);
            },
        }
    }

    fn gatherHeader(self: *Decoder, input: *[]const u8, size: usize) bool {
        const take = @min(size - self.header_len, input.len);
        @memcpy(self.header[self.header_len..][0..take], input.*[0..take]);
        self.header_len += take;
        input.* = input.*[take..];
        return self.header_len == size;
    }

    fn startLinear(self: *Decoder) DecodeError!void {
        const fixed_point = readFixedPoint(self.header[0..8]);
        try validateFixedPoint(fixed_point, false);
        self.fixed_point = fixed_point;
        if (self.output.len < 1) return error.OutputTooSmall;
        const first: i64 = std.mem.readInt(u32, self.header[8..12], .little);
        self.output[0] = try decodeLinearValue(first, fixed_point);
        if (self.output.len < 2) return error.OutputTooSmall;
        const second: i64 = std.mem.readInt(u32, self.header[12..16], .little);
        self.output[1] = try decodeLinearValue(second, fixed_point);
        self.count = 2;
        self.previous_2 = first;
        self.previous_1 = second;
        self.started = true;
    }

    fn nibbles(self: *Decoder, bytes: []const u8) DecodeError!void {
        if (bytes.len == 0) return;
        var start: usize = 0;
        if (self.stage_len != 0) {
            const tail_nibbles = 2 * self.stage_len;
            const take = @min(JOIN_BYTES, bytes.len);
            for (0..take) |k| self.stage[self.stage_len + k] = bytes[k];
            const pos = try self.stageRun(self.stage_len + take, self.parity, tail_nibbles);
            if (pos < tail_nibbles) {
                self.stage_len += take;
                return;
            }
            start = pos - tail_nibbles;
            self.stage_len = 0;
            self.parity = 0;
        }
        const pos = try self.run(bytes, start);
        const first = pos >> 1;
        for (bytes[first..], 0..) |b, k| self.stage[k] = b;
        const len = bytes.len - first;
        const done = try self.stageRun(len, pos & 1, 2 * len);
        const kept = done >> 1;
        for (0..len - kept) |k| self.stage[k] = self.stage[kept + k];
        self.stage_len = len - kept;
        self.parity = done & 1;
    }

    fn stageRun(self: *Decoder, len: usize, start: usize, limit: usize) DecodeError!usize {
        @memset(self.stage[len..][0..8], 0);
        const total = 2 * len;
        var pos = start;
        while (pos < limit and total - pos >= 2) {
            if (self.count == self.output.len) return error.OutputTooSmall;
            const v = stageValue(&self.stage, pos);
            if (total - pos < v.nibbles) break;
            try self.emit(v.bits);
            pos += v.nibbles;
        }
        return pos;
    }

    fn scalarRun(self: *Decoder, buf: []const u8, start: usize) DecodeError!usize {
        const total = 2 * buf.len;
        var pos = start;
        while (total - pos >= 2) {
            if (self.count == self.output.len) return error.OutputTooSmall;
            const head = nibbleAt(buf, pos);
            const body: usize = BODY_NIBBLES[head];
            if (total - pos < 1 + body) break;
            try self.emit(readBits(buf, pos, head));
            pos += 1 + body;
        }
        return pos;
    }

    fn run(self: *Decoder, buf: []const u8, start: usize) DecodeError!usize {
        var pos = start;
        while (self.count < self.output.len) {
            const room = self.output.len - self.count;
            if (self.transform == .pic) {
                var sink = PicSink{ .out = self.output[self.count..] };
                const r = unpackChase(PicSink, &sink, buf, pos);
                if (r.count == 0) break;
                self.count += r.count;
                pos = r.pos;
            } else {
                if (!self.linearFast()) break;
                const n: usize = @min(room, LINEAR_FAST_VALUES);
                var sink = LinearSink{
                    .out = self.output[self.count..][0..n],
                    .step = self.previous_1 - self.previous_2,
                    .value = self.previous_1,
                };
                const r = unpackChase(LinearSink, &sink, buf, pos);
                if (r.count == 0) break;
                convertLinear(self.output[self.count..][0..r.count], self.fixed_point);
                self.previous_1 = sink.value;
                self.previous_2 = sink.value - sink.step;
                self.count += r.count;
                pos = r.pos;
            }
        }
        if (buf.len - (pos >> 1) <= 9) return pos;
        return self.scalarRun(buf, pos);
    }

    fn linearFast(self: *const Decoder) bool {
        return self.fixed_point >= 1 and @abs(self.previous_1) <= LINEAR_FAST_VALUE and
            @abs(self.previous_2) <= LINEAR_FAST_VALUE and
            @abs(self.previous_1 - self.previous_2) <= LINEAR_FAST_STEP;
    }

    fn emit(self: *Decoder, bits: u32) DecodeError!void {
        switch (self.transform) {
            .pic => self.output[self.count] = @floatFromInt(bits),
            .linear => {
                const residual: i32 = @bitCast(bits);
                const step = std.math.sub(i64, self.previous_1, self.previous_2) catch return error.InvalidData;
                const extrapolated = std.math.add(i64, self.previous_1, step) catch return error.InvalidData;
                const next = std.math.add(i64, extrapolated, residual) catch return error.InvalidData;
                self.output[self.count] = try decodeLinearValue(next, self.fixed_point);
                self.previous_2 = self.previous_1;
                self.previous_1 = next;
            },
            .slof => unreachable,
        }
        self.count += 1;
    }

    fn finishInner(self: *Decoder) DecodeError!usize {
        switch (self.transform) {
            .pic => return self.finalNibbles(),
            .linear => {
                if (self.started) return self.finalNibbles();
                const t = self.total;
                if (t < 8 or (t > 8 and t < 12) or (t > 12 and t < 16)) return error.InvalidData;
                const fixed_point = readFixedPoint(self.header[0..8]);
                try validateFixedPoint(fixed_point, t == 8);
                if (t == 8) return 0;
                if (self.output.len < 1) return error.OutputTooSmall;
                self.output[0] = try decodeLinearValue(std.mem.readInt(u32, self.header[8..12], .little), fixed_point);
                return 1;
            },
            .slof => {
                if (self.total < 8 or (self.total - 8) % 2 != 0) return error.InvalidData;
                const value_count = (self.total - 8) / 2;
                if (self.exact and value_count != self.output.len) return error.DecodedSizeMismatch;
                if (self.output.len < value_count) return error.OutputTooSmall;
                try validateFixedPoint(self.fixed_point, value_count == 0);
                if (self.nonfinite) return error.InvalidData;
                return value_count;
            },
        }
    }

    fn finalNibbles(self: *Decoder) DecodeError!usize {
        const total = 2 * self.stage_len;
        @memset(self.stage[self.stage_len..][0..8], 0);
        var pos = self.parity;
        while (pos < total) {
            if (pos + 1 == total and pos & 1 == 1 and self.stage[pos >> 1] & 0x0f == 0) break;
            if (self.count == self.output.len) return error.OutputTooSmall;
            const v = stageValue(&self.stage, pos);
            if (pos + v.nibbles > total) return error.InvalidData;
            try self.emit(v.bits);
            pos += v.nibbles;
        }
        return self.count;
    }

    fn slofCodes(self: *Decoder, bytes: []const u8) void {
        var input = bytes;
        if (input.len == 0) return;
        if (self.odd) |low| {
            self.slofScalar(@as(u16, low) | @as(u16, input[0]) << 8);
            input = input[1..];
            self.odd = null;
        }
        const pairs = input.len / 2;
        const room = self.output.len -| self.codes;
        const decode_pairs = @min(pairs, room);
        const out = self.output[@min(self.codes, self.output.len)..][0..decode_pairs];
        const fp: SlofF64s = @splat(self.fixed_point);
        const finite: SlofF64s = @splat(std.math.floatMax(f64));
        var i: usize = 0;
        var all_finite = true;
        while (decode_pairs - i >= SLOF_LANES) : (i += SLOF_LANES) {
            const codes = loadCodes(input[2 * i ..][0 .. 2 * SLOF_LANES]);
            const decoded = expLibm(SLOF_LANES, @as(SlofF64s, @floatFromInt(codes)) / fp) - @as(SlofF64s, @splat(1.0));
            all_finite = all_finite and @reduce(.And, decoded <= finite);
            out[i..][0..SLOF_LANES].* = decoded;
        }
        while (i < decode_pairs) : (i += 1) {
            const decoded = slofValue(std.mem.readInt(u16, input[2 * i ..][0..2], .little), self.fixed_point);
            all_finite = all_finite and decoded <= std.math.floatMax(f64);
            out[i] = decoded;
        }
        if (!all_finite) self.nonfinite = true;
        self.codes += pairs;
        if (input.len % 2 == 1) self.odd = input[input.len - 1];
    }

    fn slofScalar(self: *Decoder, code: u16) void {
        if (self.codes < self.output.len) {
            const decoded = slofValue(code, self.fixed_point);
            if (!(decoded <= std.math.floatMax(f64))) self.nonfinite = true;
            self.output[self.codes] = decoded;
        }
        self.codes += 1;
    }
};

pub fn decodeLinear(input: []const u8, output: []f64) DecodeError!usize {
    return decodeWhole(.linear, false, input, output);
}

pub fn decodeLinearExact(input: []const u8, output: []f64) DecodeError!void {
    _ = try decodeWhole(.linear, true, input, output);
}

pub fn decodePic(input: []const u8, output: []f64) DecodeError!usize {
    return decodeWhole(.pic, false, input, output);
}

pub fn decodePicExact(input: []const u8, output: []f64) DecodeError!void {
    _ = try decodeWhole(.pic, true, input, output);
}

pub fn decodeSlof(input: []const u8, output: []f64) DecodeError!usize {
    return decodeWhole(.slof, false, input, output);
}

pub fn decodeSlofExact(input: []const u8, output: []f64) DecodeError!void {
    _ = try decodeWhole(.slof, true, input, output);
}

const JOIN_BYTES = 16;
const STAGE_BYTES = 32;
const LINEAR_FAST_VALUE: i64 = 1 << 60;
const LINEAR_FAST_STEP: i64 = 1 << 40;
const LINEAR_FAST_VALUES = 1024;

inline fn decodeWhole(transform: Transform, exact: bool, input: []const u8, output: []f64) DecodeError!usize {
    if (overlaps(std.mem.sliceAsBytes(output), input)) return error.OverlappingBuffers;
    var decoder = if (exact) Decoder.initExact(transform, output) else Decoder.init(transform, output);
    decoder.total = input.len;
    decoder.consume(input) catch |err| return decoder.mapped(err);
    const count = decoder.finishInner() catch |err| return decoder.mapped(err);
    if (exact and count != output.len) return error.DecodedSizeMismatch;
    return count;
}

fn convertLinear(values: []f64, fixed_point: f64) void {
    const fp: F64s = @splat(fixed_point);
    var j: usize = 0;
    while (values.len - j >= LANES) : (j += LANES) {
        const y: I64s = @bitCast(values[j..][0..LANES].*);
        values[j..][0..LANES].* = @as(F64s, @floatFromInt(y)) / fp;
    }
    while (j < values.len) : (j += 1) {
        values[j] = @as(f64, @floatFromInt(@as(i64, @bitCast(values[j])))) / fixed_point;
    }
}

// --- Nibble codec ---

inline fn swapNibbles(x: u64) u64 {
    return ((x & 0x0f0f_0f0f_0f0f_0f0f) << 4) | ((x >> 4) & 0x0f0f_0f0f_0f0f_0f0f);
}

inline fn nibbleWord(v: u32) struct { word: u64, nibbles: u64 } {
    const filled: u32 = @intFromBool((v >> 28) == 0xf);
    const leading: u64 = @clz((v ^ (0 -% filled)) | filled) >> 2;
    const body = @as(u64, v) & (@as(u64, 0xffff_ffff) >> @intCast(4 * leading));
    return .{ .word = (leading + 8 * @as(u64, filled)) | body << 4, .nibbles = 9 - leading };
}

const RawSink = struct {
    out: []u8,
    pos: usize = 0,
    acc: u64 = 0,
    bits: u64 = 0,
    swapped: usize = 0,

    inline fn put(self: *RawSink, word: u64, nibbles: u64) void {
        self.acc |= word << @intCast(self.bits);
        self.bits += 4 * nibbles;
        std.mem.writeInt(u64, self.out[self.pos..][0..8], self.acc, .little);
        const whole = self.bits >> 3;
        self.pos += whole;
        self.acc >>= @intCast(8 * whole);
        self.bits &= 7;
    }

    fn putChecked(self: *RawSink, word: u64, nibbles: u64) void {
        self.acc |= word << @intCast(self.bits);
        self.bits += 4 * nibbles;
        const whole = self.bits >> 3;
        for (0..whole) |i| self.out[self.pos + i] = @truncate(self.acc >> @intCast(8 * i));
        self.pos += whole;
        self.acc >>= @intCast(8 * whole);
        self.bits &= 7;
    }

    inline fn fitting(self: *const RawSink, count: usize) usize {
        const room = self.out.len - self.pos;
        if (room < 9) return 0;
        return @min(count, (room - 9) * 2 / 9);
    }

    inline fn putAll(self: *RawSink, codes: []const u32) void {
        const fit = self.fitting(codes.len);
        for (codes[0..fit]) |c| {
            const w = nibbleWord(c);
            self.put(w.word, w.nibbles);
        }
        for (codes[fit..]) |c| {
            const w = nibbleWord(c);
            self.putChecked(w.word, w.nibbles);
        }
        self.swapFinished();
    }

    inline fn putAllLeading(self: *RawSink, codes: []const u32, leading: []const u32) void {
        const fit = self.fitting(codes.len);
        for (codes[0..fit], leading[0..fit]) |c, l| self.put(l | @as(u64, c) << 4, 9 - @as(u64, l));
        for (codes[fit..], leading[fit..]) |c, l| self.putChecked(l | @as(u64, c) << 4, 9 - @as(u64, l));
        self.swapFinished();
    }

    inline fn putAllHeads(self: *RawSink, codes: []const u32, heads: []const u32, leading: []const u32) void {
        const fit = self.fitting(codes.len);
        for (codes[0..fit], heads[0..fit], leading[0..fit]) |c, h, l| self.put(h | (c & BODY_BITS[l]) << 4, 9 - @as(u64, l));
        for (codes[fit..], heads[fit..], leading[fit..]) |c, h, l| self.putChecked(h | (c & BODY_BITS[l]) << 4, 9 - @as(u64, l));
        self.swapFinished();
    }

    fn swapFinished(self: *RawSink) void {
        const V = 16;
        var i = self.swapped;
        while (self.pos - i >= V) : (i += V) {
            const c: @Vector(V, u8) = self.out[i..][0..V].*;
            self.out[i..][0..V].* = (c << @splat(4)) | (c >> @splat(4));
        }
        while (i < self.pos) : (i += 1) self.out[i] = (self.out[i] << 4) | (self.out[i] >> 4);
        self.swapped = self.pos;
    }

    fn finish(self: *RawSink) usize {
        self.swapFinished();
        if (self.bits != 0) {
            self.out[self.pos] = @as(u8, @truncate(self.acc & 0xf)) << 4;
            self.pos += 1;
        }
        return self.pos;
    }
};

const BODY_BITS: [9]u64 = blk: {
    var masks: [9]u64 = undefined;
    for (&masks, 0..) |*m, l| m.* = @as(u64, 0xffff_ffff) >> (4 * l);
    break :blk masks;
};

const BODY_NIBBLES = [16]u6{ 8, 7, 6, 5, 4, 3, 2, 1, 0, 7, 6, 5, 4, 3, 2, 1 };
const FILL = [16]u32{
    0, 0,           0,           0,           0,           0,           0,           0,
    0, 0xf000_0000, 0xff00_0000, 0xfff0_0000, 0xffff_0000, 0xffff_f000, 0xffff_ff00, 0xffff_fff0,
};
const BODY_MASK: [16]u32 = blk: {
    var masks: [16]u32 = undefined;
    for (&masks, BODY_NIBBLES) |*m, nibbles| m.* = @truncate((@as(u64, 1) << (4 * nibbles)) - 1);
    break :blk masks;
};

const CHASE_BYTES = 256;

inline fn lengthsOf(comptime N: usize, heads: @Vector(N, u8)) @Vector(N, u8) {
    const wide = heads > @as(@Vector(N, u8), @splat(8));
    return @select(u8, wide, @as(@Vector(N, u8), @splat(17)), @as(@Vector(N, u8), @splat(9))) - heads;
}

const PicSink = struct {
    out: []f64,

    inline fn put(self: *PicSink, n: usize, bits: u32) void {
        self.out[n] = @floatFromInt(bits);
    }
};

const LinearSink = struct {
    out: []f64,
    step: i64,
    value: i64,

    inline fn put(self: *LinearSink, n: usize, bits: u32) void {
        self.step += @as(i32, @bitCast(bits));
        self.value += self.step;
        self.out[n] = @bitCast(self.value);
    }
};

noinline fn unpackChase(
    comptime Sink: type,
    sink: *Sink,
    input: []const u8,
    start: usize,
) struct { count: usize, pos: usize } {
    if (input.len < 8 or start >= 2 * (input.len - 8) + 2) return .{ .count = 0, .pos = start };
    const V = 16;
    const first_byte = start >> 1;
    const bytes: usize = @min(input.len - first_byte, CHASE_BYTES + 8);
    var lengths: [2 * (CHASE_BYTES + 8 + V)]u8 align(16) = undefined;
    var swapped: [CHASE_BYTES + 8 + V]u8 align(16) = undefined;
    var i: usize = 0;
    while (i < bytes) : (i += V) {
        var chunk: @Vector(V, u8) = undefined;
        if (bytes - i >= V) {
            chunk = input[first_byte + i ..][0..V].*;
        } else {
            var tail = [_]u8{0} ** V;
            @memcpy(tail[0 .. bytes - i], input[first_byte + i ..][0 .. bytes - i]);
            chunk = tail;
        }
        const high = chunk >> @splat(4);
        const low = chunk & @as(@Vector(V, u8), @splat(0x0f));
        swapped[i..][0..V].* = (low << @splat(4)) | high;
        lengths[2 * i ..][0 .. 2 * V].* = std.simd.interlace(.{ lengthsOf(V, high), lengthsOf(V, low) });
    }
    const stop = 2 * (bytes - 8) + 2;
    const origin: [*]const u8 = &lengths;
    var at: [*]const u8 = origin + (start & 1);
    var local = sink.*;
    const room = local.out.len;
    var n: usize = 0;
    while (room - n >= 4 and (at - origin) + 27 < stop) {
        inline for (0..4) |k| {
            local.put(n + k, chaseBits(&swapped, at - origin));
            at += at[0];
        }
        n += 4;
    }
    while (n < room and at - origin < stop) {
        local.put(n, chaseBits(&swapped, at - origin));
        at += at[0];
        n += 1;
    }
    sink.* = local;
    return .{ .count = n, .pos = (start & ~@as(usize, 1)) + (at - origin) };
}

inline fn chaseBits(swapped: []const u8, p: usize) u32 {
    const window = std.mem.readInt(u64, swapped[p >> 1 ..][0..8], .little) >> @intCast(4 * (p & 1));
    const head = window & 0xf;
    return (@as(u32, @truncate(window >> 4)) & BODY_MASK[head]) | FILL[head];
}

inline fn stageValue(stage: *const [STAGE_BYTES]u8, pos: usize) struct { bits: u32, nibbles: usize } {
    const window = swapNibbles(std.mem.readInt(u64, stage[pos >> 1 ..][0..8], .little)) >> @intCast(4 * (pos & 1));
    const head = window & 0xf;
    return .{
        .bits = (@as(u32, @truncate(window >> 4)) & BODY_MASK[head]) | FILL[head],
        .nibbles = 1 + @as(usize, BODY_NIBBLES[head]),
    };
}

inline fn nibbleAt(buf: []const u8, pos: usize) u4 {
    return @truncate(buf[pos >> 1] >> @intCast(4 * (1 - (pos & 1))));
}

fn readBits(buf: []const u8, pos: usize, head: u4) u32 {
    var bits = FILL[head];
    for (0..BODY_NIBBLES[head]) |i| bits |= @as(u32, nibbleAt(buf, pos + 1 + i)) << @intCast(4 * i);
    return bits;
}

const NibbleWriter = struct {
    output: []u8,
    byte_index: usize = 0,
    low_half: bool = false,

    fn init(output: []u8) NibbleWriter {
        return .{ .output = output };
    }

    fn writeInt(writer: *NibbleWriter, value: u32) !void {
        const most_significant = value & 0xf000_0000;
        if (most_significant == 0) {
            const leading: u4 = @intCast(@clz(value) / 4);
            try writer.writeNibble(leading);
            try writer.writeBody(value, leading);
        } else if (most_significant == 0xf000_0000) {
            const leading: u4 = @intCast(@min(@clz(~value) / 4, 7));
            try writer.writeNibble(leading + 8);
            try writer.writeBody(value, leading);
        } else {
            try writer.writeNibble(0);
            try writer.writeBody(value, 0);
        }
    }

    fn writeBody(writer: *NibbleWriter, value: u32, leading: u4) !void {
        for (leading..8) |index| {
            const shift: u5 = @intCast((index - leading) * 4);
            try writer.writeNibble(@truncate(value >> shift));
        }
    }

    fn writeNibble(writer: *NibbleWriter, nibble: u4) !void {
        if (writer.byte_index == writer.output.len) return error.OutputTooSmall;
        if (!writer.low_half) {
            writer.output[writer.byte_index] = @as(u8, nibble) << 4;
            writer.low_half = true;
        } else {
            writer.output[writer.byte_index] |= nibble;
            writer.byte_index += 1;
            writer.low_half = false;
        }
    }

    fn finish(writer: *NibbleWriter) usize {
        return writer.byte_index + @intFromBool(writer.low_half);
    }
};

// --- Value checks ---

pub fn validateFixedPoint(fixed_point: f64, allow_zero: bool) error{InvalidFixedPoint}!void {
    if (!std.math.isFinite(fixed_point) or fixed_point < 0) return error.InvalidFixedPoint;
    if (!allow_zero and fixed_point == 0) return error.InvalidFixedPoint;
}

fn checkDestination(values: anytype, writer: *const std.Io.Writer) error{OverlappingBuffers}!void {
    if (overlaps(writer.buffer, std.mem.sliceAsBytes(values))) return error.OverlappingBuffers;
}

fn validateNonnegative(value: f64) error{InvalidValue}!void {
    if (!std.math.isFinite(value)) return error.InvalidValue;
    if (value < 0) return error.InvalidValue;
}

fn roundedPic(value: f64) error{ InvalidValue, ValueOutOfRange }!u32 {
    try validateNonnegative(value);
    const regular_maximum = @as(f64, @floatFromInt(std.math.maxInt(u32))) - 0.5;
    if (value < regular_maximum) return @intFromFloat(value + 0.5);
    const maximum: f64 = @floatFromInt(std.math.maxInt(u32));
    if (value > maximum) return error.ValueOutOfRange;
    return std.math.maxInt(u32);
}

fn scaleLinear(value: f64, fixed_point: f64) error{ InvalidValue, ValueOutOfRange }!i64 {
    try validateNonnegative(value);
    const scaled_source = value * fixed_point + 0.5;
    if (!std.math.isFinite(scaled_source) or scaled_source >= 0x1p63) {
        return error.ValueOutOfRange;
    }
    return @intFromFloat(scaled_source);
}

fn scaleLinearInitial(value: f64, fixed_point: f64) error{ InvalidValue, ValueOutOfRange }!i64 {
    const scaled = try scaleLinear(value, fixed_point);
    if (scaled > std.math.maxInt(u32)) return error.ValueOutOfRange;
    return scaled;
}

fn linearResidual(current: i64, previous_2: i64, previous_1: i64) error{ValueOutOfRange}!i32 {
    const step = std.math.sub(i64, previous_1, previous_2) catch
        return error.ValueOutOfRange;
    const extrapolated = std.math.add(i64, previous_1, step) catch
        return error.ValueOutOfRange;
    const residual = std.math.sub(i64, current, extrapolated) catch
        return error.ValueOutOfRange;
    if (residual < std.math.minInt(i32) or residual > std.math.maxInt(i32)) {
        return error.ValueOutOfRange;
    }
    return @intCast(residual);
}

fn slofCode(value: f64, fixed_point: f64) error{ InvalidValue, ValueOutOfRange }!u16 {
    try validateNonnegative(value);
    const scaled = logLibm(value + 1.0) * fixed_point;
    if (!std.math.isFinite(scaled) or scaled > 65_535.0) return error.ValueOutOfRange;
    return @intFromFloat(scaled + 0.5);
}

fn slofValue(code: u16, fixed_point: f64) f64 {
    return expLibm(1, @splat(@as(f64, @floatFromInt(code)) / fixed_point))[0] - 1.0;
}

fn decodeLinearValue(value: i64, fixed_point: f64) DecodeError!f64 {
    const decoded = @as(f64, @floatFromInt(value)) / fixed_point;
    if (!std.math.isFinite(decoded)) return error.InvalidData;
    return decoded;
}

fn writeFixedPoint(output: *[8]u8, fixed_point: f64) void {
    std.mem.writeInt(u64, output, @bitCast(fixed_point), .big);
}

fn readFixedPoint(input: *const [8]u8) f64 {
    return @bitCast(std.mem.readInt(u64, input, .big));
}

// --- SLOF math ---

const FUSED = switch (builtin.cpu.arch) {
    .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .fma),
    .aarch64 => true,
    else => false,
};

inline fn madd(a: anytype, b: @TypeOf(a), c: @TypeOf(a)) @TypeOf(a) {
    return if (FUSED) @mulAdd(@TypeOf(a), a, b, c) else a * b + c;
}

fn expLibm(comptime N: usize, x: @Vector(N, f64)) @Vector(N, f64) {
    const F = @Vector(N, f64);
    const U = @Vector(N, u64);
    const shift: F = @splat(libm.exp_shift);
    const big = x >= @as(F, @splat(512.0));
    const z = @as(F, @splat(libm.exp_invln2n)) * x;
    const shifted = z + shift;
    const ki: U = @bitCast(shifted);
    const kd = shifted - shift;
    const r = madd(kd, @as(F, @splat(libm.exp_negln2lon)), madd(kd, @as(F, @splat(libm.exp_negln2hin)), x));
    var tail_bits: U = undefined;
    var scale_bits: U = undefined;
    inline for (0..N) |lane| {
        const index: usize = @intCast(2 * (ki[lane] % 128));
        tail_bits[lane] = libm.exp_tab[index];
        scale_bits[lane] = libm.exp_tab[index + 1];
    }
    const tail: F = @bitCast(tail_bits);
    var sbits = scale_bits +% (ki << @splat(52 - 7));
    sbits = @select(u64, big, sbits -% @as(U, @splat(1009 << 52)), sbits);
    const r2 = r * r;
    const c = libm.exp_poly;
    const tmp = madd(
        r2 * r2,
        madd(r, @as(F, @splat(c[3])), @as(F, @splat(c[2]))),
        madd(r2, madd(r, @as(F, @splat(c[1])), @as(F, @splat(c[0]))), tail + r),
    );
    const scale: F = @bitCast(sbits);
    var y = madd(scale, tmp, scale);
    y = @select(f64, big, y * @as(F, @splat(0x1p1009)), y);
    y = @select(f64, x < @as(F, @splat(0x1p-54)), @as(F, @splat(1.0)) + x, y);
    return @select(f64, x >= @as(F, @splat(1024.0)), @as(F, @splat(std.math.inf(f64))), y);
}

fn logLibm(x: f64) f64 {
    const ix: u64 = @bitCast(x);
    const low: u64 = @bitCast(@as(f64, 1.0 - 0x1p-4));
    const high: u64 = @bitCast(@as(f64, 1.0 + 0x1.09p-4));
    if (ix -% low < high - low) {
        if (x == 1.0) return 0;
        const b = libm.log_poly1;
        const r = x - 1.0;
        const r2 = r * r;
        const r3 = r * r2;
        const p3 = madd(r3, b[10], madd(r2, b[9], madd(r, b[8], b[7])));
        const p2 = madd(r3, p3, madd(r2, b[6], madd(r, b[5], b[4])));
        const p1 = madd(r3, p2, madd(r2, b[3], madd(r, b[2], b[1])));
        const w0 = r * 0x1p27;
        const rhi = r + w0 - w0;
        const rlo = r - rhi;
        const w = rhi * rhi * b[0];
        const hi = r + w;
        var lo = r - hi + w;
        lo = madd(b[0] * rlo, rhi + r, lo);
        return madd(r3, p1, lo) + hi;
    }
    const off: u64 = 0x3fe6000000000000;
    const tmp = ix -% off;
    const i: usize = @intCast((tmp >> (52 - 7)) % 128);
    const k: i64 = @as(i64, @bitCast(tmp)) >> 52;
    const z: f64 = @bitCast(ix -% (tmp & (@as(u64, 0xfff) << 52)));
    const invc = libm.log_tab[i].invc;
    const logc = libm.log_tab[i].logc;
    const r = if (FUSED) @mulAdd(f64, z, invc, -1.0) else (z - libm.log_tab2[i].chi - libm.log_tab2[i].clo) * invc;
    const kd: f64 = @floatFromInt(k);
    const w = madd(kd, libm.log_ln2hi, logc);
    const hi = w + r;
    const lo = madd(kd, libm.log_ln2lo, w - hi + r);
    const a = libm.log_poly;
    const r2 = r * r;
    const poly = madd(r2, madd(r, a[4], a[3]), madd(r, a[2], a[1]));
    return madd(r * r2, poly, madd(r2, a[0], lo)) + hi;
}

fn logAtLeastOne(comptime N: usize, x: @Vector(N, f64)) @Vector(N, f64) {
    const F = @Vector(N, f64);
    const U = @Vector(N, u64);
    const ln2_hi: F = @splat(6.93147180369123816490e-01);
    const ln2_lo: F = @splat(1.90821492927058770002e-10);
    const bits: U = @bitCast(x);
    var high = (bits >> @splat(32)) + @as(U, @splat(0x3ff00000 - 0x3fe6a09e));
    const k: @Vector(N, i32) = @as(@Vector(N, i32), @intCast(high >> @splat(20))) - @as(@Vector(N, i32), @splat(0x3ff));
    high = (high & @as(U, @splat(0x000fffff))) + @as(U, @splat(0x3fe6a09e));
    const m: F = @bitCast((high << @splat(32)) | (bits & @as(U, @splat(0xffffffff))));
    const f = m - @as(F, @splat(1.0));
    const hfsq = @as(F, @splat(0.5)) * f * f;
    const s = f / (@as(F, @splat(2.0)) + f);
    const z = s * s;
    const w = z * z;
    const t1 = w * (@as(F, @splat(3.999999999940941908e-01)) + w * (@as(F, @splat(2.222219843214978396e-01)) +
        w * @as(F, @splat(1.531383769920937332e-01))));
    const t2 = z * (@as(F, @splat(6.666666666666735130e-01)) + w * (@as(F, @splat(2.857142874366239149e-01)) +
        w * (@as(F, @splat(1.818357216161805012e-01)) + w * @as(F, @splat(1.479819860511658591e-01)))));
    const r = t2 + t1;
    const dk: F = @floatFromInt(k);
    return s * (hfsq + r) + dk * ln2_lo - hfsq + f + dk * ln2_hi;
}
