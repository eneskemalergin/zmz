//! Checks the imzML checker's process status and output.

const std = @import("std");
const options = @import("check_test_options");

const UUID = [16]u8{ 0x52, 0x33, 0xf9, 0xe6, 0x09, 0xb9, 0x4a, 0x00, 0xab, 0x01, 0xaf, 0x5d, 0xf4, 0xbe, 0x38, 0x15 };
const HEAD = "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1'><cvList count='2'><cv id='MS'/><cv id='IMS'/></cvList><fileDescription><fileContent>";
const GROUPS = "</fileContent></fileDescription><referenceableParamGroupList count='3'>" ++
    "<referenceableParamGroup id='mz'><cvParam cvRef='MS' accession='MS:1000514' name='m/z array'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000521' name='32-bit float'/><cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000101' name='external data' value='true'/></referenceableParamGroup>" ++
    "<referenceableParamGroup id='intensity'><cvParam cvRef='MS' accession='MS:1000515' name='intensity array'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000521' name='32-bit float'/><cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000101' name='external data' value='true'/></referenceableParamGroup>" ++
    // The same without the external data term.
    "<referenceableParamGroup id='bare'><cvParam cvRef='MS' accession='MS:1000515' name='intensity array'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000521' name='32-bit float'/><cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "</referenceableParamGroup></referenceableParamGroupList>" ++
    "<scanSettingsList count='1'><scanSettings id='s'>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000042' name='max count of pixels x' value='2'/>" ++
    "<cvParam cvRef='IMS' accession='IMS:1000043' name='max count of pixels y' value='1'/>" ++
    "</scanSettings></scanSettingsList><run id='r'>";

fn scan(comptime x: u32, comptime y: u32) []const u8 {
    return std.fmt.comptimePrint("<scanList count='1'><scan><cvParam cvRef='IMS' accession='IMS:1000050' name='position x' value='{d}'/>" ++
        "<cvParam cvRef='IMS' accession='IMS:1000051' name='position y' value='{d}'/></scan></scanList>", .{ x, y });
}

// An array of three 32-bit floats in the binary file; `encoded` is its encoded length term.
fn external(comptime group: []const u8, comptime offset: u64, comptime count: u64, comptime encoded: u64) []const u8 {
    return std.fmt.comptimePrint("<binaryDataArray encodedLength='0'><referenceableParamGroupRef ref='{s}'/>" ++
        "<cvParam cvRef='IMS' accession='IMS:1000102' name='external offset' value='{d}'/>" ++
        "<cvParam cvRef='IMS' accession='IMS:1000103' name='external array length' value='{d}'/>" ++
        "<cvParam cvRef='IMS' accession='IMS:1000104' name='external encoded length' value='{d}'/><binary/></binaryDataArray>", .{ group, offset, count, encoded });
}

// A continuous pair of two pixels: one m/z array at 16, and intensity arrays at 28 and 40.
const GOOD_SPECTRA = "<spectrumList count='2' defaultDataProcessingRef='dp'>" ++
    "<spectrum id='Scan=1' index='0' defaultArrayLength='0'>" ++ scan(1, 1) ++ "<binaryDataArrayList count='2'>" ++
    external("mz", 16, 3, 12) ++ external("intensity", 28, 3, 12) ++ "</binaryDataArrayList></spectrum>" ++
    "<spectrum id='Scan=2' index='1' defaultArrayLength='0'>" ++ scan(2, 1) ++ "<binaryDataArrayList count='2'>" ++
    external("mz", 16, 3, 12) ++ external("intensity", 40, 3, 12) ++ "</binaryDataArrayList></spectrum>" ++
    "</spectrumList></run></mzML>";

// Everything the checker counts without stopping, in a binary file of 60 bytes: a spectrum
// outside the declared image with its m/z array kept in the document and an encoded length that
// is not its bytes; one without a position whose array overlaps the first's; two at one pixel
// that share an array; a chromatogram; eight unused bytes in the middle and eight at the end.
const ODD_SPECTRA = "<spectrumList count='4' defaultDataProcessingRef='dp'>" ++
    "<spectrum id='A' index='0' defaultArrayLength='0'>" ++ scan(3, 1) ++ "<binaryDataArrayList count='2'>" ++
    "<binaryDataArray encodedLength='12' arrayLength='1'><cvParam cvRef='MS' accession='MS:1000514' name='m/z array'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/><cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "<binary>AAAAAAAA8D8=</binary></binaryDataArray>" ++ external("bare", 16, 3, 5) ++ "</binaryDataArrayList></spectrum>" ++
    "<spectrum id='B' index='1' defaultArrayLength='0'><binaryDataArrayList count='1'>" ++ external("bare", 20, 3, 12) ++ "</binaryDataArrayList></spectrum>" ++
    "<spectrum id='C' index='2' defaultArrayLength='0'>" ++ scan(1, 1) ++ "<binaryDataArrayList count='1'>" ++ external("intensity", 40, 3, 12) ++ "</binaryDataArrayList></spectrum>" ++
    "<spectrum id='D' index='3' defaultArrayLength='0'>" ++ scan(1, 1) ++ "<binaryDataArrayList count='1'>" ++ external("intensity", 40, 3, 12) ++ "</binaryDataArrayList></spectrum>" ++
    "</spectrumList><chromatogramList count='1' defaultDataProcessingRef='dp'><chromatogram id='tic' index='0' defaultArrayLength='0'/></chromatogramList></run></mzML>";

