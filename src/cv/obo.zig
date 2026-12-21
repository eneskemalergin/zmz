//! Parses OBO 1.2 and 1.4 files into `Vocabulary` tables. Internal: `Vocabulary.parseObo` and the
//! vocabulary generator call it.
//!
//! Lines may continue with a trailing backslash; `!` starts a comment outside quotes, which ends with
//! its line even after a backslash, and is refused inside braces and brackets; values keep their
//! escaped spelling in the source fields and are decoded in the modeled ones. `[Term]` stanzas become
//! terms, `[Typedef]` stanzas only reserve their IDs, and other stanzas are refused. Terms are
//! sorted by accession bytes, parents and relation targets become table positions (or external
//! identifiers when the file has no such term), and the ancestor closure is computed, refusing a
//! cycle in `is_a`.

const std = @import("std");
const TextTable = @import("../text_table.zig").TextTable;
const Vocabulary = @import("vocabulary.zig");

// The largest file `parse` accepts.
const MAX_BYTES = 32 * 1024 * 1024;
// The ancestor closure stores every term's ancestors, so it grows with the square of an is_a
// chain's depth; past these it is `TooLarge`. The full psi-ms.obo has 24,277 entries.
const MAX_CLOSURE_ENTRIES = 1 << 24;
// Ancestor entries copied while merging parents' lists, before duplicates are dropped.
const MAX_CLOSURE_WORK = 1 << 26;

pub const Error = std.mem.Allocator.Error || error{
    TooLarge,
    InvalidObo,
    InvalidEscape,
    UnsupportedStanza,
    UnsupportedOboVersion,
    MissingField,
    DuplicateField,
    DuplicateId,
    MissingTerms,
    SourceVersionMismatch,
    Cycle,
};

const Record = struct {
    id: []const u8,
    name: []const u8,
    obsolete: bool = false,
    definition: ?Vocabulary.Text = null,
    synonyms: []const Vocabulary.Text = &.{},
    xrefs: []const Vocabulary.Text = &.{},
    parents: []const []const u8 = &.{},
    alternate_ids: []const []const u8 = &.{},
    replaced_by: []const []const u8 = &.{},
    consider: []const []const u8 = &.{},
    relationships: []const Edge = &.{},
    subsets: []const []const u8 = &.{},
    fields: []const Vocabulary.Field = &.{},
};

const Alias = struct { id: []const u8, term: u32 };

const Edge = struct { kind: []const u8, target: []const u8, modifiers: []const u8 };

/// The block that holds a file's tables.
pub const Storage = []align(ALIGNMENT) u8;
const ALIGNMENT = @alignOf(u32);

