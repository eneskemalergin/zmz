//! The IDs of one record kind's index entries, kept compactly and found by ID. Most mzML IDs are
//! fixed text around integers (`controllerType=0 controllerNumber=1 scan=17`), so an ID whose text
//! matches the previous ID's is stored as the change of each integer, a zigzag varint each; any
//! other ID, and the first of every block, is stored whole. Decoding an ID reads at most `BLOCK`
//! records, and reading IDs in order reads one each. A position is the ID's insertion order, in 32
//! bits; `text_table.zig` finds it, in a bounded number of steps whatever the IDs. The module is
//! internal: the mzML writer, mzML's `IndexedReader`, and MGF's `IndexedReader` index records
//! with it.

const std = @import("std");
const text_table = @import("text_table.zig");
const hashOf = text_table.hashOf;

/// IDs per block; a block starts with a whole ID, so a lookup decodes at most this many.
const BLOCK = 16;
/// Integers an ID may hold and still be stored as changes.
const MAX_NUMBERS = 8;
/// Digits an integer may have: any 18-digit value, and any difference of two, fits an i64.
const MAX_DIGITS = 18;

const WHOLE: u8 = 0;
const CHANGES: u8 = 1;

pub const IdIndex = struct {
    /// Encoded IDs in insertion order.
    encoded: std.ArrayList(u8) = .empty,
    /// Where each block starts in `encoded`.
    blocks: std.ArrayList(u64) = .empty,
    table: text_table.PositionTable = .{},
    /// The last ID added, the template for the next.
    previous: std.ArrayList(u8) = .empty,
    /// The last ID's integers, or null when it has none usable (see `numbersOf`).
    previous_numbers: ?Numbers = null,
    longest: usize = 0,
    /// Decoding space: the decoder's template, then a decoded ID, each `longest` bytes.
    scratch: std.ArrayList(u8) = .empty,
    /// The decoder after the last decoded position, whose template is in `scratch`; reused when
    /// the next decode is later in the same block.
    decoder: Decoder = .{ .offset = 0 },
    decoded: ?usize = null,
    /// The integers of the ID last prepared, when it can be stored as changes.
    prepared_numbers: Numbers = undefined,

    /// How an ID would be stored if it were added next; from `prepare`, valid until the index
    /// changes or prepares another ID.
    pub const Prepared = struct {
        position: usize,
        hash: u32,
        changes: bool,
        /// Bytes the ID adds to the encoded list.
        length: usize,
    };

    pub const AddError = error{ OutOfMemory, DuplicateId, LimitExceeded };

    pub fn deinit(self: *IdIndex, allocator: std.mem.Allocator) void {
        self.encoded.deinit(allocator);
        self.blocks.deinit(allocator);
        self.table.deinit(allocator);
        self.previous.deinit(allocator);
        self.scratch.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const IdIndex) usize {
        return self.table.count;
    }

    pub fn prepare(self: *IdIndex, id: []const u8) Prepared {
        const position = self.count();
        const changes = position % BLOCK != 0 and self.previous_numbers != null and
            matchTemplate(self.previous.items, &self.previous_numbers.?, id, &self.prepared_numbers);
        return .{
            .position = position,
            .hash = hashOf(id),
            .changes = changes,
            .length = if (changes) changesLength(&self.prepared_numbers, &self.previous_numbers.?) else wholeLength(id.len),
        };
    }

    /// Adds an ID prepared at this state at the next position, or returns `DuplicateId` when this
    /// index already holds it and `LimitExceeded` when its table has no room for it within the
    /// search bound. Capacity comes first, so any failure but `LimitExceeded`, which ends the
    /// index's use, leaves it unchanged.
    pub fn add(self: *IdIndex, allocator: std.mem.Allocator, id: []const u8, prepared: Prepared) AddError!void {
        const position = self.count();
        std.debug.assert(prepared.position == position and position < std.math.maxInt(u32));
        // Capacity is checked inline first: growing is rare, and the calls cost more than an ID.
        if (self.encoded.capacity - self.encoded.items.len < prepared.length)
            try self.encoded.ensureUnusedCapacity(allocator, prepared.length);
        if (position % BLOCK == 0) try self.blocks.ensureUnusedCapacity(allocator, 1);
        try self.table.reserve(allocator);
        if (self.previous.capacity < id.len) try self.previous.ensureTotalCapacity(allocator, id.len);
        const longest = @max(self.longest, id.len);
        if (self.scratch.capacity < 2 * longest) {
            // A move loses the decoder's template.
            try self.scratch.ensureTotalCapacity(allocator, 2 * longest);
            self.decoded = null;
        }
        const room = switch (self.table.search(prepared.hash, Query{ .index = self, .id = id })) {
            .position => return error.DuplicateId,
            .crowded => return error.LimitExceeded,
            .room => |room| room,
        };
        self.table.take(room, prepared.hash, @intCast(position));

        if (position % BLOCK == 0) self.blocks.appendAssumeCapacity(self.encoded.items.len);
        if (prepared.changes) {
            const numbers = &self.prepared_numbers;
            const previous = &self.previous_numbers.?;
            self.encoded.appendAssumeCapacity(CHANGES);
            for (numbers.values[0..numbers.len], previous.values[0..numbers.len]) |value, before|
                appendVarint(&self.encoded, changeOf(value, before));
            previous.* = numbers.*;
        } else {
            self.encoded.appendAssumeCapacity(WHOLE);
            appendVarint(&self.encoded, id.len);
            self.encoded.appendSliceAssumeCapacity(id);
            self.previous_numbers = numbersOf(id);
        }
        self.previous.clearRetainingCapacity();
        self.previous.appendSliceAssumeCapacity(id);
        // The scratch regions are `longest` bytes each, so a longer ID moves the decoder's.
        if (longest != self.longest) self.decoded = null;
        self.longest = longest;
    }

    /// The IDs to make room for when an index of `held` is full and about `coming` more follow: at
    /// least an eighth of those it has, since each growth moves them all, and at most three times as
    /// many, since a guess that is too high is held for nothing.
    pub fn roomFor(held: usize, coming: u64) usize {
        return std.math.clamp(coming, held / 8, held * 3) + 8;
    }

    /// Makes room to find `more` IDs, when the caller can tell about how many are coming, so they
    /// are not moved again and again as the table grows. The failures are as in `add`.
    pub fn expect(self: *IdIndex, allocator: std.mem.Allocator, more: usize) error{ OutOfMemory, LimitExceeded }!void {
        try self.blocks.ensureTotalCapacityPrecise(allocator, (self.count() + more) / BLOCK + 1);
        try self.table.expect(allocator, self.count() + more);
    }

    /// Gives back the room left for more IDs, once all are added. `LimitExceeded` is as in `add`.
    pub fn trim(self: *IdIndex, allocator: std.mem.Allocator) error{LimitExceeded}!void {
        self.encoded.shrinkAndFree(allocator, self.encoded.items.len);
        self.blocks.shrinkAndFree(allocator, self.blocks.items.len);
        try self.table.trim(allocator);
    }

    /// Returns the position of an ID, or null when this index does not hold it.
    pub fn find(self: *IdIndex, id: []const u8) ?u32 {
        return switch (self.table.search(hashOf(id), Query{ .index = self, .id = id })) {
            .position => |position| position,
            else => null,
        };
    }

    /// Decodes the ID at a position into `out`, which holds at least `longest` bytes.
    pub fn idAt(self: *IdIndex, position: usize, out: []u8) []const u8 {
        std.debug.assert(position < self.count() and out.len >= self.longest);
        const template = self.scratch.allocatedSlice()[0..self.longest];
        var steps = position % BLOCK + 1;
        if (self.decoded != null and self.decoded.? <= position and self.decoded.? / BLOCK == position / BLOCK) {
            steps = position - self.decoded.?;
        } else {
            self.decoder = .{ .offset = self.blocks.items[position / BLOCK] };
        }
        for (0..steps) |_| self.decoder.step(self.encoded.items, template);
        self.decoded = position;
        return self.decoder.render(template, out);
    }

    /// Decodes the ID at a position into this index's scratch; valid until the next call that
    /// decodes or adds.
    pub fn get(self: *IdIndex, position: usize) []const u8 {
        return self.idAt(position, self.scratch.allocatedSlice()[self.longest..][0..self.longest]);
    }

    const Query = struct {
        index: *IdIndex,
        id: []const u8,

        pub fn eql(self: Query, position: u32) bool {
            return std.mem.eql(u8, self.id, self.index.get(position));
        }
    };
};

