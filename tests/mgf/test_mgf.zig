//! Tests MGF reading, values read on request, writing, round trips, and the index.

const std = @import("std");
const mgf = @import("zmz").mgf;
const support = @import("../mzml/support.zig");

const MATRIX =
    "COM=Based on the Matrix Science examples\n" ++
    "CHARGE=2+ and 3+\n" ++
    "# a comment\n" ++
    "\n" ++
    "BEGIN IONS\n" ++
    "TITLE=Spectrum 1\n" ++
    "PEPMASS=983.6\n" ++
    "846.60 73\n" ++
    "846.80 44\n" ++
    "END IONS\n" ++
    "\n" ++
    "BEGIN IONS\n" ++
    "TITLE=Spectrum 2\n" ++
    "PEPMASS=1084.9 1234 2+\n" ++
    "SCANS=1278,1280-1284\n" ++
    "RTINSECONDS=25\n" ++
    "345.10 237 3\n" ++
    "370.20 128 2-\n" ++
    "END IONS\n" ++
    "trailing text\n";

fn nthLine(block: *const mgf.Block, index: usize) mgf.Line {
    var lines = block.lines();
    var line = lines.next().?;
    for (0..index) |_| line = lines.next().?;
    return line;
}

fn expectRoundTrip(source: []const u8) !void {
    var input = std.Io.Reader.fixed(source);
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = mgf.Writer.init(&output.writer);
    try writer.copy(try reader.header());
    while (try reader.next()) |block| try writer.copy(block);
    try writer.copy(reader.trailer());
    try writer.finish();
    try std.testing.expectEqualStrings(source, output.written());
}

test "[integration] - [MGF reading]: keeps the header, blocks, leading lines, and trailer as written" {
    var input = std.Io.Reader.fixed(MATRIX);
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.header();
    try std.testing.expectEqual(@as(usize, 4), header.lineCount());
    try std.testing.expectEqualStrings("2+ and 3+", header.get("charge").?);
    try std.testing.expectEqual(mgf.Kind.comment, nthLine(header, 2).kind);

    const first = (try reader.next()).?;
    try std.testing.expectEqualStrings("Spectrum 1", first.title().?);
    try std.testing.expectEqual(@as(usize, 2), first.peakCount());
    try std.testing.expectEqual(@as(u64, 5), first.first_line);
    try std.testing.expect(std.mem.startsWith(u8, first.bytes, "BEGIN IONS\n"));

    const second = (try reader.next()).?;
    try std.testing.expectEqual(mgf.Kind.blank, nthLine(second, 0).kind);
    try std.testing.expectEqual(@as(u64, 11), nthLine(second, 0).number);
    try std.testing.expect(std.mem.startsWith(u8, second.bytes, "\nBEGIN IONS\n"));
    try std.testing.expectEqual(@as(?*mgf.Block, null), try reader.next());
    try std.testing.expectEqualStrings("trailing text\n", reader.trailer().bytes);
    try std.testing.expectEqual(mgf.Kind.other, nthLine(reader.trailer(), 0).kind);
}

test "[property] - [MGF round trip]: copying every part reproduces the input byte for byte" {
    const cases = [_][]const u8{
        MATRIX,
        "",
        "COM=no blocks\r\n",
        "\xEF\xBB\xBFBEGIN IONS\r\nTITLE=bom\r\n100 1\r\nEND IONS\r\n",
        "begin ions\nTITLE=lower\n  100\t5  \nNaN 1\nKEY=after peaks\nend ions",
        "BEGIN IONS\nTITLE=SCAN=1\nNum peaks=1\n1e2 5\nEND IONS\n\n\n",
    };
    for (cases) |source| try expectRoundTrip(source);
}

test "[edge] - [MGF reading]: classifies a byte-order mark, case, and lines inside blocks" {
    const source = "\xEF\xBB\xBFbegin ions\nTITLE=SCAN=1\nNum peaks=2\n# kept\nNaN 1\nabc\nKEY=after peaks\nEnd Ions\n";
    var input = std.Io.Reader.fixed(source);
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const block = (try reader.next()).?;
    try std.testing.expectEqual(@as(usize, 0), (try reader.header()).lineCount());
    try std.testing.expectEqual(mgf.Kind.begin, nthLine(block, 0).kind);
    try std.testing.expectEqualStrings("begin ions", nthLine(block, 0).text);
    try std.testing.expectEqualStrings("SCAN=1", block.title().?);
    try std.testing.expectEqualStrings("2", block.get("NUM PEAKS").?);
    try std.testing.expectEqual(mgf.Kind.comment, nthLine(block, 3).kind);
    try std.testing.expectEqual(@as(usize, 2), block.peakCount());
    try std.testing.expectEqualStrings("after peaks", block.get("key").?);
}

test "[failure] - [MGF reading]: reports nested, stray, and unterminated markers with their line" {
    const cases = [_]struct { source: []const u8, err: anyerror, line: u64 }{
        .{ .source = "BEGIN IONS\nTITLE=a\nBEGIN IONS\nEND IONS\n", .err = error.InvalidStructure, .line = 3 },
        .{ .source = "COM=x\nEND IONS\n", .err = error.InvalidStructure, .line = 2 },
        .{ .source = "BEGIN IONS\nTITLE=a\nEND IONS\nEND IONS\n", .err = error.InvalidStructure, .line = 4 },
        // A truncated block names its open marker.
        .{ .source = "COM=x\nBEGIN IONS\nTITLE=a\n100 1\n", .err = error.TruncatedSource, .line = 2 },
    };
    for (cases) |case| {
        var input = std.Io.Reader.fixed(case.source);
        var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const result = while (true) {
            const block = reader.next() catch |err| break err;
            if (block == null) break error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(case.err, result);
        try std.testing.expectEqual(case.line, reader.diagnostic().?.line.?);
        try std.testing.expectError(error.FailedState, reader.next());
    }
}

test "[failure] - [MGF reading]: names the line, block, and header limits" {
    // Each report names the line that passed the limit: its number, its offset, and the size reached.
    const cases = [_]struct { source: []const u8, limits: mgf.Reader.Limits, name: mgf.Diagnostic.Limit, line: u64, offset: u64, needed: u64 }{
        .{ .source = "BEGIN IONS\nTITLE=0123456789\nEND IONS\n", .limits = .{ .line_bytes = 12 }, .name = .line_bytes, .line = 2, .offset = 11, .needed = 17 },
        .{ .source = "BEGIN IONS\nTITLE=a\nEND IONS\n", .limits = .{ .block_bytes = 20 }, .name = .block_bytes, .line = 3, .offset = 19, .needed = 28 },
        .{ .source = "BEGIN IONS\nTITLE=a\n1 2\nEND IONS\n", .limits = .{ .lines = 3 }, .name = .lines, .line = 4, .offset = 23, .needed = 4 },
        .{ .source = "COM=0123456789\nBEGIN IONS\nEND IONS\n", .limits = .{ .header_bytes = 8 }, .name = .header_bytes, .line = 1, .offset = 0, .needed = 15 },
    };
    for (cases) |case| {
        var input = std.Io.Reader.fixed(case.source);
        var reader = try mgf.Reader.init(std.testing.allocator, &input, .{ .limits = case.limits });
        defer reader.deinit();
        try std.testing.expectError(error.LimitExceeded, reader.next());
        const report = reader.diagnostic().?;
        try std.testing.expectEqual(case.name, report.detail.limit.name);
        try std.testing.expectEqual(case.line, report.line.?);
        try std.testing.expectEqual(case.offset, report.offset.?);
        try std.testing.expectEqual(case.needed, report.detail.limit.needed.?);
    }
    var input = std.Io.Reader.fixed("");
    try std.testing.expectError(error.InvalidOptions, mgf.Reader.init(std.testing.allocator, &input, .{ .limits = .{ .lines = 0 } }));
    // A line is at most 1 GiB.
    try std.testing.expectError(error.InvalidOptions, mgf.Reader.init(std.testing.allocator, &input, .{ .limits = .{ .line_bytes = (1 << 30) + 1 } }));
    var largest = try mgf.Reader.init(std.testing.allocator, &input, .{ .limits = .{ .line_bytes = 1 << 30 } });
    largest.deinit();
}

test "[failure] - [MGF reading]: releases every allocation when one fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var input = std.Io.Reader.fixed(MATRIX);
            var reader = try mgf.Reader.init(allocator, &input, .{});
            defer reader.deinit();
            while (try reader.next()) |_| {}
        }
    }.run, .{});
}

fn readOne(reader: *mgf.Reader, input: *std.Io.Reader, source: []const u8) !*mgf.Block {
    input.* = std.Io.Reader.fixed(source);
    reader.* = try mgf.Reader.init(std.testing.allocator, input, .{});
    return (try reader.next()).?;
}

