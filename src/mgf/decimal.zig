//! Numbers in MGF text: one-pass parsing and shortest round-trip formatting of `f64`. The module is
//! internal.
//!
//! Parsing accepts the shared decimal grammar (`number.zig`: digits with an optional point and
//! exponent, a leading sign, `INF`, `-INF`, `NaN`) and also `nan`, `inf`, and `infinity` in any
//! case with an optional sign, the spellings C, Python, and Rust print. A value whose digits fit
//! 53 bits and whose power of ten is at most 22 is converted exactly with one correctly rounded
//! operation (Clinger's fast path). A longer one of at most 19 digits, such as an m/z written with
//! every digit of its double, is converted with one or two integer products (Eisel and Lemire's
//! algorithm); every other value goes to `std.fmt.parseFloat`.
//!
//! Formatting writes the shortest decimal that reads back to the same value, the digits Ryu gives:
//! from 1e-5 to below 1e16 without an exponent, found with three integer products, and otherwise in
//! Ryu's scientific form, from `std.fmt.float.render`.

const std = @import("std");

pub const Error = error{ InvalidValue, Overflow };

// Bytes `format` may write, some of them past the text it returns.
pub const MAX_BYTES = std.fmt.float.min_buffer_size;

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
// Digits a `u64` always holds.
const MAX_DIGITS = 19;

// The number at `start`, read in one pass: its value, as `parse` gives it, and where it ends. Null
// when there is none, or one that only `parse` reads: a word, more than 19 digits, or a power of
// ten too large for the exact conversions.
pub fn scan(bytes: []const u8, start: usize) ?struct { value: f64, end: usize } {
    var at = start;
    // Both signs, and little else, come before the point and the digits.
    const signed = at < bytes.len and bytes[at] < '.' and (bytes[at] == '-' or bytes[at] == '+');
    if (signed) at += 1;
    var number: u64 = 0;
    const first = at;
    at = takeDigits(bytes, first, &number);
    var digits = at - first;
    var fraction: usize = 0;
    if (at < bytes.len and bytes[at] == '.') {
        const point = at;
        at = takeDigits(bytes, point + 1, &number);
        fraction = at - point - 1;
        digits += fraction;
    }
    if (digits == 0 or digits > MAX_DIGITS) return null;
    const value = if (at < bytes.len and bytes[at] | 0x20 == 'e') scaled: {
        var exponent: u64 = 0;
        const sign = at + 1;
        const negative = sign < bytes.len and bytes[sign] == '-';
        const from = sign + @intFromBool(negative or (sign < bytes.len and bytes[sign] == '+'));
        at = takeDigits(bytes, from, &exponent);
        if (at == from or at - from > 4) return null;
        const power = if (negative) -@as(i32, @intCast(exponent)) else @as(i32, @intCast(exponent));
        break :scaled timesPowerOfTen(number, power - @as(i32, @intCast(fraction))) orelse return null;
    } else quotient(number, fraction);
    return .{ .value = if (signed and bytes[start] == '-') -value else value, .end = at };
}

// `number` times 10^`power`, correctly rounded, where one exact conversion gives it.
fn timesPowerOfTen(number: u64, power: i32) ?f64 {
    if (power <= 0 and power >= -MAX_DIGITS) return quotient(number, @intCast(-power));
    if (number > MAX_EXACT or @abs(power) >= POW10.len) return null;
    const value: f64 = @floatFromInt(number);
    return if (power < 0) value / POW10[@intCast(-power)] else value * POW10[@intCast(power)];
}

