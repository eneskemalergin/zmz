//! What the command-line suites share: running a built tool in a directory of its own, checking what
//! it prints and returns, and gzip input.

const std = @import("std");
const gzip = @import("zmz").zlib.gzip;

pub fn run(dir: std.Io.Dir, executable: []const u8, args: []const []const u8) !std.process.RunResult {
    const path = try toolPath(executable);
    defer std.testing.allocator.free(path);
    const argv = try std.mem.concat(std.testing.allocator, []const u8, &.{ &.{path}, args });
    defer std.testing.allocator.free(argv);
    return std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
}

pub fn expectRun(
    dir: std.Io.Dir,
    executable: []const u8,
    args: []const []const u8,
    status: u8,
    stdout: []const u8,
    stderr: []const u8,
) !void {
    const result = try run(dir, executable, args);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings(stderr, result.stderr);
    try std.testing.expectEqualStrings(stdout, result.stdout);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = status }, result.term);
}

pub fn toolPath(executable: []const u8) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, executable, std.testing.allocator);
}

pub fn gzipped(bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var gz = try gzip.Compressor.init(std.testing.allocator, .fast);
    defer gz.deinit();
    try (try gz.startWriter(&out.writer)).writeAll(bytes);
    try gz.finishWriter();
    return out.toOwnedSlice();
}
