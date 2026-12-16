//! Checks the explicit-file checker's process status and output.

const std = @import("std");
const options = @import("check_test_options");

// A document up to its run's opening tag.
const HEAD =
    "<?xml version='1.0' encoding='UTF-8'?><mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1.0'>" ++
    "<cvList count='1'><cv id='MS' fullName='PSI-MS' URI='urn:test'/></cvList>" ++
    "<fileDescription><fileContent/></fileDescription>" ++
    "<softwareList count='1'><software id='s' version='1'/></softwareList>" ++
    "<instrumentConfigurationList count='1'><instrumentConfiguration id='ic'/></instrumentConfigurationList>" ++
    "<dataProcessingList count='1'><dataProcessing id='dp'/></dataProcessingList>" ++
    "<run id='r' defaultInstrumentConfigurationRef='ic'>";

// One MS2 spectrum whose peak intensity and lower isolation offset are malformed, beside a valid
// m/z, charge, and target.
const MALFORMED_FIELDS =
    HEAD ++ "<spectrumList count='1' defaultDataProcessingRef='dp'>" ++
    "<spectrum id='scan=1' index='0' defaultArrayLength='0'>" ++
    "<cvParam cvRef='MS' accession='MS:1000511' name='ms level' value='2'/>" ++
    "<precursorList count='1'><precursor><isolationWindow>" ++
    "<cvParam cvRef='MS' accession='MS:1000827' name='isolation window target m/z' value='445.3'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000828' name='isolation window lower offset' value=''/>" ++
    "</isolationWindow><selectedIonList count='1'><selectedIon>" ++
    "<cvParam cvRef='MS' accession='MS:1000744' name='selected ion m/z' value='445.34'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000041' name='charge state' value='2'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000042' name='peak intensity' value='0 1+'/>" ++
    "</selectedIon></selectedIonList><activation/></precursor></precursorList>" ++
    "</spectrum></spectrumList></run></mzML>";

fn run(dir: std.Io.Dir, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
}

test "[cli] - [check-mzml]: counts malformed precursor fields and checks the rest of the file" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "input.mzML", .data = MALFORMED_FIELDS });
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, options.executable, std.testing.allocator);
    defer std.testing.allocator.free(executable);
    const result = try run(dir.dir, &.{ executable, "input.mzML" });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqualStrings("input.mzML: records=1 arrays=0 values=0 lookups=1 embedded_index=none\n" ++
        "metadata: scans=0 precursors=1 selected_ions=1 products=0 quantities=2 unresolved_units=2" ++
        " disallowed_units=0 invalid_fields=2\n", result.stdout);
}

test "[cli] - [check-mzml]: stops at a file it cannot read, names it, and rejects a call without files" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "input.mzML", .data = MALFORMED_FIELDS });
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, options.executable, std.testing.allocator);
    defer std.testing.allocator.free(executable);
    const result = try run(dir.dir, &.{ executable, "missing.mzML", "input.mzML" });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("missing.mzML: FileNotFound\n", result.stderr);
    const usage = try run(dir.dir, &.{executable});
    defer std.testing.allocator.free(usage.stdout);
    defer std.testing.allocator.free(usage.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, usage.term);
    try std.testing.expectEqualStrings("usage: zig build check-mzml -- FILE.mzML [FILE.mzML ...]\n", usage.stderr);
}

// Two spectra; the second declares both polarities.
const CONFLICTING_POLARITY =
    HEAD ++ "<spectrumList count='2' defaultDataProcessingRef='dp'>" ++
    "<spectrum id='scan=1' index='0' defaultArrayLength='0'/>" ++
    "<spectrum id='scan=2' index='1' defaultArrayLength='0'>" ++
    "<cvParam cvRef='MS' accession='MS:1000130' name='positive scan'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000129' name='negative scan'/>" ++
    "</spectrum></spectrumList></run></mzML>";

test "[cli] - [check-mzml]: names the record a metadata failure stops at" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "conflict.mzML", .data = CONFLICTING_POLARITY });
    const result = try runChecker(dir.dir, "conflict.mzML");
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("record: spectrum 1 'scan=2'\nconflict.mzML: ConflictingParameter\n", result.stderr);
}

