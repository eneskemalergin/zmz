# Cheat sheet

A program to copy, then the library by task, by lifetime, and by error. Every block compiles with Zig 0.16.0. The short ones are parts of a program and use the names that the first one defines.

## A program to start from

It sums the intensities of each spectrum. Change the loop, and keep the rest:

<!-- file: starter.zig -->
```zig
const std = @import("std");
const zmz = @import("zmz");
const mzml = zmz.mzml;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    const file = try std.Io.Dir.cwd().openFile(io, args[1], .{});
    defer file.close(io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(io, &in_buffer); // zmz takes &input.interface
    var out_buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const stdout = &output.interface;

    var reader = try mzml.StreamReader.init(allocator, &input.interface, .{});
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{f}\n", .{report});
    const header = try reader.readHeader();
    var arrays = mzml.DecodedArrays.init(allocator, .{});
    defer arrays.deinit();

    while (try reader.nextDecodedRecord(&arrays)) |record| {
        if (record.node.kind != .spectrum) continue;
        const intensity = find(&arrays, .intensity) orelse continue;
        var total: f64 = 0;
        for (0..length(intensity)) |i| total += number(intensity, i);
        const level = try record.msLevel(header.groups);
        try stdout.print("{s}: MS{?d}, total {d}\n", .{ record.id, level, total });
    }
    try stdout.flush(); // nothing is printed without it
}

/// The values of the first array with this role, or null.
fn find(arrays: *const mzml.DecodedArrays, role: mzml.model.ArrayRole) ?mzml.DecodedArrays.Values {
    for (0..arrays.len()) |i| {
        const array = arrays.get(i).?;
        if (array.role == role) return array.values;
    }
    return null;
}

fn length(values: mzml.DecodedArrays.Values) usize {
    return switch (values) {
        inline else => |v| v.len,
    };
}

/// One value as f64, whichever of the four types the file stores.
fn number(values: mzml.DecodedArrays.Values, i: usize) f64 {
    return switch (values) {
        .float32 => |v| v[i],
        .float64 => |v| v[i],
        inline .int32, .int64 => |v| @floatFromInt(v[i]),
    };
}
```

```console
$ starter tiny.pwiz.1.1.mzML
scan=19: MS1, total 120
scan=20: MS2, total 110
scan=21: MS1, total 0
sample=1 period=1 cycle=22 experiment=1: MS1, total 120
```

[Getting started](Getting-started) has the `build.zig` that goes with it.

## Which type does the job

| Job                    | Type                     | Main call               |
| ---------------------- | ------------------------ | ----------------------- |
| every record's numbers | `mzml.StreamReader`      | `nextDecodedRecord`     |
| metadata only          | `mzml.StreamReader`      | `nextRecord`            |
| copy or change a file  | `mzml.Writer`            | `writeItem`             |
| one record             | `mzml.IndexedReader`     | `byIdDecoded`           |
| a new file             | `mzml.Writer`            | `writeRecordWithArrays` |
| what goes into it      | `mzml.Builder`           | `record`                |
| keep a record          | `mzml.owned.Record`      | `init`                  |
| the raw XML            | `mzml.Events`            | `next`                  |
| terms and units        | `cv.Resolver`            | `resolve`               |
| read MGF               | `mgf.Reader`             | `next`                  |
| write MGF              | `mgf.Writer`             | `peaks`                 |
| imaging pairs          | `imzml.IndexedReader`    | `find`                  |
| a `.gz` file           | `zlib.gzip.Decompressor` | `startReader`           |
| one codec alone        | `mzml.arrays`            | `decodeWire`            |

`zmz.cv`, `zmz.arrays`, and the codecs are also reachable as `mzml.cv`, `mzml.arrays`, and so on; both names are the same module.

## Read metadata

A helper that reads a value takes `header.groups`, returns null for what the file does not say, and fails on what it says twice or wrongly. One that lists nodes, such as `scans()` or `precursors()`, takes nothing and returns an empty slice when there are none.

```zig
const level = try record.msLevel(header.groups); // ?i32
const polarity = try record.polarity(header.groups); // ?enum { positive, negative }
const kind = try record.representation(header.groups); // ?enum { centroid, profile }

for (record.scans()) |scan| {
    const time = try scan.scanStartTime(header.groups) orelse continue;
    std.debug.print("{d} {s}\n", .{ time.value, time.parameter.unit.name orelse "(no unit)" });
}
for (record.precursors()) |precursor| {
    if (precursor.child(.isolation_window)) |window| {
        // target, lower_offset, and upper_offset, each optional
        const w = try window.isolationWindowValues(header.groups);
        if (w.target) |target| std.debug.print("target {d}\n", .{target.value});
    }
    for (try precursor.selectedIons()) |ion| {
        const values = try ion.selectedIonValues(header.groups); // mz, charge, intensity
        if (values.mz) |mz| std.debug.print("m/z {d}, charge {?d}\n", .{ mz.value, values.charge });
    }
}
// Any other term, by its accession: total ion current, of the spectrum itself.
const tic = try record.node.number(header.groups, .{ .raw = "MS:1000285" });
if (tic) |value| std.debug.print("{d}\n", .{value.value});
```

