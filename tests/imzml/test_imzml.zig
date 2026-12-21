//! Tests the imaging parameters read from imzML documents.

const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;
const support = @import("support.zig");

const Terms = imzml.Terms;
const Node = mzml.model.Node;
const Entry = mzml.cv.Entry;

const FLOAT32: mzml.cv.Accession = .{ .raw = "MS:1000521" };
const FLOAT64: mzml.cv.Accession = .{ .raw = "MS:1000523" };
const INT32: mzml.cv.Accession = .{ .raw = "MS:1000519" };
const INT64: mzml.cv.Accession = .{ .raw = "MS:1000522" };
const FLOAT16: mzml.cv.Accession = .{ .raw = "MS:1000520" };
const NO_COMPRESSION: mzml.cv.Accession = .{ .raw = "MS:1000576" };
const ZLIB: mzml.cv.Accession = .{ .raw = "MS:1000574" };
const NUMPRESS_LINEAR: mzml.cv.Accession = .{ .raw = "MS:1002312" };
const ZSTD: mzml.cv.Accession = .{ .raw = "MS:1003780" };

// A processed pair's document: two pixels in one row, the second in plane 4 through a group.
const DOCUMENT =
    "<?xml version='1.0' encoding='UTF-8'?>" ++
    "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1'>" ++
    "<cvList count='3'><cv id='MS'/><cv id='UO'/><cv id='IMS'/></cvList>" ++
    "<fileDescription><fileContent>" ++
    "<cvParam cvRef='MS' accession='MS:1000579' name='MS1 spectrum'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000080' name='universally unique identifier' value='{5233F9E6-09B9-4A00-AB01-AF5DF4BE3815}'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000091' name='ibd SHA-1' value='A5BE532D25997B71BE6D20C76561DDC4D5307DDD'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000031' name='processed'/>" ++
    "</fileContent></fileDescription>" ++
    "<referenceableParamGroupList count='3'>" ++
    "<referenceableParamGroup id='mzArray'>" ++
    "<cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000514' name='m/z array'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000101' name='external data' value='true'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/>" ++
    "</referenceableParamGroup>" ++
    "<referenceableParamGroup id='intensityArray'>" ++
    "<cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000515' name='intensity array'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000101' name='external data' value='true'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000521' name='32-bit float'/>" ++
    "</referenceableParamGroup>" ++
    "<referenceableParamGroup id='plane'>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000052' name='position z' value='4'/>" ++
    "</referenceableParamGroup>" ++
    "</referenceableParamGroupList>" ++
    "<scanSettingsList count='1'><scanSettings id='scansettings1'>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000042' name='max count of pixels x' value='2'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000043' name='max count of pixels y' value='1'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000044' name='max dimension x' value='200' unitCvRef='UO' unitAccession='UO:0000017' unitName='micrometer'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000046' name='pixel size (x)' value='100.0' unitCvRef='UO' unitAccession='UO:0000017' unitName='micrometer'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000047' name='pixel size y' value='50.5' unitCvRef='UO' unitAccession='UO:0000017' unitName='micrometer'/>" ++
    "</scanSettings></scanSettingsList>" ++
    "<run id='r'><spectrumList count='2' defaultDataProcessingRef='dp'>" ++
    "<spectrum id='Scan=1' index='0' defaultArrayLength='0'>" ++
    "<scanList count='1'><scan>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000050' name='position x' value='1'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000051' name='position y' value='1'/>" ++
    "</scan></scanList>" ++
    "<binaryDataArrayList count='2'>" ++
    "<binaryDataArray encodedLength='0'><referenceableParamGroupRef ref='mzArray'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000102' name='external offset' value='16'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000103' name='external array length' value='3'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000104' name='external encoded length' value='24'/>" ++
    "<binary/></binaryDataArray>" ++
    "<binaryDataArray encodedLength='0'><referenceableParamGroupRef ref='intensityArray'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000102' name='external offset' value='40'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000103' name='external array length' value='3'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000104' name='external encoded length' value='12'/>" ++
    "<binary/></binaryDataArray>" ++
    "</binaryDataArrayList></spectrum>" ++
    "<spectrum id='Scan=2' index='1' defaultArrayLength='0'>" ++
    "<scanList count='1'><scan><referenceableParamGroupRef ref='plane'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000050' name='position x' value='2'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000051' name='position y' value='1'/>" ++
    "</scan></scanList>" ++
    "<binaryDataArrayList count='2'>" ++
    "<binaryDataArray encodedLength='0'><referenceableParamGroupRef ref='mzArray'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000102' name='external offset' value='52'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000103' name='external array length' value='2'/>" ++
    "<binary/></binaryDataArray>" ++
    "<binaryDataArray encodedLength='0'><referenceableParamGroupRef ref='intensityArray'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000102' name='external offset' value='4294967312'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000103' name='external array length' value='2'/>" ++
    "<binary/></binaryDataArray>" ++
    "</binaryDataArrayList></spectrum>" ++
    "</spectrumList></run></mzML>";

