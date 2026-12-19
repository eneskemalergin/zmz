//! Tests the imzML index: lookup by pixel, reads from the binary file, and record metadata.

const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;
const support = @import("support.zig");
const CallingAllocator = @import("../mzml/support.zig").CallingAllocator;
const PeakAllocator = @import("../mzml/support.zig").PeakAllocator;

const Array = support.Array;
const Pair = support.Pair;

const MZ = [_]f64{ 100.5, 200.25, 300.125 };
const FIRST = [_]f32{ 1, 2, 3 };
const SECOND = [_]f32{ 4, 5, 6 };
const THIRD = [_]f32{ 7, 8, 9 };

// A 2 by 2 image read in a column order, with one pixel missing, one spectrum without a position,
// and a chromatogram: every spectrum's intensity array comes before its m/z array.
fn imagePair(allocator: std.mem.Allocator) !Pair {
    var pair = try Pair.init(allocator, .{});
    errdefer pair.deinit();
    try pair.spectrum(.{ .x = 2, .y = 1 }, &.{ .of(f32, &FIRST, support.INTENSITY), .of(f64, &MZ, support.MZ) });
    try pair.spectrum(.{}, &.{.of(f32, &SECOND, support.INTENSITY)});
    try pair.spectrum(.{ .x = 1, .y = 2 }, &.{ .of(f32, &SECOND, support.INTENSITY), .of(f64, &MZ, support.MZ), .of(i32, &.{ 1, 2 }, null) });
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{ .of(f32, &THIRD, support.INTENSITY), .of(f64, &MZ, support.MZ) });
    try pair.chromatogram(&.{.of(f64, &MZ, support.INTENSITY)});
    try pair.finish();
    return pair;
}

fn buildIndex(allocator: std.mem.Allocator, pair: *const Pair, options: imzml.IndexedReader.Options) !imzml.IndexedReader {
    return imzml.IndexedReader.build(allocator, .{ .bytes = pair.document.items }, .{ .bytes = pair.ibd.items }, options);
}

fn expectBuildFails(expected: anyerror, pair: *const Pair, options: imzml.IndexedReader.Options) !imzml.Diagnostic {
    var report: ?imzml.Diagnostic = null;
    try std.testing.expectError(expected, imzml.IndexedReader.buildWithDiagnostic(
        std.testing.allocator,
        .{ .bytes = pair.document.items },
        .{ .bytes = pair.ibd.items },
        options,
        &report,
    ));
    try std.testing.expectEqual(expected, report.?.code);
    return report.?;
}

