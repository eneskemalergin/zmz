# Limits and safety

mzML files come from instruments, converters, collaborators, and the internet. Some are broken, a few are hostile, and a parser that trusts them can be made to allocate 50 GB or to follow an offset into nowhere. zmz treats every input as untrusted, and refuses none for its size: memory goes by the data that is there and never by what a file claims, and the ceiling is yours to set.

## What holds for any input

- **No undefined behavior,** from a broken file or a wrong call, in any build mode, ReleaseFast included. Lengths, offsets, and counts are checked before use. A call out of order, a call from inside a callback, or overlapping buffers returns an error. Two mistakes no check of the library can see: a slice that you keep past its [lifetime](Ownership-and-lifetimes), and a reader or writer that you copy.
- **Memory follows the data.** A count or a length that a file declares reserves at most 16 MiB for an array and 2 MiB for a text, and the rest comes as the data does. One record's memory does not depend on the size of the file.
- **Time follows the data.** Attributes, namespaces, parameter groups, and IDs are found by hashing or sorting however many there are, and IDs that a file chose to collide are hashed again with a key it cannot know. So a small file cannot keep zmz busy for minutes.
- **Nothing outside the file is opened.** A `DOCTYPE` is refused, and no external entity, schema, or vocabulary address in a file is ever followed.

The tests hold the library to this. Fuzz targets feed it damaged documents, arrays, compressed payloads, indexes, MGF files, and imzML pairs, and other tests fail each allocation of an operation in turn and look for leaks.

## A ceiling for files from strangers

A small file can hold a lot without a single lie. Compressed and in Base64, an array of zeros takes one byte of the file for about 770 bytes of values with zlib, and for up to 24,000 with Zstandard, so a valid file of 10 MB can ask for more memory than a server has.

zmz takes every byte from the allocator you give it and handles `OutOfMemory` everywhere, so an allocator with a limit is the ceiling for all of it. The standard library has one:

<!-- file: strict.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{
        .requested_memory_limit = 256 * 1024 * 1024,
    };
    defer _ = limited.deinit();

    var reader = try mzml.StreamReader.init(limited.allocator(), &input.interface, .{});
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{f}\n", .{report});
    var arrays = mzml.DecodedArrays.init(limited.allocator(), .{});
    defer arrays.deinit();

    var records: usize = 0;
    while (try reader.nextDecodedRecord(&arrays)) |_| records += 1;
    std.debug.print("{d} records\n", .{records});
}
```

The second file here claims that its first spectrum holds 900 million values. It needs no ceiling to fail early, because its data ends after 15:

```console
$ strict tiny.pwiz.1.1.mzML
6 records
$ sed 's/defaultArrayLength="15"/defaultArrayLength="900000000"/' tiny.pwiz.1.1.mzML > liar.mzML
$ strict liar.mzML
[ZMZ0007] read_record: decoded size differs from the expected size (DecodedSizeMismatch); stage=array; input_event=9666; element=binary; spectrum_ordinal=0; array_position=0; expected=7200000000; actual=120; unit=bytes
error: DecodedSizeMismatch
```

The ceiling itself costs next to nothing, because zmz allocates only about a hundred times for a whole file: reading files of 15 to 90 MB with it took at most 2% longer.

Three kinds of files can take more memory than what they hold, and the ceiling catches them too:

- **XML that zmz does not model** is kept as text that stands on its own, so each piece repeats the namespaces around it. When more than 64 are in scope, or their names are longer than 4 KB together, a piece repeats only those it uses.
- **The arrays of an imzML pair** may overlap, so many spectra can share the same bytes.
- **A vocabulary** keeps all ancestors of every term, and in a chain of terms their number grows with the square of its length.

A gzip file costs time and not memory, since its decompressor needs 175 KB whatever it unpacks. `gz.startReader(&input.interface, .{ .output_bytes = 1 << 33 })` stops it at 8 GiB.

## The fixed bounds

What is left are the numbers that a stack or an integer can hold:

| Bound                  |         Value |
| ---------------------- | ------------: |
| nested elements        |            64 |
| indexed records        | 4,294,967,295 |
| indexed array's values | 4,294,967,295 |
| characters of a number | 2,147,483,647 |
| indexed file           |       256 TiB |

- Past one of them a call returns `LimitExceeded`, and the report names it: `depth`, `records`, and `decompressed_bytes` for the limit you gave a gzip file. A number too long is `Overflow`.
- **Indexed arrays** are those of `imzml.IndexedReader`. Reading a pair forward, or an mzML file in any way, has no such bound.
- **MGF and OBO files** have bounds of their own: [a block](MGF#limits) of an MGF file, and [an OBO file](Vocabulary#another-release-or-another-vocabulary), stay below 4 GiB.

## What zmz leaves to you

- **Whether a file is right.** zmz checks what it needs to read and write correctly, and not the rules of the mzML schema and its vocabulary mapping. That is [mzValidate](https://github.com/eneskemalergin/mzValidate)'s job.
- **How much memory there is.** Your allocator decides what zmz gets.
- **Files that change while they are read.** An index notices a changed file (`StaleSource`), but nothing protects a single read from a file rewritten in place under it.

An input that crashes zmz, or that makes it take memory or time far beyond the cases above, is a security bug. Please report it as [SECURITY.md](https://github.com/eneskemalergin/zmz/blob/main/SECURITY.md) says.
