//! Hash tables for texts that come from a file, such as IDs. A file chooses its IDs, so it could
//! choose ones that share slots, where each added ID would walk past all the others. Here a key lies
//! within `REACH` slots of the place its hash names. When one finds no room there, the table places
//! every key again with a keyed hash, and the key comes from where the program's memory lies, which
//! a file cannot know. So no text is refused, and only the time depends on the key, never a result.
//! Texts that nobody chose never get that far.
//!
//! `PositionTable` holds positions and leaves the texts to its caller, who passes them as `texts`:
//! `len()`, and `at(position)`, which is null for a position the table does not hold. `TextTable`
//! keeps the texts too, borrowed. After `OutOfMemory` a table is as it was. Internal.

const std = @import("std");

const KeyedHash = std.crypto.auth.siphash.SipHash64(1, 3);

const REACH = 2048;
const MAX_EQUAL = 32;
const MAX_KEYS = 8;

pub const PositionTable = struct {
    slots: []u64 = &.{},
    len: usize = 0,
    count: usize = 0,
    keys: usize = 0,
    key: [KeyedHash.key_length]u8 = undefined,

    const EMPTY = std.math.maxInt(u64);

    pub const Found = union(enum) { position: u32, room: usize, crowded };

    pub fn deinit(self: *PositionTable, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        self.* = undefined;
    }

    pub fn hashOf(self: *const PositionTable, text: []const u8) u32 {
        return @truncate(if (self.keys == 0) std.hash.Wyhash.hash(0, text) else KeyedHash.toInt(text, &self.key));
    }

    pub inline fn reserve(self: *PositionTable, allocator: std.mem.Allocator, texts: anytype) error{OutOfMemory}!void {
        if (self.count >= self.len / 5 * 4) try self.grow(allocator, self.count + self.count / 2 + 1, texts);
    }

    pub fn expect(self: *PositionTable, allocator: std.mem.Allocator, keys: usize, texts: anytype) error{OutOfMemory}!void {
        if (keys > self.len / 5 * 4) try self.grow(allocator, keys, texts);
    }

    noinline fn grow(self: *PositionTable, allocator: std.mem.Allocator, keys: usize, texts: anytype) error{OutOfMemory}!void {
        const len = lengthFor(keys);
        const aside = try allocator.alloc(u64, self.wrapped());
        defer allocator.free(aside);
        const start = len - self.len;
        if (allocator.remap(self.slots, len)) |slots| {
            std.mem.copyBackwards(u64, slots[start..], slots[0..self.len]);
            self.slots = slots;
        } else {
            const slots = try allocator.alloc(u64, len);
            @memcpy(slots[start..], self.slots[0..self.len]);
            allocator.free(self.slots);
            self.slots = slots;
        }
        @memset(self.slots[0..start], EMPTY);
        self.len = len;
        if (!self.settle(start, len, aside)) self.rehash(texts);
    }

    pub fn trim(self: *PositionTable, allocator: std.mem.Allocator, texts: anytype) void {
        const len = lengthFor(self.count);
        const old = self.len;
        if (len >= old - old / 8) return;
        const aside = allocator.alloc(u64, self.wrapped()) catch return;
        defer allocator.free(aside);
        self.len = len;
        if (!self.settle(0, old, aside)) self.rehash(texts);
        if (allocator.remap(self.slots, len)) |slots| {
            self.slots = slots;
        } else if (allocator.dupe(u64, self.slots[0..len])) |slots| {
            allocator.free(self.slots);
            self.slots = slots;
        } else |_| {}
    }

    pub fn clear(self: *PositionTable) void {
        @memset(self.slots[0..self.len], EMPTY);
        self.count = 0;
    }

    pub noinline fn rehash(self: *PositionTable, texts: anytype) void {
        self.takeKey();
        self.refill(texts);
    }

    pub fn refill(self: *PositionTable, texts: anytype) void {
        const positions = texts.len();
        while (true) : (self.takeKey()) {
            @memset(self.slots[0..self.len], EMPTY);
            var placed: usize = 0;
            for (0..positions) |position| {
                const text = texts.at(position) orelse continue;
                if (!self.place(@as(u64, self.hashOf(text)) << 32 | position)) break;
                placed += 1;
            } else {
                self.count = placed;
                return;
            }
        }
    }

    pub fn search(self: *const PositionTable, hash: u32, context: anytype) Found {
        if (self.len == 0) return .crowded;
        var at = self.home(hash);
        var equal: usize = 0;
        for (0..self.reach()) |_| {
            const slot = self.slots[at];
            if (slot == EMPTY) return .{ .room = at };
            if (slot >> 32 == hash) {
                const position: u32 = @truncate(slot);
                if (context.eql(position)) return .{ .position = position };
                equal += 1;
                if (equal == MAX_EQUAL and self.keys < MAX_KEYS) return .crowded;
            }
            at = self.after(at);
        }
        return .crowded;
    }

    pub fn take(self: *PositionTable, room: usize, hash: u32, position: u32) void {
        std.debug.assert(self.slots[room] == EMPTY and position != std.math.maxInt(u32));
        self.slots[room] = @as(u64, hash) << 32 | position;
        self.count += 1;
    }

    pub fn insert(self: *PositionTable, text: []const u8, position: u32, context: anytype) ?u32 {
        while (true) {
            const hash = self.hashOf(text);
            switch (self.search(hash, context)) {
                .position => |held| return held,
                .crowded => self.rehash(context),
                .room => |room| {
                    self.take(room, hash, position);
                    return null;
                },
            }
        }
    }

    pub fn replace(self: *PositionTable, hash: u32, position: u32, by: u32) void {
        self.slots[self.slotOf(hash, position)] = @as(u64, hash) << 32 | by;
    }

    pub fn remove(self: *PositionTable, hash: u32, position: u32) void {
        var hole = self.slotOf(hash, position);
        var at = hole;
        while (true) {
            at = self.after(at);
            const slot = self.slots[at];
            if (slot == EMPTY) break;
            if (self.distance(self.home(@intCast(slot >> 32)), at) < self.distance(hole, at)) continue;
            self.slots[hole] = slot;
            hole = at;
        }
        self.slots[hole] = EMPTY;
        self.count -= 1;
    }

    fn slotOf(self: *const PositionTable, hash: u32, position: u32) usize {
        var at = self.home(hash);
        while (self.slots[at] != @as(u64, hash) << 32 | position) at = self.after(at);
        return at;
    }

    fn distance(self: *const PositionTable, from: usize, to: usize) usize {
        return if (to >= from) to - from else to + self.len - from;
    }

    fn reach(self: *const PositionTable) usize {
        return if (self.keys < MAX_KEYS) REACH else std.math.maxInt(usize);
    }

    fn takeKey(self: *PositionTable) void {
        const here: [3]usize = .{ @intFromPtr(&self), @intFromPtr(self.slots.ptr), self.keys };
        for (std.mem.bytesAsSlice(u64, &self.key), 0..) |*half, i| half.* = std.hash.Wyhash.hash(i, std.mem.asBytes(&here));
        self.keys += 1;
    }

    fn lengthFor(keys: usize) usize {
        return keys / 4 * 5 + 10;
    }

    fn home(self: *const PositionTable, hash: u32) usize {
        return @intCast(@as(u128, hash) * self.len >> 32);
    }

    fn after(self: *const PositionTable, at: usize) usize {
        return if (at + 1 == self.len) 0 else at + 1;
    }

    fn wrapped(self: *const PositionTable) usize {
        var found: usize = 0;
        for (self.slots[0..self.len], 0..) |slot, at| {
            if (slot == EMPTY) break;
            found += @intFromBool(self.home(@intCast(slot >> 32)) > at);
        }
        return found;
    }

    fn settle(self: *PositionTable, start: usize, end: usize, aside: []u64) bool {
        var waiting: usize = 0;
        for (start..end) |at| {
            const slot = self.slots[at];
            if (slot == EMPTY) continue;
            self.slots[at] = EMPTY;
            if (self.home(@intCast(slot >> 32)) > at) {
                aside[waiting] = slot;
                waiting += 1;
            } else if (!self.place(slot)) return false;
        }
        for (aside[0..waiting]) |slot| if (!self.place(slot)) return false;
        return true;
    }

    fn place(self: *PositionTable, slot: u64) bool {
        var at = self.home(@intCast(slot >> 32));
        for (0..self.reach()) |_| {
            if (self.slots[at] == EMPTY) {
                self.slots[at] = slot;
                return true;
            }
            at = self.after(at);
        }
        return false;
    }
};

