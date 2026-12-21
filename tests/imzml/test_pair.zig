//! Tests reading imzML pairs: the binary file, and the reader over both files.

const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;
const support = @import("support.zig");

const Array = support.Array;
const Pair = support.Pair;

const MZ_A = [_]f64{ 100.5, 200.25, 300.125 };
const INTENSITY_A = [_]f32{ 1, 2.5, 3 };
const MZ_B = [_]f64{ 150.75, 250.5 };
const INTENSITY_B = [_]f32{ 40, 50 };

fn processedPair(allocator: std.mem.Allocator) !Pair {
    var pair = try Pair.init(allocator, .{});
    errdefer pair.deinit();
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{ .of(f64, &MZ_A, support.MZ), .of(f32, &INTENSITY_A, support.INTENSITY) });
    try pair.spectrum(.{ .x = 2, .y = 1, .z = 3 }, &.{ .of(f64, &MZ_B, support.MZ), .of(f32, &INTENSITY_B, support.INTENSITY) });
    try pair.finish();
    return pair;
}

// Reads every record of a pair with its arrays, for tests that only want the outcome.
fn readAll(allocator: std.mem.Allocator, pair: *const Pair, options: imzml.Reader.Options) !usize {
    var opened: support.Opened = undefined;
    try opened.init(allocator, pair, options);
    defer opened.reader.deinit();
    var decoded = mzml.DecodedArrays.init(allocator, .{});
    defer decoded.deinit();
    var records: usize = 0;
    while (try opened.reader.nextItem(&decoded)) |item| records += @intFromBool(item == .record);
    return records;
}

// Reads the first record of a one-spectrum pair and returns the reader's report of its failure.
fn expectFirstFails(expected: anyerror, pair: *const Pair, decoded_options: mzml.DecodedArrays.Options) !imzml.Diagnostic {
    var opened: support.Opened = undefined;
    try opened.init(std.testing.allocator, pair, .{});
    defer opened.reader.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, decoded_options);
    defer decoded.deinit();
    try std.testing.expectError(expected, opened.reader.next(&decoded));
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    // The failure sticks.
    try std.testing.expectError(error.FailedState, opened.reader.next(&decoded));
    try std.testing.expectError(error.FailedState, opened.reader.readHeader());
    const report = opened.reader.diagnostic().?;
    try std.testing.expectEqual(expected, report.code);
    return report;
}

fn onePair(arrays: []const Array) !Pair {
    var pair = try Pair.init(std.testing.allocator, .{});
    errdefer pair.deinit();
    try pair.spectrum(.{ .x = 1, .y = 1 }, arrays);
    try pair.finish();
    return pair;
}

test "[integration] - [imzML reading]: reads each spectrum's arrays from the binary file where its terms say" {
    var pair = try processedPair(std.testing.allocator);
    defer pair.deinit();
    var opened: support.Opened = undefined;
    try opened.init(std.testing.allocator, &pair, .{});
    defer opened.reader.deinit();
    const reader = &opened.reader;
    // Nothing of either file is read before the first call.
    try std.testing.expectEqual(null, reader.ibd());
    const header = try reader.readHeader();
    try std.testing.expect(header == try reader.readHeader());
    try std.testing.expect(reader.ibd().?.uuid().eql(support.UUID));
    try std.testing.expectEqual(imzml.Mode.processed, (try imzml.mode(header)).?);

    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const first = (try reader.next(&decoded)).?;
    try std.testing.expectEqualStrings("Scan=1", first.id);
    try std.testing.expectEqual(imzml.Position{ .x = 1, .y = 1 }, (try imzml.position(first, header.groups)).?);
    try std.testing.expectEqual(@as(usize, 2), decoded.len());
    const mz = decoded.get(0).?;
    try std.testing.expectEqualSlices(f64, &MZ_A, mz.values.float64);
    try std.testing.expectEqual(mzml.model.ArrayRole.mz, mz.role.?);
    try std.testing.expectEqual(mzml.model.Encoding{ .primitive = .float64, .pipeline = .none }, mz.encoding);
    try std.testing.expectEqual(@as(usize, 0), mz.source_position);
    // An array from the binary file has no text to count.
    try std.testing.expectEqual(mzml.base64.Counts{}, mz.text);
    const intensity = decoded.get(1).?;
    try std.testing.expectEqualSlices(f32, &INTENSITY_A, intensity.values.float32);
    try std.testing.expectEqual(mzml.model.ArrayRole.intensity, intensity.role.?);
    try std.testing.expectEqual(@as(usize, 1), intensity.source_position);

    const second = (try reader.next(&decoded)).?;
    try std.testing.expectEqual(imzml.Position{ .x = 2, .y = 1, .z = 3 }, (try imzml.position(second, header.groups)).?);
    try std.testing.expectEqualSlices(f64, &MZ_B, decoded.get(0).?.values.float64);
    try std.testing.expectEqualSlices(f32, &INTENSITY_B, decoded.get(1).?.values.float32);
    // The last array ends at the file's last byte.
    const last = (try imzml.External.read(second.binaryArrays()[1], header.groups)).?;
    try std.testing.expectEqual(@as(u64, pair.ibd.items.len), last.offset + try last.byteLength());

    try std.testing.expectEqual(null, try reader.next(&decoded));
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    try std.testing.expectEqual(null, try reader.next(&decoded));
    try std.testing.expectEqual(null, reader.diagnostic());
}

