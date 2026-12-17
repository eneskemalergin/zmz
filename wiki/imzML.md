# imzML images

An imzML data set is two files. One is an mzML document with a spectrum for every pixel of an image; the other is a binary file that holds the numbers those spectra would otherwise carry as Base64 text. `zmz.imzml` reads the pair, finds a spectrum by its pixel, and writes pairs. The document stays an mzML document throughout: `zmz.mzml` reads and writes it, a reader gets every parameter as the file wrote it, and this namespace adds the binary file and the link between the two.

The format's definition is a specification from 2009, the changes imzML 1.1.1 made to it, and the [imzML repository](https://github.com/imzML/imzML). It fixes the layout and leaves several things open, among them what a reader does when the two files disagree. Where it is silent, this page says what zmz does.

## Two files, one data set

```text
image.imzML  (an mzML document)                image.ibd  (bytes)

<fileContent>                                   0..15    the UUID
  universally unique identifier = 5233f9e6-...
  processed                                     16..39   m/z values of pixel (1,1)
  ibd SHA-1 = a5be532d...                       40..51   intensities of pixel (1,1)
<spectrum id="Scan=1" defaultArrayLength="0">   52..67   m/z values of pixel (2,1)
  <scan> position x = 1, position y = 1         ...
  <binaryDataArray encodedLength="0">
    external offset = 16
    external array length = 3
    external encoded length = 24
    <binary/>
```

- The same **UUID** is written in the document and in the first 16 bytes of the binary file. It is what says the two files belong together; the document may also declare a checksum of the binary file.
- Each array says where it lies: its **external offset** in bytes, and its **external array length** in values. The mzML attributes that usually give lengths (`defaultArrayLength`, `encodedLength`) say zero, and the `binary` element is empty.
- Values are little-endian, in the type the array's terms name: 32-bit or 64-bit floats or integers, or the imaging vocabulary's 8-bit and 16-bit integers.
- A **continuous** file stores one m/z array, and every spectrum points at it. A **processed** file stores an m/z array for each spectrum. Apart from the mode the document declares, nothing tells them apart, so a reader that follows each array's offset reads both the same way.
- Each spectrum's **position** is on its scan, as x, y, and sometimes z. The definition counts from 1.

## Reading a pair

```zig
const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;

pub fn main(init: std.process.Init) !void {
    const document = try std.Io.Dir.cwd().openFile(init.io, "image.imzML", .{});
    defer document.close(init.io);
    const binary = try std.Io.Dir.cwd().openFile(init.io, "image.ibd", .{});
    defer binary.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = document.reader(init.io, &buffer);

    var reader = try imzml.Reader.init(init.gpa, &input.interface, .{ .file = .{ .handle = binary, .io = init.io } }, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();

    while (try reader.next(&arrays)) |spectrum| {
        const position = try imzml.position(spectrum, header.groups) orelse continue;
        for (0..arrays.len()) |i| {
            const array = arrays.get(i).?; // array.role says m/z or intensity
            std.debug.print("{d},{d} {t}: {d} values\n", .{ position.x, position.y, array.role.?, switch (array.values) {
                inline else => |values| values.len,
            } });
        }
    }
}
```

`readHeader` reads the document's header, opens the binary file, and compares the two UUIDs. `next` returns each spectrum, and any chromatogram, as the mzML record it is, with its arrays decoded into the `DecodedArrays` you pass: the same owner, types, and limits as in [Reading](Reading). `next(null)` reads metadata alone: once the header has opened the binary file and read its UUID, nothing more is read from it. `nextItem` also returns where each list starts and ends, and the XML between records.

The reader follows each array's own offset and never the storage mode the document declares, so a file whose declared mode does not match its layout still reads as its offsets say. An array that has no external offset keeps its values as Base64 text in the document, and is decoded as any mzML array is.

The mzML reader's `array_selector` works here too (`Options.reader.array_selector`): an array it skips is read from neither file, so a pass that wants only intensities reads only them.

