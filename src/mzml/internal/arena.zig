//! A single-threaded bump arena for the reader's record and header storage. Zig 0.16's
//! `std.heap.ArenaAllocator` is safe across threads and pays an atomic read-modify-write on every
//! allocation; the reader allocates every node, parameter, and attribute of a record from one
//! arena on one thread, so it uses this one instead.
//!
//! Memory comes from the child allocator in chunks; each allocation bumps the newest chunk. When
//! it is full, the child allocator extends it in place if it can, and otherwise a new chunk is
//! taken, half again the larger of the previous chunk and the request. The last allocation can grow or shrink in place, and
//! freeing it gives its bytes back, so a list growing at the end of the arena does not copy.

const std = @import("std");
const Alignment = std.mem.Alignment;

const Arena = @This();

child: std.mem.Allocator,
// The newest chunk first; each chunk's header sits at the start of its own memory.
chunks: ?*Chunk = null,
// Bytes used in the newest chunk, header included.
end: usize = 0,

const Chunk = struct {
    next: ?*Chunk,
    // The chunk's whole size, header included.
    size: usize,

    fn bytes(self: *Chunk) [*]u8 {
        return @ptrCast(self);
    }
};

const HEADER = std.mem.alignForward(usize, @sizeOf(Chunk), 16);
const FIRST_CHUNK = 4096;

pub fn init(child: std.mem.Allocator) Arena {
    return .{ .child = child };
}

pub fn deinit(self: *Arena) void {
    var chunk = self.chunks;
    while (chunk) |current| {
        chunk = current.next;
        self.freeChunk(current);
    }
    self.* = undefined;
}

/// Invalidates every allocation. Keeps the newest chunk when it is at most `limit` bytes, so
/// records of similar size reuse it, and frees the rest.
pub fn reset(self: *Arena, limit: usize) void {
    const newest = self.chunks orelse return;
    var chunk = newest.next;
    while (chunk) |current| {
        chunk = current.next;
        self.freeChunk(current);
    }
    if (newest.size > limit) {
        self.freeChunk(newest);
        self.chunks = null;
    } else {
        newest.next = null;
    }
    self.end = HEADER;
}

pub fn allocator(self: *Arena) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &vtable };
}

const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

fn alloc(context: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    _ = ret_addr;
    const self: *Arena = @ptrCast(@alignCast(context));
    if (self.chunks) |chunk| {
        const base = @intFromPtr(chunk.bytes());
        const start = alignment.forward(base + self.end) - base;
        if (start <= chunk.size and len <= chunk.size - start) {
            self.end = start + len;
            return chunk.bytes() + start;
        }
    }
    return self.allocInNewChunk(len, alignment);
}

fn allocInNewChunk(self: *Arena, len: usize, alignment: Alignment) ?[*]u8 {
    const previous = if (self.chunks) |chunk| chunk.size else 0;
    const needed = std.math.add(usize, HEADER + alignment.toByteUnits(), len) catch return null;
    // First grow the newest chunk where the child allocator can extend it in place, as large
    // blocks usually can; then a new chunk, sized as std's arena sizes one.
    if (self.chunks) |chunk| {
        const base = @intFromPtr(chunk.bytes());
        const start = alignment.forward(base + self.end) - base;
        const fits = std.math.add(usize, start, len) catch return null;
        // Geometric, so a run of small allocations past the end asks the child once, not once
        // each.
        const grown = @max(fits, chunk.size +| chunk.size / 2);
        const memory: []align(16) u8 = @alignCast(chunk.bytes()[0..chunk.size]);
        if (self.child.resize(memory, grown)) {
            chunk.size = grown;
            self.end = fits;
            return chunk.bytes() + start;
        }
    }
    // Half again the larger of the previous chunk and the request: geometric growth for small
    // requests, and a large reservation costs half again itself, not the arena's history.
    const wanted = @max(previous, needed) +| 16;
    // Half again must not overflow: up to this bound it is at most maxInt, and a request past it
    // cannot be met anyway.
    if (wanted > std.math.maxInt(usize) / 3 * 2) return null;
    const size = @max(FIRST_CHUNK, wanted + wanted / 2);
    const memory = self.child.alignedAlloc(u8, .@"16", size) catch return null;
    const chunk: *Chunk = @ptrCast(memory.ptr);
    chunk.* = .{ .next = self.chunks, .size = size };
    self.chunks = chunk;
    const base = @intFromPtr(memory.ptr);
    const start = alignment.forward(base + HEADER) - base;
    self.end = start + len;
    return memory.ptr + start;
}

// Whether memory is the newest chunk's last allocation.
fn isLast(self: *const Arena, memory: []u8) bool {
    const chunk = self.chunks orelse return false;
    return @intFromPtr(memory.ptr) + memory.len == @intFromPtr(chunk.bytes()) + self.end;
}

fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
    _ = alignment;
    _ = ret_addr;
    const self: *Arena = @ptrCast(@alignCast(context));
    if (!self.isLast(memory)) return new_len <= memory.len;
    const start = self.end - memory.len;
    if (new_len > self.chunks.?.size - start) return false;
    self.end = start + new_len;
    return true;
}

fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    return if (resize(context, memory, alignment, new_len, ret_addr)) memory.ptr else null;
}

fn free(context: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
    _ = alignment;
    _ = ret_addr;
    const self: *Arena = @ptrCast(@alignCast(context));
    if (self.isLast(memory)) self.end -= memory.len;
}