/// Fills `core` and `parsed` with tables in one block, exactly as large as they are, which the
/// caller frees with `gpa`.
pub fn parse(
    gpa: std.mem.Allocator,
    bytes: []const u8,
    identity: Vocabulary.Identity,
    core: *Vocabulary.Core,
    parsed: *Vocabulary.Parsed,
) Error!Storage {
    if (bytes.len > MAX_BYTES) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null)
        return error.InvalidObo;
    // What the terms are read into, and all the tables are not.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    // Kept by reference: a list that grows in an arena leaves its shorter selves behind, and a sort
    // of the records themselves would move each many times.
    var records: std.ArrayList(*const Record) = .empty;
    var headers: std.ArrayList(Vocabulary.Field) = .empty;
    var reserved: TextTable = .{};
    try reserved.expect(allocator, bytes.len / TERM_BYTES);
    var stanza_lists: Lists = .{};
    const fields = &stanza_lists.fields;
    var stanza: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |physical| {
        var line = trimUnescapedEnd(std.mem.trimStart(u8, std.mem.trimEnd(u8, physical, "\r"), " \t"));
        if (line.len == 0 or line[0] == '!') continue;
        var continuation: std.ArrayList(u8) = .empty;
        var quoted = false;
        while (continued(line)) {
            const piece = line[0 .. line.len - 1];
            try continuation.appendSlice(allocator, piece);
            line = if (startsComment(piece, &quoted)) "" else std.mem.trimEnd(u8, lines.next() orelse return error.InvalidObo, "\r");
        }
        if (continuation.items.len != 0) {
            try continuation.appendSlice(allocator, line);
            line = continuation.items;
        }
        line = try content(line);
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return error.InvalidObo;
            if (stanza) |kind| try finishStanza(allocator, kind, &stanza_lists, &records, &reserved);
            fields.clearRetainingCapacity();
            stanza = line[1 .. line.len - 1];
            if (!std.mem.eql(u8, stanza.?, "Term") and !std.mem.eql(u8, stanza.?, "Typedef"))
                return error.UnsupportedStanza;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidObo;
        if (colon == 0) return error.InvalidObo;
        const tag = line[0..colon];
        for (tag) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-')
            return error.InvalidObo;
        const value = trimUnescapedEnd(std.mem.trimStart(u8, line[colon + 1 ..], " \t\r"));
        if (value.len == 0) return error.InvalidObo;
        const field: Vocabulary.Field = .{ .tag = tag, .value = value };
        if (stanza == null) try headers.append(allocator, field) else try fields.append(allocator, field);
    }
    if (stanza) |kind| try finishStanza(allocator, kind, &stanza_lists, &records, &reserved);
    const format = try required(headers.items, "format-version");
    if (!std.mem.eql(u8, format, "1.2") and !std.mem.eql(u8, format, "1.4"))
        return error.UnsupportedOboVersion;
    const version = try required(headers.items, "data-version");
    if (identity.source_version.len != 0 and !std.mem.eql(u8, version, identity.source_version))
        return error.SourceVersionMismatch;
    if (records.items.len == 0) return error.MissingTerms;
    std.mem.sort(*const Record, records.items, {}, struct {
        fn less(_: void, a: *const Record, b: *const Record) bool {
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.less);
    return build(allocator, gpa, records.items, headers.items, &reserved, core, parsed);
}

// About what a term takes in a real file, for the room its ID gets before the terms are read.
const TERM_BYTES = 256;

fn build(
    allocator: std.mem.Allocator,
    gpa: std.mem.Allocator,
    records: []const *const Record,
    headers: []const Vocabulary.Field,
    reserved: *const TextTable,
    core: *Vocabulary.Core,
    parsed: *Vocabulary.Parsed,
) Error!Storage {
    // The terms' IDs at their positions, then the alternate IDs in the order of `aliases`.
    var positions: TextTable = .{};
    try positions.expect(allocator, records.len);
    for (records) |record| _ = try put(allocator, &positions, record.id);
    // An alternate ID stands for its term wherever another term names it, so all are known before
    // the first relation is read.
    var aliases: std.ArrayList(Alias) = .empty;
    for (records, 0..) |record, index| for (record.alternate_ids) |alias| {
        if (reserved.find(alias) != null or !(try put(allocator, &positions, alias)).added) return error.DuplicateId;
        try aliases.append(allocator, .{ .id = alias, .term = @intCast(index) });
    };
    const by_position = try allocator.alloc(u32, aliases.items.len);
    for (by_position, aliases.items) |*term, alias| term.* = alias.term;
    std.mem.sort(Alias, aliases.items, {}, struct {
        fn less(_: void, a: Alias, b: Alias) bool {
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.less);

    // Everything is appended twice: the first time only counted, so the tables get one block of
    // exactly their size, and the second time written there. The names terms point at are
    // collected the first time, in order, and found again the second.
    var graph: Graph = .{ .positions = &positions, .aliases = by_position, .terms = records.len };
    var tables: Tables = .{};
    try tables.append(allocator, records, headers, aliases.items, &graph);
    const parents = try allocator.alloc([]const u32, records.len);
    for (records, parents) |record, *list| {
        const targets = try allocator.alloc(u32, record.parents.len);
        for (record.parents, targets) |parent, *target| target.* = try graph.target(allocator, parent);
        list.* = targets;
    }
    const ancestors = try closure(allocator, parents);
    tables.appendClosure(ancestors);
    const storage = try gpa.alignedAlloc(u8, .fromByteUnits(ALIGNMENT), tables.size());
    errdefer gpa.free(storage);
    tables.place(storage);
    try tables.append(allocator, records, headers, aliases.items, &graph);
    tables.appendClosure(ancestors);
    tables.done(core, parsed);
    return storage;
}

// Resolves the names terms point at to table positions, and collects those outside the table, the
// subsets, and the relation kinds, each once, in the order they are first seen.
const Graph = struct {
    positions: *const TextTable,
    // The term each alternate ID stands for, by the ID's place after the terms in `positions`.
    aliases: []const u32,
    terms: usize,
    externals: TextTable = .{},
    subsets: std.ArrayList([]const u8) = .empty,
    kinds: std.ArrayList([]const u8) = .empty,

    // The table position of a target named by its ID or an alternate one, or its index among the
    // external identifiers with EXTERNAL set.
    fn target(self: *Graph, allocator: std.mem.Allocator, id: []const u8) Error!u32 {
        if (self.positions.find(id)) |position|
            return if (position < self.terms) position else self.aliases[position - self.terms];
        return Vocabulary.EXTERNAL | (try put(allocator, &self.externals, id)).position;
    }

    // A name's place in a set of at most 255, where it is added when it is new. Real resources
    // have a dozen, and each lookup by kind scans them.
    fn named(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8), name: []const u8) Error!u8 {
        for (names.items, 0..) |known, k| if (std.mem.eql(u8, known, name)) return @intCast(k);
        if (names.items.len == std.math.maxInt(u8)) return error.InvalidObo;
        try names.append(allocator, name);
        return @intCast(names.items.len - 1);
    }
};

fn put(allocator: std.mem.Allocator, table: *TextTable, name: []const u8) Error!TextTable.Added {
    return table.add(allocator, name) catch |err| switch (err) {
        error.LimitExceeded => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
    };
}

// Every term's ancestors through `is_a`, sorted by position; refuses a cycle.
fn closure(allocator: std.mem.Allocator, parents: []const []const u32) Error![]const []const u32 {
    const terms = parents.len;
    const state = try allocator.alloc(enum(u2) { unseen, active, done }, terms);
    @memset(state, .unseen);
    const ancestors = try allocator.alloc([]const u32, terms);
    var scratch: std.ArrayList(u32) = .empty;
    // An explicit stack of terms whose ancestors are being collected, parents first.
    var stack: std.ArrayList(u32) = .empty;
    var entries: usize = 0;
    var work: usize = 0;
    for (0..terms) |root| {
        if (state[root] == .done) continue;
        try stack.append(allocator, @intCast(root));
        while (stack.items.len != 0) {
            const index = stack.items[stack.items.len - 1];
            if (state[index] == .done) {
                _ = stack.pop();
                continue;
            }
            state[index] = .active;
            var pending = false;
            for (parents[index]) |parent| {
                if (parent & Vocabulary.EXTERNAL != 0) continue;
                switch (state[parent]) {
                    .active => return error.Cycle,
                    .unseen => {
                        try stack.append(allocator, parent);
                        pending = true;
                    },
                    .done => {},
                }
            }
            if (pending) continue;
            scratch.clearRetainingCapacity();
            for (parents[index]) |parent| {
                if (parent & Vocabulary.EXTERNAL != 0) continue;
                work += 1 + ancestors[parent].len;
                if (work > MAX_CLOSURE_WORK) return error.TooLarge;
                try scratch.append(allocator, parent);
                try scratch.appendSlice(allocator, ancestors[parent]);
            }
            std.mem.sort(u32, scratch.items, {}, std.sort.asc(u32));
            var unique: usize = 0;
            for (scratch.items) |value| {
                if (unique != 0 and scratch.items[unique - 1] == value) continue;
                scratch.items[unique] = value;
                unique += 1;
            }
            entries += unique;
            if (entries > MAX_CLOSURE_ENTRIES) return error.TooLarge;
            ancestors[index] = try allocator.dupe(u32, scratch.items[0..unique]);
            state[index] = .done;
            _ = stack.pop();
        }
    }
    return ancestors;
}

// An array of a table. Until it has its place, what is appended is only counted.
fn Array(comptime T: type) type {
    return struct {
        const Item = T;

        items: []T = &.{},
        len: usize = 0,

        fn append(self: *@This(), values: []const T) void {
            if (self.items.len != 0) @memcpy(self.items[self.len..][0..values.len], values);
            self.len += values.len;
        }
    };
}

// Strings appended so far are one fewer than `starts`, once there is any.
const StringsBuilder = struct {
    text: Array(u8) = .{},
    starts: Array(u32) = .{},

    fn count(self: *const StringsBuilder) usize {
        return self.starts.len -| 1;
    }

    fn append(self: *StringsBuilder, value: []const u8) void {
        if (self.starts.len == 0) self.starts.append(&.{0});
        self.text.append(value);
        self.starts.append(&.{@intCast(self.text.len)});
    }

    fn done(self: StringsBuilder) Vocabulary.Strings {
        if (self.starts.len == 0) return .{};
        return .{ .text = self.text.items, .starts = self.starts.items };
    }
};

fn ListsBuilder(comptime T: type) type {
    return struct {
        starts: Array(u32) = .{},
        items: Array(T) = .{},

        fn append(self: *@This(), item: T) void {
            self.items.append(&.{item});
        }

        // Ends the current term's list.
        fn close(self: *@This()) void {
            if (self.starts.len == 0) self.starts.append(&.{0});
            self.starts.append(&.{@intCast(self.items.len)});
        }

        fn done(self: @This()) Vocabulary.Lists(T) {
            if (self.starts.len == 0) return .{};
            return .{ .starts = self.starts.items, .items = self.items.items };
        }
    };
}

const TextListsBuilder = struct {
    starts: Array(u32) = .{},
    values: StringsBuilder = .{},
    suffixes: StringsBuilder = .{},

    fn append(self: *TextListsBuilder, text: Vocabulary.Text) void {
        self.values.append(text.value);
        self.suffixes.append(text.suffix);
    }

    fn close(self: *TextListsBuilder) void {
        if (self.starts.len == 0) self.starts.append(&.{0});
        self.starts.append(&.{@intCast(self.values.count())});
    }

    fn done(self: TextListsBuilder) Vocabulary.TextLists {
        if (self.starts.len == 0) return .{};
        return .{ .starts = self.starts.items, .values = self.values.done(), .suffixes = self.suffixes.done() };
    }
};

// The tables a file becomes: `append` everything, `place` them in a block of `size` bytes, and
// append it again.
const Tables = struct {
    ids: StringsBuilder = .{},
    names: StringsBuilder = .{},
    obsolete: Array(bool) = .{},
    subset_names: StringsBuilder = .{},
    subsets: ListsBuilder(u8) = .{},
    alias_ids: StringsBuilder = .{},
    alias_terms: Array(u32) = .{},
    parents: ListsBuilder(u32) = .{},
    relation_kinds: StringsBuilder = .{},
    relations: ListsBuilder(Vocabulary.Relation) = .{},
    externals: StringsBuilder = .{},
    closure: ListsBuilder(u32) = .{},
    definitions: TextListsBuilder = .{},
    synonyms: TextListsBuilder = .{},
    xrefs: TextListsBuilder = .{},
    identifiers: StringsBuilder = .{},
    alternate_ids: ListsBuilder(u32) = .{},
    replaced_by: ListsBuilder(u32) = .{},
    consider: ListsBuilder(u32) = .{},
    modifiers: StringsBuilder = .{},
    header_tags: StringsBuilder = .{},
    header_values: StringsBuilder = .{},
    fields: ListsBuilder(u32) = .{},
    tags: StringsBuilder = .{},
    values: StringsBuilder = .{},

    fn append(
        self: *Tables,
        allocator: std.mem.Allocator,
        records: []const *const Record,
        headers: []const Vocabulary.Field,
        aliases: []const Alias,
        graph: *Graph,
    ) Error!void {
        for (records) |record| {
            self.ids.append(record.id);
            self.names.append(record.name);
            self.obsolete.append(&.{record.obsolete});
            for (record.subsets) |subset| self.subsets.append(try Graph.named(allocator, &graph.subsets, subset));
            self.subsets.close();
            for (record.parents) |parent| self.parents.append(try graph.target(allocator, parent));
            self.parents.close();
            for (record.relationships) |edge| {
                self.relations.append(.{
                    .kind = try Graph.named(allocator, &graph.kinds, edge.kind),
                    .target = try graph.target(allocator, edge.target),
                });
                self.modifiers.append(edge.modifiers);
            }
            self.relations.close();
            if (record.definition) |text| self.definitions.append(text);
            self.definitions.close();
            for (record.synonyms) |text| self.synonyms.append(text);
            self.synonyms.close();
            for (record.xrefs) |text| self.xrefs.append(text);
            self.xrefs.close();
            inline for (.{ .{ record.alternate_ids, &self.alternate_ids }, .{ record.replaced_by, &self.replaced_by }, .{ record.consider, &self.consider } }) |pair| {
                for (pair[0]) |identifier| {
                    pair[1].append(@intCast(self.identifiers.count()));
                    self.identifiers.append(identifier);
                }
                pair[1].close();
            }
            for (record.fields) |field| {
                self.fields.append(@intCast(self.tags.count()));
                self.tags.append(field.tag);
                self.values.append(field.value);
            }
            self.fields.close();
        }
        for (aliases) |alias| {
            self.alias_ids.append(alias.id);
            self.alias_terms.append(&.{alias.term});
        }
        for (headers) |field| {
            self.header_tags.append(field.tag);
            self.header_values.append(field.value);
        }
        for (graph.subsets.items) |name| self.subset_names.append(name);
        for (graph.kinds.items) |name| self.relation_kinds.append(name);
        for (graph.externals.texts.items) |name| self.externals.append(name);
    }

    fn appendClosure(self: *Tables, ancestors: []const []const u32) void {
        for (ancestors) |list| {
            self.closure.items.append(list);
            self.closure.close();
        }
    }

    // Calls `visit` with every array of the tables, in one order.
    fn each(tables: anytype, context: anytype, comptime visit: anytype) void {
        inline for (@typeInfo(@TypeOf(tables.*)).@"struct".fields) |field| {
            const part = &@field(tables, field.name);
            if (@hasDecl(field.type, "Item")) visit(context, part) else each(part, context, visit);
        }
    }

    // The bytes of everything counted, each array starting at a multiple of ALIGNMENT.
    fn size(self: *Tables) usize {
        var total: usize = 0;
        each(self, &total, struct {
            fn visit(sum: *usize, array: anytype) void {
                sum.* += std.mem.alignForward(usize, array.len * @sizeOf(@TypeOf(array.*).Item), ALIGNMENT);
            }
        }.visit);
        return total;
    }

    // Gives every array its part of a block of `size` bytes and starts it over.
    fn place(self: *Tables, storage: Storage) void {
        var rest = storage;
        each(self, &rest, struct {
            fn visit(left: *Storage, array: anytype) void {
                const T = @TypeOf(array.*).Item;
                comptime std.debug.assert(@alignOf(T) <= ALIGNMENT);
                const taken = array.len * @sizeOf(T);
                array.items = @ptrCast(left.*[0..taken]);
                array.len = 0;
                left.* = @alignCast(left.*[std.mem.alignForward(usize, taken, ALIGNMENT)..]);
            }
        }.visit);
        std.debug.assert(rest.len == 0);
    }

    fn done(self: *Tables, core: *Vocabulary.Core, parsed: *Vocabulary.Parsed) void {
        core.* = .{
            .ids = self.ids.done(),
            .names = self.names.done(),
            .obsolete = self.obsolete.items,
            .subset_names = self.subset_names.done(),
            .subsets = self.subsets.done(),
            .aliases = self.alias_ids.done(),
            .alias_terms = self.alias_terms.items,
            .parents = self.parents.done(),
            .relation_kinds = self.relation_kinds.done(),
            .relations = self.relations.done(),
            .externals = self.externals.done(),
        };
        parsed.* = .{
            .closure = self.closure.done(),
            .details = .{
                .definitions = self.definitions.done(),
                .synonyms = self.synonyms.done(),
                .xrefs = self.xrefs.done(),
                .alternate_ids = self.alternate_ids.done(),
                .replaced_by = self.replaced_by.done(),
                .consider = self.consider.done(),
                .identifiers = self.identifiers.done(),
                .relation_modifiers = self.modifiers.done(),
                .header_tags = self.header_tags.done(),
                .header_values = self.header_values.done(),
            },
            .source = .{ .fields = self.fields.done(), .tags = self.tags.done(), .values = self.values.done() },
        };
    }
};

fn continued(line: []const u8) bool {
    var backslashes: usize = 0;
    var i = line.len;
    while (i > 0 and line[i - 1] == '\\') : (i -= 1) backslashes += 1;
    return backslashes % 2 != 0;
}

// Whether a comment starts in one piece of a continued line; `quoted` carries over to the next.
fn startsComment(piece: []const u8, quoted: *bool) bool {
    var i: usize = 0;
    while (i < piece.len) : (i += 1) switch (piece[i]) {
        '\\' => i += 1,
        '"' => quoted.* = !quoted.*,
        '!' => if (!quoted.*) return true,
        else => {},
    };
    return false;
}

fn trimUnescapedEnd(raw: []const u8) []const u8 {
    var end = raw.len;
    while (end != 0 and std.mem.indexOfScalar(u8, " \t\r", raw[end - 1]) != null) {
        if (continued(raw[0 .. end - 1])) break;
        end -= 1;
    }
    return raw[0..end];
}

fn content(line: []const u8) Error![]const u8 {
    var quoted = false;
    var escaped = false;
    var braces: usize = 0;
    var brackets: usize = 0;
    for (line, 0..) |byte, i| {
        if (escaped) {
            escaped = false;
        } else if (byte == '\\') {
            escaped = true;
        } else if (byte == '"') {
            quoted = !quoted;
        } else if (!quoted) {
            switch (byte) {
                '!' => {
                    if (braces != 0 or brackets != 0) return error.InvalidObo;
                    return trimUnescapedEnd(line[0..i]);
                },
                '{' => braces += 1,
                '}' => {
                    if (braces == 0) return error.InvalidObo;
                    braces -= 1;
                },
                '[' => brackets += 1,
                ']' => {
                    if (brackets == 0) return error.InvalidObo;
                    brackets -= 1;
                },
                else => {},
            }
        }
    }
    if (escaped or quoted or braces != 0 or brackets != 0) return error.InvalidObo;
    return trimUnescapedEnd(line);
}

fn escape(byte: u8) u8 {
    return switch (byte) {
        'n' => '\n',
        't' => '\t',
        'W' => ' ',
        // OBO permits escaping any character; PSI-MS uses this in regexp definitions.
        else => byte,
    };
}

fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, bytes, '\\') == null) return bytes;
    var result: std.ArrayList(u8) = .empty;
    try result.ensureTotalCapacityPrecise(allocator, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == '\\') {
            i += 1;
            if (i == bytes.len) return error.InvalidEscape;
            result.appendAssumeCapacity(escape(bytes[i]));
        } else result.appendAssumeCapacity(bytes[i]);
    }
    return result.items;
}