## What the reader refuses

The definition does not say what to do when the files disagree. zmz refuses what would hand back wrong numbers, and checks an array against the binary file before it sizes any memory for it:

| Input | Error |
|---|---|
| UUIDs differ | `PairMismatch` |
| no document UUID | `PairMismatch` |
| array inside UUID | `InvalidValue` |
| array past file end | `TruncatedSource` |
| offset with Base64 text | `InvalidStructure` |
| zlib without encoded length | `MissingValue` |
| zlib stream size differs | `DecodedSizeMismatch` |
| binary file changed | `StaleSource` |
| limit passed | `LimitExceeded` |

- "Array inside UUID" is an array whose offset is below 16, and "array past file end" one whose bytes do not all lie in the binary file.
- A binary file whose 16 bytes are the declared UUID with its first three fields byte-reversed, as a Microsoft GUID lies in memory, is a mismatch like any other; the diagnostic says that this is what it found.
- `Options.uuid = .ignore` skips the UUID comparison, for a pair you know belongs together.
- An array with both an external offset and Base64 text has two sources of values, and nothing says which is right.
- An array of no values is not read, wherever it says it lies.
- The count of values is the external array length. For an uncompressed array the external encoded length decides nothing, but it is still read as a number, like the offset and the array length: text that is not a whole number is `InvalidValue`, and one below zero or past 64 bits `Overflow`. For a zlib array it is the number of bytes to read.
- A missing type or compression term, a type zmz cannot read, or two terms that disagree are the errors they are for mzML arrays ([Binary arrays](Binary-arrays)).

After a failure `reader.diagnostic()` holds an `imzml.Diagnostic`: which file the failure is in, the record and array, and the place, limit, or UUIDs involved. A failure in the document carries the mzML report whole ([Errors and diagnostics](Errors-and-diagnostics)).

## Typed values on request

The imaging parameters are ordinary `cvParam` elements, and zmz keeps them as written. These functions read them as typed values from the nodes the mzML reader returns, looking through parameter groups:

```zig
const uuid = try imzml.uuid(header);          // ?imzml.Uuid
const mode = try imzml.mode(header);          // ?imzml.Mode: .continuous or .processed
const sums = try imzml.checksums(header);     // .md5, .sha1, .sha256, each as written or null
const image = try imzml.image(header);        // ?imzml.Image: pixel counts, dimensions, pixel sizes
const position = try imzml.position(record, header.groups);  // ?imzml.Position
const place = try imzml.External.read(array_node, header.groups);  // ?imzml.External
```

- A term the file does not carry is `null`; a term that occurs twice is `RepeatedParameter`; a value that cannot be read is an error. Nothing is guessed.
- `Uuid.parse` accepts the forms writers produce: with or without hyphens, in either case, with or without braces. `Uuid.text()` writes hyphens and no braces, as imzML 1.1.1 asks, in lower case; 1.1.1 leaves the case free.
- Positions are returned as written. A file that counts from 0 gives 0, and x without y is `InvalidValue`, not an absent position.
- Pixel sizes and dimensions keep their unit in the returned parameter. `IMS:1000047` meant "image shape" before imzML 1.1.1 and "pixel size y" since; zmz returns its value under `pixel_size_y` and cannot tell which the file meant.
- `External` is an array's place: `offset`, `count`, `encoded_length`, `storage` (the six types), `compression` (`none` or `zlib`), and `role`. It is `null` for an array kept in the document.

## Finding a pixel

```zig
var index = try imzml.IndexedReader.build(
    gpa,
    .{ .file = .{ .handle = document, .io = io } },
    .{ .file = .{ .handle = binary, .io = io } },
    .{},
);
defer index.deinit();

if (index.find(.{ .x = 120, .y = 45 })) |at| {
    try index.read(at, &arrays); // the m/z array, then the intensity array
}
```

`build` reads the document once and keeps, for every spectrum, its position and the places of its m/z and intensity arrays: 51 bytes a spectrum, so a million pixels take about 49 MiB. After that, lookups and array reads do not read the document. `find` is a binary search, and `read` and `readArray` are one positional read for each array.

