//! One MGF block's lines as written, and the values read from them on request. A `Block` borrows
//! its bytes and param table from whoever made it (the reader until its next call, or an owned
//! block from the index); the header and the trailer are blocks without `BEGIN IONS` and `END IONS`.
//!
//! A block keeps its bytes, a table of its params, and the byte range of its peak lines, so memory
//! is its text and 28 bytes a param; lines are found again when they are walked. Every accessor
//! parses the kept text when called. A value that does not parse is `error.InvalidValue` (or
//! `error.Overflow` for a finite number too large), and the block saves a `Diagnostic` naming the
//! line; the first one sticks.
//!
//! A line ends at LF, at CR LF, or at a CR that no LF follows. `Builder`, `nextLine`, and
//! `classify` are internal: the reader and the index build blocks with them, so both read a block's
//! bytes alike.

const std = @import("std");
const decimal = @import("decimal.zig");
const Diagnostic = @import("diagnostic.zig");

/// Leading and trailing bytes ignored when a line is classified or a key or value is read.
pub const WHITESPACE = " \t\r\x0b\x0c";

pub const Kind = enum { begin, end, blank, comment, peak, param, other };

pub const ValueError = error{ InvalidValue, Overflow };
pub const PeakError = ValueError || error{OutputTooSmall};

pub const Line = struct {
    kind: Kind,
    /// The line as written, without its line ending.
    text: []const u8,
    /// Counted from 1 in the input.
    number: u64,
    /// The byte offset of the line's text in the input.
    offset: u64,

    /// The text before the first `=`, trimmed; null for a line that is not a param.
    pub fn key(self: Line) ?[]const u8 {
        if (self.kind != .param) return null;
        const at = std.mem.indexOfScalar(u8, self.text, '=').?;
        return std.mem.trim(u8, self.text[0..at], WHITESPACE);
    }

    /// The text after the first `=`, trimmed; null for a line that is not a param.
    pub fn value(self: Line) ?[]const u8 {
        if (self.kind != .param) return null;
        const at = std.mem.indexOfScalar(u8, self.text, '=').?;
        return std.mem.trim(u8, self.text[at + 1 ..], WHITESPACE);
    }
};

pub const Precursor = struct { mz: f64, intensity: ?f64, charge: ?i32 };

pub fn Range(comptime T: type) type {
    return struct { start: T, end: T };
}

/// The caller's peak storage, filled in line order. `charge` is optional; a peak without a third
/// column gives 0.
pub const PeakOutput = struct { mz: []f64, intensity: []f64, charge: ?[]i32 = null };

/// Where one param sits in the block's bytes. Internal: the builder makes the table.
pub const Param = struct {
    /// The line's index in the block.
    line: u32,
    text_start: u32,
    text_len: u32,
    key_start: u32,
    key_len: u32,
    value_start: u32,
    value_len: u32,
};

const Block = @This();

bytes: []const u8,
params: []const Param,
line_count: usize,
peak_count: usize,
/// The byte range from the first peak line's start to the last one's end, and the first one's index.
peak_start: u32 = 0,
peak_end: u32 = 0,
peak_line: u32 = 0,
/// Whether a line other than a peak or a blank sits among the peak lines.
peaks_mixed: bool = false,
/// Whether this is a block (it holds `BEGIN IONS`), not the header or the trailer.
ions: bool = false,
/// The input line number of the first line.
first_line: u64,
/// The input byte offset of `bytes[0]`.
offset: u64,
failure: ?Diagnostic = null,

pub fn lineCount(self: *const Block) usize {
    return self.line_count;
}

/// The number of `peak` lines.
pub fn peakCount(self: *const Block) usize {
    return self.peak_count;
}

/// The first failure an accessor saved on this block.
pub fn diagnostic(self: *const Block) ?Diagnostic {
    return self.failure;
}

/// Every line in order, with its kind, text, number, and offset.
pub fn lines(self: *const Block) LineIterator {
    return .{ .block = self };
}