test "[unit] - [MGF values]: reads peaks around comments and params, and refuses short outputs" {
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const block = try readOne(&reader, &input, "BEGIN IONS\nCHARGE=2+ and 3+ and 4+\n100 1\n# a comment\n200 2 2+\nX=late\n300 3\nEND IONS\n");
    defer reader.deinit();
    var mz: [3]f64 = undefined;
    var intensity: [3]f64 = undefined;
    var charge: [3]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try block.readPeaks(.{ .mz = &mz, .intensity = &intensity, .charge = &charge }));
    try std.testing.expectEqualSlices(f64, &.{ 100, 200, 300 }, &mz);
    try std.testing.expectEqualSlices(f64, &.{ 1, 2, 3 }, &intensity);
    try std.testing.expectEqualSlices(i32, &.{ 0, 2, 0 }, &charge);
    // An output shorter than the peaks or the charges, checked before anything is written.
    var two: [2]i32 = undefined;
    try std.testing.expectError(error.OutputTooSmall, block.readPeaks(.{ .mz = &mz, .intensity = &intensity, .charge = &two }));
    try std.testing.expectError(error.OutputTooSmall, block.charges(&two));
    var all: [3]i32 = undefined;
    try std.testing.expectEqualSlices(i32, &.{ 2, 3, 4 }, (try block.charges(&all)).?);
}

test "[unit] - [MGF values]: reads precursors with optional intensity and charge" {
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const block = try readOne(&reader, &input, "BEGIN IONS\nPEPMASS=983.6\nPEPMASS = 896.05 25674.3\nPEPMASS=498.34 25674.3 2- extra\nEND IONS\n");
    defer reader.deinit();
    var precursors = block.precursors();
    try std.testing.expectEqual(mgf.Precursor{ .mz = 983.6, .intensity = null, .charge = null }, (try precursors.next()).?);
    try std.testing.expectEqual(mgf.Precursor{ .mz = 896.05, .intensity = 25674.3, .charge = null }, (try precursors.next()).?);
    try std.testing.expectEqual(mgf.Precursor{ .mz = 498.34, .intensity = 25674.3, .charge = -2 }, (try precursors.next()).?);
    try std.testing.expectEqual(@as(?mgf.Precursor, null), try precursors.next());
}

test "[unit] - [MGF values]: reads every charge spelling the peers write" {
    const cases = [_]struct { text: []const u8, expected: ?[]const i32 }{
        .{ .text = "2+", .expected = &.{2} },
        .{ .text = "2-", .expected = &.{-2} },
        .{ .text = "+2", .expected = &.{2} },
        .{ .text = "2", .expected = &.{2} },
        .{ .text = "-2-", .expected = &.{-2} },
        .{ .text = "-2+", .expected = &.{-2} },
        .{ .text = "0", .expected = &.{0} },
        .{ .text = "10+", .expected = &.{10} },
        .{ .text = "2+ and 3+", .expected = &.{ 2, 3 } },
        .{ .text = "2+,3+", .expected = &.{ 2, 3 } },
        .{ .text = "2- AND 3-", .expected = &.{ -2, -3 } },
        .{ .text = "", .expected = null },
    };
    for (cases) |case| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(std.testing.allocator);
        try source.print(std.testing.allocator, "BEGIN IONS\nCHARGE={s}\nEND IONS\n", .{case.text});
        var input: std.Io.Reader = undefined;
        var reader: mgf.Reader = undefined;
        const block = try readOne(&reader, &input, source.items);
        defer reader.deinit();
        var buffer: [4]i32 = undefined;
        const got = try block.charges(&buffer);
        if (case.expected) |expected| try std.testing.expectEqualSlices(i32, expected, got.?) else try std.testing.expectEqual(@as(?[]i32, null), got);
    }
}

test "[unit] - [MGF values]: reads retention times and scans as values and ranges" {
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const block = try readOne(&reader, &input, "BEGIN IONS\nSCANS=1278,1280-1284\nRTINSECONDS=-5-3, 1e-2-3e-1,95\nRTINSECONDS[2]=4669.736\nEND IONS\n");
    defer reader.deinit();
    var scans = block.scans().?;
    try std.testing.expectEqual(mgf.Range(u64){ .start = 1278, .end = 1278 }, (try scans.next()).?);
    try std.testing.expectEqual(mgf.Range(u64){ .start = 1280, .end = 1284 }, (try scans.next()).?);
    try std.testing.expectEqual(@as(?mgf.Range(u64), null), try scans.next());
    var times = block.retentionTimes().?;
    try std.testing.expectEqual(mgf.Range(f64){ .start = -5, .end = 3 }, (try times.next()).?);
    try std.testing.expectEqual(mgf.Range(f64){ .start = 1e-2, .end = 3e-1 }, (try times.next()).?);
    try std.testing.expectEqual(mgf.Range(f64){ .start = 95, .end = 95 }, (try times.next()).?);
    try std.testing.expectError(error.InvalidValue, block.retentionTime());
    try std.testing.expectEqualStrings("4669.736", block.get("RTINSECONDS[2]").?);
}

test "[unit] - [MGF values]: reads peaks in line order with optional charges" {
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const block = try readOne(&reader, &input, "BEGIN IONS\n345.10 237 3\n  100\t5  \n370.20 128 2- extra\n1e2 0\nEND IONS\n");
    defer reader.deinit();
    var mz: [4]f64 = undefined;
    var intensity: [4]f64 = undefined;
    var charge: [4]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try block.readPeaks(.{ .mz = &mz, .intensity = &intensity, .charge = &charge }));
    try std.testing.expectEqualSlices(f64, &.{ 345.10, 100, 370.20, 100 }, &mz);
    try std.testing.expectEqualSlices(f64, &.{ 237, 5, 128, 0 }, &intensity);
    try std.testing.expectEqualSlices(i32, &.{ 3, 0, -2, 0 }, &charge);
    try std.testing.expectError(error.OutputTooSmall, block.readPeaks(.{ .mz = mz[0..3], .intensity = &intensity }));
}

test "[failure] - [MGF values]: refuses malformed values with the line, and keeps the first report" {
    const cases = [_]struct { source: []const u8, field: mgf.Diagnostic.Field, line: u64 }{
        .{ .source = "BEGIN IONS\nPEPMASS=\nEND IONS\n", .field = .pepmass, .line = 2 },
        .{ .source = "BEGIN IONS\nPEPMASS=500,5\nEND IONS\n", .field = .pepmass, .line = 2 },
        .{ .source = "BEGIN IONS\nPEPMASS=500 1 x\nEND IONS\n", .field = .pepmass, .line = 2 },
        .{ .source = "BEGIN IONS\nCHARGE=2+ or 3+\nEND IONS\n", .field = .charge, .line = 2 },
        .{ .source = "BEGIN IONS\nSCANS=1,,2\nEND IONS\n", .field = .scans, .line = 2 },
        .{ .source = "BEGIN IONS\n100 1\n100\nEND IONS\n", .field = .peak, .line = 3 },
        .{ .source = "BEGIN IONS\n100 1\nabc\nEND IONS\n", .field = .peak, .line = 3 },
        .{ .source = "BEGIN IONS\n100,5 10\nEND IONS\n", .field = .peak, .line = 2 },
    };
    for (cases) |case| {
        var input: std.Io.Reader = undefined;
        var reader: mgf.Reader = undefined;
        const block = try readOne(&reader, &input, case.source);
        defer reader.deinit();
        var buffer: [4]i32 = undefined;
        var mz: [4]f64 = undefined;
        var intensity: [4]f64 = undefined;
        const result: anyerror!void = switch (case.field) {
            .pepmass => blk: {
                var precursors = block.precursors();
                break :blk if (precursors.next()) |_| {} else |err| err;
            },
            .charge => if (block.charges(&buffer)) |_| {} else |err| err,
            .scans => blk: {
                var scans = block.scans().?;
                while (scans.next()) |item| {
                    if (item == null) break :blk {};
                } else |err| break :blk err;
            },
            .peak => if (block.readPeaks(.{ .mz = &mz, .intensity = &intensity })) |_| {} else |err| err,
            .rtinseconds => unreachable,
        };
        try std.testing.expectError(error.InvalidValue, result);
        try std.testing.expectEqual(case.field, block.diagnostic().?.detail.field);
        try std.testing.expectEqual(case.line, block.diagnostic().?.line.?);
    }
    // A peak line's third column is read only when charges are asked for.
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const block = try readOne(&reader, &input, "BEGIN IONS\n100 1 b2\nEND IONS\n");
    defer reader.deinit();
    var mz: [1]f64 = undefined;
    var intensity: [1]f64 = undefined;
    var charge: [1]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try block.readPeaks(.{ .mz = &mz, .intensity = &intensity }));
    try std.testing.expectError(error.InvalidValue, block.readPeaks(.{ .mz = &mz, .intensity = &intensity, .charge = &charge }));
}