test "[integration] - [imzML reading]: follows the offsets of a continuous pair whatever mode it declares" {
    // One m/z array for all three spectra; the document claims the other mode.
    var pair = try Pair.init(std.testing.allocator, .{ .mode = "IMS:1000031" });
    defer pair.deinit();
    const shared = pair.ibd.items.len;
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{ .of(f64, &MZ_A, support.MZ), .of(f32, &INTENSITY_A, support.INTENSITY) });
    var mz: Array = .of(f64, &MZ_A, support.MZ);
    mz.offset = shared;
    mz.stored = false;
    const later = [_]f32{ 7, 8, 9 };
    try pair.spectrum(.{ .x = 2, .y = 1 }, &.{ mz, .of(f32, &later, support.INTENSITY) });
    try pair.spectrum(.{ .x = 3, .y = 1 }, &.{ mz, .of(f32, &INTENSITY_A, support.INTENSITY) });
    try pair.finish();

    var opened: support.Opened = undefined;
    try opened.init(std.testing.allocator, &pair, .{});
    defer opened.reader.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    for ([_][]const f32{ &INTENSITY_A, &later, &INTENSITY_A }) |expected| {
        _ = (try opened.reader.next(&decoded)).?;
        try std.testing.expectEqualSlices(f64, &MZ_A, decoded.get(0).?.values.float64);
        try std.testing.expectEqualSlices(f32, expected, decoded.get(1).?.values.float32);
    }
    try std.testing.expectEqual(null, try opened.reader.next(&decoded));
}

