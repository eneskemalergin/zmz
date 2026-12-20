# Limits and safety

mzML files come from instruments, converters, collaborators, and the internet. Some are broken, a few are hostile, and a parser that trusts them can be made to allocate 50 GB or to follow an offset into nowhere. zmz treats every input as untrusted: whatever grows with a file has a bound, and every bound is a named error.

## What holds for any input

- **No undefined behavior,** from a broken file or a wrong call, in any build mode, ReleaseFast included. Lengths, offsets, and counts are checked before use. A call out of order, a call from inside a callback, or overlapping buffers returns an error. Two mistakes no check of the library can see: a slice that you keep past its [lifetime](Ownership-and-lifetimes), and a reader or writer that you copy.
- **Bounded memory.** One record's memory does not depend on the size of the file, and each part of it has a limit.
- **Bounded work.** Parameter groups, nested XML, ID searches, and vocabulary lookups have budgets, so a small file cannot keep zmz busy for minutes.
- **Nothing outside the file is opened.** A `DOCTYPE` is refused, and no external entity, schema, or vocabulary address in a file is ever followed.

The tests hold the library to this. Fuzz targets feed it damaged documents, arrays, compressed payloads, indexes, MGF files, and imzML pairs, and other tests fail each allocation of an operation in turn and look for leaks.

## Reading files from strangers

The defaults fit real instrument files with room to spare. A server that takes uploads should go lower, to what its own data needs:

<!-- file: strict.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const MiB = 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{ .limits = .{
        .header_bytes = 4 * MiB,
        .record_bytes = 4 * MiB,
        .binary_text_bytes = 32 * MiB,
    } });
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{f}\n", .{report});
    var arrays = mzml.DecodedArrays.init(init.gpa, .{
        .array_bytes = 32 * MiB,
        .record_array_bytes = 64 * MiB,
    });
    defer arrays.deinit();

    var records: usize = 0;
    while (try reader.nextDecodedRecord(&arrays)) |_| records += 1;
    std.debug.print("{d} records\n", .{records});
}
```

The second file here claims that its first spectrum holds 900 million values:

```console
$ strict tiny.pwiz.1.1.mzML
6 records
$ sed 's/defaultArrayLength="15"/defaultArrayLength="900000000"/' tiny.pwiz.1.1.mzML > liar.mzML
$ strict liar.mzML
[ZMZ0002] read_record: configured limit exceeded (LimitExceeded); stage=array; input_event=9498; element=binaryDataArray; spectrum_ordinal=0; array_position=0; limit=array_bytes; maximum=33554432; needed=7200000000
error: LimitExceeded
```

The report names the limit, its maximum, and what was asked for, so for a file you do trust it also tells you what to change: raise that one option past the number after `needed`. Reading stopped there, so a later record may need more still.

> [!IMPORTANT]
> Arrays are sized from their declared length before their data is read, and a small compressed array can unpack to all of it. For untrusted files `array_bytes` is the limit that counts most.

## The limits you can set

They are fields of the options of the type that enforces them.

`StreamReader.Options.limits`, and through `options.reader` also for an index:

| Field               | Default | Bounds                     |
| ------------------- | ------: | -------------------------- |
| `header_bytes`      |  32 MiB | stored header              |
| `record_bytes`      | 256 MiB | one stored record          |
| `binary_text_bytes` | 256 MiB | one array's Base64         |
| `nodes`             | 100,000 | elements of a record       |
| `list_entries`      | 100,000 | children of one element    |
| `group_params`      |   1,000 | parameters of one group    |
| `attributes`        |      64 | attributes of one element  |
| `attribute_bytes`   |   1 MiB | one element's attributes   |

- `record_bytes` and `header_bytes` count the text and nodes that are kept, not the allocator's own overhead. `binary_text_bytes` counts an array's text also when it is decoded as it streams by and never stored.
- `nodes` and `list_entries` bound a header the same way as a record. Unfamiliar elements kept as XML count as nodes.
- `group_params` is low because every element that refers to a group reads all of it again.
- `Events` has two of them as options of its own: `attributes` and `attribute_bytes`.

The other types:

| Field                | Option of              |   Default | Bounds                   |
| -------------------- | ---------------------- | --------: | ------------------------ |
| `array_bytes`        | `DecodedArrays`        |   192 MiB | one decoded array        |
| `record_array_bytes` | `DecodedArrays`        |   512 MiB | a record's arrays        |
| `records`            | `IndexedReader`        | 4,000,000 | index entries            |
| `index_bytes`        | `IndexedReader`        |   256 MiB | the index                |
| `record_span_bytes`  | `IndexedReader`        |   256 MiB | one record's XML         |
| `tail_bytes`         | `IndexedReader`        |    64 KiB | where the index may lie  |
| `nodes`              | `Writer`               |   100,000 | elements of one call     |
| `text_bytes`         | `Writer`               |   256 MiB | one written text         |
| `bytes`              | `owned`                |   256 MiB | one copy                 |
| `bytes`              | `Builder`              |   256 MiB | what it holds            |
| `output_bytes`       | `gzip.Decompressor`    |      none | unpacked bytes           |

- `array_bytes` also bounds the compressed bytes of a Zstandard array, which are gathered before they are decoded.
- `output_bytes` bounds time and not memory: a gzip file can unpack to 1,032 times its size, and the decompressor needs 175 KB whatever happens. Set it for files from strangers. A report calls it `decompressed_bytes`.
- MGF has limits on lines, blocks, and its header ([MGF](MGF#limits)). The imzML index has its own `records` and `index_bytes`, and an imzML array is checked against the size of the binary file before memory is made for it.

## The fixed bounds

| Bound                 |      Value |
| --------------------- | ---------: |
| nested elements       |         64 |
| group expansion steps |  1,000,000 |
| slots per ID search   |      2,048 |
| bytes per text event  |     65,536 |
| OBO file size         |     32 MiB |
| OBO ancestor entries  | 16,777,216 |
| OBO relation kinds    |        255 |
| OBO subsets           |        255 |

- **ID searches** pass that many slots only when a file chose its IDs to collide. Among 16 million ordinary IDs the longest search passed 418. The report names the limit `id_search`.
- **Longer text** is not refused: `Events` delivers it in pieces.
- **OBO files:** the full PSI-MS vocabulary has about 24,000 ancestor entries. `parseObo` keeps about 1.7 times the file's size, and needs about 4 times it while it parses.

## What zmz leaves to you

- **Whether a file is right.** zmz checks what it needs to read and write correctly, and not the rules of the mzML schema and its vocabulary mapping. That is [mzValidate](https://github.com/eneskemalergin/mzValidate)'s job.
- **How much memory there is.** zmz bounds what it asks for and handles `OutOfMemory` everywhere. Your allocator decides what it gets.
- **Files that change while they are read.** An index notices a changed file (`StaleSource`), but nothing protects a single read from a file rewritten in place under it.

An input that crashes zmz or gets past a limit is a security bug. Please report it as [SECURITY.md](https://github.com/eneskemalergin/zmz/blob/main/SECURITY.md) says.