pub const TextTable = struct {
    texts: std.ArrayList([]const u8) = .empty,
    table: PositionTable = .{},

    pub const Added = struct { position: u32, added: bool };

    const Context = struct {
        texts: []const []const u8,
        text: []const u8 = "",

        pub fn eql(self: Context, position: u32) bool {
            return std.mem.eql(u8, self.texts[position], self.text);
        }

        pub fn len(self: Context) usize {
            return self.texts.len;
        }

        pub fn at(self: Context, position: usize) ?[]const u8 {
            return self.texts[position];
        }
    };

    pub fn deinit(self: *TextTable, allocator: std.mem.Allocator) void {
        self.texts.deinit(allocator);
        self.table.deinit(allocator);
        self.* = undefined;
    }

    pub fn clear(self: *TextTable) void {
        self.texts.clearRetainingCapacity();
        self.table.clear();
    }

    pub fn find(self: *const TextTable, text: []const u8) ?u32 {
        return switch (self.table.search(self.table.hashOf(text), Context{ .texts = self.texts.items, .text = text })) {
            .position => |position| position,
            else => null,
        };
    }

    pub fn expect(self: *TextTable, allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!void {
        try self.table.expect(allocator, count, Context{ .texts = self.texts.items });
        try self.texts.ensureTotalCapacityPrecise(allocator, count);
    }

    pub fn add(self: *TextTable, allocator: std.mem.Allocator, text: []const u8) error{ OutOfMemory, LimitExceeded }!Added {
        try self.texts.ensureUnusedCapacity(allocator, 1);
        const context: Context = .{ .texts = self.texts.items, .text = text };
        try self.table.reserve(allocator, context);
        if (self.texts.items.len == std.math.maxInt(u32)) return error.LimitExceeded;
        const position: u32 = @intCast(self.texts.items.len);
        if (self.table.insert(text, position, context)) |held| return .{ .position = held, .added = false };
        self.texts.appendAssumeCapacity(text);
        return .{ .position = position, .added = true };
    }
};

// --- Tests ---

test "[property] - [text table]: finds what was added and nothing else, also texts chosen to share slots under any hash" {
    const allocator = std.testing.allocator;
    for ([_]struct { keys: usize, chosen: bool }{
        .{ .keys = 0, .chosen = false },
        .{ .keys = 0, .chosen = true },
        .{ .keys = MAX_KEYS - 1, .chosen = true },
        .{ .keys = MAX_KEYS, .chosen = true },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var table: TextTable = .{ .table = .{ .keys = case.keys, .key = @splat(7) } };
        defer table.deinit(allocator);
        const first = table.table;
        var number: usize = 0;
        while (table.texts.items.len < 3 * REACH) : (number += 1) {
            const text = try std.fmt.allocPrint(arena.allocator(), "scan={d}", .{number});
            if (case.chosen and first.hashOf(text) >> 26 != 0) continue;
            try std.testing.expect((try table.add(allocator, text)).added);
        }
        try std.testing.expectEqual(if (case.chosen and case.keys < MAX_KEYS) case.keys + 1 else case.keys, table.table.keys);
        for (table.texts.items, 0..) |text, position| {
            try std.testing.expectEqual(@as(?u32, @intCast(position)), table.find(text));
            try std.testing.expect(!(try table.add(allocator, text)).added);
        }
        try std.testing.expectEqual(null, table.find("scan"));
    }
}

const Numbered = struct {
    wanted: u32 = 0,

    pub fn eql(self: Numbered, position: u32) bool {
        return position == self.wanted;
    }

    pub fn len(_: Numbered) usize {
        unreachable;
    }

    pub fn at(_: Numbered, _: usize) ?[]const u8 {
        unreachable;
    }
};

fn expectEveryKey(table: *const PositionTable, hashes: []const u32) !void {
    try std.testing.expectEqual(hashes.len, table.count);
    var full: usize = 0;
    for (table.slots[0..table.len]) |slot| full += @intFromBool(slot != PositionTable.EMPTY);
    try std.testing.expectEqual(hashes.len, full);
    for (hashes, 0..) |hash, position| {
        const found = table.search(hash, Numbered{ .wanted = @intCast(position) });
        try std.testing.expectEqual(PositionTable.Found{ .position = @intCast(position) }, found);
    }
}

test "[property] - [text table]: every key is found at every length, wherever the hashes crowd" {
    var random = std.Random.DefaultPrng.init(19);
    var refusing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    for ([_]std.mem.Allocator{ std.testing.allocator, std.heap.page_allocator, refusing.allocator() }) |allocator| {
        for ([_][2]u32{ .{ 0, std.math.maxInt(u32) }, .{ 0xff00_0000, 0xffff_ffff }, .{ 0, 0x00ff_ffff }, .{ 0xffff_0000, 0xffff_ffff } }, 0..) |range, shape| {
            var table: PositionTable = .{};
            defer table.deinit(allocator);
            var hashes: [1500]u32 = undefined;
            for (&hashes, 0..) |*hash, position| {
                hash.* = if (shape == 3 and position % 2 == 0) random.random().int(u16) else random.random().intRangeAtMost(u32, range[0], range[1]);
                const before = table.len;
                try table.reserve(allocator, Numbered{});
                if (table.len != before) try expectEveryKey(&table, hashes[0..position]);
                const room = table.search(hash.*, Numbered{ .wanted = @intCast(position) }).room;
                table.take(room, hash.*, @intCast(position));
                if (position % 211 == 210) {
                    table.trim(allocator, Numbered{});
                    try std.testing.expect(table.len - table.len / 8 <= PositionTable.lengthFor(table.count));
                    try std.testing.expectEqual(table.len, table.slots.len);
                    try expectEveryKey(&table, hashes[0 .. position + 1]);
                }
            }
            try expectEveryKey(&table, &hashes);
            table.clear();
            try expectEveryKey(&table, &.{});
        }
    }
}

test "[failure] - [text table]: a table that cannot be made shorter keeps its keys" {
    var random = std.Random.DefaultPrng.init(7);
    var hashes: [3000]u32 = undefined;
    for ([_]enum { no_room_aside, no_shorter_table }{ .no_room_aside, .no_shorter_table }) |case| {
        var limited = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        const allocator = limited.allocator();
        var table: PositionTable = .{};
        defer table.deinit(allocator);
        try table.expect(allocator, 8 * hashes.len, Numbered{});
        const long = table.len;
        const slot: u32 = @intCast(0xffff_ffff / long);
        for (&hashes, 0..) |*hash, position| {
            hash.* = if (position % 4 == 0)
                0xffff_ffff - random.random().uintLessThan(u32, 200 * slot)
            else
                random.random().int(u32);
            table.take(table.search(hash.*, Numbered{ .wanted = @intCast(position) }).room, hash.*, @intCast(position));
        }
        limited.fail_index = limited.alloc_index + @intFromEnum(case);
        table.trim(allocator, Numbered{});
        try std.testing.expect(limited.has_induced_failure);
        try std.testing.expectEqual(if (case == .no_room_aside) long else PositionTable.lengthFor(hashes.len), table.len);
        try std.testing.expectEqual(long, table.slots.len);
        try expectEveryKey(&table, &hashes);
        limited.fail_index = std.math.maxInt(usize);
        try table.expect(allocator, table.count + long, Numbered{});
        try expectEveryKey(&table, &hashes);
    }
}

test "[property] - [text table]: a table whose keys would crowd once it is shorter takes another hash" {
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var table: PositionTable = .{};
    defer table.deinit(allocator);
    const count = 3000;
    try table.expect(allocator, 8 * count, Numbered{});
    const slot: u32 = @intCast(0xffff_ffff / table.len);
    var texts: std.ArrayList([]const u8) = .empty;
    var number: usize = 0;
    while (texts.items.len < count) : (number += 1) {
        const text = try std.fmt.allocPrint(arena.allocator(), "scan={d}", .{number});
        const hash = table.hashOf(text);
        if (hash >= 4000 * slot) continue;
        table.take(table.search(hash, Numbered{ .wanted = count }).room, hash, @intCast(texts.items.len));
        try texts.append(arena.allocator(), text);
    }
    table.trim(allocator, TextTable.Context{ .texts = texts.items });
    try std.testing.expectEqual(1, table.keys);
    try std.testing.expectEqual(PositionTable.lengthFor(count), table.len);
    for (texts.items, 0..) |text, position| {
        const found = table.search(table.hashOf(text), TextTable.Context{ .texts = texts.items, .text = text });
        try std.testing.expectEqual(PositionTable.Found{ .position = @intCast(position) }, found);
    }
}

test "[property] - [text table]: keys can be removed and replaced wherever the hashes crowd" {
    const allocator = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(23);
    for ([_][2]u32{ .{ 0, std.math.maxInt(u32) }, .{ 0xff00_0000, 0xffff_ffff }, .{ 0, 0x00ff_ffff } }) |range| {
        var table: PositionTable = .{};
        defer table.deinit(allocator);
        var held: std.AutoArrayHashMapUnmanaged(u32, u32) = .empty;
        defer held.deinit(allocator);
        for (0..6000) |step| {
            const position: u32 = @intCast(step);
            if (held.count() > 300 or (held.count() != 0 and random.random().uintLessThan(u8, 5) < 2)) {
                const at = random.random().uintLessThan(usize, held.count());
                const key = held.keys()[at];
                if (random.random().boolean()) {
                    table.replace(held.values()[at], key, position);
                    try held.put(allocator, position, held.values()[at]);
                } else table.remove(held.values()[at], key);
                _ = held.swapRemove(key);
            } else {
                const hash = random.random().intRangeAtMost(u32, range[0], range[1]);
                try table.reserve(allocator, Numbered{});
                table.take(table.search(hash, Numbered{ .wanted = position }).room, hash, position);
                try held.put(allocator, position, hash);
            }
            try std.testing.expectEqual(held.count(), table.count);
        }
        var full: usize = 0;
        for (table.slots[0..table.len]) |slot| full += @intFromBool(slot != PositionTable.EMPTY);
        try std.testing.expectEqual(held.count(), full);
        for (held.keys(), held.values()) |position, hash|
            try std.testing.expectEqual(PositionTable.Found{ .position = position }, table.search(hash, Numbered{ .wanted = position }));
    }
}

test "[failure] - [text table]: leaves the table as it was when growing fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var table: TextTable = .{};
            defer table.deinit(allocator);
            for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m" }, 0..) |text, position| {
                const first: ?u32 = if (position == 0) null else 0;
                errdefer std.debug.assert(table.texts.items.len == position and table.find("a") == first);
                _ = try table.add(allocator, text);
            }
        }
    }.run, .{});
}