// Adds the digits at `start` to `number`, up to eight a step, and returns where they end. A number
// of more than 19 digits wraps.
fn takeDigits(bytes: []const u8, start: usize, number: *u64) usize {
    const powers = comptime powers: {
        var table: [9]u64 = undefined;
        for (&table, 0..) |*entry, i| entry.* = std.math.pow(u64, 10, i);
        break :powers table;
    };
    var at = start;
    while (bytes.len - at >= 8) {
        const word = std.mem.readInt(u64, bytes[at..][0..8], .little);
        // Sets the high bit of the first byte that is not a digit and of none before it.
        const other = ((word +% 0x4646464646464646) | (word -% 0x3030303030303030)) & 0x8080808080808080;
        const count = @ctz(other) / 8;
        if (count == 0) return at;
        // Shifted to the word's end, the digits have zeros before them. Neighbours then join into
        // pairs, fours, and the whole.
        var value = (word & 0x0f0f0f0f0f0f0f0f) << @intCast(64 - 8 * @as(u7, count));
        value = (value *% (10 << 8 | 1) >> 8) & 0x00ff00ff00ff00ff;
        value = (value *% (100 << 16 | 1) >> 16) & 0x0000ffff0000ffff;
        value = value *% (10_000 << 32 | 1) >> 32;
        number.* = number.* *% powers[count] +% value;
        at += count;
        if (count < 8) return at;
    }
    while (at < bytes.len and isDigit(bytes[at])) : (at += 1) number.* = number.* *% 10 +% (bytes[at] - '0');
    return at;
}

// `number` over 10^`fraction`, correctly rounded; `fraction` is at most 19.
fn quotient(number: u64, fraction: usize) f64 {
    if (number <= MAX_EXACT) return @as(f64, @floatFromInt(number)) / POW10[fraction];
    // The number, its highest bit moved to bit 63, times the first 64 bits of the power's
    // reciprocal, gives the 53 bits of the result and more. When the bits below them are all set, a
    // carry from the reciprocal's next 64 bits could still reach them, so those are multiplied too.
    const shift: u6 = @intCast(@clz(number));
    const reciprocal = RECIPROCALS[fraction];
    const first = @as(u128, number << shift) * @as(u64, @truncate(reciprocal >> 64));
    var high: u64 = @truncate(first >> 64);
    var low: u64 = @truncate(first);
    if (high & 0x1ff == 0x1ff) {
        const second: u64 = @truncate((@as(u128, number << shift) * @as(u64, @truncate(reciprocal))) >> 64);
        low, const carry = @addWithOverflow(low, second);
        high += carry;
    }
    const top: u6 = @intCast(high >> 63);
    // 54 bits: the result's and the one that rounds it.
    const drop = top + 9;
    var bits = high >> drop;
    // A value halfway between two doubles, which only a fraction of at most four digits can be,
    // goes to the even one.
    if (low <= 1 and fraction <= 4 and bits & 3 == 1 and bits << drop == high) bits -= 1;
    bits = (bits + (bits & 1)) >> 1;
    const exponent = @as(u64, 1023 + 63) + top - shift - (fraction * 217706 + 0xffff) / 0x10000;
    // The sum carries a result rounded up to a power of two into the exponent.
    return @bitCast(((exponent - 1) << 52) + bits);
}

// The first 128 bits of 1 / 5^n, rounded up, the highest one set.
const RECIPROCALS = blk: {
    @setEvalBranchQuota(10_000);
    var table: [MAX_DIGITS + 1]u128 = undefined;
    for (&table, 0..) |*entry, n| {
        const power = std.math.pow(u128, 5, n);
        const bits = 128 - @clz(power - 1);
        entry.* = if (n == 0) 1 << 127 else @intCast((@as(u256, 1) << (127 + bits)) / power + 1);
    }
    break :blk table;
};

// Parses one whole token; white space is not trimmed.
pub fn parse(token: []const u8) Error!f64 {
    if (scan(token, 0)) |number| if (number.end == token.len) return number.value;
    if (!isDecimal(token)) return special(token);
    const value = std.fmt.parseFloat(f64, token) catch return error.InvalidValue;
    if (!std.math.isFinite(value)) return error.Overflow;
    return value;
}

// Whether a token is digits with an optional sign, point, and exponent, of any length.
fn isDecimal(token: []const u8) bool {
    var ignored: u64 = 0;
    const first = @intFromBool(token.len != 0 and (token[0] == '+' or token[0] == '-'));
    var at = takeDigits(token, first, &ignored);
    var digits = at - first;
    if (at < token.len and token[at] == '.') {
        const point = at;
        at = takeDigits(token, point + 1, &ignored);
        digits += at - point - 1;
    }
    if (digits == 0) return false;
    if (at < token.len and token[at] | 0x20 == 'e') {
        const from = at + 1 + @intFromBool(at + 1 < token.len and (token[at + 1] == '+' or token[at + 1] == '-'));
        at = takeDigits(token, from, &ignored);
        if (at == from) return false;
    }
    return at == token.len;
}

