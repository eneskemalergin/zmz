//! Handles independent Zstandard (RFC 8878) array payloads with zipir. Buffers must be disjoint
//! (`OverlappingBuffers` otherwise); output after a failure is unspecified but stays within its
//! buffer.
//!
//! Decoding takes a whole payload: zipir's slice decoder writes straight into the output, which
//! is also its history, so no window is kept beside it (26 KiB of tables), where its streaming
//! reader would hold 8 MiB. A payload may hold several frames; skippable frames are skipped, a
//! checksum or content size in a frame is checked, and a frame naming a dictionary is
//! `UnsupportedDictionary`. Errors use the names `zlib` uses for the same faults. Under
//! `-Dkernel-backend=dispatch`, CPUs with x86-64-v3 decode through the copy of zipir's decoder
//! built into zlib's x86-64-v3 object, with its tables on the stack (26 KiB).

const std = @import("std");
const zipir = @import("zipir");
const zlib = @import("zlib.zig");
const overlaps = @import("core.zig").overlaps;

pub const DecompressError = zlib.DecompressError;
pub const CompressError = zlib.CompressError;
pub const Preset = zlib.Preset;

/// Reusable decoding tables with one owner, for decoding many payloads without 26 KiB on the
/// stack each time. Do not copy a live instance: a copy and the original would free the same
/// tables on deinit.
pub const Decoder = struct {
    allocator: std.mem.Allocator,
    state: *zipir.zstd.SliceDecoder,

    pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!Decoder {
        const state = try allocator.create(zipir.zstd.SliceDecoder);
        state.* = .{};
        return .{ .allocator = allocator, .state = state };
    }

    pub fn deinit(self: *Decoder) void {
        self.allocator.destroy(self.state);
        self.* = undefined;
    }

    /// As `decompress`, with these tables.
    pub fn decode(self: *Decoder, output: []u8, source: []const u8) DecompressError![]u8 {
        return decodeWith(self.state, output, source);
    }
};

/// Decodes every frame of source into output and returns the written prefix. Expanding past
/// output's capacity is `OutputTooSmall`; an empty source is `TruncatedInput`. The decoding
/// tables (26 KiB) live on the stack for the call.
pub fn decompress(output: []u8, source: []const u8) DecompressError![]u8 {
    if (overlaps(output, source)) return error.OverlappingBuffers;
    // The x86-64-v3 decoder keeps its own tables on its stack, so these are reserved only when
    // it does not run, never both.
    if (zlib.zstdFast(output, source)) |result| return result;
    return decodePortable(output, source);
}

noinline fn decodePortable(output: []u8, source: []const u8) DecompressError![]u8 {
    var state: zipir.zstd.SliceDecoder = .{};
    return decodeWith(&state, output, source);
}

/// Reusable compression storage with one owner (zipir's compressor, about 4.8 MiB, allocated by
/// `init`). Do not copy a live instance: a copy and the original would free the same state on
/// deinit. Each stream is one frame with a content checksum; calls are independent streams, and a
/// failed call does not prevent reuse.
pub const Compressor = struct {
    /// `InvalidState` is a `finish` without its `start`.
    pub const Error = CompressError || error{InvalidState};

    allocator: std.mem.Allocator,
    state: *zipir.zstd.Compressor,
    preset: Preset,
    destination: std.Io.Writer = undefined,
    open: enum { none, output, writer } = .none,

    pub fn init(allocator: std.mem.Allocator, preset: Preset) std.mem.Allocator.Error!Compressor {
        return .{ .allocator = allocator, .state = try allocator.create(zipir.zstd.Compressor), .preset = preset };
    }

    pub fn deinit(self: *Compressor) void {
        self.allocator.destroy(self.state);
        self.* = undefined;
    }

    /// Writes one frame of source, with its content size, without allocating.
    pub fn compress(self: *Compressor, output: []u8, source: []const u8) CompressError![]u8 {
        if (overlaps(output, source)) return error.OverlappingBuffers;
        const writer = try self.start(output, source.len);
        writer.writeAll(source) catch {
            self.cancel();
            return error.OutputTooSmall;
        };
        return self.finishOutput();
    }

    /// Starts one frame into output and returns the writer for its source; finish ends it.
    /// A write error on the writer means output is full. `size`, when known, is written in the
    /// frame header and must be exactly the bytes written. output stays borrowed until finish.
    pub fn start(self: *Compressor, output: []u8, size: ?u64) error{OutputTooSmall}!*std.Io.Writer {
        self.destination = std.Io.Writer.fixed(output);
        // zipir's only compression error is a full output writer.
        const writer = self.startWriter(&self.destination, size) catch return error.OutputTooSmall;
        self.open = .output;
        return writer;
    }

    /// Ends the frame begun by start and returns the written prefix of its output.
    pub fn finish(self: *Compressor) error{ OutputTooSmall, InvalidState }![]u8 {
        if (self.open != .output) return error.InvalidState;
        return self.finishOutput();
    }

    /// Starts one frame into destination, which stays borrowed until `finishWriter`, and returns
    /// the writer for its source; `size` as for start. Write errors are destination's.
    /// Destination must not call this compressor while it writes.
    pub fn startWriter(self: *Compressor, destination: *std.Io.Writer, size: ?u64) std.Io.Writer.Error!*std.Io.Writer {
        self.open = .none;
        try self.state.init(destination, .{ .preset = switch (self.preset) {
            .fast => .fast,
            .even => .even,
            .dense => .dense,
        } });
        if (size) |bytes| self.state.pledge(bytes);
        self.open = .writer;
        return &self.state.writer;
    }

    /// Abandons the open frame after its source failed; the next start begins a new one.
    pub fn cancel(self: *Compressor) void {
        self.open = .none;
    }

    /// Ends the frame begun by `startWriter`. The frame is closed even when a write fails. A
    /// frame begun by `start` is `InvalidState` and stays open for `finish`.
    pub fn finishWriter(self: *Compressor) (std.Io.Writer.Error || error{InvalidState})!void {
        if (self.open != .writer) return error.InvalidState;
        self.open = .none;
        _ = try self.state.finish();
    }

    fn finishOutput(self: *Compressor) ![]u8 {
        self.open = .none;
        _ = self.state.finish() catch |err| switch (err) {
            error.WriteFailed => return error.OutputTooSmall,
        };
        return self.destination.buffered();
    }
};

