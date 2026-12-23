//! Handles the Zstandard payloads of arrays, with zipir. Buffers must not overlap
//! (`OverlappingBuffers`), output after a failure is unspecified but stays within its buffer, and
//! errors have the names that `zlib` gives the same faults.
//!
//! Decoding takes a whole payload and writes straight into the output, which is also its history,
//! so no window is kept beside it. `Decoder` and `Compressor` own their storage, serve one payload
//! after another, and must not be copied.

const std = @import("std");
const zipir = @import("zipir");
const zlib = @import("zlib.zig");
const overlaps = @import("core.zig").overlaps;

pub const DecompressError = zlib.DecompressError;
pub const CompressError = zlib.CompressError;
pub const Preset = zlib.Preset;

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

    pub fn decode(self: *Decoder, output: []u8, source: []const u8) DecompressError![]u8 {
        if (overlaps(output, source)) return error.OverlappingBuffers;
        if (zlib.zstdFast(output, source)) |result| return result;
        return decodeWith(self.state, output, source);
    }
};

pub fn decompress(output: []u8, source: []const u8) DecompressError![]u8 {
    if (overlaps(output, source)) return error.OverlappingBuffers;
    if (zlib.zstdFast(output, source)) |result| return result;
    return decodeOnStack(output, source);
}

noinline fn decodeOnStack(output: []u8, source: []const u8) DecompressError![]u8 {
    var state: zipir.zstd.SliceDecoder = .{};
    return decodeWith(&state, output, source);
}

pub const Compressor = struct {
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

    pub fn compress(self: *Compressor, output: []u8, source: []const u8) CompressError![]u8 {
        if (overlaps(output, source)) return error.OverlappingBuffers;
        const writer = try self.start(output, source.len);
        writer.writeAll(source) catch {
            self.cancel();
            return error.OutputTooSmall;
        };
        return self.finishOutput();
    }

    pub fn start(self: *Compressor, output: []u8, size: ?u64) error{OutputTooSmall}!*std.Io.Writer {
        self.destination = std.Io.Writer.fixed(output);
        const writer = self.startWriter(&self.destination, size) catch return error.OutputTooSmall;
        self.open = .output;
        return writer;
    }

    pub fn finish(self: *Compressor) error{ OutputTooSmall, InvalidState }![]u8 {
        if (self.open != .output) return error.InvalidState;
        return self.finishOutput();
    }

    pub fn startWriter(self: *Compressor, destination: *std.Io.Writer, size: ?u64) std.Io.Writer.Error!*std.Io.Writer {
        self.open = .none;
        try self.state.init(destination, .{ .preset = zlib.presetOf(self.preset) });
        if (size) |bytes| self.state.pledge(bytes);
        self.open = .writer;
        return &self.state.writer;
    }

    pub fn cancel(self: *Compressor) void {
        self.open = .none;
    }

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

pub fn compressBound(source_len: usize) usize {
    return source_len +| 3 * BLOCK_PARTS *| (source_len / BLOCK_MAX +| 1) +| 18 +| 4;
}

const BLOCK_MAX = 128 * 1024;
const BLOCK_PARTS = 16;

fn decodeWith(state: *zipir.zstd.SliceDecoder, output: []u8, source: []const u8) DecompressError![]u8 {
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

test "[property] - [zstd]: round trips each preset, and the bound covers incompressible input" {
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