fn term(accession: mzml.cv.Accession, value: ?[]const u8) Entry {
    return .{ .cv = .{ .accession = accession, .value = value } };
}

// An error, and the parameters that must give it.
const Refusal = struct { anyerror, []const Entry };

fn fileHeader(content: []const Entry) mzml.model.Header {
    const S = struct {
        var nodes: [2]Node = undefined;
    };
    S.nodes[1] = .{ .kind = .file_content, .params = content };
    S.nodes[0] = .{ .kind = .file_description, .children = S.nodes[1..2] };
    return .{ .document = .{ .kind = .mzml, .children = S.nodes[0..1] }, .run = .{ .kind = .run } };
}

fn scanned(params: []const Entry) mzml.model.Record {
    const S = struct {
        var nodes: [2]Node = undefined;
    };
    S.nodes[1] = .{ .kind = .scan, .params = params };
    S.nodes[0] = .{ .kind = .scan_list, .children = S.nodes[1..2] };
    return .{ .node = .{ .kind = .spectrum, .children = S.nodes[0..1] }, .id = "s", .index = null, .default_array_length = 0 };
}

fn array(params: []const Entry) Node {
    return .{ .kind = .binary_data_array, .params = params };
}

test "[integration] - [imzML parameters]: reads the pair's terms, the image, positions, and array places from a document" {
    var input = std.Io.Reader.fixed(DOCUMENT);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();

    try std.testing.expectEqualSlices(u8, &support.UUID.bytes, &(try imzml.uuid(header)).?.bytes);
    try std.testing.expectEqual(imzml.Mode.processed, (try imzml.mode(header)).?);
    const sums = try imzml.checksums(header);
    try std.testing.expectEqualStrings("A5BE532D25997B71BE6D20C76561DDC4D5307DDD", sums.sha1.?);
    try std.testing.expectEqual(null, sums.md5);
    try std.testing.expectEqual(null, sums.sha256);

    const image = (try imzml.image(header)).?;
    try std.testing.expectEqual(2, image.pixels_x.?);
    try std.testing.expectEqual(1, image.pixels_y.?);
    try std.testing.expectEqual(200.0, image.dimension_x.?.value);
    try std.testing.expectEqual(null, image.dimension_y);
    try std.testing.expectEqual(100.0, image.pixel_size_x.?.value);
    try std.testing.expectEqual(50.5, image.pixel_size_y.?.value);
    // The unit is the file's, kept beside the number.
    try std.testing.expectEqualStrings("micrometer", image.pixel_size_y.?.parameter.unit.name.?);
    try std.testing.expectEqualStrings("50.5", image.pixel_size_y.?.parameter.value.?);

    const first = (try reader.nextRecord()).?;
    try std.testing.expectEqual(imzml.Position{ .x = 1, .y = 1 }, (try imzml.position(first, header.groups)).?);
    const arrays = first.binaryArrays();
    const mz = (try imzml.External.read(arrays[0], header.groups)).?;
    try std.testing.expectEqual(imzml.External{
        .offset = 16,
        .count = 3,
        .encoded_length = 24,
        .storage = .float64,
        .compression = .none,
        .role = .mz,
    }, mz);
    try std.testing.expectEqual(24, try mz.byteLength());
    const intensity = (try imzml.External.read(arrays[1], header.groups)).?;
    try std.testing.expectEqual(40, intensity.offset);
    try std.testing.expectEqual(imzml.External.Storage.float32, intensity.storage);
    try std.testing.expectEqual(mzml.model.ArrayRole.intensity, intensity.role);
    // The mzML attributes say zero and are not what a place is read from.
    try std.testing.expectEqual(0, first.default_array_length.?);

    const second = (try reader.nextRecord()).?;
    // The plane comes from a referenced group.
    try std.testing.expectEqual(imzml.Position{ .x = 2, .y = 1, .z = 4 }, (try imzml.position(second, header.groups)).?);
    const far = (try imzml.External.read(second.binaryArrays()[1], header.groups)).?;
    try std.testing.expectEqual(4_294_967_312, far.offset);
    try std.testing.expectEqual(null, far.encoded_length);
    try std.testing.expectEqual(8, try far.byteLength());
    try std.testing.expectEqual(null, try reader.nextRecord());
}