test "[edge] - [imzML reading]: reads each stored type, zlib arrays, and arrays of no values" {
    const f32s = [_]f32{ -1.5, 0, 3.25 };
    const f64s = [_]f64{ 1e-300, -2, 1e300 };
    const i32s = [_]i32{ std.math.minInt(i32), -1, 0, std.math.maxInt(i32) };
    const i64s = [_]i64{ std.math.minInt(i64), 5, std.math.maxInt(i64) };
    const i8s = [_]i8{ -128, -1, 0, 1, 127 };
    const i16s = [_]i16{ -32768, -2, 0, 300, 32767 };
    var compressor = try zmz.zlib.Compressor.init(std.testing.allocator, .fast);
    defer compressor.deinit();
    var packed_f64: [128]u8 = undefined;
    const zlib_f64 = try compressor.compress(&packed_f64, std.mem.sliceAsBytes(&f64s));
    var packed_i16: [128]u8 = undefined;
    const zlib_i16 = try compressor.compress(&packed_i16, std.mem.sliceAsBytes(&i16s));

    var pair = try Pair.init(std.testing.allocator, .{});
    defer pair.deinit();
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{
        .of(f32, &f32s, null),
        .of(f64, &f64s, null),
        .of(i32, &i32s, null),
        .of(i64, &i64s, null),
        .of(i8, &i8s, null),
        .of(i16, &i16s, null),
        .{ .bytes = zlib_f64, .count = f64s.len, .type_term = support.FLOAT64, .compression = support.ZLIB, .encoded_length = zlib_f64.len },
        .{ .bytes = zlib_i16, .count = i16s.len, .type_term = support.INT16, .compression = support.ZLIB, .encoded_length = zlib_i16.len },
        // An array of no values is not read: its offset may be anything, and a zlib one needs
        // no encoded length.
        .{ .count = 0, .offset = 0 },
        .{ .count = 0, .offset = 1 << 40, .type_term = support.INT8, .compression = support.ZLIB },
    });
    // A spectrum without arrays, and one without an array list, are spectra all the same.
    try pair.spectrum(.{ .x = 2, .y = 1 }, &.{});
    try pair.finish();

    var opened: support.Opened = undefined;
    try opened.init(std.testing.allocator, &pair, .{});
    defer opened.reader.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    _ = (try opened.reader.next(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 10), decoded.len());
    try std.testing.expectEqualSlices(f32, &f32s, decoded.get(0).?.values.float32);
    try std.testing.expectEqualSlices(f64, &f64s, decoded.get(1).?.values.float64);
    try std.testing.expectEqualSlices(i32, &i32s, decoded.get(2).?.values.int32);
    try std.testing.expectEqualSlices(i64, &i64s, decoded.get(3).?.values.int64);
    // The narrow types come back as 32-bit integers with their signs.
    try std.testing.expectEqualSlices(i32, &.{ -128, -1, 0, 1, 127 }, decoded.get(4).?.values.int32);
    try std.testing.expectEqualSlices(i32, &.{ -32768, -2, 0, 300, 32767 }, decoded.get(5).?.values.int32);
    try std.testing.expectEqual(mzml.model.ArrayRole.other, decoded.get(5).?.role.?);
    try std.testing.expectEqualSlices(f64, &f64s, decoded.get(6).?.values.float64);
    try std.testing.expectEqual(mzml.model.Encoding{ .primitive = .float64, .pipeline = .zlib }, decoded.get(6).?.encoding);
    try std.testing.expectEqualSlices(i32, &.{ -32768, -2, 0, 300, 32767 }, decoded.get(7).?.values.int32);
    try std.testing.expectEqual(@as(usize, 0), decoded.get(8).?.values.float32.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.get(9).?.values.int32.len);
    try std.testing.expectEqual(@as(usize, 9), decoded.get(9).?.source_position);

    _ = (try opened.reader.next(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    try std.testing.expectEqual(null, try opened.reader.next(&decoded));
}

test "[failure] - [imzML reading]: refuses an array outside the binary file before it sizes any storage" {
    // The limit would refuse this array too; the file's size is what stops it, so nothing was
    // sized for it.
    var past = try onePair(&.{
        .of(f32, &INTENSITY_A, support.INTENSITY),
        .{ .count = 1 << 40, .type_term = support.FLOAT64, .stored = false },
    });
    defer past.deinit();
    const size = past.ibd.items.len;
    var report = try expectFirstFails(error.TruncatedSource, &past, .{});
    try std.testing.expectEqual(imzml.Diagnostic.Id.truncated_source, report.id);
    try std.testing.expectEqual(imzml.Diagnostic.File.binary, report.file);
    try std.testing.expectEqual(imzml.Diagnostic.Operation.read_array, report.operation);
    try std.testing.expectEqual(@as(usize, 0), report.record.?.ordinal);
    try std.testing.expectEqual(@as(usize, 1), report.array_position.?);
    try std.testing.expectEqual(@as(u64, size), report.detail.place.offset);
    try std.testing.expectEqual(@as(u64, 8) << 40, report.detail.place.needed);
    try std.testing.expectEqual(@as(u64, size), report.detail.place.size);

    // One byte past the end is past the end.
    var short: Array = .of(f32, &INTENSITY_A, null);
    short.count = 4;
    var one_past = try onePair(&.{short});
    defer one_past.deinit();
    report = try expectFirstFails(error.TruncatedSource, &one_past, .{});
    try std.testing.expectEqual(@as(u64, 16), report.detail.place.needed);
    try std.testing.expectEqual(@as(u64, 28), report.detail.place.size);

    // An offset past the end, and one so large that offset plus length wraps.
    for ([_]u64{ 29, std.math.maxInt(u64) - 2 }) |offset| {
        var far: Array = .of(f32, &INTENSITY_A, null);
        far.offset = offset;
        var pair = try onePair(&.{far});
        defer pair.deinit();
        _ = try expectFirstFails(error.TruncatedSource, &pair, .{});
    }

    // No array lies inside the UUID.
    var inside: Array = .of(f32, &INTENSITY_A, null);
    inside.offset = 15;
    var early = try onePair(&.{inside});
    defer early.deinit();
    report = try expectFirstFails(error.InvalidValue, &early, .{});
    try std.testing.expectEqual(@as(u64, 15), report.detail.place.offset);

    // A count whose bytes do not fit 64 bits.
    var huge = try onePair(&.{.{ .count = std.math.maxInt(u64) / 2, .type_term = support.FLOAT64, .stored = false }});
    defer huge.deinit();
    report = try expectFirstFails(error.LengthOverflow, &huge, .{});
    try std.testing.expectEqual(imzml.Diagnostic.Id.size_overflow, report.id);
}

test "[failure] - [imzML reading]: applies the array limits and names the one that stopped a read" {
    var pair = try onePair(&.{ .of(f64, &MZ_A, support.MZ), .of(f32, &INTENSITY_A, support.INTENSITY) });
    defer pair.deinit();
    var report = try expectFirstFails(error.LimitExceeded, &pair, .{ .array_bytes = 23 });
    try std.testing.expectEqual(imzml.Diagnostic.Id.limit_exceeded, report.id);
    try std.testing.expectEqual(mzml.Diagnostic.Limit.array_bytes, report.detail.limit.name);
    try std.testing.expectEqual(@as(u64, 23), report.detail.limit.maximum);
    try std.testing.expectEqual(@as(u64, 24), report.detail.limit.needed.?);
    try std.testing.expectEqual(@as(usize, 0), report.array_position.?);
    // Both arrays together: 24 bytes and 12 rounded up to 16.
    report = try expectFirstFails(error.LimitExceeded, &pair, .{ .record_array_bytes = 39 });
    try std.testing.expectEqual(mzml.Diagnostic.Limit.record_array_bytes, report.detail.limit.name);
    try std.testing.expectEqual(@as(usize, 1), report.array_position.?);
    try std.testing.expectEqual(1, try readAll(std.testing.allocator, &pair, .{}));

    // A zlib array's compressed bytes are bounded as its values are.
    var compressor = try zmz.zlib.Compressor.init(std.testing.allocator, .fast);
    defer compressor.deinit();
    var random_bytes: [64]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(&random_bytes);
    var packed_bytes: [128]u8 = undefined;
    const stream = try compressor.compress(&packed_bytes, &random_bytes);
    try std.testing.expect(stream.len > 64);
    var packed_pair = try onePair(&.{.{
        .bytes = stream,
        .count = 16,
        .type_term = support.FLOAT32,
        .compression = support.ZLIB,
        .encoded_length = stream.len,
    }});
    defer packed_pair.deinit();
    report = try expectFirstFails(error.LimitExceeded, &packed_pair, .{ .array_bytes = 64 });
    try std.testing.expectEqual(@as(u64, stream.len), report.detail.limit.needed.?);
    try std.testing.expectEqual(@as(usize, 1), try readAll(std.testing.allocator, &packed_pair, .{}));
}

test "[failure] - [imzML reading]: refuses a zlib array that does not hold exactly its values" {
    var compressor = try zmz.zlib.Compressor.init(std.testing.allocator, .fast);
    defer compressor.deinit();
    var packed_bytes: [128]u8 = undefined;
    const stream = try compressor.compress(&packed_bytes, std.mem.sliceAsBytes(&MZ_A));
    const Case = struct { count: u64, encoded: ?u64, expected: anyerror };
    for ([_]Case{
        .{ .count = 3, .encoded = null, .expected = error.MissingValue },
        .{ .count = 4, .encoded = stream.len, .expected = error.DecodedSizeMismatch },
        .{ .count = 2, .encoded = stream.len, .expected = error.DecodedSizeMismatch },
        // More than the stream could hold, whatever its bytes, so no limit is asked for it.
        .{ .count = 1 << 40, .encoded = stream.len, .expected = error.DecodedSizeMismatch },
        // A stream cut short, and one with a byte after its end.
        .{ .count = 3, .encoded = stream.len - 1, .expected = error.TruncatedInput },
        .{ .count = 3, .encoded = stream.len + 1, .expected = error.TrailingInput },
    }) |case| {
        var pair = try onePair(&.{
            .{ .bytes = stream, .count = case.count, .type_term = support.FLOAT64, .compression = support.ZLIB, .encoded_length = case.encoded },
            .of(f32, &INTENSITY_A, null),
        });
        defer pair.deinit();
        const report = try expectFirstFails(case.expected, &pair, .{});
        if (case.count == 4) {
            try std.testing.expectEqual(@as(u64, 32), report.detail.size.expected);
            try std.testing.expectEqual(@as(u64, 24), report.detail.size.actual);
            try std.testing.expectEqual(imzml.Diagnostic.Id.decoded_size_mismatch, report.id);
        }
    }

    // Zeros, which DEFLATE shrinks the most, still read.
    var dense = try zmz.zlib.Compressor.init(std.testing.allocator, .dense);
    defer dense.deinit();
    const zeros = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(zeros);
    @memset(zeros, 0);
    var small: [4096]u8 = undefined;
    const shrunk = try dense.compress(&small, zeros);
    try std.testing.expect(zeros.len > 800 * shrunk.len);
    var pair = try onePair(&.{.{
        .bytes = shrunk,
        .count = zeros.len / 8,
        .type_term = support.FLOAT64,
        .compression = support.ZLIB,
        .encoded_length = shrunk.len,
    }});
    defer pair.deinit();
    try std.testing.expectEqual(@as(usize, 1), try readAll(std.testing.allocator, &pair, .{}));
}

test "[failure] - [imzML reading]: reports what a document says wrong about an array's place" {
    const Case = struct { array: Array, expected: anyerror };
    for ([_]Case{
        .{ .array = .{ .bytes = "1234", .count = null }, .expected = error.MissingValue },
        .{ .array = .{ .bytes = "1234", .count = 1, .type_term = null }, .expected = error.MissingPrimitive },
        .{ .array = .{ .bytes = "1234", .count = 1, .compression = null }, .expected = error.MissingCompression },
        .{ .array = .{ .bytes = "1234", .count = 1, .type_term = "MS:1000520" }, .expected = error.UnsupportedEncoding },
        .{ .array = .{ .bytes = "1234", .count = 1, .compression = "MS:1002312" }, .expected = error.UnsupportedEncoding },
        // Values in both places: one of them is wrong, and nothing says which.
        .{ .array = .{ .bytes = "1234", .count = 1, .text = "AAAAAA==" }, .expected = error.InvalidStructure },
    }) |case| {
        var pair = try onePair(&.{case.array});
        defer pair.deinit();
        const report = try expectFirstFails(case.expected, &pair, .{});
        try std.testing.expectEqual(imzml.Diagnostic.File.document, report.file);
        try std.testing.expectEqual(@as(usize, 0), report.array_position.?);
        try std.testing.expectEqual(@as(usize, 0), report.record.?.ordinal);
    }
    // White space in the binary element is no text.
    var spaced = try onePair(&.{.{ .bytes = "1234", .count = 1, .text = " \n\t" }});
    defer spaced.deinit();
    try std.testing.expectEqual(@as(usize, 1), try readAll(std.testing.allocator, &spaced, .{}));

    // A document that is not well formed fails as the mzML reader reports it.
    var pair = try processedPair(std.testing.allocator);
    defer pair.deinit();
    const cut = pair.document.items[0 .. pair.document.items.len - 20];
    var plain_input = std.Io.Reader.fixed(cut);
    var plain = try mzml.StreamReader.init(std.testing.allocator, &plain_input, .{});
    defer plain.deinit();
    const expected = failure: {
        while (plain.nextItem() catch |err| break :failure err) |_| {}
        return error.TestUnexpectedResult;
    };
    var input = std.Io.Reader.fixed(cut);
    var reader = try imzml.Reader.init(std.testing.allocator, &input, .{ .bytes = pair.ibd.items }, .{});
    defer reader.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    _ = (try reader.next(&decoded)).?;
    _ = (try reader.next(&decoded)).?;
    try std.testing.expectError(expected, reader.next(&decoded));
    const report = reader.diagnostic().?;
    try std.testing.expectEqual(imzml.Diagnostic.File.document, report.file);
    try std.testing.expectEqual(imzml.Diagnostic.Id.invalid_xml, report.id);
    // The mzML layer's own report is kept whole.
    try std.testing.expectEqualDeep(plain.diagnostic().?, report.detail.document);
    try std.testing.expectError(error.FailedState, reader.next(&decoded));
}

test "[failure] - [imzML reading]: ties the two files by their UUIDs unless told not to" {
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const other = "00000000-0000-4000-8000-000000000001";
    const Case = struct { options: Pair.Options, declared: ?[]const u8, guid_order: bool = false, file: imzml.Diagnostic.File = .binary };
    for ([_]Case{
        .{ .options = .{ .uuid_text = other }, .declared = other },
        // The file's bytes are the declared UUID as a GUID dumped from little-endian memory.
        .{ .options = .{ .uuid_bytes = support.UUID.guidOrder().bytes }, .declared = support.UUID_TEXT, .guid_order = true },
        .{ .options = .{ .uuid_text = null }, .declared = null, .file = .document },
    }) |case| {
        var pair = try Pair.init(std.testing.allocator, case.options);
        defer pair.deinit();
        try pair.spectrum(.{ .x = 1, .y = 1 }, &.{.of(f32, &INTENSITY_A, support.INTENSITY)});
        try pair.finish();
        var opened: support.Opened = undefined;
        try opened.init(std.testing.allocator, &pair, .{});
        defer opened.reader.deinit();
        try std.testing.expectError(error.PairMismatch, opened.reader.readHeader());
        try std.testing.expectError(error.FailedState, opened.reader.next(&decoded));
        const report = opened.reader.diagnostic().?;
        try std.testing.expectEqual(imzml.Diagnostic.Id.pair_mismatch, report.id);
        try std.testing.expectEqual(case.file, report.file);
        try std.testing.expectEqual(case.guid_order, report.detail.pair.guid_order);
        try std.testing.expectEqualSlices(u8, &case.options.uuid_bytes, &report.detail.pair.found.bytes);
        if (case.declared) |text| {
            try std.testing.expect(report.detail.pair.declared.?.eql(try imzml.Uuid.parse(text)));
        } else try std.testing.expectEqual(null, report.detail.pair.declared);
        // A caller who knows the files belong together reads them.
        try std.testing.expectEqual(@as(usize, 1), try readAll(std.testing.allocator, &pair, .{ .uuid = .ignore }));
    }

    // The written forms of one UUID are one UUID.
    for ([_][]const u8{ "{5233F9E6-09B9-4A00-AB01-AF5DF4BE3815}", "5233f9e609b94a00ab01af5df4be3815", " 5233f9e6-09b9-4a00-ab01-af5df4be3815\n" }) |text| {
        var pair = try Pair.init(std.testing.allocator, .{ .uuid_text = text });
        defer pair.deinit();
        try pair.spectrum(.{ .x = 1, .y = 1 }, &.{.of(f32, &INTENSITY_A, support.INTENSITY)});
        try pair.finish();
        try std.testing.expectEqual(@as(usize, 1), try readAll(std.testing.allocator, &pair, .{}));
    }

    // A UUID that cannot be read is the document's fault, and a file too short to hold one the
    // binary file's.
    var unreadable = try Pair.init(std.testing.allocator, .{ .uuid_text = "not-a-uuid" });
    defer unreadable.deinit();
    try unreadable.finish();
    try std.testing.expectError(error.InvalidValue, readAll(std.testing.allocator, &unreadable, .{}));
    try std.testing.expectEqual(@as(usize, 0), try readAll(std.testing.allocator, &unreadable, .{ .uuid = .ignore }));
    var pair = try processedPair(std.testing.allocator);
    defer pair.deinit();
    var input = std.Io.Reader.fixed(pair.document.items);
    var reader = try imzml.Reader.init(std.testing.allocator, &input, .{ .bytes = pair.ibd.items[0..15] }, .{ .uuid = .ignore });
    defer reader.deinit();
    try std.testing.expectError(error.TruncatedSource, reader.readHeader());
    try std.testing.expectEqual(imzml.Diagnostic.Operation.open, reader.diagnostic().?.operation);
    try std.testing.expectEqual(imzml.Diagnostic.File.binary, reader.diagnostic().?.file);
}

test "[integration] - [imzML reading]: reads arrays kept in the document, chromatograms, and metadata alone" {
    const tic = [_]f64{ 10, 20 };
    const times = [_]f64{ 0.5, 1.5 };
    var pair = try Pair.init(std.testing.allocator, .{});
    defer pair.deinit();
    // An array without an offset keeps its values as Base64 text, as in mzML: 1.0 as a 64-bit
    // float.
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{
        .of(f32, &INTENSITY_A, support.INTENSITY),
        .{ .external = false, .text = "AAAAAAAA8D8=", .array_length = 1, .type_term = support.FLOAT64, .role = support.MZ },
    });
    try pair.chromatogram(&.{ .of(f64, &times, "MS:1000595"), .of(f64, &tic, support.INTENSITY) });
    try pair.finish();

    var opened: support.Opened = undefined;
    try opened.init(std.testing.allocator, &pair, .{});
    defer opened.reader.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    var kinds: [8]std.meta.Tag(mzml.model.Item) = undefined;
    var count: usize = 0;
    while (try opened.reader.nextItem(&decoded)) |item| : (count += 1) {
        kinds[count] = item;
        if (item != .record) {
            try std.testing.expectEqual(@as(usize, 0), decoded.len());
            continue;
        }
        if (item.record.node.kind == .spectrum) {
            try std.testing.expectEqualSlices(f32, &INTENSITY_A, decoded.get(0).?.values.float32);
            const kept = decoded.get(1).?;
            try std.testing.expectEqualSlices(f64, &.{1.0}, kept.values.float64);
            try std.testing.expectEqual(mzml.model.ArrayRole.mz, kept.role.?);
            try std.testing.expectEqual(@as(usize, 12), kept.text.text_bytes);
        } else {
            try std.testing.expectEqualSlices(f64, &times, decoded.get(0).?.values.float64);
            try std.testing.expectEqual(mzml.model.ArrayRole.time, decoded.get(0).?.role.?);
            try std.testing.expectEqualSlices(f64, &tic, decoded.get(1).?.values.float64);
        }
    }
    try std.testing.expectEqualSlices(
        std.meta.Tag(mzml.model.Item),
        &.{ .list_start, .record, .list_end, .list_start, .record, .list_end, .run_end },
        kinds[0..count],
    );

    // Without an output nothing is read from the binary file: here it holds only its UUID.
    var input = std.Io.Reader.fixed(pair.document.items);
    var metadata = try imzml.Reader.init(std.testing.allocator, &input, .{ .bytes = pair.ibd.items[0..16] }, .{});
    defer metadata.deinit();
    try std.testing.expectEqualStrings("Scan=1", (try metadata.next(null)).?.id);
    try std.testing.expectEqualStrings("tic0", (try metadata.next(null)).?.id);
    try std.testing.expectEqual(null, try metadata.next(null));
}

