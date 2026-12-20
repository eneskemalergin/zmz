# Rewriting files

An mzML file has no room for a change in place: a record that grows moves everything behind it, and the index at the end names every position. So changing one thing means writing the whole file again, and the hard part is to lose nothing on the way. A reader and a writer in one loop do that, one item at a time.

```mermaid
flowchart LR
    read[["nextItem"]]:::other --> kind{item}
    kind == record ==> change["drop it, edit it,<br/>or encode it again"] ==> record["writeRecord"]:::ok
    kind -- list start --> begin["beginListWithAttributes"]:::ok
    kind -- "anything else" --> item["writeItem"]:::ok
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    classDef other stroke:#2f81f7,stroke-width:2px
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> The rewriting loop: blue is the reader, green the writer, and the plain box is your code. Whatever is not a record goes through as it came, unfamiliar XML included.</sub></p>

Use `nextItem` here and not `nextRecord`, which returns records only: the lists and the XML between records would be missing from the copy.

## Keep some of the spectra

This program copies a file and keeps only its MS2 spectra. Chromatograms, metadata, and everything zmz does not know go through unchanged:

<!-- file: keep-ms2.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const Node = mzml.model.Node;
const Attribute = mzml.model.Attribute;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir = std.Io.Dir.cwd();

    const source = try dir.openFile(init.io, args[1], .{});
    defer source.close(init.io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = source.reader(init.io, &in_buffer);
    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{s}: {f}\n", .{ args[1], report });
    const header = try reader.readHeader();

    const target = try dir.createFile(init.io, args[2], .{ .exclusive = true, .read = true });
    errdefer dir.deleteFile(init.io, args[2]) catch {}; // half a file is not a file
    defer target.close(init.io);
    var out_buffer: [64 * 1024]u8 = undefined;
    var output = target.writer(init.io, &out_buffer);
    var writer = try mzml.Writer.initFile(init.gpa, &output, .{}, .{});
    defer writer.deinit();
    errdefer if (writer.diagnostic()) |report| std.debug.print("{s}: {f}\n", .{ args[2], report });

    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    var kept: usize = 0;
    try writer.writeHeader(header.*);
    while (try reader.nextItem()) |item| switch (item) {
        // Nobody knows yet how many spectra will stay: null leaves room for the count.
        .list_start => |start| try writer.beginListWithAttributes(
            start.kind,
            if (start.kind == .spectrum_list) null else start.list.declared_count,
            start.list.attributes,
        ),
        .record => |record| {
            if (record.node.kind == .spectrum) {
                if (try record.msLevel(header.groups) != 2) continue;
                _ = scratch.reset(.retain_capacity);
                try writer.writeRecord(try renumber(scratch.allocator(), record.node, kept));
                kept += 1;
            } else try writer.writeRecord(record.node);
        },
        else => try writer.writeItem(item),
    };
    try writer.finish();
    try output.interface.flush();
    std.debug.print("{d} spectra kept\n", .{kept});
}

/// The spectrum under a new number, without references to the MS1 spectra that are gone.
fn renumber(arena: std.mem.Allocator, source: Node, index: usize) !Node {
    const children = try arena.dupe(Node, source.children);
    for (children) |*child| {
        if (child.kind != .precursor_list) continue;
        const precursors = try arena.dupe(Node, child.children);
        for (precursors) |*precursor| precursor.attributes =
            try change(arena, precursor.attributes, "spectrumRef", null);
        child.children = precursors;
    }
    const number = try std.fmt.allocPrint(arena, "{d}", .{index});
    var node = source;
    node.attributes = try change(arena, source.attributes, "index", number);
    node.children = children;
    return node;
}

/// A copy of the attributes with one of them changed, or left out when the value is null.
fn change(
    arena: std.mem.Allocator,
    source: []const Attribute,
    name: []const u8,
    value: ?[]const u8,
) ![]const Attribute {
    var result: std.ArrayList(Attribute) = try .initCapacity(arena, source.len);
    for (source) |attribute| {
        if (!std.mem.eql(u8, attribute.name, name)) {
            result.appendAssumeCapacity(attribute);
        } else if (value) |text| {
            result.appendAssumeCapacity(.{ .name = name, .value = text });
        }
    }
    return result.items;
}
```

```console
$ keep-ms2 tiny.pwiz.1.1.mzML ms2.mzML
1 spectra kept
$ describe ms2.mzML
scan=20
  MS2, positive, profile
  at 5.9905 minute
  isolated m/z 444.8 to 445.8
  selected m/z 445.34, charge 2
$ lookup ms2.mzML
spectrum 0: bytes 5804 to 10033  scan=20
chromatogram 0: bytes 10033 to 11409  tic
chromatogram 1: bytes 11409 to 13255  sic
```

Three things in it come back in every program of this kind:

- **The count.** Only `initFile` accepts a `null` count, and patches it when the list ends. With `init` or `initIndexed`, count the survivors in a first pass.
- **The numbers.** mzML numbers the records of a list from 0 without gaps, in the `index` attribute. The writer refuses a gap (`InvalidIndex`), so every survivor gets a new number. Its `id` stays, and that is the name other tools use.
- **The changed copy.** The slices of `record.node` belong to the reader and are constant. Copy the one you change, here the attributes, and leave the rest borrowed: it is valid until the next read, and by then the record is written.

> [!NOTE]
> A precursor names the spectrum it was picked from in `spectrumRef`, and the mzML schema wants every such name to lead to a spectrum of the same file. With the MS1 spectra gone it would lead nowhere, so the program leaves the attribute out. zmz itself does not follow references and would write it.

## Change the numbers, or how they are stored

To touch the values, read with `nextDecodedItem`, which decodes each record's arrays on the way, and hand every array back with `prepareArrayFrom`. That call keeps what the file says about the array and replaces only what the new encoding changes. This program stores every array of a file with zlib:

<!-- file: recompress.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const Node = mzml.model.Node;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir = std.Io.Dir.cwd();

    const source = try dir.openFile(init.io, args[1], .{});
    defer source.close(init.io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = source.reader(init.io, &in_buffer);
    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    const header = try reader.readHeader();

    const target = try dir.createFile(init.io, args[2], .{ .exclusive = true, .read = true });
    errdefer dir.deleteFile(init.io, args[2]) catch {};
    defer target.close(init.io);
    var out_buffer: [64 * 1024]u8 = undefined;
    var output = target.writer(init.io, &out_buffer);
    var writer = try mzml.Writer.initFile(init.gpa, &output, .{}, .{});
    defer writer.deinit();

    var decoded = mzml.DecodedArrays.init(init.gpa, .{});
    defer decoded.deinit();
    var builder = mzml.Builder.init(init.gpa, .{});
    defer builder.deinit();
    var encoder = mzml.arrays.Encoder.init(init.gpa, .fast);
    defer encoder.deinit();
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();

    try writer.writeHeader(header.*);
    while (try reader.nextDecodedItem(&decoded)) |item| switch (item) {
        .record => |record| {
            builder.reset();
            encoder.reset();
            _ = scratch.reset(.retain_capacity);
            const arena = scratch.allocator();
            const nodes = try arena.alloc(Node, decoded.len());
            const payloads = try arena.alloc(mzml.Writer.ArrayPayload, decoded.len());
            for (record.binaryArrays(), nodes, payloads, 0..) |old, *node, *payload, i| {
                const prepared = switch (decoded.get(i).?.values) {
                    // Change the values here, in a copy of your own, if they are to change.
                    inline else => |values| try builder.prepareArrayFrom(
                        std.meta.Elem(@TypeOf(values)),
                        values,
                        old,
                        header.groups,
                        .{ .pipeline = .zlib },
                        &encoder,
                    ),
                };
                node.* = prepared.array.node;
                payload.* = prepared.payload;
            }
            try writer.writeRecordWithArrays(try withArrays(arena, record.node, nodes), payloads);
        },
        else => try writer.writeItem(item),
    };
    try writer.finish();
    try output.interface.flush();
}

