//! Writes MGF to a `std.Io.Writer`: header params, then blocks of params and peaks, with LF line
//! ends. Order is checked (params before peaks, as Matrix Science's format requires), numbers are
//! the shortest decimal that reads back to the same value, and charges are written `N+` or `N-`.
//! `copy` writes a block, header, or trailer a reader kept, byte for byte. The first error sticks.

const std = @import("std");
const Block = @import("block.zig");
const Diagnostic = @import("diagnostic.zig");

const Writer = @This();

pub const Error = error{ WriteFailed, InvalidValue, InvalidState, FailedState };

pub const Precursor = struct { mz: f64, intensity: ?f64 = null, charge: ?i32 = null };

const State = enum { header, between, params, peaks, finished, failed };

sink: *std.Io.Writer,
state: State = .header,
failure: ?Diagnostic = null,

pub fn init(sink: *std.Io.Writer) Writer {
    return .{ .sink = sink };
}

/// The first failure, if any.
pub fn diagnostic(self: *const Writer) ?Diagnostic {
    return self.failure;
}

/// A `KEY=value` line: in the header before the first block, or in a block before its peaks.
/// The key must be nonempty without `=`, LF, or CR; neither may hold LF or CR or start or end
/// with white space, which a reader trims.
pub fn param(self: *Writer, key: []const u8, value: []const u8) Error!void {
    try self.expectParams();
    if (key.len == 0 or std.mem.indexOfAny(u8, key, "=\r\n") != null or !trimmed(key) or
        std.mem.indexOfAny(u8, value, "\r\n") != null or !trimmed(value))
        return self.fail(error.InvalidValue);
    try self.print("{s}={s}\n", .{ key, value });
}

pub fn begin(self: *Writer) Error!void {
    switch (self.state) {
        .header, .between => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    try self.print("BEGIN IONS\n", .{});
    self.state = .params;
}

pub fn end(self: *Writer) Error!void {
    switch (self.state) {
        .params, .peaks => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    try self.print("END IONS\n", .{});
    self.state = .between;
}

/// `PEPMASS=mz [intensity [charge]]`; a charge without an intensity is InvalidValue, since the
/// charge is the third token.
pub fn precursor(self: *Writer, value: Precursor) Error!void {
    try self.expectBlockParams();
    if (value.charge != null and value.intensity == null) return self.fail(error.InvalidValue);
    try self.print("PEPMASS=", .{});
    try self.number(value.mz);
    if (value.intensity) |intensity| {
        try self.print(" ", .{});
        try self.number(intensity);
    }
    if (value.charge) |charge| {
        try self.print(" ", .{});
        try self.chargeText(charge);
    }
    try self.print("\n", .{});
}

/// `CHARGE=2+ and 3+`; an empty list is InvalidValue.
pub fn charges(self: *Writer, values: []const i32) Error!void {
    try self.expectParams();
    if (values.len == 0) return self.fail(error.InvalidValue);
    try self.print("CHARGE=", .{});
    for (values, 0..) |value, index| {
        if (index != 0) try self.print(" and ", .{});
        try self.chargeText(value);
    }
    try self.print("\n", .{});
}

pub fn retentionTime(self: *Writer, seconds: f64) Error!void {
    try self.expectBlockParams();
    try self.print("RTINSECONDS=", .{});
    try self.number(seconds);
    try self.print("\n", .{});
}

/// One peak line per value, `mz intensity [charge]`; the slices must have equal lengths.
pub fn peaks(self: *Writer, mz: []const f64, intensity: []const f64, charge: ?[]const i32) Error!void {
    switch (self.state) {
        .params, .peaks => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    if (mz.len != intensity.len or (charge != null and charge.?.len != mz.len)) return self.fail(error.InvalidValue);
    for (mz, intensity) |m, i| if (!std.math.isFinite(m) or !std.math.isFinite(i)) return self.fail(error.InvalidValue);
    self.state = .peaks;
    for (mz, intensity, 0..) |m, i, index| {
        try self.number(m);
        try self.print(" ", .{});
        try self.number(i);
        if (charge) |values| {
            try self.print(" ", .{});
            try self.chargeText(values[index]);
        }
        try self.print("\n", .{});
    }
}

/// Writes a block, header, or trailer a reader kept, unchanged; only outside a block.
pub fn copy(self: *Writer, block: *const Block) Error!void {
    switch (self.state) {
        .header, .between => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    self.sink.writeAll(block.bytes) catch return self.fail(error.WriteFailed);
    for (block.spans) |span| if (span.kind == .begin) {
        self.state = .between;
        break;
    };
}

/// Flushes the sink; the writer then accepts nothing more. Inside a block it is InvalidState.
pub fn finish(self: *Writer) Error!void {
    switch (self.state) {
        .header, .between => {},
        .failed => return error.FailedState,
        else => return self.fail(error.InvalidState),
    }
    self.sink.flush() catch return self.fail(error.WriteFailed);
    self.state = .finished;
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

fn trimmed(text: []const u8) bool {
    return text.len == 0 or std.mem.trim(u8, text, Block.WHITESPACE).len == text.len;
}

fn chargeText(self: *Writer, value: i32) Error!void {
    if (value == 0) return self.print("0", .{});
    try self.print("{d}{c}", .{ @abs(value), @as(u8, if (value < 0) '-' else '+') });
}

/// The shortest decimal that reads back to `value`, without an exponent from 1e-5 to below 1e16.
fn number(self: *Writer, value: f64) Error!void {
    if (!std.math.isFinite(value)) return self.fail(error.InvalidValue);
    const magnitude = @abs(value);
    if (magnitude == 0 or (magnitude >= 1e-5 and magnitude < 1e16))
        try self.print("{d}", .{value})
    else
        try self.print("{e}", .{value});
}

fn print(self: *Writer, comptime format: []const u8, args: anytype) Error!void {
    self.sink.print(format, args) catch return self.fail(error.WriteFailed);
}

fn fail(self: *Writer, err: anytype) @TypeOf(err) {
    if (self.failure == null) self.failure = .{ .id = Diagnostic.idOf(err), .code = err, .operation = .write };
    self.state = .failed;
    return err;
}
