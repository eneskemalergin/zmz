//! Verifies Zstandard arrays against payloads written by libzstd, and zmz's own frames.

const std = @import("std");
const mzml = @import("zmz").mzml;
const arrays = mzml.arrays;
const base64 = mzml.base64;
const zstd = mzml.zstd;
const vectors = @import("zstd_vectors.zig");

// Decodes Base64 text through a pipeline into a fresh array of `count` values.
fn decodeText(comptime T: type, count: usize, text: []const u8, pipeline: arrays.Pipeline) ![]T {
    const allocator = std.testing.allocator;
    const output = try allocator.alloc(T, count);
    errdefer allocator.free(output);
    const wire = try allocator.alloc(u8, text.len);
    defer allocator.free(wire);
    const transformed = try allocator.alloc(u8, try arrays.wireBound(T, count, pipeline) + 1);
    defer allocator.free(transformed);
    try arrays.decode(T, output, text, pipeline, .{ .wire = wire, .transformed = transformed });
    return output;
}

fn expectDecoded(comptime T: type, expected: []const T, text: []const u8, pipeline: arrays.Pipeline) !void {
    const decoded = try decodeText(T, expected.len, text, pipeline);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualSlices(T, expected, decoded);
}

fn expectDecodeError(expected: anyerror, text: []const u8, pipeline: arrays.Pipeline) !void {
    try std.testing.expectError(expected, decodeText(f64, vectors.F64_VALUES.len, text, pipeline));
}

test "[integration] - [zstd arrays]: decodes libzstd payloads of every primitive, plain and shuffled" {
    inline for (.{
        .{ f64, &vectors.F64_VALUES, vectors.F64_ZSTD, vectors.F64_SHUFFLE_ZSTD },
        .{ f32, &vectors.F32_VALUES, vectors.F32_ZSTD, vectors.F32_SHUFFLE_ZSTD },
        .{ i32, &vectors.I32_VALUES, vectors.I32_ZSTD, vectors.I32_SHUFFLE_ZSTD },
        .{ i64, &vectors.I64_VALUES, vectors.I64_ZSTD, vectors.I64_SHUFFLE_ZSTD },
    }) |case| {
        try expectDecoded(case[0], case[1], case[2], .zstd);
        try expectDecoded(case[0], case[1], case[3], .shuffle_zstd);
    }
}

test "[integration] - [zstd arrays]: reads frames without a checksum or size, several frames, and skippable frames" {
    for ([_][]const u8{
        vectors.F64_ZSTD_NO_CHECKSUM,
        vectors.F64_ZSTD_NO_SIZE,
        vectors.F64_ZSTD_LEVEL19,
        vectors.F64_ZSTD_TWO_FRAMES,
        vectors.F64_ZSTD_SKIPPABLE,
    }) |text| try expectDecoded(f64, &vectors.F64_VALUES, text, .zstd);
}

test "[failure] - [zstd arrays]: names a bad checksum, truncation, trailing bytes, a dictionary, and a wrong size" {
    try expectDecodeError(error.ChecksumMismatch, vectors.F64_ZSTD_BAD_CHECKSUM, .zstd);
    try expectDecodeError(error.TruncatedInput, vectors.F64_ZSTD_TRUNCATED, .zstd);
    try expectDecodeError(error.TrailingInput, vectors.F64_ZSTD_TRAILING, .zstd);
    try expectDecodeError(error.UnsupportedDictionary, vectors.F64_ZSTD_DICTIONARY, .zstd);
    // One value too many or too few is the file's fault, plain or shuffled.
    for ([_]arrays.Pipeline{ .zstd, .shuffle_zstd }) |pipeline| {
        try expectDecodeError(error.DecodedSizeMismatch, vectors.F64_ZSTD_LONGER, pipeline);
        try expectDecodeError(error.DecodedSizeMismatch, vectors.F64_ZSTD_SHORTER, pipeline);
    }
    // Base64 errors anywhere in the text come before the payload's own.
    try expectDecodeError(error.InvalidCharacter, vectors.F64_ZSTD_TRUNCATED[0..8] ++ "*" ++ vectors.F64_ZSTD_TRUNCATED[9..], .zstd);
}

