# Errors and diagnostics

A failure in zmz gives you two things: a Zig error, which your program acts on, and a diagnostic, which tells a person where to look. I wanted the error from a 40 GB file to tell you which spectrum and which byte, not just `InvalidXml`.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/report-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/report-light.png">
    <img alt="A printed diagnostic taken apart: ZMZ0011, a stable ID; read_record, what was running; XML cannot be processed, the ID in words; InvalidXml, the Zig error; stage=xml, which layer; input_event=12000, the byte in the file; element=scan, the open element; spectrum_ordinal=1, which record, counted from 0; xml_rule=unexpected_end, the broken rule." src="assets/report-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> The report for a file cut off after 12,000 bytes. Look at the amber parts first: the kind of failure, the byte, and the record.</sub></p>

## Print the report

`diagnostic()` belongs to the object that failed. One `errdefer` right after `init` covers every call that follows:

```zig
var reader = try mzml.StreamReader.init(allocator, &input.interface, .{});
defer reader.deinit();
errdefer if (reader.diagnostic()) |report| std.debug.print("{s}: {f}\n", .{ path, report });
```

A `Diagnostic` is a plain value without pointers into anything. Keep it after `deinit`, store it, or format it later; `{f}` allocates nothing. What zmz does not know is null, never 0.

Everything that can fail in the middle of its work has one:

- **mzML:** `StreamReader`, `Events`, `Writer`, `IndexedReader` for its lookups, and `DecodedArrays` for what you decode yourself.
- **MGF:** `Reader`, `Writer`, `IndexedReader`, and each `Block`, whose values are read only when you ask.
- **imzML:** `Reader`, `IndexedReader`, `Writer`, and `Ibd`.
- **Opening an index** fails before there is an object to ask. `buildWithDiagnostic` takes a place for the report, as [Indexed access](Indexed-access#list-and-look-up) shows.

The fields of a report:

- **`id`** and **`code`**: the stable ID and the Zig error. IDs are never reused for something else, so match on them in scripts and logs.
- **`operation`** and **`stage`**: what was running, and in which layer: the gzip file around the document (`input`), `xml`, `metadata`, `base64`, `array`, `index`, or `output`.
- **`location`**: `input_event` is a byte offset in the file, also when the file is UTF-16. For malformed XML it is the first byte of what broke the rule, and otherwise the start of the piece being read. A writer gives `output_byte`, the bytes written so far.
- **`element`**, **`record`**, **`array_position`**: where in the document, with records and arrays counted from 0.
- **`detail`**: the XML rule, the attribute, the limit with its maximum and what was needed, or the size that was expected and the one that was found.

An `mgf.Diagnostic` has a `line` instead of an element, and an `imzml.Diagnostic` says which of the two `file`s it is about.

The helpers that read one value from a record, such as `msLevel`, return a bare error and save no report. Name the record yourself when you print one.

## Act on the error

Error sets are exact, so the compiler knows what each call can return, and `switch` can hold every case:

```zig
const level = record.msLevel(header.groups) catch |err| switch (err) {
    error.RepeatedParameter, error.InvalidValue => null, // this one value is unusable
    else => return err,
};
if (level == 1) std.debug.print("{s}\n", .{record.id});
```

The same file always gives the same error, in the same place, whether it arrives in one read or a byte at a time. The [Error index](Error-index) lists every name with its usual cause.

## After a failure

```mermaid
stateDiagram-v2
    direction LR
    [*] --> reading: init
    reading --> reading: a call succeeds
    reading --> failed: a call fails
    failed --> failed: FailedState
    classDef bad fill:#a40e26,stroke:#ff8182,color:#ffffff
    class failed bad
```

<p align="center"><sub><b>Figure 2.</b> A forward reader or a writer after its first error. <code>diagnostic()</code> keeps that first one, whatever is called later.</sub></p>

A stream that broke in the middle of a record is in no state to go on, and pretending otherwise is how a reader silently skips data. The errors of single values are the exception: `msLevel` and its like stop nothing, and neither does a block of an MGF file whose numbers do not parse.

An index is not a stream. Each of its lookups stands alone, so an indexed file with a damaged record can be read around it:

<!-- file: salvage.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    const source: mzml.IndexedReader.Source = .{ .file = .{ .handle = file, .io = init.io } };
    var index = try mzml.IndexedReader.build(init.gpa, source, .{});
    defer index.deinit();
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();

    var good: usize = 0;
    for (0..index.entryCount()) |i| {
        const entry = index.entryAt(i).?;
        const found = index.atDecoded(init.gpa, entry.kind, entry.ordinal, &arrays) catch |err| {
            if (err == error.OutOfMemory) return err;
            std.debug.print("{s} is lost: {f}\n", .{ entry.id, index.diagnostic().? });
            continue;
        };
        var record = found.?;
        defer record.deinit();
        good += 1;
    }
    std.debug.print("{d} of {d} records are good\n", .{ good, index.entryCount() });
}
```

Here one character of the first array is replaced by one that Base64 does not know:

```console
$ sed '0,/<binary>A/s//<binary>*/' tiny.pwiz.1.1.mzML > damaged.mzML
$ salvage damaged.mzML
scan=19 is lost: [ZMZ0006] lookup_record: Base64 decoding failed (InvalidCharacter); stage=base64; input_event=9499; element=binary; spectrum_ordinal=0; array_position=0
5 of 6 records are good
```

## The IDs

One number means the same in every format:

| ID        | Name                         |
| --------- | ---------------------------- |
| `ZMZ0001` | `out_of_memory`              |
| `ZMZ0002` | `limit_exceeded`             |
| `ZMZ0003` | `xml_encoding_unavailable`   |
| `ZMZ0004` | `array_encoding_unavailable` |
| `ZMZ0005` | `missing_attribute`          |
| `ZMZ0006` | `invalid_base64`             |
| `ZMZ0007` | `decoded_size_mismatch`      |
| `ZMZ0008` | `invalid_index`              |
| `ZMZ0009` | `write_failed`               |
| `ZMZ0010` | `array_decode_failed`        |
| `ZMZ0011` | `invalid_xml`                |
| `ZMZ0012` | `invalid_structure`          |
| `ZMZ0013` | `invalid_value`              |
| `ZMZ0014` | `invalid_state`              |
| `ZMZ0015` | `invalid_options`            |
| `ZMZ0016` | `size_overflow`              |
| `ZMZ0017` | `buffer_error`               |
| `ZMZ0018` | `missing_payload`            |
| `ZMZ0019` | `group_error`                |
| `ZMZ0020` | `array_declaration_error`    |
| `ZMZ0021` | `missing_index`              |
| `ZMZ0022` | `duplicate_id`               |
| `ZMZ0023` | `ambiguous_id`               |
| `ZMZ0024` | `source_changed`             |
| `ZMZ0025` | `unsupported_source`         |
| `ZMZ0026` | `truncated_source`           |
| `ZMZ0027` | `io_failed`                  |
| `ZMZ0028` | `canceled`                   |
| `ZMZ0029` | `count_mismatch`             |
| `ZMZ0031` | `source_failed`              |
| `ZMZ0032` | `pair_mismatch`              |
| `ZMZ0033` | `checksum_mismatch`          |
| `ZMZ0034` | `input_decompression_failed` |

In a program they are the enum `Diagnostic.Id`, whose `description()` is the sentence in the printed report. ZMZ0030 is not used, and new ones are added at the end.
