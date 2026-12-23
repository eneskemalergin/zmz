# Reading

`StreamReader` goes through an mzML file once, from front to back, and holds one record at a time. Which of its calls you want depends on what you need from each record.

```mermaid
flowchart LR
    q{what do you need<br/>of each record?}
    q == its numbers ==> a[[nextDecodedRecord]]:::ok
    q -- metadata only --> b[["nextRecord,<br/>payload = .skip"]]:::ok
    q -- everything,<br/>to write it again --> c[["nextItem"]]:::ok
    q -- only one of them --> d[[IndexedReader]]:::other
    q -- the raw XML --> e[[Events]]:::other
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    classDef other stroke:#2f81f7,stroke-width:2px
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> Green calls belong to <code>StreamReader</code>. The other two are types of their own: <a href="Indexed-access">Indexed access</a> and <a href="XML-events">XML events</a>. Most programs want the thick line.</sub></p>

## The loop

```zig
var reader = try mzml.StreamReader.init(allocator, &input.interface, .{});
defer reader.deinit();
const header = try reader.readHeader();
std.debug.print("{d} parameter groups\n", .{header.groups.len});
while (try reader.nextRecord()) |record| {
    std.debug.print("{s}: {d} arrays\n", .{ record.id, record.binaryArrays().len });
}
```

- `readHeader` reads up to the first spectrum. Calling it again returns the same header, and skipping it is allowed: the first record call then reads it for you.
- Each record is returned as soon as its closing tag is read, before anything after it. Null means the document's end, and a broken file is an error, never an early null.
- The record from the previous call is invalid after the next one, even when that call fails or returns null.

The header holds `header.groups`, the parameters that records refer to; `header.cvDeclarations(allocator)`, for the [Vocabulary](Vocabulary); and `header.spectrum_list` and `header.chromatogram_list` with their counts.

> [!IMPORTANT]
> A declared count is what the file claims, and zmz reads the records that are there. `list.declared_count` keeps the claim, `list.observed_count` counts what has been read, and neither stops the reader.

## Numbers while reading

`nextDecodedRecord` decodes a record's arrays into a `DecodedArrays` that you make once and reuse for the whole file. This program lists every array it finds:

<!-- file: list-arrays.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();

    while (try reader.nextDecodedRecord(&arrays)) |record| {
        for (0..arrays.len()) |i| {
            const array = arrays.get(i).?;
            std.debug.print("{s}  {t}, {t}, {t}: ", .{
                record.id, array.role.?, array.encoding.primitive, array.encoding.pipeline,
            });
            switch (array.values) {
                inline else => |v| std.debug.print("{any}\n", .{v[0..@min(4, v.len)]}),
            }
        }
    }
}
```

```console
$ list-arrays tiny.pwiz.1.1.mzML
scan=19  mz, float64, none: { 0, 1, 2, 3 }
scan=19  intensity, float64, none: { 15, 14, 13, 12 }
scan=20  mz, float64, none: { 0, 2, 4, 6 }
scan=20  intensity, float64, none: { 20, 18, 16, 14 }
scan=21  mz, float64, none: {  }
scan=21  intensity, float64, none: {  }
sample=1 period=1 cycle=22 experiment=1  mz, float64, none: { 0, 1, 2, 3 }
sample=1 period=1 cycle=22 experiment=1  intensity, float64, none: { 15, 14, 13, 12 }
tic  time, float64, none: { 0, 1, 2, 3 }
tic  intensity, float64, none: { 15, 14, 13, 12 }
sic  time, float64, none: { 0, 1, 2, 3 }
sic  intensity, float64, none: { 10, 9, 8, 7 }
```

The sample file's numbers were made up by its authors. Each array carries:

- **`values`**: a union of typed slices, `.float32`, `.float64`, `.int32`, or `.int64`, in the type the file stores. MS-Numpress arrays decode to `.float64` by default.
- **`role`**: `.mz`, `.intensity`, `.time`, or `.other`, from the array's type term. (The type is optional, but after a reading call it is never null.) Find arrays by role, not by position: nothing requires m/z to come first.
- **`encoding`**: the declared type and [pipeline](Binary-arrays#the-pipeline).
- **`source_position`**: its index in `record.binaryArrays()`, where its other metadata lies.
- **`text`**: counts of its Base64 text, `text_bytes`, `significant_bytes`, and `decoded_bytes`.

The text of an array is decoded while it streams past, so a large one never sits in memory as text. Results appear only once the whole record has decoded: after a failure there are none, not some.

## Decode only what you need

An **array selector** decides before any number is decoded. One callback sees the record, the other each of its arrays:

```mermaid
flowchart LR
    r["the record so far:<br/>attributes, parameters,<br/>scans, precursors"] == "select_record<br/>says retain" ==> p["one array's<br/>parameters"]
    p == "select<br/>says retain" ==> yes(["decoded"]):::ok
    p -- "says skip" --> no(["its text is<br/>passed over"])
    r -- "says skip" --> none(["no array decoded,<br/>record still returned"])
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 2.</b> When each callback runs. <code>select_record</code> runs once for a record that has arrays, just before the first; <code>select</code> runs once for each array, just before its text. What the file writes later, neither can see.</sub></p>

This one decodes the m/z arrays of MS1 spectra and nothing else:

<!-- file: ms1-mz.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const Reader = mzml.StreamReader;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try Reader.init(init.gpa, &input.interface, .{
        .array_selector = .{ .select_record = onlyMs1, .select = onlyMz },
    });
    defer reader.deinit();
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();

    while (try reader.nextDecodedRecord(&arrays)) |record|
        std.debug.print("{s}: {d} of {d} arrays decoded\n", .{
            record.id, arrays.len(), record.binaryArrays().len,
        });
}

fn onlyMs1(_: ?*anyopaque, view: Reader.Selection) mzml.model.MetadataError!Reader.Payload {
    if (view.node.kind != .spectrum) return .skip;
    const level = try view.node.integer(i32, view.groups, mzml.model.Terms.MS_LEVEL);
    return if (level == 1) .retain else .skip;
}

fn onlyMz(_: ?*anyopaque, view: Reader.Selection) mzml.model.MetadataError!Reader.Payload {
    const role = try view.node.parameter(view.groups, mzml.model.Terms.MZ_ARRAY);
    return if (role != null) .retain else .skip;
}
```

```console
$ ms1-mz tiny.pwiz.1.1.mzML
scan=19: 1 of 2 arrays decoded
scan=20: 0 of 2 arrays decoded
scan=21: 1 of 2 arrays decoded
sample=1 period=1 cycle=22 experiment=1: 1 of 2 arrays decoded
tic: 0 of 2 arrays decoded
sic: 0 of 2 arrays decoded
```

- `user_data`, the first argument, passes your own state to both callbacks.
- An error a callback returns stops the reader, like any other failure.

The scans and precursors of a spectrum come before its arrays, so `select_record` can look at them. This one picks the spectra whose isolation window holds one m/z, which is what a program for DIA data wants to know:

```zig
/// `user_data` points to the m/z, an f64 that outlives the reader.
fn windowHolds(
    user_data: ?*anyopaque,
    view: mzml.StreamReader.Selection,
) mzml.model.MetadataError!mzml.StreamReader.Payload {
    const mz: *const f64 = @ptrCast(@alignCast(user_data.?));
    // A callback gets a node. Put into a Record, it has the usual helpers.
    const spectrum: mzml.model.Record = .{
        .node = view.node,
        .id = "",
        .index = null,
        .default_array_length = null,
    };
    for (spectrum.precursors()) |precursor| {
        const node = precursor.child(.isolation_window) orelse continue;
        const window = try node.isolationWindowValues(view.groups);
        const target = window.target orelse continue;
        const below = window.lower_offset orelse continue; // without offsets, no width
        const above = window.upper_offset orelse continue;
        const low = target.value - below.value;
        const high = target.value + above.value;
        if (mz.* >= low and mz.* <= high) return .retain;
    }
    return .skip;
}
```

> [!WARNING]
> A parameter written after the array list, or after an array's `binary` element, comes too late for a callback. When the choice needs a record's complete metadata, read with `nextRecord`, which keeps the Base64 text, and decode afterwards: `try arrays.decodeRecord(record, header.groups)`.

## Metadata without numbers

```zig
var reader = try mzml.StreamReader.init(allocator, &input.interface, .{ .payload = .skip });
```

With `.skip`, `nextRecord` passes over each array's text and keeps nothing of it. With the default, `.retain`, it keeps the Base64 text in the record, to be decoded later or written back unchanged. `payload` is about `nextRecord` and `nextItem` only. `nextDecodedRecord` and `nextDecodedItem` ignore it: they decode, and never keep text.

## What the reader accepts

- **Encodings:** UTF-8, UTF-16 in either byte order, and ISO-8859-1 or US-ASCII when the XML declaration names them. Text comes back as UTF-8, and offsets count the file's own bytes.
- **Versions:** mzML 1.1 and the original 1.0, each read as written ([Versions and compatibility](Versions-and-compatibility)).
- **Unfamiliar content:** elements and attributes zmz does not model are kept as XML, so a copy keeps them.
- **Compressed files:** a `.mzML.gz` through its decompressor ([Gzipped files](Gzipped-files)).
- **Refused:** a `DOCTYPE`, and with it any external entity. Nothing outside the file is ever fetched.

The input needs a buffer. 64 KiB is a good size, and a reader without one is `InvalidOptions`.