test "[integration] - [zstd arrays]: Numpress bytes in one zstd frame decode as the plain Numpress bytes do" {
    inline for (.{
        .{ vectors.LINEAR_PLAIN, vectors.LINEAR_ZSTD, arrays.Pipeline.linear, arrays.Pipeline.linear_zstd, vectors.NUMPRESS_MZ.len },
        .{ vectors.PIC_PLAIN, vectors.PIC_ZSTD, arrays.Pipeline.pic, arrays.Pipeline.pic_zstd, vectors.NUMPRESS_INTENSITY.len },
        .{ vectors.SLOF_PLAIN, vectors.SLOF_ZSTD, arrays.Pipeline.slof, arrays.Pipeline.slof_zstd, vectors.NUMPRESS_INTENSITY.len },
    }) |case| {
        const plain = try decodeText(f64, case[4], case[0], case[2]);
        defer std.testing.allocator.free(plain);
        const compressed = try decodeText(f64, case[4], case[1], case[3]);
        defer std.testing.allocator.free(compressed);
        try std.testing.expectEqualSlices(f64, plain, compressed);
    }
    // Numpress values are close to the source values: Linear within its fixed point's step.
    const linear = try decodeText(f64, vectors.NUMPRESS_MZ.len, vectors.LINEAR_ZSTD, .linear_zstd);
    defer std.testing.allocator.free(linear);
    for (vectors.NUMPRESS_MZ, linear) |expected, actual| try std.testing.expectApproxEqAbs(expected, actual, 1e-3);
}

test "[edge] - [zstd arrays]: an empty array reads from an empty frame or from no text" {
    var output: [0]f64 = .{};
    var wire: [64]u8 = undefined;
    var transformed: [1]u8 = undefined;
    try arrays.decode(f64, &output, vectors.EMPTY_ZSTD, .zstd, .{ .wire = &wire, .transformed = &transformed });
    try arrays.decode(f64, &output, vectors.EMPTY_ZSTD, .shuffle_zstd, .{ .wire = &wire, .transformed = &transformed });
    const encoding: mzml.model.Encoding = .{ .primitive = .float64, .pipeline = .zstd };
    try std.testing.expectEqual(arrays.Pipeline.none, encoding.payloadPipeline(0, true));
    try std.testing.expectEqual(arrays.Pipeline.zstd, encoding.payloadPipeline(1, true));
}

test "[property] - [zstd arrays]: the shuffle puts byte i of every value in plane i, before compression" {
    var compressor = try zstd.Compressor.init(std.testing.allocator, .fast);
    defer compressor.deinit();
    var wire: [zstd.compressBound(4100 * 8)]u8 = undefined;
    var plain: [4100 * 8]u8 = undefined;
    inline for (.{ f32, f64, i32, i64 }) |T| {
        // More values than the encoder's 4096-byte plane chunks, so planes cross chunks.
        var values: [4100]T = undefined;
        for (&values, 0..) |*value, i| value.* = @bitCast(@as(@Int(.unsigned, @bitSizeOf(T)), @truncate(@as(u64, i) *% 0x9e3779b97f4a7c15)));
        const frame = try arrays.encodeWire(T, &values, .{ .pipeline = .shuffle_zstd }, .{ .wire = &wire, .transformed = &.{} }, .{ .zstd = &compressor });
        const planes = try zstd.decompress(&plain, frame);
        const bytes = std.mem.sliceAsBytes(&values);
        const width = @sizeOf(T);
        try std.testing.expectEqual(bytes.len, planes.len);
        for (0..values.len) |value| {
            for (0..width) |plane| try std.testing.expectEqual(bytes[value * width + plane], planes[plane * values.len + value]);
        }
        var back: [values.len]T = undefined;
        try arrays.decodeWire(T, &back, frame, .shuffle_zstd, &plain);
        // Bytes, not values: the bit patterns include NaNs.
        try std.testing.expectEqualSlices(u8, bytes, std.mem.sliceAsBytes(&back));
    }
}

test "[failure] - [zstd arrays]: the public plane and wire decoders refuse wrong lengths and shared buffers" {
    var planes: [32]u8 = @splat(1);
    var output: [32]u8 = undefined;
    try arrays.unshuffle(4, &output, &planes);
    try std.testing.expectError(error.DecodedSizeMismatch, arrays.unshuffle(4, &output, planes[0..16]));
    try std.testing.expectError(error.DecodedSizeMismatch, arrays.unshuffle(8, output[0..30], planes[0..30]));
    try std.testing.expectError(error.OverlappingBuffers, arrays.unshuffle(4, &output, &output));

    var decoder = try zstd.Decoder.init(std.testing.allocator);
    defer decoder.deinit();
    var values: [4]f64 = undefined;
    const bytes = std.mem.sliceAsBytes(&values);
    try std.testing.expectError(error.OverlappingBuffers, arrays.decodeWireWith(f64, &values, bytes, .zstd, &.{}, &decoder));
    var scratch: [64]u8 = undefined;
    try std.testing.expectError(error.OverlappingBuffers, arrays.decodeWireWith(f64, &values, &scratch, .shuffle_zstd, &scratch, &decoder));
}