/// An ID's integers and where their digit runs start and end, in order.
const Numbers = struct { values: [MAX_NUMBERS]u64, starts: [MAX_NUMBERS]u32, ends: [MAX_NUMBERS]u32, len: usize };

// Decodes IDs one after another from a block start; `template` holds the last whole ID.
const Decoder = struct {
    offset: usize,
    template_len: usize = 0,
    numbers: ?Numbers = null,
    /// The template's own integers, so an unchanged one is copied instead of formatted.
    template_values: [MAX_NUMBERS]u64 = undefined,
    whole: bool = true,

    fn step(self: *Decoder, encoded: []const u8, template: []u8) void {
        const tag = encoded[self.offset];
        self.offset += 1;
        if (tag == WHOLE) {
            const len = readVarint(encoded, &self.offset);
            @memcpy(template[0..len], encoded[self.offset..][0..len]);
            self.offset += len;
            self.template_len = len;
            self.numbers = numbersOf(template[0..len]);
            if (self.numbers) |numbers| self.template_values = numbers.values;
            self.whole = true;
            return;
        }
        std.debug.assert(tag == CHANGES);
        const numbers = &self.numbers.?;
        for (numbers.values[0..numbers.len]) |*value| {
            const change = unzigzag(readVarint(encoded, &self.offset));
            value.* = @intCast(@as(i64, @intCast(value.*)) + change);
        }
        self.whole = false;
    }

    // Writes the current ID: the whole ID, or the template with its integers replaced.
    fn render(self: *const Decoder, template: []const u8, out: []u8) []const u8 {
        const text = template[0..self.template_len];
        if (self.whole) {
            @memcpy(out[0..text.len], text);
            return out[0..text.len];
        }
        const numbers = &self.numbers.?;
        var written: usize = 0;
        var from: usize = 0;
        // Unchanged integers keep their template digits, copied with the text around them.
        for (0..numbers.len) |k| {
            const value = numbers.values[k];
            if (value == self.template_values[k]) continue;
            const start = numbers.starts[k];
            @memcpy(out[written..][0 .. start - from], text[from..start]);
            written += start - from;
            written += writeDecimal(out[written..], value);
            from = numbers.ends[k];
        }
        @memcpy(out[written..][0 .. text.len - from], text[from..]);
        return out[0 .. written + text.len - from];
    }
};