test "[integration] - [MGF writing]: writes params before peaks, charges with signs, and numbers that read back" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = mgf.Writer.init(&output.writer);
    try writer.param("COM", "made by a test");
    try writer.charges(&.{ 2, 3 });
    try writer.begin();
    try writer.param("TITLE", "run7.1034.1034.2");
    try writer.precursor(.{ .mz = 445.12, .intensity = 1.2e5, .charge = -2 });
    try writer.charges(&.{0});
    try writer.retentionTime(1834.12);
    const mz = [_]f64{ 1234.5678901234567, 1e-7, 1e20 };
    const intensity = [_]f64{ 0.1, 2, 3.5 };
    try writer.peaks(&mz, &intensity, &.{ 1, -1, 0 });
    try writer.end();
    try writer.finish();
    try std.testing.expectEqualStrings(
        "COM=made by a test\nCHARGE=2+ and 3+\nBEGIN IONS\nTITLE=run7.1034.1034.2\nPEPMASS=445.12 120000 2-\nCHARGE=0\n" ++
            "RTINSECONDS=1834.12\n1234.5678901234567 0.1 1+\n1e-7 2 1-\n1e20 3.5 0\nEND IONS\n",
        output.written(),
    );

    var input = std.Io.Reader.fixed(output.written());
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const block = (try reader.next()).?;
    var got_mz: [3]f64 = undefined;
    var got_intensity: [3]f64 = undefined;
    var got_charge: [3]i32 = undefined;
    _ = try block.readPeaks(.{ .mz = &got_mz, .intensity = &got_intensity, .charge = &got_charge });
    try std.testing.expectEqualSlices(f64, &mz, &got_mz);
    try std.testing.expectEqualSlices(f64, &intensity, &got_intensity);
    try std.testing.expectEqualSlices(i32, &.{ 1, -1, 0 }, &got_charge);
    try std.testing.expectEqual(@as(?f64, 1834.12), try block.retentionTime());
}

test "[failure] - [MGF writing]: refuses order, value, and state errors without writing, and stays usable" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const Step = enum { param_after_peaks, end_outside, begin_inside, header_after_block, value_space, key_equals, key_newline, nan_peak, charge_without_intensity, finish_inside };
    inline for (std.meta.tags(Step)) |step| {
        output.clearRetainingCapacity();
        var writer = mgf.Writer.init(&output.writer);
        const expected: anyerror = switch (step) {
            .param_after_peaks, .end_outside, .begin_inside, .header_after_block, .finish_inside => error.InvalidState,
            else => error.InvalidValue,
        };
        const result: anyerror!void = switch (step) {
            .param_after_peaks => blk: {
                try writer.begin();
                try writer.peaks(&.{1}, &.{1}, null);
                break :blk writer.param("TITLE", "late");
            },
            .end_outside => writer.end(),
            .begin_inside => blk: {
                try writer.begin();
                break :blk writer.begin();
            },
            .header_after_block => blk: {
                try writer.begin();
                try writer.end();
                break :blk writer.param("COM", "late");
            },
            .value_space => writer.param("COM", " padded"),
            .key_equals => writer.param("A=B", "x"),
            .key_newline => writer.param("A", "x\ny"),
            .nan_peak => blk: {
                try writer.begin();
                break :blk writer.peaks(&.{std.math.nan(f64)}, &.{1}, null);
            },
            .charge_without_intensity => blk: {
                try writer.begin();
                break :blk writer.precursor(.{ .mz = 1, .charge = 2 });
            },
            .finish_inside => blk: {
                try writer.begin();
                break :blk writer.finish();
            },
        };
        try std.testing.expectError(expected, result);
        try std.testing.expectEqual(expected, writer.diagnostic().?.code);
        // Nothing of the refused call was written, and the writer goes on.
        const written = output.written().len;
        try std.testing.expect(written == 0 or output.written()[written - 1] == '\n');
        writer.end() catch {};
        try writer.begin();
        try writer.end();
        try writer.finish();
        try std.testing.expectEqual(expected, writer.diagnostic().?.code);
    }
}

test "[failure] - [MGF writing]: a sink failure stops the writer and refuses charges and ranges it cannot write back" {
    var small: [12]u8 = undefined;
    var sink = std.Io.Writer.fixed(&small);
    var writer = mgf.Writer.init(&sink);
    try std.testing.expectError(error.WriteFailed, writer.param("TITLE", "longer than the sink"));
    try std.testing.expectError(error.FailedState, writer.begin());
    try std.testing.expectEqual(mgf.Diagnostic.Id.write_failed, writer.diagnostic().?.id);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var usable = mgf.Writer.init(&output.writer);
    try usable.begin();
    try std.testing.expectError(error.InvalidValue, usable.charges(&.{std.math.minInt(i32)}));
    try std.testing.expectError(error.InvalidValue, usable.precursor(.{ .mz = 1, .intensity = 1, .charge = std.math.minInt(i32) }));
    try std.testing.expectError(error.InvalidValue, usable.scans(&.{.{ .start = 9, .end = 7 }}));
    try std.testing.expectError(error.InvalidValue, usable.retentionTimes(&.{ .{ .start = 1, .end = 2 }, .{ .start = std.math.nan(f64), .end = 3 } }));
    try usable.end();
    try std.testing.expectEqualStrings("BEGIN IONS\nEND IONS\n", output.written());
}

test "[integration] - [MGF index]: finds blocks by position and title from bytes and files" {
    const source = MATRIX ++ "BEGIN IONS\nTITLE=Spectrum 1\nEND IONS\nBEGIN IONS\nPEPMASS=1\nEND IONS\n";
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(std.testing.io, "index.mgf", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, source);
    for ([_]mgf.IndexedReader.Source{ .{ .bytes = source }, .{ .file = .{ .handle = file, .io = std.testing.io } } }) |indexed_source| {
        var index = try mgf.IndexedReader.build(std.testing.allocator, indexed_source, .{});
        defer index.deinit();
        try std.testing.expectEqual(@as(usize, 4), index.entryCount());
        var second = (try index.byTitle(std.testing.allocator, "Spectrum 2")).?;
        defer second.deinit();
        try std.testing.expectEqualStrings("Spectrum 2", second.block.title().?);
        try std.testing.expectEqual(@as(usize, 2), second.block.peakCount());
        try std.testing.expectEqual(@as(u64, 11), second.block.first_line);
        var buffer: [2]i32 = undefined;
        try std.testing.expectEqualSlices(i32, &.{}, (try second.block.charges(&buffer)) orelse &.{});
        try std.testing.expectError(error.AmbiguousId, index.byTitle(std.testing.allocator, "Spectrum 1"));
        try std.testing.expectEqual(@as(?mgf.IndexedReader.OwnedBlock, null), try index.byTitle(std.testing.allocator, "absent"));
        var last = (try index.at(std.testing.allocator, 3)).?;
        defer last.deinit();
        try std.testing.expectEqual(@as(?[]const u8, null), last.block.title());
        try std.testing.expectEqual(@as(?mgf.IndexedReader.OwnedBlock, null), try index.at(std.testing.allocator, 4));
        // Each block's bytes are the reader's, leading lines included.
        var input = std.Io.Reader.fixed(source);
        var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        var position: usize = 0;
        while (try reader.next()) |block| : (position += 1) {
            var owned = (try index.at(std.testing.allocator, position)).?;
            defer owned.deinit();
            try std.testing.expectEqualStrings(block.bytes, owned.block.bytes);
            try std.testing.expectEqualSlices(mgf.Param, block.params, owned.block.params);
            try std.testing.expectEqual(block.line_count, owned.block.line_count);
            try std.testing.expectEqual(block.peak_count, owned.block.peak_count);
            try std.testing.expectEqual(block.peak_start, owned.block.peak_start);
            try std.testing.expectEqual(block.peak_end, owned.block.peak_end);
        }
    }
}

test "[property] - [MGF index]: a title finds its own block, wherever others are missing or repeated" {
    const allocator = std.testing.allocator;
    const count = 120;
    // Blocks without a title, and blocks with the title of an earlier one.
    for ([_][]const usize{ &.{}, &.{0}, &.{1}, &.{ 40, 41, 90 }, &.{count - 1} }) |missing| {
        for ([_][]const usize{ &.{}, &.{2}, &.{ 60, 61 }, &.{count - 2} }) |repeated| {
            var source: std.Io.Writer.Allocating = .init(allocator);
            defer source.deinit();
            for (0..count) |position| {
                try source.writer.writeAll("BEGIN IONS\n");
                if (std.mem.indexOfScalar(usize, missing, position) == null)
                    try source.writer.print("TITLE=block {d}\n", .{if (std.mem.indexOfScalar(usize, repeated, position) != null) 5 else position});
                try source.writer.print("PEPMASS={d}\nEND IONS\n", .{position + 1});
            }
            var index = try mgf.IndexedReader.build(allocator, .{ .bytes = source.written() }, .{});
            defer index.deinit();
            try std.testing.expectEqual(@as(usize, count), index.entryCount());
            try std.testing.expectEqual(index.entries.items.len, index.entries.capacity);
            for (0..count) |position| {
                var at = (try index.at(allocator, position)).?;
                defer at.deinit();
                var precursors = at.block.precursors();
                try std.testing.expectEqual(@as(f64, @floatFromInt(position + 1)), (try precursors.next()).?.mz);
                var title: [16]u8 = undefined;
                const named = index.byTitle(allocator, try std.fmt.bufPrint(&title, "block {d}", .{position}));
                const is = struct {
                    fn in(list: []const usize, value: usize) bool {
                        return std.mem.indexOfScalar(usize, list, value) != null;
                    }
                }.in;
                if (position == 5 and repeated.len != 0) {
                    try std.testing.expectError(error.AmbiguousId, named);
                } else if (is(missing, position) or is(repeated, position)) {
                    try std.testing.expectEqual(@as(?mgf.IndexedReader.OwnedBlock, null), try named);
                } else {
                    var found = (try named).?;
                    defer found.deinit();
                    try std.testing.expectEqual(at.block.offset, found.block.offset);
                }
            }
        }
    }
}