test "[integration] - [imzML index]: finds spectra by pixel and reads their arrays from the binary file" {
    var pair = try imagePair(std.testing.allocator);
    defer pair.deinit();
    var index = try buildIndex(std.testing.allocator, &pair, .{});
    defer index.deinit();
    // Spectra only: the chromatogram is not counted.
    try std.testing.expectEqual(@as(usize, 4), index.len());
    try std.testing.expectEqual(imzml.IndexedReader.Bounds{ .x = .{ 1, 2 }, .y = .{ 1, 2 }, .z = null }, index.bounds().?);
    try std.testing.expectEqual(imzml.Mode.processed, (try imzml.mode(index.header())).?);
    try std.testing.expect(index.ibd().uuid().eql(support.UUID));

    try std.testing.expectEqual(@as(?usize, 0), index.find(.{ .x = 2, .y = 1 }));
    try std.testing.expectEqual(@as(?usize, 2), index.find(.{ .x = 1, .y = 2 }));
    try std.testing.expectEqual(@as(?usize, 3), index.find(.{ .x = 1, .y = 1 }));
    // A pixel no spectrum covers, and a plane none is written in.
    try std.testing.expectEqual(null, index.find(.{ .x = 2, .y = 2 }));
    try std.testing.expectEqual(null, index.find(.{ .x = 1, .y = 1, .z = 1 }));
    try std.testing.expectEqual(null, index.find(.{ .x = 0, .y = 0 }));
    try std.testing.expectEqual(@as(usize, 1), index.count(.{ .x = 1, .y = 1 }));
    try std.testing.expectEqual(@as(usize, 0), index.count(.{ .x = 2, .y = 2 }));

    try std.testing.expectEqual(imzml.Position{ .x = 1, .y = 2 }, index.position(2).?);
    // A spectrum without a position is reachable by its ordinal alone.
    try std.testing.expectEqual(null, index.position(1));
    try std.testing.expectEqual(null, index.position(4));
    try std.testing.expectEqual(null, index.place(1, .mz));
    try std.testing.expectEqual(null, index.place(4, .intensity));
    const place = index.place(3, .mz).?;
    try std.testing.expectEqual(imzml.External.Storage.float64, place.storage);
    try std.testing.expectEqual(@as(u64, 3), place.count);
    try std.testing.expectEqual(mzml.model.ArrayRole.mz, place.role);

    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    // The m/z array first, whatever order the document has them in.
    try index.read(index.find(.{ .x = 1, .y = 1 }).?, &decoded);
    try std.testing.expectEqual(@as(usize, 2), decoded.len());
    try std.testing.expectEqualSlices(f64, &MZ, decoded.get(0).?.values.float64);
    try std.testing.expectEqual(mzml.model.ArrayRole.mz, decoded.get(0).?.role.?);
    try std.testing.expectEqual(@as(usize, 0), decoded.get(0).?.source_position);
    try std.testing.expectEqualSlices(f32, &THIRD, decoded.get(1).?.values.float32);
    try std.testing.expectEqual(@as(usize, 1), decoded.get(1).?.source_position);
    // A spectrum with one of the two gives that one.
    try index.read(1, &decoded);
    try std.testing.expectEqual(@as(usize, 1), decoded.len());
    try std.testing.expectEqualSlices(f32, &SECOND, decoded.get(0).?.values.float32);
    try std.testing.expectEqual(@as(usize, 1), decoded.get(0).?.source_position);

    try std.testing.expectEqualSlices(f32, &FIRST, (try index.readArray(0, .intensity, &decoded)).?.float32);
    try std.testing.expectEqualSlices(f64, &MZ, (try index.readArray(0, .mz, &decoded)).?.float64);
    try std.testing.expectEqual(@as(usize, 1), decoded.len());
    try std.testing.expectEqual(null, try index.readArray(1, .mz, &decoded));
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    // Past the end there is nothing to read, and that is no error.
    try std.testing.expectEqual(null, try index.readArray(4, .intensity, &decoded));
    try index.read(99, &decoded);
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    try std.testing.expectEqual(null, index.diagnostic());
}

test "[property] - [imzML index]: a wrong spectrum count changes what is reserved, never the index" {
    const allocator = std.testing.allocator;
    var pair = try Pair.init(allocator, .{});
    defer pair.deinit();
    const count = 90;
    for (0..count) |i| try pair.spectrum(.{ .x = @intCast(i % 10 + 1), .y = @intCast(i / 10 + 1) }, &.{ .of(f32, &FIRST, support.INTENSITY), .of(f64, &MZ, support.MZ) });
    try pair.finish();
    const document = pair.document.items;
    const list = std.mem.indexOf(u8, document, "<spectrumList ").?;
    const start = std.mem.indexOfPos(u8, document, list, " count=").?;
    const end = std.mem.indexOfScalarPos(u8, document, start + " count='".len, document[start + " count=".len]).? + 1;
    var allocations: usize = 0;
    var peak: usize = 0;
    for ([_][]const u8{ document[start..end], " count='0'", " count='1'", " count='89'", " count='91'", " count='4000000000'", " count='18446744073709551615'", "" }) |declared| {
        const bytes = try std.mem.concat(allocator, u8, &.{ document[0..start], declared, document[end..] });
        defer allocator.free(bytes);
        var tracker: PeakAllocator = .{ .child = allocator };
        var index = try imzml.IndexedReader.build(tracker.allocator(), .{ .bytes = bytes }, .{ .bytes = pair.ibd.items }, .{});
        defer index.deinit();
        if (peak == 0) peak = tracker.peak;
        try std.testing.expect(tracker.peak <= peak * 11 / 10);
        try std.testing.expectEqual(@as(usize, count), index.len());
        try std.testing.expectEqual(index.rows.len, index.rows.capacity);
        // Room is made for the first rows and then for all; a wrong count has them copied once or
        // twice more.
        if (allocations == 0) allocations = tracker.allocations;
        try std.testing.expect(tracker.allocations <= allocations + 2);
        for (0..count) |i| {
            const position: imzml.Position = .{ .x = @intCast(i % 10 + 1), .y = @intCast(i / 10 + 1) };
            try std.testing.expectEqual(@as(?usize, i), index.find(position));
            try std.testing.expectEqual(@as(?imzml.Position, position), index.position(i));
        }
    }
}

