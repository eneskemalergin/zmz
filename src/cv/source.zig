//! The parameters of a document as its elements hold them, in source order: declarations,
//! accessions, units, `cvParam`, `userParam`, and references to parameter groups. Every slice
//! borrows from its owner, text keeps its spelling, and an absent attribute is null, which an empty
//! one is not.
//!
//! `EffectiveIterator` yields a list's parameters with every group reference replaced by the
//! group's own. IDs match without the XML white space around them, and a failure is final.
//! `GroupRef.position` and `Group.lookup` are shortcuts that readers set and callers leave alone.
//!
//! Every reference to a group looks into all of it, so a large group has its accessions in order
//! once (`Group.init`), and a lookup costs about the same whatever a group holds. `ParamIterator`
//! visits the `cvParam`s that can carry one of the accessions it is made for: of a large group only
//! those, the first two of each, in the group's order.
//!
//! Internal: `XML_WHITESPACE`, `sameId`, `idKey`, `termNumber`, `referencedGroup`, `Group.init`,
//! and `ParamIterator`.

const std = @import("std");
const number = @import("../number.zig");

pub const XML_WHITESPACE = number.WHITESPACE;

pub const Attribute = struct {
    name: []const u8,
    namespace_uri: ?[]const u8 = null,
    value: []const u8,
};

pub const ParameterXml = struct {
    pub const Part = union(enum) { text: []const u8, xml: []const u8 };

    attributes: []const Attribute,
    content: []const Part = &.{},
};

pub const Accession = struct {
    raw: []const u8,

    pub fn curie(self: Accession) ?Curie {
        const colon = std.mem.indexOfScalar(u8, self.raw, ':') orelse return null;
        if (colon == 0 or colon + 1 == self.raw.len) return null;
        return .{ .prefix = self.raw[0..colon], .local = self.raw[colon + 1 ..] };
    }

    pub fn eql(self: Accession, other: Accession) bool {
        return std.mem.eql(u8, self.raw, other.raw);
    }
};

pub fn termNumber(comptime prefix: []const u8, accession: []const u8) ?u32 {
    if (accession.len != prefix.len + 8 or !std.mem.eql(u8, accession[0..prefix.len], prefix)) return null;
    var value = std.mem.readInt(u64, accession[prefix.len..][0..8], .little) ^ std.mem.readInt(u64, ":0000000", .little);
    if (((value +% 0x7676767676767676) | value) & 0x8080808080808080 != 0 or value & 0xff != 0) return null;
    value = (value *% (10 << 8 | 1) >> 8) & 0x00ff00ff00ff00ff;
    value = (value *% (100 << 16 | 1) >> 16) & 0x0000ffff0000ffff;
    return @intCast(value *% (10_000 << 32 | 1) >> 32);
}

pub const Curie = struct {
    prefix: []const u8,
    local: []const u8,

    pub fn numericLocal(self: Curie, comptime T: type) error{Overflow}!?T {
        if (@typeInfo(T) != .int or @typeInfo(T).int.signedness != .unsigned)
            @compileError("numericLocal requires an unsigned integer type");
        if (self.local.len == 0) return null;
        for (self.local) |byte| if (!std.ascii.isDigit(byte)) return null;
        return std.fmt.parseInt(T, self.local, 10) catch return error.Overflow;
    }
};

pub const Declaration = struct {
    id: ?[]const u8 = null,
    full_name: ?[]const u8 = null,
    uri: ?[]const u8 = null,
    version: ?[]const u8 = null,
};

pub const Unit = struct {
    cv_ref: ?[]const u8 = null,
    accession: ?Accession = null,
    name: ?[]const u8 = null,

    pub fn isAbsent(self: Unit) bool {
        return self.cv_ref == null and self.accession == null and self.name == null;
    }

    pub fn isComplete(self: Unit) bool {
        return self.cv_ref != null and self.accession != null and self.name != null;
    }
};

