//! The binary file of an imzML pair: 16 bytes of UUID, then the arrays, each wherever the
//! document says it is.
//!
//! An `Ibd` borrows its source (bytes or a regular file) until it is no longer used, and holds
//! nothing of the file but its size, its stamp, and its first 16 bytes. Every read is checked
//! against the file before any storage is sized, so a document cannot make a read allocate more
//! than its bytes in the file can fill. Do not use one `Ibd` from two threads at once.
//!
//! `check`, `fill`, `expectDeclared`, and `Hasher` are internal: the readers and the writer of this
//! namespace use them.

const std = @import("std");
const seekable = @import("../input.zig");
const XML_WHITESPACE = @import("../cv/source.zig").XML_WHITESPACE;
const zlib = @import("../binary/zlib.zig");
const model = @import("../mzml/model.zig");
const DecodedArrays = @import("../mzml/decoded_arrays.zig");
const Sha1 = @import("../binary/sha1.zig").Sha1;
const Diagnostic = @import("diagnostic.zig");
const External = @import("external.zig");
const Uuid = @import("uuid.zig").Uuid;

const Ibd = @This();

/// Immutable bytes or a regular-file handle.
pub const Source = seekable.Source;

/// The bytes the UUID takes at the start of the file; no array lies before this offset.
pub const HEADER_BYTES = 16;

// The most DEFLATE expands: a match takes at least two bits and gives at most 258 bytes.
const MAX_EXPANSION = 1032;

pub const ChecksumKind = enum {
    md5,
    sha1,
    sha256,

    /// Bytes of the digest; its text is twice as many hexadecimal digits.
    pub fn size(self: ChecksumKind) usize {
        return switch (self) {
            .md5 => 16,
            .sha1 => 20,
            .sha256 => 32,
        };
    }
};

pub const OpenError = std.Io.File.StatError || std.Io.File.ReadPositionalError || error{ UnsupportedSource, TruncatedSource };
pub const ReadError = OpenError || DecodedArrays.Error || zlib.DecompressError ||
    error{ StaleSource, InvalidValue, MissingValue, LengthOverflow, DecodedSizeMismatch };
pub const VerifyError = OpenError || std.mem.Allocator.Error || error{ StaleSource, InvalidValue, ChecksumMismatch };

source: Source,
size: u64,
stamp: ?std.Io.File.Stat,
first: Uuid,
failure: ?Diagnostic = null,

/// Reads the file's size and its first 16 bytes. A source that is not a regular file is
/// `UnsupportedSource`, and one shorter than 16 bytes `TruncatedSource`.
pub fn open(source: Source) OpenError!Ibd {
    const stamp = try seekable.stamp(source);
    var self: Ibd = .{ .source = source, .size = seekable.size(source, stamp), .stamp = stamp, .first = undefined };
    try seekable.readAt(source, self.size, &self.first.bytes, 0);
    return self;
}

/// The UUID the file starts with.
pub fn uuid(self: *const Ibd) Uuid {
    return self.first;
}

/// The last failure of `expect`, `read`, or `verify`; each call clears it first.
pub fn diagnostic(self: *const Ibd) ?Diagnostic {
    return self.failure;
}

/// Compares the file's UUID with the one the document declares: `PairMismatch` unless they are
/// equal byte for byte. The report holds both, and says when the file's is the declared one laid
/// out as a GUID, which a writer that dumped the structure from memory produces.
pub fn expect(self: *Ibd, declared: Uuid) error{PairMismatch}!void {
    self.failure = null;
    if (self.first.eql(declared)) return;
    self.failure = Diagnostic.init(error.PairMismatch, .open, .binary, .{ .pair = .{
        .declared = declared,
        .found = self.first,
        .guid_order = self.first.eql(declared.guidOrder()),
    } });
    return error.PairMismatch;
}

// `expect` for what a document declares: one that declares no UUID is `PairMismatch` too.
pub fn expectDeclared(self: *Ibd, declared: ?Uuid) error{PairMismatch}!void {
    if (declared) |value| return self.expect(value);
    self.failure = Diagnostic.init(error.PairMismatch, .open, .document, .{ .pair = .{ .declared = null, .found = self.first } });
    return error.PairMismatch;
}

