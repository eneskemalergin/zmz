//! An array's place in an imzML binary file, read from the terms of its `binaryDataArray`.
//!
//! The place comes from the array's own imaging terms and never from `arrayLength`,
//! `defaultArrayLength`, or `encodedLength`, which an imzML document writes as zero. Nothing here
//! reads the binary file or checks a place against it.
//!
//! `declared`, `Declared`, `storageOf`, and `refuseInline` are internal: the readers and the writer
//! of this namespace use them.

const std = @import("std");
const cv = @import("../cv/source.zig");
const encoding = @import("../binary/encoding.zig");
const model = @import("../mzml/model.zig");
const Terms = @import("parameters.zig").Terms;

const External = @This();

/// How the values lie in the binary file: little-endian, in mzML's four types or the two narrow
/// signed integers of the imaging vocabulary.
pub const Storage = enum(u3) {
    int8,
    int16,
    int32,
    int64,
    float32,
    float64,

    /// Bytes for one stored value.
    pub fn size(self: Storage) usize {
        return switch (self) {
            .int8 => 1,
            .int16 => 2,
            .int32, .float32 => 4,
            .int64, .float64 => 8,
        };
    }

    /// The type of the values a read returns: the narrow integers widen to `int32`.
    pub fn primitive(self: Storage) model.Primitive {
        return switch (self) {
            .int8, .int16, .int32 => .int32,
            .int64 => .int64,
            .float32 => .float32,
            .float64 => .float64,
        };
    }
};

pub const Compression = enum { none, zlib };

pub const Error = model.EncodingError || model.ParameterError || cv.ValueError;

/// The byte offset of the array's first byte, from `Terms.EXTERNAL_OFFSET`.
offset: u64,
/// The number of values, from `Terms.EXTERNAL_ARRAY_LENGTH`.
count: u64,
/// The bytes the array takes in the file as the document states them, from
/// `Terms.EXTERNAL_ENCODED_LENGTH`; null when absent. It rules a zlib array, whose bytes cannot be
/// counted from its values; for an uncompressed array the bytes are `count` times the stored size
/// whatever this says.
encoded_length: ?u64,
storage: Storage,
compression: Compression,
role: model.ArrayRole,

/// Reads the place of one `binaryDataArray`, looking through its parameter groups. Returns null
/// for an array without an external offset, which keeps its values as Base64 text in the document
/// and is decoded as any mzML array is; its other terms are not judged here. The offset alone
/// decides: `Terms.EXTERNAL_DATA`, which files leave out, is not read.
///
/// For an array with an offset: a missing array length is `MissingValue`; a value that is not a
/// number is `InvalidValue` and a negative one `Overflow`; a missing type or compression term is
/// `MissingPrimitive` or `MissingCompression`; terms that disagree are `ConflictingPrimitive` or
/// `ConflictingCompression`; and a type or compression that cannot be read from a binary file
/// (16-bit floats, strings, Numpress, Zstandard) is `UnsupportedEncoding`.
pub fn read(array: model.Node, groups: []const cv.Group) Error!?External {
    const found = try declared(array, groups);
    const place = found.offset orelse return null;
    if (found.failure) |err| return err;
    return .{
        .offset = try cv.parseInteger(u64, place.value),
        .count = try cv.parseInteger(u64, (found.count orelse return error.MissingValue).value),
        .encoded_length = if (found.encoded_length) |param| try cv.parseInteger(u64, param.value) else null,
        .storage = found.storage orelse return error.MissingPrimitive,
        .compression = found.compression orelse return error.MissingCompression,
        .role = found.role,
    };
}

/// What a `binaryDataArray` declares, each term found or not, for the reader and the writer of
/// this namespace. `failure` is the first type or compression term that disagrees with another or
/// that no binary file read supports.
pub const Declared = struct {
    offset: ?cv.Param = null,
    count: ?cv.Param = null,
    encoded_length: ?cv.Param = null,
    /// The first `Terms.EXTERNAL_DATA` in effect, as written.
    external_data: ?cv.Param = null,
    storage: ?Storage = null,
    compression: ?Compression = null,
    role: model.ArrayRole = .other,
    failure: ?Error = null,
};

