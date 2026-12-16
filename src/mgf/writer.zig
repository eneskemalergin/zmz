//! Writes MGF to a `std.Io.Writer`: header params, then blocks of params and peaks, with LF line
//! ends. What it writes reads back the same: order is checked (params before peaks, as Matrix
//! Science's format requires), a key or value a reader would read differently is refused, numbers
//! are the shortest decimal that reads back to the same value, and charges are written `N+` or
//! `N-`. `copy` writes a block, header, or trailer a reader kept, byte for byte.
//!
//! A refused call (InvalidValue, InvalidState) writes nothing and leaves the writer as it was, so
//! the caller may go on; a sink failure (WriteFailed) stops the writer, since a line may be half
//! written. Either saves a `Diagnostic`, the first one sticking. A call made while another runs,
//! from the sink, returns InvalidState and changes nothing, the diagnostic included.

const std = @import("std");
const Block = @import("block.zig");
const decimal = @import("decimal.zig");
const Diagnostic = @import("diagnostic.zig");

const Writer = @This();

pub const Error = error{ WriteFailed, InvalidValue, InvalidState, FailedState };

pub const Precursor = struct { mz: f64, intensity: ?f64 = null, charge: ?i32 = null };

const State = enum { header, between, params, peaks, finished, failed };

sink: *std.Io.Writer,
state: State = .header,
/// Whether the last bytes written end without a line break, as a copied part may.
open_line: bool = false,
/// Whether anything has been written: a byte-order mark is text anywhere but at the start.
written: bool = false,
/// Whether the last byte written is a CR, which an LF written next would join.
after_cr: bool = false,
failure: ?Diagnostic = null,
/// Set while a call runs, so that a call made from the sink it writes to is refused.
active: bool = false,

pub fn init(sink: *std.Io.Writer) Writer {
    return .{ .sink = sink };
}

/// The first failure, if any.
pub fn diagnostic(self: *const Writer) ?Diagnostic {
    return self.failure;
}

/// A `KEY=value` line: in the header before the first block, or in a block before its peaks. The
/// key must be nonempty, hold no `=`, LF, or CR, and not start with a digit, `+`, `-`, `.`, or a
/// comment mark (`#`, `;`, `!`, `/`), which would make the line read as a peak or a comment; the
/// value must hold no LF or CR; neither may start or end with white space, which a reader trims.
pub fn param(self: *Writer, key: []const u8, value: []const u8) Error!void {
    try self.enter();
    defer self.active = false;
    try self.expectParams();
    if (!validKey(key) or !validValue(value)) return self.fail(error.InvalidValue);
    try self.startLine();
    try self.write(key);
    try self.write("=");
    try self.write(value);
    try self.write("\n");
}

fn validKey(key: []const u8) bool {
    if (key.len == 0 or std.mem.indexOfAny(u8, key, "=\r\n") != null or !trimmed(key)) return false;
    // A byte-order mark at the start of a file's first line is not read as text.
    if (std.mem.startsWith(u8, key, Block.BOM)) return false;
    return switch (key[0]) {
        '0'...'9', '+', '-', '.', '#', ';', '!', '/' => false,
        else => true,
    };
}

fn validValue(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "\r\n") == null and trimmed(value);
}

fn trimmed(text: []const u8) bool {
    return text.len == 0 or std.mem.trim(u8, text, Block.WHITESPACE).len == text.len;
}