test "[edge] - [imzML index]: prefers the lowest plane and the first spectrum among those at one pixel" {
    var pair = try Pair.init(std.testing.allocator, .{});
    defer pair.deinit();
    const one: Array = .of(f32, &FIRST, support.INTENSITY);
    try pair.spectrum(.{ .x = 5, .y = 5, .z = 2 }, &.{one});
    try pair.spectrum(.{ .x = 5, .y = 5, .z = 1 }, &.{one});
    try pair.spectrum(.{ .x = 5, .y = 5 }, &.{one});
    try pair.spectrum(.{ .x = 5, .y = 5, .z = 2 }, &.{one});
    try pair.spectrum(.{ .x = 5, .y = 5 }, &.{one});
    try pair.spectrum(.{ .x = 4294967295, .y = 0, .z = 0 }, &.{one});
    try pair.spectrum(.{ .x = 5, .y = 4, .z = 9 }, &.{one});
    try pair.finish();
    var index = try buildIndex(std.testing.allocator, &pair, .{});
    defer index.deinit();

    // Without a plane asked for: a spectrum that has none, the first of them.
    try std.testing.expectEqual(@as(?usize, 2), index.find(.{ .x = 5, .y = 5 }));
    try std.testing.expectEqual(@as(usize, 5), index.count(.{ .x = 5, .y = 5 }));
    // With one: only spectra written in that plane, the first of them.
    try std.testing.expectEqual(@as(?usize, 1), index.find(.{ .x = 5, .y = 5, .z = 1 }));
    try std.testing.expectEqual(@as(?usize, 0), index.find(.{ .x = 5, .y = 5, .z = 2 }));
    try std.testing.expectEqual(@as(usize, 2), index.count(.{ .x = 5, .y = 5, .z = 2 }));
    try std.testing.expectEqual(null, index.find(.{ .x = 5, .y = 5, .z = 0 }));
    try std.testing.expectEqual(null, index.find(.{ .x = 5, .y = 5, .z = 3 }));
    // Where every spectrum has a plane, the lowest is preferred.
    try std.testing.expectEqual(@as(?usize, 6), index.find(.{ .x = 5, .y = 4 }));
    try std.testing.expectEqual(@as(?usize, 5), index.find(.{ .x = 4294967295, .y = 0 }));
    try std.testing.expectEqual(@as(?usize, 5), index.find(.{ .x = 4294967295, .y = 0, .z = 0 }));
    try std.testing.expectEqual(imzml.IndexedReader.Bounds{ .x = .{ 5, 4294967295 }, .y = .{ 0, 5 }, .z = .{ 0, 9 } }, index.bounds().?);

    // No spectrum, and no spectrum with a position.
    var empty = try Pair.init(std.testing.allocator, .{});
    defer empty.deinit();
    try empty.finish();
    var none = try buildIndex(std.testing.allocator, &empty, .{});
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), none.len());
    try std.testing.expectEqual(null, none.bounds());
    try std.testing.expectEqual(null, none.find(.{ .x = 1, .y = 1 }));
}

