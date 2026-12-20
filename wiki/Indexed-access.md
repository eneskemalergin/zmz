# Indexed access

Reading forward is great until you want spectrum `scan=48213` and nothing else. An indexed mzML file ends with a table of where every record starts, and `IndexedReader` uses it to read just those bytes.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/file-layout-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/file-layout-light.png">
    <img alt="The sample file as a strip of 25,072 bytes: the header, four spectra, two chromatograms, and the index at the end. The record scan=20 is marked, bytes 10,424 to 15,411." src="assets/file-layout-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> The sample file, to scale. Opening reads the header and the index at the end; a lookup then reads one box, however large the file around it is.</sub></p>

## List and look up

<!-- file: lookup.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);

    const source: mzml.IndexedReader.Source = .{ .file = .{ .handle = file, .io = init.io } };
    var report: ?mzml.Diagnostic = null;
    var index = mzml.IndexedReader.buildWithDiagnostic(init.gpa, source, .{}, &report) catch |err| {
        if (report) |found| std.debug.print("{f}\n", .{found});
        return err;
    };
    defer index.deinit();

    if (args.len == 2) {
        for (0..index.entryCount()) |i| {
            const entry = index.entryAt(i).?;
            std.debug.print("{t} {d}: bytes {d} to {d}  {s}\n", .{
                entry.kind, entry.ordinal, entry.start, entry.end, entry.id,
            });
        }
        return;
    }
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();
    var record = try index.byIdDecoded(init.gpa, args[2], &arrays) orelse {
        std.debug.print("no record has the ID {s}\n", .{args[2]});
        return;
    };
    defer record.deinit();
    std.debug.print("{s}: MS{?d}, {d} arrays\n", .{
        record.value.id, try record.value.msLevel(index.header().groups), arrays.len(),
    });
}
```

```console
$ lookup tiny.pwiz.1.1.mzML
spectrum 0: bytes 6883 to 10424  scan=19
spectrum 1: bytes 10424 to 15411  scan=20
spectrum 2: bytes 15411 to 16940  scan=21
spectrum 3: bytes 16940 to 20654  sample=1 period=1 cycle=22 experiment=1
chromatogram 0: bytes 20654 to 22253  tic
chromatogram 1: bytes 22253 to 24498  sic
$ lookup tiny.pwiz.1.1.mzML scan=20
scan=20: MS2, 2 arrays
$ lookup tiny.pwiz.1.1.mzML scan=99
no record has the ID scan=99
```

- **By ID:** `byId(allocator, id)` and `byIdDecoded(allocator, id, &arrays)` match the whole ID exactly.
- **By position:** `at(allocator, .spectrum, n)` and `atDecoded(...)` count from zero within the spectra, or within the chromatograms. That number is the record's **ordinal**.
- **The list:** `entryCount()` and `entryAt(i)` go through all entries, spectra first.

A lookup returns null when there is no such record, and otherwise an `owned.Record`. It is yours: it outlives later lookups, and needs its own `deinit`. An [array selector](Reading#decode-only-what-you-need) in `options.reader` applies to the decoding lookups as it does to forward reading.

> [!NOTE]
> The position is the place in the index, not the record's `index` attribute. They usually agree. In a file that numbers its spectra from 1, or leaves numbers out, they do not.

## Use the file's index, or make one

```mermaid
flowchart LR
    b["IndexedReader.build"] == "open_embedded<br/>(the default)" ==> e["reads the header<br/>and the file's index"]
    b -- "rebuild" --> r["reads the whole file<br/>once, keeps no arrays"]
    e ==> ok([ready]):::ok
    r --> ok
    e -- "no index, or<br/>a broken one" --> x(["MissingIndex,<br/>InvalidIndex,<br/>DuplicateId"]):::fail
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    classDef fail fill:#a40e26,stroke:#ff8182,color:#ffffff
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 2.</b> The two policies. There is no arrow from the red box to the rebuild: zmz never rescans a file on its own.</sub></p>

