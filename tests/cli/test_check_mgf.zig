//! Checks the MGF checker's process status and output.

const std = @import("std");
const options = @import("check_test_options");
const gzip = @import("zmz").zlib.gzip;

// Two blocks: the first with a malformed charge and a peak annotated in its third column, the
// second with a reversed scan range; the trailer has no final line break.
const MALFORMED_VALUES =
    "COM=checker fixture\n" ++
    "BEGIN IONS\nTITLE=one\nPEPMASS=445.12 1200\nCHARGE=2x\nRTINSECONDS=12.5\n100.5 10\n200.25 20 b2\nEND IONS\n" ++
    "BEGIN IONS\nTITLE=two\nPEPMASS=512.3\nCHARGE=2+ and 3+\nSCANS=9-7\n150 5 1+\nEND IONS\n" ++
    "trailing comment";

fn run(dir: std.Io.Dir, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
}

fn executablePath() ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, options.executable, std.testing.allocator);
}

test "[cli] - [check-mgf]: counts malformed values, names the first, and checks the rest of the file" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "input.mgf", .data = MALFORMED_VALUES });
    const executable = try executablePath();
    defer std.testing.allocator.free(executable);
    const result = try run(dir.dir, &.{ executable, "input.mgf" });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("", result.stderr);
    // The annotation is a third column that is not a charge; the second block's `1+` is one.
    try std.testing.expectEqualStrings("input.mgf: blocks=2 peaks=3 lookups=2 copy=exact\n" ++
        "values: titles=2 precursors=2 charges=2 retention_times=1 scans=0 invalid_values=2" ++
        " fragment_charges=1 unread_third_columns=1\n" ++
        "first invalid value: [ZMZ0013] interpret: value cannot be interpreted (InvalidValue); line=5; input_byte=61; field=charge\n", result.stdout);
}

// One block whose SCANS sits before its PEPMASS, both malformed, with a CHARGE list of 65 valid
// items and a peak whose third column is a malformed charge.
const OUT_OF_ORDER_VALUES =
    "BEGIN IONS\nTITLE=many\nSCANS=x\nCHARGE=" ++ "1+," ** 64 ++ "2+\nPEPMASS=bad\n100 1 2x\nEND IONS\n";

test "[cli] - [check-mgf]: names the first malformed value in the file, reads a long charge list, and counts an unread third column" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "many.mgf", .data = OUT_OF_ORDER_VALUES });
    const executable = try executablePath();
    defer std.testing.allocator.free(executable);
    const result = try run(dir.dir, &.{ executable, "many.mgf" });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqualStrings("many.mgf: blocks=1 peaks=1 lookups=1 copy=exact\n" ++
        "values: titles=1 precursors=0 charges=65 retention_times=0 scans=0 invalid_values=2" ++
        " fragment_charges=0 unread_third_columns=1\n" ++
        "first invalid value: [ZMZ0013] interpret: value cannot be interpreted (InvalidValue); line=3; input_byte=22; field=scans\n", result.stdout);
}

test "[cli] - [check-mgf]: stops at a file it cannot read, names it with the line, and rejects a call without files" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "input.mgf", .data = MALFORMED_VALUES });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "nested.mgf", .data = "BEGIN IONS\nTITLE=a\nBEGIN IONS\nEND IONS\n" });
    const executable = try executablePath();
    defer std.testing.allocator.free(executable);
    const missing = try run(dir.dir, &.{ executable, "missing.mgf", "input.mgf" });
    defer std.testing.allocator.free(missing.stdout);
    defer std.testing.allocator.free(missing.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, missing.term);
    try std.testing.expectEqualStrings("", missing.stdout);
    try std.testing.expectEqualStrings("missing.mgf: FileNotFound\n", missing.stderr);

    const nested = try run(dir.dir, &.{ executable, "nested.mgf" });
    defer std.testing.allocator.free(nested.stdout);
    defer std.testing.allocator.free(nested.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, nested.term);
    try std.testing.expectEqualStrings("nested.mgf: InvalidStructure\n" ++
        "[ZMZ0012] read: structure cannot be processed (InvalidStructure); line=3; input_byte=19\n", nested.stderr);

    const usage = try run(dir.dir, &.{executable});
    defer std.testing.allocator.free(usage.stdout);
    defer std.testing.allocator.free(usage.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, usage.term);
    try std.testing.expectEqualStrings("usage: zig build check-mgf -- FILE.mgf [FILE.mgf ...]\n", usage.stderr);
}
fn gzipped(bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var gz = try gzip.Compressor.init(std.testing.allocator, .fast);
    defer gz.deinit();
    try (try gz.startWriter(&out.writer)).writeAll(bytes);
    try gz.finishWriter();
    return out.toOwnedSlice();
}

test "[cli] - [check-mgf]: reads a gzip file without an index, and names a cut one's line" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const file = try gzipped(MALFORMED_VALUES);
    defer std.testing.allocator.free(file);
    const executable = try executablePath();
    defer std.testing.allocator.free(executable);
    for ([_][3][]const u8{
        .{ file, "a.gz: blocks=2 peaks=3 lookups=0 copy=exact\n", "" },
        .{ file[0 .. file.len - 8], "", "a.gz: ReadFailed\n[ZMZ0034] read: compressed input is damaged (TruncatedInput); line=" },
    }) |case| {
        try dir.dir.writeFile(std.testing.io, .{ .sub_path = "a.gz", .data = case[0] });
        const result = try run(dir.dir, &.{ executable, "a.gz" });
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = @intFromBool(case[2].len != 0) }, result.term);
        try std.testing.expectStringStartsWith(result.stdout, case[1]);
        try std.testing.expectStringStartsWith(result.stderr, case[2]);
    }
}