test "[edge] - [imzML UUID]: parses the written forms and formats the one 1.1.1 asks for" {
    const expected = support.UUID;
    for ([_][]const u8{
        support.UUID_TEXT,
        "5233F9E6-09B9-4A00-AB01-AF5DF4BE3815",
        "5233f9e609b94a00ab01af5df4be3815",
        "{5233f9e6-09b9-4a00-ab01-af5df4be3815}",
        "{5233F9E609B94A00AB01AF5DF4BE3815}",
        "5233f9e6-09B9-4a00-ab01-AF5DF4be3815",
    }) |text| try std.testing.expect(expected.eql(try imzml.Uuid.parse(text)));
    for ([_][]const u8{
        "",
        "{}",
        "5233f9e609b94a00ab01af5df4be381",
        "5233f9e609b94a00ab01af5df4be38155",
        "5233f9e6-09b9-4a00-ab01-af5df4be381",
        "5233f9e6-09b9-4a00-ab01af5df4be3815-",
        "5233f9e6009b9-4a00-ab01-af5df4be3815",
        "5233f9e6-09b9-4a00-ab01-af5df4be381g",
        "{5233f9e6-09b9-4a00-ab01-af5df4be3815",
        "5233f9e6-09b9-4a00-ab01-af5df4be3815}",
        "{{5233f9e609b94a00ab01af5df4be3815}}",
        " 5233f9e609b94a00ab01af5df4be3815",
        "5233f9e6_09b9_4a00_ab01_af5df4be3815",
    }) |text| try std.testing.expectError(error.InvalidValue, imzml.Uuid.parse(text));

    try std.testing.expectEqualStrings(support.UUID_TEXT, &expected.text());
    var buffer: [40]u8 = undefined;
    try std.testing.expectEqualStrings(support.UUID_TEXT, try std.fmt.bufPrint(&buffer, "{f}", .{expected}));

    // A GUID's first three fields are stored reversed in little-endian memory.
    const guid = expected.guidOrder();
    const reversed = [16]u8{ 0xe6, 0xf9, 0x33, 0x52, 0xb9, 0x09, 0x00, 0x4a, 0xab, 0x01, 0xaf, 0x5d, 0xf4, 0xbe, 0x38, 0x15 };
    try std.testing.expectEqualSlices(u8, &reversed, &guid.bytes);
    try std.testing.expect(expected.eql(guid.guidOrder()));
}

test "[failure] - [imzML parameters]: tells an absent pair term from a repeated, empty, or malformed one" {
    const empty: mzml.model.Header = .{ .document = .{ .kind = .mzml }, .run = .{ .kind = .run } };
    try std.testing.expectEqual(null, try imzml.uuid(&empty));
    try std.testing.expectEqual(null, try imzml.mode(&empty));
    try std.testing.expectEqual(imzml.Checksums{}, try imzml.checksums(&empty));
    try std.testing.expectEqual(null, try imzml.image(&empty));

    const bare = fileHeader(&.{});
    try std.testing.expectEqual(null, try imzml.uuid(&bare));
    try std.testing.expectEqual(null, try imzml.mode(&bare));

    // White space around the text is XML's, not the UUID's.
    const padded = fileHeader(&.{term(Terms.UUID, " \n" ++ support.UUID_TEXT ++ "\t")});
    try std.testing.expectEqualSlices(u8, &support.UUID.bytes, &(try imzml.uuid(&padded)).?.bytes);
    try std.testing.expectError(error.MissingValue, imzml.uuid(&fileHeader(&.{term(Terms.UUID, null)})));
    try std.testing.expectError(error.EmptyValue, imzml.uuid(&fileHeader(&.{term(Terms.UUID, " ")})));
    try std.testing.expectError(error.InvalidValue, imzml.uuid(&fileHeader(&.{term(Terms.UUID, "not a uuid")})));
    const twice = fileHeader(&.{ term(Terms.UUID, support.UUID_TEXT), term(Terms.UUID, support.UUID_TEXT) });
    try std.testing.expectError(error.RepeatedParameter, imzml.uuid(&twice));

    try std.testing.expectEqual(imzml.Mode.continuous, (try imzml.mode(&fileHeader(&.{term(Terms.CONTINUOUS, null)}))).?);
    const both = fileHeader(&.{ term(Terms.CONTINUOUS, null), term(Terms.PROCESSED, null) });
    try std.testing.expectError(error.ConflictingParameter, imzml.mode(&both));
    const processed = fileHeader(&.{ term(Terms.PROCESSED, null), term(Terms.PROCESSED, null) });
    try std.testing.expectError(error.RepeatedParameter, imzml.mode(&processed));

    // Several kinds may be declared together; each keeps its text as written.
    const sums = try imzml.checksums(&fileHeader(&.{ term(Terms.IBD_MD5, "B8BD"), term(Terms.IBD_SHA1, ""), term(Terms.IBD_SHA256, "x") }));
    try std.testing.expectEqualStrings("B8BD", sums.md5.?);
    try std.testing.expectEqualStrings("", sums.sha1.?);
    try std.testing.expectEqualStrings("x", sums.sha256.?);
    try std.testing.expectError(error.MissingValue, imzml.checksums(&fileHeader(&.{term(Terms.IBD_MD5, null)})));
    const digests = fileHeader(&.{ term(Terms.IBD_SHA1, "a"), term(Terms.IBD_SHA1, "a") });
    try std.testing.expectError(error.RepeatedParameter, imzml.checksums(&digests));

    // A missing group is the mzML layer's error, not an absent term.
    const dangling = fileHeader(&.{.{ .group_ref = .{ .ref = "gone" } }});
    try std.testing.expectError(error.MissingGroup, imzml.uuid(&dangling));
}

