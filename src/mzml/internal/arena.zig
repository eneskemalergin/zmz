//! A single-threaded bump arena for records and headers: the reader's storage, owned copies, and
//! the builder's. `std.heap.ArenaAllocator` is safe across threads and pays an atomic operation for
//! each allocation; these take every node, parameter, and attribute from one arena on one thread.
//!
//! Memory comes from the child allocator in chunks. The last allocation can grow in place, and the
//! chunk with it where the child allows, so a list growing at the end of the arena leaves few
//! outgrown copies behind. `reset` ends every allocation and keeps the newest chunk up to a limit.

const std = @import("std");
const Alignment = std.mem.Alignment;

const Arena = @This();

child: std.mem.Allocator,
chunks: ?*Chunk = null,
end: usize = 0,

const Chunk = struct {
    next: ?*Chunk,
    size: usize,

    fn bytes(self: *Chunk) [*]u8 {
        return @ptrCast(self);
    }

    fn memory(self: *Chunk) []align(16) u8 {
        return @alignCast(self.bytes()[0..self.size]);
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
        self.child.free(current.memory());
    }
    self.* = undefined;
}

pub fn reset(self: *Arena, limit: usize) void {
    const newest = self.chunks orelse return;
    var chunk = newest.next;
    while (chunk) |current| {
        chunk = current.next;
        self.child.free(current.memory());
    }
    if (newest.size > limit) {
        self.child.free(newest.memory());
        self.chunks = null;
    } else {
        newest.next = null;
    }
    self.end = HEADER;
}

pub fn allocator(self: *Arena) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &vtable };
}

pub fn take(self: *Arena, comptime T: type, count: usize) error{OutOfMemory}![]T {
    comptime std.debug.assert(@alignOf(T) <= 16);
    if (count == 0) return &.{};
    const size = std.math.mul(usize, @sizeOf(T), count) catch return error.OutOfMemory;
    const bytes = place: {
        if (self.chunks) |chunk| {
            const start = std.mem.alignForward(usize, self.end, @alignOf(T));
            if (start <= chunk.size and size <= chunk.size - start) {
                self.end = start + size;
                break :place chunk.bytes() + start;
            }
        }
        break :place self.allocInNewChunk(size, .of(T)) orelse return error.OutOfMemory;
    };
    const result = @as([*]T, @ptrCast(@alignCast(bytes)))[0..count];
    @memset(result, undefined);
    return result;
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
    if (self.chunks) |chunk| {
        const base = @intFromPtr(chunk.bytes());
        const start = alignment.forward(base + self.end) - base;
        const fits = std.math.add(usize, start, len) catch return null;
        if (self.extend(chunk, fits)) {
            self.end = fits;
            return chunk.bytes() + start;
        }
    }
    const wanted = @max(previous, needed) +| 16;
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

fn extend(self: *Arena, chunk: *Chunk, fits: usize) bool {
    const grown = @max(fits, chunk.size +| chunk.size / 2);
    if (!self.child.resize(chunk.memory(), grown)) return false;
    chunk.size = grown;
    return true;
}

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
        const fits = std.math.add(usize, start, new_len) catch return null;
        if (!self.extend(chunk, fits)) return self.move(chunk, start, fits, alignment);
    }
    self.end = start + new_len;
    return memory.ptr;
}

fn move(self: *Arena, chunk: *Chunk, start: usize, fits: usize, alignment: Alignment) ?[*]u8 {
    @branchHint(.cold);
    if (start != HEADER or alignment.toByteUnits() > 16) return null;
    const grown = @max(fits, chunk.size +| chunk.size / 2);
    const moved: *Chunk = @ptrCast((self.child.remap(chunk.memory(), grown) orelse return null).ptr);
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

// --- Tests ---

test "[unit] - [reader arena]: allocates aligned, grows the last allocation in place, and reuses a chunk after reset" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.alloc(u8, 3);
    const words = try a.alloc(u64, 5);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), @alignOf(u64)));
    @memset(bytes, 1);
    @memset(words, 2);
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(a, "abc");
    const first = list.items.ptr;
    try list.appendSlice(a, "defgh");
    try std.testing.expectEqual(first, list.items.ptr);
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
    arena.reset(1000);
    try std.testing.expectEqual(@as(?*Chunk, null), arena.chunks);
}