test "[failure] - [imzML index]: refuses to build over a spectrum it cannot place, and names it" {
    const good: Array = .of(f32, &FIRST, support.INTENSITY);
    const Case = struct { position: support.Position = .{ .x = 1, .y = 1 }, arrays: []const Array, expected: anyerror, array: ?usize = null };
    for ([_]Case{
        // Half a position would leave the pixel out of the index without a word.
        .{ .position = .{ .x = 1 }, .arrays = &.{good}, .expected = error.InvalidValue },
        .{ .position = .{ .z = 1 }, .arrays = &.{good}, .expected = error.InvalidValue },
        // Two arrays of one role: nothing says which a pixel read means.
        .{ .arrays = &.{ good, .of(f64, &MZ, support.MZ), good }, .expected = error.RepeatedArray, .array = 2 },
        .{ .arrays = &.{ .of(f64, &MZ, support.MZ), .of(f64, &MZ, support.MZ) }, .expected = error.RepeatedArray, .array = 1 },
        // An array of another role is not indexed, but its terms are still read.
        .{ .arrays = &.{ good, .{ .bytes = "1234", .count = null } }, .expected = error.MissingValue, .array = 1 },
        .{ .arrays = &.{ good, .{ .bytes = "1234", .count = 1, .type_term = null } }, .expected = error.MissingPrimitive, .array = 1 },
        .{ .arrays = &.{.{ .bytes = "1234", .count = 1, .text = "AAAA", .role = support.MZ }}, .expected = error.InvalidStructure, .array = 0 },
        // Counts, and the encoded length that a zlib array is read by, are kept in 32 bits.
        .{ .arrays = &.{.{ .count = 1 << 32, .stored = false, .role = support.MZ }}, .expected = error.LimitExceeded, .array = 0 },
        .{ .arrays = &.{.{ .count = 1, .encoded_length = 1 << 32, .compression = support.ZLIB, .stored = false, .role = support.MZ }}, .expected = error.LimitExceeded, .array = 0 },
    }) |case| {
        var pair = try Pair.init(std.testing.allocator, .{});
        defer pair.deinit();
        try pair.spectrum(.{ .x = 3, .y = 3 }, &.{good});
        try pair.spectrum(case.position, case.arrays);
        try pair.finish();
        const report = try expectBuildFails(case.expected, &pair, .{});
        try std.testing.expectEqual(imzml.Diagnostic.Operation.build_index, report.operation);
        try std.testing.expectEqual(imzml.Diagnostic.File.document, report.file);
        try std.testing.expectEqual(@as(usize, 1), report.record.?.ordinal);
        try std.testing.expectEqual(case.array, report.array_position);
    }

    var pair = try imagePair(std.testing.allocator);
    defer pair.deinit();
    // The limits are named, with what was needed where that is known.
    var report = try expectBuildFails(error.LimitExceeded, &pair, .{ .records = 3 });
    try std.testing.expectEqual(mzml.Diagnostic.Limit.records, report.detail.limit.name);
    try std.testing.expectEqual(@as(u64, 3), report.detail.limit.maximum);
    report = try expectBuildFails(error.LimitExceeded, &pair, .{ .index_bytes = 4 * imzml.IndexedReader.ROW_BYTES - 1 });
    try std.testing.expectEqual(mzml.Diagnostic.Limit.index_bytes, report.detail.limit.name);
    try std.testing.expectEqual(@as(u64, 4 * imzml.IndexedReader.ROW_BYTES), report.detail.limit.needed.?);
    var exact = try buildIndex(std.testing.allocator, &pair, .{ .records = 4, .index_bytes = 4 * imzml.IndexedReader.ROW_BYTES });
    exact.deinit();
    _ = try expectBuildFails(error.InvalidOptions, &pair, .{ .records = 1 << 32 });

    // The pair is tied as the forward reader ties it.
    var other = try Pair.init(std.testing.allocator, .{ .uuid_text = "00000000-0000-4000-8000-000000000001" });
    defer other.deinit();
    try other.spectrum(.{ .x = 1, .y = 1 }, &.{good});
    try other.finish();
    report = try expectBuildFails(error.PairMismatch, &other, .{});
    try std.testing.expectEqual(imzml.Diagnostic.Id.pair_mismatch, report.id);
    try std.testing.expect(report.detail.pair.found.eql(support.UUID));
    var ignoring = try buildIndex(std.testing.allocator, &other, .{ .uuid = .ignore });
    ignoring.deinit();
    var absent = try Pair.init(std.testing.allocator, .{ .uuid_text = null });
    defer absent.deinit();
    try absent.finish();
    report = try expectBuildFails(error.PairMismatch, &absent, .{});
    try std.testing.expectEqual(null, report.detail.pair.declared);

    // A document that does not parse reports as the mzML reader reports it.
    var cut_report: ?imzml.Diagnostic = null;
    try std.testing.expect(std.meta.isError(imzml.IndexedReader.buildWithDiagnostic(
        std.testing.allocator,
        .{ .bytes = pair.document.items[0 .. pair.document.items.len - 30] },
        .{ .bytes = pair.ibd.items },
        .{},
        &cut_report,
    )));
    try std.testing.expectEqual(mzml.Diagnostic.Stage.xml, cut_report.?.detail.document.stage);
    var short_report: ?imzml.Diagnostic = null;
    try std.testing.expectError(error.TruncatedSource, imzml.IndexedReader.buildWithDiagnostic(
        std.testing.allocator,
        .{ .bytes = pair.document.items },
        .{ .bytes = pair.ibd.items[0..10] },
        .{},
        &short_report,
    ));
    try std.testing.expectEqual(imzml.Diagnostic.File.binary, short_report.?.file);
}