pub const LineIterator = struct {
    block: *const Block,
    position: usize = 0,
    index: usize = 0,
    in_block: bool = false,

    pub fn next(self: *LineIterator) ?Line {
        const bytes = self.block.bytes;
        if (self.position >= bytes.len) return null;
        const start = self.position;
        const end = nextLine(bytes, start);
        self.position = end.next;
        var text_start = start;
        if (start == 0 and self.block.offset == 0 and std.mem.startsWith(u8, bytes[0..end.text_end], BOM)) text_start = BOM.len;
        const text = bytes[text_start..end.text_end];
        const kind = classify(text, self.in_block);
        if (kind == .begin) self.in_block = true;
        defer self.index += 1;
        return .{ .kind = kind, .text = text, .number = self.block.first_line + self.index, .offset = self.block.offset + text_start };
    }
};

fn paramLine(self: *const Block, param: Param) Line {
    return .{
        .kind = .param,
        .text = self.bytes[param.text_start..][0..param.text_len],
        .number = self.first_line + param.line,
        .offset = self.offset + param.text_start,
    };
}

/// The value of the first param whose key equals `name` without regard to case. Params on lines
/// before `BEGIN IONS`, which belong to this block, count; this applies to every accessor below.
pub fn get(self: *const Block, name: []const u8) ?[]const u8 {
    for (self.params) |param| {
        if (std.ascii.eqlIgnoreCase(self.bytes[param.key_start..][0..param.key_len], name))
            return self.bytes[param.value_start..][0..param.value_len];
    }
    return null;
}

/// Every param whose key equals `name` without regard to case, in order.
pub fn getAll(self: *const Block, name: []const u8) ParamIterator {
    return .{ .block = self, .name = name };
}

/// Every param in order.
pub fn allParams(self: *const Block) ParamIterator {
    return .{ .block = self, .name = null };
}

pub const ParamIterator = struct {
    block: *const Block,
    name: ?[]const u8,
    index: usize = 0,

    pub fn next(self: *ParamIterator) ?Line {
        while (self.index < self.block.params.len) {
            const param = self.block.params[self.index];
            self.index += 1;
            if (self.name) |name| if (!std.ascii.eqlIgnoreCase(self.block.bytes[param.key_start..][0..param.key_len], name)) continue;
            return self.block.paramLine(param);
        }
        return null;
    }
};

pub fn title(self: *const Block) ?[]const u8 {
    return self.get("TITLE");
}

/// The PEPMASS lines as precursors, in order.
pub fn precursors(self: *Block) PrecursorIterator {
    return .{ .block = self, .params = self.getAll("PEPMASS") };
}

pub const PrecursorIterator = struct {
    block: *Block,
    params: ParamIterator,

    /// `mz [intensity [charge]]`; further tokens are ignored. An empty PEPMASS is InvalidValue.
    pub fn next(self: *PrecursorIterator) ValueError!?Precursor {
        const found = self.params.next() orelse return null;
        var tokens = std.mem.tokenizeAny(u8, found.value().?, WHITESPACE);
        const mz_text = tokens.next() orelse return self.block.fail(found, error.InvalidValue, .pepmass);
        const mz = decimal.parse(mz_text) catch |err| return self.block.fail(found, err, .pepmass);
        var intensity: ?f64 = null;
        if (tokens.next()) |text| intensity = decimal.parse(text) catch |err| return self.block.fail(found, err, .pepmass);
        var charge: ?i32 = null;
        if (tokens.next()) |text| charge = parseCharge(text) catch |err| return self.block.fail(found, err, .pepmass);
        return .{ .mz = mz, .intensity = intensity, .charge = charge };
    }
};

