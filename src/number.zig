//! The decimal spellings that every format shares: XML Schema's boolean, integer, and float,
//! without the XML white space around them. A comma, a hexadecimal number, or a digit separator is
//! refused, and a number past its type's range is `Overflow`, as is one of more characters than
//! `std.fmt.parseFloat` can count. Internal; `cv` re-exports the parsers.

const std = @import("std");

pub const WHITESPACE = " \t\r\n";

pub const MAX_FLOAT_BYTES = std.math.maxInt(i32);

pub const ValueError = error{ MissingValue, EmptyValue, InvalidValue, Overflow };

pub fn parseBoolean(value: ?[]const u8) error{ MissingValue, EmptyValue, InvalidValue }!bool {
    const bytes = try lexical(value);
    if (std.mem.eql(u8, bytes, "true") or std.mem.eql(u8, bytes, "1")) return true;
    if (std.mem.eql(u8, bytes, "false") or std.mem.eql(u8, bytes, "0")) return false;
    return error.InvalidValue;
}

pub fn parseInteger(comptime T: type, value: ?[]const u8) ValueError!T {
    const bytes = try lexical(value);
    const digits = if (bytes[0] == '+' or bytes[0] == '-') bytes[1..] else bytes;
    if (digits.len == 0) return error.InvalidValue;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidValue;
    return std.fmt.parseInt(T, bytes, 10) catch |failure| switch (failure) {
        error.Overflow => error.Overflow,
        error.InvalidCharacter => error.InvalidValue,
    };
}

pub fn parseFloat(comptime T: type, value: ?[]const u8) ValueError!T {
    if (T != f32 and T != f64) @compileError("parseFloat requires f32 or f64");
    if (value != null and value.?.len > MAX_FLOAT_BYTES) return error.Overflow;
    const bytes = try lexical(value);
    if (std.mem.eql(u8, bytes, "INF")) return std.math.inf(T);
    if (std.mem.eql(u8, bytes, "-INF")) return -std.math.inf(T);
    if (std.mem.eql(u8, bytes, "NaN")) return std.math.nan(T);
    for (bytes) |byte| switch (byte) {
        '0'...'9', '+', '-', '.', 'e', 'E' => {},
        else => return error.InvalidValue,
    };
    const result = std.fmt.parseFloat(T, bytes) catch return error.InvalidValue;
    if (!std.math.isFinite(result)) return error.Overflow;
    return result;
}

pub fn formatInteger(buffer: *[20]u8, value: u64) []const u8 {
    return buffer[0..std.fmt.printInt(buffer, value, 10, .lower, .{})];
}

fn lexical(value: ?[]const u8) error{ MissingValue, EmptyValue }![]const u8 {
    const bytes = std.mem.trim(u8, value orelse return error.MissingValue, WHITESPACE);
    if (bytes.len == 0) return error.EmptyValue;
    return bytes;
}