pub const Param = struct {
    cv_ref: ?[]const u8 = null,
    accession: ?Accession = null,
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    unit: Unit = .{},
    xml: ?*const ParameterXml = null,
};

pub const UserParam = struct {
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    value_type: ?[]const u8 = null,
    unit: Unit = .{},
    xml: ?*const ParameterXml = null,
};

pub const GroupRef = struct {
    ref: ?[]const u8 = null,
    xml: ?*const ParameterXml = null,
    position: ?usize = null,
};

pub const Entry = union(enum) {
    group_ref: GroupRef,
    cv: Param,
    user: UserParam,
};

pub const Group = struct {
    id: []const u8,
    entries: []const Entry,
    lookup: Lookup = .scan,

    pub const Lookup = union(enum) { scan, nested, order: []const u32 };

    pub fn init(allocator: std.mem.Allocator, id: []const u8, entries: []const Entry) std.mem.Allocator.Error!Group {
        var group: Group = .{ .id = id, .entries = entries };
        if (entries.len <= SCANNED_ENTRIES) return group;
        var count: usize = 0;
        for (entries) |*entry| switch (entry.*) {
            .cv => |*param| count += @intFromBool(param.accession != null),
            .user => {},
            .group_ref => {
                group.lookup = .nested;
                return group;
            },
        };
        const order = try allocator.alloc(u32, count);
        var next: usize = 0;
        for (entries, 0..) |*entry, position| if (entry.* == .cv and entry.cv.accession != null) {
            order[next] = @intCast(position);
            next += 1;
        };
        std.mem.sortUnstable(u32, order, entries, struct {
            fn less(all: []const Entry, a: u32, b: u32) bool {
                return switch (std.mem.order(u8, all[a].cv.accession.?.raw, all[b].cv.accession.?.raw)) {
                    .lt => true,
                    .gt => false,
                    .eq => a < b,
                };
            }
        }.less);
        group.lookup = .{ .order = order };
        return group;
    }

    fn having(self: *const Group, accession: []const u8) []const u32 {
        const Wanted = struct { entries: []const Entry, accession: []const u8 };
        const wanted: Wanted = .{ .entries = self.entries, .accession = accession };
        const range = std.sort.equalRange(u32, self.lookup.order, wanted, struct {
            fn compare(context: Wanted, position: u32) std.math.Order {
                return std.mem.order(u8, context.accession, context.entries[position].cv.accession.?.raw);
            }
        }.compare);
        return self.lookup.order[range[0]..range[1]];
    }
};

const SCANNED_ENTRIES = 64;

pub const ExpansionError = error{
    MissingGroup,
    DuplicateGroup,
    NestedGroup,
};

pub const EffectiveIterator = struct {
    entries: []const Entry,
    groups: []const Group,
    position: usize = 0,
    expanded: []const Entry = &.{},
    expanded_position: usize = 0,
    failed: ?ExpansionError = null,

    pub fn next(self: *EffectiveIterator) ExpansionError!?Entry {
        if (self.failed) |failure| return failure;
        return self.advance() catch |failure| {
            self.failed = failure;
            return failure;
        };
    }

    fn advance(self: *EffectiveIterator) ExpansionError!?Entry {
        while (self.expanded_position == self.expanded.len) {
            if (self.position == self.entries.len) return null;
            const entry = &self.entries[self.position];
            self.position += 1;
            if (entry.* != .group_ref) return entry.*;
            self.expanded = (try referencedGroup(&entry.group_ref, self.groups)).entries;
            self.expanded_position = 0;
        }
        const entry = &self.expanded[self.expanded_position];
        self.expanded_position += 1;
        return if (entry.* == .group_ref) error.NestedGroup else entry.*;
    }
};

