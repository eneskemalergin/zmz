//! The identifier that an imzML pair shares: 16 bytes at the start of the binary file, in RFC 4122
//! order, and their hexadecimal text in the document. `guidOrder` is the same identifier as a
//! Microsoft GUID lies in memory, which some writers put into the file.

const std = @import("std");

pub const Uuid = struct {
    bytes: [16]u8,

    const HYPHENS = [_]usize{ 8, 13, 18, 23 };

    pub fn parse(written: []const u8) error{InvalidValue}!Uuid {
        var digits = written;
        if (digits.len >= 2 and digits[0] == '{' and digits[digits.len - 1] == '}') digits = digits[1 .. digits.len - 1];
        const hyphenated = digits.len == 36;
        if (!hyphenated and digits.len != 32) return error.InvalidValue;
        var result: Uuid = .{ .bytes = undefined };
        var position: usize = 0;
        for (&result.bytes) |*byte| {
            if (hyphenated and std.mem.indexOfScalar(usize, &HYPHENS, position) != null) {
                if (digits[position] != '-') return error.InvalidValue;
                position += 1;
            }
            const high = std.fmt.charToDigit(digits[position], 16) catch return error.InvalidValue;
            const low = std.fmt.charToDigit(digits[position + 1], 16) catch return error.InvalidValue;
            byte.* = high << 4 | low;
            position += 2;
        }
        return result;
    }

    pub fn text(self: Uuid) [36]u8 {
        var result: [36]u8 = undefined;
        var position: usize = 0;
        for (self.bytes) |byte| {
            if (std.mem.indexOfScalar(usize, &HYPHENS, position) != null) {
                result[position] = '-';
                position += 1;
            }
            result[position..][0..2].* = std.fmt.hex(byte);
            position += 2;
        }
        return result;
    }

    pub fn format(self: Uuid, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(&self.text());
    }

    pub fn eql(self: Uuid, other: Uuid) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }

    pub fn guidOrder(self: Uuid) Uuid {
        var result = self;
        std.mem.reverse(u8, result.bytes[0..4]);
        std.mem.reverse(u8, result.bytes[4..6]);
        std.mem.reverse(u8, result.bytes[6..8]);
        return result;
    }
};