fn term(comptime accession: []const u8, comptime value: ?[]const u8) []const u8 {
    return "<cvParam cvRef='IMS' accession='" ++ accession ++ "' name='term'" ++ (if (value) |text| " value='" ++ text ++ "'" else "") ++ "/>";
}

fn run(dir: std.Io.Dir, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
}

fn executablePath() ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, options.executable, std.testing.allocator);
}

// The binary file: the UUID, then bytes that count up, so every array has values of its own.
fn binary(comptime size: usize) [size]u8 {
    var bytes: [size]u8 = undefined;
    @memcpy(bytes[0..16], &UUID);
    for (bytes[16..], 16..) |*byte, i| byte.* = @intCast(i);
    return bytes;
}

test "[cli] - [check-imzml]: reads a pair, compares lookups, and verifies each declared checksum" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const ibd = binary(52);
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(&ibd, &digest, .{});
    const document = try std.fmt.allocPrint(std.testing.allocator, HEAD ++ term("IMS:1000080", "5233F9E609B94A00AB01AF5DF4BE3815") ++ term("IMS:1000030", null) ++
        "<cvParam cvRef='IMS' accession='IMS:1000091' name='ibd SHA-1' value='{s}'/>" ++ GROUPS ++ GOOD_SPECTRA, .{std.fmt.bytesToHex(digest, .upper)});
    defer std.testing.allocator.free(document);
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "good.imzML", .data = document });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "good.ibd", .data = &ibd });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "elsewhere.IBD", .data = &ibd });
    const executable = try executablePath();
    defer std.testing.allocator.free(executable);
    const expected = "good.imzML: spectra=2 chromatograms=0 arrays=4 values=12 lookups=3 uuid=matches mode=continuous mz_places=1 sha1=matches\n" ++
        "oddities: no_position=0 outside_declared_counts=0 repeated_positions=0 inline_arrays=0 no_external_data=0" ++
        " encoded_length_differs=0 overlapping_arrays=0 unused_bytes=0\n";
    // The binary file is the document's name with `.ibd`, or the argument after it.
    for ([_][]const []const u8{ &.{ executable, "good.imzML" }, &.{ executable, "good.imzML", "elsewhere.IBD" } }) |argv| {
        const result = try run(dir.dir, argv);
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expectEqualStrings("", result.stderr);
        try std.testing.expectEqualStrings(expected, result.stdout);
    }
    // Two pairs in one call.
    const both = try run(dir.dir, &.{ executable, "good.imzML", "good.imzML", "good.ibd" });
    defer std.testing.allocator.free(both.stdout);
    defer std.testing.allocator.free(both.stderr);
    try std.testing.expectEqualStrings(expected ++ expected, both.stdout);
}

test "[cli] - [check-imzml]: counts what a reader gets past and still checks the pair" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{
        .sub_path = "odd.imzML",
        .data = comptime HEAD ++ term("IMS:1000080", "{5233f9e6-09b9-4a00-ab01-af5df4be3815}") ++ term("IMS:1000030", null) ++ term("IMS:1000031", null) ++
            GROUPS ++ ODD_SPECTRA,
    });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "odd.ibd", .data = &binary(60) });
    const executable = try executablePath();
    defer std.testing.allocator.free(executable);
    const result = try run(dir.dir, &.{ executable, "odd.imzML" });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqualStrings("odd.imzML: spectra=4 chromatograms=1 arrays=5 values=13 lookups=3 uuid=matches mode=both mz_places=0\n" ++
        "oddities: no_position=1 outside_declared_counts=1 repeated_positions=1 inline_arrays=1 no_external_data=2" ++
        " encoded_length_differs=1 overlapping_arrays=1 unused_bytes=16\n", result.stdout);
}