// The integers of an ID, or null when it has more than MAX_NUMBERS, one longer than MAX_DIGITS,
// or one with a leading zero (which a decimal rendering would lose).
fn numbersOf(id: []const u8) ?Numbers {
    var numbers: Numbers = .{ .values = undefined, .starts = undefined, .ends = undefined, .len = 0 };
    var i: usize = 0;
    while (i < id.len) {
        if (!std.ascii.isDigit(id[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < id.len and std.ascii.isDigit(id[i])) i += 1;
        if (numbers.len == MAX_NUMBERS) return null;
        numbers.values[numbers.len] = parseRun(id[start..i]) orelse return null;
        numbers.starts[numbers.len] = @intCast(start);
        numbers.ends[numbers.len] = @intCast(i);
        numbers.len += 1;
    }
    return numbers;
}

// Whether `id` is `previous` with only its integers changed, filling them if so: the text
// between the previous ID's digit runs must recur unchanged, each run must be a storable integer,
// and nothing else may differ.
fn matchTemplate(previous: []const u8, previous_numbers: *const Numbers, id: []const u8, numbers: *Numbers) bool {
    if (previous.len == id.len) if (matchSameLength(previous, previous_numbers, id, numbers)) |matched| return matched;
    numbers.len = previous_numbers.len;
    var i: usize = 0;
    var j: usize = 0;
    for (0..previous_numbers.len) |k| {
        const text = previous[i..previous_numbers.starts[k]];
        if (id.len - j < text.len or !std.mem.eql(u8, id[j..][0..text.len], text)) return false;
        j += text.len;
        const start = j;
        while (j < id.len and std.ascii.isDigit(id[j])) j += 1;
        numbers.values[k] = parseRun(id[start..j]) orelse return false;
        numbers.starts[k] = @intCast(start);
        numbers.ends[k] = @intCast(j);
        i = previous_numbers.ends[k];
    }
    return std.mem.eql(u8, id[j..], previous[i..]);
}

// The common case, an ID as long as the previous one: when they differ only in digits, they share
// their digit runs, and only a run holding a difference is parsed again. Null when a non-digit
// differs, which matchTemplate's general walk decides.
fn matchSameLength(previous: []const u8, previous_numbers: *const Numbers, id: []const u8, numbers: *Numbers) ?bool {
    numbers.* = previous_numbers.*;
    var k: usize = 0;
    var from: usize = 0;
    while (firstDifference(previous, id, from)) |at| {
        if (!std.ascii.isDigit(previous[at]) or !std.ascii.isDigit(id[at])) return null;
        while (numbers.ends[k] <= at) k += 1;
        numbers.values[k] = parseRun(id[numbers.starts[k]..numbers.ends[k]]) orelse return false;
        from = numbers.ends[k];
    }
    return true;
}

// The first position at or after `from` where two equally long slices differ, 16 bytes at a time.
fn firstDifference(a: []const u8, b: []const u8, from: usize) ?usize {
    const Vector = @Vector(16, u8);
    var i = from;
    while (a.len - i >= 16) : (i += 16) {
        const mask: u16 = @bitCast(@as(Vector, a[i..][0..16].*) != @as(Vector, b[i..][0..16].*));
        if (mask != 0) return i + @ctz(mask);
    }
    if (i == a.len) return null;
    if (a.len >= 16) {
        // The last 16 bytes overlap what was compared; the shift drops those lanes.
        const last = a.len - 16;
        const mask: u16 = @bitCast(@as(Vector, a[last..][0..16].*) != @as(Vector, b[last..][0..16].*));
        const rest = mask >> @intCast(i - last);
        return if (rest != 0) i + @ctz(rest) else null;
    }
    while (i < a.len) : (i += 1) if (a[i] != b[i]) return i;
    return null;
}

// A digit run's value; null when it is empty, too long, has a leading zero, or holds a byte that
// is not a digit (matchSameLength passes the previous ID's run positions, which the new ID may
// fill with other bytes after its first changed digit).
fn parseRun(run: []const u8) ?u64 {
    if (run.len == 0 or run.len > MAX_DIGITS or (run.len > 1 and run[0] == '0')) return null;
    var value: u64 = 0;
    for (run) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
        value = value * 10 + (digit - '0');
    }
    return value;
}

fn changesLength(numbers: *const Numbers, previous: *const Numbers) usize {
    var length: usize = 1;
    for (numbers.values[0..numbers.len], previous.values[0..numbers.len]) |value, before|
        length += varintLength(changeOf(value, before));
    return length;
}

// Writes the digits straight into place, last first, once their count is known.
fn writeDecimal(out: []u8, value: u64) usize {
    var length: usize = 1;
    var bound: u64 = 10;
    while (length < 20 and value >= bound) : (length += 1) bound *%= 10;
    var rest = value;
    var i = length;
    while (i > 0) {
        i -= 1;
        out[i] = @intCast('0' + rest % 10);
        rest /= 10;
    }
    return length;
}

fn wholeLength(len: usize) usize {
    return 1 + varintLength(len) + len;
}

// An integer's change from the previous ID's, as it is stored: small for a small change either way.
inline fn changeOf(value: u64, before: u64) u64 {
    const change = @as(i64, @intCast(value)) - @as(i64, @intCast(before));
    return @bitCast((change << 1) ^ (change >> 63));
}

fn unzigzag(value: u64) i64 {
    return @as(i64, @bitCast(value >> 1)) ^ -@as(i64, @bitCast(value & 1));
}

fn varintLength(value: u64) usize {
    var rest = value;
    var length: usize = 1;
    while (rest >= 0x80) : (length += 1) rest >>= 7;
    return length;
}

fn appendVarint(list: *std.ArrayList(u8), value: u64) void {
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) list.appendAssumeCapacity(@as(u8, @truncate(rest)) | 0x80);
    list.appendAssumeCapacity(@intCast(rest));
}

