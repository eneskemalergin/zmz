//! Numbers in MGF text: one-pass parsing and shortest round-trip formatting of `f64`.
//!
//! Parsing accepts the shared decimal grammar (`number.zig`: digits with an optional point and
//! exponent, a leading sign, `INF`, `-INF`, `NaN`) and also `nan`, `inf`, and `infinity` in any
//! case with an optional sign, the spellings C, Python, and Rust print. A value whose digits fit
//! 53 bits and whose power of ten is at most 22 is converted exactly with one correctly rounded
//! operation (Clinger's fast path); every other value goes to `std.fmt.parseFloat`.
//!
//! Formatting writes the shortest decimal that reads back to the same value, the digits Ryu gives,
//! without an exponent from 1e-5 to below 1e16 and in Ryu's scientific form otherwise. A value with
//! few fraction digits is found by trying each digit count and checking the candidate with the
//! exact conversion; any other value goes to `std.fmt.float.render`. The fast path covers values
//! with at most six fraction digits, which give the same text either way.

const std = @import("std");

pub const Error = error{ InvalidValue, Overflow };

/// Bytes `format` may write.
pub const MAX_BYTES = 32;

const POW10 = blk: {
    var table: [23]f64 = undefined;
    var value: f64 = 1;
    for (&table) |*entry| {
        entry.* = value;
        value *= 10;
    }
    break :blk table;
};
const MAX_EXACT: u64 = 1 << 53;
/// Fraction digits the fast path tries before Ryu: instruments write m/z and intensities with at
/// most six, and a value converted from `f32` has more and goes straight to Ryu.
const MAX_FAST_FRACTION = 6;

/// Parses one whole token; white space is not trimmed.
pub fn parse(token: []const u8) Error!f64 {
    if (token.len == 0) return error.InvalidValue;
    var position: usize = 0;
    var negative = false;
    if (token[0] == '+' or token[0] == '-') {
        negative = token[0] == '-';
        position = 1;
    }
    var mantissa: u64 = 0;
    var digits: usize = 0; // significant digits kept in `mantissa`
    var seen: usize = 0; // digits of any kind
    var exponent: i32 = 0;
    var truncated = false;
    while (position < token.len and isDigit(token[position])) : (position += 1) {
        seen += 1;
        const digit = token[position] - '0';
        if (digits == 0 and digit == 0) continue;
        if (digits < 19) {
            mantissa = mantissa * 10 + digit;
            digits += 1;
        } else {
            exponent += 1;
            truncated = truncated or digit != 0;
        }
    }
    if (position < token.len and token[position] == '.') {
        position += 1;
        while (position < token.len and isDigit(token[position])) : (position += 1) {
            seen += 1;
            const digit = token[position] - '0';
            if (digits == 0 and digit == 0) {
                exponent -= 1;
                continue;
            }
            if (digits < 19) {
                mantissa = mantissa * 10 + digit;
                digits += 1;
                exponent -= 1;
            } else truncated = truncated or digit != 0;
        }
    }
    if (seen == 0) return special(token, negative);
    if (position < token.len and (token[position] == 'e' or token[position] == 'E')) {
        position += 1;
        var exponent_negative = false;
        if (position < token.len and (token[position] == '+' or token[position] == '-')) {
            exponent_negative = token[position] == '-';
            position += 1;
        }
        const start = position;
        var written: i32 = 0;
        while (position < token.len and isDigit(token[position])) : (position += 1) {
            if (written < 100_000) written = written * 10 + (token[position] - '0') else truncated = true;
        }
        if (position == start) return error.InvalidValue;
        exponent += if (exponent_negative) -written else written;
    }
    if (position != token.len) return error.InvalidValue;
    if (!truncated and mantissa <= MAX_EXACT and exponent >= -22 and exponent <= 22) {
        var value: f64 = @floatFromInt(mantissa);
        value = if (exponent < 0) value / POW10[@intCast(-exponent)] else value * POW10[@intCast(exponent)];
        return if (negative) -value else value;
    }
    const value = std.fmt.parseFloat(f64, token) catch return error.InvalidValue;
    if (!std.math.isFinite(value)) return error.Overflow;
    return value;
}

fn special(token: []const u8, negative: bool) Error!f64 {
    const word = if (token[0] == '+' or token[0] == '-') token[1..] else token;
    if (std.ascii.eqlIgnoreCase(word, "nan")) return std.math.nan(f64);
    if (std.ascii.eqlIgnoreCase(word, "inf") or std.ascii.eqlIgnoreCase(word, "infinity"))
        return if (negative) -std.math.inf(f64) else std.math.inf(f64);
    return error.InvalidValue;
}

inline fn isDigit(byte: u8) bool {
    return byte -% '0' < 10;
}