- `find` with a z matches a spectrum written in that plane. Without a z it matches any spectrum at x and y and returns the one in the lowest plane, a spectrum with no z first. Nothing in the format forbids two spectra at one pixel and plane; of those `find` returns the first in the document, and `count` says how many spectra match.
- `position(at)`, `place(at, role)`, and `bounds()` return what the index holds. `bounds()` is the smallest and largest x, y, and z among the spectra, which is what to size an image from when the declared pixel counts are missing or do not match the positions.
- `record(allocator, at)` returns the spectrum's metadata as an owned mzML record. Its first call reads the document a second time to index its records; a program that reads only arrays never pays for that.
- A spectrum whose position cannot be read, or that has two m/z or two intensity arrays (`RepeatedArray`), fails `build` with its ordinal: left out, its pixel would look empty. A spectrum that carries no position at all is kept, and is reached by its ordinal.
- `build` does not check array places against the binary file. A bad place fails the read that uses it, so one damaged array does not make the rest of an image unreachable.

The example [`image.zig`](https://github.com/eneskemalergin/zmz/blob/main/examples/image.zig) uses the index to print the values an ion image is drawn from:

```sh
zig-out/bin/imzml-image Example_Continuous.imzML 328.2
```

On `Example_Continuous`, one of the two example pairs the specification names, a 3 by 3 image, its output starts:

```text
# x 1..3, y 1..3, 9 spectra
# x y m/z intensity
1 1 328.16668701171875 0.23222589492797852
2 1 328.16668701171875 0
3 1 328.16668701171875 0.04931137338280678
```

## The binary file alone

`imzml.Ibd` is the binary file without a document, for a program that has places from elsewhere or wants to check a file:

```zig
var ibd = try imzml.Ibd.open(.{ .file = .{ .handle = binary, .io = io } });
try ibd.expect(uuid.?);                                // PairMismatch unless equal
const values = try ibd.read(place.?, &arrays);         // one array, by its place
try ibd.verify(gpa, .sha1, sums.sha1.?);               // ChecksumMismatch unless equal
```

`verify` hashes the whole file, UUID included, and compares the digest with the text the document declares, without regard to case. The definition does not say which bytes the checksum covers. The example pairs' checksums are of the whole file, UUID included, and that is what zmz verifies and what its writer writes. zmz never verifies a checksum unasked, because that reads the entire binary file.

## Writing a pair

```zig
var document_sink = document_file.writer(io, &document_buffer);
var binary_sink = binary_file.writerStreaming(io, &binary_buffer);

var writer = try imzml.Writer.init(gpa, &document_sink, &binary_sink.interface, .{ .mode = .processed });
defer writer.deinit();
try writer.writeHeader(header.*);
try writer.beginSpectra(null, "processing");
try writer.writeSpectrum(node, header.groups, .{ .x = 1, .y = 1 }, &.{ .{ .float64 = mz }, .{ .float32 = intensity } });
try writer.finish();
try document_sink.interface.flush();
try binary_sink.interface.flush();
```

The writer takes the nodes you give it, as [Writing](Writing) describes them, and changes only what makes them a pair:

- In `fileContent`, the UUID, the storage mode, and the checksum replace any the header carries. The UUID is the one you pass or a random one, and the checksum is SHA-1 or MD5.
- `cvList` gains an entry for the imaging vocabulary when it has none.
- Each spectrum gets its `index` in this document and `defaultArrayLength="0"`; a position you pass replaces the one on its first scan, or adds a scan list with one scan to a spectrum that has no scan list.
- Each array gets its offset, array length, and encoded length, `encodedLength="0"`, no `arrayLength`, and an empty `binary`. Its type and compression terms are added when missing and left alone when they are already in effect through a parameter group. Its external data term says true: one that says so is left where it is, one that says anything else is replaced on the array, and a parameter group that says otherwise refuses the spectrum, since the writer cannot change a group.

Arrays go into the binary file one after another, little-endian and uncompressed, in the type of the slice you pass. The checksum belongs near the top of the document and is known only at the end, so the document is written to a file and `finish` writes the digest over a placeholder.

In `.continuous` mode the first m/z array is written once. Every later spectrum must pass the same values and gets the same place; other values are `InvalidOptions`, because the mode would then be a lie.

A pair is copied by passing each spectrum the reader returns, with its decoded arrays, to `writeSpectrum`. Copied this way, with the source's storage mode and UUID passed in `Options`, the two example pairs come out with binary files equal to the originals byte for byte.

A call this writer refuses itself (a slice whose type contradicts the array's terms, a count of slices that differs from the arrays, a second m/z or intensity array in one spectrum, which the index could not read by pixel, a term it would have to change inside a parameter group) writes nothing to either file, and the writer goes on. An error from the mzML writer underneath, such as one spectrum more than the count the list was opened with, or a failure of either output, stops it: later calls return `FailedState`.

## Checking real files

```sh
zig build check-imzml -Doptimize=ReleaseFast -- Example_Continuous.imzML
```

`check-imzml` reads a pair end to end, compares lookups by pixel with the forward read, and verifies each declared checksum. On the same example pair it prints:

```text
Example_Continuous.imzML: spectra=9 chromatograms=0 arrays=18 values=151182 lookups=3 uuid=matches mode=continuous mz_places=1 sha1=matches
oddities: no_position=0 outside_declared_counts=0 repeated_positions=0 inline_arrays=0 no_external_data=0 encoded_length_differs=0 overlapping_arrays=0 unused_bytes=0
```

What a reader can get past it counts on the second line. A pair whose UUIDs differ or whose declared checksum does not match is still read to the end, and the run exits with status 1; what the library refuses stops it at that pair. [Development](Development#checking-real-files) describes the fields.

## Speed

On one core, the benchmark's generated image of 8,000 pixels with 400 values in each array reads forward with every array in 95 ms as a processed pair (48 MiB, document and binary file together) and in 93 ms as a continuous one (24 MiB); peak memory is 1.5 MiB for both. Building the index and reading every tenth pixel through it takes 71 ms. Read without its arrays (`next(null)`), the same pair takes about three fifths of the forward time: most of a read is the document, which holds about 1.5 kB of XML for each spectrum. `zig build bench` repeats the measurement ([Performance](Performance#measuring)).

## Limits

`DecodedArrays.Options.array_bytes` (192 MiB) bounds one array and `record_array_bytes` (512 MiB) all the arrays of one record, as for mzML; a zlib array's compressed bytes are bounded by `array_bytes` too, and one that declares more than 1,032 times its compressed bytes, the most DEFLATE can give, is refused before memory is sized for it. The index holds at most `records` spectra (4,000,000) in `index_bytes` (256 MiB). The document is read under the mzML reader's own limits ([Limits and safety](Limits-and-safety)). Reading forward never holds anything the size of the binary file: its memory is bounded by the largest record, under the limits above. The index adds its 51 bytes a spectrum. Arrays may lie over the same bytes, as the m/z array of a continuous pair does, so the values a pair gives can be many times the size of its two files: the limits bound each record, not their sum.

## Not supported yet

- Writing zlib arrays, the 8-bit and 16-bit integer types, or chromatograms, all of which are read. An array compressed any other way is neither read nor written.
- Finding the binary file for you: both files are opened by the caller, and the document's external binary URI term is kept as written and not followed.
- The imaging vocabulary bundled with the library: `cv.Resolver` knows PSI-MS and the Unit Ontology, and `Vocabulary.parseObo` loads the imaging vocabulary's OBO file at run time ([Vocabulary](Vocabulary)).
- Checking that a file carries every term the imzML mapping requires. A missing term reads as absent.
- Ion images, binning, or any other processing: the index hands over the arrays, and what is computed from them is the caller's.