test "[property] - [MGF index]: keeps a block with a title of its own in few bytes" {
    var kept: [2]usize = undefined;
    const counts = [_]usize{ 1000, 9000 };
    for (counts, &kept) |count, *held| {
        var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer source.deinit();
        for (0..count) |position| try source.writer.print("BEGIN IONS\nTITLE=run.{d}.{d}.2\nEND IONS\n", .{ position + 1, position + 1 });
        var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
        var index = try mgf.IndexedReader.build(tracker.allocator(), .{ .bytes = source.written() }, .{});
        defer index.deinit();
        held.* = tracker.held;
    }
    // 16 for the span, 10 for the table, and 5 for the title: a list of its block would add 4.
    try std.testing.expect(kept[1] - kept[0] <= (counts[1] - counts[0]) * 33);

    // Without a title a block is its span alone, held twice while the list moves.
    var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
    var untitled = try mgf.IndexedReader.build(tracker.allocator(), .{ .bytes = "BEGIN IONS\nEND IONS\n" ** 3000 }, .{});
    defer untitled.deinit();
    try std.testing.expect(tracker.held <= 3000 * 16 + 400 and tracker.peak <= 3000 * 34);
}

test "[property] - [MGF index]: a guess at the blocks to come costs little when it is wrong" {
    // Blocks alike; short ones first, so the guesses are too high; and one that is most of the
    // source first, so they are too low.
    const Shape = struct { short: usize, long: usize, lines: usize, long_first: bool = false, peak: usize, allocations: usize };
    for ([_]Shape{
        .{ .short = 6000, .long = 0, .lines = 0, .peak = 6000 * 60, .allocations = 60 },
        .{ .short = 300, .long = 60, .lines = 5000, .peak = 400_000, .allocations = 60 },
        .{ .short = 1000, .long = 1, .lines = 200_000, .long_first = true, .peak = std.math.maxInt(usize), .allocations = 110 },
    }) |shape| {
        var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer source.deinit();
        const count = shape.short + shape.long;
        for (0..count) |position| {
            try source.writer.print("BEGIN IONS\nTITLE=run.{d}.{d}.2\n", .{ position + 1, position + 1 });
            if (if (shape.long_first) position < shape.long else position >= shape.short) try source.writer.splatBytesAll("100.5 1\n", shape.lines);
            try source.writer.writeAll("END IONS\n");
        }
        var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
        var index = try mgf.IndexedReader.build(tracker.allocator(), .{ .bytes = source.written() }, .{});
        defer index.deinit();
        try std.testing.expect(tracker.held <= count * 36 + 1000 and tracker.peak <= shape.peak and tracker.allocations <= shape.allocations);
        for (0..count) |position| {
            var title: [32]u8 = undefined;
            var block = (try index.byTitle(std.testing.allocator, try std.fmt.bufPrint(&title, "run.{d}.{d}.2", .{ position + 1, position + 1 }))).?;
            defer block.deinit();
            try std.testing.expectEqual(@as(u64, index.entries.items[position].offset), block.block.offset);
        }
    }
}

test "[failure] - [MGF index]: reserves no more than its limits leave" {
    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    for (0..3000) |position| try source.writer.print("BEGIN IONS\nTITLE=run.{d}.{d}.2\nEND IONS\n", .{ position + 1, position + 1 });
    for ([_]mgf.IndexedReader.Options{ .{ .index_bytes = 7400 }, .{ .records = 170 } }) |options| {
        var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
        try std.testing.expectError(error.LimitExceeded, mgf.IndexedReader.build(tracker.allocator(), .{ .bytes = source.written() }, options));
        // The lists and the table in use, and those they are moved to: about 53 bytes a block.
        try std.testing.expect(tracker.peak <= 12_000);
    }
}

test "[failure] - [MGF index]: refuses a source longer than its offsets can say" {
    // Refused by its length alone: nothing past the first bytes is read.
    const longest: []const u8 = @as([]const u8, MATRIX).ptr[0 .. 1 << 48];
    try std.testing.expectError(error.LimitExceeded, mgf.IndexedReader.build(std.testing.allocator, .{ .bytes = longest }, .{}));
}

test "[failure] - [MGF index]: bounds records and index bytes and reports a changed file" {
    var report: ?mgf.Diagnostic = null;
    try std.testing.expectError(error.LimitExceeded, mgf.IndexedReader.buildWithDiagnostic(std.testing.allocator, .{ .bytes = MATRIX }, .{ .records = 1 }, &report));
    try std.testing.expectEqual(mgf.Diagnostic.Limit.records, report.?.detail.limit.name);
    try std.testing.expectError(error.LimitExceeded, mgf.IndexedReader.buildWithDiagnostic(std.testing.allocator, .{ .bytes = MATRIX }, .{ .index_bytes = 30 }, &report));
    try std.testing.expectEqual(mgf.Diagnostic.Limit.index_bytes, report.?.detail.limit.name);
    try std.testing.expectError(error.InvalidStructure, mgf.IndexedReader.buildWithDiagnostic(std.testing.allocator, .{ .bytes = "END IONS\n" }, .{}, &report));
    try std.testing.expectEqual(@as(u64, 1), report.?.line.?);

    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(std.testing.io, "changed.mgf", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, MATRIX);
    var index = try mgf.IndexedReader.build(std.testing.allocator, .{ .file = .{ .handle = file, .io = std.testing.io } }, .{});
    defer index.deinit();
    try file.writeStreamingAll(std.testing.io, "more\n");
    try std.testing.expectError(error.StaleSource, index.at(std.testing.allocator, 0));
}

test "[failure] - [MGF index]: refuses titles chosen to share hash slots, once each or repeated" {
    for ([_]usize{ 1, 2 }) |copies| {
        var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer source.deinit();
        for (support.crowdedIds()) |id| for (0..copies) |_|
            try source.writer.print("BEGIN IONS\nTITLE=scan={d}\nEND IONS\n", .{id});
        var report: ?mgf.Diagnostic = null;
        try std.testing.expectError(error.LimitExceeded, mgf.IndexedReader.buildWithDiagnostic(std.testing.allocator, .{ .bytes = source.written() }, .{}, &report));
        try std.testing.expectEqual(mgf.Diagnostic.Limit.id_search, report.?.detail.limit.name);
    }
}

test "[failure] - [MGF index]: charges each title its stored bytes, its table share, and its block" {
    // Distinct titles of letters only, so each is stored whole: at least its own bytes.
    const count = 64;
    const length = 12;
    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    for (0..count) |index| {
        var title: [length]u8 = @splat('a');
        title[0] = 'a' + @as(u8, @intCast(index % 26));
        title[1] = 'a' + @as(u8, @intCast(index / 26));
        try source.writer.print("BEGIN IONS\nTITLE={s}\n100 1\nEND IONS\n", .{&title});
    }
    // 16 bytes an entry, and for each title its bytes, 16 for the table, and 4 for its block.
    const at_least = count * (16 + length + 16 + 4);
    var report: ?mgf.Diagnostic = null;
    try std.testing.expectError(error.LimitExceeded, mgf.IndexedReader.buildWithDiagnostic(std.testing.allocator, .{ .bytes = source.written() }, .{ .index_bytes = at_least - 1 }, &report));
    try std.testing.expectEqual(mgf.Diagnostic.Limit.index_bytes, report.?.detail.limit.name);
    var index = try mgf.IndexedReader.build(std.testing.allocator, .{ .bytes = source.written() }, .{ .index_bytes = at_least * 2 });
    index.deinit();
}

test "[unit] - [MGF diagnostics]: an error shared with mzML gets mzML's ID" {
    try std.testing.expectEqual(mgf.Diagnostic.Id.invalid_state, mgf.Diagnostic.idOf(error.FailedState));
    try std.testing.expectEqual(mgf.Diagnostic.Id.invalid_state, mgf.Diagnostic.idOf(error.InvalidState));
    try std.testing.expectEqual(mgf.Diagnostic.Id.canceled, mgf.Diagnostic.idOf(error.Canceled));
    try std.testing.expectEqual(mgf.Diagnostic.Id.source_changed, mgf.Diagnostic.idOf(error.StaleSource));
}

