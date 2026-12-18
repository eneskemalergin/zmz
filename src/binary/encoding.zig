//! Maps established mzML encoding declarations to binary pipelines and back.
//!
//! `model` re-exports the caller-facing types. `classify`, `Terms`, and the accession lookups are
//! internal: the model, the readers, and the builder classify and write array declarations with
//! them.

const std = @import("std");
const cv = @import("../cv/source.zig");
const numpress = @import("numpress.zig");

pub const Primitive = enum {
    float32,
    float64,
    int32,
    int64,

    pub fn of(comptime T: type) Primitive {
        return switch (T) {
            f32 => .float32,
            f64 => .float64,
            i32 => .int32,
            i64 => .int64,
            else => @compileError("array values must be f32, f64, i32, or i64"),
        };
    }

    pub fn Type(comptime self: Primitive) type {
        return switch (self) {
            .float32 => f32,
            .float64 => f64,
            .int32 => i32,
            .int64 => i64,
        };
    }

    pub fn size(self: Primitive) usize {
        return switch (self) {
            .float32, .int32 => 4,
            .float64, .int64 => 8,
        };
    }
};

/// Names follow encoding order before Base64.
pub const Pipeline = enum {
    none,
    zlib,
    linear,
    pic,
    slof,
    linear_zlib,
    pic_zlib,
    slof_zlib,
    zstd,
    /// The bytes of the declared primitive in planes, byte 0 of every value first (little
    /// endian), then Zstandard.
    shuffle_zstd,
    linear_zstd,
    pic_zstd,
    slof_zstd,

    /// The Numpress step, applied before optional zlib or Zstandard.
    pub fn transform(self: Pipeline) ?numpress.Transform {
        return switch (self) {
            .none, .zlib, .zstd, .shuffle_zstd => null,
            .linear, .linear_zlib, .linear_zstd => .linear,
            .pic, .pic_zlib, .pic_zstd => .pic,
            .slof, .slof_zlib, .slof_zstd => .slof,
        };
    }

    pub fn hasZlib(self: Pipeline) bool {
        return self.compression() == .zlib;
    }

    pub fn hasZstd(self: Pipeline) bool {
        return self.compression() == .zstd;
    }

    /// The general-purpose compression applied last, before Base64.
    pub fn compression(self: Pipeline) enum { none, zlib, zstd } {
        return switch (self) {
            .none, .linear, .pic, .slof => .none,
            .zlib, .linear_zlib, .pic_zlib, .slof_zlib => .zlib,
            .zstd, .shuffle_zstd, .linear_zstd, .pic_zstd, .slof_zstd => .zstd,
        };
    }

    pub fn isShuffled(self: Pipeline) bool {
        return self == .shuffle_zstd;
    }

    pub fn isNumpress(self: Pipeline) bool {
        return self.transform() != null;
    }
};

/// A recognized established encoding. Unknown metadata remains in the source node.
pub const Encoding = struct {
    primitive: Primitive,
    pipeline: Pipeline,

    /// The primitive of decoded values: f64 for Numpress, the declared primitive otherwise.
    pub fn decodedPrimitive(self: Encoding) Primitive {
        return if (self.pipeline.isNumpress()) .float64 else self.primitive;
    }

    /// The pipeline to decode a payload with. Some producers omit the compressed stream of an
    /// empty array, so an empty zlib or Zstandard array without Base64 characters decodes
    /// uncompressed.
    pub fn payloadPipeline(self: Encoding, value_count: usize, empty_text: bool) Pipeline {
        const omitted = self.pipeline == .zlib or self.pipeline == .zstd or self.pipeline == .shuffle_zstd;
        return if (value_count == 0 and omitted and empty_text) .none else self.pipeline;
    }
};

/// The imzML term that puts an array's values at an offset of a second, binary file. An array
/// that carries it keeps no values in the document, so no encoding can decode it from there.
pub const EXTERNAL_OFFSET = "IMS:1000102";

/// Failures when selecting an encoding, distinct from malformed payload bytes.
pub const Error = cv.ExpansionError || error{
    MissingPrimitive,
    MissingCompression,
    ConflictingPrimitive,
    ConflictingCompression,
    UnsupportedEncoding,
};

/// What one CV accession declares about an array's encoding. An unsupported term says which
/// declaration it is: a binary data type or a compression.
pub const EncodingTerm = union(enum) {
    primitive: Primitive,
    compression: Pipeline,
    unsupported: enum { primitive, compression },
};

// The terms classified so far, for a parameter list read in runs: add classifies one more run
// and returns what classify returns for every run added, without revisiting the others.
pub const Terms = struct {
    primitive: ?Primitive = null,
    pipeline: ?Pipeline = null,

    pub fn add(self: *Terms, params: []const cv.Entry, groups: []const cv.Group) Error!Encoding {
        var iterator: cv.EffectiveIterator = .{ .entries = params, .groups = groups };
        while (try cv.nextEntry(&iterator)) |entry| {
            if (entry.* != .cv) continue;
            const accession = entry.cv.accession orelse continue;
            switch (encodingTerm(accession.raw) orelse {
                if (std.mem.eql(u8, accession.raw, EXTERNAL_OFFSET)) return error.UnsupportedEncoding;
                continue;
            }) {
                .primitive => |selected| {
                    if (self.primitive != null and self.primitive.? != selected) return error.ConflictingPrimitive;
                    self.primitive = selected;
                },
                .compression => |selected| {
                    if (self.pipeline != null and self.pipeline.? != selected) return error.ConflictingCompression;
                    self.pipeline = selected;
                },
                .unsupported => return error.UnsupportedEncoding,
            }
        }
        return .{
            .primitive = self.primitive orelse return error.MissingPrimitive,
            .pipeline = self.pipeline orelse return error.MissingCompression,
        };
    }
};

