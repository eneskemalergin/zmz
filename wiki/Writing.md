# Writing

`Writer` puts an mzML file together from front to back, one call per part, and keeps nothing of it in memory but the list of offsets for the index. `Builder` makes the parts when they do not come from a file you have read. To change an existing file, [Rewriting files](Rewriting-files) is shorter.

## The order of calls

```mermaid
stateDiagram-v2
    direction LR
    [*] --> run: writeHeader
    run --> list: beginList
    list --> list: writeRecordWithArrays
    list --> run: endList
    run --> done: finish
    done --> [*]: flush your sink
```

<p align="center"><sub><b>Figure 1.</b> A document's life in the writer. There is one spectrum list at most and one chromatogram list, spectra first, and either may be left out.</sub></p>

A call out of order returns `InvalidState`, and lists in the wrong order `InvalidStructure`. Either stops the writer, as any failure does. `finish` closes the document, and does not flush your sink: do that yourself, then close it. A writer dropped before `finish` leaves a file that is not mzML.

## A whole file

This program writes a run of two spectra, a survey and one fragment spectrum of it, with an index:

<!-- file: write-run.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const cv = mzml.cv;
const Node = mzml.model.Node;

const Spectrum = struct {
    id: []const u8,
    level: []const u8,
    minutes: f64,
    mz: []const f64,
    intensity: []const f32,
    precursor: ?struct { parent: []const u8, mz: f64, charge: []const u8 } = null,
};
const run = [_]Spectrum{ .{
    .id = "scan=1",
    .level = "1",
    .minutes = 0.5,
    .mz = &.{ 445.12, 810.41, 810.92 },
    .intensity = &.{ 1200, 98000, 87700 },
}, .{
    .id = "scan=2",
    .level = "2",
    .minutes = 0.52,
    .mz = &.{ 680.14, 736.64 },
    .intensity = &.{ 9100, 16100 },
    .precursor = .{ .parent = "scan=1", .mz = 810.41, .charge = "2" },
} };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().createFile(init.io, args[1], .{
        .exclusive = true, // never write over a file
        .read = true, // finish reads it back for the checksum
    });
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var output = file.writer(init.io, &buffer);

    var writer = try mzml.Writer.initFile(init.gpa, &output, .{}, .{});
    defer writer.deinit();
    errdefer if (writer.diagnostic()) |report| std.debug.print("{f}\n", .{report});
    var builder = mzml.Builder.init(init.gpa, .{});
    defer builder.deinit();
    var encoder = mzml.arrays.Encoder.init(init.gpa, .fast);
    defer encoder.deinit();

    try writer.writeHeader(try makeHeader(&builder));
    try writer.beginList(.spectrum_list, run.len, "conversion");
    for (run, 0..) |spectrum, index| {
        // What the last record borrowed has been written, so its storage can go.
        builder.reset();
        encoder.reset();
        try writeSpectrum(&writer, &builder, &encoder, index, spectrum);
    }
    try writer.endList();
    try writer.finish();
    try output.interface.flush();
}

fn writeSpectrum(
    writer: *mzml.Writer,
    builder: *mzml.Builder,
    encoder: *mzml.arrays.Encoder,
    index: usize,
    s: Spectrum,
) !void {
    const mz = try builder.prepareArray(f64, s.mz, .{
        .cv_ref = "MS",
        .role = term("MS:1000514", "m/z array", null, mz_unit),
        .encoding = .{ .pipeline = .zlib },
    }, encoder);
    const intensity = try builder.prepareArray(f32, s.intensity, .{
        .cv_ref = "MS",
        .role = term("MS:1000515", "intensity array", null, counts),
        .encoding = .{ .pipeline = .zlib },
    }, encoder);

    const start = term("MS:1000016", "scan start time", null, minute);
    const scan: Node = .{ .kind = .scan, .params = &.{
        .{ .cv = try builder.number(start, s.minutes) },
    } };
    var scans = try builder.list(.scan_list, &.{scan});
    scans.params = &.{flag("MS:1000795", "no combination")};
    var children: [2]Node = .{ scans, undefined };
    if (s.precursor) |p| {
        const ion_mz = term("MS:1000744", "selected ion m/z", null, mz_unit);
        const ion: Node = .{ .kind = .selected_ion, .params = &.{
            .{ .cv = try builder.number(ion_mz, p.mz) },
            .{ .cv = term("MS:1000041", "charge state", p.charge, .{}) },
        } };
        children[1] = try builder.list(.precursor_list, &.{.{
            .kind = .precursor,
            .attributes = &.{.{ .name = "spectrumRef", .value = p.parent }},
            .children = &.{
                try builder.list(.selected_ion_list, &.{ion}),
                .{ .kind = .activation, .params = &.{
                    flag("MS:1000133", "collision-induced dissociation"),
                } },
            },
        }});
    }
    const kind = if (s.precursor == null)
        flag("MS:1000579", "MS1 spectrum")
    else
        flag("MS:1000580", "MSn spectrum");
    const record = try builder.record(.spectrum, s.id, index, s.mz.len, &.{
        kind,
        .{ .cv = term("MS:1000511", "ms level", s.level, .{}) },
        flag("MS:1000127", "centroid spectrum"),
    }, children[0..if (s.precursor == null) 1 else 2], &.{ mz.array, intensity.array });
    try writer.writeRecordWithArrays(record.node, &.{ mz.payload, intensity.payload });
}