test "[failure] - [MGF index]: lookups free what they took when an allocation fails" {
    // MATRIX's titles plus "Spectrum 1" twice more, so the repeated-title path runs too.
    const source = MATRIX ++ "BEGIN IONS\nTITLE=Spectrum 1\nEND IONS\nBEGIN IONS\nTITLE=Spectrum 1\nEND IONS\n";
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, bytes: []const u8) !void {
            var index = try mgf.IndexedReader.build(allocator, .{ .bytes = bytes }, .{});
            defer index.deinit();
            for (0..index.entryCount()) |position| {
                var block = (try index.at(allocator, position)).?;
                block.deinit();
            }
            var titled = (try index.byTitle(allocator, "Spectrum 2")).?;
            titled.deinit();
            if (index.byTitle(allocator, "Spectrum 1")) |_| return error.TestUnexpectedResult else |err| if (err != error.AmbiguousId) return err;
        }
    }.run, .{source});
}

test "[failure] - [MGF index]: holds exactly as many blocks as records allows, and names its failures" {
    var probe = try mgf.IndexedReader.build(std.testing.allocator, .{ .bytes = MATRIX }, .{});
    const count = probe.entryCount();
    probe.deinit();
    var exact = try mgf.IndexedReader.build(std.testing.allocator, .{ .bytes = MATRIX }, .{ .records = count });
    exact.deinit();
    var report: ?mgf.Diagnostic = null;
    try std.testing.expectError(error.LimitExceeded, mgf.IndexedReader.buildWithDiagnostic(std.testing.allocator, .{ .bytes = MATRIX }, .{ .records = count - 1 }, &report));
    try std.testing.expectEqual(mgf.Diagnostic.Id.limit_exceeded, report.?.id);

    const repeated = MATRIX ++ "BEGIN IONS\nTITLE=Spectrum 1\nEND IONS\n";
    var index = try mgf.IndexedReader.build(std.testing.allocator, .{ .bytes = repeated }, .{});
    defer index.deinit();
    try std.testing.expectError(error.AmbiguousId, index.byTitle(std.testing.allocator, "Spectrum 1"));
    try std.testing.expectEqual(mgf.Diagnostic.Id.ambiguous_id, index.diagnostic().?.id);
    // The failure does not stop the index, and the next lookup clears its report.
    var first = (try index.at(std.testing.allocator, 0)).?;
    first.deinit();
    try std.testing.expect(index.diagnostic() == null);

    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(std.testing.io, "changed.mgf", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, MATRIX);
    var on_disk = try mgf.IndexedReader.build(std.testing.allocator, .{ .file = .{ .handle = file, .io = std.testing.io } }, .{});
    defer on_disk.deinit();
    try file.writeStreamingAll(std.testing.io, "more\n");
    try std.testing.expectError(error.StaleSource, on_disk.at(std.testing.allocator, 0));
    try std.testing.expectEqual(mgf.Diagnostic.Id.source_changed, on_disk.diagnostic().?.id);
}

test "[failure] - [MGF index]: checks the source once before reading and once before returning" {
    const Source = struct {
        calls: usize = 0,
        reads: usize = 0,
        fail_at: ?usize = null,

        fn stat(data: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.calls += 1;
            var result = try file.stat(std.testing.io);
            if (self.fail_at == self.calls) result.size += 1;
            return result;
        }

        fn read(data: ?*anyopaque, file: std.Io.File, slices: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.reads += 1;
            return std.testing.io.vtable.fileReadPositional(std.testing.io.userdata, file, slices, offset);
        }
    };
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(std.testing.io, "rewritten.mgf", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, MATRIX);
    var source: Source = .{};
    var vtable = std.Io.failing.vtable.*;
    vtable.fileStat = Source.stat;
    vtable.fileReadPositional = Source.read;
    const io: std.Io = .{ .userdata = &source, .vtable = &vtable };
    var index = try mgf.IndexedReader.build(std.testing.allocator, .{ .file = .{ .handle = file, .io = io } }, .{});
    defer index.deinit();

    for ([_]bool{ false, true }) |by_title| {
        source = .{};
        var block = (if (by_title) try index.byTitle(std.testing.allocator, "Spectrum 2") else try index.at(std.testing.allocator, 1)).?;
        block.deinit();
        try std.testing.expectEqual(@as(usize, 2), source.calls);
        try std.testing.expectEqual(@as(usize, 1), source.reads);

        // A file that changes while its bytes are read gives bytes of both versions; the second
        // check refuses them, and the first one saves the read.
        for (1..3) |fail_at| {
            source = .{ .fail_at = fail_at };
            const result = if (by_title) index.byTitle(std.testing.allocator, "Spectrum 2") else index.at(std.testing.allocator, 1);
            try std.testing.expectError(error.StaleSource, result);
            try std.testing.expectEqual(mgf.Diagnostic.Id.source_changed, index.diagnostic().?.id);
            try std.testing.expectEqual(fail_at, source.calls);
            try std.testing.expectEqual(fail_at - 1, source.reads);
        }
    }
}

test "[failure] - [MGF reading]: an input reader cannot call back into the reader it feeds" {
    const Reentrant = struct {
        interface: std.Io.Reader,
        rest: []const u8,
        target: ?*mgf.Reader = null,
        inside: bool = false,
        refused: usize = 0,
        accepted: usize = 0,

        fn tally(self: *@This(), result: anytype) void {
            if (result) |_| {
                self.accepted += 1;
            } else |err| if (err == error.InvalidState) {
                self.refused += 1;
            } else self.accepted += 1;
        }

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
            if (self.target) |target| if (!self.inside) {
                self.inside = true;
                defer self.inside = false;
                self.tally(target.next());
                self.tally(target.header());
            };
            if (self.rest.len == 0) return error.EndOfStream;
            const length = limit.minInt(@min(self.rest.len, 7));
            try w.writeAll(self.rest[0..length]);
            self.rest = self.rest[length..];
            return length;
        }
    };
    var buffer: [64]u8 = undefined;
    var input: Reentrant = .{ .interface = .{ .vtable = &.{ .stream = Reentrant.stream }, .buffer = &buffer, .seek = 0, .end = 0 }, .rest = MATRIX };
    var reader = try mgf.Reader.init(std.testing.allocator, &input.interface, .{});
    defer reader.deinit();
    input.target = &reader;
    var expected_input = std.Io.Reader.fixed(MATRIX);
    var expected = try mgf.Reader.init(std.testing.allocator, &expected_input, .{});
    defer expected.deinit();
    try expectSameBlock(try expected.header(), try reader.header());
    while (try expected.next()) |block| try expectSameBlock(block, (try reader.next()).?);
    try std.testing.expectEqual(null, try reader.next());
    try expectSameBlock(expected.trailer(), reader.trailer());
    // Each call from the input is refused, and leaves the report alone.
    try std.testing.expectEqual(@as(usize, 0), input.accepted);
    try std.testing.expect(input.refused != 0);
    try std.testing.expectEqual(null, reader.diagnostic());
}

test "[failure] - [MGF writing]: a sink cannot call back into the writer that drains into it" {
    const Reentrant = struct {
        interface: std.Io.Writer,
        out: *std.Io.Writer,
        target: ?*mgf.Writer = null,
        inside: bool = false,
        refused: usize = 0,
        accepted: usize = 0,

        fn tally(self: *@This(), result: anytype) void {
            if (result) |_| {
                self.accepted += 1;
            } else |err| if (err == error.InvalidState) {
                self.refused += 1;
            } else self.accepted += 1;
        }

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("interface", w));
            if (self.target) |target| if (!self.inside) {
                self.inside = true;
                defer self.inside = false;
                self.tally(target.param("X", "y"));
                self.tally(target.peaks(&.{1}, &.{2}, null));
                self.tally(target.end());
                self.tally(target.begin());
                self.tally(target.finish());
            };
            try self.out.writeAll(w.buffered());
            w.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                try self.out.writeAll(bytes);
                written += bytes.len;
            }
            for (0..splat) |_| try self.out.writeAll(data[data.len - 1]);
            return written + data[data.len - 1].len * splat;
        }
    };
    var outputs: [2]std.Io.Writer.Allocating = .{ .init(std.testing.allocator), .init(std.testing.allocator) };
    defer for (&outputs) |*output| output.deinit();
    var refused: usize = 0;
    for (&outputs, [_]bool{ false, true }) |*output, reenter| {
        var buffer: [8]u8 = undefined;
        var sink: Reentrant = .{ .interface = .{ .vtable = &.{ .drain = Reentrant.drain }, .buffer = &buffer }, .out = &output.writer };
        var writer = mgf.Writer.init(&sink.interface);
        if (reenter) sink.target = &writer;
        try writer.param("COM", "made by a test");
        try writer.begin();
        try writer.param("TITLE", "one");
        try writer.precursor(.{ .mz = 445.12 });
        try writer.charges(&.{2});
        try writer.retentionTime(12.5);
        try writer.scans(&.{.{ .start = 3, .end = 5 }});
        try writer.peaks(&.{ 100.5, 200.25 }, &.{ 1, 2 }, null);
        try writer.end();
        var input = std.Io.Reader.fixed(MATRIX);
        var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        while (try reader.next()) |block| try writer.copy(block);
        try writer.finish();
        // Each call from the sink is refused, and leaves the report alone.
        try std.testing.expectEqual(@as(usize, 0), sink.accepted);
        try std.testing.expectEqual(null, writer.diagnostic());
        refused += sink.refused;
    }
    try std.testing.expect(refused != 0);
    try std.testing.expectEqualStrings(outputs[0].written(), outputs[1].written());
}