pub fn ParamIterator(comptime wanted: []const []const u8) type {
    return struct {
        entries: []const Entry,
        groups: []const Group,
        position: usize = 0,
        members: []const Entry = &.{},
        scanned: usize = 0,
        to_scan: usize = 0,
        picks: [2 * wanted.len]u32 = undefined,
        picked: usize = 0,
        to_pick: usize = 0,

        const Self = @This();

        pub fn next(self: *Self) ExpansionError!?*const Param {
            while (true) {
                if (self.scanned != self.to_scan) {
                    const member = &self.members[self.scanned];
                    self.scanned += 1;
                    if (member.* == .group_ref) return error.NestedGroup;
                    if (member.* == .cv) return &member.cv;
                } else if (self.picked != self.to_pick) {
                    const member = &self.members[self.picks[self.picked]];
                    self.picked += 1;
                    return &member.cv;
                } else if (self.position != self.entries.len) {
                    const entry = &self.entries[self.position];
                    self.position += 1;
                    if (entry.* == .cv) return &entry.cv;
                    if (entry.* == .group_ref) try self.enter(try referencedGroup(&entry.group_ref, self.groups));
                } else return null;
            }
        }

        fn enter(self: *Self, group: *const Group) ExpansionError!void {
            self.members = group.entries;
            self.scanned = 0;
            self.to_scan = if (group.lookup == .scan) group.entries.len else 0;
            self.picked = 0;
            self.to_pick = 0;
            if (group.lookup == .nested) return error.NestedGroup;
            if (group.lookup != .order) return;
            for (wanted) |accession| {
                const found = group.having(accession);
                for (found[0..@min(found.len, 2)]) |position| {
                    self.picks[self.to_pick] = position;
                    self.to_pick += 1;
                }
            }
            std.mem.sortUnstable(u32, self.picks[0..self.to_pick], {}, std.sort.asc(u32));
        }
    };
}

pub fn referencedGroup(ref: *const GroupRef, groups: []const Group) ExpansionError!*const Group {
    const id = ref.ref orelse return error.MissingGroup;
    if (ref.position) |position| if (position < groups.len and sameId(id, groups[position].id)) return &groups[position];
    var found: ?*const Group = null;
    for (groups) |*group| {
        if (!sameId(id, group.id)) continue;
        if (found != null) return error.DuplicateGroup;
        found = group;
    }
    return found orelse error.MissingGroup;
}

pub const Match = union(enum) { missing, one: Param, repeated };

pub const ValueError = number.ValueError;
pub const parseBoolean = number.parseBoolean;
pub const parseInteger = number.parseInteger;
pub const parseFloat = number.parseFloat;

pub fn sameId(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, idKey(a), idKey(b));
}

pub fn idKey(id: []const u8) []const u8 {
    return std.mem.trim(u8, id, XML_WHITESPACE);
}

pub fn findOne(entries: []const Entry, groups: []const Group, accession: Accession) ExpansionError!Match {
    var found: Found = .{};
    for (entries) |*entry| switch (entry.*) {
        .cv => |*param| found.consider(param, accession),
        .user => {},
        .group_ref => |*ref| {
            const group = try referencedGroup(ref, groups);
            switch (group.lookup) {
                .nested => return error.NestedGroup,
                .scan => for (group.entries) |*member| switch (member.*) {
                    .cv => |*param| found.consider(param, accession),
                    .user => {},
                    .group_ref => return error.NestedGroup,
                },
                .order => {
                    const positions = group.having(accession.raw);
                    for (positions[0..@min(positions.len, 2)]) |position| found.add(&group.entries[position].cv);
                },
            }
        },
    };
    if (found.repeated) return .repeated;
    return if (found.param) |param| .{ .one = param.* } else .missing;
}

const Found = struct {
    param: ?*const Param = null,
    repeated: bool = false,

    inline fn consider(self: *Found, param: *const Param, accession: Accession) void {
        if (param.accession) |candidate| if (candidate.eql(accession)) self.add(param);
    }

    fn add(self: *Found, param: *const Param) void {
        self.repeated = self.param != null;
        self.param = param;
    }
};

// --- Tests ---