// The single value of a field the stanza must have.
fn required(fields: []const Vocabulary.Field, tag: []const u8) Error![]const u8 {
    var found: ?[]const u8 = null;
    for (fields) |field| if (std.mem.eql(u8, field.tag, tag)) {
        if (found != null) return error.DuplicateField;
        found = field.value;
    };
    return found orelse error.MissingField;
}

fn quotedText(allocator: std.mem.Allocator, raw: []const u8) Error!Vocabulary.Text {
    if (raw.len < 2 or raw[0] != '"') return error.InvalidObo;
    var i: usize = 1;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\') {
            i += 1;
            continue;
        }
        if (raw[i] == '"') return .{
            .value = try decode(allocator, raw[1..i]),
            .suffix = trimUnescapedEnd(std.mem.trimStart(u8, raw[i + 1 ..], " \t")),
        };
    }
    return error.InvalidObo;
}

fn token(raw: []const u8) Vocabulary.Text {
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\') {
            i += 1;
            continue;
        }
        if (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '{') break;
    }
    return .{ .value = raw[0..@min(i, raw.len)], .suffix = trimUnescapedEnd(std.mem.trimStart(u8, raw[@min(i, raw.len)..], " \t")) };
}

fn targetToken(raw: []const u8) Error!Vocabulary.Text {
    const parsed = token(raw);
    if (parsed.value.len == 0 or (parsed.suffix.len != 0 and parsed.suffix[0] != '{'))
        return error.InvalidObo;
    return parsed;
}