test "[edge] - [imzML image]: reads one scan settings node and keeps what it cannot read as an error" {
    const settings: Node = .{ .kind = .scan_settings, .params = &.{
        term(Terms.MAX_COUNT_OF_PIXELS_X, "200"),
        term(Terms.MAX_DIMENSION_Y, "1.5e3"),
    } };
    const image = try imzml.imageOf(settings, &.{});
    try std.testing.expectEqual(200, image.pixels_x.?);
    try std.testing.expectEqual(null, image.pixels_y);
    try std.testing.expectEqual(1500.0, image.dimension_y.?.value);
    try std.testing.expectEqual(null, image.pixel_size_x);

    try std.testing.expectError(error.UnexpectedElement, imzml.imageOf(.{ .kind = .scan }, &.{}));
    for ([_]Refusal{
        .{ error.Overflow, &.{term(Terms.MAX_COUNT_OF_PIXELS_X, "-1")} },
        .{ error.InvalidValue, &.{term(Terms.PIXEL_SIZE_X, "100 um")} },
        .{ error.RepeatedParameter, &.{ term(Terms.PIXEL_SIZE_Y, "1"), term(Terms.PIXEL_SIZE_Y, "1") } },
    }) |case| try std.testing.expectError(case[0], imzml.imageOf(.{ .kind = .scan_settings, .params = case[1] }, &.{}));

    // The first scan settings node is the image; an empty one is an image with nothing declared.
    const header: mzml.model.Header = .{ .document = .{ .kind = .mzml, .children = &.{.{ .kind = .scan_settings_list, .children = &.{
        .{ .kind = .scan_settings },
        settings,
    } }} }, .run = .{ .kind = .run } };
    try std.testing.expectEqual(imzml.Image{}, (try imzml.image(&header)).?);
}

test "[edge] - [imzML position]: returns coordinates as written and refuses half a position" {
    const flat = scanned(&.{ term(Terms.POSITION_X, "0"), term(Terms.POSITION_Y, " 7 ") });
    try std.testing.expectEqual(imzml.Position{ .x = 0, .y = 7 }, (try imzml.position(flat, &.{})).?);
    const deep = scanned(&.{
        term(Terms.POSITION_Z, "0"),
        term(Terms.POSITION_Y, "1"),
        term(Terms.POSITION_X, "4294967295"),
    });
    try std.testing.expectEqual(imzml.Position{ .x = 4_294_967_295, .y = 1, .z = 0 }, (try imzml.position(deep, &.{})).?);

    // No scan, or a scan without the terms, is a spectrum without a position.
    try std.testing.expectEqual(null, try imzml.position(scanned(&.{}), &.{}));
    const bare: mzml.model.Record = .{ .node = .{ .kind = .spectrum }, .id = "s", .index = null, .default_array_length = null };
    try std.testing.expectEqual(null, try imzml.position(bare, &.{}));

    for ([_]Refusal{
        .{ error.InvalidValue, &.{term(Terms.POSITION_X, "1")} },
        .{ error.InvalidValue, &.{term(Terms.POSITION_Y, "1")} },
        .{ error.InvalidValue, &.{term(Terms.POSITION_Z, "1")} },
        .{ error.InvalidValue, &.{ term(Terms.POSITION_X, "1.0"), term(Terms.POSITION_Y, "1") } },
        .{ error.Overflow, &.{ term(Terms.POSITION_X, "-1"), term(Terms.POSITION_Y, "1") } },
        .{ error.Overflow, &.{ term(Terms.POSITION_X, "4294967296"), term(Terms.POSITION_Y, "1") } },
        .{ error.MissingValue, &.{ term(Terms.POSITION_X, null), term(Terms.POSITION_Y, "1") } },
        .{ error.RepeatedParameter, &.{ term(Terms.POSITION_X, "1"), term(Terms.POSITION_X, "1"), term(Terms.POSITION_Y, "1") } },
    }) |case| try std.testing.expectError(case[0], imzml.position(scanned(case[1]), &.{}));
}

