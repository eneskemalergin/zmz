//! Hash tables for IDs that come from a file, with every search bounded. A file chooses its IDs, so
//! it could choose ones that share slots, where each added ID would walk past all the others. Here
//! a key lies within `MAX_STEPS` slots of the place its hash names, and one that finds no room
//! there is refused. IDs that nobody chose stay far inside the bound.
//!
//! `PositionTable` holds positions and leaves the keys to its caller; `TextTable` keeps the texts
//! too, borrowed. Nothing is ever removed. After `OutOfMemory` a table is as it was; after
//! `LimitExceeded` it can only be cleared or freed. Internal.

const std = @import("std");

pub const MAX_STEPS = 2048;
const MAX_EQUAL = 32;

pub fn hashOf(text: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0, text));
}

pub const PositionTable = struct {
    slots: []u64 = &.{},
    len: usize = 0,
    count: usize = 0,

    const EMPTY = std.math.maxInt(u64);

    pub const Found = union(enum) { position: u32, room: usize, crowded };

    pub fn deinit(self: *PositionTable, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        self.* = undefined;
    }

    pub inline fn reserve(self: *PositionTable, allocator: std.mem.Allocator) error{ OutOfMemory, LimitExceeded }!void {
        if (self.count >= self.len / 5 * 4) try self.grow(allocator, self.count + self.count / 2 + 1);
    }

    pub fn expect(self: *PositionTable, allocator: std.mem.Allocator, keys: usize) error{ OutOfMemory, LimitExceeded }!void {
        if (keys > self.len / 5 * 4) try self.grow(allocator, keys);
    }

    noinline fn grow(self: *PositionTable, allocator: std.mem.Allocator, keys: usize) error{ OutOfMemory, LimitExceeded }!void {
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
        try self.settle(start, len, aside);
    }

    pub fn trim(self: *PositionTable, allocator: std.mem.Allocator) error{LimitExceeded}!void {
        const len = lengthFor(self.count);
        const old = self.len;
        if (len >= old - old / 8) return;
        const aside = allocator.alloc(u64, self.wrapped()) catch return;
        defer allocator.free(aside);
        self.len = len;
        try self.settle(0, old, aside);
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

    pub fn search(self: *const PositionTable, hash: u32, context: anytype) Found {
        if (self.len == 0) return .crowded;
        var at = self.home(hash);
        var equal: usize = 0;
        for (0..MAX_STEPS) |_| {
            const slot = self.slots[at];
            if (slot == EMPTY) return .{ .room = at };
            if (slot >> 32 == hash) {
                const position: u32 = @truncate(slot);
                if (context.eql(position)) return .{ .position = position };
                equal += 1;
                if (equal == MAX_EQUAL) return .crowded;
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

    fn settle(self: *PositionTable, start: usize, end: usize, aside: []u64) error{LimitExceeded}!void {
        var waiting: usize = 0;
        for (start..end) |at| {
            const slot = self.slots[at];
            if (slot == EMPTY) continue;
            self.slots[at] = EMPTY;
            if (self.home(@intCast(slot >> 32)) > at) {
                aside[waiting] = slot;
                waiting += 1;
            } else try self.place(slot);
        }
        for (aside[0..waiting]) |slot| try self.place(slot);
    }

    fn place(self: *PositionTable, slot: u64) error{LimitExceeded}!void {
        var at = self.home(@intCast(slot >> 32));
        for (0..MAX_STEPS) |_| {
            if (self.slots[at] == EMPTY) {
                self.slots[at] = slot;
                return;
            }
            at = self.after(at);
        }
        return error.LimitExceeded;
    }
};

pub const TextTable = struct {
    texts: std.ArrayList([]const u8) = .empty,
    table: PositionTable = .{},

    pub const Added = struct { position: u32, added: bool };

    const Context = struct {
        texts: []const []const u8,
        text: []const u8,

        pub fn eql(self: Context, position: u32) bool {
            return std.mem.eql(u8, self.texts[position], self.text);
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
        return switch (self.table.search(hashOf(text), Context{ .texts = self.texts.items, .text = text })) {
            .position => |position| position,
            else => null,
        };
    }

    pub fn expect(self: *TextTable, allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!void {
        std.debug.assert(self.table.count == 0);
        self.table.expect(allocator, count) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LimitExceeded => unreachable,
        };
        try self.texts.ensureTotalCapacityPrecise(allocator, count);
    }

    pub fn add(self: *TextTable, allocator: std.mem.Allocator, text: []const u8) error{ OutOfMemory, LimitExceeded }!Added {
        try self.table.reserve(allocator);
        try self.texts.ensureUnusedCapacity(allocator, 1);
        const hash = hashOf(text);
        switch (self.table.search(hash, Context{ .texts = self.texts.items, .text = text })) {
            .position => |position| return .{ .position = position, .added = false },
            .crowded => return error.LimitExceeded,
            .room => |room| {
                if (self.texts.items.len >= std.math.maxInt(u32)) return error.LimitExceeded;
                const position: u32 = @intCast(self.texts.items.len);
                self.table.take(room, hash, position);
                self.texts.appendAssumeCapacity(text);
                return .{ .position = position, .added = true };
            },
        }
    }
};

// --- Tests ---

test "[property] - [text table]: finds what was added and nothing else, and refuses IDs chosen to share slots" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |chosen| {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var table: TextTable = .{};
        defer table.deinit(allocator);
        var number: usize = 0;
        const refused: ?anyerror = while (table.texts.items.len < 3 * MAX_STEPS) : (number += 1) {
            const text = try std.fmt.allocPrint(arena.allocator(), "scan={d}", .{number});
            if (chosen and hashOf(text) >> 22 != 0) continue;
            const found = table.add(allocator, text) catch |err| break err;
            try std.testing.expect(found.added);
        } else null;
        try std.testing.expectEqual(@as(?anyerror, if (chosen) error.LimitExceeded else null), refused);
        for (table.texts.items, 0..) |text, position| {
            try std.testing.expectEqual(@as(?u32, @intCast(position)), table.find(text));
            try std.testing.expect(!(try table.add(allocator, text)).added);
        }
        try std.testing.expectEqual(null, table.find("scan"));
    }
}

const Numbered = struct {
    wanted: u32,

    pub fn eql(self: Numbered, position: u32) bool {
        return position == self.wanted;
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
                try table.reserve(allocator);
                if (table.len != before) try expectEveryKey(&table, hashes[0..position]);
                const room = table.search(hash.*, Numbered{ .wanted = @intCast(position) }).room;
                table.take(room, hash.*, @intCast(position));
                if (position % 211 == 210) {
                    try table.trim(allocator);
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

test "[failure] - [text table]: a table that cannot be made shorter keeps its keys, and one that would crowd them is refused" {
    var random = std.Random.DefaultPrng.init(7);
    var hashes: [3000]u32 = undefined;
    for ([_]enum { no_room_aside, no_shorter_table, crowded }{ .no_room_aside, .no_shorter_table, .crowded }) |case| {
        var limited = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        const allocator = limited.allocator();
        var table: PositionTable = .{};
        defer table.deinit(allocator);
        try table.expect(allocator, 8 * hashes.len);
        const long = table.len;
        const slot: u32 = @intCast(0xffff_ffff / long);
        for (&hashes, 0..) |*hash, position| {
            hash.* = if (case == .crowded)
                random.random().uintLessThan(u32, 4000 * slot)
            else if (position % 4 == 0)
                0xffff_ffff - random.random().uintLessThan(u32, 200 * slot)
            else
                random.random().int(u32);
            table.take(table.search(hash.*, Numbered{ .wanted = @intCast(position) }).room, hash.*, @intCast(position));
        }
        if (case == .crowded) {
            try std.testing.expectError(error.LimitExceeded, table.trim(allocator));
            continue;
        }
        limited.fail_index = limited.alloc_index + @intFromEnum(case);
        try table.trim(allocator);
        try std.testing.expect(limited.has_induced_failure);
        try std.testing.expectEqual(if (case == .no_room_aside) long else PositionTable.lengthFor(hashes.len), table.len);
        try std.testing.expectEqual(long, table.slots.len);
        try expectEveryKey(&table, &hashes);
        limited.fail_index = std.math.maxInt(usize);
        try table.expect(allocator, table.count + long);
        try expectEveryKey(&table, &hashes);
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