fn nameText(raw: []const u8) []const u8 {
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\') {
            i += 1;
            continue;
        }
        if (raw[i] == '{') return trimUnescapedEnd(raw[0..i]);
    }
    return raw;
}

// The tags that each name one identifier, and the list it goes to.
const IDENTIFIER_LISTS = .{
    .{ "is_a", "parents" },
    .{ "alt_id", "alternate_ids" },
    .{ "replaced_by", "replaced_by" },
    .{ "consider", "consider" },
    .{ "subset", "subsets" },
};

// The lists of the stanza being read, used again for each one: a record gets copies of them at
// their exact length.
const Lists = struct {
    fields: std.ArrayList(Vocabulary.Field) = .empty,
    synonyms: std.ArrayList(Vocabulary.Text) = .empty,
    xrefs: std.ArrayList(Vocabulary.Text) = .empty,
    parents: std.ArrayList([]const u8) = .empty,
    alternate_ids: std.ArrayList([]const u8) = .empty,
    replaced_by: std.ArrayList([]const u8) = .empty,
    consider: std.ArrayList([]const u8) = .empty,
    subsets: std.ArrayList([]const u8) = .empty,
    relationships: std.ArrayList(Edge) = .empty,
};

fn finishStanza(
    allocator: std.mem.Allocator,
    kind: []const u8,
    lists: *Lists,
    records: *std.ArrayList(*const Record),
    reserved: *TextTable,
) Error!void {
    const fields = lists.fields.items;
    const id = try decode(allocator, (try targetToken(try required(fields, "id"))).value);
    if (!(try put(allocator, reserved, id)).added) return error.DuplicateId;
    if (!std.mem.eql(u8, kind, "Term")) return;
    var record: Record = .{
        .id = id,
        .name = try decode(allocator, nameText(try required(fields, "name"))),
    };
    if (record.name.len == 0) return error.InvalidObo;
    inline for (@typeInfo(Lists).@"struct".fields) |list| {
        if (!comptime std.mem.eql(u8, list.name, "fields")) @field(lists, list.name).clearRetainingCapacity();
    }
    var obsolete_seen = false;
    for (fields) |field| {
        const tag = field.tag;
        const raw = field.value;
        if (std.mem.eql(u8, tag, "def")) {
            if (record.definition != null) return error.DuplicateField;
            record.definition = try quotedText(allocator, raw);
            if (!std.mem.startsWith(u8, record.definition.?.suffix, "[")) return error.InvalidObo;
        } else if (std.mem.eql(u8, tag, "synonym")) {
            const text = try quotedText(allocator, raw);
            const scope = token(text.suffix);
            if (!std.mem.eql(u8, scope.value, "EXACT") and !std.mem.eql(u8, scope.value, "BROAD") and
                !std.mem.eql(u8, scope.value, "NARROW") and !std.mem.eql(u8, scope.value, "RELATED"))
                return error.InvalidObo;
            if (std.mem.indexOfScalar(u8, scope.suffix, '[') == null) return error.InvalidObo;
            try lists.synonyms.append(allocator, text);
        } else if (std.mem.eql(u8, tag, "is_obsolete")) {
            if (obsolete_seen) return error.DuplicateField;
            obsolete_seen = true;
            const flag = try targetToken(raw);
            if (!std.mem.eql(u8, flag.value, "true") and !std.mem.eql(u8, flag.value, "false")) return error.InvalidObo;
            record.obsolete = std.mem.eql(u8, flag.value, "true");
        } else if (std.mem.eql(u8, tag, "relationship")) {
            const relation = token(raw);
            const target = try targetToken(relation.suffix);
            try lists.relationships.append(allocator, .{
                .kind = try decode(allocator, relation.value),
                .target = try decode(allocator, target.value),
                .modifiers = target.suffix,
            });
        } else if (std.mem.eql(u8, tag, "xref")) {
            const text = token(raw);
            try lists.xrefs.append(allocator, .{ .value = try decode(allocator, text.value), .suffix = text.suffix });
        } else {
            const list = inline for (IDENTIFIER_LISTS) |entry| {
                if (std.mem.eql(u8, tag, entry[0])) break &@field(lists, entry[1]);
            } else continue;
            const target = try targetToken(raw);
            try list.append(allocator, try decode(allocator, target.value));
        }
    }
    inline for (@typeInfo(Lists).@"struct".fields) |list| {
        const items = @field(lists, list.name).items;
        @field(record, list.name) = try allocator.dupe(@TypeOf(items[0]), items);
    }
    const kept = try allocator.create(Record);
    kept.* = record;
    try records.append(allocator, kept);
}
