//! The imaging parameters of an imzML document: what ties it to its binary file, how the image is
//! laid out, and where each spectrum sits in it.
//!
//! Every function looks through parameter groups, returns null for a term the file does not have,
//! and changes no value: positions keep the file's base, and sizes their unit. A term that occurs
//! twice is `RepeatedParameter`.

const std = @import("std");
const cv = @import("../cv/source.zig");
const encoding = @import("../binary/encoding.zig");
const model = @import("../mzml/model.zig");
const Uuid = @import("uuid.zig").Uuid;

pub const Terms = struct {
    pub const UUID: cv.Accession = .{ .raw = "IMS:1000080" };
    pub const CONTINUOUS: cv.Accession = .{ .raw = "IMS:1000030" };
    pub const PROCESSED: cv.Accession = .{ .raw = "IMS:1000031" };
    pub const IBD_MD5: cv.Accession = .{ .raw = "IMS:1000090" };
    pub const IBD_SHA1: cv.Accession = .{ .raw = "IMS:1000091" };
    pub const IBD_SHA256: cv.Accession = .{ .raw = "IMS:1000092" };
    pub const EXTERNAL_BINARY_URI: cv.Accession = .{ .raw = "IMS:1000070" };
    pub const EXTERNAL_DATA: cv.Accession = .{ .raw = "IMS:1000101" };
    pub const EXTERNAL_OFFSET: cv.Accession = .{ .raw = encoding.EXTERNAL_OFFSET };
    pub const EXTERNAL_ARRAY_LENGTH: cv.Accession = .{ .raw = "IMS:1000103" };
    pub const EXTERNAL_ENCODED_LENGTH: cv.Accession = .{ .raw = "IMS:1000104" };
    pub const POSITION_X: cv.Accession = .{ .raw = "IMS:1000050" };
    pub const POSITION_Y: cv.Accession = .{ .raw = "IMS:1000051" };
    pub const POSITION_Z: cv.Accession = .{ .raw = "IMS:1000052" };
    pub const MAX_COUNT_OF_PIXELS_X: cv.Accession = .{ .raw = "IMS:1000042" };
    pub const MAX_COUNT_OF_PIXELS_Y: cv.Accession = .{ .raw = "IMS:1000043" };
    pub const MAX_DIMENSION_X: cv.Accession = .{ .raw = "IMS:1000044" };
    pub const MAX_DIMENSION_Y: cv.Accession = .{ .raw = "IMS:1000045" };
    pub const PIXEL_SIZE_X: cv.Accession = .{ .raw = "IMS:1000046" };
    pub const PIXEL_SIZE_Y: cv.Accession = .{ .raw = "IMS:1000047" };
    pub const INT8: cv.Accession = .{ .raw = "IMS:1100000" };
    pub const INT16: cv.Accession = .{ .raw = "IMS:1100001" };
};

pub const Mode = enum { continuous, processed };

pub const Checksums = struct {
    md5: ?[]const u8 = null,
    sha1: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};

pub const Image = struct {
    pixels_x: ?u32 = null,
    pixels_y: ?u32 = null,
    dimension_x: ?model.Number = null,
    dimension_y: ?model.Number = null,
    pixel_size_x: ?model.Number = null,
    pixel_size_y: ?model.Number = null,
};

pub const Position = struct { x: u32, y: u32, z: ?u32 = null };

pub const Error = model.ParameterError || cv.ValueError;

pub fn uuid(header: *const model.Header) Error!?Uuid {
    const content = fileContent(header) orelse return null;
    const param = try content.parameter(header.groups, Terms.UUID) orelse return null;
    const text = std.mem.trim(u8, param.value orelse return error.MissingValue, cv.XML_WHITESPACE);
    if (text.len == 0) return error.EmptyValue;
    return try Uuid.parse(text);
}

pub fn mode(header: *const model.Header) (model.ParameterError || error{ConflictingParameter})!?Mode {
    const content = fileContent(header) orelse return null;
    const continuous = try content.parameter(header.groups, Terms.CONTINUOUS) != null;
    const processed = try content.parameter(header.groups, Terms.PROCESSED) != null;
    if (continuous and processed) return error.ConflictingParameter;
    return if (continuous) .continuous else if (processed) .processed else null;
}

pub fn checksums(header: *const model.Header) (model.ParameterError || error{MissingValue})!Checksums {
    const content = fileContent(header) orelse return .{};
    var result: Checksums = .{};
    inline for (.{ .{ "md5", Terms.IBD_MD5 }, .{ "sha1", Terms.IBD_SHA1 }, .{ "sha256", Terms.IBD_SHA256 } }) |kind| {
        if (try content.parameter(header.groups, kind[1])) |param|
            @field(result, kind[0]) = param.value orelse return error.MissingValue;
    }
    return result;
}

pub fn image(header: *const model.Header) Error!?Image {
    const list = header.document.child(.scan_settings_list) orelse return null;
    const settings = list.child(.scan_settings) orelse return null;
    return imageOf(settings, header.groups) catch |err| switch (err) {
        error.UnexpectedElement => unreachable,
        else => |failure| return failure,
    };
}

pub fn imageOf(settings: model.Node, groups: []const cv.Group) (Error || error{UnexpectedElement})!Image {
    if (settings.kind != .scan_settings) return error.UnexpectedElement;
    return .{
        .pixels_x = try settings.integer(u32, groups, Terms.MAX_COUNT_OF_PIXELS_X),
        .pixels_y = try settings.integer(u32, groups, Terms.MAX_COUNT_OF_PIXELS_Y),
        .dimension_x = try settings.number(groups, Terms.MAX_DIMENSION_X),
        .dimension_y = try settings.number(groups, Terms.MAX_DIMENSION_Y),
        .pixel_size_x = try settings.number(groups, Terms.PIXEL_SIZE_X),
        .pixel_size_y = try settings.number(groups, Terms.PIXEL_SIZE_Y),
    };
}

pub fn position(record: model.Record, groups: []const cv.Group) Error!?Position {
    const scans = record.scans();
    if (scans.len == 0) return null;
    const x = try scans[0].integer(u32, groups, Terms.POSITION_X);
    const y = try scans[0].integer(u32, groups, Terms.POSITION_Y);
    const z = try scans[0].integer(u32, groups, Terms.POSITION_Z);
    if (x == null and y == null and z == null) return null;
    return .{ .x = x orelse return error.InvalidValue, .y = y orelse return error.InvalidValue, .z = z };
}

fn fileContent(header: *const model.Header) ?model.Node {
    const description = header.document.child(.file_description) orelse return null;
    return description.child(.file_content);
}