/// Collects an array's terms in one pass over its effective parameters. A repeated offset, array
/// length, or encoded length is `RepeatedParameter`.
pub fn declared(array: model.Node, groups: []const cv.Group) Error!Declared {
    if (array.kind != .binary_data_array) return error.UnexpectedElement;
    var result: Declared = .{};
    var roles: [3]bool = @splat(false);
    var iterator: cv.EffectiveIterator = .{ .entries = array.params, .groups = groups };
    while (try cv.nextEntry(&iterator)) |entry| {
        if (entry.* != .cv) continue;
        const accession = entry.cv.accession orelse continue;
        if (cv.termNumber("IMS", accession.raw)) |number| switch (number) {
            imaging(Terms.EXTERNAL_OFFSET) => try setOnce(&result.offset, &entry.cv),
            imaging(Terms.EXTERNAL_ARRAY_LENGTH) => try setOnce(&result.count, &entry.cv),
            imaging(Terms.EXTERNAL_ENCODED_LENGTH) => try setOnce(&result.encoded_length, &entry.cv),
            imaging(Terms.EXTERNAL_DATA) => if (result.external_data == null) {
                result.external_data = entry.cv;
            },
            else => {},
        } else inline for (.{ model.Terms.MZ_ARRAY, model.Terms.INTENSITY_ARRAY, model.Terms.TIME_ARRAY }, 0..) |term, i| {
            if (accession.eql(term)) roles[i] = true;
        }
        if (result.failure != null) continue;
        switch (termOf(accession)) {
            .other => {},
            .unsupported => result.failure = error.UnsupportedEncoding,
            .storage => |selected| {
                if (result.storage != null and result.storage.? != selected) result.failure = error.ConflictingPrimitive;
                result.storage = selected;
            },
            .compression => |selected| {
                if (result.compression != null and result.compression.? != selected) result.failure = error.ConflictingCompression;
                result.compression = selected;
            },
        }
    }
    result.role = if (roles[0]) .mz else if (roles[1]) .intensity else if (roles[2]) .time else .other;
    return result;
}

fn imaging(comptime accession: cv.Accession) u32 {
    return cv.termNumber("IMS", accession.raw).?;
}

fn setOnce(field: *?cv.Param, param: *const cv.Param) error{RepeatedParameter}!void {
    if (field.* != null) return error.RepeatedParameter;
    field.* = param.*;
}

/// The bytes the array takes in the binary file: the encoded length for a zlib array
/// (`MissingValue` without one), otherwise `count` times the stored size (`LengthOverflow` when
/// that does not fit).
pub fn byteLength(self: External) error{ MissingValue, LengthOverflow }!u64 {
    if (self.compression == .zlib) return self.encoded_length orelse error.MissingValue;
    return std.math.mul(u64, self.count, self.storage.size()) catch error.LengthOverflow;
}

// How values of one of mzML's types are stored.
pub fn storageOf(primitive: model.Primitive) Storage {
    return switch (primitive) {
        .float32 => .float32,
        .float64 => .float64,
        .int32 => .int32,
        .int64 => .int64,
    };
}

// An array with a place in the binary file has no values in the document: two sources of values for
// one array cannot both be right.
pub fn refuseInline(array: model.Node) error{InvalidStructure}!void {
    const binary = array.child(.binary) orelse return;
    const text = binary.text orelse return;
    if (std.mem.trim(u8, text, cv.XML_WHITESPACE).len != 0) return error.InvalidStructure;
}

// What an accession declares about how an array is stored. A type or compression that cannot be
// read from a binary file is `unsupported`.
const Term = union(enum) { other, storage: Storage, compression: Compression, unsupported };

fn termOf(accession: cv.Accession) Term {
    if (cv.termNumber("IMS", accession.raw)) |number| return switch (number) {
        imaging(Terms.INT8) => .{ .storage = .int8 },
        imaging(Terms.INT16) => .{ .storage = .int16 },
        else => .other,
    };
    return switch (encoding.encodingTerm(accession.raw) orelse return .other) {
        .primitive => |primitive| .{ .storage = storageOf(primitive) },
        .compression => |pipeline| switch (pipeline) {
            .none => .{ .compression = .none },
            .zlib => .{ .compression = .zlib },
            else => .unsupported,
        },
        .unsupported => .unsupported,
    };
}