pub fn primitiveTerm(primitive: Primitive) Term {
    return switch (primitive) {
        .float32 => .{ .accession = "MS:1000521", .name = "32-bit float" },
        .float64 => .{ .accession = "MS:1000523", .name = "64-bit float" },
        .int32 => .{ .accession = "MS:1000519", .name = "32-bit integer" },
        .int64 => .{ .accession = "MS:1000522", .name = "64-bit integer" },
    };
}

pub fn primitiveFromAccession(accession: []const u8) ?Primitive {
    return primitiveOf(cv.termNumber("MS", accession) orelse return null);
}

inline fn primitiveOf(number: u32) ?Primitive {
    inline for (comptime std.enums.values(Primitive), PRIMITIVE_NUMBERS) |primitive, known| if (number == known) return primitive;
    return null;
}

pub fn codecTerm(pipeline: Pipeline) Term {
    return switch (pipeline) {
        .none => .{ .accession = "MS:1000576", .name = "no compression" },
        .zlib => .{ .accession = "MS:1000574", .name = "zlib compression" },
        .linear => .{ .accession = "MS:1002312", .name = "MS-Numpress linear prediction compression" },
        .pic => .{ .accession = "MS:1002313", .name = "MS-Numpress positive integer compression" },
        .slof => .{ .accession = "MS:1002314", .name = "MS-Numpress short logged float compression" },
        .linear_zlib => .{ .accession = "MS:1002746", .name = "MS-Numpress linear prediction compression followed by zlib compression" },
        .pic_zlib => .{ .accession = "MS:1002747", .name = "MS-Numpress positive integer compression followed by zlib compression" },
        .slof_zlib => .{ .accession = "MS:1002748", .name = "MS-Numpress short logged float compression followed by zlib compression" },
        .zstd => .{ .accession = "MS:1003780", .name = "zstd compression" },
        .shuffle_zstd => .{ .accession = "MS:1003781", .name = "byte-shuffled zstd compression" },
        .linear_zstd => .{ .accession = "MS:1003783", .name = "MS-Numpress linear prediction compression followed by zstd compression" },
        .pic_zstd => .{ .accession = "MS:1003784", .name = "MS-Numpress positive integer compression followed by zstd compression" },
        .slof_zstd => .{ .accession = "MS:1003785", .name = "MS-Numpress short logged float compression followed by zstd compression" },
    };
}

pub fn codecFromAccession(accession: []const u8) ?Pipeline {
    return codecOf(cv.termNumber("MS", accession) orelse return null);
}

inline fn codecOf(number: u32) ?Pipeline {
    inline for (comptime std.enums.values(Pipeline), CODEC_NUMBERS) |pipeline, known| if (number == known) return pipeline;
    return null;
}

// Worked out here once: `encodingTerm` is inline, so what it computes at compile time counts
// against the branch quota of every function that calls it.
const PRIMITIVE_NUMBERS = termNumbers(Primitive, primitiveTerm);
const CODEC_NUMBERS = termNumbers(Pipeline, codecTerm);

fn termNumbers(comptime T: type, comptime term: fn (T) Term) [std.enums.values(T).len]u32 {
    @setEvalBranchQuota(10_000);
    var numbers: [std.enums.values(T).len]u32 = undefined;
    for (std.enums.values(T), &numbers) |value, *number| number.* = cv.termNumber("MS", term(value).accession).?;
    return numbers;
}

/// Returns the encoding meaning of one accession, or null when it says nothing about encoding.
/// Recognized but unsupported encodings (16-bit floats, ASCII strings, dictionary-encoded zstd,
/// truncation, coordinate grids) are `unsupported`.
///
/// Inline, so that classifying an array's parameters makes no call for each one, however many
/// other callers a program has.
pub inline fn encodingTerm(accession: []const u8) ?EncodingTerm {
    const number = cv.termNumber("MS", accession) orelse return null;
    if (primitiveOf(number)) |primitive| return .{ .primitive = primitive };
    if (codecOf(number)) |pipeline| return .{ .compression = pipeline };
    return switch (number) {
        1000520, 1001479 => .{ .unsupported = .primitive },
        1003088, 1003089, 1003090, 1003782, 1003826 => .{ .unsupported = .compression },
        else => null,
    };
}

// A missing term is an error, repeated terms must agree, and an array whose values lie in another
// file (`EXTERNAL_OFFSET`) is `UnsupportedEncoding`.
pub fn classify(params: []const cv.Entry, groups: []const cv.Group) Error!Encoding {
    var terms: Terms = .{};
    return terms.add(params, groups);
}

const Term = struct { accession: []const u8, name: []const u8 };