test "[edge] - [imzML index]: indexes an uncompressed array whatever its encoded length says" {
    // The encoded length of an uncompressed array decides nothing, so a value past 32 bits is
    // not kept and costs the array nothing.
    var pair = try Pair.init(std.testing.allocator, .{});
    defer pair.deinit();
    var wide: Array = .of(f64, &MZ, support.MZ);
    wide.encoded_length = 1 << 32;
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{ wide, .of(f32, &FIRST, support.INTENSITY) });
    try pair.finish();
    var index = try buildIndex(std.testing.allocator, &pair, .{});
    defer index.deinit();
    try std.testing.expectEqual(null, index.place(0, .mz).?.encoded_length);
    try std.testing.expectEqual(@as(u64, 3), index.place(0, .mz).?.count);
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    try index.read(0, &decoded);
    try std.testing.expectEqualSlices(f64, &MZ, decoded.get(0).?.values.float64);
}

test "[failure] - [imzML index]: checks each read against the binary file and reports the spectrum and array" {
    var pair = try Pair.init(std.testing.allocator, .{});
    defer pair.deinit();
    const good: Array = .of(f32, &FIRST, support.INTENSITY);
    var past: Array = .of(f64, &MZ, support.MZ);
    past.count = 4;
    past.stored = false;
    var inside: Array = .of(f32, &FIRST, support.INTENSITY);
    inside.offset = 8;
    inside.stored = false;
    // The build places nothing against the file: a bad place fails the read that uses it.
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{ good, past });
    try pair.spectrum(.{ .x = 2, .y = 1 }, &.{ inside, .of(f64, &MZ, support.MZ) });
    try pair.finish();
    var index = try buildIndex(std.testing.allocator, &pair, .{});
    defer index.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();

    try std.testing.expectError(error.TruncatedSource, index.read(0, &decoded));
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    var report = index.diagnostic().?;
    try std.testing.expectEqual(imzml.Diagnostic.Operation.lookup, report.operation);
    try std.testing.expectEqual(imzml.Diagnostic.File.binary, report.file);
    try std.testing.expectEqual(@as(usize, 0), report.record.?.ordinal);
    // The m/z array is read first and is array 0 of a pixel read.
    try std.testing.expectEqual(@as(usize, 0), report.array_position.?);
    try std.testing.expectEqual(@as(u64, 32), report.detail.place.needed);
    // The array beside it is fine, and a failure does not stop later reads.
    try std.testing.expectEqualSlices(f32, &FIRST, (try index.readArray(0, .intensity, &decoded)).?.float32);
    try std.testing.expectEqual(null, index.diagnostic());

    try std.testing.expectError(error.InvalidValue, index.read(1, &decoded));
    report = index.diagnostic().?;
    try std.testing.expectEqual(@as(usize, 1), report.record.?.ordinal);
    try std.testing.expectEqual(@as(usize, 1), report.array_position.?);
    try std.testing.expectEqual(@as(u64, 8), report.detail.place.offset);
    try std.testing.expectEqualSlices(f64, &MZ, (try index.readArray(1, .mz, &decoded)).?.float64);

    var small = mzml.DecodedArrays.init(std.testing.allocator, .{ .array_bytes = 8 });
    defer small.deinit();
    try std.testing.expectError(error.LimitExceeded, index.readArray(1, .mz, &small));
    try std.testing.expectEqual(mzml.Diagnostic.Limit.array_bytes, index.diagnostic().?.detail.limit.name);
}

