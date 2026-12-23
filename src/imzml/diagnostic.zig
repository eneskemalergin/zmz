//! What an imzML failure saves: plain values, valid after the reader or the file that saved them is
//! gone. A failure in the document carries the mzML layer's own report. `ofDetail` is internal.

const std = @import("std");
const diagnostic_id = @import("../diagnostic_id.zig");
const MzmlDiagnostic = @import("../mzml/diagnostic.zig");
const Uuid = @import("uuid.zig").Uuid;

const Diagnostic = @This();

pub const Id = diagnostic_id.Id;

pub const Operation = enum { open, read_header, read_record, read_array, verify, build_index, lookup, write_header, write_record, finish };

pub const File = enum { document, binary };

pub const Limit = MzmlDiagnostic.Limit;
pub const RecordPosition = MzmlDiagnostic.RecordPosition;

pub const Detail = union(enum) {
    none,
    document: MzmlDiagnostic,
    place: struct { offset: u64, needed: u64, size: u64 },
    limit: struct { name: Limit, maximum: u64, needed: ?u64 = null },
    size: struct { expected: u64, actual: u64 },
    pair: struct { declared: ?Uuid, found: Uuid, guid_order: bool = false },
};

id: Id,
code: anyerror,
operation: Operation,
file: File,
record: ?RecordPosition = null,
array_position: ?usize = null,
detail: Detail = .none,

pub fn init(code: anyerror, operation: Operation, file: File, detail: Detail) Diagnostic {
    const id: Id = if (code == error.LimitExceeded and detail == .limit) .limit_exceeded else idOf(code, operation);
    return .{ .id = id, .code = code, .operation = operation, .file = file, .detail = detail };
}

pub fn ofDocument(report: MzmlDiagnostic, operation: Operation) Diagnostic {
    return .{
        .id = report.id,
        .code = report.code,
        .operation = operation,
        .file = .document,
        .record = report.record,
        .array_position = report.array_position,
        .detail = .{ .document = report },
    };
}

pub fn ofDetail(detail: MzmlDiagnostic.Detail) Detail {
    return switch (detail) {
        .limit => |limit| .{ .limit = .{ .name = limit.name, .maximum = limit.maximum, .needed = limit.needed } },
        .size => |size| .{ .size = .{ .expected = size.expected, .actual = size.actual } },
        else => .none,
    };
}

pub fn idOf(code: anyerror, operation: Operation) Id {
    if (code == error.PairMismatch) return .pair_mismatch;
    if (code == error.ChecksumMismatch and operation == .verify) return .checksum_mismatch;
    return MzmlDiagnostic.initAny(code, .decode_array, .array, .none).id;
}

pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("[ZMZ{d:0>4}] {s}: {s} ({s}); file={s}", .{
        @intFromEnum(self.id), @tagName(self.operation), self.id.description(), @errorName(self.code), @tagName(self.file),
    });
    if (self.record) |record| try writer.print("; {s}_ordinal={d}", .{ @tagName(record.kind), record.ordinal });
    if (self.array_position) |position| try writer.print("; array_position={d}", .{position});
    switch (self.detail) {
        .none => {},
        .document => |report| try writer.print("; document: {f}", .{report}),
        .place => |place| try writer.print("; offset={d}; needed={d}; file_size={d}", .{ place.offset, place.needed, place.size }),
        .limit => |limit| {
            try writer.print("; limit={s}; maximum={d}", .{ @tagName(limit.name), limit.maximum });
            if (limit.needed) |needed| try writer.print("; needed={d}", .{needed});
        },
        .size => |size| try writer.print("; expected={d}; actual={d}; unit=bytes", .{ size.expected, size.actual }),
        .pair => |pair| {
            if (pair.declared) |declared| try writer.print("; declared={f}", .{declared}) else try writer.writeAll("; declared=none");
            try writer.print("; found={f}", .{pair.found});
            if (pair.guid_order) try writer.writeAll("; guid_order=true");
        },
    }
}
