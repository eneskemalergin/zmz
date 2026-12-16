//! Tests writing imzML pairs and reading them back.

const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;
const support = @import("support.zig");

const Node = mzml.model.Node;
const Entry = mzml.cv.Entry;
const Values = mzml.arrays.Values;
const io = std.testing.io;

/// A header that already carries pair terms of another pair, a term of its own in `fileContent`,
/// and the type, compression, and role of each array in a group, as the example pairs have them.
const HEADER =
    "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1' id='image'>" ++
    "<cvList count='1'><cv id='MS' fullName='PSI-MS' URI='urn:test' version='4.1.0'/></cvList>" ++
    "<fileDescription><fileContent>" ++
    "<cvParam cvRef='MS' accession='MS:1000579' name='MS1 spectrum'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000080' name='universally unique identifier' value='00000000-0000-4000-8000-000000000001'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000030' name='continuous'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000090' name='ibd MD5' value='00000000000000000000000000000000'/>" ++
    "<userParam name='kept' value='as written'/>" ++
    "</fileContent></fileDescription>" ++
    "<referenceableParamGroupList count='3'>" ++
    "<referenceableParamGroup id='mz'><cvParam cvRef='MS' accession='MS:1000514' name='m/z array'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/><cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000101' name='external data' value='true'/></referenceableParamGroup>" ++
    "<referenceableParamGroup id='intensity'><cvParam cvRef='MS' accession='MS:1000515' name='intensity array'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000521' name='32-bit float'/><cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000101' name='external data' value='true'/></referenceableParamGroup>" ++
    "<referenceableParamGroup id='plane'><cvParam cvRef='IMS' accession='IMS:1000052' name='position z' value='7'/></referenceableParamGroup>" ++
    "</referenceableParamGroupList>" ++
    "<run id='r'></run></mzML>";

const MZ = [_]f64{ 100.5, 200.25, 300.125 };
const FIRST = [_]f32{ 1, 2.5, 3 };
const SECOND = [_]f32{ 40, 50, 60 };

fn refTo(comptime id: []const u8) Entry {
    return .{ .group_ref = .{ .ref = id } };
}

// The node fixtures below are built at compile time, so the slices they point at are constants.
fn array(comptime params: []const Entry) Node {
    return .{ .kind = .binary_data_array, .params = params, .children = &.{.{ .kind = .binary, .text = "" }} };
}

/// A spectrum with an m/z array and an intensity array described through the header's groups.
fn spectrum(comptime id: []const u8) Node {
    return comptime .{
        .kind = .spectrum,
        .attributes = &.{ .{ .name = "id", .value = id }, .{ .name = "defaultArrayLength", .value = "3" } },
        .children = &.{.{ .kind = .binary_data_array_list, .attributes = &.{.{ .name = "count", .value = "2" }}, .children = &.{
            array(&.{refTo("mz")}),
            array(&.{refTo("intensity")}),
        } }},
    };
}

/// A spectrum with one array of the given parameters.
fn lone(comptime id: []const u8, comptime params: []const Entry) Node {
    return comptime .{
        .kind = .spectrum,
        .attributes = &.{.{ .name = "id", .value = id }},
        .children = &.{.{ .kind = .binary_data_array_list, .children = &.{array(params)} }},
    };
}

/// The two outputs of a writer: the document in a file, and the binary file in memory.
const Out = struct {
    dir: std.testing.TmpDir,
    file: std.Io.File,
    buffer: [512]u8 = undefined,
    sink: std.Io.File.Writer = undefined,
    binary: std.Io.Writer.Allocating,
    header_input: std.Io.Reader = undefined,
    header_reader: mzml.StreamReader = undefined,

    fn init(self: *Out) !*const mzml.model.Header {
        self.dir = std.testing.tmpDir(.{});
        errdefer self.dir.cleanup();
        self.file = try self.dir.dir.createFile(io, "out.imzML", .{ .read = true });
        self.sink = self.file.writer(io, &self.buffer);
        self.binary = .init(std.testing.allocator);
        self.header_input = std.Io.Reader.fixed(HEADER);
        self.header_reader = try mzml.StreamReader.init(std.testing.allocator, &self.header_input, .{});
        return self.header_reader.readHeader();
    }

    fn deinit(self: *Out) void {
        self.header_reader.deinit();
        self.binary.deinit();
        self.file.close(io);
        self.dir.cleanup();
    }

    /// The document as written so far; the caller frees it.
    fn document(self: *Out) ![]u8 {
        try self.sink.interface.flush();
        return self.dir.dir.readFileAlloc(io, "out.imzML", std.testing.allocator, .limited(1 << 20));
    }
};

fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

