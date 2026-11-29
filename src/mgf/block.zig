//! One MGF block's lines as written, and the values read from them on request. A `Block` borrows
//! its bytes and line table from whoever made it (the reader until its next call, or an owned block
//! from the index); the header and the trailer are blocks without `BEGIN IONS` and `END IONS`.
//!
//! Every accessor parses the kept text when called. A value that does not parse is
//! `error.InvalidValue` (or `error.Overflow` for a finite number too large), and the block saves a
//! `Diagnostic` naming the line; the first one sticks.

const std = @import("std");
const number = @import("../number.zig");
const Diagnostic = @import("diagnostic.zig");

/// Leading and trailing bytes ignored when a line is classified or a key or value is read.
pub const WHITESPACE = " \t\r\x0b\x0c";

pub const Kind = enum { begin, end, blank, comment, peak, param, other };

/// Where one line's text sits in the block's bytes (line ending excluded), and its kind. Internal:
/// the reader builds the table.
pub const Span = struct { start: u32, len: u32, kind: Kind };

pub const ValueError = error{ InvalidValue, Overflow };
pub const PeakError = ValueError || error{OutputTooSmall};

pub const Line = struct {
    kind: Kind,
    /// The line as written, without its line ending.
    text: []const u8,
    /// Counted from 1 in the input.
    number: u64,
    /// The byte offset of the line's start in the input.
    offset: u64,

    /// The text before the first `=`, trimmed; null for a line that is not a param.
    pub fn key(self: Line) ?[]const u8 {
        if (self.kind != .param) return null;
        return keyOf(self.text);
    }

    /// The text after the first `=`, trimmed; null for a line that is not a param.
    pub fn value(self: Line) ?[]const u8 {
        if (self.kind != .param) return null;
        return valueOf(self.text);
    }
};

pub const Precursor = struct { mz: f64, intensity: ?f64, charge: ?i32 };

pub fn Range(comptime T: type) type {
    return struct { start: T, end: T };
}

/// The caller's peak storage, filled in line order. `charge` is optional; a peak without a third
/// column gives 0.
pub const PeakOutput = struct { mz: []f64, intensity: []f64, charge: ?[]i32 = null };

const Block = @This();

bytes: []const u8,
spans: []const Span,
peak_count: usize,
/// The input line number of the first line.
first_line: u64,
/// The input byte offset of `bytes[0]`.
offset: u64,
failure: ?Diagnostic = null,

pub fn lineCount(self: *const Block) usize {
    return self.spans.len;
}

pub fn line(self: *const Block, index: usize) Line {
    const span = self.spans[index];
    return .{
        .kind = span.kind,
        .text = self.bytes[span.start..][0..span.len],
        .number = self.first_line + index,
        .offset = self.offset + span.start,
    };
}

/// The number of `peak` lines.
pub fn peakCount(self: *const Block) usize {
    return self.peak_count;
}

/// The first failure an accessor saved on this block.
pub fn diagnostic(self: *const Block) ?Diagnostic {
    return self.failure;
}

/// The value of the first param whose key equals `name` without regard to case.
pub fn get(self: *const Block, name: []const u8) ?[]const u8 {
    var params = self.getAll(name);
    return if (params.next()) |found| found.value().? else null;
}

/// Every param whose key equals `name` without regard to case, in order.
pub fn getAll(self: *const Block, name: []const u8) ParamIterator {
    return .{ .block = self, .name = name };
}

pub const ParamIterator = struct {
    block: *const Block,
    name: []const u8,
    index: usize = 0,

    pub fn next(self: *ParamIterator) ?Line {
        while (self.index < self.block.spans.len) {
            const index = self.index;
            self.index += 1;
            if (self.block.spans[index].kind != .param) continue;
            const found = self.block.line(index);
            if (std.ascii.eqlIgnoreCase(found.key().?, self.name)) return found;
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
        const mz = parseFloat(mz_text) catch |err| return self.block.fail(found, err, .pepmass);
        var intensity: ?f64 = null;
        if (tokens.next()) |text| intensity = parseFloat(text) catch |err| return self.block.fail(found, err, .pepmass);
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
    return if (count == 0) null else buffer[0..count];
}

/// RTINSECONDS when it is one number; null when absent or empty.
pub fn retentionTime(self: *Block) ValueError!?f64 {
    var params = self.getAll("RTINSECONDS");
    const found = params.next() orelse return null;
    const text = found.value().?;
    if (text.len == 0) return null;
    return parseFloat(text) catch |err| self.fail(found, err, .rtinseconds);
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
            const start_text = if (split) |at| item[0..at] else item;
            const start = parse(T, start_text) catch |err| return self.block.fail(self.found, err, self.field);
            var end = start;
            if (split) |at| end = parse(T, item[at + 1 ..]) catch |err| return self.block.fail(self.found, err, self.field);
            return .{ .start = start, .end = end };
        }
    };
}