test "[failure] - [MGF index]: an allocator cannot call back into the index it allocates for" {
    var index = try mgf.IndexedReader.build(std.testing.allocator, .{ .bytes = MATRIX }, .{});
    defer index.deinit();
    const Hook = struct {
        index: *mgf.IndexedReader,
        refused: usize = 0,
        accepted: usize = 0,

        fn tally(self: *@This(), result: mgf.IndexedReader.Error!?mgf.IndexedReader.OwnedBlock) void {
            if (result) |found| {
                self.accepted += 1;
                if (found) |block| {
                    var copy = block;
                    copy.deinit();
                }
            } else |err| if (err == error.InvalidState) {
                self.refused += 1;
            } else self.accepted += 1;
        }

        fn call(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.tally(self.index.at(std.testing.allocator, 0));
            self.tally(self.index.byTitle(std.testing.allocator, "Spectrum 1"));
        }
    };
    var hook: Hook = .{ .index = &index };
    var calling: support.CallingAllocator = .{ .child = std.testing.allocator, .context = &hook, .hook = Hook.call };
    var by_title = (try index.byTitle(calling.allocator(), "Spectrum 2")).?;
    defer by_title.deinit();
    var by_position = (try index.at(calling.allocator(), 1)).?;
    defer by_position.deinit();
    try std.testing.expectEqualStrings("Spectrum 2", by_title.block.title().?);
    try std.testing.expectEqualStrings(by_title.block.bytes, by_position.block.bytes);
    // Each call from the allocator is refused, and leaves the report alone.
    try std.testing.expectEqual(@as(usize, 0), hook.accepted);
    try std.testing.expect(hook.refused != 0);
    try std.testing.expectEqual(null, index.diagnostic());
}

test "[unit] - [MGF diagnostics]: formats the shared ID, line, and detail" {
    const report: mgf.Diagnostic = .{ .id = .invalid_value, .code = error.InvalidValue, .operation = .interpret, .line = 12, .offset = 340, .detail = .{ .field = .charge } };
    var buffer: [160]u8 = undefined;
    var sink = std.Io.Writer.fixed(&buffer);
    try report.format(&sink);
    try std.testing.expectEqualStrings("[ZMZ0013] interpret: value cannot be interpreted (InvalidValue); line=12; input_byte=340; field=charge", sink.buffered());
}

// Reads every part and every value of a mutated file: each step passes or fails with a documented
// error, a file that reads copies back byte for byte, and the index agrees with the reader.
const Mutation = struct { base: []const u8, directory: std.Io.Dir };

fn readAfterMutation(context: Mutation, draws: support.Draws) !void {
    const base = context.base;
    var bytes: [4096]u8 = undefined;
    @memcpy(bytes[0..base.len], base);
    var len = base.len;
    while (draws.more(3, 1)) {
        const at = draws.index(len);
        bytes[at] = draws.valueWeighted(&.{ .rangeAtMost(u8, 0, 255, 1), .rangeAtMost(u8, '0', '9', 4), .value(u8, '\n', 3), .value(u8, '\r', 2), .value(u8, '=', 2), .value(u8, '-', 2), .value(u8, ' ', 2) });
    }
    if (draws.chance(1, 4)) len = draws.index(len + 1);
    const source = bytes[0..len];
    try expectSameThroughBuffer(source, 1 + draws.index(40), context.directory);

    var input = std.Io.Reader.fixed(source);
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{ .limits = .{ .line_bytes = 256, .lines = 64 } });
    defer reader.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = mgf.Writer.init(&output.writer);
    var blocks: usize = 0;
    const complete = while (true) {
        if (blocks == 0) try writer.copy(reader.header() catch break false);
        const block = (reader.next() catch break false) orelse break true;
        blocks += 1;
        try writer.copy(block);
        _ = block.title();
        var precursors = block.precursors();
        while (precursors.next() catch null) |_| {}
        var charges: [4]i32 = undefined;
        _ = block.charges(&charges) catch {};
        _ = block.retentionTime() catch {};
        if (block.retentionTimes()) |found| {
            var times = found;
            while (times.next() catch null) |_| {}
        }
        if (block.scans()) |found| {
            var scans = found;
            while (scans.next() catch null) |_| {}
        }
        var mz: [64]f64 = undefined;
        var intensity: [64]f64 = undefined;
        var charge: [64]i32 = undefined;
        _ = block.readPeaks(.{ .mz = &mz, .intensity = &intensity, .charge = &charge }) catch {};
    };
    if (!complete) {
        try std.testing.expect(reader.diagnostic() != null);
        return;
    }
    try writer.copy(reader.trailer());
    try std.testing.expectEqualStrings(source, output.written());
    var index = try mgf.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .limits = .{ .line_bytes = 256, .lines = 64 } });
    defer index.deinit();
    try std.testing.expectEqual(blocks, index.entryCount());
}

test "[fuzz] - [MGF reading]: mutated files read alike whole and in chunks, copy back, and index alike, or fail with a report" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const context: Mutation = .{ .base = MATRIX ++ LINE_ENDINGS, .directory = directory.dir };
    try std.testing.fuzz(context, support.underSmith(Mutation, readAfterMutation), .{});
    try support.fuzzSeeded(context, readAfterMutation, &.{}, 500);
}

// Reads `source` whole, and again from a file through an input buffer of `buffer_len` bytes, so
// lines and line breaks fall across every refill; both reads give the same parts.
fn expectSameThroughBuffer(source: []const u8, buffer_len: usize, directory: std.Io.Dir) !void {
    try expectSameThroughBufferWith(source, buffer_len, directory, .{});
}

fn expectSameThroughBufferWith(source: []const u8, buffer_len: usize, directory: std.Io.Dir, limits: mgf.Reader.Limits) !void {
    const file = try directory.createFile(std.testing.io, "chunks.mgf", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, source);
    var buffer: [64]u8 = undefined;
    var file_reader = file.reader(std.testing.io, buffer[0..buffer_len]);
    var fixed = std.Io.Reader.fixed(source);
    var whole = try mgf.Reader.init(std.testing.allocator, &fixed, .{ .limits = limits });
    defer whole.deinit();
    var chunked = try mgf.Reader.init(std.testing.allocator, &file_reader.interface, .{ .limits = limits });
    defer chunked.deinit();
    const expected_header = whole.header() catch |err| {
        try std.testing.expectError(err, chunked.header());
        try expectSameReport(whole.diagnostic().?, chunked.diagnostic().?);
        return;
    };
    try expectSameBlock(expected_header, try chunked.header());
    while (true) {
        const expected = whole.next() catch |err| {
            try std.testing.expectError(err, chunked.next());
            try expectSameReport(whole.diagnostic().?, chunked.diagnostic().?);
            return;
        } orelse break;
        try expectSameBlock(expected, (try chunked.next()).?);
    }
    try std.testing.expectEqual(@as(?*mgf.Block, null), try chunked.next());
    try expectSameBlock(whole.trailer(), chunked.trailer());
}

fn expectSameReport(expected: mgf.Diagnostic, actual: mgf.Diagnostic) !void {
    try std.testing.expectEqual(expected.line, actual.line);
    try std.testing.expectEqual(expected.offset, actual.offset);
    var detail = actual.detail;
    // A line read in pieces is refused at the piece that makes it too long.
    if (detail == .limit and detail.limit.name == .line_bytes) {
        const needed = &detail.limit.needed.?;
        try std.testing.expect(needed.* > detail.limit.maximum and needed.* <= expected.detail.limit.needed.?);
        needed.* = expected.detail.limit.needed.?;
    }
    try std.testing.expectEqual(expected.detail, detail);
}

fn expectSameBlock(expected: *const mgf.Block, actual: *const mgf.Block) !void {
    try std.testing.expectEqualStrings(expected.bytes, actual.bytes);
    try std.testing.expectEqualSlices(mgf.Param, expected.params, actual.params);
    try std.testing.expectEqual(expected.line_count, actual.line_count);
    try std.testing.expectEqual(expected.peak_count, actual.peak_count);
    try std.testing.expectEqual(expected.peak_start, actual.peak_start);
    try std.testing.expectEqual(expected.peak_end, actual.peak_end);
    try std.testing.expectEqual(expected.peak_line, actual.peak_line);
    try std.testing.expectEqual(expected.peaks_mixed, actual.peaks_mixed);
    try std.testing.expectEqual(expected.first_line, actual.first_line);
    try std.testing.expectEqual(expected.offset, actual.offset);
}

const LINE_ENDINGS =
    "\xEF\xBB\xBFCOM=bom\r\n" ++ "BEGIN IONS\r\nTITLE=crlf\r\n100 1\r\nEND IONS\r\n" ++
    "\rBEGIN IONS\rTITLE=cr\r200 2\rEND IONS\r" ++ "BEGIN IONS\nTITLE=lf\n300 3\nKEY=late\n# c\n301 4\nEND IONS";