test "[integration] - [imzML writing]: writes a pair that reads back, with the pair's terms in place of the header's" {
    var out: Out = undefined;
    const header = try out.init();
    defer out.deinit();
    var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{});
    defer writer.deinit();
    try writer.writeHeader(header.*);
    try writer.beginSpectra(2, "dp");
    try writer.writeSpectrum(spectrum("Scan=1"), header.groups, .{ .x = 1, .y = 1 }, &.{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } });
    try writer.writeSpectrum(spectrum("Scan=2"), header.groups, .{ .x = 2, .y = 1, .z = 3 }, &.{ .{ .float64 = &MZ }, .{ .float32 = &SECOND } });
    try writer.finish();
    try std.testing.expectEqual(null, writer.diagnostic());
    const document = try out.document();
    defer std.testing.allocator.free(document);
    const ibd = out.binary.written();

    // The binary file: the UUID, then each array where the last one ended.
    try std.testing.expectEqual(@as(usize, 16 + 2 * 24 + 2 * 12), ibd.len);
    try std.testing.expectEqualSlices(u8, &writer.uuid().bytes, ibd[0..16]);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&MZ), ibd[16..40]);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&SECOND), ibd[76..88]);
    // A drawn UUID is version 4 of the RFC's variant.
    try std.testing.expectEqual(@as(u8, 0x40), ibd[6] & 0xf0);
    try std.testing.expectEqual(@as(u8, 0x80), ibd[8] & 0xc0);

    var input = std.Io.Reader.fixed(document);
    var reader = try imzml.Reader.init(std.testing.allocator, &input, .{ .bytes = ibd }, .{});
    defer reader.deinit();
    const read = try reader.readHeader();
    // The pair's own terms, once each, where the header had another pair's.
    try std.testing.expect((try imzml.uuid(read)).?.eql(writer.uuid()));
    try std.testing.expectEqual(imzml.Mode.processed, (try imzml.mode(read)).?);
    const sums = try imzml.checksums(read);
    try std.testing.expectEqual(null, sums.md5);
    try reader.ibd().?.verify(std.testing.allocator, .sha1, sums.sha1.?);
    try std.testing.expectEqual(@as(usize, 40), sums.sha1.?.len);
    try std.testing.expectEqual(@as(usize, 1), count(document, "IMS:1000080"));
    try std.testing.expectEqual(@as(usize, 1), count(document, &writer.uuid().text()));
    // What the header said beside them is kept, and the vocabulary is declared.
    try std.testing.expectEqual(@as(usize, 1), count(document, "<userParam name=\"kept\" value=\"as written\"/>"));
    try std.testing.expectEqual(@as(usize, 1), count(document, "<cvList count=\"2\">"));
    try std.testing.expectEqual(@as(usize, 1), count(document, "<cv id=\"IMS\" fullName=\"Mass Spectrometry Imaging Ontology\""));
    // The mzML lengths say zero and no array has text.
    try std.testing.expectEqual(@as(usize, 2), count(document, "defaultArrayLength=\"0\""));
    try std.testing.expectEqual(@as(usize, 4), count(document, "<binaryDataArray encodedLength=\"0\">"));
    try std.testing.expectEqual(@as(usize, 4), count(document, "<binary></binary>") + count(document, "<binary/>"));
    // The groups already say what the arrays hold, so nothing is said twice.
    try std.testing.expectEqual(@as(usize, 1), count(document, "MS:1000523"));
    try std.testing.expectEqual(@as(usize, 2), count(document, "IMS:1000101"));

    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const first = (try reader.next(&decoded)).?;
    try std.testing.expectEqualStrings("Scan=1", first.id);
    try std.testing.expectEqual(imzml.Position{ .x = 1, .y = 1 }, (try imzml.position(first, read.groups)).?);
    try std.testing.expectEqualSlices(f64, &MZ, decoded.get(0).?.values.float64);
    try std.testing.expectEqualSlices(f32, &FIRST, decoded.get(1).?.values.float32);
    const place = (try imzml.External.read(first.binaryArrays()[1], read.groups)).?;
    try std.testing.expectEqual(imzml.External{ .offset = 40, .count = 3, .encoded_length = 12, .storage = .float32, .compression = .none, .role = .intensity }, place);
    const second = (try reader.next(&decoded)).?;
    try std.testing.expectEqual(imzml.Position{ .x = 2, .y = 1, .z = 3 }, (try imzml.position(second, read.groups)).?);
    try std.testing.expectEqualSlices(f32, &SECOND, decoded.get(1).?.values.float32);
    try std.testing.expectEqual(null, try reader.next(&decoded));
}