fn readVarint(bytes: []const u8, offset: *usize) u64 {
    var value: u64 = 0;
    var shift: u6 = 0;
    while (true) : (shift += 7) {
        const byte = bytes[offset.*];
        offset.* += 1;
        value |= @as(u64, byte & 0x7f) << shift;
        if (byte < 0x80) return value;
    }
}

// --- Tests ---

fn expectRoundTrip(ids: []const []const u8) !void {
    const allocator = std.testing.allocator;
    var index: IdIndex = .{};
    defer index.deinit(allocator);
    for (ids, 0..) |id, position| {
        const before = index.encoded.items.len;
        const prepared = index.prepare(id);
        try index.add(allocator, id, prepared);
        try std.testing.expectEqual(prepared.length, index.encoded.items.len - before);
        try std.testing.expectEqual(@as(?u32, @intCast(position)), index.find(id));
    }
    const out = try allocator.alloc(u8, index.longest);
    defer allocator.free(out);
    for (ids, 0..) |id, position| {
        try std.testing.expectEqualStrings(id, index.idAt(position, out));
        try std.testing.expectEqualStrings(id, index.get(position));
        try std.testing.expectEqual(@as(?u32, @intCast(position)), index.find(id));
        try std.testing.expectError(error.DuplicateId, index.add(allocator, id, index.prepare(id)));
    }
    try index.trim(allocator);
    try std.testing.expectEqual(index.encoded.items.len, index.encoded.capacity);
    // In order, out of order, and backward, so the decoder is reused and restarted.
    for (ids, 0..) |id, position| try std.testing.expectEqualStrings(id, index.get(position));
    var position = ids.len;
    while (position > 0) {
        position -= 1;
        try std.testing.expectEqualStrings(ids[position], index.get(position));
        try std.testing.expectEqualStrings(ids[position / 2], index.get(position / 2));
    }
    try std.testing.expectEqual(ids.len, index.count());
    for (ids, 0..) |id, at| try std.testing.expectEqual(@as(?u32, @intCast(at)), index.find(id));
}

