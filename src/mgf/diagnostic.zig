//! A saved MGF failure: values only, valid after the reader, block, writer, or index that saved it
//! is gone. IDs are shared with every format (`diagnostic_id.zig`); a line number counts from 1 and
//! a byte offset from the start of the input.

const std = @import("std");

const Diagnostic = @This();

pub const Id = @import("../diagnostic_id.zig").Id;

/// What was being done when it failed.
pub const Operation = enum { read, interpret, write, index };

pub const Limit = enum {
    line_bytes,
    block_bytes,
    lines,
    header_bytes,
    records,
    index_bytes,
    /// The fixed number of steps one search for a title takes.
    id_search,
};

/// The value an accessor was reading.
pub const Field = enum { pepmass, charge, rtinseconds, scans, peak };

pub const Detail = union(enum) {
    none,
    limit: struct { name: Limit, maximum: u64, needed: ?u64 = null },
    field: Field,
};

id: Id,
code: anyerror,
operation: Operation,
/// The line the failure is on, when it is on one.
line: ?u64 = null,
/// The byte offset of that line's start.
offset: ?u64 = null,
detail: Detail = .none,

/// The ID for an error zmz.mgf returns.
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