/// Reads one array into `output`, replacing its earlier results, and returns the values, which
/// last as that owner's arrays do; `output.get(0)` returns the same array. The narrow integer
/// types are returned as `int32`. An array of no values is not read, wherever it says it lies.
///
/// Checked before any storage is sized: the array starts at or after byte 16 (`InvalidValue`),
/// its bytes lie inside the file (`TruncatedSource`), and a zlib array states its encoded length
/// (`MissingValue`). The values then fit `output`'s `array_bytes` and `record_array_bytes`, and
/// a zlib array's compressed bytes fit `array_bytes` (`LimitExceeded`). A zlib stream that does
/// not hold exactly the declared values is `DecodedSizeMismatch`, before any storage is sized
/// when no stream of its length could hold them. A file that changed since it was opened is
/// `StaleSource`.
pub fn read(self: *Ibd, place: External, output: *DecodedArrays) ReadError!DecodedArrays.Values {
    self.failure = null;
    if (output.busy) return error.InvalidState;
    output.reset();
    errdefer output.reset();
    output.busy = true;
    defer output.busy = false;
    try self.fill(place, output, 0);
    try self.check(.read_array);
    output.complete();
    return output.get(0).?.values;
}

/// Hashes the whole file, UUID included, and compares the digest with `text`, the value the
/// document declares for that kind: `ChecksumMismatch` when they differ. `text` must be the
/// digest's hexadecimal digits in either case, XML white space around them ignored
/// (`InvalidValue` otherwise, before anything is read). The file is read once, through a buffer
/// allocated for the call.
pub fn verify(self: *Ibd, allocator: std.mem.Allocator, kind: ChecksumKind, text: []const u8) VerifyError!void {
    self.failure = null;
    errdefer |err| if (self.failure == null) {
        self.failure = Diagnostic.init(err, .verify, .binary, .none);
    };
    var declared: [32]u8 = undefined;
    const digits = std.mem.trim(u8, text, XML_WHITESPACE);
    if (digits.len != 2 * kind.size()) return error.InvalidValue;
    const expected = std.fmt.hexToBytes(declared[0..kind.size()], digits) catch return error.InvalidValue;

    const buffer = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(buffer);
    try self.check(.verify);
    var hasher: Hasher = .init(kind);
    var offset: u64 = 0;
    while (offset < self.size) {
        const piece = buffer[0..@min(buffer.len, self.size - offset)];
        try seekable.readAt(self.source, self.size, piece, offset);
        hasher.update(piece);
        offset += piece.len;
    }
    try self.check(.verify);
    var digest: [32]u8 = undefined;
    if (!std.mem.eql(u8, expected, hasher.final(&digest))) return error.ChecksumMismatch;
}

// The digest of a binary file while its bytes are read or written.
pub const Hasher = union(ChecksumKind) {
    md5: std.crypto.hash.Md5,
    sha1: Sha1,
    sha256: std.crypto.hash.sha2.Sha256,

    pub fn init(kind: ChecksumKind) Hasher {
        return switch (kind) {
            .md5 => .{ .md5 = .init(.{}) },
            .sha1 => .{ .sha1 = .{} },
            .sha256 => .{ .sha256 = .init(.{}) },
        };
    }

    pub fn update(self: *Hasher, bytes: []const u8) void {
        switch (self.*) {
            inline else => |*state| state.update(bytes),
        }
    }

    pub fn final(self: *Hasher, digest: *[32]u8) []const u8 {
        switch (self.*) {
            .md5 => |*state| state.final(digest[0..16]),
            .sha1 => |*state| digest[0..20].* = state.finalResult(),
            .sha256 => |*state| state.final(digest),
        }
        return digest[0..@as(ChecksumKind, self.*).size()];
    }
};

/// Fails with `StaleSource` when a file source is not the file that was opened, whenever it changed.
/// For the readers of this namespace, which check once after a record's arrays.
pub fn check(self: *Ibd, operation: Diagnostic.Operation) (std.Io.File.StatError || error{StaleSource})!void {
    seekable.check(self.source, self.stamp) catch |err| {
        if (self.failure == null) self.failure = Diagnostic.init(err, operation, .binary, .none);
        return err;
    };
}

/// Adds one array to the results `output` is collecting, at `source_position`. For the readers of
/// this namespace: the caller has reset `output`, holds it busy, checks the file after the last
/// array, and completes `output`.
pub fn fill(self: *Ibd, place: External, output: *DecodedArrays, source_position: usize) ReadError!void {
    self.readInto(place, output, source_position) catch |err| {
        // A file that changed is why a read of it fails, whatever the failure looks like.
        const report = self.failure;
        self.failure = null;
        try self.check(.read_array);
        self.failure = report;
        return err;
    };
}