test "[edge] - [ID index]: gives back every ID exactly, whatever its digits" {
    try expectRoundTrip(&.{});
    try expectRoundTrip(&.{ "", "0", "1", "a", "a0", "a1" });
    // Templates that change mid-block, digit runs that cannot change, and runs at either end.
    try expectRoundTrip(&.{
        "controllerType=0 controllerNumber=1 scan=1",
        "controllerType=0 controllerNumber=1 scan=2",
        "controllerType=0 controllerNumber=1 scan=10",
        "controllerType=0 controllerNumber=1 scan=9",
        "scan=007",
        "scan=008",
        "scan=9",
        "scan=10",
        "12345678901234567890",
        "12345678901234567891",
        "123456789012345678",
        "123456789012345679",
        // Nineteen digits stay text: neighbours this long can differ by more than an i64 holds.
        "9999999999999999999",
        "1000000000000000000",
        "999999999999999999",
        "100000000000000000",
        "0",
        "1 2 3 4 5 6 7 8",
        "1 2 3 4 5 6 7 9",
        "1 2 3 4 5 6 7 8 9",
        "1 2 3 4 5 6 7 8 10",
        "merged=0 frame=1 scanStart=0 scanEnd=927",
        "merged=1 frame=2 scanStart=30 scanEnd=70",
        "merged=2 frame=2 scanStart=85 scanEnd=125",
        // Equally long neighbours: digits that change in several runs, across 16-byte steps, to a
        // leading zero, and non-digits that move.
        "merged=10 frame=11 scanStart=30 scanEnd=70",
        "merged=11 frame=11 scanStart=31 scanEnd=71",
        "merged=11 frame=12 scanStart=31 scanEnd=79",
        "scan=20",
        "scan=09",
        "a1b22",
        "a12b2",
        "a12b3",
        "x\xffy1",
        "x\xffy2",
        "9a",
        "10a",
        "a9b",
        "a10b",
        "a",
        "",
        // Equally long neighbours whose first difference is a digit but whose run turns to other
        // bytes after it: stored whole, not parsed as digits.
        "9355",
        "5.a6",
        "1000 scan",
        "2a00 scan",
        "scan=12345",
        "scan=2x345",
    });
}