const NO_METADATA = "metadata: scans=0 precursors=0 selected_ions=0 products=0 quantities=0 unresolved_units=0" ++
    " disallowed_units=0 invalid_fields=0\n";

// Writes the writer fixture, indexed or plain, into dir as name, changed by edit when given.
fn writeFixture(dir: std.Io.Dir, source: []const u8, name: []const u8, edit: ?[2][]const u8, keep: ?usize) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, source, std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    var data = bytes;
    var edited: ?[]u8 = null;
    defer if (edited) |owned| std.testing.allocator.free(owned);
    if (edit) |pair| {
        edited = try std.mem.replaceOwned(u8, std.testing.allocator, bytes, pair[0], pair[1]);
        data = edited.?;
    }
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data[0..(keep orelse data.len)] });
}

fn runChecker(dir: std.Io.Dir, name: []const u8) !std.process.RunResult {
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, options.executable, std.testing.allocator);
    defer std.testing.allocator.free(executable);
    return run(dir, &.{ executable, name });
}

test "[cli] - [check-mzml]: decodes every array and checks an embedded index against the rebuilt one" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try writeFixture(dir.dir, "tests/mzml/data/writer_indexed.mzML", "indexed.mzML", null, null);
    try writeFixture(dir.dir, "tests/mzml/data/writer_plain.mzML", "plain.mzML", null, null);
    // Eight spectra and eight chromatograms, each with two arrays of three values, in every
    // encoding the writer has; lookups at the first, middle, and last record.
    for ([_][2][]const u8{ .{ "indexed.mzML", "matches" }, .{ "plain.mzML", "none" } }) |case| {
        const result = try runChecker(dir.dir, case[0]);
        defer std.testing.allocator.free(result.stdout);
        defer std.testing.allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try std.testing.expectEqualStrings("", result.stderr);
        const expected = try std.fmt.allocPrint(std.testing.allocator, "{s}: records=16 arrays=32 values=96 lookups=3 embedded_index={s}\n" ++ NO_METADATA, .{ case[0], case[1] });
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, result.stdout);
    }
}

test "[cli] - [check-mzml]: reports an embedded index the library refuses and checks the records anyway" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    // A file changed after it was indexed: the stored indexListOffset no longer points at the
    // index, so readers refuse the stored index and rebuild it from the records.
    try writeFixture(dir.dir, "tests/mzml/data/writer_indexed.mzML", "stale.mzML", .{ "<indexListOffset>14077<", "<indexListOffset>14000<" }, null);
    const result = try runChecker(dir.dir, "stale.mzML");
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expect(std.mem.startsWith(u8, result.stderr, "embedded index refused: [ZMZ"));
    try std.testing.expectEqualStrings("stale.mzML: records=16 arrays=32 values=96 lookups=3 embedded_index=refused\n" ++ NO_METADATA, result.stdout);
}

test "[cli] - [check-mzml]: stops at an embedded index that disagrees with the records, and at a cut file" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    // The same length, so every stored offset stays right and only the stored ID differs.
    try writeFixture(dir.dir, "tests/mzml/data/writer_indexed.mzML", "mismatch.mzML", .{ "idRef=\"scan=pic\"", "idRef=\"scan=pIc\"" }, null);
    const mismatch = try runChecker(dir.dir, "mismatch.mzML");
    defer std.testing.allocator.free(mismatch.stdout);
    defer std.testing.allocator.free(mismatch.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, mismatch.term);
    try std.testing.expectEqualStrings("", mismatch.stdout);
    try std.testing.expectEqualStrings("entry 3: embedded spectrum 3 'scan=pIc' at 3575, rebuilt spectrum 3 'scan=pic' at 3575\n" ++
        "mismatch.mzML: EmbeddedIndexMismatch\n", mismatch.stderr);

    try writeFixture(dir.dir, "tests/mzml/data/writer_indexed.mzML", "cut.mzML", null, 7000);
    const cut = try runChecker(dir.dir, "cut.mzML");
    defer std.testing.allocator.free(cut.stdout);
    defer std.testing.allocator.free(cut.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, cut.term);
    try std.testing.expectEqualStrings("", cut.stdout);
    try std.testing.expect(std.mem.endsWith(u8, cut.stderr, "xml_rule=unexpected_end\ncut.mzML: InvalidXml\n"));
}
