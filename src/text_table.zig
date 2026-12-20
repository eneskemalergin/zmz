//! Hash tables for IDs that come from a file, with every search bounded. A file chooses its IDs,
//! so it can choose ones a table keeps in the same few slots, where each added ID would walk past
//! all the others. Here every key lies within `MAX_STEPS` slots of the place its hash names: a
//! search ends there whether or not it has found the key, and a key that finds no room there is
//! refused. IDs that nobody chose stay far inside the bound, however many there are: at four
//! slots in five used, a run of full slots that long has a chance below 1e-20.
//!
//! `PositionTable` holds 32-bit positions and leaves the keys to its caller; `TextTable` keeps
//! the texts too. Nothing is ever removed. The module is internal.

const std = @import("std");

// Slots one search looks at.
pub const MAX_STEPS = 2048;
// Keys that may share one 32-bit hash. Comparing keys costs more than passing a slot.
const MAX_EQUAL = 32;

pub fn hashOf(text: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0, text));
}

pub const PositionTable = struct {
    // A key's hash above its position, or EMPTY. Only the first `len` are in use; more are held
    // only when an allocator does not take back what `trim` frees.
    slots: []u64 = &.{},
    len: usize = 0,
    count: usize = 0,

    const EMPTY = std.math.maxInt(u64);

    pub const Found = union(enum) { position: u32, room: usize, crowded };

    pub fn deinit(self: *PositionTable, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        self.* = undefined;
    }

    // Makes room for one more key, and for half as many again when there is none. OutOfMemory
    // leaves the table as it was; after LimitExceeded, for keys that crowd the longer one, it can
    // only be cleared or freed.
    pub inline fn reserve(self: *PositionTable, allocator: std.mem.Allocator) error{ OutOfMemory, LimitExceeded }!void {
        if (self.count >= self.len / 5 * 4) try self.grow(allocator, self.count + self.count / 2 + 1);
    }

    // Makes room for `keys` keys in all, when the caller can tell about how many are coming. The
    // failures are as in `reserve`.
    pub fn expect(self: *PositionTable, allocator: std.mem.Allocator, keys: usize) error{ OutOfMemory, LimitExceeded }!void {
        if (keys > self.len / 5 * 4) try self.grow(allocator, keys);
    }

    // Moves the keys to a longer table, for `keys` keys, within one buffer: it is never held twice
    // where the allocator can grow it. Out of line, since `reserve` is on the path of every key and
    // growing is rare.
    noinline fn grow(self: *PositionTable, allocator: std.mem.Allocator, keys: usize) error{ OutOfMemory, LimitExceeded }!void {
        const len = lengthFor(keys);
        const aside = try allocator.alloc(u64, self.wrapped());
        defer allocator.free(aside);
        // The old slots go to the end of the new ones, whose keys then move toward the start.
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

    // Gives back the slots past those the keys need, when they are more than one in eight: moving
    // every key costs as much for a few. LimitExceeded is as in `reserve`; a table that cannot be
    // made shorter for want of memory stays as it is.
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

    // The position of the key `context.eql` accepts, the slot it can take, or `crowded` when it is
    // absent and has no room.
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

    // Takes the slot a search gave, with nothing added since.
    pub fn take(self: *PositionTable, room: usize, hash: u32, position: u32) void {
        std.debug.assert(self.slots[room] == EMPTY and position != std.math.maxInt(u32));
        self.slots[room] = @as(u64, hash) << 32 | position;
        self.count += 1;
    }

    // The slots that hold `keys` keys with one in five free.
    fn lengthFor(keys: usize) usize {
        return keys / 4 * 5 + 10;
    }

    fn home(self: *const PositionTable, hash: u32) usize {
        return @intCast(@as(u128, hash) * self.len >> 32);
    }

    fn after(self: *const PositionTable, at: usize) usize {
        return if (at + 1 == self.len) 0 else at + 1;
    }

    // How many keys went past the last slot to the first ones. They lie before the first free
    // slot, since a search reached each through full ones.
    fn wrapped(self: *const PositionTable) usize {
        var found: usize = 0;
        for (self.slots[0..self.len], 0..) |slot, at| {
            if (slot == EMPTY) break;
            found += @intFromBool(self.home(@intCast(slot >> 32)) > at);
        }
        return found;
    }

    // Moves the keys in the slots from `start` to `end`, placed for another length, to their
    // places for this one: a longer table reads them from its last slots, a shorter one from its
    // first. Homes keep the order of the hashes at every length, so either way a key is read at its
    // new home or after it, and finds a free slot among those already read, at the latest the one
    // it leaves. Only keys that had wrapped may come before their homes; they wait in `aside`.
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

// Distinct texts, borrowed from the caller, each at the position it was added at.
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

    // Makes room for `count` texts in an empty table, when the caller can tell about how many are
    // coming.
    pub fn expect(self: *TextTable, allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!void {
        std.debug.assert(self.table.count == 0);
        self.table.expect(allocator, count) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // There are no keys to crowd the slots.
            error.LimitExceeded => unreachable,
        };
        try self.texts.ensureTotalCapacityPrecise(allocator, count);
    }

    // Adds a text unless it is there; `added` says which.
    pub fn add(self: *TextTable, allocator: std.mem.Allocator, text: []const u8) error{ OutOfMemory, LimitExceeded }!Added {
        try self.table.reserve(allocator);
        try self.texts.ensureUnusedCapacity(allocator, 1);
        const hash = hashOf(text);
        switch (self.table.search(hash, Context{ .texts = self.texts.items, .text = text })) {
            .position => |position| return .{ .position = position, .added = false },
            .crowded => return error.LimitExceeded,
            .room => |room| {
                const position = std.math.cast(u32, self.texts.items.len) orelse return error.LimitExceeded;
                if (position == std.math.maxInt(u32)) return error.LimitExceeded;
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
            // The first slots of a table of any size.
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

// Keys told apart by their positions, whatever their hashes.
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
    // An allocator that may move or extend a block, and one that refuses to.
    var refusing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    for ([_]std.mem.Allocator{ std.testing.allocator, std.heap.page_allocator, refusing.allocator() }) |allocator| {
        // Anywhere, in the last slots, which wraps keys to the first ones, in the first, and in both.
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
                // Trimmed now and then, so keys are also added to a table just made shorter.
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
        // The keys of the crowded case have room in 4,000 of the long table's slots, which are 500
        // of the shorter one's. In the others one key in four is in the last slots, so some wrap to
        // the first.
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