/// CHARGE's items into `buffer`, returning the filled prefix; null when CHARGE is absent or empty.
pub fn charges(self: *Block, buffer: []i32) PeakError!?[]i32 {
    var params = self.getAll("CHARGE");
    const found = params.next() orelse return null;
    var tokens = std.mem.tokenizeAny(u8, found.value().?, WHITESPACE ++ ",");
    var count: usize = 0;
    while (tokens.next()) |token| {
        if (std.ascii.eqlIgnoreCase(token, "and")) continue;
        const value = parseCharge(token) catch |err| return self.fail(found, err, .charge);
        if (count == buffer.len) return self.fail(found, error.OutputTooSmall, .charge);
        buffer[count] = value;
        count += 1;
    }
    if (count == 0) return if (found.value().?.len == 0) null else self.fail(found, error.InvalidValue, .charge);
    return buffer[0..count];
}

/// RTINSECONDS when it is one number; null when absent or empty.
pub fn retentionTime(self: *Block) ValueError!?f64 {
    var params = self.getAll("RTINSECONDS");
    const found = params.next() orelse return null;
    const text = found.value().?;
    if (text.len == 0) return null;
    return decimal.parse(text) catch |err| self.fail(found, err, .rtinseconds);
}

/// RTINSECONDS's values and ranges; null when absent or empty.
pub fn retentionTimes(self: *Block) ?RangeIterator(f64) {
    return self.ranges(f64, "RTINSECONDS", .rtinseconds);
}

/// SCANS's values and ranges; null when absent or empty.
pub fn scans(self: *Block) ?RangeIterator(u64) {
    return self.ranges(u64, "SCANS", .scans);
}

fn ranges(self: *Block, comptime T: type, name: []const u8, field: Diagnostic.Field) ?RangeIterator(T) {
    var params = self.getAll(name);
    const found = params.next() orelse return null;
    if (found.value().?.len == 0) return null;
    return .{ .block = self, .found = found, .field = field, .items = std.mem.splitScalar(u8, found.value().?, ',') };
}

pub fn RangeIterator(comptime T: type) type {
    return struct {
        block: *Block,
        found: Line,
        field: Diagnostic.Field,
        items: std.mem.SplitIterator(u8, .scalar),

        pub fn next(self: *@This()) ValueError!?Range(T) {
            const raw = self.items.next() orelse return null;
            const item = std.mem.trim(u8, raw, WHITESPACE);
            const split = rangeSeparator(item);
            const start_text = std.mem.trim(u8, if (split) |at| item[0..at] else item, WHITESPACE);
            const start = parse(T, start_text) catch |err| return self.block.fail(self.found, err, self.field);
            var end = start;
            if (split) |at| end = parse(T, std.mem.trim(u8, item[at + 1 ..], WHITESPACE)) catch |err| return self.block.fail(self.found, err, self.field);
            // A range runs forward between finite values; a reversed one (`97-95`) or one with NaN or
            // an infinity has no reading.
            if (T == f64 and (!std.math.isFinite(start) or !std.math.isFinite(end))) return self.block.fail(self.found, error.InvalidValue, self.field);
            if (end < start) return self.block.fail(self.found, error.InvalidValue, self.field);
            return .{ .start = start, .end = end };
        }
    };
}

/// Fills `output` with the peaks in line order and returns the count. A line with one number has
/// no intensity (InvalidValue); a third column is read as a charge only when charges are asked for;
/// columns after it are ignored.
pub fn readPeaks(self: *Block, output: PeakOutput) PeakError!usize {
    const count = self.peak_count;
    if (output.mz.len < count or output.intensity.len < count or (output.charge != null and output.charge.?.len < count)) {
        self.record(.{ .id = Diagnostic.idOf(error.OutputTooSmall), .code = error.OutputTooSmall, .operation = .interpret, .detail = .{ .field = .peak } });
        return error.OutputTooSmall;
    }
    const bytes = self.bytes[0..self.peak_end];
    var position: usize = self.peak_start;
    var index: usize = self.peak_line;
    var filled: usize = 0;
    while (position < bytes.len) : (index += 1) {
        const start = position;
        const end = nextLine(bytes, start);
        position = end.next;
        const text = bytes[start..end.text_end];
        const kind: Kind = if (self.peaks_mixed) classify(text, true) else if (isBlank(text)) .blank else .peak;
        if (kind != .peak) continue;
        var cursor: usize = 0;
        const mz_text = nextToken(text, &cursor) orelse return self.failLine(index, start, error.InvalidValue);
        const intensity_text = nextToken(text, &cursor) orelse return self.failLine(index, start, error.InvalidValue);
        output.mz[filled] = decimal.parse(mz_text) catch |err| return self.failLine(index, start, err);
        output.intensity[filled] = decimal.parse(intensity_text) catch |err| return self.failLine(index, start, err);
        if (output.charge) |charge| {
            charge[filled] = 0;
            if (nextToken(text, &cursor)) |charge_text| charge[filled] = parseCharge(charge_text) catch |err| return self.failLine(index, start, err);
        }
        filled += 1;
    }
    std.debug.assert(filled == count);
    return filled;
}

