//! The parameters of a document as its elements hold them, in source order: declarations,
//! accessions, units, `cvParam`, `userParam`, and references to parameter groups. Every slice
//! borrows from its owner, text keeps its spelling, and an absent attribute is null, which an empty
//! one is not.
//!
//! `EffectiveIterator` yields a list's parameters with every group reference replaced by the
//! group's own. IDs match without the XML white space around them, one expansion does a bounded
//! amount of work, and a failure is final. `GroupRef.position` is a shortcut that readers set and
//! callers leave null.
//!
//! Internal: `XML_WHITESPACE`, `sameId`, `idKey`, `termNumber`, `referencedGroup`, and `nextEntry`.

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
};

pub const ExpansionError = error{
    MissingGroup,
    DuplicateGroup,
    NestedGroup,
    ExpansionLimit,
};

pub const EXPANSION_WORK = 1_000_000;

pub const EffectiveIterator = struct {
    entries: []const Entry,
    groups: []const Group,
    remaining_work: usize = EXPANSION_WORK,
    position: usize = 0,
    expanded: []const Entry = &.{},
    expanded_position: usize = 0,
    failed: ?ExpansionError = null,

    pub fn next(self: *EffectiveIterator) ExpansionError!?Entry {
        const entry = try nextEntry(self) orelse return null;
        return entry.*;
    }

    fn charge(self: *EffectiveIterator) ExpansionError!void {
        if (self.remaining_work == 0) return error.ExpansionLimit;
        self.remaining_work -= 1;
    }

    fn advance(self: *EffectiveIterator) ExpansionError!?*const Entry {
        while (true) {
            if (self.expanded_position < self.expanded.len) {
                try self.charge();
                const entry = &self.expanded[self.expanded_position];
                self.expanded_position += 1;
                if (entry.* == .group_ref) return error.NestedGroup;
                return entry;
            }
            if (self.position == self.entries.len) return null;
            try self.charge();
            const entry = &self.entries[self.position];
            self.position += 1;
            if (entry.* != .group_ref) return entry;
            self.expanded = try referencedGroup(entry.group_ref, self.groups, &self.remaining_work);
            self.expanded_position = 0;
        }
    }
};

pub fn referencedGroup(ref: GroupRef, groups: []const Group, work: *usize) ExpansionError![]const Entry {
    const id = ref.ref orelse return error.MissingGroup;
    if (ref.position) |position| if (position < groups.len and sameId(id, groups[position].id)) return groups[position].entries;
    var found: ?[]const Entry = null;
    for (groups) |group| {
        if (work.* == 0) return error.ExpansionLimit;
        work.* -= 1;
        if (!sameId(id, group.id)) continue;
        if (found != null) return error.DuplicateGroup;
        found = group.entries;
    }
    return found orelse error.MissingGroup;
}

pub fn nextEntry(iterator: *EffectiveIterator) ExpansionError!?*const Entry {
    if (iterator.failed) |failure| return failure;
    return iterator.advance() catch |failure| {
        iterator.failed = failure;
        return failure;
    };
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
    var iterator: EffectiveIterator = .{ .entries = entries, .groups = groups };
    var found: ?*const Param = null;
    var repeated = false;
    while (try nextEntry(&iterator)) |entry| {
        if (entry.* != .cv) continue;
        const candidate = entry.cv.accession orelse continue;
        if (!candidate.eql(accession)) continue;
        repeated = found != null;
        found = &entry.cv;
    }
    if (repeated) return .repeated;
    return if (found) |param| .{ .one = param.* } else .missing;
}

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