/// Returns the largest frame `compress` can write for `source_len` bytes. zipir writes a raw
/// block wherever compression would not be smaller, and at the `even` and `dense` presets may
/// split each 128 KiB of input into up to 16 blocks; so a frame never exceeds the source plus
/// a 3-byte header for each of those blocks, the frame header (at most 18 bytes), and the
/// 4-byte checksum.
pub fn compressBound(source_len: usize) usize {
    return source_len +| 3 * BLOCK_PARTS *| (source_len / BLOCK_MAX +| 1) +| 18 +| 4;
}

const BLOCK_MAX = 128 * 1024;
// The most blocks zipir 0.5.0 writes for one 128 KiB of input (`SEGMENTS` in its zstd encoder).
const BLOCK_PARTS = 16;

fn decodeWith(state: *zipir.zstd.SliceDecoder, output: []u8, source: []const u8) DecompressError![]u8 {
    if (overlaps(output, source)) return error.OverlappingBuffers;
    // The x86-64-v3 build of the same decoder, where the CPU runs it (see zlib.zig).
    if (zlib.zstdFast(output, source)) |result| return result;
    const length = state.decode(source, output) catch |err| return switch (err) {
        error.Truncated => error.TruncatedInput,
        error.DictionaryUnsupported => error.UnsupportedDictionary,
        error.ChecksumMismatch => error.ChecksumMismatch,
        error.TrailingData => error.TrailingInput,
        error.OutputLimitExceeded => error.OutputTooSmall,
        error.BadHeader,
        error.WindowTooLarge,
        error.BadBlock,
        error.BadLiterals,
        error.BadHuffman,
        error.BadSequences,
        error.BadOffset,
        error.ContentSizeMismatch,
        => error.InvalidData,
    };
    return output[0..length];
}

// --- Tests ---

test "[property] - [zstd]: the bound covers input that mixes compressible and random stretches" {
    const allocator = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(0x5917);
    const source = try allocator.alloc(u8, 600 * 1024);
    defer allocator.free(source);
    // Stretches of 256 to 8,192 bytes, alternately one repeated byte and noise, so the dense and
    // even presets split blocks and keep some parts raw.
    var position: usize = 0;
    while (position < source.len) {
        const length = @min(source.len - position, random.random().intRangeAtMost(usize, 256, 8192));
        if (random.random().boolean()) @memset(source[position..][0..length], 'a') else random.random().bytes(source[position..][0..length]);
        position += length;
    }
    const output = try allocator.alloc(u8, compressBound(source.len));
    defer allocator.free(output);
    const back = try allocator.alloc(u8, source.len);
    defer allocator.free(back);
    for ([_]Preset{ .fast, .even, .dense }) |preset| {
        var compressor = try Compressor.init(allocator, preset);
        defer compressor.deinit();
        for ([_]usize{ 1, 1000, 131072, 131073, source.len }) |len| {
            const frame = try compressor.compress(output, source[0..len]);
            try std.testing.expect(frame.len <= compressBound(len));
            try std.testing.expectEqualSlices(u8, source[0..len], try decompress(back[0..len], frame));
        }
    }
}

test "[unit] - [zstd]: round trips each preset, and the bound covers incompressible input" {
    const allocator = std.testing.allocator;
    var noise: [300 * 1024]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0x5eed);
    random.random().bytes(&noise);
    for ([_]Preset{ .fast, .even, .dense }) |preset| {
        var compressor = try Compressor.init(allocator, preset);
        defer compressor.deinit();
        for ([_][]const u8{ "", "abcabcabcabcabcabc", &noise }) |source| {
            const output = try allocator.alloc(u8, compressBound(source.len));
            defer allocator.free(output);
            const frame = try compressor.compress(output, source);
            const back = try allocator.alloc(u8, source.len);
            defer allocator.free(back);
            try std.testing.expectEqualSlices(u8, source, try decompress(back, frame));
        }
    }
}
