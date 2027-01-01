# imzML images

A mass spectrometry image is a picture whose every pixel is a spectrum. imzML stores one as two files: an mzML document with a spectrum for each pixel, and a binary file with the numbers those spectra would otherwise carry as Base64 text. `zmz.imzml` reads the pair together, finds a spectrum by its pixel, and writes pairs.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/imzml-pair-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/imzml-pair-light.png">
    <img alt="The document holds a header with a UUID and one spectrum for each pixel, and each spectrum points at an m/z array and an intensity array in the binary file. In a continuous pair all spectra point at one m/z array at byte 16, followed by the intensity arrays at 33,612 and 67,208. In a processed pair each pixel has an m/z array of its own." src="assets/imzml-pair-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> The example pair <code>Example_Continuous</code>, and the same image in the other layout. The UUID stands in both files, and it is all that says they belong together.</sub></p>

- **Each array says where it lies:** its offset in bytes, and its length in values. The mzML attributes that usually give lengths say 0.
- **A continuous pair** stores one m/z array for all pixels, and a **processed** one an array for each. zmz follows every array's own offset, whatever the document says about its layout, so a file that declares the wrong one still reads right. To know whether two pixels share an array, compare their places: `imzml.mode` is only what the document claims.
- **A pixel's position** is on its scan, as x, y, and sometimes z. The specification counts from 1, and files that count from 0 exist. zmz returns what is written.
- **The document is mzML** through and through. Its records are the ones you know, and everything [Metadata and parameters](Metadata-and-parameters) says holds here too.

The programs below run on `Example_Continuous`, a public example pair of the format: 3 by 3 pixels, with 8,399 values in each. Fetch both files:

```sh
base=https://raw.githubusercontent.com/alexandrovteam/pyimzML/master/tests/data
curl -LO $base/Example_Continuous.imzML
curl -LO $base/Example_Continuous.ibd
```

## Read a pair from front to back

<!-- file: read-image.zig -->
```zig
const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const dir = std.Io.Dir.cwd();
    const document_path = try std.fmt.allocPrint(arena, "{s}.imzML", .{args[1]});
    const document = try dir.openFile(init.io, document_path, .{});
    defer document.close(init.io);
    const binary_path = try std.fmt.allocPrint(arena, "{s}.ibd", .{args[1]});
    const binary = try dir.openFile(init.io, binary_path, .{});
    defer binary.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = document.reader(init.io, &buffer);

    const source: imzml.Ibd.Source = .{ .file = .{ .handle = binary, .io = init.io } };
    var reader = try imzml.Reader.init(init.gpa, &input.interface, source, .{});
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{f}\n", .{report});
    const header = try reader.readHeader();
    std.debug.print("{?t} pair {?f}\n", .{ try imzml.mode(header), try imzml.uuid(header) });

    var arrays = zmz.mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();
    while (try reader.next(&arrays)) |spectrum| {
        const at = try imzml.position(spectrum, header.groups) orelse continue;
        std.debug.print("x={d} y={d}:", .{ at.x, at.y });
        for (0..arrays.len()) |i| {
            const array = arrays.get(i).?;
            switch (array.values) {
                inline else => |values| std.debug.print(" {d} {t}", .{ values.len, array.role.? }),
            }
        }
        std.debug.print("\n", .{});
    }
}
```

```console
$ read-image Example_Continuous
continuous pair 554a27fa-79d2-4766-9a2c-862e6d78b1f3
x=1 y=1: 8399 mz 8399 intensity
x=2 y=1: 8399 mz 8399 intensity
x=3 y=1: 8399 mz 8399 intensity
x=1 y=2: 8399 mz 8399 intensity
x=2 y=2: 8399 mz 8399 intensity
x=3 y=2: 8399 mz 8399 intensity
x=1 y=3: 8399 mz 8399 intensity
x=2 y=3: 8399 mz 8399 intensity
x=3 y=3: 8399 mz 8399 intensity
```

`readHeader` opens the binary file and compares the two UUIDs, so the wrong `.ibd` is caught before the first number. From there it is the [mzML loop](Reading): the same records, the same `DecodedArrays`, the same rules about [lifetimes](Ownership-and-lifetimes).