fn failLine(self: *Block, index: usize, start: usize, err: anytype) @TypeOf(err) {
    self.record(.{ .id = Diagnostic.idOf(err), .code = err, .operation = .interpret, .line = self.first_line + index, .offset = self.offset + start, .detail = .{ .field = .peak } });
    return err;
}

fn fail(self: *Block, found: Line, err: anytype, field: Diagnostic.Field) @TypeOf(err) {
    self.record(.{ .id = Diagnostic.idOf(err), .code = err, .operation = .interpret, .line = found.number, .offset = found.offset, .detail = .{ .field = field } });
    return err;
}

fn record(self: *Block, report: Diagnostic) void {
    if (self.failure == null) self.failure = report;
}

inline fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == 0x0b or byte == 0x0c;
}

fn isBlank(text: []const u8) bool {
    for (text) |byte| if (!isSpace(byte)) return false;
    return true;
}

// The next white-space-separated token from `cursor`, or null at the end.
fn nextToken(text: []const u8, cursor: *usize) ?[]const u8 {
    var position = cursor.*;
    while (position < text.len and isSpace(text[position])) position += 1;
    if (position == text.len) {
        cursor.* = position;
        return null;
    }
    const start = position;
    while (position < text.len and !isSpace(text[position])) position += 1;
    cursor.* = position;
    return text[start..position];
}

pub const BOM = "\xEF\xBB\xBF";

/// Classifies one line's text. Inside a block, a line that is not a marker, blank, comment, or
/// param is a peak, so no line there is passed over; outside one, such a line (a peptide mass
/// fingerprint or sequence query, or stray text) is `other`, kept and never read as a peak.
pub fn classify(text: []const u8, in_block: bool) Kind {
    var first: usize = 0;
    while (first < text.len and isSpace(text[first])) first += 1;
    if (first == text.len) return .blank;
    switch (text[first]) {
        '0'...'9', '+', '-', '.' => return if (in_block) .peak else .other,
        '#', ';', '!', '/' => return .comment,
        'B', 'b', 'E', 'e' => {
            const trimmed = std.mem.trimEnd(u8, text[first..], WHITESPACE);
            if (std.ascii.eqlIgnoreCase(trimmed, "BEGIN IONS")) return .begin;
            if (std.ascii.eqlIgnoreCase(trimmed, "END IONS")) return .end;
        },
        else => {},
    }
    if (std.mem.indexOfScalar(u8, text[first..], '=') != null) return .param;
    return if (in_block) .peak else .other;
}

pub const LineEnd = struct { text_end: usize, next: usize };

/// Where the line starting at `start` ends in complete `bytes`: its text ends before LF, CR LF, or a
/// lone CR, or at the end of `bytes`.
pub fn nextLine(bytes: []const u8, start: usize) LineEnd {
    const at = findBreak(bytes, start) orelse return .{ .text_end = bytes.len, .next = bytes.len };
    if (bytes[at] == '\r' and at + 1 < bytes.len and bytes[at + 1] == '\n') return .{ .text_end = at, .next = at + 2 };
    return .{ .text_end = at, .next = at + 1 };
}