test "[property] - [MGF reading]: long runs of peaks read and fail alike whole, in pieces, and through the index" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const source = "BEGIN IONS\nTITLE=a\n" ++ "100.25 7\n" ** 12 ++ "101.5 8.25\r\n" ** 12 ++ "102 9\r" ** 15 ++ "KEY=late\n" ++
        "200.125 1e3 2+\n" ** 9 ++ "\n-5 3\n" ++ "300 1\n" ** 40 ++ "END IONS\nBEGIN IONS\nTITLE=b\n" ++ "1 2\n" ** 40 ++
        "400" ++ " " ** 100 ++ "5\n" ++ "3 4\n" ** 40 ++ "END IONS\n";
    for ([_]usize{ 1, 7, 40, 64 }) |buffer_len| try expectSameThroughBuffer(source, buffer_len, directory.dir);
    for (1..100) |limit| try expectSameThroughBufferWith(source, 40, directory.dir, .{ .lines = limit });
    for (1..130) |limit| try expectSameThroughBufferWith(source, 40, directory.dir, .{ .line_bytes = limit });
    for (0..source.len / 5) |i| try expectSameThroughBufferWith(source, 40, directory.dir, .{ .block_bytes = 5 * i });

    var input = std.Io.Reader.fixed(source);
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var index = try mgf.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{});
    defer index.deinit();
    for (0..2) |position| {
        var found = (try index.at(std.testing.allocator, position)).?;
        defer found.deinit();
        try expectSameBlock((try reader.next()).?, &found.block);
    }
}

test "[property] - [MGF values]: peaks read the same however their line is written" {
    var prng = std.Random.DefaultPrng.init(0x6d67_6602);
    const random = prng.random();
    // A number of more than 19 digits has its line read by tokens, and any other in one pass.
    const forms = [_][]const u8{ "# #\n", "# # \n", "#\t#\n", "# \x0b #\n", "\t # #\n", "# #\r\n", "# #\r", "# # 0\n", "+# #\t0 more\n", "#e0 #E+00\n", "#e-0 #e00000\r\n" };
    for (0..300) |_| {
        var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer source.deinit();
        try source.writer.writeAll("BEGIN IONS\n");
        var expected: [2]f64 = undefined;
        var numbers: [2][32]u8 = undefined;
        var texts: [2][]const u8 = undefined;
        for (&expected, &numbers, &texts) |*value, *number, *text| {
            // Up to 21 digits with a point anywhere: more than one pass takes.
            const len = random.intRangeAtMost(usize, 1, 21);
            for (number[0 .. len + 1]) |*byte| byte.* = '0' + random.uintLessThan(u8, 10);
            const point = random.uintAtMost(usize, len);
            if (random.uintLessThan(u8, 4) != 0) number[point] = '.';
            text.* = number[0 .. len + 1];
            value.* = try std.fmt.parseFloat(f64, text.*);
        }
        // A line that starts with its point is a peak too.
        for (forms) |form| {
            var next: usize = 0;
            for (form) |byte| if (byte == '#') {
                try source.writer.writeAll(texts[next]);
                next += 1;
            } else try source.writer.writeByte(byte);
        }
        try source.writer.writeAll("END IONS");
        var input = std.Io.Reader.fixed(source.written());
        var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const block = (try reader.next()).?;
        var mz: [forms.len]f64 = undefined;
        var intensity: [forms.len]f64 = undefined;
        var charge: [forms.len]i32 = undefined;
        try std.testing.expectEqual(forms.len, try block.readPeaks(.{ .mz = &mz, .intensity = &intensity, .charge = &charge }));
        const wanted: [2]u64 = @bitCast(expected);
        for (mz, intensity, charge) |m, i, c| try std.testing.expectEqual([3]u64{ wanted[0], wanted[1], 0 }, [3]u64{ @bitCast(m), @bitCast(i), @intCast(c) });
    }
}

test "[property] - [MGF reading]: lines and line breaks split across every refill read the same" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const cases = [_][]const u8{ MATRIX, LINE_ENDINGS, "BEGIN IONS\r\n", "COM=x\r", "\r\n\r\n", "BEGIN IONS\nEND IONS\nEND IONS\n", "\xFF\xFEB\x00E\x00\n\x00", "\x00\x00\xFE\xFF\x00\x00\x00B" };
    for (cases) |source| for (1..41) |buffer_len| try expectSameThroughBuffer(source, buffer_len, directory.dir);
    // The header's limit counts the same lines whether its first marker arrives whole or in pieces.
    const header = "-5 7\nRTINSECONDS=1,2\nBEGIN IONS\nTITLE=a\n1 2\nEND IONS\n";
    for (1..41) |buffer_len| try expectSameThroughBufferWith(header, buffer_len, directory.dir, .{ .header_bytes = 21 });
    // A line that passes the header's or the block's limit is reported at its own number and
    // offset, with the same need, whether it arrives whole or across refills.
    for (1..41) |buffer_len| {
        try expectSameThroughBufferWith(header, buffer_len, directory.dir, .{ .header_bytes = 20 });
        try expectSameThroughBufferWith(header, buffer_len, directory.dir, .{ .block_bytes = 12 });
    }
}

test "[edge] - [MGF reading]: reads LF, CR LF, and lone CR line endings, and a last line without one" {
    var input = std.Io.Reader.fixed(LINE_ENDINGS);
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    try std.testing.expectEqualStrings("bom", (try reader.header()).get("COM").?);
    const titles = [_][]const u8{ "crlf", "cr", "lf" };
    const lines = [_]u64{ 2, 7, 11 };
    for (titles, lines) |expected, number| {
        const block = (try reader.next()).?;
        try std.testing.expectEqualStrings(expected, block.title().?);
        var mz: [2]f64 = undefined;
        var intensity: [2]f64 = undefined;
        try std.testing.expect(try block.readPeaks(.{ .mz = &mz, .intensity = &intensity }) >= 1);
        var it = block.lines();
        while (it.next()) |line| if (line.kind == .begin) try std.testing.expectEqual(number, line.number);
    }
    try std.testing.expectEqual(@as(?*mgf.Block, null), try reader.next());
    try expectRoundTrip(LINE_ENDINGS);
}

test "[edge] - [MGF writing]: keeps the blank line of a part copied after a part that ends in CR" {
    // Two files with different line endings: the first ends its last line with a lone CR, and
    // the second block of the other begins with a blank line that ends in LF.
    const cr = "BEGIN IONS\rTITLE=a\rEND IONS\rBEGIN IONS\rTITLE=cr\r1 2\rEND IONS\r";
    const lf = "BEGIN IONS\nTITLE=first\nEND IONS\n\nBEGIN IONS\nTITLE=lf\n3 4\nEND IONS\n";
    var cr_input = std.Io.Reader.fixed(cr);
    var cr_reader = try mgf.Reader.init(std.testing.allocator, &cr_input, .{});
    defer cr_reader.deinit();
    var lf_input = std.Io.Reader.fixed(lf);
    var lf_reader = try mgf.Reader.init(std.testing.allocator, &lf_input, .{});
    defer lf_reader.deinit();
    _ = (try lf_reader.next()).?;

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = mgf.Writer.init(&output.writer);
    // A part that starts with text needs nothing between it and the CR before it.
    try writer.copy((try cr_reader.next()).?);
    try writer.copy((try cr_reader.next()).?);
    const second = (try lf_reader.next()).?;
    try std.testing.expectEqual(@as(usize, 5), second.lineCount());
    try writer.copy(second);
    try writer.finish();
    // Written as they are, the CR and the LF would read as one line ending and the blank line
    // would be gone. An LF between them keeps both lines.
    try std.testing.expectEqualStrings(cr ++ "\n" ++ "\nBEGIN IONS\nTITLE=lf\n3 4\nEND IONS\n", output.written());

    var copied = std.Io.Reader.fixed(output.written());
    var reader = try mgf.Reader.init(std.testing.allocator, &copied, .{});
    defer reader.deinit();
    try std.testing.expectEqualStrings("a", (try reader.next()).?.title().?);
    const first = (try reader.next()).?;
    try std.testing.expectEqualStrings("cr", first.title().?);
    try std.testing.expectEqual(@as(usize, 4), first.lineCount());
    const last = (try reader.next()).?;
    try std.testing.expectEqualStrings("lf", last.title().?);
    try std.testing.expectEqual(@as(usize, 5), last.lineCount());
    try std.testing.expectEqual(mgf.Kind.blank, nthLine(last, 0).kind);
}

test "[failure] - [MGF reading]: refuses UTF-16 and UTF-32 input instead of reading it as text" {
    for ([_][]const u8{ "\xFF\xFEB\x00E\x00", "\xFE\xFF\x00B", "\x00\x00\xFE\xFF" }) |source| {
        var input = std.Io.Reader.fixed(source);
        var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        try std.testing.expectError(error.UnsupportedEncoding, reader.next());
        try std.testing.expectEqual(mgf.Diagnostic.Id.xml_encoding_unavailable, reader.diagnostic().?.id);
    }
}

