//! Reads the imaging parameters of an imzML document from mzML nodes: what ties the document to
//! its binary file, how the image is laid out, and where each spectrum sits in it.
//!
//! Every function looks through referenced parameter groups, returns null for a term the file
//! does not carry, and never changes a value: positions keep the base the file uses, and sizes
//! keep their units. A term that occurs twice is `RepeatedParameter`, and a value that cannot be
//! read is a `cv.ValueError`. Returned text borrows from the nodes and groups it was read from.

const std = @import("std");
const cv = @import("../cv/source.zig");
const encoding = @import("../binary/encoding.zig");
const model = @import("../mzml/model.zig");
const Uuid = @import("uuid.zig").Uuid;

/// The accessions of the imaging vocabulary this namespace reads.
pub const Terms = struct {
    /// The pair's UUID, in `fileContent`.
    pub const UUID: cv.Accession = .{ .raw = "IMS:1000080" };
    /// One m/z array shared by every spectrum.
    pub const CONTINUOUS: cv.Accession = .{ .raw = "IMS:1000030" };
    /// An m/z array for each spectrum.
    pub const PROCESSED: cv.Accession = .{ .raw = "IMS:1000031" };
    pub const IBD_MD5: cv.Accession = .{ .raw = "IMS:1000090" };
    pub const IBD_SHA1: cv.Accession = .{ .raw = "IMS:1000091" };
    pub const IBD_SHA256: cv.Accession = .{ .raw = "IMS:1000092" };
    /// Where the binary file is, as the writer knew it. Kept as written and never followed.
    pub const EXTERNAL_BINARY_URI: cv.Accession = .{ .raw = "IMS:1000070" };
    /// Says an array's values are in the binary file. No read depends on it.
    pub const EXTERNAL_DATA: cv.Accession = .{ .raw = "IMS:1000101" };
    /// The byte offset of an array in the binary file.
    pub const EXTERNAL_OFFSET: cv.Accession = .{ .raw = encoding.EXTERNAL_OFFSET };
    /// The number of values in an array.
    pub const EXTERNAL_ARRAY_LENGTH: cv.Accession = .{ .raw = "IMS:1000103" };
    /// The number of bytes an array takes in the binary file.
    pub const EXTERNAL_ENCODED_LENGTH: cv.Accession = .{ .raw = "IMS:1000104" };
    pub const POSITION_X: cv.Accession = .{ .raw = "IMS:1000050" };
    pub const POSITION_Y: cv.Accession = .{ .raw = "IMS:1000051" };
    pub const POSITION_Z: cv.Accession = .{ .raw = "IMS:1000052" };
    pub const MAX_COUNT_OF_PIXELS_X: cv.Accession = .{ .raw = "IMS:1000042" };
    pub const MAX_COUNT_OF_PIXELS_Y: cv.Accession = .{ .raw = "IMS:1000043" };
    pub const MAX_DIMENSION_X: cv.Accession = .{ .raw = "IMS:1000044" };
    pub const MAX_DIMENSION_Y: cv.Accession = .{ .raw = "IMS:1000045" };
    pub const PIXEL_SIZE_X: cv.Accession = .{ .raw = "IMS:1000046" };
    /// Named "image shape" before imzML 1.1.1, and used for that by older files.
    pub const PIXEL_SIZE_Y: cv.Accession = .{ .raw = "IMS:1000047" };
    /// Signed 8-bit integer values.
    pub const INT8: cv.Accession = .{ .raw = "IMS:1100000" };
    /// Signed 16-bit integer values.
    pub const INT16: cv.Accession = .{ .raw = "IMS:1100001" };
};

/// How the file says its m/z arrays are stored. Arrays are read from their own offsets whatever
/// this says, since files declare it wrong.
pub const Mode = enum { continuous, processed };

/// The checksums the document declares for its binary file, each as written or null.
pub const Checksums = struct {
    md5: ?[]const u8 = null,
    sha1: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};

/// The image's layout as one `scanSettings` declares it; each field is null when its term is
/// absent. Sizes keep their source unit in `parameter`.
pub const Image = struct {
    /// "max count of pixels" along x and y. Some writers put the largest coordinate here.
    pixels_x: ?u32 = null,
    pixels_y: ?u32 = null,
    dimension_x: ?model.Number = null,
    dimension_y: ?model.Number = null,
    pixel_size_x: ?model.Number = null,
    /// A file older than imzML 1.1.1 may hold another quantity under this term
    /// (`Terms.PIXEL_SIZE_Y`).
    pixel_size_y: ?model.Number = null,
};

/// A spectrum's place in the image, as written: the definition counts from 1, and files that
/// count from 0 exist.
pub const Position = struct { x: u32, y: u32, z: ?u32 = null };

pub const Error = model.ParameterError || cv.ValueError;

/// The pair's UUID from `fileContent`; null when the document has none.
pub fn uuid(header: *const model.Header) Error!?Uuid {
    const content = fileContent(header) orelse return null;
    const param = try content.parameter(header.groups, Terms.UUID) orelse return null;
    const text = std.mem.trim(u8, param.value orelse return error.MissingValue, cv.XML_WHITESPACE);
    if (text.len == 0) return error.EmptyValue;
    return try Uuid.parse(text);
}

/// The declared storage mode; null when neither term is present, `ConflictingParameter` when
/// both are.
pub fn mode(header: *const model.Header) (model.ParameterError || error{ConflictingParameter})!?Mode {
    const content = fileContent(header) orelse return null;
    const continuous = try content.parameter(header.groups, Terms.CONTINUOUS) != null;
    const processed = try content.parameter(header.groups, Terms.PROCESSED) != null;
    if (continuous and processed) return error.ConflictingParameter;
    return if (continuous) .continuous else if (processed) .processed else null;
}

/// The declared checksums of the binary file, one value for each kind present. The text is not
/// checked here; a term without a value is `MissingValue`.
pub fn checksums(header: *const model.Header) (model.ParameterError || error{MissingValue})!Checksums {
    const content = fileContent(header) orelse return .{};
    var result: Checksums = .{};
    inline for (.{ .{ "md5", Terms.IBD_MD5 }, .{ "sha1", Terms.IBD_SHA1 }, .{ "sha256", Terms.IBD_SHA256 } }) |kind| {
        if (try content.parameter(header.groups, kind[1])) |param|
            @field(result, kind[0]) = param.value orelse return error.MissingValue;
    }
    return result;
}

/// The image the first `scanSettings` declares; null when the document has no scan settings.
pub fn image(header: *const model.Header) Error!?Image {
    const list = header.document.child(.scan_settings_list) orelse return null;
    const settings = list.child(.scan_settings) orelse return null;
    return imageOf(settings, header.groups) catch |err| switch (err) {
        error.UnexpectedElement => unreachable,
        else => |failure| return failure,
    };
}

/// The image one `scanSettings` node declares, for a document that has several.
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

/// The position on the spectrum's first scan; null when that scan carries none of the three
/// terms, or the spectrum has no scan. x and y come together and z is optional: any other
/// combination is `InvalidValue`. A negative coordinate is `Overflow`.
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