pub fn begin(self: *Writer) Error!void {
    try self.enter();
    defer self.active = false;
    switch (self.state) {
        .header, .between => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    try self.startLine();
    try self.write("BEGIN IONS\n");
    self.state = .params;
}

pub fn end(self: *Writer) Error!void {
    try self.enter();
    defer self.active = false;
    switch (self.state) {
        .params, .peaks => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    try self.write("END IONS\n");
    self.state = .between;
}

/// `PEPMASS=mz [intensity [charge]]`; a charge without an intensity is InvalidValue, since the
/// charge is the third token.
pub fn precursor(self: *Writer, value: Precursor) Error!void {
    try self.enter();
    defer self.active = false;
    try self.expectBlockParams();
    if (value.charge != null and value.intensity == null) return self.fail(error.InvalidValue);
    if (value.charge) |charge| if (charge == std.math.minInt(i32)) return self.fail(error.InvalidValue);
    var line: LineBuffer = .{};
    line.append("PEPMASS=");
    try self.number(&line, value.mz);
    if (value.intensity) |intensity| {
        line.append(" ");
        try self.number(&line, intensity);
    }
    if (value.charge) |charge| {
        line.append(" ");
        line.charge(charge);
    }
    line.append("\n");
    try self.write(line.slice());
}

/// `CHARGE=2+ and 3+`, in the header or a block; an empty list is InvalidValue.
pub fn charges(self: *Writer, values: []const i32) Error!void {
    try self.enter();
    defer self.active = false;
    try self.expectParams();
    if (values.len == 0) return self.fail(error.InvalidValue);
    for (values) |item| if (item == std.math.minInt(i32)) return self.fail(error.InvalidValue);
    try self.startLine();
    try self.write("CHARGE=");
    for (values, 0..) |value, index| {
        var line: LineBuffer = .{};
        if (index != 0) line.append(" and ");
        line.charge(value);
        try self.write(line.slice());
    }
    try self.write("\n");
}

pub fn retentionTime(self: *Writer, seconds: f64) Error!void {
    try self.enter();
    defer self.active = false;
    try self.expectBlockParams();
    var line: LineBuffer = .{};
    line.append("RTINSECONDS=");
    try self.number(&line, seconds);
    line.append("\n");
    try self.write(line.slice());
}

/// `RTINSECONDS=a,b-c`; a range whose start equals its end is written as one value.
pub fn retentionTimes(self: *Writer, values: []const Block.Range(f64)) Error!void {
    try self.enter();
    defer self.active = false;
    try self.ranges(f64, "RTINSECONDS=", values);
}

/// `SCANS=a,b-c`; a range whose start equals its end is written as one value.
pub fn scans(self: *Writer, values: []const Block.Range(u64)) Error!void {
    try self.enter();
    defer self.active = false;
    try self.ranges(u64, "SCANS=", values);
}

fn ranges(self: *Writer, comptime T: type, prefix: []const u8, values: []const Block.Range(T)) Error!void {
    try self.expectBlockParams();
    if (values.len == 0) return self.fail(error.InvalidValue);
    // Checked before anything is written: finite values, and ranges that run forward.
    for (values) |range| {
        if (T == f64 and (!std.math.isFinite(range.start) or !std.math.isFinite(range.end))) return self.fail(error.InvalidValue);
        if (range.end < range.start) return self.fail(error.InvalidValue);
    }
    try self.write(prefix);
    for (values, 0..) |range, index| {
        var line: LineBuffer = .{};
        if (index != 0) line.append(",");
        try self.rangeValue(T, &line, range.start);
        if (range.end != range.start) {
            line.append("-");
            try self.rangeValue(T, &line, range.end);
        }
        try self.write(line.slice());
    }
    try self.write("\n");
}

fn rangeValue(self: *Writer, comptime T: type, line: *LineBuffer, item: T) Error!void {
    if (T == f64) return self.number(line, item);
    var buffer: [20]u8 = undefined;
    line.append(std.fmt.bufPrint(&buffer, "{d}", .{item}) catch unreachable);
}

/// One peak line per value, `mz intensity [charge]`; the slices must have equal lengths and the
/// values must be finite.
pub fn peaks(self: *Writer, mz: []const f64, intensity: []const f64, charge: ?[]const i32) Error!void {
    try self.enter();
    defer self.active = false;
    switch (self.state) {
        .params, .peaks => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    if (mz.len != intensity.len or (charge != null and charge.?.len != mz.len)) return self.fail(error.InvalidValue);
    for (mz, intensity) |m, i| if (!std.math.isFinite(m) or !std.math.isFinite(i)) return self.fail(error.InvalidValue);
    if (charge) |values| for (values) |item| if (item == std.math.minInt(i32)) return self.fail(error.InvalidValue);
    if (mz.len == 0) return;
    self.state = .peaks;
    for (mz, intensity, 0..) |m, i, index| {
        var line: LineBuffer = .{};
        line.append(decimal.format(line.room(), m));
        line.append(" ");
        line.append(decimal.format(line.room(), i));
        if (charge) |values| {
            line.append(" ");
            line.charge(values[index]);
        }
        line.append("\n");
        try self.write(line.slice());
    }
}

/// Writes a block, header, or trailer a reader kept, unchanged; only outside a block. A part whose
/// last line has no line break gets one before anything is written after it, and so does a part
/// that ends in a lone CR before a part that starts with LF, which would otherwise read as one
/// line ending. A part without
/// `BEGIN IONS` copied after a block is read back as the next block's leading lines or the
/// trailer, as the reader reads lines between blocks. A part that began its input keeps the input's
/// byte-order mark only when nothing was written before it, since anywhere else it would be text.
pub fn copy(self: *Writer, block: *const Block) Error!void {
    try self.enter();
    defer self.active = false;
    switch (self.state) {
        .header, .between => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    var bytes = block.bytes;
    if (self.written and block.offset == 0 and std.mem.startsWith(u8, bytes, Block.BOM)) bytes = bytes[Block.BOM.len..];
    if (bytes.len == 0) return;
    try self.startLine();
    // After a lone CR, a part that starts with LF would read as the second half of one CR LF, and
    // its blank first line would be gone.
    if (self.after_cr and bytes[0] == '\n') try self.write("\n");
    try self.write(bytes);
    const last = bytes[bytes.len - 1];
    self.open_line = last != '\n' and last != '\r';
    if (block.ions) self.state = .between;
}

/// Flushes the sink; the writer then accepts nothing more. Inside a block it is InvalidState.
pub fn finish(self: *Writer) Error!void {
    try self.enter();
    defer self.active = false;
    switch (self.state) {
        .header, .between => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    self.sink.flush() catch return self.fail(error.WriteFailed);
    self.state = .finished;
}

fn enter(self: *Writer) error{InvalidState}!void {
    if (self.active) return error.InvalidState;
    self.active = true;
}

fn expectParams(self: *Writer) Error!void {
    switch (self.state) {
        .header, .params => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
}

fn expectBlockParams(self: *Writer) Error!void {
    switch (self.state) {
        .params => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
}

fn number(self: *Writer, line: *LineBuffer, item: f64) Error!void {
    if (!std.math.isFinite(item)) return self.fail(error.InvalidValue);
    line.append(decimal.format(line.room(), item));
}

/// One line built on the stack and written with one call.
const LineBuffer = struct {
    bytes: [4 * decimal.MAX_BYTES]u8 = undefined,
    len: usize = 0,

    fn room(self: *LineBuffer) *[decimal.MAX_BYTES]u8 {
        // `format` writes into the last slot; `append` moves its text into place.
        return self.bytes[3 * decimal.MAX_BYTES ..][0..decimal.MAX_BYTES];
    }

    fn append(self: *LineBuffer, text: []const u8) void {
        std.mem.copyForwards(u8, self.bytes[self.len..][0..text.len], text);
        self.len += text.len;
    }

    fn charge(self: *LineBuffer, item: i32) void {
        var buffer: [16]u8 = undefined;
        const text = if (item == 0) "0" else std.fmt.bufPrint(&buffer, "{d}{c}", .{ @abs(item), @as(u8, if (item < 0) '-' else '+') }) catch unreachable;
        self.append(text);
    }

    fn slice(self: *const LineBuffer) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn startLine(self: *Writer) Error!void {
    if (!self.open_line) return;
    self.open_line = false;
    try self.write("\n");
}

fn write(self: *Writer, bytes: []const u8) Error!void {
    self.sink.writeAll(bytes) catch return self.fail(error.WriteFailed);
    self.written = true;
    if (bytes.len != 0) self.after_cr = bytes[bytes.len - 1] == '\r';
}

fn fail(self: *Writer, err: anytype) @TypeOf(err) {
    if (self.failure == null) self.failure = .{ .id = Diagnostic.idOf(err), .code = err, .operation = .write };
    if (err == error.WriteFailed) self.state = .failed;
    return err;
}
