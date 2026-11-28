//! Defines source vocabulary identities, ordered parameters, and lexical values. Every slice
//! borrows from its owner, and text keeps its source spelling.
//!
//! `XML_WHITESPACE`, `sameId`, and `idKey` are internal: the readers, the builder, and the resolver
//! match group and declaration IDs with them.

const std = @import("std");
const number = @import("../number.zig");

pub const XML_WHITESPACE = " \t\r\n";

/// Attribute text after XML normalization. Names may include a source prefix;
/// `namespace_uri` identifies its namespace. Declarations use the XMLNS URI.
pub const Attribute = struct {
    name: []const u8,
    namespace_uri: ?[]const u8 = null,
    value: []const u8,
};

/// Extra attributes, namespace declarations, and ordered parameter content.
/// Text is normalized UTF-8; XML parts include their namespace bindings.
pub const ParameterXml = struct {
    pub const Part = union(enum) { text: []const u8, xml: []const u8 };

    attributes: []const Attribute,
    content: []const Part = &.{},
};

/// An accession in its exact source spelling.
pub const Accession = struct {
    raw: []const u8,

    /// Splits at the first colon, keeping both parts as written.
    pub fn curie(self: Accession) ?Curie {
        const colon = std.mem.indexOfScalar(u8, self.raw, ':') orelse return null;
        if (colon == 0 or colon + 1 == self.raw.len) return null;
        return .{ .prefix = self.raw[0..colon], .local = self.raw[colon + 1 ..] };
    }

    pub fn eql(self: Accession, other: Accession) bool {
        return std.mem.eql(u8, self.raw, other.raw);
    }
};

/// An accession's prefix and local part; the local part need not be numeric.
pub const Curie = struct {
    prefix: []const u8,
    local: []const u8,

    /// Returns null for a nondecimal local part and Overflow for an oversized integer.
    pub fn numericLocal(self: Curie, comptime T: type) error{Overflow}!?T {
        if (@typeInfo(T) != .int or @typeInfo(T).int.signedness != .unsigned)
            @compileError("numericLocal requires an unsigned integer type");
        if (self.local.len == 0) return null;
        for (self.local) |byte| if (!std.ascii.isDigit(byte)) return null;
        return std.fmt.parseInt(T, self.local, 10) catch return error.Overflow;
    }
};

/// An absent attribute is null, distinct from an empty string.
pub const Declaration = struct {
    id: ?[]const u8 = null,
    full_name: ?[]const u8 = null,
    uri: ?[]const u8 = null,
    version: ?[]const u8 = null,
};

/// Independently optional source unit attributes, including incomplete triplets.
pub const Unit = struct {
    cv_ref: ?[]const u8 = null,
    accession: ?Accession = null,
    name: ?[]const u8 = null,

    pub fn isAbsent(self: Unit) bool {
        return self.cv_ref == null and self.accession == null and self.name == null;
    }

    /// Reports attribute presence, not vocabulary validity or nonempty values.
    pub fn isComplete(self: Unit) bool {
        return self.cv_ref != null and self.accession != null and self.name != null;
    }
};

/// A `cvParam` with its source labels and lexical value.
pub const Param = struct {
    cv_ref: ?[]const u8 = null,
    accession: ?Accession = null,
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    unit: Unit = .{},
    xml: ?*const ParameterXml = null,
};

/// A `userParam` with its declared type and lexical value as written.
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
    /// The group's position in the groups a reader resolved this reference against, set only
    /// when its ID is unique there. Expansion uses it when the ID at that position matches and
    /// otherwise searches every group, so a caller leaves it null.
    position: ?usize = null,
};

/// A source entry; sequences preserve ordering, repetition, and group references.
pub const Entry = union(enum) {
    group_ref: GroupRef,
    cv: Param,
    user: UserParam,
};

/// A `referenceableParamGroup` definition; a group reference inside it is an error when expanded.
pub const Group = struct {
    id: []const u8,
    entries: []const Entry,
};

/// Failures of bounded reference expansion, distinct from an absent parameter.
pub const ExpansionError = error{
    MissingGroup,
    DuplicateGroup,
    NestedGroup,
    ExpansionLimit,
};

/// The work budget of one parameter expansion, which `ExpansionLimit` reports as exhausted.
pub const EXPANSION_WORK = 1_000_000;

/// Yields local parameters with each group reference replaced by its group's parameters,
/// keeping every repeat. Keep the inputs alive and unchanged while iterating. Group IDs match
/// after collapsing surrounding XML whitespace.
pub const EffectiveIterator = struct {
    entries: []const Entry,
    groups: []const Group,
    /// Bounds entry visits and group comparisons, including repeated references.
    remaining_work: usize = EXPANSION_WORK,
    position: usize = 0,
    expanded: []const Entry = &.{},
    expanded_position: usize = 0,
    failed: ?ExpansionError = null,

    /// Returns the next effective parameter; failures are sticky.
    pub fn next(self: *EffectiveIterator) ExpansionError!?Entry {
        if (self.failed) |failure| return failure;
        return self.advance() catch |failure| {
            self.failed = failure;
            return failure;
        };
    }

    fn charge(self: *EffectiveIterator) ExpansionError!void {
        if (self.remaining_work == 0) return error.ExpansionLimit;
        self.remaining_work -= 1;
    }

    fn advance(self: *EffectiveIterator) ExpansionError!?Entry {
        while (true) {
            if (self.expanded_position < self.expanded.len) {
                try self.charge();
                const entry = self.expanded[self.expanded_position];
                self.expanded_position += 1;
                if (entry == .group_ref) return error.NestedGroup;
                return entry;
            }
            if (self.position == self.entries.len) return null;
            try self.charge();
            const entry = self.entries[self.position];
            self.position += 1;
            if (entry != .group_ref) return entry;
            const id = entry.group_ref.ref orelse return error.MissingGroup;
            if (entry.group_ref.position) |position| if (position < self.groups.len and sameId(id, self.groups[position].id)) {
                self.expanded = self.groups[position].entries;
                self.expanded_position = 0;
                continue;
            };
            var found: ?[]const Entry = null;
            for (self.groups) |group| {
                try self.charge();
                if (sameId(id, group.id)) {
                    if (found != null) return error.DuplicateGroup;
                    found = group.entries;
                }
            }
            self.expanded = found orelse return error.MissingGroup;
            self.expanded_position = 0;
        }
    }
};

/// The matches for one accession: none, one, or repeated.
pub const Match = union(enum) { missing, one: Param, repeated };

pub const ValueError = number.ValueError;
pub const parseBoolean = number.parseBoolean;
pub const parseInteger = number.parseInteger;
pub const parseFloat = number.parseFloat;

// IDs and IDREFs compare after collapsing surrounding XML whitespace.
pub fn sameId(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, idKey(a), idKey(b));
}

// The key sameId compares.
pub fn idKey(id: []const u8) []const u8 {
    return std.mem.trim(u8, id, XML_WHITESPACE);
}

/// Searches an effective sequence by exact accession bytes with bounded expansion.
pub fn findOne(entries: []const Entry, groups: []const Group, accession: Accession) ExpansionError!Match {
    var iterator: EffectiveIterator = .{ .entries = entries, .groups = groups };
    var result: Match = .missing;
    while (try iterator.next()) |entry| {
        if (entry != .cv) continue;
        const candidate = entry.cv.accession orelse continue;
        if (!candidate.eql(accession)) continue;
        result = if (result == .missing) .{ .one = entry.cv } else .repeated;
    }
    return result;
}