fn special(token: []const u8) Error!f64 {
    const word = if (token.len != 0 and (token[0] == '+' or token[0] == '-')) token[1..] else token;
    if (std.ascii.eqlIgnoreCase(word, "nan")) return std.math.nan(f64);
    if (std.ascii.eqlIgnoreCase(word, "inf") or std.ascii.eqlIgnoreCase(word, "infinity"))
        return if (token[0] == '-') -std.math.inf(f64) else std.math.inf(f64);
    return error.InvalidValue;
}

inline fn isDigit(byte: u8) bool {
    return byte -% '0' < 10;
}

// Writes at the buffer's start the shortest decimal that reads back to `value`, which must be
// finite.
pub fn format(buffer: *[MAX_BYTES]u8, value: f64) []const u8 {
    std.debug.assert(std.math.isFinite(value));
    const magnitude = @abs(value);
    if (magnitude >= 1e-5 and magnitude < 1e16) return render(buffer, value < 0, shortest(magnitude));
    if (magnitude == 0) {
        const text = if (std.math.signbit(value)) "-0" else "0";
        @memcpy(buffer[0..text.len], text);
        return buffer[0..text.len];
    }
    return std.fmt.float.render(buffer, value, .{ .mode = .scientific }) catch unreachable;
}

// `digits` times 10^`exponent`.
const Decimal = struct { digits: u64, exponent: i32 };

// The shortest decimal that reads back to `magnitude`, from 1e-5 to below 1e16, and the closest to
// it of that length: Giulietti's Schubfach algorithm. It may end in zeros.
//
// Two of its rules change nothing in this range and are left out: a point halfway between two
// doubles, which may round to either, never has fewer digits than they do; and the double below a
// power of two is half as far away, but no shorter decimal lies in that gap below any of them.
fn shortest(magnitude: f64) Decimal {
    const bits: u64 = @bitCast(magnitude);
    const significand = bits & (1 << 52) - 1 | 1 << 52;
    const exponent = @as(i32, @intCast(bits >> 52)) - 1075;
    // The power of ten just below the distance between two doubles, by integer logarithms.
    const power = exponent * 1262611 >> 22;
    const shift: u6 = @intCast(exponent + (-power * 1741647 >> 19) + 1);
    // The value and the points halfway to its neighbours, in quarters of that power, with a bit for
    // what lies below them.
    const scale = POWERS_OF_TEN[@intCast(-power)];
    const lower = scaled(scale, (4 * significand - 2) << shift);
    const middle = scaled(scale, (4 * significand) << shift);
    const upper = scaled(scale, (4 * significand + 2) << shift);
    const digits = middle / 4;
    // One digit fewer when exactly one such decimal lies between the points.
    const tens = digits / 10;
    const down = lower <= 40 * tens;
    const up = 40 * tens + 40 <= upper;
    if (down != up) return .{ .digits = tens + @intFromBool(up), .exponent = power + 1 };
    const below = lower <= 4 * digits;
    const above = 4 * digits + 4 <= upper;
    if (below != above) return .{ .digits = digits + @intFromBool(above), .exponent = power };
    // Both do: the closer one, or of two as close the even one.
    const half = 4 * digits + 2;
    return .{ .digits = digits + @intFromBool(middle > half or (middle == half and digits & 1 == 1)), .exponent = power };
}

// The high 64 bits of a product, the lowest one set when any bit below them is.
fn scaled(power: u64, number: u64) u64 {
    const product = @as(u128, power) * number;
    return @as(u64, @truncate(product >> 64)) | @intFromBool(@as(u64, @truncate(product)) != 0);
}

// 10^n with its highest bit moved to bit 63, which is 5^n moved there; exact, as 5^21 has 49 bits.
const POWERS_OF_TEN = blk: {
    var table: [22]u64 = undefined;
    for (&table, 0..) |*entry, n| {
        const power = std.math.pow(u64, 5, n);
        entry.* = power << @clz(power);
    }
    break :blk table;
};