/// The least that the standard asks a header to say. Say what you know instead.
fn makeHeader(builder: *mzml.Builder) !mzml.model.Header {
    return builder.header(.{
        .document = .{
            .kind = .mzml,
            .attributes = &.{.{ .name = "version", .value = "1.1.0" }},
            .children = &.{
                try builder.list(.cv_list, &.{
                    try builder.cvDeclaration(.{
                        .id = "MS",
                        .full_name = "Proteomics Standards Initiative Mass Spectrometry Ontology",
                        .uri = "http://purl.obolibrary.org/obo/ms/psi-ms.obo",
                    }),
                    try builder.cvDeclaration(.{
                        .id = "UO",
                        .full_name = "Unit Ontology",
                        .uri = "http://purl.obolibrary.org/obo/uo.obo",
                    }),
                }),
                .{ .kind = .file_description, .children = &.{.{
                    .kind = .file_content,
                    .params = &.{
                        flag("MS:1000579", "MS1 spectrum"),
                        flag("MS:1000580", "MSn spectrum"),
                    },
                }} },
                try builder.list(.software_list, &.{.{
                    .kind = .software,
                    .attributes = &.{
                        .{ .name = "id", .value = "my-tool" },
                        .{ .name = "version", .value = "1.0" },
                    },
                    .params = &.{.{ .cv = term(
                        "MS:1000799",
                        "custom unreleased software tool",
                        "my-tool",
                        .{},
                    ) }},
                }}),
                try builder.list(.instrument_configuration_list, &.{.{
                    .kind = .instrument_configuration,
                    .attributes = &.{.{ .name = "id", .value = "instrument" }},
                    .params = &.{flag("MS:1000031", "instrument model")},
                }}),
                try builder.list(.data_processing_list, &.{.{
                    .kind = .data_processing,
                    .attributes = &.{.{ .name = "id", .value = "conversion" }},
                    .children = &.{.{
                        .kind = .processing_method,
                        .attributes = &.{
                            .{ .name = "order", .value = "0" },
                            .{ .name = "softwareRef", .value = "my-tool" },
                        },
                        .params = &.{flag("MS:1000544", "Conversion to mzML")},
                    }},
                }}),
            },
        },
        .run = .{ .kind = .run, .attributes = &.{
            .{ .name = "id", .value = "run1" },
            .{ .name = "defaultInstrumentConfigurationRef", .value = "instrument" },
        } },
    });
}

const minute = unit("UO", "UO:0000031", "minute");
const mz_unit = unit("MS", "MS:1000040", "m/z");
const counts = unit("MS", "MS:1000131", "number of detector counts");

fn unit(cv_ref: []const u8, accession: []const u8, name: []const u8) cv.Unit {
    return .{ .cv_ref = cv_ref, .accession = .{ .raw = accession }, .name = name };
}

fn term(accession: []const u8, name: []const u8, value: ?[]const u8, u: cv.Unit) cv.Param {
    return .{
        .cv_ref = "MS",
        .accession = .{ .raw = accession },
        .name = name,
        .value = value,
        .unit = u,
    };
}

/// A term that says something by being there, with no value.
fn flag(accession: []const u8, name: []const u8) cv.Entry {
    return .{ .cv = term(accession, name, null, .{}) };
}
```

Read it back with the programs of the earlier pages:

```console
$ write-run run.mzML
$ describe run.mzML
scan=1
  MS1, null, centroid
  at 0.5 minute
scan=2
  MS2, null, centroid
  at 0.52 minute
  selected m/z 810.41, charge 2