test "[edge] - [imzML array place]: reads each stored type and both compressions through groups" {
    const groups = [_]mzml.cv.Group{
        .{ .id = "common", .entries = &.{ term(NO_COMPRESSION, null), term(Terms.EXTERNAL_DATA, "false") } },
    };
    inline for (.{
        .{ FLOAT32, imzml.External.Storage.float32, 4, mzml.model.Primitive.float32 },
        .{ FLOAT64, imzml.External.Storage.float64, 8, mzml.model.Primitive.float64 },
        .{ INT32, imzml.External.Storage.int32, 4, mzml.model.Primitive.int32 },
        .{ INT64, imzml.External.Storage.int64, 8, mzml.model.Primitive.int64 },
        .{ Terms.INT8, imzml.External.Storage.int8, 1, mzml.model.Primitive.int32 },
        .{ Terms.INT16, imzml.External.Storage.int16, 2, mzml.model.Primitive.int32 },
    }) |case| {
        const place = (try imzml.External.read(array(&.{
            .{ .group_ref = .{ .ref = "common" } },
            term(case[0], null),
            term(Terms.EXTERNAL_OFFSET, "16"),
            term(Terms.EXTERNAL_ARRAY_LENGTH, "5"),
        }), &groups)).?;
        try std.testing.expectEqual(case[1], place.storage);
        try std.testing.expectEqual(case[2], place.storage.size());
        try std.testing.expectEqual(case[3], place.storage.primitive());
        try std.testing.expectEqual(5 * case[2], try place.byteLength());
        try std.testing.expectEqual(imzml.External.Compression.none, place.compression);
        try std.testing.expectEqual(mzml.model.ArrayRole.other, place.role);
    }

    // A zlib array's bytes are its encoded length, which the count cannot give.
    const packed_place = (try imzml.External.read(array(&.{
        term(ZLIB, null),                          term(INT32, null),
        term(mzml.model.Terms.TIME_ARRAY, null),   term(Terms.EXTERNAL_OFFSET, "100"),
        term(Terms.EXTERNAL_ARRAY_LENGTH, "1000"), term(Terms.EXTERNAL_ENCODED_LENGTH, "37"),
    }), &.{})).?;
    try std.testing.expectEqual(imzml.External.Compression.zlib, packed_place.compression);
    try std.testing.expectEqual(mzml.model.ArrayRole.time, packed_place.role);
    try std.testing.expectEqual(37, try packed_place.byteLength());
    var unsized = packed_place;
    unsized.encoded_length = null;
    try std.testing.expectError(error.MissingValue, unsized.byteLength());

    // An encoded length that differs from the count times the size is kept and does not rule.
    const odd = (try imzml.External.read(array(&.{
        term(NO_COMPRESSION, null),               term(FLOAT64, null),
        term(Terms.EXTERNAL_OFFSET, "16"),        term(Terms.EXTERNAL_ARRAY_LENGTH, "3"),
        term(Terms.EXTERNAL_ENCODED_LENGTH, "3"),
    }), &.{})).?;
    try std.testing.expectEqual(3, odd.encoded_length.?);
    try std.testing.expectEqual(24, try odd.byteLength());
    var huge = odd;
    huge.count = std.math.maxInt(u64) / 4;
    try std.testing.expectError(error.LengthOverflow, huge.byteLength());

    // m/z wins over intensity and time when an array carries several role terms, as in mzML.
    const roles = (try imzml.External.read(array(&.{
        term(mzml.model.Terms.TIME_ARRAY, null), term(mzml.model.Terms.INTENSITY_ARRAY, null), term(mzml.model.Terms.MZ_ARRAY, null),
        term(NO_COMPRESSION, null),              term(FLOAT32, null),                          term(Terms.EXTERNAL_OFFSET, "16"),
        term(Terms.EXTERNAL_ARRAY_LENGTH, "0"),
    }), &.{})).?;
    try std.testing.expectEqual(mzml.model.ArrayRole.mz, roles.role);
    try std.testing.expectEqual(0, try roles.byteLength());
}

