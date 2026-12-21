//! A saved imzML failure: values only, valid after the reader or binary file that saved it is
//! gone. IDs are shared with every format (`diagnostic_id.zig`).

const std = @import("std");
const diagnostic_id = @import("../diagnostic_id.zig");
const MzmlDiagnostic = @import("../mzml/diagnostic.zig");
const Uuid = @import("uuid.zig").Uuid;

const Diagnostic = @This();

pub const Id = diagnostic_id.Id;

/// What was being done when it failed.
pub const Operation = enum { open, read_header, read_record, read_array, verify, build_index, lookup, write_header, write_record, finish };

/// Which of the pair's two files the failure is about.
pub const File = enum { document, binary };

pub const Limit = MzmlDiagnostic.Limit;
pub const RecordPosition = MzmlDiagnostic.RecordPosition;

pub const Detail = union(enum) {
    none,
    /// The mzML layer's own report of a failure in the document, whole.
    document: MzmlDiagnostic,
    /// An array's place against the binary file: where it starts, the bytes it needs from there,
    /// and the file's size.
    place: struct { offset: u64, needed: u64, size: u64 },
    limit: struct { name: Limit, maximum: u64, needed: ?u64 = null },
    /// The bytes an array should decode to, and those its stream gave.
    size: struct { expected: u64, actual: u64 },
    /// The UUID the document declares (null when it declares none) and the one the binary file
    /// starts with. `guid_order` says the two are one identifier, the file's written as a GUID's
    /// little-endian memory.
    pair: struct { declared: ?Uuid, found: Uuid, guid_order: bool = false },
};

id: Id,
code: anyerror,
operation: Operation,
file: File,
/// The record being read, counted from zero within its kind.
record: ?RecordPosition = null,
/// The array's position among the record's arrays, in document order. A read through
/// `IndexedReader.read` or `readArray` gives 0 for the m/z array and 1 for the intensity array,
/// as `read` returns them.
array_position: ?usize = null,
detail: Detail = .none,

/// The report of an error in the binary file or in what the document says of it.
pub fn init(code: anyerror, operation: Operation, file: File, detail: Detail) Diagnostic {
    // A limit that names itself is a configured one; without a name the size did not fit at all.
    const id: Id = if (code == error.LimitExceeded and detail == .limit) .limit_exceeded else idOf(code, operation);
    return .{ .id = id, .code = code, .operation = operation, .file = file, .detail = detail };
}

/// The report of a failure the mzML layer saved while it read the document.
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

/// The ID for an error zmz.imzml returns. A checksum that differs is the file's when verifying
/// and a compressed array's own when reading one.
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