/// The first LF or CR at or after `start`, eight bytes a step.
pub fn findBreak(bytes: []const u8, start: usize) ?usize {
    const ones: u64 = 0x0101010101010101;
    const highs: u64 = 0x8080808080808080;
    var position = start;
    while (position + 8 <= bytes.len) : (position += 8) {
        const word = std.mem.readInt(u64, bytes[position..][0..8], .little);
        const lf = word ^ (ones * '\n');
        const cr = word ^ (ones * '\r');
        const found = ((lf -% ones) & ~lf | (cr -% ones) & ~cr) & highs;
        if (found != 0) return position + @ctz(found) / 8;
    }
    while (position < bytes.len) : (position += 1) {
        if (bytes[position] == '\n' or bytes[position] == '\r') return position;
    }
    return null;
}

/// Builds a block's param table and peak range one line at a time; the reader and the index feed it
/// the same lines, so both make the same block.
pub const Builder = struct {
    in_block: bool,
    began: bool = false,
    lines: u32 = 0,
    /// The index of the `BEGIN IONS` line and where its text starts.
    begin_line: u32 = 0,
    begin_start: u32 = 0,
    peaks: usize = 0,
    peak_start: u32 = 0,
    peak_end: u32 = 0,
    peak_line: u32 = 0,
    mixed: bool = false,

    pub fn init(in_block: bool) Builder {
        return .{ .in_block = in_block };
    }

    /// Classifies one line whose text starts at `text_start` in the block's bytes and whose bytes
    /// end at `line_end`, adding a param to `params`.
    pub fn add(self: *Builder, allocator: std.mem.Allocator, params: *std.ArrayList(Param), text: []const u8, text_start: u32, line_end: u32) error{OutOfMemory}!Kind {
        const kind = classify(text, self.in_block);
        const index = self.lines;
        self.lines += 1;
        switch (kind) {
            .begin => {
                self.in_block = true;
                self.began = true;
                self.begin_line = index;
                self.begin_start = text_start;
            },
            .peak => {
                if (self.peaks == 0) {
                    self.peak_start = text_start;
                    self.peak_line = index;
                }
                self.peaks += 1;
                self.peak_end = line_end;
            },
            .blank, .end => {},
            .param => {
                const at = std.mem.indexOfScalar(u8, text, '=').?;
                const key = trimRange(text, 0, at);
                const value = trimRange(text, at + 1, text.len);
                try params.append(allocator, .{
                    .line = index,
                    .text_start = text_start,
                    .text_len = @intCast(text.len),
                    .key_start = text_start + key.start,
                    .key_len = key.len,
                    .value_start = text_start + value.start,
                    .value_len = value.len,
                });
                if (self.peaks != 0) self.mixed = true;
            },
            .comment, .other => if (self.peaks != 0) {
                self.mixed = true;
            },
        }
        return kind;
    }

    pub fn block(self: *const Builder, bytes: []const u8, params: []const Param, first_line: u64, offset: u64) Block {
        return .{
            .bytes = bytes,
            .params = params,
            .line_count = self.lines,
            .peak_count = self.peaks,
            .peak_start = self.peak_start,
            .peak_end = self.peak_end,
            .peak_line = self.peak_line,
            .peaks_mixed = self.mixed,
            .ions = self.began,
            .first_line = first_line,
            .offset = offset,
        };
    }
};

fn trimRange(text: []const u8, from: usize, to: usize) struct { start: u32, len: u32 } {
    var start = from;
    var end = to;
    while (start < end and isSpace(text[start])) start += 1;
    while (end > start and isSpace(text[end - 1])) end -= 1;
    return .{ .start = @intCast(start), .len = @intCast(end - start) };
}

fn parse(comptime T: type, text: []const u8) ValueError!T {
    if (T == f64) return decimal.parse(text);
    if (text.len == 0) return error.InvalidValue;
    const digits = if (text[0] == '+') text[1..] else text;
    if (digits.len == 0) return error.InvalidValue;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidValue;
    return std.fmt.parseInt(T, digits, 10) catch error.Overflow;
}

