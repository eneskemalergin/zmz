//! What the command-line suites share: running a built tool in a directory of its own, and gzip
//! input.

const std = @import("std");
const gzip = @import("zmz").zlib.gzip;

pub fn run(dir: std.Io.Dir, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
}

// A built tool's absolute path, since each run has another working directory.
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