$ lookup run.mzML
spectrum 0: bytes 1385 to 2699  scan=1
spectrum 1: bytes 2699 to 4507  scan=2
```

Yes, it is long. mzML requires a vocabulary declaration, a file description, software, an instrument configuration, and a processing record, each with a term that says what it is, and zmz will not invent any of them for you. The file above passes the standard's schema and the semantic rules OpenMS checks. In a real program this metadata comes from your acquisition, or from a file you are processing, and `builder.header(source)` copies it.

## What only you can get right

zmz writes well-formed XML with an index that is right. It refuses an element where mzML has no place for it, and what would keep it from reading the file again, such as a record without an `id`. The rest of the standard it does not check. Four rules are easy to break without noticing, because zmz writes such a file and reads it back:

- **A spectrum's ID is made of `name=value` pairs,** such as `scan=7`, `index=0`, or `controllerType=0 controllerNumber=1 scan=7`, and no two spectra share one. (A chromatogram's may be any text, such as `tic`.) The title of an MGF block is not an ID. Number such spectra `index=0`, `index=1`, and so on, and keep the title as a parameter: `MS:1000796`, "spectrum title".
- **Every reference leads somewhere in the same file:** the `spectrumRef` of a precursor, the `softwareRef` of a processing step, the processing named by a list. A precursor whose spectrum is not in the file simply has no `spectrumRef`.
- **Every array has a unit.** m/z is in `MS:1000040`, a time in `UO:0000031` or `UO:0000010`, and an intensity nearly always in `MS:1000131`, "number of detector counts", also when your source does not say. The intensity of a selected ion, `MS:1000042`, takes the same unit.
- **What you do not know, say in general terms.** Where the standard wants a term, its parent will do: `MS:1000044`, "dissociation method", for a fragmentation nobody recorded, or `MS:1000031`, "instrument model", as above.

## Arrays in detail

- **`prepareArray` encodes nothing.** It returns the array's metadata and a payload that borrows your values, and the writer encodes while it writes. So the values and the encoder stay as they are until the record is written, and only then may the builder and the encoder be reset.
- **The role and its unit are yours to state.** zmz does not guess that an `f64` array is m/z.
- **`builder.record` checks lengths:** each default array (m/z, intensity, time) must have `defaultArrayLength` values.
- **Lengths of the text** (`encodedLength`) are computed from what is written, whatever the metadata says. A file gets the length of a compressed array after its text, in a field as wide as the longest text could need, so it may start with zeros.

## Three kinds of output

| Constructor   | Writes to              | List counts   | Index  |
| ------------- | ---------------------- | ------------- | ------ |
| `init`        | any `std.Io.Writer`    | must be exact | no     |
| `initIndexed` | any `std.Io.Writer`    | must be exact | yes    |
| `initFile`    | an empty file          | may be `null` | either |

mzML states how many records a list holds before the first of them. A pipe or a socket cannot take that back, so `init` and `initIndexed` need the number up front, and a wrong one is `CountMismatch`. A file can be patched: with `initFile` and a `null` count, the writer leaves room, and `endList` fills it in.

```text
while the list is open    <spectrumList count="00000000000000000000" ...>
after endList             <spectrumList count="00000000000000000002" ...>
```

`initFile` starts at offset zero of an empty file, and refuses one that already holds bytes (`InvalidOptions`), which would stay behind the new document's end. Its last argument is `.{}` for an indexed file and `null` for a plain one. It is also the frugal choice for compressed arrays, which it streams into the file; the other two must compress each array whole first, to learn its length.

For a compressed file, give `init` or `initIndexed` the writer of a [gzip compressor](Gzipped-files#write-one).

## Arrays you never hold whole

A chromatogram gathered over a whole run may not fit in memory, or not be known yet. `prepareStreamArray` takes the number of values and a callback, and the writer pulls them in pieces of any size while it writes:

```zig
const Ramp = struct {
    at: usize = 0,
    count: usize,
    piece: [256]f64 = undefined,

    /// The next piece, or null after the last. It is borrowed until the next call.
    fn next(context: ?*anyopaque) mzml.Writer.NextError!?mzml.arrays.Values {
        const self: *Ramp = @ptrCast(@alignCast(context.?));
        if (self.at == self.count) return null;
        const n = @min(self.piece.len, self.count - self.at);
        for (self.piece[0..n], self.at..) |*value, i| value.* = @floatFromInt(i);
        self.at += n;
        return .{ .float64 = self.piece[0..n] };
    }
};

fn prepareTimes(builder: *mzml.Builder, ramp: *Ramp) !mzml.Builder.PreparedArray {
    return builder.prepareStreamArray(f64, ramp.count, .{
        .cv_ref = "MS",
        .role = .{
            .cv_ref = "MS",
            .accession = mzml.model.Terms.TIME_ARRAY,
            .name = "time array",
            .unit = .{ .cv_ref = "UO", .accession = .{ .raw = "UO:0000031" }, .name = "minute" },
        },
        .encoding = .{ .pipeline = .none },
    }, null, ramp, Ramp.next);
}
```

Uncompressed arrays stream to any output, and zlib and Zstandard ones to a file (`initFile`). MS-Numpress and the byte shuffle need every value before the first byte, so they are `InvalidOptions` here. A callback that fails returns `error.SourceFailed`.

## What the writer guarantees

- **The same calls give the same bytes.**
- **Well-formed XML.** Text is escaped, names are checked, and structure that mzML does not allow is `InvalidStructure`.
- **Arrays that decode.** A payload must hold as many values as its array declares, otherwise `CountMismatch`, before the record's first byte. Only a stream is found out later, when its last piece comes and part of the record is written.
- **An index that is right.** It covers every record, and the checksum is computed over what was written.
- **No half-success.** The first failure stops the writer, later calls return `FailedState`, and `diagnostic()` keeps the report. What was written so far is not a document: delete it.

Whether your metadata follows the standard and makes sense is [mzValidate](https://github.com/eneskemalergin/mzValidate)'s job to say.
