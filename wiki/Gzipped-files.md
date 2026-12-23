# Gzipped files

Archives and converters like to hand out `.mzML.gz` and `.mgf.gz`. zmz reads and writes both through `zlib.gzip`, a decompressor and a compressor that stand between the file and any reader or writer of the library.

```mermaid
flowchart LR
    f[(run.mzML.gz)]:::file ==> d["gzip.Decompressor<br/>startReader"] ==> r["StreamReader, Events,<br/>mgf.Reader, imzml.Reader"]
    r -. "option gzip = &gz:<br/>name the damage,<br/>check to the end" .-> d
    f -- "no way in" --> x(["IndexedReader:<br/>UnsupportedSource"]):::fail
    classDef file stroke:#2f81f7,stroke-width:2px
    classDef fail fill:#a40e26,stroke:#ff8182,color:#ffffff
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> A reader sees plain bytes and works as always. The dotted line is worth its one option: with it, the reader's own report says that the gzip file is damaged, and where.</sub></p>

## Read one

This program reads both kinds of file, and prints the IDs of the records in it:

<!-- file: read-any.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const gzip = @import("zmz").zlib.gzip;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var gz = try gzip.Decompressor.init(init.gpa); // 175 KB, reused from file to file
    defer gz.deinit();
    const compressed = std.mem.eql(u8, input.interface.peek(2) catch "", "\x1f\x8b");
    const source = if (compressed) gz.startReader(&input.interface, .{}) else &input.interface;

    var reader = try mzml.StreamReader.init(init.gpa, source, .{ .payload = .skip, .gzip = &gz });
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| {
        std.debug.print("{f}\n", .{report});
        if (compressed) gz.finish() catch |err| std.debug.print("bad gzip file: {t}\n", .{err});
    };
    while (try reader.nextRecord()) |record| std.debug.print("{s}\n", .{record.id});
}
```

```console
$ gzip -k tiny.pwiz.1.1.mzML
$ read-any tiny.pwiz.1.1.mzML.gz
scan=19
scan=20
scan=21
sample=1 period=1 cycle=22 experiment=1
tic
sic
```

- zmz does not look for gzip on its own. A gzip file starts with the bytes `1f 8b`, which no mzML or MGF file does, so two bytes settle it. Without the decompressor the readers refuse such a file.
- `.gzip = &gz` may stay for plain files too. A reader takes notice of a decompressor only when its input comes from it.
- A file of several gzip members, as `cat a.gz b.gz` makes, reads as one document.
- Offsets in events and reports count the document's bytes, not the compressed file's.

## When it is damaged

Cut the file short, as a broken download is, or change one byte in it:

```console
$ head -c 2000 tiny.pwiz.1.1.mzML.gz > cut.mzML.gz
$ read-any cut.mzML.gz
[ZMZ0034] read_record: compressed input is damaged (TruncatedInput); stage=input; input_event=8533; element=scan; spectrum_ordinal=0
bad gzip file: TruncatedInput
error: ReadFailed
$ cp tiny.pwiz.1.1.mzML.gz changed.mzML.gz
$ printf '\377' | dd of=changed.mzML.gz bs=1 seek=3000 conv=notrunc status=none
$ read-any changed.mzML.gz
scan=19
scan=20
scan=21
sample=1 period=1 cycle=22 experiment=1
[ZMZ0011] read_record: XML cannot be processed (InvalidXml); stage=xml; input_event=22231; element=binaryDataArrayList; chromatogram_ordinal=0; xml_rule=invalid_name
bad gzip file: InvalidData
error: InvalidXml
```

- **The decompressor notices first,** as for the cut file: the read is `ReadFailed`, and the report names the cause in parentheses, here `TruncatedInput`. `gz.failure()` returns the same.
- **The document breaks first,** as for the changed one: the wrong byte still decompressed, into wrong XML, long before the checksum that would have caught it. The reader can only say that the XML is bad. `gz.finish()` reads the rest and says whether the gzip file itself is damaged, which tells a bad download from a bad producer.
- **Nothing breaks,** when the wrong byte lands in a number. Only the checksum catches that.