test "[integration] - [imzML writing]: writes a continuous pair's m/z array once and refuses another" {
    var out: Out = undefined;
    const header = try out.init();
    defer out.deinit();
    const id = try imzml.Uuid.parse(support.UUID_TEXT);
    var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{ .mode = .continuous, .checksum = .md5, .uuid = id });
    defer writer.deinit();
    try std.testing.expect(writer.uuid().eql(id));
    try writer.writeHeader(header.*);
    // The count is not known yet; finish fills it in.
    try writer.beginSpectra(null, "dp");
    try writer.writeSpectrum(spectrum("a"), header.groups, .{ .x = 1, .y = 1 }, &.{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } });
    try std.testing.expectEqual(@as(usize, 16 + 24 + 12), out.binary.written().len);

    // Other m/z values, or the same in another type, break the mode's promise: nothing is written.
    const other = [_]f64{ 100.5, 200.25, 300.5 };
    const narrow = [_]f32{ 100.5, 200.25, 300.125 };
    const before = try out.document();
    defer std.testing.allocator.free(before);
    try std.testing.expectError(error.InvalidOptions, writer.writeSpectrum(spectrum("b"), header.groups, .{ .x = 2, .y = 1 }, &.{ .{ .float64 = &other }, .{ .float32 = &SECOND } }));
    const report = writer.diagnostic().?;
    try std.testing.expectEqual(imzml.Diagnostic.Operation.write_record, report.operation);
    try std.testing.expectEqual(@as(usize, 1), report.record.?.ordinal);
    try std.testing.expectEqual(@as(usize, 0), report.array_position.?);
    try std.testing.expectError(error.TypeMismatch, writer.writeSpectrum(spectrum("b"), header.groups, null, &.{ .{ .float32 = &narrow }, .{ .float32 = &SECOND } }));
    try std.testing.expectEqual(@as(usize, 16 + 24 + 12), out.binary.written().len);
    const after = try out.document();
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);

    // The writer goes on, and the refusal is forgotten.
    try writer.writeSpectrum(spectrum("b"), header.groups, .{ .x = 2, .y = 1 }, &.{ .{ .float64 = &MZ }, .{ .float32 = &SECOND } });
    try std.testing.expectEqual(null, writer.diagnostic());
    try writer.finish();
    const ibd = out.binary.written();
    try std.testing.expectEqual(@as(usize, 16 + 24 + 12 + 12), ibd.len);
    const document = try out.document();
    defer std.testing.allocator.free(document);
    try std.testing.expectEqual(@as(usize, 1), count(document, "<spectrumList count=\"" ++ "0" ** 19 ++ "2\""));

    var index = try imzml.IndexedReader.build(std.testing.allocator, .{ .bytes = document }, .{ .bytes = ibd }, .{});
    defer index.deinit();
    try std.testing.expectEqual(imzml.Mode.continuous, (try imzml.mode(index.header())).?);
    try std.testing.expectEqual(@as(u64, 16), index.place(0, .mz).?.offset);
    try std.testing.expectEqual(@as(u64, 16), index.place(1, .mz).?.offset);
    try std.testing.expectEqual(@as(u64, 52), index.place(1, .intensity).?.offset);
    const sums = try imzml.checksums(index.header());
    try std.testing.expectEqual(null, sums.sha1);
    try index.ibd().verify(std.testing.allocator, .md5, sums.md5.?);
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    try index.read(index.find(.{ .x = 2, .y = 1 }).?, &decoded);
    try std.testing.expectEqualSlices(f64, &MZ, decoded.get(0).?.values.float64);
    try std.testing.expectEqualSlices(f32, &SECOND, decoded.get(1).?.values.float32);
}