fn render(buffer: *[MAX_BYTES]u8, negative: bool, decimal: Decimal) []const u8 {
    // The digits in a field of 17, with the zeros a positive exponent adds after them.
    var field: [48]u8 = @splat('0');
    const rest = decimal.digits % 10_000_000_000_000_000;
    field[0] += @intCast(decimal.digits / 10_000_000_000_000_000);
    const high = eightDigits(@intCast(rest / 100_000_000));
    const low = eightDigits(@intCast(rest % 100_000_000));
    std.mem.writeInt(u64, field[1..9], high | ZEROS, .little);
    std.mem.writeInt(u64, field[9..17], low | ZEROS, .little);
    const first = if (field[0] != '0') 0 else if (high != 0) 1 + @ctz(high) / 8 else 9 + @as(usize, @ctz(low) / 8);
    const last = if (low != 0) 17 - @as(usize, @clz(low) / 8) else 9 - @as(usize, @clz(high) / 8);
    // Where the point falls in the field; before it starts for a value below 1e-1.
    const point: usize = @intCast(@max(0, 17 + decimal.exponent));
    buffer[0] = '-';
    var len: usize = @intFromBool(negative);
    if (first < point) {
        buffer[len..][0..16].* = field[first..][0..16].*;
        len += point - first;
        if (last <= point) return buffer[0..len];
        buffer[len] = '.';
        buffer[len + 1 ..][0..24].* = field[point..][0..24].*;
        return buffer[0 .. len + 1 + last - point];
    }
    const zeros: usize = @intCast(@as(i32, @intCast(first)) - 17 - decimal.exponent);
    buffer[len..][0..8].* = "0.000000".*;
    len += 2 + zeros;
    buffer[len..][0..24].* = field[first..][0..24].*;
    return buffer[0 .. len + last - first];
}

const ZEROS: u64 = 0x3030303030303030;

// The eight digits of a number, one a byte, the first in the lowest one.
fn eightDigits(number: u32) u64 {
    // Split into fours, pairs, and digits, all of a step at once: each product is the quotient by
    // 100 or 10 of every lane.
    const fours = @as(u64, number / 10_000) | @as(u64, number % 10_000) << 32;
    const hundreds = (fours * 10486 >> 20) & 0x7f0000007f;
    const pairs = hundreds | (fours - hundreds * 100) << 16;
    const tens = (pairs * 103 >> 10) & 0x000f000f000f000f;
    return tens | (pairs - tens * 10) << 8;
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
    const exact = [_][]const u8{
        "9007199254740992",        "9007199254740993",       "1e22",                "1e23",
        "1e-22",                   "1e-23",                  "4.5e22",              "123456789012345678901",
        "123456789012345678900",   "1234567890123456789000", "0.1",                 "-0",
        "0.000000000000000000001", "9007199254740991e-22",   "9007199254740991e22", "1e00005",
        "12E-00003",               "+0e99999",               "-1.5e+3",             "15e-1",
    };
    // One past the exact bound, and powers of ten one past the exact ones, where a fast path would
    // round twice.
    const rounded_once = [_][]const u8{ "9007199254740993e-16", "9007199254740993e-22", "3e23", "7e-23" };
    // Halfway between two doubles, one of them even, and values whose second product carries.
    const halfway = [_][]const u8{ "11434813401807437", "4662160845133608.5", "3345816927885109.25", "2004542639311943.125", "802310500377625.5625" };
    const carried = [_][]const u8{ "51547528168350668.00", "347756220217675232.0", "33141291687781558.0" };
    for (exact ++ rounded_once ++ halfway ++ carried) |token| {
        const expected = try std.fmt.parseFloat(f64, token);
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(try parse(token))));
    }
}

test "[property] - [MGF decimal]: formats every value as Ryu does and reads it back" {
    var prng = std.Random.DefaultPrng.init(0x6d67_6600);
    const random = prng.random();
    // Every power of two that is written without an exponent: the double below it is half as far
    // away as the one above.
    for (0..80) |i| {
        const power: u64 = @bitCast(std.math.ldexp(@as(f64, 1), @as(i32, @intCast(i)) - 20));
        for ([_]u64{ power - 1, power, power + 1 }) |bits| try expectSameAsStd(@bitCast(bits));
    }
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
    for ([_][]const u8{ "", "+", ".", "+.", "e5", "1e", "1e+", "1e5.", "1ee5", "100,5", "1_000", "0x10", "1.2.3", "nanx", "in", "--1", "1 " }) |token|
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