test "[property] - [ID index]: keeps sequential IDs across many blocks and in both directions" {
    const allocator = std.testing.allocator;
    var ids: std.ArrayList([]const u8) = .empty;
    defer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }
    var state: u64 = 0x2545f4914f6cdd1d;
    for (0..1000) |i| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        const jump = state >> 54;
        const id = switch (i % 4) {
            0 => try std.fmt.allocPrint(allocator, "sample=1 period=1 cycle={d} experiment={d}", .{ i / 4, jump % 40 }),
            1 => try std.fmt.allocPrint(allocator, "merged={d} frame={d} scanStart={d} scanEnd={d}", .{ i, i / 3, jump, jump + 40 }),
            2 => try std.fmt.allocPrint(allocator, "scan={d}", .{999_999_999_999_999_999 - i}),
            else => try std.fmt.allocPrint(allocator, "index={d}", .{i}),
        };
        try ids.append(allocator, id);
    }
    // Interleaved styles change template at every ID; one style throughout changes only integers.
    try expectRoundTrip(ids.items);
    var sequential: std.ArrayList([]const u8) = .empty;
    defer sequential.deinit(allocator);
    for (ids.items, 0..) |id, i| if (i % 4 == 1) try sequential.append(allocator, id);
    try expectRoundTrip(sequential.items);
}

test "[property] - [ID index]: gives back equally long neighbours whose digit runs change in several bytes" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x1d1d_0001);
    const random = prng.random();
    const alphabet = "0123456789012345678901234567890123456789.a =";
    for (0..300) |_| {
        var index: IdIndex = .{};
        defer index.deinit(allocator);
        var ids: std.ArrayList([]u8) = .empty;
        defer {
            for (ids.items) |id| allocator.free(id);
            ids.deinit(allocator);
        }
        var current: [12]u8 = undefined;
        for (&current) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        for (0..64) |_| {
            for (0..1 + random.uintLessThan(usize, 4)) |_| current[random.uintLessThan(usize, current.len)] = alphabet[random.uintLessThan(usize, alphabet.len)];
            if (index.find(&current) != null) continue;
            try index.add(allocator, &current, index.prepare(&current));
            try ids.append(allocator, try allocator.dupe(u8, &current));
        }
        for (ids.items, 0..) |id, position| {
            try std.testing.expectEqualStrings(id, index.get(position));
            try std.testing.expectEqual(@as(?u32, @intCast(position)), index.find(id));
        }
    }
}

test "[unit] - [ID index]: makes room for the IDs to come, within a part and a multiple of those it has" {
    for ([_][3]u64{ .{ 0, 0, 8 }, .{ 0, 1000, 8 }, .{ 800, 0, 108 }, .{ 800, 500, 508 }, .{ 800, 1 << 60, 2408 } }) |case|
        try std.testing.expectEqual(@as(usize, @intCast(case[2])), IdIndex.roomFor(@intCast(case[0]), case[1]));
}

test "[edge] - [ID index]: tells IDs apart when their stored hashes collide" {
    const allocator = std.testing.allocator;
    // Among this many IDs some 32-bit hashes collide; each must still be its own entry.
    const count = 200_000;
    var index: IdIndex = .{};
    defer index.deinit(allocator);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(allocator);
    var collisions: usize = 0;
    var buffer: [64]u8 = undefined;
    for (0..count) |i| {
        const id = try std.fmt.bufPrint(&buffer, "controllerType=0 controllerNumber=1 scan={d}", .{i});
        if ((try seen.getOrPut(allocator, hashOf(id))).found_existing) collisions += 1;
        try index.add(allocator, id, index.prepare(id));
    }
    try std.testing.expect(collisions > 0);
    for (0..count) |i| {
        const id = try std.fmt.bufPrint(&buffer, "controllerType=0 controllerNumber=1 scan={d}", .{i});
        try std.testing.expectEqual(@as(?u32, @intCast(i)), index.find(id));
    }
    try std.testing.expectEqual(null, index.find("controllerType=0 controllerNumber=1 scan=200000"));
    // A changes record is a tag and one byte per unchanged or stepped integer, here 4 bytes, and
    // every 16th ID is whole: under 7 bytes an ID where each is 45 to 48.
    try std.testing.expect(index.encoded.items.len < count * 7);
}