test "[edge] - [imzML writing]: writes each type, empty arrays, and positions on scans that have them or lack them" {
    var out: Out = undefined;
    const header = try out.init();
    defer out.deinit();
    var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{});
    defer writer.deinit();
    try writer.writeHeader(header.*);
    try writer.beginSpectra(null, "dp");

    const f64s = [_]f64{ -1.5, 1e300 };
    const f32s = [_]f32{ 0.25, -8 };
    const i32s = [_]i32{ std.math.minInt(i32), 7 };
    const i64s = [_]i64{ std.math.maxInt(i64), -9 };
    // Four arrays that say nothing of their type or compression: the writer says it for them.
    const bare: Node = .{ .kind = .spectrum, .attributes = &.{.{ .name = "id", .value = "types" }}, .children = &.{.{
        .kind = .binary_data_array_list,
        .children = comptime &.{ array(&.{}), array(&.{}), array(&.{}), array(&.{}), array(&.{}) },
    }} };
    try writer.writeSpectrum(bare, header.groups, null, &.{ .{ .float64 = &f64s }, .{ .float32 = &f32s }, .{ .int32 = &i32s }, .{ .int64 = &i64s }, .{ .float32 = &.{} } });
    // No arrays at all.
    try writer.writeSpectrum(.{ .kind = .spectrum, .attributes = &.{.{ .name = "id", .value = "none" }} }, header.groups, .{ .x = 0, .y = 9 }, &.{});
    // A scan that has a position, one of its terms through a group the writer cannot change.
    const placed: Node = .{ .kind = .spectrum, .attributes = &.{.{ .name = "id", .value = "moved" }}, .children = &.{
        .{ .kind = .scan_list, .attributes = &.{.{ .name = "count", .value = "1" }}, .children = &.{.{ .kind = .scan, .params = &.{
            .{ .cv = .{ .accession = imzml.Terms.POSITION_X, .value = "70" } },
            .{ .user = .{ .name = "note", .value = "kept" } },
            .{ .cv = .{ .accession = imzml.Terms.POSITION_Y, .value = "80" } },
            .{ .cv = .{ .accession = imzml.Terms.POSITION_Z, .value = "90" } },
        } }} },
    } };
    try writer.writeSpectrum(placed, header.groups, .{ .x = 5, .y = 6 }, &.{});
    try writer.writeSpectrum(placed, header.groups, null, &.{});
    try writer.finish();

    const document = try out.document();
    defer std.testing.allocator.free(document);
    var input = std.Io.Reader.fixed(document);
    var reader = try imzml.Reader.init(std.testing.allocator, &input, .{ .bytes = out.binary.written() }, .{});
    defer reader.deinit();
    const read = try reader.readHeader();
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const types = (try reader.next(&decoded)).?;
    try std.testing.expectEqual(null, try imzml.position(types, read.groups));
    try std.testing.expectEqualSlices(f64, &f64s, decoded.get(0).?.values.float64);
    try std.testing.expectEqualSlices(f32, &f32s, decoded.get(1).?.values.float32);
    try std.testing.expectEqualSlices(i32, &i32s, decoded.get(2).?.values.int32);
    try std.testing.expectEqualSlices(i64, &i64s, decoded.get(3).?.values.int64);
    try std.testing.expectEqual(@as(usize, 0), decoded.get(4).?.values.float32.len);
    // The empty array lies where the file ended, and takes nothing.
    const empty = (try imzml.External.read(types.binaryArrays()[4], read.groups)).?;
    try std.testing.expectEqual(@as(u64, out.binary.written().len), empty.offset);

    // A spectrum without a scan gets one for its position, written as passed.
    const none = (try reader.next(&decoded)).?;
    try std.testing.expectEqual(imzml.Position{ .x = 0, .y = 9 }, (try imzml.position(none, read.groups)).?);
    try std.testing.expectEqual(@as(usize, 1), none.scans().len);
    // A new position replaces all three terms and leaves the scan's other parameters.
    const moved = (try reader.next(&decoded)).?;
    try std.testing.expectEqual(imzml.Position{ .x = 5, .y = 6 }, (try imzml.position(moved, read.groups)).?);
    try std.testing.expectEqualStrings("kept", moved.scans()[0].params[0].user.value.?);
    // No position passed: the scan is the caller's.
    const kept = (try reader.next(&decoded)).?;
    try std.testing.expectEqual(imzml.Position{ .x = 70, .y = 80, .z = 90 }, (try imzml.position(kept, read.groups)).?);
    try std.testing.expectEqual(null, try reader.next(&decoded));
}