/// Writes the shortest decimal that reads back to `value`; `value` must be finite.
pub fn format(buffer: *[MAX_BYTES]u8, value: f64) []const u8 {
    std.debug.assert(std.math.isFinite(value));
    const magnitude = @abs(value);
    if (magnitude == 0) return if (std.math.signbit(value)) "-0" else "0";
    if (magnitude >= 1e-5 and magnitude < 1e16) if (shortest(buffer, value, magnitude)) |text| return text;
    // Ryu needs room for its longest form; the text it gives here fits MAX_BYTES.
    var full: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
    const mode: std.fmt.float.Mode = if (magnitude < 1e-5 or magnitude >= 1e16) .scientific else .decimal;
    const text = std.fmt.float.render(&full, value, .{ .mode = mode }) catch unreachable;
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

// Tries each fraction-digit count; a candidate is the integer nearest `magnitude * 10^k` or one of
// its neighbours, accepted when exactly one of them converts back to `magnitude`.
fn shortest(buffer: *[MAX_BYTES]u8, value: f64, magnitude: f64) ?[]const u8 {
    var k: usize = 0;
    while (k <= MAX_FAST_FRACTION) : (k += 1) {
        const scaled = magnitude * POW10[k];
        if (scaled >= @as(f64, @floatFromInt(MAX_EXACT - 1))) return null;
        const rounded = @round(scaled);
        // A k-digit decimal that reads back to `magnitude` lies within 1.5 ulps of `scaled` (half an
        // ulp of `magnitude` times 10^k, and the multiplication's half ulp), so unless `scaled` is
        // that close to an integer no candidate can pass and the divisions are skipped.
        if (@abs(scaled - rounded) > scaled * 0x1p-50) continue;
        const nearest: u64 = @intFromFloat(rounded);
        var found: ?u64 = null;
        var count: usize = 0;
        for ([_]u64{ nearest -| 1, nearest, nearest + 1 }, 0..) |candidate, index| {
            if (index == 0 and nearest == 0) continue;
            if (@as(f64, @floatFromInt(candidate)) / POW10[k] == magnitude) {
                found = candidate;
                count += 1;
            }
        }
        if (count > 1) return null;
        if (found) |digits| return render(buffer, std.math.signbit(value), digits, k);
    }
    return null;
}

fn render(buffer: *[MAX_BYTES]u8, negative: bool, digits: u64, fraction: usize) []const u8 {
    var text: [20]u8 = undefined;
    var len: usize = 0;
    var rest = digits;
    while (true) {
        text[text.len - 1 - len] = @intCast('0' + rest % 10);
        len += 1;
        rest /= 10;
        if (rest == 0) break;
    }
    const written = text[text.len - len ..];
    var out: usize = 0;
    if (negative) {
        buffer[0] = '-';
        out = 1;
    }
    if (fraction == 0) {
        @memcpy(buffer[out..][0..len], written);
        return buffer[0 .. out + len];
    }
    if (len > fraction) {
        const whole = len - fraction;
        @memcpy(buffer[out..][0..whole], written[0..whole]);
        buffer[out + whole] = '.';
        @memcpy(buffer[out + whole + 1 ..][0..fraction], written[whole..]);
        return buffer[0 .. out + len + 1];
    }
    buffer[out] = '0';
    buffer[out + 1] = '.';
    const zeros = fraction - len;
    @memset(buffer[out + 2 ..][0..zeros], '0');
    @memcpy(buffer[out + 2 + zeros ..][0..len], written);
    return buffer[0 .. out + 2 + fraction];
}

// --- Tests ---

fn expectSameAsStd(value: f64) !void {
    var buffer: [MAX_BYTES]u8 = undefined;
    var reference: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
    const magnitude = @abs(value);
    const expected = if (magnitude != 0 and (magnitude < 1e-5 or magnitude >= 1e16))
        try std.fmt.float.render(&reference, value, .{ .mode = .scientific })
    else
        try std.fmt.float.render(&reference, value, .{ .mode = .decimal });
    const got = format(&buffer, value);
    std.testing.expectEqualStrings(expected, got) catch |err| {
        std.debug.print("value bits 0x{x}\n", .{@as(u64, @bitCast(value))});
        return err;
    };
    const back = try parse(got);
    try std.testing.expectEqual(@as(u64, @bitCast(value)), @as(u64, @bitCast(back)));
}

test "[edge] - [MGF decimal]: the fast path's edges read as std.fmt.parseFloat reads them" {
    // The exact-integer bound (2^53 and one past it), the exact powers of ten (22 and 23, both
    // signs), 19 kept digits with a nonzero digit dropped and with only zeros dropped.
    const tokens = [_][]const u8{
        "9007199254740992",        "9007199254740993",       "1e22",                "1e23",
        "1e-22",                   "1e-23",                  "4.5e22",              "123456789012345678901",
        "123456789012345678900",   "1234567890123456789000", "0.1",                 "-0",
        "0.000000000000000000001", "9007199254740991e-22",   "9007199254740991e22",
        // One past the exact bound, and powers of ten one past the exact ones, where a fast path
        // would round twice.
        "9007199254740993e-16",
        "9007199254740993e-22",    "3e23",                   "7e-23",
    };
    for (tokens) |token| {
        const expected = try std.fmt.parseFloat(f64, token);
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(try parse(token))));
    }
}