/// The record with other nodes for its arrays.
fn withArrays(arena: std.mem.Allocator, source: Node, arrays: []const Node) !Node {
    const children = try arena.dupe(Node, source.children);
    for (children) |*child| {
        if (child.kind == .binary_data_array_list) child.children = arrays;
    }
    var node = source;
    node.children = children;
    return node;
}
```

```console
$ recompress tiny.pwiz.1.1.mzML zlib.mzML
$ list-arrays zlib.mzML
scan=19  mz, float64, zlib: { 0, 1, 2, 3 }
scan=19  intensity, float64, zlib: { 15, 14, 13, 12 }
scan=20  mz, float64, zlib: { 0, 2, 4, 6 }
scan=20  intensity, float64, zlib: { 20, 18, 16, 14 }
scan=21  mz, float64, zlib: {  }
scan=21  intensity, float64, zlib: {  }
sample=1 period=1 cycle=22 experiment=1  mz, float64, zlib: { 0, 1, 2, 3 }
sample=1 period=1 cycle=22 experiment=1  intensity, float64, zlib: { 15, 14, 13, 12 }
tic  time, float64, zlib: { 0, 1, 2, 3 }
tic  intensity, float64, zlib: { 15, 14, 13, 12 }
sic  time, float64, zlib: { 0, 1, 2, 3 }
sic  intensity, float64, zlib: { 10, 9, 8, 7 }
```

- **Any [pipeline](Binary-arrays#the-pipeline) will do.** With zlib, the 5.10 MB of ProteoWizard's sample `small.pwiz.1.1.mzML` come out as 3.48 MB.
- **The declared type becomes that of the values you pass.** An `f32` array stays `f32`. An MS-Numpress array arrives as `f64`, rounded once when it was made, and goes on as `f64` without another rounding.
- **All records are re-encoded here,** chromatograms too. A record from `nextDecodedItem` has no Base64 text left, so `writeRecord` would refuse it (`PayloadNotRetained`). To leave some records as they are, read with `nextItem`, which keeps the text, and decode only the others, with `decoded.decodeRecord(record, header.groups)`.
- **A new length is yours to declare.** When you drop peaks, every array of the record gets shorter, and the record's `defaultArrayLength` must say so: change the attribute as `keep-ms2` changes `index`. Otherwise the writer stops with `CountMismatch`, before the record's first byte.
- **To replace one array and leave the others as they are,** read with `nextItem`, decode that array alone, and write with `writeRecordWithSelectedArrays`: `null` in its list keeps an array's text byte for byte. [Shift every m/z](Recipes#shift-every-mz-by-a-few-ppm) does that.

> [!NOTE]
> Some files declare an array's encoding in a shared parameter group. `prepareArrayFrom` then writes the group's parameters into the array itself. Only a reference that carries attributes or XML of its own cannot be dissolved like that and returns `GroupRewriteRequired`. `Builder.reencoding` handles those too, by adding groups for the new encodings to the header, and [rewrite.zig](https://github.com/eneskemalergin/zmz/blob/main/examples/rewrite.zig) shows it at work.

## Say what you did

An mzML file carries its own history: the software that touched it, and a list of processing steps. A program that filters or changes a file belongs in there, so that whoever opens it next can see why spectra are missing. Pass this function's result to `writeHeader` in place of `header.*`:

```zig
const Node = mzml.model.Node;
const Header = mzml.model.Header;

const software: Node = .{
    .kind = .software,
    .attributes = &.{
        .{ .name = "id", .value = "my-filter" },
        .{ .name = "version", .value = "1.0" },
    },
    .params = &.{.{ .cv = .{
        .cv_ref = "MS",
        .accession = .{ .raw = "MS:1000799" },
        .name = "custom unreleased software tool",
        .value = "my-filter",
    } }},
};

/// The header with one more software, and one more step in each processing history.
fn sign(builder: *mzml.Builder, arena: std.mem.Allocator, source: Header) !Header {
    const children = try arena.dupe(Node, source.document.children);
    for (children) |*child| switch (child.kind) {
        .software_list => {
            const all = try std.mem.concat(arena, Node, &.{ child.children, &.{software} });
            child.* = try builder.list(.software_list, all);
        },
        .data_processing_list => {
            const histories = try arena.dupe(Node, child.children);
            for (histories) |*history| {
                const steps = history.children;
                const last = try step(arena, steps.len);
                history.children = try std.mem.concat(arena, Node, &.{ steps, &.{last} });
            }
            child.children = histories;
        },
        else => {},
    };
    var header = source;
    header.document.children = children;
    return header;
}

fn step(arena: std.mem.Allocator, order: usize) !Node {
    return .{
        .kind = .processing_method,
        .attributes = try arena.dupe(mzml.model.Attribute, &.{
            .{ .name = "order", .value = try std.fmt.allocPrint(arena, "{d}", .{order}) },
            .{ .name = "softwareRef", .value = "my-filter" },
        }),
        .params = &.{.{ .cv = .{
            .cv_ref = "MS",
            .accession = .{ .raw = "MS:1001486" },
            .name = "data filtering",
        } }},
    };
}
```

A `softwareList` states its `count`, and `builder.list` works it out. Both the builder and the arena must live until `writeHeader` returns, and no longer.

## What a copy keeps

Run a file through the loop without changing anything, and every element comes back, in the same order, with the same parameters, attributes, and text. What differs is the spelling:

- **The layout is gone.** The writer puts no line breaks between elements, so the sample's 25,072 bytes come out as 21,079, on one line. `xmllint --format FILE` lays it out for reading.
- **The encoding is UTF-8,** whatever the source used, and a character reference such as `&#233;` becomes the character.
- **The index is new.** Offsets and checksum are those of the new file, and nothing of the old index is carried over, nor are the attributes of the `indexedmzML` element around the document. If you need those, read them from the first start tag that [`Events`](XML-events) gives, and pass them in `IndexOptions.wrapper_attributes`.
- **Mistakes stay.** A misspelled term name or a malformed `location` in the source is in the copy too: zmz writes what it read. [Check a term](Vocabulary#check-a-file-against-it) finds the first kind.

The version stays as well: a file read as mzML 1.0 is written as mzML 1.0 ([Versions and compatibility](Versions-and-compatibility)).
