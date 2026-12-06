//! A single-threaded bump arena for the reader's record and header storage. Zig 0.16's
//! `std.heap.ArenaAllocator` is safe across threads and pays an atomic read-modify-write on every
//! allocation; the reader allocates every node, parameter, and attribute of a record from one
//! arena on one thread, so it uses this one instead.
//!
//! Memory comes from the child allocator in chunks; each allocation bumps the newest chunk. When
//! it is full, the child allocator extends it in place if it can, and otherwise a new chunk is
//! taken, half again the larger of the previous chunk and the request. The last allocation can
//! grow or shrink in place, past the chunk's end too when the child extends the chunk, and
//! freeing it gives its bytes back. A chunk that holds one allocation also moves with it when the
//! child can remap the chunk, as allocators of whole pages do without copying. So a list growing
//! at the end of the arena is copied at most until it has a chunk of its own, and a long one,
//! such as an array's retained text, leaves no outgrown copies behind.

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
        if (self.extend(chunk, fits)) {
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

// Extends the newest chunk in place to hold `fits` bytes, where the child allocator can. The
// growth is geometric, so a run of small requests past the end asks the child once, not once each.
fn extend(self: *Arena, chunk: *Chunk, fits: usize) bool {
    const grown = @max(fits, chunk.size +| chunk.size / 2);
    const memory: []align(16) u8 = @alignCast(chunk.bytes()[0..chunk.size]);
    if (!self.child.resize(memory, grown)) return false;
    chunk.size = grown;
    return true;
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
    const chunk = self.chunks.?;
    const start = self.end - memory.len;
    if (new_len > chunk.size - start) {
        @branchHint(.unlikely);
        // Past the chunk's end, the chunk grows with its last allocation where the child can
        // extend it; a refusal makes the caller allocate anew and copy.
        const fits = std.math.add(usize, start, new_len) catch return false;
        if (!self.extend(chunk, fits)) return false;
    }
    self.end = start + new_len;
    return true;
}

fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    _ = ret_addr;
    const self: *Arena = @ptrCast(@alignCast(context));
    if (!self.isLast(memory)) return if (new_len <= memory.len) memory.ptr else null;
    const chunk = self.chunks.?;
    const start = self.end - memory.len;
    if (new_len > chunk.size - start) {
        @branchHint(.unlikely);
        // As in resize, and where the child cannot extend the chunk, the chunk may move.
        const fits = std.math.add(usize, start, new_len) catch return null;
        if (!self.extend(chunk, fits)) return self.move(chunk, start, fits, alignment);
    }
    self.end = start + new_len;
    return memory.ptr;
}