test "[property] - [MGF decimal]: formats every value as Ryu does and reads it back" {
    var prng = std.Random.DefaultPrng.init(0x6d67_6600);
    const random = prng.random();
    for ([_]f64{ 1, 0.1, 0.5, 120000, 1834.12, 445.12, 1234.5678901234567, 1e-5, 9.999999999999999e15, 1e16, 1e-7, 5e-324, 1.7976931348623157e308, 0.30000000000000004, 2.2250738585072014e-308, -0.0, 0.0, 123456789012345.6 }) |value| try expectSameAsStd(value);
    for (0..200_000) |_| {
        // Any finite double, short decimals as instruments write them, and integers.
        const bits = random.int(u64);
        const any: f64 = @bitCast(bits);
        if (std.math.isFinite(any)) try expectSameAsStd(any);
        const places = random.uintAtMost(u32, 8);
        const short = @as(f64, @floatFromInt(random.uintAtMost(u64, 100_000_000))) / std.math.pow(f64, 10, @floatFromInt(places));
        try expectSameAsStd(short);
        try expectSameAsStd(-short);
        try expectSameAsStd(@floatFromInt(random.uintAtMost(u64, 1 << 54)));
    }
}

test "[property] - [MGF decimal]: parses as std.fmt.parseFloat does, in one pass" {
    var prng = std.Random.DefaultPrng.init(0x6d67_6601);
    const random = prng.random();
    var buffer: [64]u8 = undefined;
    for (0..200_000) |_| {
        // Random digit strings with a point and an exponent, beyond the fast path too.
        var len: usize = 0;
        if (random.boolean()) {
            buffer[0] = '-';
            len = 1;
        }
        const whole = random.uintAtMost(usize, 22);
        for (0..whole) |_| {
            buffer[len] = '0' + random.uintLessThan(u8, 10);
            len += 1;
        }
        const fraction = random.uintAtMost(usize, 22);
        if (fraction != 0 or whole == 0) {
            buffer[len] = '.';
            len += 1;
            for (0..@max(fraction, @intFromBool(whole == 0))) |_| {
                buffer[len] = '0' + random.uintLessThan(u8, 10);
                len += 1;
            }
        }
        if (random.uintLessThan(u8, 4) == 0) {
            const printed = std.fmt.bufPrint(buffer[len..], "e{d}", .{random.intRangeAtMost(i32, -330, 310)}) catch unreachable;
            len += printed.len;
        }
        const token = buffer[0..len];
        const expected = std.fmt.parseFloat(f64, token) catch unreachable;
        if (!std.math.isFinite(expected)) {
            try std.testing.expectError(error.Overflow, parse(token));
            continue;
        }
        std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(try parse(token)))) catch |err| {
            std.debug.print("token {s}\n", .{token});
            return err;
        };
    }
}

test "[unit] - [MGF decimal]: parses the special spellings and refuses others" {
    try std.testing.expect(std.math.isNan(try parse("nan")));
    try std.testing.expect(std.math.isNan(try parse("NaN")));
    try std.testing.expectEqual(-std.math.inf(f64), try parse("-Infinity"));
    try std.testing.expectEqual(std.math.inf(f64), try parse("INF"));
    try std.testing.expectEqual(@as(f64, 0.5), try parse(".5"));
    try std.testing.expectEqual(@as(f64, 5), try parse("5."));
    try std.testing.expectEqual(@as(f64, 100), try parse("+1e2"));
    try std.testing.expect(std.math.signbit(try parse("-0")));
    for ([_][]const u8{ "", "+", ".", "e5", "1e", "1e+", "100,5", "1_000", "0x10", "1.2.3", "nanx", "in", "--1", "1 " }) |token|
        try std.testing.expectError(error.InvalidValue, parse(token));
    try std.testing.expectError(error.Overflow, parse("1e400"));
    // An exponent too long to hold, after many fraction zeros, still overflows.
    const zeros = 123_455;
    const long = try std.testing.allocator.alloc(u8, 2 + zeros + 1 + 8);
    defer std.testing.allocator.free(long);
    @memcpy(long[0..2], "0.");
    @memset(long[2..][0..zeros], '0');
    @memcpy(long[2 + zeros ..], "1e1234567");
    try std.testing.expectError(error.Overflow, parse(long));
    try std.testing.expectEqual(@as(f64, 0), try parse("1e-400"));
}
