//! Verifies Zstandard arrays through every mzML read path, and documents zmz writes with them.

const std = @import("std");
const mzml = @import("zmz").mzml;
const support = @import("support.zig");
const vectors = @import("../binary/zstd_vectors.zig");

const ZSTD_PIPELINES = [_]mzml.arrays.Pipeline{ .zstd, .shuffle_zstd, .linear_zstd, .pic_zstd, .slof_zstd };

// One spectrum whose first array is `text` in `codec`, declaring `length` 64-bit values.
fn zstdDocument(allocator: std.mem.Allocator, text: []const u8, length: usize, codec: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, support.HEADER ++
        "<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='x' index='0' defaultArrayLength='{d}'>" ++
        "<binaryDataArrayList count='1'><binaryDataArray encodedLength='{d}'>" ++
        "<cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/>" ++
        "<cvParam cvRef='MS' accession='{s}' name='codec'/>" ++
        "<cvParam cvRef='MS' accession='MS:1000514' name='m/z array'/><binary>{s}</binary>" ++
        "</binaryDataArray></binaryDataArrayList></spectrum></spectrumList></run></mzML>", .{ length, text.len, codec, text });
}

fn expectOneTwoThree(values: []const f64) !void {
    try std.testing.expectEqual(@as(usize, 3), values.len);
    for (values, [_]f64{ 1, 2, 3 }) |value, expected| try std.testing.expectApproxEqAbs(expected, value, 0.001);
}

// Hands out text in pieces of `step` bytes, as events or a caller's reader might.
const Pieces = struct {
    text: []const u8,
    step: usize,

    pub fn next(self: *Pieces) error{}!?[]const u8 {
        if (self.text.len == 0) return null;
        const piece = self.text[0..@min(self.step, self.text.len)];
        self.text = self.text[piece.len..];
        return piece;
    }
};

test "[integration] - [mzML zstd arrays]: writes every zstd pipeline and reads it back through each read path" {
    const allocator = std.testing.allocator;
    var bytes: std.Io.Writer.Allocating = .init(allocator);
    defer bytes.deinit();
    try support.constructFixture(allocator, &bytes.writer, true, &ZSTD_PIPELINES);
    const document = bytes.written();
    try support.expectEncodedLengths(document);
    var input = std.Io.Reader.fixed(document);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(allocator, .{});
    defer output.deinit();
    var records: usize = 0;
    while (try reader.nextDecodedRecord(&output)) |_| : (records += 1) {
        try std.testing.expectEqual(@as(usize, 2), output.len());
        for (0..2) |position| {
            const array = output.get(position).?;
            try std.testing.expectEqual(ZSTD_PIPELINES[records % ZSTD_PIPELINES.len], array.encoding.pipeline);
            try expectOneTwoThree(array.values.float64);
        }
    }
    try std.testing.expectEqual(2 * ZSTD_PIPELINES.len, records);
    var index = try mzml.IndexedReader.build(allocator, .{ .bytes = document }, .{});
    defer index.deinit();
    for (0..index.entryCount()) |position| {
        const entry = index.entryAt(position).?;
        var decoded = (try index.byIdDecoded(allocator, entry.id, &output)).?;
        decoded.deinit();
        for (0..2) |array| try expectOneTwoThree(output.get(array).?.values.float64);
        var retained = (try index.at(allocator, entry.kind, entry.ordinal)).?;
        defer retained.deinit();
        try output.decodeRecord(retained.value, index.header().groups);
        for (0..2) |array| try expectOneTwoThree(output.get(array).?.values.float64);
        for (retained.value.binaryArrays()) |node| {
            var values: [3]f64 = undefined;
            var wire: [256]u8 = undefined;
            var transformed: [256]u8 = undefined;
            try expectOneTwoThree(
                try mzml.model.decodeArray(f64, &values, node, 3, index.header().groups, .{ .wire = &wire, .transformed = &transformed }),
            );
        }
    }
}

test "[property] - [mzML zstd arrays]: libzstd payloads decode alike from text in pieces of any size" {
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    for ([_]struct { []const u8, mzml.arrays.Pipeline }{
        .{ vectors.F64_ZSTD, .zstd },
        .{ vectors.F64_SHUFFLE_ZSTD, .shuffle_zstd },
        .{ vectors.F64_ZSTD_TWO_FRAMES, .zstd },
        .{ vectors.F64_ZSTD_SKIPPABLE, .zstd },
    }) |case| {
        for ([_]usize{ 1, 2, 3, 5, 64, case[0].len }) |step| {
            var pieces: Pieces = .{ .text = case[0], .step = step };
            const values = try output.decodeArrayText(.{ .primitive = .float64, .pipeline = case[1] }, vectors.F64_VALUES.len, &pieces);
            try std.testing.expectEqualSlices(f64, &vectors.F64_VALUES, values.float64);
            try std.testing.expectEqual(case[0].len, output.get(0).?.text.text_bytes);
        }
    }
}