- **`.open_embedded`** costs what the number of records costs, not the size of the file. The pointer to the index must stand in the last 64 KiB of the file (`tail_bytes`); the index itself may be longer.
- **`.rebuild`** works for plain mzML and does not trust anything the file says about offsets: `.{ .policy = .rebuild }`.

> [!IMPORTANT]
> A missing or broken index is an error, never a silent rescan. Whether a 20-minute rebuild is acceptable is your call, not the library's.

A program that accepts it can say so:

```zig
/// The file's own index when it is good, otherwise one made from the records.
fn openIndex(allocator: std.mem.Allocator, source: mzml.IndexedReader.Source) !mzml.IndexedReader {
    const options: mzml.IndexedReader.Options = .{};
    return mzml.IndexedReader.build(allocator, source, options) catch |err| switch (err) {
        error.MissingIndex, error.InvalidIndex => rebuilt: {
            std.debug.print("{t}: reading the whole file for its index\n", .{err});
            break :rebuilt try mzml.IndexedReader.build(allocator, source, .{ .policy = .rebuild });
        },
        else => return err,
    };
}
```

For a file that you will open more than once, [write it a new index](Recipes#give-a-file-an-index) instead.

An index breaks easily. Change one word in the sample file's header, and every offset behind it is off by as many bytes:

```console
$ sed 's/William Pennington/W. Pennington/' tiny.pwiz.1.1.mzML > edited.mzML
$ lookup edited.mzML scan=20
[ZMZ0008] open_index: record index or index entry is invalid (InvalidIndex); stage=index; input_event=24498; xml_rule=unexpected_text
error: InvalidIndex
$ mzml-indexed edited.mzML scan=20 --rebuild
spectrum scan=20 arrays=2
  array=0 type=float64 count=10 first=0
  array=1 type=float64 count=10 first=20
```

The records are fine, and a rebuilt index finds them. `mzml-indexed` is one of the [example programs](https://github.com/eneskemalergin/zmz/blob/main/examples/README.md).

## What a lookup checks

An index is a promise about byte offsets, and files break promises.

- **When it opens** the file's index, zmz checks that it is well-formed, that offsets increase and lie inside the file, and that `indexListOffset` leads to it. Two records of one kind with the same ID are `DuplicateId`.
- **On every lookup,** the element at the offset must be the record the index names, with that kind and that ID. A stale offset is `InvalidIndex`, never the wrong spectrum. `InvalidXml` then means that the record itself is malformed.
- **The file must not change.** Its size, inode, and modification time are kept at opening and compared on each lookup: a changed file is `StaleSource`.
- **An ID shared** by a spectrum and a chromatogram is `AmbiguousId` for `byId`. Use `at` with the kind.

> [!WARNING]
> With `.open_embedded`, a lookup reads one record and nothing around it. A file built to deceive can leave records out of its index, or point it at an element of the right name and ID in the wrong place, such as inside a comment. zmz cannot see that without reading the file, so use `.rebuild` for files you do not trust.

The SHA-1 `fileChecksum` is not verified, since that means reading the whole file, which is what the index exists to avoid. [Recipes](Recipes#verify-the-checksum-of-an-indexed-file) shows how to do it.

## A source is a file or bytes

`.{ .file = .{ .handle = file, .io = io } }` reads an open regular file at the offsets it needs. `.{ .bytes = slice }` uses memory you already hold, such as a mapped file. Both are borrowed until `deinit`.

A gzip file is refused with `UnsupportedSource`, since no offset leads into it. [Gzipped files](Gzipped-files#look-records-up) shows the way around.

## Memory and threads

An index takes about 30 bytes a record when the IDs are fixed text around a number, such as `controllerType=0 controllerNumber=1 scan=48213`: the text is kept once, and the numbers in short form. Other IDs cost about their length more. An index of four million spectra holds about 120 MB. `options.records` (4,000,000) and `options.index_bytes` (256 MiB) bound it; opening an embedded index counts its XML too, about 80 bytes a record, so a file with more than about three million records needs a larger `index_bytes`.

An index keeps one lookup's parsing storage and reuses it, so it serves one thread at a time. For parallel lookups, open one per thread over the same file. Opening an embedded index again is cheap; a rebuilt one costs another pass.
