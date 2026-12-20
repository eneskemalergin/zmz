//! The input of a reader that seeks: immutable bytes or a regular file. Every format's index reads
//! record spans from it; a file is stat'ed when the index is built, so a later read can tell
//! whether the file changed underneath it.

const std = @import("std");

/// Immutable bytes or a regular-file handle, borrowed until the reader's `deinit`.
pub const Source = union(enum) {
    bytes: []const u8,
    file: struct { handle: std.Io.File, io: std.Io },
};

// The forward input an index is built from: the bytes themselves, or a file read through `buffer`.
// Its reader points into it, so it stays where it was made.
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

/// The stat of a file source (null for bytes); a source that is not a regular file is refused.
pub fn stamp(source: Source) (std.Io.File.StatError || error{UnsupportedSource})!?std.Io.File.Stat {
    const stat = switch (source) {
        .bytes => return null,
        .file => |file| try file.handle.stat(file.io),
    };
    if (stat.kind != .file) return error.UnsupportedSource;
    return stat;
}

/// `stamp` for a source whose records are found by offset: one that starts as a gzip file does is
/// refused, since no offset leads into it.
pub fn documentStamp(
    source: Source,
) (std.Io.File.StatError || std.Io.File.ReadPositionalError || error{ UnsupportedSource, TruncatedSource })!?std.Io.File.Stat {
    const stat = try stamp(source);
    const total = size(source, stat);
    var start: [2]u8 = @splat(0);
    if (total >= start.len) try readAt(source, total, &start, 0);
    return if (std.mem.eql(u8, &start, "\x1f\x8b")) error.UnsupportedSource else stat;
}

/// The source's size: the stat's for a file, the length for bytes.
pub fn size(source: Source, stat: ?std.Io.File.Stat) u64 {
    return if (stat) |value| value.size else source.bytes.len;
}

/// Fails if a file source's size, inode, or modification time differs from `original`.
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

/// About how many records follow the first `count`, which take `read` bytes, in the `left` bytes after
/// them: as many as fit at the mean length so far and a sixteenth more, since lengths vary. While the
/// count the document gives, `declared`, leaves some, it is at least half of `count`, since the first
/// may be long, and no more than those left. That count alone says too little: a program that drops
/// records may leave the old one.
pub fn recordsToCome(count: usize, declared: ?usize, read: u64, left: u64) u64 {
    const fitting = left / @max(1, read / count);
    const guess = fitting + fitting / 16;
    const total = declared orelse return guess;
    return if (total > count) @min(@max(guess, count / 2), total - count) else guess;
}

/// Fills `output` from `offset`; a span past `total`, or a file that ends early, is TruncatedSource.
pub fn readAt(source: Source, total: u64, output: []u8, offset: u64) (std.Io.File.ReadPositionalError || error{TruncatedSource})!void {
    if (offset > total or output.len > total - offset) return error.TruncatedSource;
    switch (source) {
        .bytes => |bytes| @memcpy(output, bytes[offset..][0..output.len]),
        .file => |file| if (try file.handle.readPositionalAll(file.io, output, offset) != output.len) return error.TruncatedSource,
    }
}

// --- Tests ---

test "[unit] - [seekable input]: expects as many records as fit, and no more than the document says" {
    // Ten records of 100 bytes, and 1,600 bytes after them: room for 16, and one more.
    for ([_]?usize{ null, 40, 27, 26, 12, 11, 10, 9, 0 }, [_]u64{ 17, 17, 17, 16, 2, 1, 17, 17, 17 }) |declared, expected|
        try std.testing.expectEqual(expected, recordsToCome(10, declared, 1000, 1600));
    // A long first record: the bytes left would hold one like it, and the document says 30 or 3.
    try std.testing.expectEqual(5, recordsToCome(10, 40, 1000, 100));
    try std.testing.expectEqual(3, recordsToCome(10, 13, 1000, 100));
    // Nothing left, records of no length, and the largest numbers.
    try std.testing.expectEqual(0, recordsToCome(10, null, 1000, 0));
    try std.testing.expectEqual(17, recordsToCome(10, null, 0, 16));
    try std.testing.expectEqual(1, recordsToCome(1, 2, 1, std.math.maxInt(u48)));
}