test "[failure] - [imzML writing]: refuses what would not read back, writes nothing for it, and goes on" {
    var out: Out = undefined;
    const header = try out.init();
    defer out.deinit();
    try std.testing.expectError(error.InvalidOptions, imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{ .checksum = .sha256 }));
    var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{});
    defer writer.deinit();
    const values = [_]Values{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } };

    // Calls out of order.
    try std.testing.expectError(error.InvalidState, writer.beginSpectra(1, "dp"));
    try std.testing.expectError(error.InvalidState, writer.writeSpectrum(spectrum("s"), header.groups, null, &values));
    try std.testing.expectError(error.InvalidState, writer.finish());
    try std.testing.expectEqual(error.InvalidState, writer.diagnostic().?.code);

    // A header that mzML would not accept either, and one whose pair term sits in a group.
    var bare = header.*;
    bare.document.children = &.{};
    try std.testing.expectError(error.InvalidStructure, writer.writeHeader(bare));
    const grouped_content: Node = .{ .kind = .file_description, .children = &.{.{ .kind = .file_content, .params = &.{.{ .group_ref = .{ .ref = "pair" } }} }} };
    var grouped = header.*;
    grouped.document.children = &.{ header.document.child(.cv_list).?, grouped_content };
    grouped.groups = &.{.{ .id = "pair", .entries = &.{.{ .cv = .{ .accession = imzml.Terms.UUID, .value = support.UUID_TEXT } }} }};
    try std.testing.expectError(error.ConflictingParameter, writer.writeHeader(grouped));
    try std.testing.expectEqual(@as(usize, 0), out.binary.written().len);
    try writer.writeHeader(header.*);
    try std.testing.expectError(error.InvalidState, writer.writeHeader(header.*));
    try writer.beginSpectra(null, "dp");
    const start = out.binary.written().len;

    const Case = struct { node: Node, position: ?imzml.Position = null, values: []const Values, expected: anyerror, array: ?usize = null };
    for ([_]Case{
        .{ .node = .{ .kind = .chromatogram }, .values = &.{}, .expected = error.InvalidStructure },
        .{ .node = spectrum("s"), .values = values[0..1], .expected = error.CountMismatch },
        .{ .node = .{ .kind = .spectrum }, .values = &values, .expected = error.CountMismatch },
        // The group says 64-bit floats and 32-bit floats, in that order.
        .{ .node = spectrum("s"), .values = &.{ values[1], values[1] }, .expected = error.TypeMismatch, .array = 0 },
        .{ .node = spectrum("s"), .values = &.{ values[0], .{ .int32 = &.{ 1, 2, 3 } } }, .expected = error.TypeMismatch, .array = 1 },
        // The narrow types are read and not written.
        .{ .node = lone("s", &.{.{ .cv = .{ .accession = imzml.Terms.INT16 } }}), .values = &.{.{ .int32 = &.{1} }}, .expected = error.TypeMismatch, .array = 0 },
        .{ .node = lone("s", &.{.{ .cv = .{ .accession = .{ .raw = "MS:1000574" } } }}), .values = values[0..1], .expected = error.UnsupportedEncoding, .array = 0 },
        .{ .node = lone("s", &.{ .{ .cv = .{ .accession = .{ .raw = "MS:1000521" } } }, .{ .cv = .{ .accession = .{ .raw = "MS:1000523" } } } }), .values = values[0..1], .expected = error.ConflictingPrimitive, .array = 0 },
        .{ .node = lone("s", &.{refTo("absent")}), .values = values[0..1], .expected = error.MissingGroup, .array = 0 },
        // A position term the writer would have to change inside a group.
        .{
            .node = .{ .kind = .spectrum, .children = &.{.{ .kind = .scan_list, .children = &.{.{ .kind = .scan, .params = &.{refTo("plane")} }} }} },
            .position = .{ .x = 1, .y = 1 },
            .values = &.{},
            .expected = error.ConflictingParameter,
        },
        .{ .node = .{ .kind = .spectrum, .children = &.{.{ .kind = .scan_list }} }, .position = .{ .x = 1, .y = 1 }, .values = &.{}, .expected = error.InvalidStructure },
    }) |case| {
        const before = try out.document();
        defer std.testing.allocator.free(before);
        try std.testing.expectError(case.expected, writer.writeSpectrum(case.node, header.groups, case.position, case.values));
        const report = writer.diagnostic().?;
        try std.testing.expectEqual(case.expected, report.code);
        try std.testing.expectEqual(@as(usize, 0), report.record.?.ordinal);
        try std.testing.expectEqual(case.array, report.array_position);
        try std.testing.expectEqual(start, out.binary.written().len);
        const after = try out.document();
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    // After every refusal the pair still comes out whole.
    try writer.writeSpectrum(spectrum("s"), header.groups, .{ .x = 1, .y = 1 }, &values);
    try writer.finish();
    try std.testing.expectError(error.InvalidState, writer.finish());
    const document = try out.document();
    defer std.testing.allocator.free(document);
    var index = try imzml.IndexedReader.build(std.testing.allocator, .{ .bytes = document }, .{ .bytes = out.binary.written() }, .{});
    defer index.deinit();
    try std.testing.expectEqual(@as(usize, 1), index.len());
    try index.ibd().verify(std.testing.allocator, .sha1, (try imzml.checksums(index.header())).sha1.?);
}

