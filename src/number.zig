//! Strict decimal spellings shared by every format: XML Schema boolean, integer, and float lexical
//! forms after surrounding white space is trimmed. No comma, hexadecimal, or digit separator is
//! accepted. The module is internal; `cv` re-exports the parsers.

const std = @import("std");

// The white space trimmed around a value: XML's, which also covers a text line's CR.
pub const WHITESPACE = " \t\r\n";

pub const ValueError = error{ MissingValue, EmptyValue, InvalidValue, Overflow };

/// Parses XML Schema boolean spellings after XML whitespace collapse.
pub fn parseBoolean(value: ?[]const u8) error{ MissingValue, EmptyValue, InvalidValue }!bool {
    const bytes = try lexical(value);
    if (std.mem.eql(u8, bytes, "true") or std.mem.eql(u8, bytes, "1")) return true;
    if (std.mem.eql(u8, bytes, "false") or std.mem.eql(u8, bytes, "0")) return false;
    return error.InvalidValue;
}

/// Parses a decimal integer; out of range is Overflow.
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

/// Parses XML Schema float and double spellings, including INF, -INF, and NaN, keeping the sign
/// of zero. Finite spellings that overflow return Overflow; underflow rounds normally.
pub fn parseFloat(comptime T: type, value: ?[]const u8) ValueError!T {
    if (T != f32 and T != f64) @compileError("parseFloat requires f32 or f64");
    const bytes = try lexical(value);
    if (std.mem.eql(u8, bytes, "INF")) return std.math.inf(T);
    if (std.mem.eql(u8, bytes, "-INF")) return -std.math.inf(T);
    if (std.mem.eql(u8, bytes, "NaN")) return std.math.nan(T);
    var position: usize = 0;
    if (bytes[0] == '+' or bytes[0] == '-') position += 1;
    var digits: usize = 0;
    while (position < bytes.len and std.ascii.isDigit(bytes[position])) : (position += 1)
        digits += 1;
    if (position < bytes.len and bytes[position] == '.') {
        position += 1;
        while (position < bytes.len and std.ascii.isDigit(bytes[position])) : (position += 1)
            digits += 1;
    }
    if (digits == 0) return error.InvalidValue;
    if (position < bytes.len and (bytes[position] == 'e' or bytes[position] == 'E')) {
        position += 1;
        if (position < bytes.len and (bytes[position] == '+' or bytes[position] == '-'))
            position += 1;
        const start = position;
        while (position < bytes.len and std.ascii.isDigit(bytes[position])) : (position += 1) {}
        if (position == start) return error.InvalidValue;
    }
    if (position != bytes.len) return error.InvalidValue;
    const result = std.fmt.parseFloat(T, bytes) catch return error.InvalidValue;
    if (!std.math.isFinite(result)) return error.Overflow;
    return result;
}

// Writes an integer that a document states, such as a count, a length, or an offset.
pub fn formatInteger(buffer: *[20]u8, value: u64) []const u8 {
    return buffer[0..std.fmt.printInt(buffer, value, 10, .lower, .{})];
}

fn lexical(value: ?[]const u8) error{ MissingValue, EmptyValue }![]const u8 {
    const bytes = std.mem.trim(u8, value orelse return error.MissingValue, WHITESPACE);
    if (bytes.len == 0) return error.EmptyValue;
    return bytes;
}