// Moves the newest chunk, grown to hold `fits` bytes, when the allocation at `start` is its only
// one: nothing else points into the chunk then. The offset HEADER keeps an alignment of at most
// the chunks' own 16 bytes wherever the chunk lands. Returns the allocation's new address, or
// null when the chunk has to stay or the child cannot remap it.
fn move(self: *Arena, chunk: *Chunk, start: usize, fits: usize, alignment: Alignment) ?[*]u8 {
    @branchHint(.cold);
    if (start != HEADER or alignment.toByteUnits() > 16) return null;
    const grown = @max(fits, chunk.size +| chunk.size / 2);
    const memory: []align(16) u8 = @alignCast(chunk.bytes()[0..chunk.size]);
    const moved: *Chunk = @ptrCast((self.child.remap(memory, grown) orelse return null).ptr);
    moved.size = grown;
    self.chunks = moved;
    self.end = fits;
    return moved.bytes() + start;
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

// A child allocator over a large backing buffer that counts what it is asked. It extends any
// allocation in place; or, when it `moves`, it refuses that and remaps an allocation to a new
// place, overwriting the old one so a pointer left behind reads other bytes; or it is `fixed` and
// does neither.
const Extending = struct {
    buffer: []align(16) u8,
    mode: enum { extends, moves, fixed } = .extends,
    used: usize = 0,
    resizes: usize = 0,
    moved: usize = 0,

    fn allocator(self: *Extending) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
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
        if (self.mode != .extends) return false;
        const start = @intFromPtr(memory.ptr) - @intFromPtr(self.buffer.ptr);
        if (start + new_len > self.buffer.len) return false;
        self.used = start + new_len;
        return true;
    }

    fn remapFn(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Extending = @ptrCast(@alignCast(context));
        switch (self.mode) {
            .extends => return if (resizeFn(context, memory, alignment, new_len, ret_addr)) memory.ptr else null,
            .fixed => return null,
            .moves => {},
        }
        const place = allocFn(context, new_len, alignment, ret_addr) orelse return null;
        const kept = @min(memory.len, new_len);
        @memcpy(place[0..kept], memory[0..kept]);
        @memset(memory, 0xaa);
        self.moved += 1;
        return place;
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

test "[property] - [reader arena]: a list that outgrows its chunk grows in place or moves with a chunk of its own, and is copied only when the child can do neither" {
    const backing = try std.testing.allocator.alignedAlloc(u8, .@"16", 64 << 20);
    defer std.testing.allocator.free(backing);
    const piece = [_]u8{'x'} ** (64 * 1024);
    for ([_]@FieldType(Extending, "mode"){ .extends, .moves, .fixed }) |mode| {
        var child: Extending = .{ .buffer = backing, .mode = mode };
        var arena = Arena.init(child.allocator());
        const a = arena.allocator();
        // What a record holds before its text: a few small allocations in the first chunk.
        const before = try a.alloc(u64, 100);
        @memset(before, 7);
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(a, "0123456789");
        const first = list.items.ptr;
        // 4 MiB in 64 KiB pieces, so the list passes the end of its chunk many times.
        for (0..64) |_| try list.appendSlice(a, &piece);
        try std.testing.expectEqualStrings("0123456789", list.items[0..10]);
        try std.testing.expectEqual(@as(usize, 10 + 64 * piece.len), list.items.len);
        try std.testing.expect(std.mem.allEqual(u8, list.items[10..], 'x'));
        try std.testing.expect(std.mem.allEqual(u64, before, 7));
        var chunks: usize = 0;
        var chunk = arena.chunks;
        while (chunk) |current| : (chunk = current.next) chunks += 1;
        switch (mode) {
            // The chunk grew with the list: the same address, and no copy left behind, so the
            // child holds little more than the list's capacity.
            .extends => {
                try std.testing.expectEqual(first, list.items.ptr);
                try std.testing.expectEqual(@as(usize, 1), chunks);
                try std.testing.expect(child.used < 2 * list.capacity);
            },
            // The list was copied once, out of the chunk it shared, into a chunk of its own, which
            // then moved with it: two chunks, however often it grew.
            .moves => {
                try std.testing.expectEqual(@as(usize, 2), chunks);
                try std.testing.expect(child.moved > 4);
            },
            // Each time the list outgrew a chunk it was copied to a new one.
            .fixed => try std.testing.expect(chunks > 4),
        }
    }
}

test "[property] - [reader arena]: a chunk moves only while it holds one allocation of ordinary alignment" {
    const backing = try std.testing.allocator.alignedAlloc(u8, .@"16", 64 << 20);
    defer std.testing.allocator.free(backing);
    var child: Extending = .{ .buffer = backing, .mode = .moves };
    var arena = Arena.init(child.allocator());
    const a = arena.allocator();
    // A list in a chunk of its own, then a second allocation behind it in the same chunk.
    var list: std.ArrayList(u8) = .empty;
    try list.ensureTotalCapacityPrecise(a, 100_000);
    list.appendNTimesAssumeCapacity('a', 100_000);
    const second = try a.alloc(u8, 8);
    @memset(second, 'b');
    try std.testing.expectEqual(@intFromPtr(list.items.ptr) + list.capacity, @intFromPtr(second.ptr));
    // Neither can take the chunk along now: the other one points into it.
    const moved = child.moved;
    try std.testing.expectEqual(@as(?[]u8, null), a.remap(second, 1 << 20));
    try list.appendNTimes(a, 'a', 1 << 20);
    try std.testing.expectEqual(moved, child.moved);
    try std.testing.expectEqualStrings("bbbbbbbb", second);
    try std.testing.expect(std.mem.allEqual(u8, list.items, 'a'));
    // An allocation alone in its chunk, right after the header, whose address must stay a
    // multiple of 4096, which a move would not keep. The child places the chunk for that.
    var placing: Extending = .{ .buffer = backing, .mode = .moves };
    const base = @intFromPtr(backing.ptr) + std.mem.alignForward(usize, child.used, 4096);
    placing.used = base + (2 * 4096 - HEADER - base % 4096) % 4096 - @intFromPtr(backing.ptr);
    var aligned = Arena.init(placing.allocator());
    const page = try aligned.allocator().alignedAlloc(u8, .fromByteUnits(4096), 100_000);
    try std.testing.expectEqual(@intFromPtr(aligned.chunks.?) + HEADER, @intFromPtr(page.ptr));
    try std.testing.expectEqual(@as(?[]align(4096) u8, null), aligned.allocator().remap(page, 4 << 20));
    try std.testing.expectEqual(@as(usize, 0), placing.moved);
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
