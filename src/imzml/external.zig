//! An array's place in an imzML binary file, read from the terms of its `binaryDataArray`. The
//! external offset alone decides whether an array lies there. mzML's own lengths, which an imzML
//! document writes as zero, are never used, and nothing here checks a place against the file.
//!
//! `declared`, `Declared`, `storageOf`, and `refuseInline` are internal: the readers and the writer
//! of this namespace use them.

const std = @import("std");
const cv = @import("../cv/source.zig");
const encoding = @import("../binary/encoding.zig");
const model = @import("../mzml/model.zig");
const Terms = @import("parameters.zig").Terms;

const External = @This();

pub const Storage = enum(u3) {
    int8,
    int16,
    int32,
    int64,
    float32,
    float64,

    pub fn size(self: Storage) usize {
        return switch (self) {
            .int8 => 1,
            .int16 => 2,
            .int32, .float32 => 4,
            .int64, .float64 => 8,
        };
    }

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

offset: u64,
count: u64,
encoded_length: ?u64,
storage: Storage,
compression: Compression,
role: model.ArrayRole,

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

pub const Declared = struct {
    offset: ?cv.Param = null,
    count: ?cv.Param = null,
    encoded_length: ?cv.Param = null,
    external_data: ?cv.Param = null,
    storage: ?Storage = null,
    compression: ?Compression = null,
    role: model.ArrayRole = .other,
    failure: ?Error = null,
};

pub fn declared(array: model.Node, groups: []const cv.Group) Error!Declared {
    if (array.kind != .binary_data_array) return error.UnexpectedElement;
    var result: Declared = .{};
    var roles: [3]bool = @splat(false);
    var iterator: cv.ParamIterator(KNOWN) = .{ .entries = array.params, .groups = groups };
    while (try iterator.next()) |param| {
        const accession = param.accession orelse continue;
        if (cv.termNumber("IMS", accession.raw)) |number| switch (number) {
            imaging(Terms.EXTERNAL_OFFSET) => try setOnce(&result.offset, param),
            imaging(Terms.EXTERNAL_ARRAY_LENGTH) => try setOnce(&result.count, param),
            imaging(Terms.EXTERNAL_ENCODED_LENGTH) => try setOnce(&result.encoded_length, param),
            imaging(Terms.EXTERNAL_DATA) => if (result.external_data == null) {
                result.external_data = param.*;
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

const KNOWN = encoding.KNOWN ++ [_][]const u8{
    Terms.EXTERNAL_ARRAY_LENGTH.raw, Terms.EXTERNAL_ENCODED_LENGTH.raw, Terms.EXTERNAL_DATA.raw,
    Terms.INT8.raw,                  Terms.INT16.raw,                   model.Terms.MZ_ARRAY.raw,
    model.Terms.INTENSITY_ARRAY.raw, model.Terms.TIME_ARRAY.raw,
};

fn imaging(comptime accession: cv.Accession) u32 {
    return cv.termNumber("IMS", accession.raw).?;
}

fn setOnce(field: *?cv.Param, param: *const cv.Param) error{RepeatedParameter}!void {
    if (field.* != null) return error.RepeatedParameter;
    field.* = param.*;
}

pub fn byteLength(self: External) error{ MissingValue, LengthOverflow }!u64 {
    if (self.compression == .zlib) return self.encoded_length orelse error.MissingValue;
    return std.math.mul(u64, self.count, self.storage.size()) catch error.LengthOverflow;
}

pub fn storageOf(primitive: model.Primitive) Storage {
    return switch (primitive) {
        .float32 => .float32,
        .float64 => .float64,
        .int32 => .int32,
        .int64 => .int64,
    };
}

pub fn refuseInline(array: model.Node) error{InvalidStructure}!void {
    const binary = array.child(.binary) orelse return;
    const text = binary.text orelse return;
    if (std.mem.trim(u8, text, cv.XML_WHITESPACE).len != 0) return error.InvalidStructure;
}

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
