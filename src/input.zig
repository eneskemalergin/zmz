//! The input of a reader that seeks: bytes in memory or a regular file, borrowed until the reader's
//! `deinit`. Every format's index is built from one and reads its records from it.
//!
//! A file is stat'ed when the index is built, so a later read can tell that it changed
//! (`StaleSource`). What is not a regular file, or starts as a gzip file, is refused, since no
//! offset leads into it. `Stream` reads a source forward, and stays where it was made. Internal but
//! for `Source`.

const std = @import("std");

pub const Source = union(enum) {
    bytes: []const u8,
    file: struct { handle: std.Io.File, io: std.Io },
};

pub const Stream = union(enum) {
    bytes: std.Io.Reader,
    file: std.Io.File.Reader,

    pub const BUFFER_BYTES = 64 * 1024;

    pub fn init(source: Source, buffer: []u8) Stream {
        switch (source) {
            .bytes => |bytes| return .{ .bytes = .fixed(bytes) },
            .file => |file| {
                var opened = file.handle.reader(file.io, buffer);
                opened.mode = .positional_simple;
                return .{ .file = opened };
            },
        }
    }

    pub fn reader(self: *Stream) *std.Io.Reader {
        return switch (self.*) {
            .bytes => |*bytes| bytes,
            .file => |*file| &file.interface,
        };
    }
};

pub fn stamp(source: Source) (std.Io.File.StatError || error{UnsupportedSource})!?std.Io.File.Stat {
    const stat = switch (source) {
        .bytes => return null,
        .file => |file| try file.handle.stat(file.io),
    };
    if (stat.kind != .file) return error.UnsupportedSource;
    return stat;
}

pub fn documentStamp(
    source: Source,
) (std.Io.File.StatError || std.Io.File.ReadPositionalError || error{ UnsupportedSource, TruncatedSource })!?std.Io.File.Stat {
    const stat = try stamp(source);
    const total = size(source, stat);
    var start: [2]u8 = @splat(0);
    if (total >= start.len) try readAt(source, total, &start, 0);
    return if (std.mem.eql(u8, &start, "\x1f\x8b")) error.UnsupportedSource else stat;
}

pub fn size(source: Source, stat: ?std.Io.File.Stat) u64 {
    return if (stat) |value| value.size else source.bytes.len;
}

pub fn check(source: Source, original: ?std.Io.File.Stat) (std.Io.File.StatError || error{StaleSource})!void {
    const file = switch (source) {
        .bytes => return,
        .file => |file| file,
    };
    const current = try file.handle.stat(file.io);
    const before = original.?;
    if (current.size != before.size or current.inode != before.inode or !std.meta.eql(current.mtime, before.mtime))
        return error.StaleSource;
}

pub fn recordsToCome(count: usize, declared: ?usize, read: u64, left: u64) u64 {
    const fitting = left / @max(1, read / count);
    const guess = fitting + fitting / 16;
    const total = declared orelse return guess;
    return if (total > count) @min(@max(guess, count / 2), total - count) else guess;
}

pub fn readAt(source: Source, total: u64, output: []u8, offset: u64) (std.Io.File.ReadPositionalError || error{TruncatedSource})!void {
    if (offset > total or output.len > total - offset) return error.TruncatedSource;
    switch (source) {
        .bytes => |bytes| @memcpy(output, bytes[offset..][0..output.len]),
        .file => |file| if (try file.handle.readPositionalAll(file.io, output, offset) != output.len) return error.TruncatedSource,
    }
}

// --- Tests ---

test "[unit] - [seekable input]: expects as many records as fit, and no more than the document says" {
    for ([_]?usize{ null, 40, 27, 26, 12, 11, 10, 9, 0 }, [_]u64{ 17, 17, 17, 16, 2, 1, 17, 17, 17 }) |declared, expected|
        try std.testing.expectEqual(expected, recordsToCome(10, declared, 1000, 1600));
    try std.testing.expectEqual(5, recordsToCome(10, 40, 1000, 100));
    try std.testing.expectEqual(3, recordsToCome(10, 13, 1000, 100));
    try std.testing.expectEqual(0, recordsToCome(10, null, 1000, 0));
    try std.testing.expectEqual(17, recordsToCome(10, null, 0, 16));
    try std.testing.expectEqual(1, recordsToCome(1, 2, 1, std.math.maxInt(u48)));
}