test "[unit] - [reader arena]: frees and shrinks only the last allocation, refuses growing others, and honors large alignments" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try a.alloc(u8, 32);
    const last = try a.alloc(u8, 32);
    try std.testing.expect(!a.resize(first, 64));
    try std.testing.expect(a.resize(last, 8));
    const after_shrink = try a.alloc(u8, 8);
    try std.testing.expectEqual(@intFromPtr(last.ptr) + 8, @intFromPtr(after_shrink.ptr));
    a.free(after_shrink);
    const reused = try a.alloc(u8, 8);
    try std.testing.expectEqual(after_shrink.ptr, reused.ptr);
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
        if (start + memory.len != self.used or start + new_len > self.buffer.len) return false;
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
        const before = try a.alloc(u64, 100);
        @memset(before, 7);
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(a, "0123456789");
        const first = list.items.ptr;
        for (0..64) |_| try list.appendSlice(a, &piece);
        try std.testing.expectEqualStrings("0123456789", list.items[0..10]);
        try std.testing.expectEqual(@as(usize, 10 + 64 * piece.len), list.items.len);
        try std.testing.expect(std.mem.allEqual(u8, list.items[10..], 'x'));
        try std.testing.expect(std.mem.allEqual(u64, before, 7));
        var chunks: usize = 0;
        var chunk = arena.chunks;
        while (chunk) |current| : (chunk = current.next) chunks += 1;
        switch (mode) {
            .extends => {
                try std.testing.expectEqual(first, list.items.ptr);
                try std.testing.expectEqual(@as(usize, 1), chunks);
                try std.testing.expect(child.used < 2 * list.capacity);
            },
            .moves => {
                try std.testing.expectEqual(@as(usize, 2), chunks);
                try std.testing.expect(child.moved > 4);
            },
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
    var list: std.ArrayList(u8) = .empty;
    try list.ensureTotalCapacityPrecise(a, 100_000);
    list.appendNTimesAssumeCapacity('a', 100_000);
    const second = try a.alloc(u8, 8);
    @memset(second, 'b');
    try std.testing.expectEqual(@intFromPtr(list.items.ptr) + list.capacity, @intFromPtr(second.ptr));
    const moved = child.moved;
    try std.testing.expectEqual(@as(?[]u8, null), a.remap(second, 1 << 20));
    try list.appendNTimes(a, 'a', 1 << 20);
    try std.testing.expectEqual(moved, child.moved);
    try std.testing.expectEqualStrings("bbbbbbbb", second);
    try std.testing.expect(std.mem.allEqual(u8, list.items, 'a'));
    var placing: Extending = .{ .buffer = backing, .mode = .moves };
    const base = @intFromPtr(backing.ptr) + std.mem.alignForward(usize, child.used, 4096);
    placing.used = base + (2 * 4096 - HEADER - base % 4096) % 4096 - @intFromPtr(backing.ptr);
    var aligned = Arena.init(placing.allocator());
    const page = try aligned.allocator().alignedAlloc(u8, .fromByteUnits(4096), 100_000);
    try std.testing.expectEqual(@intFromPtr(aligned.chunks.?) + HEADER, @intFromPtr(page.ptr));
    try std.testing.expectEqual(@as(?[]align(4096) u8, null), aligned.allocator().remap(page, 4 << 20));
    try std.testing.expectEqual(@as(usize, 0), placing.moved);
}

const Held = struct { memory: []u8, alignment: Alignment, fill: u8 };

fn anyLength(random: std.Random) usize {
    return 1 + switch (random.uintLessThan(u8, 20)) {
        0...11 => random.uintLessThan(usize, 64),
        12...17 => random.uintLessThan(usize, 4096),
        18 => random.uintLessThan(usize, 64 * 1024),
        else => random.uintLessThan(usize, 512 * 1024),
    };
}

fn anyAlignment(random: std.Random) Alignment {
    return @enumFromInt(switch (random.uintLessThan(u8, 8)) {
        0...3 => random.uintAtMost(u4, 4),
        4...6 => 5 + random.uintLessThan(u4, 3),
        else => 12,
    });
}

fn expectPlaces(arena: *const Arena, held: []const Held) !void {
    var chunks: usize = 0;
    var chunk = arena.chunks;
    while (chunk) |current| : (chunk = current.next) {
        chunks += 1;
        try std.testing.expect(chunks <= 4096);
        try std.testing.expect(current.size >= HEADER);
    }
    if (arena.chunks) |newest| try std.testing.expect(arena.end >= HEADER and arena.end <= newest.size);
    for (held, 0..) |one, at| {
        const start = @intFromPtr(one.memory.ptr);
        try std.testing.expect(one.alignment.check(start));
        var inside = false;
        chunk = arena.chunks;
        while (chunk) |current| : (chunk = current.next) {
            const base = @intFromPtr(current.bytes());
            const used = if (current == arena.chunks.?) arena.end else current.size;
            if (start >= base + HEADER and start + one.memory.len <= base + used) inside = true;
        }
        try std.testing.expect(inside);
        for (held[at + 1 ..]) |other| {
            const other_start = @intFromPtr(other.memory.ptr);
            try std.testing.expect(start + one.memory.len <= other_start or other_start + other.memory.len <= start);
        }
    }
}