## Look one record up

```zig
const source: mzml.IndexedReader.Source = .{ .file = .{ .handle = file, .io = io } };
var index = try mzml.IndexedReader.build(allocator, source, .{});
defer index.deinit();
if (try index.byIdDecoded(allocator, "scan=20", &arrays)) |found| {
    var record = found; // an owned.Record: yours until its deinit
    defer record.deinit();
    std.debug.print("{s}: {d} arrays\n", .{ record.value.id, arrays.len() });
}
```

`.{}` opens the index the file carries and fails with `MissingIndex` when there is none. `.{ .policy = .rebuild }` reads the whole file once and makes one.

## Keep only what you want

```zig
// No numbers at all: read with nextRecord, which passes over the text of the arrays.
var reader = try mzml.StreamReader.init(allocator, &input.interface, .{ .payload = .skip });
```

```zig
// Decode the arrays of MS1 spectra only. The other records still come back, with arrays.len() == 0.
const Reader = mzml.StreamReader;
const ms1_only: Reader.Options = .{ // the last argument of Reader.init
    .array_selector = .{ .select_record = onlyMs1, .select = every },
};

fn onlyMs1(_: ?*anyopaque, view: Reader.Selection) mzml.model.MetadataError!Reader.Payload {
    if (view.node.kind != .spectrum) return .skip;
    const level = try view.node.integer(i32, view.groups, mzml.model.Terms.MS_LEVEL);
    return if (level == 1) .retain else .skip;
}

fn every(_: ?*anyopaque, _: Reader.Selection) mzml.model.MetadataError!Reader.Payload {
    return .retain;
}
```

## Copy, filter, write

```zig
// Copy everything, the XML between records included, into an indexed file. `output` is the file
// writer of a new, empty file. For plain mzML pass null in place of the last .{}.
var writer = try mzml.Writer.initFile(allocator, &output, .{});
defer writer.deinit();
try writer.writeHeader((try reader.readHeader()).*);
while (try reader.nextItem()) |item| try writer.writeItem(item);
try writer.finish();
try output.interface.flush(); // finish does not flush your writer
```

[Rewriting files](Rewriting-files) adds a filter to this loop, and [Writing](Writing) builds a file from numbers.

## How long is it valid

| Value              | Valid until           | To keep it          |
| ------------------ | --------------------- | ------------------- |
| a reader's header  | the reader's `deinit` | `owned.Header.init` |
| a record           | the next read         | `owned.Record.init` |
| an item            | the next read         | `owned.Item.init`   |
| `arrays.get(i)`    | the next decode       | `allocator.dupe`    |
| an XML event       | the next event        | `allocator.dupe`    |
| a looked-up record | its own `deinit`      | yours already       |
| `entryAt(i).?.id`  | the next `entryAt`    | `allocator.dupe`    |
| a `Builder` result | `reset` or `deinit`   | write it first      |
| an MGF block       | the next block        | `allocator.dupe`    |
| a `Diagnostic`     | always                | a plain value       |

A read that fails, and one that returns null, count as the next read too.

## When something fails

- **`diagnostic()`** of the reader, writer, or index that failed says what broke and where, down to the byte and, past the header, the record: print it with `{f}`.
- **`FailedState`** means an earlier call failed. A reader or writer stops at its first failure. Index lookups and the decode calls of `DecodedArrays` stand alone: one may fail and the next succeed.
- **`OutOfMemory`** is the only limit on size, and your allocator sets it. [Limits and safety](Limits-and-safety#a-ceiling-for-files-from-strangers) shows how.
- **Every error name**, with its cause and what to do, is in the [Error index](Error-index).

## Easy to get wrong

- **The interface pointer.** A file reader is not a `std.Io.Reader`: pass `&input.interface`, and keep `input` where it is, since zmz holds the pointer.
- **Copies.** Never copy a `StreamReader`, `Writer`, `DecodedArrays`, `Builder`, or `IndexedReader` after its first use. Pass a pointer.
- **Stale slices.** `record.id` points into the reader. Storing it in a list without `allocator.dupe` stores a dangling slice.
- **Two kinds of nothing.** `nextDecodedRecord` returning null is the end of the file. `arrays.len() == 0` is a record without decoded arrays.
- **Number types.** m/z is often `f64` and intensity `f32`, and nothing requires either. Handle all four.
- **Units.** A scan time may be in minutes or seconds, even within one file. Read `time.parameter.unit`.
- **Copy loops.** `nextRecord` skips the XML between records. Copy with `nextItem`.
- **Counts.** `Writer.init` and `initIndexed` need each list's exact record count when it opens. Only `initFile` accepts `null`.
- **Flushing.** `writer.finish()` ends the document in your buffer. Flush your own writer after it.
- **Threads.** One reader or index serves one thread at a time. Open one for each thread.
