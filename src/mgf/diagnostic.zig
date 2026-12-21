//! What an MGF failure saves: plain values, valid after what saved them is gone. A line number
//! counts from 1, and a byte offset from the start of the input.

const std = @import("std");
const diagnostic_id = @import("../diagnostic_id.zig");
const Gzip = @import("../binary/zlib.zig").gzip.Decompressor;

const Diagnostic = @This();

pub const Id = diagnostic_id.Id;

pub const Operation = enum { read, interpret, write, index };

pub const Limit = enum {
    line_bytes,
    block_bytes,
    lines,
    header_bytes,
    records,
    index_bytes,
    id_search,
    decompressed_bytes,
};

pub const Field = enum { pepmass, charge, rtinseconds, scans, peak };

pub const Detail = union(enum) {
    none,
    limit: struct { name: Limit, maximum: u64, needed: ?u64 = null },
    field: Field,
};

id: Id,
code: anyerror,
operation: Operation,
line: ?u64 = null,
offset: ?u64 = null,
detail: Detail = .none,

pub fn idOf(code: anyerror) Id {
    return switch (code) {
        error.OutOfMemory => .out_of_memory,
        error.LimitExceeded => .limit_exceeded,
        error.InvalidStructure => .invalid_structure,
        error.TruncatedSource => .truncated_source,
        error.InvalidValue, error.Overflow => .invalid_value,
        error.InvalidState, error.FailedState => .invalid_state,
        error.InvalidOptions => .invalid_options,
        error.WriteFailed => .write_failed,
        error.AmbiguousId => .ambiguous_id,
        error.OutputTooSmall => .buffer_error,
        error.StaleSource => .source_changed,
        error.UnsupportedSource => .unsupported_source,
        error.UnsupportedEncoding => .xml_encoding_unavailable,
        error.Canceled => .canceled,
        else => .io_failed,
    };
}

pub fn ofGzip(gzip: ?*const Gzip, line: u64, offset: u64) ?Diagnostic {
    const source = gzip orelse return null;
    const cause = source.failure() orelse return null;
    if (cause == error.ReadFailed) return null;
    const capped = cause == error.LimitExceeded;
    return .{
        .id = if (capped) .limit_exceeded else .input_decompression_failed,
        .code = cause,
        .operation = .read,
        .line = line,
        .offset = offset,
        .detail = if (capped) .{ .limit = .{ .name = .decompressed_bytes, .maximum = source.options.?.output_bytes } } else .none,
    };
}

pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("[ZMZ{d:0>4}] {s}: {s} ({s})", .{
        @intFromEnum(self.id), @tagName(self.operation), self.id.description(), @errorName(self.code),
    });
    if (self.line) |line| try writer.print("; line={d}", .{line});
    if (self.offset) |offset| try writer.print("; input_byte={d}", .{offset});
    switch (self.detail) {
        .none => {},
        .limit => |limit| {
            try writer.print("; limit={s}; maximum={d}", .{ @tagName(limit.name), limit.maximum });
            if (limit.needed) |needed| try writer.print("; needed={d}", .{needed});
        },
        .field => |field| try writer.print("; field={s}", .{@tagName(field)}),
    }
}