test "[failure] - [imzML array place]: leaves an inline array alone and names what a place lacks" {
    const stored = [_]Entry{ term(NO_COMPRESSION, null), term(FLOAT32, null) };
    const read = imzml.External.read;

    // Without an offset the array is mzML's, whatever else it declares.
    try std.testing.expectEqual(null, try read(array(&stored), &.{}));
    try std.testing.expectEqual(null, try read(array(&.{}), &.{}));
    const inline_array = array(&.{ term(FLOAT16, null), term(ZSTD, null), term(Terms.EXTERNAL_ARRAY_LENGTH, "x") });
    try std.testing.expectEqual(null, try read(inline_array, &.{}));
    try std.testing.expectError(error.UnexpectedElement, read(.{ .kind = .binary }, &.{}));
    try std.testing.expectError(error.MissingGroup, read(array(&.{.{ .group_ref = .{ .ref = "gone" } }}), &.{}));

    const offset = term(Terms.EXTERNAL_OFFSET, "16");
    const length = term(Terms.EXTERNAL_ARRAY_LENGTH, "1");
    inline for (.{
        .{ error.MissingValue, .{offset} },
        .{ error.MissingValue, .{ term(Terms.EXTERNAL_OFFSET, null), length } },
        .{ error.EmptyValue, .{ term(Terms.EXTERNAL_OFFSET, ""), length } },
        .{ error.InvalidValue, .{ term(Terms.EXTERNAL_OFFSET, "0x10"), length } },
        // A writer that kept offsets in a signed 32-bit number wrote them negative past 2 GiB.
        .{ error.Overflow, .{ term(Terms.EXTERNAL_OFFSET, "-2147483632"), length } },
        .{ error.InvalidValue, .{ offset, term(Terms.EXTERNAL_ARRAY_LENGTH, "3.0") } },
        .{ error.InvalidValue, .{ offset, length, term(Terms.EXTERNAL_ENCODED_LENGTH, "many") } },
        .{ error.RepeatedParameter, .{ offset, offset } },
        .{ error.RepeatedParameter, .{ offset, length, length } },
    }) |case| try std.testing.expectError(case[0], read(array(&(stored ++ case[1])), &.{}));

    const placed = [_]Entry{ offset, length };
    // External data decides nothing, so no value of it stops a read.
    const said = array(&(placed ++ stored ++ .{ term(Terms.EXTERNAL_DATA, "yes"), term(Terms.EXTERNAL_DATA, null) }));
    try std.testing.expect(try read(said, &.{}) != null);
    // The same term twice agrees with itself.
    const none = term(NO_COMPRESSION, null);
    try std.testing.expect(try read(array(&(placed ++ .{ none, none, term(INT64, null), term(INT64, null) })), &.{}) != null);
    inline for (.{
        .{ error.MissingPrimitive, .{none} },
        .{ error.MissingCompression, .{term(FLOAT32, null)} },
        .{ error.UnsupportedEncoding, .{ none, term(FLOAT16, null) } },
        .{ error.UnsupportedEncoding, .{ term(NUMPRESS_LINEAR, null), term(FLOAT64, null) } },
        .{ error.UnsupportedEncoding, .{ term(ZSTD, null), term(FLOAT64, null) } },
        .{ error.ConflictingCompression, .{ none, term(ZLIB, null), term(FLOAT64, null) } },
    }) |case| try std.testing.expectError(case[0], read(array(&(placed ++ case[1])), &.{}));

    // A type on the array that contradicts its group's is refused, not resolved.
    const groups = [_]mzml.cv.Group{.{ .id = "mz", .entries = &.{ none, term(FLOAT32, null) } }};
    const reference: Entry = .{ .group_ref = .{ .ref = "mz" } };
    for ([_]mzml.cv.Accession{ FLOAT64, Terms.INT16 }) |other| {
        try std.testing.expectError(error.ConflictingPrimitive, read(array(&(placed ++ .{ reference, term(other, null) })), &groups));
    }
}