fn expectBytes(held: []const Held) !void {
    for (held) |one| try std.testing.expect(std.mem.allEqual(u8, one.memory, one.fill));
}

fn callsAgainstModel(backing: []align(16) u8, random: std.Random) !void {
    var bump: Extending = .{
        .buffer = backing,
        .mode = random.enumValue(@FieldType(Extending, "mode")),
        .used = 16 * random.uintLessThan(usize, 256),
    };
    var arena = Arena.init(if (random.uintLessThan(u8, 3) == 0) std.testing.allocator else bump.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var held: [48]Held = undefined;
    var count: usize = 0;
    var fill: u8 = 0;
    if (random.boolean()) {
        const alignment = anyAlignment(random);
        var len = anyLength(random);
        if (a.rawAlloc(len, alignment, @returnAddress())) |pointer| {
            fill = 1;
            @memset(pointer[0..len], fill);
            var memory = pointer[0..len];
            for (0..random.uintAtMost(usize, 6)) |_| {
                len = memory.len * 2 + random.uintLessThan(usize, memory.len);
                const grown = a.rawRemap(memory, alignment, len, @returnAddress()) orelse break;
                try std.testing.expect(std.mem.allEqual(u8, grown[0..memory.len], fill));
                @memset(grown[memory.len..len], fill);
                memory = grown[0..len];
            }
            held[0] = .{ .memory = memory, .alignment = alignment, .fill = fill };
            count = 1;
            try expectPlaces(&arena, held[0..count]);
        }
    }
    for (0..random.uintAtMost(usize, 160)) |step| {
        switch (random.uintLessThan(u8, 16)) {
            0...6 => if (count < held.len) {
                const alignment = anyAlignment(random);
                const len = anyLength(random);
                if (a.rawAlloc(len, alignment, @returnAddress())) |pointer| {
                    fill = if (fill == 0xa9) 0xab else fill +% 1;
                    held[count] = .{ .memory = pointer[0..len], .alignment = alignment, .fill = fill };
                    @memset(pointer[0..len], fill);
                    count += 1;
                }
            },
            7...11 => if (count != 0) {
                const one = &held[if (random.boolean()) count - 1 else random.uintLessThan(usize, count)];
                const old_len = one.memory.len;
                const new_len = if (random.boolean()) old_len * (1 + random.uintLessThan(usize, 4)) else anyLength(random);
                const pointer: ?[*]u8 = if (random.boolean())
                    (if (a.rawResize(one.memory, one.alignment, new_len, @returnAddress())) one.memory.ptr else null)
                else
                    a.rawRemap(one.memory, one.alignment, new_len, @returnAddress());
                if (pointer) |grown| {
                    one.memory = grown[0..new_len];
                    try std.testing.expect(std.mem.allEqual(u8, grown[0..@min(old_len, new_len)], one.fill));
                    if (new_len > old_len) @memset(grown[old_len..new_len], one.fill);
                }
            },
            12...14 => if (count != 0) {
                const at = random.uintLessThan(usize, count);
                try expectBytes(held[at..][0..1]);
                a.rawFree(held[at].memory, held[at].alignment, @returnAddress());
                count -= 1;
                held[at] = held[count];
            },
            else => {
                try expectBytes(held[0..count]);
                const limit = anyLength(random) * 4;
                arena.reset(limit);
                count = 0;
                if (arena.chunks) |kept| {
                    try std.testing.expectEqual(@as(?*Chunk, null), kept.next);
                    try std.testing.expect(kept.size <= limit);
                }
            },
        }
        try expectPlaces(&arena, held[0..count]);
        if (step % 8 == 7) try expectBytes(held[0..count]);
    }
    try expectBytes(held[0..count]);
}

test "[fuzz] - [reader arena]: any calls leave every allocation whole, aligned, and apart from the others" {
    const backing = try std.testing.allocator.alignedAlloc(u8, .@"16", 64 << 20);
    defer std.testing.allocator.free(backing);
    try std.testing.fuzz(backing, struct {
        fn run(buffer: []align(16) u8, smith: *std.testing.Smith) !void {
            var prng = std.Random.DefaultPrng.init(smith.value(u64));
            try callsAgainstModel(buffer, prng.random());
        }
    }.run, .{});
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    for (0..300) |_| try callsAgainstModel(backing, prng.random());
}

test "[failure] - [reader arena]: a request too large to size a chunk for fails instead of wrapping" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try a.alloc(u8, 10);
    try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(12_500_000_000_000_000_000, .@"16", @returnAddress()));
    try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(std.math.maxInt(usize) - 8, .@"16", @returnAddress()));
    const bound = std.math.maxInt(usize) / 3 * 2 - 48;
    for (bound - 4..bound + 5) |len| try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(len, .@"16", @returnAddress()));
    try std.testing.expectEqual(@as(usize, 5), (try a.alloc(u8, 5)).len);
}