test "[property] - [CV accessions]: a term's number is read from exactly its prefix, a colon, and seven digits" {
    try std.testing.expectEqual(1000523, termNumber("MS", "MS:1000523"));
    try std.testing.expectEqual(1000102, termNumber("IMS", "IMS:1000102"));
    try std.testing.expectEqual(9999999, termNumber("MS", "MS:9999999"));
    try std.testing.expectEqual(0, termNumber("MS", "MS:0000000"));
    for ([_][]const u8{ "", "MS", "MS:", "MS:100052", "MS:10005230", "IMS:1000523", "S:1000523", " MS:1000523" }) |text|
        try std.testing.expectEqual(null, termNumber("MS", text));
    var text = "MS:1000523".*;
    for (&text, 0..) |*byte, i| {
        const original = byte.*;
        for (0..256) |value| {
            byte.* = @intCast(value);
            var expected: ?u32 = null;
            if (if (i < 3) value == original else std.ascii.isDigit(byte.*)) expected = try std.fmt.parseInt(u32, text[3..], 10);
            try std.testing.expectEqual(expected, termNumber("MS", &text));
        }
        byte.* = original;
    }
}

const WANTED = [_][]const u8{ "MS:3", "MS:1", "X" };

fn collectWanted(groups: []const Group, out: *std.ArrayList(*const Param)) ExpansionError!void {
    var params: ParamIterator(&WANTED) = .{ .entries = &.{.{ .group_ref = .{ .ref = "g" } }}, .groups = groups };
    var seen: [WANTED.len]usize = @splat(0);
    while (try params.next()) |param| for (WANTED, &seen) |name, *count| {
        if (!std.mem.eql(u8, name, if (param.accession) |accession| accession.raw else continue)) continue;
        count.* += 1;
        if (count.* <= 2) out.appendAssumeCapacity(param);
    };
}

fn expectSameGroup(random: std.Random) !void {
    const names = [_][]const u8{ "MS:1", "MS:10", "MS:2", "MS:3", "", "X" };
    var entries: [200]Entry = undefined;
    const length = random.uintAtMost(usize, entries.len);
    for (entries[0..length]) |*entry| entry.* = switch (random.uintLessThan(u16, 400)) {
        0 => .{ .group_ref = .{ .ref = "g" } },
        1...40 => .{ .user = .{ .name = "user" } },
        41...60 => .{ .cv = .{ .name = "no accession" } },
        else => .{ .cv = .{ .accession = .{ .raw = names[random.uintLessThan(usize, names.len)] } } },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const scanned = [_]Group{.{ .id = "g", .entries = entries[0..length] }};
    const ordered = [_]Group{try .init(arena.allocator(), "g", entries[0..length])};
    try std.testing.expectEqual(length > SCANNED_ENTRIES, ordered[0].lookup != .scan);
    const list = [_]Entry{ .{ .cv = .{ .accession = .{ .raw = "MS:3" } } }, .{ .group_ref = .{ .ref = "g" } } };
    for (names ++ .{ "MS", "MS:11", "Z" }) |name| {
        for ([_][]const Entry{ &list, list[1..] }) |own|
            try std.testing.expectEqualDeep(findOne(own, &scanned, .{ .raw = name }), findOne(own, &ordered, .{ .raw = name }));
    }
    var expected: std.ArrayList(*const Param) = try .initCapacity(arena.allocator(), 2 * WANTED.len);
    var found: std.ArrayList(*const Param) = try .initCapacity(arena.allocator(), 2 * WANTED.len);
    const result = collectWanted(&scanned, &expected);
    try std.testing.expectEqual(result, collectWanted(&ordered, &found));
    if (result) |_| try std.testing.expectEqualSlices(*const Param, expected.items, found.items) else |_| {}
}

test "[property] - [CV groups]: a group in order gives the answers of a scanned one" {
    var random = std.Random.DefaultPrng.init(0x6701);
    for (0..2000) |_| try expectSameGroup(random.random());
}