test "[integration] - [imzML index]: returns a spectrum's metadata and notices either file changing" {
    var pair = try imagePair(std.testing.allocator);
    defer pair.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const document = try directory.dir.createFile(std.testing.io, "pair.imzML", .{ .read = true });
    defer document.close(std.testing.io);
    try document.writeStreamingAll(std.testing.io, pair.document.items);
    const binary = try directory.dir.createFile(std.testing.io, "pair.ibd", .{ .read = true });
    defer binary.close(std.testing.io);
    try binary.writeStreamingAll(std.testing.io, pair.ibd.items);

    var index = try imzml.IndexedReader.build(
        std.testing.allocator,
        .{ .file = .{ .handle = document, .io = std.testing.io } },
        .{ .file = .{ .handle = binary, .io = std.testing.io } },
        .{},
    );
    defer index.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const at = index.find(.{ .x = 1, .y = 2 }).?;
    try index.read(at, &decoded);
    try std.testing.expectEqualSlices(f32, &SECOND, decoded.get(1).?.values.float32);

    // The record is the mzML record, with the arrays the index does not hold.
    var record = (try index.record(std.testing.allocator, at)).?;
    defer record.deinit();
    try std.testing.expectEqualStrings("Scan=3", record.value.id);
    try std.testing.expectEqual(imzml.Position{ .x = 1, .y = 2 }, (try imzml.position(record.value, index.header().groups)).?);
    const other = (try imzml.External.read(record.value.binaryArrays()[2], index.header().groups)).?;
    try std.testing.expectEqualSlices(i32, &.{ 1, 2 }, (try index.ibd().read(other, &decoded)).int32);
    // Ordinals count spectra, so the chromatogram shifts nothing, and the last spectrum is the last.
    var last = (try index.record(std.testing.allocator, 3)).?;
    defer last.deinit();
    try std.testing.expectEqualStrings("Scan=4", last.value.id);
    try std.testing.expectEqual(null, try index.record(std.testing.allocator, 4));

    try binary.writeStreamingAll(std.testing.io, "more");
    try std.testing.expectError(error.StaleSource, index.read(at, &decoded));
    try std.testing.expectEqual(imzml.Diagnostic.Id.source_changed, index.diagnostic().?.id);
    try std.testing.expectEqual(imzml.Diagnostic.File.binary, index.diagnostic().?.file);
    try document.writeStreamingAll(std.testing.io, " ");
    try std.testing.expectError(error.StaleSource, index.record(std.testing.allocator, at));
    try std.testing.expectEqual(imzml.Diagnostic.File.document, index.diagnostic().?.file);
}

test "[failure] - [imzML index]: an allocator cannot call back into the index it allocates for" {
    var pair = try imagePair(std.testing.allocator);
    defer pair.deinit();
    var index = try buildIndex(std.testing.allocator, &pair, .{});
    defer index.deinit();
    const Hook = struct {
        index: *imzml.IndexedReader,
        other: mzml.DecodedArrays,
        refused: usize = 0,
        accepted: usize = 0,

        fn call(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.index.read(0, &self.other)) |_| {
                self.accepted += 1;
            } else |err| if (err == error.InvalidState) {
                self.refused += 1;
            } else self.accepted += 1;
            if (self.index.record(std.testing.allocator, 0)) |found| {
                self.accepted += 1;
                if (found) |value| {
                    var copy = value;
                    copy.deinit();
                }
            } else |err| if (err == error.InvalidState) {
                self.refused += 1;
            } else self.accepted += 1;
        }
    };
    var hook: Hook = .{ .index = &index, .other = mzml.DecodedArrays.init(std.testing.allocator, .{}) };
    defer hook.other.deinit();
    var calling: CallingAllocator = .{ .child = std.testing.allocator, .context = &hook, .hook = Hook.call };
    var decoded = mzml.DecodedArrays.init(calling.allocator(), .{});
    defer decoded.deinit();
    const at = index.find(.{ .x = 1, .y = 2 }).?;
    try index.read(at, &decoded);
    try std.testing.expectEqualSlices(f32, &SECOND, decoded.get(1).?.values.float32);
    var record = (try index.record(calling.allocator(), at)).?;
    defer record.deinit();
    try std.testing.expectEqualStrings("Scan=3", record.value.id);
    // Each call from the allocator is refused, and leaves the report alone.
    try std.testing.expectEqual(@as(usize, 0), hook.accepted);
    try std.testing.expect(hook.refused != 0);
    try std.testing.expectEqual(null, index.diagnostic());
}