test "[unit] - [MGF values]: reads the NaN and infinity spellings tools print" {
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const block = try readOne(&reader, &input, "BEGIN IONS\n100 nan\n200 inf\n300 -Infinity\n400 NaN\nEND IONS\n");
    defer reader.deinit();
    var mz: [4]f64 = undefined;
    var intensity: [4]f64 = undefined;
    _ = try block.readPeaks(.{ .mz = &mz, .intensity = &intensity });
    try std.testing.expect(std.math.isNan(intensity[0]) and std.math.isNan(intensity[3]));
    try std.testing.expectEqual(std.math.inf(f64), intensity[1]);
    try std.testing.expectEqual(-std.math.inf(f64), intensity[2]);
}

test "[integration] - [MGF writing]: refuses keys that would read back as peaks or comments" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    for ([_][]const u8{ "1KEY", "+KEY", "-KEY", ".KEY", "#KEY", ";KEY", "!KEY", "/KEY", " KEY", "KEY ", "" }) |key| {
        var writer = mgf.Writer.init(&output.writer);
        try std.testing.expectError(error.InvalidValue, writer.param(key, "x"));
    }
    var writer = mgf.Writer.init(&output.writer);
    try writer.param("Num peaks", "x");
    try writer.param("_DISTILLER_RAWFILE[0]", "c:\\a b.raw");
}

test "[failure] - [MGF writing]: refuses a peak charge no line can hold, and writes nothing" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = mgf.Writer.init(&output.writer);
    try writer.begin();
    const written = output.written().len;
    try std.testing.expectError(error.InvalidValue, writer.peaks(&.{100}, &.{1}, &.{std.math.minInt(i32)}));
    try std.testing.expectEqual(written, output.written().len);
    try writer.peaks(&.{100}, &.{1}, &.{-2});
    try writer.end();
}

test "[integration] - [MGF writing]: copies parts without a final line break and keeps the next line apart" {
    const parts = [_][]const u8{ "COM=no break", "BEGIN IONS\nTITLE=a\nEND IONS", "BEGIN IONS\rTITLE=b\rEND IONS\r" };
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = mgf.Writer.init(&output.writer);
    for (parts) |source| {
        var input = std.Io.Reader.fixed(source);
        var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        try writer.copy(try reader.header());
        while (try reader.next()) |block| try writer.copy(block);
    }
    try writer.begin();
    try writer.scans(&.{ .{ .start = 7, .end = 7 }, .{ .start = 9, .end = 12 } });
    try writer.retentionTimes(&.{.{ .start = 95.5, .end = 97 }});
    try writer.end();
    try writer.finish();
    try std.testing.expectEqualStrings("COM=no break\nBEGIN IONS\nTITLE=a\nEND IONS\nBEGIN IONS\rTITLE=b\rEND IONS\rBEGIN IONS\nSCANS=7,9-12\nRTINSECONDS=95.5-97\nEND IONS\n", output.written());
    var input = std.Io.Reader.fixed(output.written());
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var count: usize = 0;
    while (try reader.next()) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "[regression] - [MGF writing]: a byte-order mark copied after other output is dropped, and kept text elsewhere" {
    // A filter that writes its own header and then copies the kept blocks of a file starting with
    // a byte-order mark: the mark is not text at the input's start, and would be text here.
    const source = "\xEF\xBB\xBFBEGIN IONS\nTITLE=a\n100 1\nEND IONS\n\xEF\xBB\xBFX=1\nBEGIN IONS\nTITLE=b\nEND IONS\n";
    var input = std.Io.Reader.fixed(source);
    var reader = try mgf.Reader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = mgf.Writer.init(&output.writer);
    try writer.param("COM", "filtered");
    while (try reader.next()) |block| try writer.copy(block);
    try writer.finish();
    // The second block's leading line starts with the same bytes in the middle of the file, where
    // they are text, so they are copied as they were.
    try std.testing.expectEqualStrings("COM=filtered\nBEGIN IONS\nTITLE=a\n100 1\nEND IONS\n\xEF\xBB\xBFX=1\nBEGIN IONS\nTITLE=b\nEND IONS\n", output.written());
    var again = std.Io.Reader.fixed(output.written());
    var copy = try mgf.Reader.init(std.testing.allocator, &again, .{});
    defer copy.deinit();
    const titles = [_][]const u8{ "a", "b" };
    var count: usize = 0;
    while (try copy.next()) |block| : (count += 1) try std.testing.expectEqualStrings(titles[count], block.title().?);
    try std.testing.expectEqual(titles.len, count);
}

test "[edge] - [MGF reading]: lines outside blocks are never peaks, even when they start with a number" {
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const source = "1024.6\n2321 seq(n-ACTL)\nBEGIN IONS\n10 1\nEND IONS\n500 9\nBEGIN IONS\nTITLE=two\n30 40\nEND IONS\n";
    _ = try readOne(&reader, &input, source);
    defer reader.deinit();
    const header = try reader.header();
    try std.testing.expectEqual(@as(usize, 0), header.peakCount());
    try std.testing.expectEqual(mgf.Kind.other, nthLine(header, 0).kind);
    const second = (try reader.next()).?;
    try std.testing.expectEqual(@as(usize, 1), second.peakCount());
    try std.testing.expectEqual(mgf.Kind.other, nthLine(second, 0).kind);
    var mz: [1]f64 = undefined;
    var intensity: [1]f64 = undefined;
    _ = try second.readPeaks(.{ .mz = &mz, .intensity = &intensity });
    try std.testing.expectEqualSlices(f64, &.{30}, &mz);
}

test "[failure] - [MGF values]: refuses reversed ranges and charge lists of separators only" {
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const block = try readOne(&reader, &input, "BEGIN IONS\nSCANS=97-95\nRTINSECONDS=3-1\nCHARGE=,\nEND IONS\n");
    defer reader.deinit();
    var scans = block.scans().?;
    try std.testing.expectError(error.InvalidValue, scans.next());
    var times = block.retentionTimes().?;
    try std.testing.expectError(error.InvalidValue, times.next());
    var buffer: [2]i32 = undefined;
    try std.testing.expectError(error.InvalidValue, block.charges(&buffer));
    try std.testing.expectEqual(mgf.Diagnostic.Field.scans, block.diagnostic().?.detail.field);
}

test "[failure] - [MGF reading]: an allocation failure stops the reader instead of skipping lines" {
    for (0..12) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var input = std.Io.Reader.fixed(MATRIX);
        var reader = try mgf.Reader.init(failing.allocator(), &input, .{});
        defer reader.deinit();
        const outcome = while (true) {
            const block = reader.next() catch |err| break err;
            if (block == null) break error.TestNoFailure;
        };
        if (outcome == error.TestNoFailure) continue;
        try std.testing.expectEqual(error.OutOfMemory, outcome);
        try std.testing.expectEqual(mgf.Diagnostic.Id.out_of_memory, reader.diagnostic().?.id);
        try std.testing.expectError(error.FailedState, reader.next());
    }
}

test "[failure] - [MGF index]: every failure while building saves a report" {
    for (0..40) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var report: ?mgf.Diagnostic = null;
        var index = mgf.IndexedReader.buildWithDiagnostic(failing.allocator(), .{ .bytes = MATRIX }, .{}, &report) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(mgf.Diagnostic.Id.out_of_memory, report.?.id);
            continue;
        };
        index.deinit();
    }
}

test "[failure] - [MGF writing]: refuses a key with a byte-order mark, and an empty peak list keeps params open" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = mgf.Writer.init(&output.writer);
    try std.testing.expectError(error.InvalidValue, writer.param("\xEF\xBB\xBFCOM", "x"));
    try writer.begin();
    try writer.peaks(&.{}, &.{}, null);
    try writer.retentionTime(12.5);
    try writer.end();
    try std.testing.expectEqualStrings("BEGIN IONS\nRTINSECONDS=12.5\nEND IONS\n", output.written());
}

test "[failure] - [MGF values]: refuses a range with NaN or an infinity" {
    var input: std.Io.Reader = undefined;
    var reader: mgf.Reader = undefined;
    const block = try readOne(&reader, &input, "BEGIN IONS\nRTINSECONDS=1-NaN,2\nEND IONS\n");
    defer reader.deinit();
    var times = block.retentionTimes().?;
    try std.testing.expectError(error.InvalidValue, times.next());
}

test "[failure] - [MGF index]: refuses a source that is not a regular file" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const handle: std.Io.File = .{ .handle = directory.dir.handle, .flags = .{ .nonblocking = false } };
    var report: ?mgf.Diagnostic = null;
    try std.testing.expectError(error.UnsupportedSource, mgf.IndexedReader.buildWithDiagnostic(std.testing.allocator, .{ .file = .{ .handle = handle, .io = std.testing.io } }, .{}, &report));
    try std.testing.expectEqual(mgf.Diagnostic.Id.unsupported_source, report.?.id);
}