/// One charge: an unsigned integer with an optional sign before or after it. A sign before the
/// number wins (`-2+` is -2); no sign is positive.
pub fn parseCharge(text: []const u8) ValueError!i32 {
    var digits = text;
    var negative = false;
    var leading = false;
    if (digits.len != 0 and (digits[0] == '+' or digits[0] == '-')) {
        negative = digits[0] == '-';
        leading = true;
        digits = digits[1..];
    }
    if (digits.len != 0 and (digits[digits.len - 1] == '+' or digits[digits.len - 1] == '-')) {
        if (!leading) negative = digits[digits.len - 1] == '-';
        digits = digits[0 .. digits.len - 1];
    }
    if (digits.len == 0) return error.InvalidValue;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidValue;
    const magnitude = std.fmt.parseInt(i32, digits, 10) catch return error.Overflow;
    return if (negative) -magnitude else magnitude;
}

/// The first `-` that follows a digit or `.`: a `-` at the start is a sign, one after `e` or `E`
/// an exponent's.
fn rangeSeparator(item: []const u8) ?usize {
    var at: usize = 1;
    while (at < item.len) : (at += 1) {
        if (item[at] != '-') continue;
        const before = item[at - 1];
        if (std.ascii.isDigit(before) or before == '.') return at;
    }
    return null;
}

// --- Tests ---

test "[unit] - [MGF block]: a param costs the 28 bytes the documents state" {
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(Param));
}

test "[unit] - [MGF block]: classifies lines" {
    try std.testing.expectEqual(Kind.begin, classify("  begin ions\r", false));
    try std.testing.expectEqual(Kind.other, classify("BEGIN IONSX", false));
    try std.testing.expectEqual(Kind.param, classify("BEGIN IONS=1", false));
    try std.testing.expectEqual(Kind.peak, classify("NaN 100", true));
    try std.testing.expectEqual(Kind.other, classify("NaN 100", false));
    try std.testing.expectEqual(Kind.param, classify("TITLE=SCAN=1", true));
    try std.testing.expectEqual(Kind.peak, classify("-5 3", true));
    try std.testing.expectEqual(Kind.other, classify("500 9", false));
    try std.testing.expectEqual(Kind.comment, classify("# x=1", true));
    try std.testing.expectEqual(Kind.blank, classify(" \t\x0b", true));
}

test "[property] - [MGF block]: finds line breaks across word boundaries" {
    const text = "0123456\n89\r\nabcdefghijklmno\rq";
    try std.testing.expectEqual(LineEnd{ .text_end = 7, .next = 8 }, nextLine(text, 0));
    try std.testing.expectEqual(LineEnd{ .text_end = 10, .next = 12 }, nextLine(text, 8));
    try std.testing.expectEqual(LineEnd{ .text_end = 27, .next = 28 }, nextLine(text, 12));
    try std.testing.expectEqual(LineEnd{ .text_end = 29, .next = 29 }, nextLine(text, 28));
    var prng = std.Random.DefaultPrng.init(7);
    var bytes: [97]u8 = undefined;
    for (0..2000) |_| {
        for (&bytes) |*byte| byte.* = prng.random().uintLessThan(u8, 20);
        for (0..bytes.len) |start| {
            var expected: ?usize = null;
            for (bytes[start..], start..) |byte, at| if (byte == '\n' or byte == '\r') {
                expected = at;
                break;
            };
            try std.testing.expectEqual(expected, findBreak(&bytes, start));
        }
    }
}

test "[unit] - [MGF block]: splits ranges after a digit or a point" {
    try std.testing.expectEqual(@as(?usize, 2), rangeSeparator("-5-3"));
    try std.testing.expectEqual(@as(?usize, 4), rangeSeparator("1e-2-3e-1"));
    try std.testing.expectEqual(@as(?usize, null), rangeSeparator("-5"));
    try std.testing.expectEqual(@as(?usize, null), rangeSeparator("1e-5"));
}