/// Fills `output` with the peaks in line order and returns the count. A line with one number has
/// no intensity (InvalidValue); a third column is read as a charge only when charges are asked for.
pub fn readPeaks(self: *Block, output: PeakOutput) PeakError!usize {
    if (output.mz.len < self.peak_count or output.intensity.len < self.peak_count or
        (output.charge != null and output.charge.?.len < self.peak_count))
    {
        self.record(.{ .id = Diagnostic.idOf(error.OutputTooSmall), .code = error.OutputTooSmall, .operation = .interpret, .detail = .{ .field = .peak } });
        return error.OutputTooSmall;
    }
    var count: usize = 0;
    for (self.spans, 0..) |span, index| {
        if (span.kind != .peak) continue;
        const found = self.line(index);
        var tokens = std.mem.tokenizeAny(u8, found.text, WHITESPACE);
        const mz_text = tokens.next() orelse return self.fail(found, error.InvalidValue, .peak);
        const intensity_text = tokens.next() orelse return self.fail(found, error.InvalidValue, .peak);
        output.mz[count] = parseFloat(mz_text) catch |err| return self.fail(found, err, .peak);
        output.intensity[count] = parseFloat(intensity_text) catch |err| return self.fail(found, err, .peak);
        if (output.charge) |charge| {
            charge[count] = 0;
            if (tokens.next()) |text| charge[count] = parseCharge(text) catch |err| return self.fail(found, err, .peak);
        }
        count += 1;
    }
    return count;
}

fn fail(self: *Block, found: Line, err: anytype, field: Diagnostic.Field) @TypeOf(err) {
    self.record(.{ .id = Diagnostic.idOf(err), .code = err, .operation = .interpret, .line = found.number, .offset = found.offset, .detail = .{ .field = field } });
    return err;
}

fn record(self: *Block, report: Diagnostic) void {
    if (self.failure == null) self.failure = report;
}

/// Classifies one line's text. Inside a block, a line that is not a marker, blank, comment, or
/// param is a peak, so no line there is passed over.
pub fn classify(text: []const u8, in_block: bool) Kind {
    const trimmed = std.mem.trim(u8, text, WHITESPACE);
    if (trimmed.len == 0) return .blank;
    if (std.ascii.eqlIgnoreCase(trimmed, "BEGIN IONS")) return .begin;
    if (std.ascii.eqlIgnoreCase(trimmed, "END IONS")) return .end;
    switch (trimmed[0]) {
        '#', ';', '!', '/' => return .comment,
        '0'...'9', '+', '-', '.' => return .peak,
        else => {},
    }
    if (std.mem.indexOfScalar(u8, trimmed, '=') != null) return .param;
    return if (in_block) .peak else .other;
}

pub fn keyOf(text: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, text, '=').?;
    return std.mem.trim(u8, text[0..at], WHITESPACE);
}

pub fn valueOf(text: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, text, '=').?;
    return std.mem.trim(u8, text[at + 1 ..], WHITESPACE);
}

fn parseFloat(text: []const u8) ValueError!f64 {
    return number.parseFloat(f64, text) catch |err| switch (err) {
        error.Overflow => error.Overflow,
        else => error.InvalidValue,
    };
}

fn parse(comptime T: type, text: []const u8) ValueError!T {
    if (T == f64) return parseFloat(text);
    return number.parseInteger(T, text) catch |err| switch (err) {
        error.Overflow => error.Overflow,
        else => error.InvalidValue,
    };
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

test "classifies lines" {
    try std.testing.expectEqual(Kind.begin, classify("  begin ions\r", false));
    try std.testing.expectEqual(Kind.other, classify("BEGIN IONSX", false));
    try std.testing.expectEqual(Kind.peak, classify("NaN 100", true));
    try std.testing.expectEqual(Kind.other, classify("NaN 100", false));
    try std.testing.expectEqual(Kind.param, classify("TITLE=SCAN=1", true));
    try std.testing.expectEqual(Kind.peak, classify("-5 3", true));
    try std.testing.expectEqual(Kind.comment, classify("# x=1", true));
}

test "splits ranges after a digit or a point" {
    try std.testing.expectEqual(@as(?usize, 2), rangeSeparator("-5-3"));
    try std.testing.expectEqual(@as(?usize, 4), rangeSeparator("1e-2-3e-1"));
    try std.testing.expectEqual(@as(?usize, null), rangeSeparator("-5"));
    try std.testing.expectEqual(@as(?usize, null), rangeSeparator("1e-5"));
}