test "[failure] - [imzML index]: checks the binary file once after a pixel's arrays, and when reading one fails" {
    var pair = try imagePair(std.testing.allocator);
    defer pair.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const binary = try directory.dir.createFile(std.testing.io, "pair.ibd", .{ .read = true });
    defer binary.close(std.testing.io);
    try binary.writeStreamingAll(std.testing.io, pair.ibd.items);
    var source: support.CountingIo = .{};
    var index = try imzml.IndexedReader.build(std.testing.allocator, .{ .bytes = pair.document.items }, .{ .file = .{ .handle = binary, .io = source.io() } }, .{});
    defer index.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();

    source.restart(null);
    try index.read(0, &decoded);
    try std.testing.expectEqual(@as(usize, 1), source.calls);
    try std.testing.expectEqual(@as(usize, 2), source.reads);
    source.restart(null);
    _ = (try index.readArray(0, .mz, &decoded)).?;
    try std.testing.expectEqual(@as(usize, 1), source.calls);
    try std.testing.expectEqual(@as(usize, 1), source.reads);
    // Looking a pixel up reads nothing.
    source.restart(null);
    _ = index.find(.{ .x = 1, .y = 1 }).?;
    _ = index.place(0, .mz).?;
    try std.testing.expectEqual(@as(usize, 0), source.calls + source.reads);
    // A file that changed, and one cut short, whose first array cannot be read.
    for ([_]usize{ 2, 1 }) |reads| {
        source.restart(1);
        if (reads == 1) try binary.setLength(std.testing.io, 20);
        try std.testing.expectError(error.StaleSource, index.read(0, &decoded));
        try std.testing.expectEqual(@as(usize, 1), source.calls);
        try std.testing.expectEqual(reads, source.reads);
        try std.testing.expectEqual(@as(usize, 0), decoded.len());
        try std.testing.expectEqual(imzml.Diagnostic.Id.source_changed, index.diagnostic().?.id);
        try std.testing.expectEqual(@as(usize, 0), index.diagnostic().?.record.?.ordinal);
    }
}

test "[failure] - [imzML index]: refuses a document changed between the build and the first record" {
    var pair = try imagePair(std.testing.allocator);
    defer pair.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const document = try directory.dir.createFile(std.testing.io, "pair.imzML", .{ .read = true });
    defer document.close(std.testing.io);
    try document.writeStreamingAll(std.testing.io, pair.document.items);
    var index = try imzml.IndexedReader.build(
        std.testing.allocator,
        .{ .file = .{ .handle = document, .io = std.testing.io } },
        .{ .bytes = pair.ibd.items },
        .{},
    );
    defer index.deinit();
    try document.writeStreamingAll(std.testing.io, "<!-- more -->");
    try std.testing.expectError(error.StaleSource, index.record(std.testing.allocator, 0));
    try std.testing.expectEqual(imzml.Diagnostic.Operation.lookup, index.diagnostic().?.operation);
    // Arrays still read: the binary file is as it was.
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    try index.read(0, &decoded);
    try std.testing.expectEqual(@as(usize, 2), decoded.len());
}

test "[failure] - [imzML index]: frees everything when an allocation fails" {
    var pair = try imagePair(std.testing.allocator);
    defer pair.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, built: *const Pair) !void {
            var index = try buildIndex(allocator, built, .{});
            defer index.deinit();
            var decoded = mzml.DecodedArrays.init(allocator, .{});
            defer decoded.deinit();
            try index.read(index.find(.{ .x = 1, .y = 1 }).?, &decoded);
            var record = (try index.record(allocator, 2)).?;
            defer record.deinit();
            var again = (try index.record(allocator, 0)).?;
            again.deinit();
        }
    }.run, .{&pair});
}