test "[edge] - [imzML writing]: says every array it stores is external data, whatever the source said" {
    var out: Out = undefined;
    const header = try out.init();
    defer out.deinit();
    var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{});
    defer writer.deinit();
    try writer.writeHeader(header.*);
    try writer.beginSpectra(null, "dp");
    const float64: Entry = .{ .cv = .{ .cv_ref = "MS", .accession = .{ .raw = "MS:1000523" }, .name = "64-bit float" } };
    const none: Entry = .{ .cv = .{ .cv_ref = "MS", .accession = .{ .raw = "MS:1000576" }, .name = "no compression" } };
    // The array's own term says the opposite of where the writer puts the values, or says nothing
    // a reader can parse: both are replaced.
    inline for (.{ "false", "yes" }, .{ "a", "b" }) |value, id| {
        const node = comptime lone(id, &.{ float64, none, .{ .cv = .{ .cv_ref = "IMS", .accession = imzml.Terms.EXTERNAL_DATA, .name = "external data", .value = value } } });
        try writer.writeSpectrum(node, header.groups, null, &.{.{ .float64 = &MZ }});
    }
    // A false through a group cannot be changed from here: the spectrum is refused, and nothing
    // is written.
    const groups = [_]mzml.cv.Group{.{ .id = "local", .entries = &.{.{ .cv = .{ .accession = imzml.Terms.EXTERNAL_DATA, .value = "false" } }} }};
    const before = out.binary.written().len;
    try std.testing.expectError(error.ConflictingParameter, writer.writeSpectrum(comptime lone("c", &.{ float64, none, refTo("local") }), &groups, null, &.{.{ .float64 = &MZ }}));
    try std.testing.expectEqual(@as(usize, 0), writer.diagnostic().?.array_position.?);
    try std.testing.expectEqual(before, out.binary.written().len);
    try writer.finish();

    const document = try out.document();
    defer std.testing.allocator.free(document);
    // Two in the header's groups, and one for each array written.
    try std.testing.expectEqual(@as(usize, 4), count(document, "accession=\"IMS:1000101\" name=\"external data\" value=\"true\""));
    try std.testing.expectEqual(@as(usize, 0), count(document, "value=\"false\""));
    try std.testing.expectEqual(@as(usize, 0), count(document, "value=\"yes\""));
}

/// A spectrum with two arrays described by one group.
fn twin(comptime id: []const u8, comptime group: []const u8) Node {
    return comptime .{
        .kind = .spectrum,
        .attributes = &.{.{ .name = "id", .value = id }},
        .children = &.{.{ .kind = .binary_data_array_list, .children = &.{ array(&.{refTo(group)}), array(&.{refTo(group)}) } }},
    };
}

test "[failure] - [imzML writing]: refuses a second m/z or intensity array in a spectrum, in either mode" {
    for ([_]imzml.Mode{ .processed, .continuous }) |mode| {
        var out: Out = undefined;
        const header = try out.init();
        defer out.deinit();
        var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{ .mode = mode });
        defer writer.deinit();
        try writer.writeHeader(header.*);
        try writer.beginSpectra(null, "dp");
        try writer.writeSpectrum(spectrum("first"), header.groups, null, &.{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } });
        const written = out.binary.written().len;
        // A pixel is read by one array of each role; the index refuses a spectrum with two.
        try std.testing.expectError(error.RepeatedArray, writer.writeSpectrum(twin("mz", "mz"), header.groups, null, &.{ .{ .float64 = &MZ }, .{ .float64 = &MZ } }));
        try std.testing.expectEqual(@as(usize, 1), writer.diagnostic().?.array_position.?);
        try std.testing.expectError(error.RepeatedArray, writer.writeSpectrum(twin("intensity", "intensity"), header.groups, null, &.{ .{ .float32 = &FIRST }, .{ .float32 = &SECOND } }));
        try std.testing.expectEqual(written, out.binary.written().len);
        // Arrays of other roles may repeat.
        const plain = comptime Node{ .kind = .spectrum, .attributes = &.{.{ .name = "id", .value = "plain" }}, .children = &.{.{ .kind = .binary_data_array_list, .children = &.{ array(&.{}), array(&.{}) } }} };
        try writer.writeSpectrum(plain, header.groups, null, &.{ .{ .int32 = &.{ 1, 2 } }, .{ .int32 = &.{3} } });
        try writer.finish();
        const document = try out.document();
        defer std.testing.allocator.free(document);
        var index = try imzml.IndexedReader.build(std.testing.allocator, .{ .bytes = document }, .{ .bytes = out.binary.written() }, .{});
        defer index.deinit();
        try std.testing.expectEqual(@as(usize, 2), index.len());
    }
}