test "[integration] - [mzML zstd arrays]: reads libzstd payloads from a document, and names a bad one" {
    const allocator = std.testing.allocator;
    var output = mzml.DecodedArrays.init(allocator, .{});
    defer output.deinit();
    for ([_]struct { []const u8, []const u8 }{ .{ vectors.F64_ZSTD, "MS:1003780" }, .{ vectors.F64_SHUFFLE_ZSTD, "MS:1003781" } }) |case| {
        const document = try zstdDocument(allocator, case[0], vectors.F64_VALUES.len, case[1]);
        defer allocator.free(document);
        var input = std.Io.Reader.fixed(document);
        var reader = try mzml.StreamReader.init(allocator, &input, .{});
        defer reader.deinit();
        _ = (try reader.nextDecodedRecord(&output)).?;
        try std.testing.expectEqualSlices(f64, &vectors.F64_VALUES, output.get(0).?.values.float64);
    }
    for ([_]struct { []const u8, anyerror, mzml.Diagnostic.Id }{
        .{ vectors.F64_ZSTD_BAD_CHECKSUM, error.ChecksumMismatch, .array_decode_failed },
        .{ vectors.F64_ZSTD_TRUNCATED, error.TruncatedInput, .array_decode_failed },
        .{ vectors.F64_ZSTD_DICTIONARY, error.UnsupportedDictionary, .array_decode_failed },
        .{ vectors.F64_ZSTD_SHORTER, error.DecodedSizeMismatch, .decoded_size_mismatch },
    }) |case| {
        const document = try zstdDocument(allocator, case[0], vectors.F64_VALUES.len, "MS:1003780");
        defer allocator.free(document);
        var input = std.Io.Reader.fixed(document);
        var reader = try mzml.StreamReader.init(allocator, &input, .{});
        defer reader.deinit();
        try std.testing.expectError(case[1], reader.nextDecodedRecord(&output));
        const report = reader.diagnostic().?;
        try std.testing.expectEqual(case[2], report.id);
        try std.testing.expectEqual(mzml.Diagnostic.Stage.array, report.stage);
        try std.testing.expectEqual(@as(?usize, 0), report.array_position);
    }
    // A payload one value short says how many bytes it held.
    const document = try zstdDocument(allocator, vectors.F64_ZSTD_SHORTER, vectors.F64_VALUES.len, "MS:1003780");
    defer allocator.free(document);
    var input = std.Io.Reader.fixed(document);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    try std.testing.expectError(error.DecodedSizeMismatch, reader.nextDecodedRecord(&output));
    const size = reader.diagnostic().?.detail.size;
    try std.testing.expectEqual(vectors.F64_VALUES.len * 8, size.expected);
    try std.testing.expectEqual(vectors.F64_VALUES.len * 8 - 8, size.actual);
}

test "[failure] - [mzML zstd arrays]: array_bytes bounds a compressed payload as well as its values" {
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{ .array_bytes = vectors.F64_VALUES.len * 8 });
    defer output.deinit();
    // Skippable frames make a payload larger than its values.
    var padded: std.ArrayList(u8) = .empty;
    defer padded.deinit(std.testing.allocator);
    var frame: [8 + 1024]u8 = @splat(0);
    std.mem.writeInt(u32, frame[0..4], 0x184D2A50, .little);
    std.mem.writeInt(u32, frame[4..8], 1024, .little);
    var wire: [1024]u8 = undefined;
    for (0..2) |_| try padded.appendSlice(std.testing.allocator, &frame);
    try padded.appendSlice(std.testing.allocator, try mzml.base64.decode(&wire, vectors.F64_ZSTD));
    var text: [4096]u8 = undefined;
    var pieces: Pieces = .{ .text = try mzml.base64.encode(&text, padded.items), .step = 100 };
    try std.testing.expectError(
        error.LimitExceeded,
        output.decodeArrayText(.{ .primitive = .float64, .pipeline = .zstd }, vectors.F64_VALUES.len, &pieces),
    );
    const limit = output.diagnostic().?.detail.limit;
    try std.testing.expectEqual(mzml.Diagnostic.Limit.array_bytes, limit.name);
}

fn decodeZstdDocument(allocator: std.mem.Allocator, document: []const u8) !void {
    var input = std.Io.Reader.fixed(document);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(allocator, .{});
    defer output.deinit();
    while (try reader.nextDecodedRecord(&output)) |_| {}
}