> [!IMPORTANT]
> A gzip file's checksum comes at its very end, after the last record. Until the reader has returned null, the values it gave you are not proven. With the `gzip` option, the end of the records also reads and checks what is left of the file. Without the option, or when you stop earlier, nothing does: call `gz.finish()` yourself. Once too often does no harm.

For files from strangers, bound what they may become: `gz.startReader(&input.interface, .{ .output_bytes = 1 << 33 })` stops at 8 GiB. Like all damage, that is a failed read (`ReadFailed`) whose cause, here `LimitExceeded`, is in the report and in `gz.failure()`. One byte of gzip can hold 1,032.

## Look records up

An index needs to jump inside the file, and nothing can jump inside gzip, so each `IndexedReader` refuses one. Decompress it first, into a file or, when it fits, into memory:

```zig
var gz = try mzml.zlib.gzip.Decompressor.init(allocator);
defer gz.deinit();
const plain = gz.startReader(&input.interface, .{});
const bytes = try plain.allocRemaining(allocator, .limited(1 << 30)); // at most 1 GiB
defer allocator.free(bytes);
var index = try mzml.IndexedReader.build(allocator, .{ .bytes = bytes }, .{});
defer index.deinit();
```

## Write one

The compressor's writer goes where the file's would. This program copies an mzML file into an indexed, compressed one:

<!-- file: compress.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir = std.Io.Dir.cwd();
    const in_file = try dir.openFile(init.io, args[1], .{});
    defer in_file.close(init.io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = in_file.reader(init.io, &in_buffer);
    const out_file = try dir.createFile(init.io, args[2], .{ .exclusive = true });
    defer out_file.close(init.io);
    var out_buffer: [64 * 1024]u8 = undefined;
    var output = out_file.writer(init.io, &out_buffer);

    var gz = try mzml.zlib.gzip.Compressor.init(init.gpa, .fast); // 430 KB
    defer gz.deinit();
    const sink = try gz.startWriter(&output.interface);

    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    var writer = try mzml.Writer.initIndexed(init.gpa, sink, .{}, .{});
    defer writer.deinit();
    try writer.writeHeader((try reader.readHeader()).*);
    while (try reader.nextItem()) |item| try writer.writeItem(item);
    try writer.finish(); // ends the document
    try gz.finishWriter(); // ends the gzip file, and flushes output
}
```

```console
$ compress tiny.pwiz.1.1.mzML small.mzML.gz
$ gzip -t small.mzML.gz && echo fine
fine
$ gzip -dc small.mzML.gz > back.mzML
$ mzml-indexed back.mzML scan=20
spectrum scan=20 arrays=2
  array=0 type=float64 count=10 first=0
  array=1 type=float64 count=10 first=20
```

- Use `init` or `initIndexed`, or `mgf.Writer`. `initFile` goes back to patch what it wrote, which a compressed file does not allow. An [imzML](imzML) document is written that way too, so it has no gzip form.
- The index and the checksum are the document's, so they are right again once the file is decompressed, as the last command shows.
- Both ends must be finished, in that order. Without `finishWriter` the file is cut short.

## What it costs

Decompression runs on the same core as the reading. A 79 MB mzML file, 25 MB as gzip, reads with every array in 0.31 s, and in 0.22 s plain. Copying it takes 0.28 s plain, and as gzip:

| Preset   | Time   | Size    |
| -------- | -----: | ------: |
| `.fast`  | 0.36 s | 26.7 MB |
| `.even`  | 0.62 s | 25.2 MB |
| `.dense` | 0.69 s | 25.0 MB |

The arrays in it are compressed already, so gzip gains mostly on the text around them, and `.fast` finds nearly all of that.