fn readInto(self: *Ibd, place: External, output: *DecodedArrays, source_position: usize) ReadError!void {
    errdefer |err| if (self.failure == null) {
        self.failure = Diagnostic.init(err, .read_array, .binary, switch (@as(anyerror, err)) {
            error.LimitExceeded => if (output.failure) |failure| switch (failure.detail) {
                .limit => |limit| .{ .limit = .{ .name = limit.name, .maximum = limit.maximum, .needed = limit.needed } },
                else => .none,
            } else .none,
            else => .none,
        });
    };
    const encoding: model.Encoding = .{
        .primitive = place.storage.primitive(),
        .pipeline = if (place.compression == .zlib) .zlib else .none,
    };
    if (place.count == 0) {
        _ = try output.beginValues(encoding, 0, place.role, source_position);
        return;
    }
    const stored = try place.byteLength();
    const count: usize = place.count;
    const narrow = std.math.mul(usize, count, place.storage.size()) catch return error.LengthOverflow;
    if (place.offset < HEADER_BYTES or place.offset > self.size or stored > self.size - place.offset) {
        const err = if (place.offset < HEADER_BYTES) error.InvalidValue else error.TruncatedSource;
        self.failure = Diagnostic.init(err, .read_array, .binary, .{
            .place = .{ .offset = place.offset, .needed = stored, .size = self.size },
        });
        return @as(ReadError!void, err);
    }
    if (place.compression == .zlib and narrow > stored *| MAX_EXPANSION) return error.DecodedSizeMismatch;
    const bytes = try output.beginValues(encoding, count, place.role, source_position);
    // A narrow type is read into the end of its values' storage and widened from there.
    const target = bytes[bytes.len - narrow ..];
    if (place.compression == .zlib) {
        defer output.releaseScratch();
        const packed_bytes = try output.payloadScratch(stored);
        try seekable.readAt(self.source, self.size, packed_bytes, place.offset);
        const inflated = zlib.decompress(target, packed_bytes) catch |err| {
            if (err != error.OutputTooSmall) return @as(ReadError!void, err);
            // More than the declared values.
            return error.DecodedSizeMismatch;
        };
        if (inflated.len != target.len) {
            self.failure = Diagnostic.init(error.DecodedSizeMismatch, .read_array, .binary, .{ .size = .{ .expected = target.len, .actual = inflated.len } });
            return error.DecodedSizeMismatch;
        }
    } else {
        try seekable.readAt(self.source, self.size, target, place.offset);
    }
    switch (place.storage) {
        .int8 => widen(i8, bytes, count),
        .int16 => widen(i16, bytes, count),
        else => {},
    }
}

// Widens `count` little-endian values at the end of `bytes` into 32-bit values from its start.
// A value is read before the wide value that may cover it is written, and the narrow values
// still to be read start at or after the next wide value's end, so the two never cross.
fn widen(comptime Narrow: type, bytes: []u8, count: usize) void {
    const size = @sizeOf(Narrow);
    const tail = bytes[bytes.len - count * size ..];
    for (0..count) |i| {
        const value = std.mem.readInt(Narrow, tail[i * size ..][0..size], .little);
        std.mem.writeInt(i32, bytes[i * 4 ..][0..4], value, .little);
    }
}

// --- Tests ---

test "[property] - [imzML binary file]: widens narrow integers in place without losing one" {
    var random = std.Random.DefaultPrng.init(std.testing.random_seed);
    inline for (.{ i8, i16 }) |Narrow| {
        for ([_]usize{ 0, 1, 2, 3, 7, 64, 257 }) |count| {
            const bytes = try std.testing.allocator.alloc(u8, count * 4);
            defer std.testing.allocator.free(bytes);
            const expected = try std.testing.allocator.alloc(i32, count);
            defer std.testing.allocator.free(expected);
            const tail = bytes[bytes.len - count * @sizeOf(Narrow) ..];
            for (expected, 0..) |*value, i| {
                const narrow = random.random().int(Narrow);
                value.* = narrow;
                std.mem.writeInt(Narrow, tail[i * @sizeOf(Narrow) ..][0..@sizeOf(Narrow)], narrow, .little);
            }
            widen(Narrow, bytes, count);
            for (expected, 0..) |value, i| try std.testing.expectEqual(value, std.mem.readInt(i32, bytes[i * 4 ..][0..4], .little));
        }
    }
}