test "[failure] - [imzML writing]: stops for good when an output fails" {
    var out: Out = undefined;
    const header = try out.init();
    defer out.deinit();
    // A binary file with room for the UUID and one m/z array, and no more.
    var small: [16 + 24]u8 = undefined;
    var binary = std.Io.Writer.fixed(&small);
    var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &binary, .{});
    defer writer.deinit();
    try writer.writeHeader(header.*);
    try writer.beginSpectra(null, "dp");
    try std.testing.expectError(error.WriteFailed, writer.writeSpectrum(spectrum("s"), header.groups, null, &.{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } }));
    const report = writer.diagnostic().?;
    try std.testing.expectEqual(imzml.Diagnostic.File.binary, report.file);
    try std.testing.expectEqual(imzml.Diagnostic.Id.write_failed, report.id);
    try std.testing.expectEqual(@as(usize, 0), report.record.?.ordinal);
    try std.testing.expectError(error.FailedState, writer.writeSpectrum(spectrum("s"), header.groups, null, &.{}));
    try std.testing.expectError(error.FailedState, writer.finish());
    try std.testing.expectEqual(error.WriteFailed, writer.diagnostic().?.code);

    // A failure of the mzML writer stops this one too: a second spectrum list is not mzML.
    var second: Out = undefined;
    const again = try second.init();
    defer second.deinit();
    var other = try imzml.Writer.init(std.testing.allocator, &second.sink, &second.binary.writer, .{});
    defer other.deinit();
    try other.writeHeader(again.*);
    try other.beginSpectra(1, "dp");
    try other.writeSpectrum(spectrum("s"), again.groups, null, &.{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } });
    // One more than the count the list was opened with.
    try std.testing.expectError(error.CountMismatch, other.writeSpectrum(spectrum("t"), again.groups, null, &.{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } }));
    try std.testing.expectEqual(imzml.Diagnostic.File.document, other.diagnostic().?.file);
    try std.testing.expectEqual(mzml.Diagnostic.Operation.write_record, other.diagnostic().?.detail.document.operation);
    // The refused spectrum's arrays did not reach the binary file.
    try std.testing.expectEqual(@as(usize, 16 + 24 + 12), second.binary.written().len);
    try std.testing.expectError(error.FailedState, other.finish());
}

test "[failure] - [imzML writing]: refuses a document file that already holds bytes, writing to neither file" {
    var out: Out = undefined;
    const header = try out.init();
    defer out.deinit();
    try out.file.writeStreamingAll(io, "earlier");
    var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{});
    defer writer.deinit();
    try std.testing.expectError(error.InvalidOptions, writer.writeHeader(header.*));
    const document = try out.document();
    defer std.testing.allocator.free(document);
    try std.testing.expectEqualStrings("earlier", document);
    try std.testing.expectEqual(@as(usize, 0), out.binary.written().len);
}

test "[failure] - [imzML writing]: a binary sink cannot call back into the writer that drains into it" {
    const Reentrant = struct {
        interface: std.Io.Writer,
        out: *std.Io.Writer,
        target: ?*imzml.Writer = null,
        groups: []const mzml.cv.Group = &.{},
        refused: usize = 0,
        accepted: usize = 0,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("interface", w));
            if (self.target) |target| {
                const values = [_]Values{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } };
                if (target.writeSpectrum(spectrum("inner"), self.groups, null, &values)) |_| {
                    self.accepted += 1;
                } else |err| if (err == error.InvalidState) {
                    self.refused += 1;
                } else return error.WriteFailed;
                if (target.finish()) |_| {
                    self.accepted += 1;
                } else |err| if (err == error.InvalidState) {
                    self.refused += 1;
                } else return error.WriteFailed;
            }
            try self.out.writeAll(w.buffered());
            w.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                try self.out.writeAll(bytes);
                written += bytes.len;
            }
            for (0..splat) |_| try self.out.writeAll(data[data.len - 1]);
            return written + data[data.len - 1].len * splat;
        }
    };
    const id: imzml.Uuid = .{ .bytes = .{ 0x52, 0x33, 0xf9, 0xe6, 0x09, 0xb9, 0x4a, 0x00, 0xab, 0x01, 0xaf, 0x5d, 0xf4, 0xbe, 0x38, 0x15 } };
    var outputs: [2]Out = undefined;
    var documents: [2][]u8 = undefined;
    var refused: usize = 0;
    for (&outputs, &documents, [_]bool{ false, true }) |*out, *document, reenter| {
        const header = try out.init();
        var buffer: [8]u8 = undefined;
        var sink: Reentrant = .{ .interface = .{ .vtable = &.{ .drain = Reentrant.drain }, .buffer = &buffer }, .out = &out.binary.writer, .groups = header.groups };
        var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &sink.interface, .{ .uuid = id });
        defer writer.deinit();
        if (reenter) sink.target = &writer;
        try writer.writeHeader(header.*);
        try writer.beginSpectra(2, "dp");
        try writer.writeSpectrum(spectrum("Scan=1"), header.groups, .{ .x = 1, .y = 1 }, &.{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } });
        try writer.writeSpectrum(spectrum("Scan=2"), header.groups, .{ .x = 2, .y = 1 }, &.{ .{ .float64 = &MZ }, .{ .float32 = &SECOND } });
        try writer.finish();
        sink.target = null;
        try sink.interface.flush();
        // Each call from the sink is refused without a report, and the pair is the one written
        // without them.
        try std.testing.expectEqual(@as(usize, 0), sink.accepted);
        try std.testing.expectEqual(null, writer.diagnostic());
        refused += sink.refused;
        document.* = try out.document();
    }
    defer for (&outputs, documents) |*out, document| {
        std.testing.allocator.free(document);
        out.deinit();
    };
    try std.testing.expect(refused != 0);
    try std.testing.expectEqualStrings(documents[0], documents[1]);
    try std.testing.expectEqualSlices(u8, outputs[0].binary.written(), outputs[1].binary.written());
}