fn freeChunk(self: *Arena, chunk: *Chunk) void {
    const memory: []align(16) u8 = @alignCast(chunk.bytes()[0..chunk.size]);
    self.child.free(memory);
}

test "[unit] - [reader arena]: allocates aligned, grows the last allocation in place, and reuses a chunk after reset" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.alloc(u8, 3);
    const words = try a.alloc(u64, 5);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), @alignOf(u64)));
    @memset(bytes, 1);
    @memset(words, 2);
    // A list growing at the end of the arena keeps its address while the chunk has room.
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(a, "abc");
    const first = list.items.ptr;
    try list.appendSlice(a, "defgh");
    try std.testing.expectEqual(first, list.items.ptr);
    // Large requests take their own chunk; earlier allocations stay intact.
    const big = try a.alloc(u8, 100_000);
    @memset(big, 3);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 1 }, bytes);
    try std.testing.expectEqual(@as(u64, 2), words[4]);
    try std.testing.expectEqualStrings("abcdefgh", list.items);
    const newest = arena.chunks.?;
    arena.reset(1 << 20);
    try std.testing.expectEqual(newest, arena.chunks.?);
    try std.testing.expectEqual(@as(?*Chunk, null), newest.next);
    _ = try a.alloc(u8, 10);
    try std.testing.expectEqual(newest, arena.chunks.?);
    // A chunk past the limit is released.
    arena.reset(1000);
    try std.testing.expectEqual(@as(?*Chunk, null), arena.chunks);
}

test "[unit] - [reader arena]: frees and shrinks only the last allocation, refuses growing others, and honors large alignments" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try a.alloc(u8, 32);
    const last = try a.alloc(u8, 32);
    // Growing an allocation that is not the last would overwrite the next one.
    try std.testing.expect(!a.resize(first, 64));
    // Shrinking the last gives its tail back: the next allocation starts where it now ends.
    try std.testing.expect(a.resize(last, 8));
    const after_shrink = try a.alloc(u8, 8);
    try std.testing.expectEqual(@intFromPtr(last.ptr) + 8, @intFromPtr(after_shrink.ptr));
    // Freeing the last allocation lets the next one reuse its bytes.
    a.free(after_shrink);
    const reused = try a.alloc(u8, 8);
    try std.testing.expectEqual(after_shrink.ptr, reused.ptr);
    // Alignments above the chunks' own 16 bytes, in the current chunk and in a new one.
    const page = try a.alignedAlloc(u8, .fromByteUnits(4096), 100);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(page.ptr), 4096));
    const large = try a.alignedAlloc(u8, .fromByteUnits(4096), 200_000);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(large.ptr), 4096));
    @memset(large, 7);
    @memset(page, 6);
    try std.testing.expectEqual(@as(u8, 7), large[large.len - 1]);
}

test "[failure] - [reader arena]: releases every chunk after each failed allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var arena = Arena.init(child);
            defer arena.deinit();
            const a = arena.allocator();
            for (0..20) |round| _ = try a.alloc(u8, 1000 * (round + 1));
            arena.reset(4096);
            _ = try a.alloc(u32, 50_000);
        }
    }.run, .{});
}

// A child allocator that extends any allocation in place (within a large backing buffer) and
// counts how often it is asked to.
const Extending = struct {
    buffer: []align(16) u8,
    used: usize = 0,
    resizes: usize = 0,

    fn allocator(self: *Extending) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = std.mem.Allocator.noRemap, .free = freeFn } };
    }

    fn allocFn(context: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const self: *Extending = @ptrCast(@alignCast(context));
        const start = alignment.forward(self.used);
        if (start + len > self.buffer.len) return null;
        self.used = start + len;
        return self.buffer.ptr + start;
    }

    fn resizeFn(context: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        const self: *Extending = @ptrCast(@alignCast(context));
        self.resizes += 1;
        const start = @intFromPtr(memory.ptr) - @intFromPtr(self.buffer.ptr);
        if (start + new_len > self.buffer.len) return false;
        self.used = start + new_len;
        return true;
    }

    fn freeFn(_: *anyopaque, _: []u8, _: Alignment, _: usize) void {}
};

test "[property] - [reader arena]: extending a chunk in place grows it geometrically" {
    const backing = try std.testing.allocator.alignedAlloc(u8, .@"16", 64 << 20);
    defer std.testing.allocator.free(backing);
    var child: Extending = .{ .buffer = backing };
    var arena = Arena.init(child.allocator());
    const a = arena.allocator();
    // 100,000 small allocations, 4 MB in all: one chunk extended a few dozen times.
    for (0..100_000) |_| _ = try a.alloc(u8, 40);
    try std.testing.expect(child.resizes < 40);
    try std.testing.expectEqual(@as(?*Chunk, null), arena.chunks.?.next);
}

test "[failure] - [reader arena]: a request too large to size a chunk for fails instead of wrapping" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try a.alloc(u8, 10);
    try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(12_500_000_000_000_000_000, .@"16", @returnAddress()));
    try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(std.math.maxInt(usize) - 8, .@"16", @returnAddress()));
    // Around the largest request the bound admits: the header, the alignment, and the 16 bytes
    // the new chunk adds bring the request to the bound itself.
    const bound = std.math.maxInt(usize) / 3 * 2 - 48;
    for (bound - 4..bound + 5) |len| try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(len, .@"16", @returnAddress()));
    // The arena still works.
    try std.testing.expectEqual(@as(usize, 5), (try a.alloc(u8, 5)).len);
}