// A byte of a generated ID: digits most often, so IDs share templates and integers change,
// overflow, and gain zeros.
fn idByte(random: std.Random) u8 {
    return switch (random.uintLessThan(u8, 19)) {
        0...11 => random.intRangeAtMost(u8, '0', '9'),
        12, 13 => '=',
        14, 15 => ' ',
        16, 17 => random.intRangeAtMost(u8, 'a', 'c'),
        else => random.int(u8),
    };
}

fn idsAgainstReference(random: std.Random) !void {
    const allocator = std.testing.allocator;
    var index: IdIndex = .{};
    defer index.deinit(allocator);
    // The IDs added, in order, and every ID seen, so each add's outcome is known beforehand.
    var added: std.ArrayList([]u8) = .empty;
    defer {
        for (added.items) |id| allocator.free(id);
        added.deinit(allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var buffer: [24]u8 = undefined;
    // About 40 IDs a run, at most 400.
    while (added.items.len < 400 and random.uintLessThan(u8, 41) != 0) {
        // Three times in four a small change to the last ID, as consecutive mzML IDs are.
        const len = if (added.items.len != 0 and random.uintLessThan(u8, 4) != 0) len: {
            const last = added.items[added.items.len - 1];
            @memcpy(buffer[0..last.len], last);
            // One to four bytes, so a changed digit can sit beside other changed bytes in its run.
            for (0..1 + random.uintLessThan(usize, 4)) |_| buffer[random.uintLessThan(usize, last.len + 1) -| 1] = idByte(random);
            break :len last.len;
        } else len: {
            const len = random.uintAtMost(usize, buffer.len);
            for (buffer[0..len]) |*byte| byte.* = idByte(random);
            break :len len;
        };
        const id = buffer[0..len];
        const before = index.encoded.items.len;
        const prepared = index.prepare(id);
        if (seen.contains(id)) {
            try std.testing.expectError(error.DuplicateId, index.add(allocator, id, prepared));
            continue;
        }
        try index.add(allocator, id, prepared);
        try std.testing.expectEqual(prepared.length, index.encoded.items.len - before);
        try added.ensureUnusedCapacity(allocator, 1);
        try seen.ensureUnusedCapacity(allocator, 1);
        const copy = try allocator.dupe(u8, id);
        added.appendAssumeCapacity(copy);
        seen.putAssumeCapacity(copy, {});
    }
    for (added.items, 0..) |id, position| {
        try std.testing.expectEqualStrings(id, index.get(position));
        try std.testing.expectEqual(@as(?u32, @intCast(position)), index.find(id));
    }
}

test "[fuzz] - [ID index]: stores any IDs exactly and finds each, rejecting exactly the repeats" {
    // Under the fuzzer, its input seeds the generator the IDs are drawn from.
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var prng = std.Random.DefaultPrng.init(smith.value(u64));
            try idsAgainstReference(prng.random());
        }
    }.run, .{});
    // Zig 0.16.0 does not build tests in fuzz mode, so ordinary runs draw from the test seed.
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    for (0..300) |_| try idsAgainstReference(prng.random());
}

test "[failure] - [ID index]: leaves the index unchanged when adding fails" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var index: IdIndex = .{};
            defer index.deinit(allocator);
            for ([_][]const u8{ "scan=1", "scan=2", "a long ID that grows the scratch", "scan=3" }) |id|
                try index.add(allocator, id, index.prepare(id));
            try std.testing.expectError(error.DuplicateId, index.add(allocator, "scan=2", index.prepare("scan=2")));
            try std.testing.expectEqualStrings("scan=3", index.get(3));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
