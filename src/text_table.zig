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
    // A key's hash above its position, or EMPTY.
    slots: []u64 = &.{},
    count: usize = 0,

    const EMPTY = std.math.maxInt(u64);

    pub const Found = union(enum) { position: u32, room: usize, crowded };

    pub fn deinit(self: *PositionTable, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        self.* = undefined;
    }

    // Makes room for `added` more keys; a failure leaves the table as it was.
    pub fn reserve(self: *PositionTable, allocator: std.mem.Allocator, added: usize) error{ OutOfMemory, LimitExceeded }!void {
        const needed = self.count + added;
        if (needed <= self.slots.len / 5 * 4) return;
        var grown: PositionTable = .{ .slots = try allocator.alloc(u64, @max(needed / 4 * 5 + 10, self.slots.len / 2 * 3)) };
        errdefer allocator.free(grown.slots);
        @memset(grown.slots, EMPTY);
        for (self.slots) |slot| if (slot != EMPTY) {
            const hash: u32 = @intCast(slot >> 32);
            var at = grown.home(hash);
            for (0..MAX_STEPS) |_| {
                if (grown.slots[at] == EMPTY) break;
                at = grown.after(at);
            } else return error.LimitExceeded;
            grown.slots[at] = slot;
        };
        grown.count = self.count;
        allocator.free(self.slots);
        self.* = grown;
    }

    // The position of the key `context.eql` accepts, the slot it can take, or `crowded` when it is
    // absent and has no room.
    pub fn search(self: *const PositionTable, hash: u32, context: anytype) Found {
        if (self.slots.len == 0) return .crowded;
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

    fn home(self: *const PositionTable, hash: u32) usize {
        return @intCast(@as(u128, hash) * self.slots.len >> 32);
    }

    fn after(self: *const PositionTable, at: usize) usize {
        return if (at + 1 == self.slots.len) 0 else at + 1;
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
        @memset(self.table.slots, PositionTable.EMPTY);
        self.table.count = 0;
    }

    pub fn find(self: *const TextTable, text: []const u8) ?u32 {
        return switch (self.table.search(hashOf(text), Context{ .texts = self.texts.items, .text = text })) {
            .position => |position| position,
            else => null,
        };
    }

    // Adds a text unless it is there; `added` says which.
    pub fn add(self: *TextTable, allocator: std.mem.Allocator, text: []const u8) error{ OutOfMemory, LimitExceeded }!Added {
        try self.table.reserve(allocator, 1);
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