const Selection = struct {
    arrays: usize = 0,
    records: usize = 0,
    skip_record: ?[]const u8 = null,

    // Chooses intensity arrays, by a parameter that follows the binary element in no document
    // here but is visible to the callback all the same: the node is complete.
    fn array(data: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
        const self: *Selection = @ptrCast(@alignCast(data.?));
        self.arrays += 1;
        const role = try mzml.model.arrayRole(view.node, view.groups);
        return if (role == .intensity) .retain else .skip;
    }

    fn record(data: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
        const self: *Selection = @ptrCast(@alignCast(data.?));
        self.records += 1;
        // The whole record is there, its array list included.
        if (view.node.child(.binary_data_array_list) == null) return error.UnexpectedElement;
        const skip = self.skip_record orelse return .retain;
        return if (std.mem.eql(u8, view.node.attribute("id").?, skip)) .skip else .retain;
    }
};

test "[integration] - [imzML reading]: reads from neither file what the selector skips" {
    var pair = try Pair.init(std.testing.allocator, .{});
    defer pair.deinit();
    // The m/z arrays claim bytes the file does not have, so reading one would fail.
    const absent: Array = .{ .count = 1 << 20, .type_term = support.FLOAT64, .role = support.MZ, .stored = false, .offset = 1 << 30 };
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{ absent, .of(f32, &INTENSITY_A, support.INTENSITY) });
    try pair.spectrum(.{ .x = 2, .y = 1 }, &.{ absent, absent });
    try pair.spectrum(.{ .x = 3, .y = 1 }, &.{ absent, .of(f32, &INTENSITY_B, support.INTENSITY) });
    try pair.spectrum(.{ .x = 4, .y = 1 }, &.{});
    try pair.finish();

    var selection: Selection = .{ .skip_record = "Scan=2" };
    var opened: support.Opened = undefined;
    try opened.init(std.testing.allocator, &pair, .{
        .reader = .{
            .array_selector = .{ .user_data = &selection, .select = Selection.array, .select_record = Selection.record },
            // Ignored: the reader keeps array text, which says whether an array is in the document.
            .payload = .skip,
        },
    });
    defer opened.reader.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const first = (try opened.reader.next(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 2), first.binaryArrays().len);
    try std.testing.expectEqual(@as(usize, 1), decoded.len());
    try std.testing.expectEqualSlices(f32, &INTENSITY_A, decoded.get(0).?.values.float32);
    try std.testing.expectEqual(@as(usize, 1), decoded.get(0).?.source_position);
    _ = (try opened.reader.next(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    _ = (try opened.reader.next(&decoded)).?;
    try std.testing.expectEqualSlices(f32, &INTENSITY_B, decoded.get(0).?.values.float32);
    _ = (try opened.reader.next(&decoded)).?;
    try std.testing.expectEqual(null, try opened.reader.next(&decoded));
    // The record callback runs once for each record that has arrays, the array callback once for
    // each array of a record it kept.
    try std.testing.expectEqual(@as(usize, 3), selection.records);
    try std.testing.expectEqual(@as(usize, 4), selection.arrays);

    // A callback's error fails the read.
    var failing: Selection = .{};
    var again: support.Opened = undefined;
    try again.init(std.testing.allocator, &pair, .{ .reader = .{ .array_selector = .{ .user_data = &failing, .select = struct {
        fn refuse(_: ?*anyopaque, _: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
            return error.ConflictingParameter;
        }
    }.refuse } } });
    defer again.reader.deinit();
    try std.testing.expectError(error.ConflictingParameter, again.reader.next(&decoded));
    try std.testing.expectEqual(@as(usize, 0), again.reader.diagnostic().?.array_position.?);
}

const Reentering = struct {
    reader: *imzml.Reader = undefined,
    calls: usize = 0,
    refused: usize = 0,

    // Calls the reader back from inside a read, as a careless callback might.
    fn select(data: ?*anyopaque, _: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
        const self: *Reentering = @ptrCast(@alignCast(data.?));
        self.calls += 1;
        if (self.reader.next(null)) |_| {} else |err| self.refused += @intFromBool(err == error.InvalidState);
        if (self.reader.readHeader()) |_| {} else |err| self.refused += @intFromBool(err == error.InvalidState);
        return .retain;
    }
};

test "[failure] - [imzML reading]: refuses a call from a selection callback and finishes the read it interrupted" {
    var pair = try processedPair(std.testing.allocator);
    defer pair.deinit();
    var state: Reentering = .{};
    var opened: support.Opened = undefined;
    try opened.init(
        std.testing.allocator,
        &pair,
        .{ .reader = .{ .array_selector = .{ .user_data = &state, .select = Reentering.select } } },
    );
    defer opened.reader.deinit();
    state.reader = &opened.reader;
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    // Both spectra come back whole and in order: the calls from the callback parsed nothing.
    const first = (try opened.reader.next(&decoded)).?;
    try std.testing.expectEqualStrings("Scan=1", first.id);
    try std.testing.expectEqualSlices(f64, &MZ_A, decoded.get(0).?.values.float64);
    try std.testing.expectEqualSlices(f32, &INTENSITY_A, decoded.get(1).?.values.float32);
    const second = (try opened.reader.next(&decoded)).?;
    try std.testing.expectEqualStrings("Scan=2", second.id);
    try std.testing.expectEqualSlices(f64, &MZ_B, decoded.get(0).?.values.float64);
    try std.testing.expectEqual(null, try opened.reader.next(&decoded));
    try std.testing.expectEqual(@as(usize, 4), state.calls);
    try std.testing.expectEqual(@as(usize, 8), state.refused);
    // A refused call is not a failure of the reader.
    try std.testing.expectEqual(null, opened.reader.diagnostic());
}

test "[failure] - [imzML reading]: leaves the output empty after a failed read, whatever it held" {
    var good = try processedPair(std.testing.allocator);
    defer good.deinit();
    var other = try Pair.init(std.testing.allocator, .{ .uuid_text = "00000000-0000-4000-8000-000000000001" });
    defer other.deinit();
    try other.spectrum(.{ .x = 1, .y = 1 }, &.{.of(f32, &INTENSITY_A, support.INTENSITY)});
    try other.finish();
    var reading: support.Opened = undefined;
    try reading.init(std.testing.allocator, &good, .{});
    defer reading.reader.deinit();
    var failing: support.Opened = undefined;
    try failing.init(std.testing.allocator, &other, .{});
    defer failing.reader.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();

    _ = (try reading.reader.next(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 2), decoded.len());
    // The failing reader's first call fails on its header: nothing of the other read is left.
    try std.testing.expectError(error.PairMismatch, failing.reader.next(&decoded));
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    _ = (try reading.reader.next(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 2), decoded.len());
    // And so does every later call, which only reports the failure.
    try std.testing.expectError(error.FailedState, failing.reader.next(&decoded));
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
}

test "[unit] - [imzML binary file]: reads one array by its place and verifies each kind of checksum" {
    const bytes = support.UUID.bytes ++ "abc".*;
    var ibd = try imzml.Ibd.open(.{ .bytes = &bytes });
    try std.testing.expect(ibd.uuid().eql(support.UUID));
    try ibd.expect(support.UUID);
    try std.testing.expectEqual(null, ibd.diagnostic());

    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const place: imzml.External = .{
        .offset = 16,
        .count = 3,
        .encoded_length = null,
        .storage = .int8,
        .compression = .none,
        .role = .other,
    };
    const values = try ibd.read(place, &decoded);
    try std.testing.expectEqualSlices(i32, &.{ 'a', 'b', 'c' }, values.int32);
    try std.testing.expectEqual(@as(usize, 1), decoded.len());
    try std.testing.expectEqualSlices(i32, &.{ 'a', 'b', 'c' }, decoded.get(0).?.values.int32);
    // A second read replaces the first, and a failed one leaves nothing.
    var later = place;
    later.offset = 17;
    later.count = 2;
    try std.testing.expectEqualSlices(i32, &.{ 'b', 'c' }, (try ibd.read(later, &decoded)).int32);
    later.count = 3;
    try std.testing.expectError(error.TruncatedSource, ibd.read(later, &decoded));
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    try std.testing.expectEqual(@as(u64, 19), ibd.diagnostic().?.detail.place.size);
    _ = try ibd.read(place, &decoded);
    try std.testing.expectEqual(null, ibd.diagnostic());

    // Digests of the whole file, UUID included, computed outside zmz.
    const md5 = "86167af262e4abdbdca5734a02da2956";
    const sha1 = "551075e0ab1d62d867cc2af46ebeaf47d5470158";
    const sha256 = "1468582fed0b9380b8a2ba900855409fb9466a58119fc140c2eb8f24e4d84483";
    try ibd.verify(std.testing.allocator, .md5, md5);
    try ibd.verify(std.testing.allocator, .sha1, sha1);
    try ibd.verify(std.testing.allocator, .sha256, sha256);
    // The text compares without regard to case, and XML white space around it is not text.
    try ibd.verify(std.testing.allocator, .sha1, " 551075E0AB1D62D867CC2AF46EBEAF47D5470158\n");
    try std.testing.expectError(
        error.ChecksumMismatch,
        ibd.verify(std.testing.allocator, .sha1, "551075e0ab1d62d867cc2af46ebeaf47d5470159"),
    );
    const report = ibd.diagnostic().?;
    try std.testing.expectEqual(imzml.Diagnostic.Id.checksum_mismatch, report.id);
    try std.testing.expectEqual(imzml.Diagnostic.Operation.verify, report.operation);
    // Text that is not a digest of the kind is refused before the file is read.
    for ([_][]const u8{ "", md5, sha1[0..39], sha1 ++ "0", "551075e0ab1d62d867cc2af46ebeaf47d547015g" }) |text|
        try std.testing.expectError(error.InvalidValue, ibd.verify(std.testing.failing_allocator, .sha1, text));
    try std.testing.expectError(error.OutOfMemory, ibd.verify(std.testing.failing_allocator, .sha1, sha1));

    // The reports print what a log needs.
    var buffer: [256]u8 = undefined;
    try std.testing.expectError(error.PairMismatch, ibd.expect(support.UUID.guidOrder()));
    try std.testing.expectEqualStrings(
        "[ZMZ0032] open: the two files of a data set do not belong together (PairMismatch); file=binary; declared=e6f93352-b909-004a-ab01-af5df4be3815; found=5233f9e6-09b9-4a00-ab01-af5df4be3815; guid_order=true",
        try std.fmt.bufPrint(&buffer, "{f}", .{ibd.diagnostic().?}),
    );
    try std.testing.expectError(error.TruncatedSource, imzml.Ibd.open(.{ .bytes = bytes[0..15] }));
}

test "[failure] - [imzML binary file]: refuses a file that changed since it was opened" {
    var pair = try processedPair(std.testing.allocator);
    defer pair.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(std.testing.io, "pair.ibd", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, pair.ibd.items);
    const source: imzml.Ibd.Source = .{ .file = .{ .handle = file, .io = std.testing.io } };

    var input = std.Io.Reader.fixed(pair.document.items);
    var reader = try imzml.Reader.init(std.testing.allocator, &input, source, .{});
    defer reader.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    _ = (try reader.next(&decoded)).?;
    try std.testing.expectEqualSlices(f64, &MZ_A, decoded.get(0).?.values.float64);
    var ibd = try imzml.Ibd.open(source);
    try ibd.verify(std.testing.allocator, .sha1, &std.fmt.bytesToHex(sha1Of(pair.ibd.items), .lower));

    try file.writeStreamingAll(std.testing.io, "more");
    try std.testing.expectError(error.StaleSource, reader.next(&decoded));
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    const report = reader.diagnostic().?;
    try std.testing.expectEqual(imzml.Diagnostic.Id.source_changed, report.id);
    try std.testing.expectEqual(imzml.Diagnostic.File.binary, report.file);
    try std.testing.expectEqual(@as(usize, 1), report.record.?.ordinal);
    try std.testing.expectError(error.StaleSource, ibd.verify(std.testing.allocator, .sha1, "551075e0ab1d62d867cc2af46ebeaf47d5470158"));
    const place: imzml.External = .{
        .offset = 16,
        .count = 1,
        .encoded_length = null,
        .storage = .float64,
        .compression = .none,
        .role = .mz,
    };
    try std.testing.expectError(error.StaleSource, ibd.read(place, &decoded));

    // A directory is no binary file.
    const handle: std.Io.File = .{ .handle = directory.dir.handle, .flags = .{ .nonblocking = false } };
    const not_a_file: imzml.Ibd.Source = .{ .file = .{ .handle = handle, .io = std.testing.io } };
    try std.testing.expectError(error.UnsupportedSource, imzml.Ibd.open(not_a_file));
}

test "[failure] - [imzML reading]: checks the binary file once after a record's arrays, and when reading one fails" {
    var pair = try processedPair(std.testing.allocator);
    defer pair.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(std.testing.io, "pair.ibd", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, pair.ibd.items);
    var source: support.CountingIo = .{};
    const io = source.io();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();

    // One check for the two arrays of a record, and none for a record read without them.
    const Change = enum { none, other_size, cut_short };
    for ([_]Change{ .none, .other_size, .cut_short }) |change| {
        var input = std.Io.Reader.fixed(pair.document.items);
        var reader = try imzml.Reader.init(std.testing.allocator, &input, .{ .file = .{ .handle = file, .io = io } }, .{});
        defer reader.deinit();
        _ = try reader.readHeader();
        try std.testing.expectEqual(@as(usize, 1), source.calls);
        source.restart(null);
        _ = (try reader.next(null)).?;
        try std.testing.expectEqual(@as(usize, 0), source.calls + source.reads);
        source.restart(if (change == .other_size) 1 else null);
        // Whenever a file changed, its arrays are refused, as is one that cannot be read for it.
        if (change == .cut_short) try file.setLength(std.testing.io, 20);
        const result = reader.next(&decoded);
        if (change != .none) {
            try std.testing.expectError(error.StaleSource, result);
            try std.testing.expectEqual(@as(usize, 1), source.calls);
            try std.testing.expectEqual(@as(usize, if (change == .cut_short) 1 else 2), source.reads);
            try std.testing.expectEqual(@as(usize, 0), decoded.len());
            const report = reader.diagnostic().?;
            try std.testing.expectEqual(imzml.Diagnostic.Id.source_changed, report.id);
            try std.testing.expectEqual(@as(usize, 1), report.record.?.ordinal);
        } else {
            _ = (try result).?;
            try std.testing.expectEqual(@as(usize, 1), source.calls);
            try std.testing.expectEqual(@as(usize, 2), source.reads);
            try std.testing.expectEqualSlices(f64, &MZ_B, decoded.get(0).?.values.float64);
        }
        source.restart(null);
    }
}

test "[failure] - [imzML reading]: reports a read's own failure after a failed checksum verification" {
    var pair = try processedPair(std.testing.allocator);
    defer pair.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(std.testing.io, "pair.ibd", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, pair.ibd.items);
    var input = std.Io.Reader.fixed(pair.document.items);
    var reader = try imzml.Reader.init(std.testing.allocator, &input, .{ .file = .{ .handle = file, .io = std.testing.io } }, .{});
    defer reader.deinit();
    _ = try reader.readHeader();
    // A digest of the right length that is not the file's.
    try std.testing.expectError(error.ChecksumMismatch, reader.ibd().?.verify(std.testing.allocator, .sha1, "0" ** 40));
    try file.writeStreamingAll(std.testing.io, "more");
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    try std.testing.expectError(error.StaleSource, reader.next(&decoded));
    const report = reader.diagnostic().?;
    try std.testing.expectEqual(error.StaleSource, report.code);
    try std.testing.expectEqual(imzml.Diagnostic.Id.source_changed, report.id);
    try std.testing.expectEqual(imzml.Diagnostic.Operation.read_array, report.operation);
    try std.testing.expectEqual(@as(usize, 0), report.record.?.ordinal);
}

fn sha1Of(bytes: []const u8) [20]u8 {
    var state: zmz.sha1.Sha1 = .{};
    state.update(bytes);
    return state.finalResult();
}

test "[failure] - [imzML reading]: frees everything when an allocation fails" {
    var pair = try processedPair(std.testing.allocator);
    defer pair.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, built: *const Pair) !void {
            if (try readAll(allocator, built, .{}) != 2) return error.TestUnexpectedResult;
        }
    }.run, .{&pair});
}
