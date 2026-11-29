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
    try std.testing.expectEqual(mgf.Kind.comment, header.line(2).kind);

    const first = (try reader.next()).?;
    try std.testing.expectEqualStrings("Spectrum 1", first.title().?);
    try std.testing.expectEqual(@as(usize, 2), first.peakCount());
    try std.testing.expectEqual(@as(u64, 5), first.first_line);
    try std.testing.expect(std.mem.startsWith(u8, first.bytes, "BEGIN IONS\n"));

    const second = (try reader.next()).?;
    try std.testing.expectEqual(mgf.Kind.blank, second.line(0).kind);
    try std.testing.expectEqual(@as(u64, 11), second.line(0).number);
    try std.testing.expect(std.mem.startsWith(u8, second.bytes, "\nBEGIN IONS\n"));
    try std.testing.expectEqual(@as(?*mgf.Block, null), try reader.next());
    try std.testing.expectEqualStrings("trailing text\n", reader.trailer().bytes);
    try std.testing.expectEqual(mgf.Kind.other, reader.trailer().line(0).kind);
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
    try std.testing.expectEqual(mgf.Kind.begin, block.line(0).kind);
    try std.testing.expectEqualStrings("begin ions", block.line(0).text);
    try std.testing.expectEqualStrings("SCAN=1", block.title().?);
    try std.testing.expectEqualStrings("2", block.get("NUM PEAKS").?);
    try std.testing.expectEqual(mgf.Kind.comment, block.line(3).kind);
    try std.testing.expectEqual(@as(usize, 2), block.peakCount());
    try std.testing.expectEqualStrings("after peaks", block.get("key").?);
}

test "[failure] - [MGF reading]: reports nested, stray, and unterminated markers with their line" {
    const cases = [_]struct { source: []const u8, err: anyerror, line: u64 }{
        .{ .source = "BEGIN IONS\nTITLE=a\nBEGIN IONS\nEND IONS\n", .err = error.InvalidStructure, .line = 3 },
        .{ .source = "COM=x\nEND IONS\n", .err = error.InvalidStructure, .line = 2 },
        .{ .source = "BEGIN IONS\nTITLE=a\nEND IONS\nEND IONS\n", .err = error.InvalidStructure, .line = 4 },
        .{ .source = "BEGIN IONS\nTITLE=a\n100 1\n", .err = error.TruncatedSource, .line = 4 },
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
    const cases = [_]struct { source: []const u8, limits: mgf.Reader.Limits, name: mgf.Diagnostic.Limit }{
        .{ .source = "BEGIN IONS\nTITLE=0123456789\nEND IONS\n", .limits = .{ .line_bytes = 12 }, .name = .line_bytes },
        .{ .source = "BEGIN IONS\nTITLE=a\nEND IONS\n", .limits = .{ .block_bytes = 20 }, .name = .block_bytes },
        .{ .source = "BEGIN IONS\nTITLE=a\n1 2\nEND IONS\n", .limits = .{ .lines = 3 }, .name = .lines },
        .{ .source = "COM=0123456789\nBEGIN IONS\nEND IONS\n", .limits = .{ .header_bytes = 8 }, .name = .header_bytes },
    };
    for (cases) |case| {
        var input = std.Io.Reader.fixed(case.source);
        var reader = try mgf.Reader.init(std.testing.allocator, &input, .{ .limits = case.limits });
        defer reader.deinit();
        try std.testing.expectError(error.LimitExceeded, reader.next());
        try std.testing.expectEqual(case.name, reader.diagnostic().?.detail.limit.name);
    }
    var input = std.Io.Reader.fixed("");
    try std.testing.expectError(error.InvalidOptions, mgf.Reader.init(std.testing.allocator, &input, .{ .limits = .{ .lines = 0 } }));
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

test "[failure] - [MGF writing]: refuses order, value, and state errors, and keeps the first" {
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
        try std.testing.expectError(error.FailedState, writer.end());
    }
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
            try std.testing.expectEqualSlices(mgf.Block.Span, block.spans, owned.block.spans);
        }
    }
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

test "[unit] - [MGF diagnostics]: formats the shared ID, line, and detail" {
    const report: mgf.Diagnostic = .{ .id = .invalid_value, .code = error.InvalidValue, .operation = .interpret, .line = 12, .offset = 340, .detail = .{ .field = .charge } };
    var buffer: [160]u8 = undefined;
    var sink = std.Io.Writer.fixed(&buffer);
    try report.format(&sink);
    try std.testing.expectEqualStrings("[ZMZ0013] interpret: value cannot be interpreted (InvalidValue); line=12; input_byte=340; field=charge", sink.buffered());
}

// Reads every part and every value of a mutated file: each step passes or fails with a documented
// error, a file that reads copies back byte for byte, and the index agrees with the reader.
fn readAfterMutation(base: []const u8, smith: *std.testing.Smith) !void {
    var bytes: [4096]u8 = undefined;
    @memcpy(bytes[0..base.len], base);
    var len = base.len;
    while (!smith.eosWeightedSimple(1, 3)) {
        const at = smith.index(len);
        bytes[at] = smith.valueWeighted(u8, &.{ .rangeAtMost(u8, 0, 255, 1), .rangeAtMost(u8, '0', '9', 4), .value(u8, '\n', 3), .value(u8, '=', 2), .value(u8, '-', 2), .value(u8, ' ', 2) });
    }
    if (smith.boolWeighted(1, 4)) len = smith.index(len + 1);
    const source = bytes[0..len];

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

test "[fuzz] - [MGF reading]: mutated files read, copy back, and index alike, or fail with a report" {
    try std.testing.fuzz(@as([]const u8, MATRIX), readAfterMutation, .{});
    try support.fuzzSeeded(@as([]const u8, MATRIX), readAfterMutation, &.{}, 500);
}