- **`next(null)`** reads the metadata and leaves the arrays in the binary file.
- **An [array selector](Reading#decode-only-what-you-need)** in `Options.reader` works too. The numbers of an array it skips are not fetched.
- **An array without an offset** keeps its values in the document, as Base64 text, and is decoded from there.

## Find a pixel

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/ion-image-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/ion-image-light.png">
    <img alt="A 3 by 3 grid of the intensity at m/z 328.17. The first row is 0.232, 0, 0.049; the second is all zero; the third is 0, 0.084, 0.174. The pixel at x=3, y=3 is marked: find returns the spectrum's ordinal, and read its arrays, from the binary file alone." src="assets/ion-image-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 2.</b> An ion image: one m/z, one number for each pixel. These nine are what the program below prints.</sub></p>

`IndexedReader` reads the document once and remembers where every pixel's arrays lie. After that a lookup is a search in memory and a read is one positional read for each array:

<!-- file: ion-image.zig -->
```zig
const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const DecodedArrays = zmz.mzml.DecodedArrays;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const target = try std.fmt.parseFloat(f64, args[2]);
    const dir = std.Io.Dir.cwd();
    const document_path = try std.fmt.allocPrint(arena, "{s}.imzML", .{args[1]});
    const document = try dir.openFile(init.io, document_path, .{});
    defer document.close(init.io);
    const binary_path = try std.fmt.allocPrint(arena, "{s}.ibd", .{args[1]});
    const binary = try dir.openFile(init.io, binary_path, .{});
    defer binary.close(init.io);

    var index = try imzml.IndexedReader.build(
        init.gpa,
        .{ .file = .{ .handle = document, .io = init.io } },
        .{ .file = .{ .handle = binary, .io = init.io } },
        .{},
    );
    defer index.deinit();
    var arrays = DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();

    const bounds = index.bounds() orelse return; // no spectrum has a position
    for (bounds.y[0]..@as(usize, bounds.y[1]) + 1) |y| {
        for (bounds.x[0]..@as(usize, bounds.x[1]) + 1) |x| {
            const value = value: {
                const wanted: imzml.Position = .{ .x = @intCast(x), .y = @intCast(y) };
                const at = index.find(wanted) orelse break :value null; // no such pixel
                try index.read(at, &arrays);
                break :value intensityAt(&arrays, target); // null without both arrays
            };
            if (value) |v| std.debug.print(" {d:.3}", .{v}) else std.debug.print("     -", .{});
        }
        std.debug.print("\n", .{});
    }
}

/// The intensity that belongs to the m/z nearest the target.
fn intensityAt(arrays: *const DecodedArrays, target: f64) ?f64 {
    if (arrays.len() != 2) return null; // read returns the m/z array, then the intensity array
    const mz = arrays.get(0).?.values;
    const intensity = arrays.get(1).?.values;
    var best: ?usize = null;
    var distance = std.math.inf(f64);
    for (0..@min(count(mz), count(intensity))) |i| {
        const d = @abs(number(mz, i) - target);
        if (d < distance) {
            distance = d;
            best = i;
        }
    }
    return number(intensity, best orelse return null);
}

fn count(values: DecodedArrays.Values) usize {
    return switch (values) {
        inline else => |v| v.len,
    };
}

fn number(values: DecodedArrays.Values, i: usize) f64 {
    return switch (values) {
        inline .float32, .float64 => |v| v[i],
        inline .int32, .int64 => |v| @floatFromInt(v[i]),
    };
}
```

```console
$ ion-image Example_Continuous 328.2
 0.232 0.000 0.049
 0.000 0.000 0.000
 0.000 0.084 0.174
```

- **`find`** returns a spectrum's ordinal, its place in the document counted from 0, or null for an empty pixel. Give a `z` to look in one plane; without one, the lowest plane wins. When several spectra share a pixel, `find` returns the first, and `count` says how many there are.
- **`bounds()`** is the smallest and largest x, y, and z that occur. Size an image from these and not from the pixel counts in the header, which some writers fill in wrong. Both come from the file, so check them before you allocate.
- **`readArray(at, role, &arrays)`** reads one of the two arrays. In a continuous pair `place(at, .mz)` is the same for all pixels, so one m/z search serves the whole image, as [image.zig](https://github.com/eneskemalergin/zmz/blob/main/examples/image.zig) does.
- **`record(allocator, at)`** returns the spectrum's metadata as an owned mzML record. The first call reads the document a second time to find its records; a program that never calls it never pays for that.
- **The index costs 51 bytes a spectrum,** about 49 MiB for a million pixels.

A spectrum whose position is unreadable fails `build`. Left out, its pixel would just look empty.

## Write a pair

`imzml.Writer` takes the nodes of [Writing](Writing) with one slice of values for each array, sends the document to one file and the numbers to the other, and fills in what ties them together. This program keeps the 2 by 2 pixels in the top left corner of an image:

<!-- file: crop-image.zig -->
```zig
const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const dir = std.Io.Dir.cwd();

    const document_path = try std.fmt.allocPrint(arena, "{s}.imzML", .{args[1]});
    const document = try dir.openFile(init.io, document_path, .{});
    defer document.close(init.io);
    const binary_path = try std.fmt.allocPrint(arena, "{s}.ibd", .{args[1]});
    const binary = try dir.openFile(init.io, binary_path, .{});
    defer binary.close(init.io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = document.reader(init.io, &in_buffer);
    const source: imzml.Ibd.Source = .{ .file = .{ .handle = binary, .io = init.io } };
    var reader = try imzml.Reader.init(init.gpa, &input.interface, source, .{});
    defer reader.deinit();
    const header = try reader.readHeader();

    const new_document_path = try std.fmt.allocPrint(arena, "{s}.imzML", .{args[2]});
    const new_document = try dir.createFile(init.io, new_document_path, .{ .exclusive = true });
    defer new_document.close(init.io);
    const new_binary_path = try std.fmt.allocPrint(arena, "{s}.ibd", .{args[2]});
    const new_binary = try dir.createFile(init.io, new_binary_path, .{ .exclusive = true });
    defer new_binary.close(init.io);
    var document_buffer: [64 * 1024]u8 = undefined;
    var document_sink = new_document.writer(init.io, &document_buffer);
    var binary_buffer: [64 * 1024]u8 = undefined;
    var binary_sink = new_binary.writerStreaming(init.io, &binary_buffer);
    var writer = try imzml.Writer.init(init.gpa, &document_sink, &binary_sink.interface, .{
        .mode = try imzml.mode(header) orelse .processed,
    });
    defer writer.deinit();
    errdefer if (writer.diagnostic()) |report| std.debug.print("{f}\n", .{report});

    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();
    var values: std.ArrayList(mzml.arrays.Values) = .empty;
    defer values.deinit(init.gpa);
    try writer.writeHeader(header.*);
    while (try reader.nextItem(&arrays)) |item| switch (item) {
        .list_start => |start| if (start.kind == .spectrum_list) {
            const history = for (start.list.attributes) |a| {
                if (std.mem.eql(u8, a.name, "defaultDataProcessingRef")) break a.value;
            } else "";
            try writer.beginSpectra(null, history); // finish fills in the count
        },
        .record => |record| {
            const at = try imzml.position(record, header.groups) orelse continue;
            if (at.x > 2 or at.y > 2) continue;
            values.clearRetainingCapacity();
            for (0..arrays.len()) |i| try values.append(init.gpa, arrays.get(i).?.values);
            try writer.writeSpectrum(record.node, header.groups, at, values.items);
        },
        else => {},
    };
    try writer.finish();
    try document_sink.interface.flush();
    try binary_sink.interface.flush();
}
```

```console
$ crop-image Example_Continuous corner
$ read-image corner
continuous pair [..]
x=1 y=1: 8399 mz 8399 intensity
x=2 y=1: 8399 mz 8399 intensity
x=1 y=2: 8399 mz 8399 intensity
x=2 y=2: 8399 mz 8399 intensity
$ ion-image corner 328.2
 0.232 0.000
 0.000 0.000
```

What the writer decides, so that the two files are a pair:

- **In the header:** the UUID, the layout, and the checksum of the binary file, in place of any the header carries. A new pair gets a random UUID unless you pass one in `Options.uuid`.
- **In each spectrum:** its `index`, its position if you pass one, and for every array its place in the binary file, with the mzML lengths at 0 and an empty `binary` element. The terms for an array's type and compression are added where they are missing. The rest is written as you give it.
- **In the binary file:** the arrays one after another, little-endian and uncompressed, in the type of the slices you pass. With `.mode = .continuous` the first m/z array is written once, and a spectrum with other m/z values is refused (`InvalidOptions`).

The header's own account of the image, such as its pixel counts, is yours to correct: after the crop above it still says 3 by 3.

What a pair cannot hold, such as a spectrum with too few slices or with two m/z arrays, is refused before anything is written, and the writer goes on. But what the document's writer refuses, such as one spectrum more than you declared, ends the pair, and so does a failing output: later calls return `FailedState`.

## What the reader refuses

The imzML specification does not say what to do when the two files disagree. zmz refuses whatever would hand back wrong numbers, and checks each array against the binary file before it makes room for it:

| What is wrong               | Error                 |
| --------------------------- | --------------------- |
| two different UUIDs         | `PairMismatch`        |
| no document UUID            | `PairMismatch`        |
| array past the file's end   | `TruncatedSource`     |
| array inside the UUID       | `InvalidValue`        |
| offset and Base64 text both | `InvalidStructure`    |
| zlib without encoded length | `MissingValue`        |
| zlib with another size      | `DecodedSizeMismatch` |
| binary file changed         | `StaleSource`         |

`Options.uuid = .ignore` skips the comparison, for a pair you know belongs together. The report, `reader.diagnostic()`, is an [`imzml.Diagnostic`](Errors-and-diagnostics): it names the file, the record, the array, and the place or the two UUIDs. If the binary file starts with the declared UUID in the byte order of a Windows GUID, the report says so.

`IndexedReader.build` checks the UUIDs and leaves the arrays to the reads that use them, so one bad offset costs one pixel and not the image.

## The imaging terms

Every parameter is still on its node as written. These functions read the imaging ones as typed values, and return null for what a file does not say:

```zig
const uuid = try imzml.uuid(header); // ?imzml.Uuid
const mode = try imzml.mode(header); // ?imzml.Mode: .continuous or .processed
const sums = try imzml.checksums(header); // .md5, .sha1, .sha256: each as written, or null
const image = try imzml.image(header); // ?imzml.Image: pixel counts, dimensions, pixel sizes
const position = try imzml.position(record, header.groups); // ?imzml.Position
for (record.binaryArrays()) |array_node| {
    const place = try imzml.External.read(array_node, header.groups); // ?imzml.External
    _ = place;
}
```

Sizes keep their unit in the parameter they came from, like every [number](Metadata-and-parameters#the-common-fields). One warning about history: `IMS:1000047` meant "image shape" before imzML 1.1.1 and "pixel size y" since. zmz returns it as `pixel_size_y` and cannot tell which one a file meant.

## The binary file alone

`imzml.Ibd` is the binary file without a document, for a program that has places from elsewhere, or that wants to check the file:

```zig
var ibd = try imzml.Ibd.open(.{ .file = .{ .handle = binary, .io = io } });
if (try imzml.uuid(header)) |declared| try ibd.expect(declared); // PairMismatch unless equal
const sums = try imzml.checksums(header);
if (sums.sha1) |text| try ibd.verify(allocator, .sha1, text); // ChecksumMismatch unless equal
```

`verify` reads the whole file, UUID included, and zmz never does that unasked. `Ibd.read(place, &arrays)` reads one array by its `External` place.

## What is not there

- **Finding the `.ibd` for you.** You open both files. The document may name the other one, and zmz keeps that name and does not follow it.
- **Writing** zlib arrays, 8-bit and 16-bit integers, or chromatograms. All of them are read; the narrow integers come back as `i32`.
- **Other compression** in the binary file, such as MS-Numpress or Zstandard, is `UnsupportedEncoding`.
- **The imaging vocabulary** is not in the library, whose resolver knows PSI-MS and the units. Its OBO file loads at run time ([Vocabulary](Vocabulary#another-release-or-another-vocabulary)).
- **Ion images, binning, and normalization** are your program's business. zmz hands over the arrays.

The arrays of a pair may overlap, as the shared m/z array does, so a small pair can hold far more values than bytes. Each record takes its own memory, and reading all of them takes time for all ([Limits and safety](Limits-and-safety#a-ceiling-for-files-from-strangers)).
