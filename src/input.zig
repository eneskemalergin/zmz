//! The input of a reader that seeks: immutable bytes or a regular file. Every format's index reads
//! record spans from it; a file is stat'ed when the index is built, so a later read can tell
//! whether the file changed underneath it.

const std = @import("std");

/// Immutable bytes or a regular-file handle, borrowed until the reader's `deinit`.
pub const Source = union(enum) {
    bytes: []const u8,
    file: struct { handle: std.Io.File, io: std.Io },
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

/// Fills `output` from `offset`; a span past `total`, or a file that ends early, is TruncatedSource.
pub fn readAt(source: Source, total: u64, output: []u8, offset: u64) (std.Io.File.ReadPositionalError || error{TruncatedSource})!void {
    if (offset > total or output.len > total - offset) return error.TruncatedSource;
    switch (source) {
        .bytes => |bytes| @memcpy(output, bytes[@intCast(offset)..][0..output.len]),
        .file => |file| if (try file.handle.readPositionalAll(file.io, output, offset) != output.len) return error.TruncatedSource,
    }
}