test "[failure] - [mzML zstd arrays]: decoding cleans up after each failed allocation" {
    var bytes: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer bytes.deinit();
    try support.constructFixture(std.testing.allocator, &bytes.writer, false, &ZSTD_PIPELINES);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeZstdDocument, .{bytes.written()});
}

// One mutated payload, decoded whole by the codec and in pieces by `DecodedArrays`: both give
// the same values or the same error, and neither crashes or reads past its buffers.
fn decodeMutated(output: *mzml.DecodedArrays, wire: []const u8, pipeline: mzml.arrays.Pipeline, count: usize, step: usize) !void {
    const allocator = std.testing.allocator;
    const whole = try allocator.alloc(f64, count);
    defer allocator.free(whole);
    const transformed = try allocator.alloc(u8, try mzml.arrays.wireBound(f64, count, pipeline) + 1);
    defer allocator.free(transformed);
    const expected = mzml.arrays.decodeWire(f64, whole, wire, pipeline, transformed);
    const text = try allocator.alloc(u8, try mzml.base64.encodedSize(wire.len));
    defer allocator.free(text);
    var pieces: Pieces = .{ .text = try mzml.base64.encode(text, wire), .step = step };
    const actual = output.decodeArrayText(.{ .primitive = .float64, .pipeline = pipeline }, count, &pieces);
    if (expected) |_| {
        const values = try actual;
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(whole), std.mem.sliceAsBytes(values.float64));
    } else |err| try std.testing.expectError(err, actual);
}

test "[fuzz] - [mzML zstd arrays]: mutated and cut payloads decode alike whole and in pieces, or fail alike" {
    const allocator = std.testing.allocator;
    var output = mzml.DecodedArrays.init(allocator, .{});
    defer output.deinit();
    const cases = [_]struct { []const u8, mzml.arrays.Pipeline, usize }{
        .{ vectors.F64_ZSTD, .zstd, vectors.F64_VALUES.len },
        .{ vectors.F64_SHUFFLE_ZSTD, .shuffle_zstd, vectors.F64_VALUES.len },
        .{ vectors.F64_ZSTD_TWO_FRAMES, .zstd, vectors.F64_VALUES.len },
        .{ vectors.LINEAR_ZSTD, .linear_zstd, vectors.NUMPRESS_MZ.len },
        .{ vectors.PIC_ZSTD, .pic_zstd, vectors.NUMPRESS_INTENSITY.len },
        .{ vectors.SLOF_ZSTD, .slof_zstd, vectors.NUMPRESS_INTENSITY.len },
    };
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    var wire: [4096]u8 = undefined;
    for (0..300) |_| {
        const case = cases[random.uintLessThan(usize, cases.len)];
        var bytes = try mzml.base64.decode(&wire, case[0]);
        for (0..random.uintAtMost(usize, 4)) |_| bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
        if (random.uintLessThan(u8, 4) == 0) bytes = bytes[0..random.uintAtMost(usize, bytes.len)];
        try decodeMutated(&output, bytes, case[1], case[2], 1 + random.uintAtMost(usize, 200));
    }
}

test "[failure] - [mzML zstd arrays]: a text piece far past array_bytes fails without reserving room for all of it" {
    var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
    {
        var output = mzml.DecodedArrays.init(tracker.allocator(), .{ .array_bytes = 4096 });
        defer output.deinit();
        // 4 MiB of Base64 in one piece, as a retained payload arrives.
        const text = try std.testing.allocator.alloc(u8, 4 << 20);
        defer std.testing.allocator.free(text);
        @memset(text, 'A');
        var pieces: Pieces = .{ .text = text, .step = text.len };
        try std.testing.expectError(
            error.LimitExceeded,
            output.decodeArrayText(.{ .primitive = .float64, .pipeline = .zstd }, 512, &pieces),
        );
        try std.testing.expectEqual(mzml.Diagnostic.Limit.array_bytes, output.diagnostic().?.detail.limit.name);
    }
    try std.testing.expect(tracker.peak < 64 * 1024);
}