test "[cli] - [check-imzml]: reads a pair that fails its own checks to the end, then exits with status 1" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const ibd = binary(52);
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "first.ibd", .data = &ibd });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "second.ibd", .data = &ibd });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "third.ibd", .data = &ibd });
    // A checksum that is not the file's, another data set's UUID, and a checksum that is no digest.
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "first.imzML", .data = comptime HEAD ++ term("IMS:1000080", "5233f9e609b94a00ab01af5df4be3815") ++ term("IMS:1000090", "0" ** 32) ++ GROUPS ++ GOOD_SPECTRA });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "second.imzML", .data = comptime HEAD ++ term("IMS:1000080", "00000000-0000-4000-8000-000000000001") ++ GROUPS ++ GOOD_SPECTRA });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "third.imzML", .data = comptime HEAD ++ term("IMS:1000080", "5233f9e609b94a00ab01af5df4be3815") ++ term("IMS:1000092", "not a digest") ++ GROUPS ++ GOOD_SPECTRA });
    const executable = try executablePath();
    defer std.testing.allocator.free(executable);
    const Case = struct { name: []const u8, fields: []const u8, failed: []const u8 };
    for ([_]Case{
        .{ .name = "first", .fields = "uuid=matches mode=none mz_places=1 md5=differs", .failed = "md5=differs" },
        .{ .name = "second", .fields = "uuid=differs mode=none mz_places=1", .failed = "uuid=differs" },
        .{ .name = "third", .fields = "uuid=matches mode=none mz_places=1 sha256=unreadable", .failed = "sha256=unreadable" },
    }) |case| {
        var path: [32]u8 = undefined;
        const document = try std.fmt.bufPrint(&path, "{s}.imzML", .{case.name});
        const result = try run(dir.dir, &.{ executable, document });
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
        // Every array is still read and counted; the status says the pair does not hold together.
        const first_line = try std.fmt.allocPrint(std.testing.allocator, "{s}: spectra=2 chromatograms=0 arrays=4 values=12 lookups=3 {s}\n", .{ document, case.fields });
        defer std.testing.allocator.free(first_line);
        try std.testing.expect(std.mem.startsWith(u8, result.stdout, first_line));
        const message = try std.fmt.allocPrint(std.testing.allocator, "{s}: the pair fails its own checks: {s}\n", .{ document, case.failed });
        defer std.testing.allocator.free(message);
        try std.testing.expectEqualStrings(message, result.stderr);
    }
    // The pair after a failing one is still checked.
    const both = try run(dir.dir, &.{ executable, "second.imzML", "first.imzML" });
    defer std.testing.allocator.free(both.stdout);
    defer std.testing.allocator.free(both.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, both.term);
    try std.testing.expectEqual(4, std.mem.count(u8, both.stdout, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, both.stdout, "first.imzML: spectra=2") != null);
    try std.testing.expectEqualStrings("second.imzML: the pair fails its own checks: uuid=differs\n" ++
        "first.imzML: the pair fails its own checks: md5=differs\n", both.stderr);
}

test "[cli] - [check-imzml]: stops at a pair the library refuses, with the report, and rejects a call without a document" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    // The first array claims a hundred values of a file that holds nine.
    try dir.dir.writeFile(std.testing.io, .{
        .sub_path = "short.imzML",
        .data = comptime HEAD ++ GROUPS ++ "<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='Scan=1' index='0' defaultArrayLength='0'>" ++
            "<binaryDataArrayList count='1'>" ++ external("mz", 16, 100, 400) ++ "</binaryDataArrayList></spectrum></spectrumList></run></mzML>",
    });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "short.ibd", .data = &binary(52) });
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "alone.imzML", .data = HEAD ++ GROUPS ++ "</run></mzML>" });
    const executable = try executablePath();
    defer std.testing.allocator.free(executable);

    const refused = try run(dir.dir, &.{ executable, "short.imzML" });
    defer std.testing.allocator.free(refused.stdout);
    defer std.testing.allocator.free(refused.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, refused.term);
    try std.testing.expectEqualStrings("", refused.stdout);
    try std.testing.expectEqualStrings("short.imzML: TruncatedSource\n" ++
        "[ZMZ0026] read_array: source ended before the requested bytes (TruncatedSource); file=binary; spectrum_ordinal=0; array_position=0;" ++
        " offset=16; needed=400; file_size=52\n", refused.stderr);

    // A document whose binary file is not there, and a call that names only a binary file.
    const alone = try run(dir.dir, &.{ executable, "alone.imzML" });
    defer std.testing.allocator.free(alone.stdout);
    defer std.testing.allocator.free(alone.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, alone.term);
    try std.testing.expectEqualStrings("alone.imzML: FileNotFound\n", alone.stderr);
    for ([_][]const []const u8{ &.{executable}, &.{ executable, "short.ibd" } }) |argv| {
        const usage = try run(dir.dir, argv);
        defer std.testing.allocator.free(usage.stdout);
        defer std.testing.allocator.free(usage.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, usage.term);
        try std.testing.expectEqualStrings("usage: zig build check-imzml -- FILE.imzML [FILE.ibd] [FILE.imzML [FILE.ibd] ...]\n", usage.stderr);
    }
}