test "[integration] - [imzML writing]: copies a pair spectrum by spectrum with every array where the copy puts it" {
    const mz_b = [_]f64{ 150.75, 250.5 };
    const big = [_]i64{ 1, -2 };
    var pair = try support.Pair.init(std.testing.allocator, .{ .mode = "IMS:1000031" });
    defer pair.deinit();
    // Arrays out of file order, a gap, a third array, and a pixel without arrays.
    var late: support.Array = .of(f32, &SECOND, support.INTENSITY);
    late.encoded_length = 999;
    try pair.spectrum(.{ .x = 1, .y = 1 }, &.{ .of(f32, &FIRST, support.INTENSITY), .of(f64, &MZ, support.MZ), .of(i64, &big, null) });
    try pair.ibd.appendSlice(std.testing.allocator, "unused bytes");
    try pair.spectrum(.{ .x = 2, .y = 1, .z = 4 }, &.{ .of(f64, &mz_b, support.MZ), late });
    try pair.spectrum(.{ .x = 3, .y = 1 }, &.{});
    try pair.finish();

    var out: Out = undefined;
    _ = try out.init();
    defer out.deinit();
    var input = std.Io.Reader.fixed(pair.document.items);
    var reader = try imzml.Reader.init(std.testing.allocator, &input, .{ .bytes = pair.ibd.items }, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    var writer = try imzml.Writer.init(std.testing.allocator, &out.sink, &out.binary.writer, .{ .uuid = reader.ibd().?.uuid() });
    defer writer.deinit();
    try writer.writeHeader(header.*);
    try writer.beginSpectra(null, "dp");
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    var values: [4]Values = undefined;
    while (try reader.next(&decoded)) |record| {
        for (0..decoded.len()) |position| values[position] = decoded.get(position).?.values;
        // The scans are copied as they are.
        try writer.writeSpectrum(record.node, header.groups, null, values[0..decoded.len()]);
    }
    try writer.finish();

    const document = try out.document();
    defer std.testing.allocator.free(document);
    const ibd = out.binary.written();
    // Packed: the UUID and the five arrays, without the gap.
    try std.testing.expectEqual(@as(usize, 16 + 12 + 24 + 16 + 16 + 12), ibd.len);
    var copied = std.Io.Reader.fixed(document);
    var again = try imzml.Reader.init(std.testing.allocator, &copied, .{ .bytes = ibd }, .{});
    defer again.deinit();
    const read = try again.readHeader();
    const first = (try again.next(&decoded)).?;
    try std.testing.expectEqualStrings("Scan=1", first.id);
    try std.testing.expectEqual(imzml.Position{ .x = 1, .y = 1 }, (try imzml.position(first, read.groups)).?);
    try std.testing.expectEqualSlices(f32, &FIRST, decoded.get(0).?.values.float32);
    try std.testing.expectEqualSlices(f64, &MZ, decoded.get(1).?.values.float64);
    try std.testing.expectEqualSlices(i64, &big, decoded.get(2).?.values.int64);
    const second = (try again.next(&decoded)).?;
    try std.testing.expectEqual(imzml.Position{ .x = 2, .y = 1, .z = 4 }, (try imzml.position(second, read.groups)).?);
    try std.testing.expectEqualSlices(f64, &mz_b, decoded.get(0).?.values.float64);
    try std.testing.expectEqualSlices(f32, &SECOND, decoded.get(1).?.values.float32);
    // Each array's terms are there once, and say where the copy put it.
    const place = (try imzml.External.read(second.binaryArrays()[1], read.groups)).?;
    try std.testing.expectEqual(@as(u64, 12), place.encoded_length.?);
    try std.testing.expectEqual(@as(u64, ibd.len - 12), place.offset);
    _ = (try again.next(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    try std.testing.expectEqual(null, try again.next(&decoded));
}

test "[failure] - [imzML writing]: frees everything when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var out: Out = undefined;
            const header = try out.init();
            defer out.deinit();
            var writer = try imzml.Writer.init(allocator, &out.sink, &out.binary.writer, .{ .mode = .continuous });
            defer writer.deinit();
            try writer.writeHeader(header.*);
            try writer.beginSpectra(null, "dp");
            try writer.writeSpectrum(spectrum("a"), header.groups, .{ .x = 1, .y = 1 }, &.{ .{ .float64 = &MZ }, .{ .float32 = &FIRST } });
            try writer.writeSpectrum(.{ .kind = .spectrum, .attributes = &.{.{ .name = "id", .value = "b" }} }, header.groups, .{ .x = 2, .y = 1 }, &.{});
            try writer.finish();
        }
    }.run, .{});
}