test "[property] - [mzML zstd arrays]: no buffer for an array near array_bytes is allocated past it" {
    const limit = 1 << 20;
    var encoder = mzml.arrays.Encoder.init(std.testing.allocator, .fast);
    defer encoder.deinit();
    // 960 KiB, under the limit. Noise does not compress, so its payload is as large as the array; a
    // ramp's payload is small, and the shuffle's buffer grows from it to the array's size at once.
    const values = try std.testing.allocator.alloc(f64, 120 * 1024);
    defer std.testing.allocator.free(values);
    for ([_]bool{ true, false }) |noise| {
        if (noise) {
            var random = std.Random.DefaultPrng.init(5);
            random.random().bytes(std.mem.sliceAsBytes(values));
            for (values) |*value| if (std.math.isNan(value.*)) {
                value.* = 0;
            };
        } else for (values, 0..) |*value, i| value.* = @floatFromInt(i);
        for ([_]mzml.arrays.Pipeline{ .zstd, .shuffle_zstd }) |pipeline| {
            encoder.reset();
            const wire = try encoder.encode(f64, values, .{ .pipeline = pipeline });
            try std.testing.expect(wire.len < limit);
            const text = try std.testing.allocator.alloc(u8, try mzml.base64.encodedSize(wire.len));
            defer std.testing.allocator.free(text);
            // One piece, as a retained payload arrives: list growth alone would reserve half again
            // the piece, past the limit.
            var pieces: Pieces = .{ .text = try mzml.base64.encode(text, wire), .step = text.len };
            var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
            {
                var output = mzml.DecodedArrays.init(tracker.allocator(), .{ .array_bytes = limit });
                defer output.deinit();
                const decoded = try output.decodeArrayText(.{ .primitive = .float64, .pipeline = pipeline }, values.len, &pieces);
                try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(values), std.mem.sliceAsBytes(decoded.float64));
            }
            // The payload buffer, the values, and fixed state (window and decoding tables).
            try std.testing.expect(tracker.peak <= limit + 1 + values.len * @sizeOf(f64) + 256 * 1024);
        }
    }
}

test "[property] - [mzML zstd arrays]: arrays that keep getting longer do not each move the buffers kept between them" {
    // An allocator that never reuses memory, as an arena, would keep every buffer outgrown.
    const count = 600;
    var values: [count]f64 = undefined;
    for (&values, 0..) |*value, i| value.* = @floatFromInt(i);
    var encoder = mzml.arrays.Encoder.init(std.testing.allocator, .fast);
    defer encoder.deinit();
    for (ZSTD_PIPELINES) |pipeline| {
        var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
        var output = mzml.DecodedArrays.init(tracker.allocator(), .{});
        defer output.deinit();
        for (1..count + 1) |length| {
            encoder.reset();
            const fixed_point: ?f64 = switch (pipeline) {
                .linear_zstd => 1000,
                .slof_zstd => 3000,
                else => null,
            };
            const wire = try encoder.encode(f64, values[0..length], .{ .pipeline = pipeline, .fixed_point = fixed_point });
            var text: [count * 12]u8 = undefined;
            var pieces: Pieces = .{ .text = try mzml.base64.encode(&text, wire), .step = 4096 };
            const decoded = try output.decodeArrayText(.{ .primitive = .float64, .pipeline = pipeline }, length, &pieces);
            for (values[0..length], decoded.float64) |value, back| try std.testing.expectApproxEqAbs(value, back, 0.2);
        }
        // Each array's values are sized exactly, so each takes one; the other buffers take a few in
        // all.
        try std.testing.expect(tracker.allocations <= count + 20);
    }
}

test "[property] - [mzML zstd arrays]: payload buffers that grew for an outlier array are released after it" {
    var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
    var output = mzml.DecodedArrays.init(tracker.allocator(), .{});
    defer output.deinit();
    var encoder = mzml.arrays.Encoder.init(std.testing.allocator, .fast);
    defer encoder.deinit();
    // Noise does not compress, so the payload is as large as the array: 2 MiB.
    const big = try std.testing.allocator.alloc(f64, 256 * 1024);
    defer std.testing.allocator.free(big);
    var random = std.Random.DefaultPrng.init(3);
    random.random().bytes(std.mem.sliceAsBytes(big));
    for (big) |*value| if (std.math.isNan(value.*)) {
        value.* = 0;
    };
    for ([_]mzml.arrays.Pipeline{ .zstd, .shuffle_zstd }) |pipeline| {
        encoder.reset();
        const wire = try encoder.encode(f64, big, .{ .pipeline = pipeline });
        const text = try std.testing.allocator.alloc(u8, try mzml.base64.encodedSize(wire.len));
        defer std.testing.allocator.free(text);
        var pieces: Pieces = .{ .text = try mzml.base64.encode(text, wire), .step = 64 * 1024 };
        const values = try output.decodeArrayText(.{ .primitive = .float64, .pipeline = pipeline }, big.len, &pieces);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(big), std.mem.sliceAsBytes(values.float64));
        // What stays held is the values' storage and fixed state, not the payload buffers too.
        try std.testing.expect(tracker.held < big.len * @sizeOf(f64) + 512 * 1024);
    }
}