test "[property] - [array encoder]: round trips every zstd pipeline and type at each preset" {
    for ([_]mzml.zlib.Preset{ .fast, .even, .dense }) |preset| {
        var encoder = arrays.Encoder.init(std.testing.allocator, preset);
        defer encoder.deinit();
        inline for (.{ f32, f64, i32, i64 }) |T| {
            inline for (.{ arrays.Pipeline.zstd, .shuffle_zstd }) |pipeline| {
                var values: [1000]T = undefined;
                for (&values, 0..) |*value, i| value.* = if (@typeInfo(T) == .float) @floatFromInt(i * 3) else @intCast(i * 3);
                const wire = try encoder.encode(T, &values, .{ .pipeline = pipeline });
                var back: [values.len]T = undefined;
                var transformed: [values.len * @sizeOf(T)]u8 = undefined;
                try arrays.decodeWire(T, &back, wire, pipeline, &transformed);
                try std.testing.expectEqualSlices(T, &values, &back);
            }
        }
        const mz = vectors.NUMPRESS_MZ;
        inline for (.{ .{ arrays.Pipeline.linear_zstd, arrays.Pipeline.linear, 1000.0 }, .{ arrays.Pipeline.pic_zstd, arrays.Pipeline.pic, null }, .{ arrays.Pipeline.slof_zstd, arrays.Pipeline.slof, 100.0 } }) |case| {
            const plain_wire = try encoder.encode(f64, &mz, .{ .pipeline = case[1], .fixed_point = case[2] });
            const wire = try encoder.encode(f64, &mz, .{ .pipeline = case[0], .fixed_point = case[2] });
            var transformed: [4096]u8 = undefined;
            var plain: [mz.len]f64 = undefined;
            var back: [mz.len]f64 = undefined;
            try arrays.decodeWire(f64, &plain, plain_wire, case[1], &transformed);
            try arrays.decodeWire(f64, &back, wire, case[0], &transformed);
            try std.testing.expectEqualSlices(f64, &plain, &back);
        }
    }
}

test "[failure] - [arrays]: a zstd pipeline needs a zstd compressor" {
    var zlib_compressor = try mzml.zlib.Compressor.init(std.testing.allocator, .fast);
    defer zlib_compressor.deinit();
    var wire: [256]u8 = undefined;
    const values = [_]f64{ 1, 2 };
    const scratch: arrays.Scratch = .{ .wire = &wire, .transformed = &.{} };
    try std.testing.expectError(error.MissingCompressor, arrays.encodeWire(f64, &values, .{ .pipeline = .zstd }, scratch, null));
    try std.testing.expectError(error.MissingCompressor, arrays.encodeWire(f64, &values, .{ .pipeline = .zstd }, scratch, .{ .zlib = &zlib_compressor }));
    const source: arrays.Source = .of(f64, &values, .{ .pipeline = .shuffle_zstd }, null);
    try std.testing.expectError(error.MissingCompressor, source.check());
}

test "[failure] - [zstd]: refuses aliasing, and a one-call compression that runs out of output is closed" {
    var compressor = try zstd.Compressor.init(std.testing.allocator, .fast);
    defer compressor.deinit();
    var buffer: [256]u8 = undefined;
    try std.testing.expectError(error.OverlappingBuffers, zstd.decompress(buffer[0..128], buffer[64..192]));
    try std.testing.expectError(error.OverlappingBuffers, compressor.compress(buffer[0..128], buffer[64..192]));
    var noise: [4096]u8 = undefined;
    var random = std.Random.DefaultPrng.init(1);
    random.random().bytes(&noise);
    try std.testing.expectError(error.OutputTooSmall, compressor.compress(buffer[0..100], &noise));
    try std.testing.expectError(error.InvalidState, compressor.finish());
    // The compressor still works afterwards.
    var output: [zstd.compressBound(noise.len)]u8 = undefined;
    var back: [noise.len]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &noise, try zstd.decompress(&back, try compressor.compress(&output, &noise)));
}

test "[failure] - [zstd]: compressor calls out of order fail with InvalidState" {
    var compressor = try zstd.Compressor.init(std.testing.allocator, .fast);
    defer compressor.deinit();
    try std.testing.expectError(error.InvalidState, compressor.finish());
    try std.testing.expectError(error.InvalidState, compressor.finishWriter());
    var output: [64]u8 = undefined;
    const source = try compressor.start(&output, 3);
    // finishWriter ends a startWriter frame; this one stays open for finish.
    try std.testing.expectError(error.InvalidState, compressor.finishWriter());
    try source.writeAll("abc");
    var plain: [3]u8 = undefined;
    try std.testing.expectEqualStrings("abc", try zstd.decompress(&plain, try compressor.finish()));
    try std.testing.expectError(error.InvalidState, compressor.finish());
    // finish returns start's output, which a startWriter frame does not have.
    var sink = std.Io.Writer.fixed(&output);
    _ = try compressor.startWriter(&sink, null);
    try std.testing.expectError(error.InvalidState, compressor.finish());
    try compressor.finishWriter();
    try std.testing.expectError(error.InvalidState, compressor.finishWriter());
}
