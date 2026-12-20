# MGF peak lists

`zmz.mgf` reads and writes MGF (Mascot Generic Format), the text peak lists that search engines and spectral tools take as input. The reader keeps every line exactly as written and reads a value only when you ask for it, so a file read and written back is unchanged byte for byte, and nothing you did not ask about can fail.

MGF has no standard. Its one written definition is Matrix Science's [Mascot help page](https://www.matrixscience.com/help/data_file_help.html), and every producer adds its own keys and title forms. zmz follows that page where tools agree with it, and reads the forms tools actually write where they do not.

## The shape of a file

```text
COM=peaks from run 7          header: lines before the first block
CHARGE=2+ and 3+

BEGIN IONS                    a block: one spectrum
TITLE=run7.1034.1034.2
PEPMASS=445.12 120000         params come before the peaks
CHARGE=2+
RTINSECONDS=1834.12
120.08 3400                   one peak per line: m/z, intensity, optional charge
175.11 9100 1+
END IONS
```

- The **header** is every line before the first `BEGIN IONS`. Lines between two blocks belong to the following block as its leading lines, and lines after the last block are the **trailer**. A `KEY=value` line among a block's leading lines is one of that block's params, so `get`, `title`, `precursors`, and the other accessors see it.
- `BEGIN IONS` and `END IONS` match in any case. A UTF-8 byte-order mark at the start of the file is skipped; a UTF-16 or UTF-32 file is refused with `error.UnsupportedEncoding` rather than read as garbage.
- A line ends at LF, at CR LF, or at a lone CR (files from old Mac tools), and the last line needs no line ending.
- Inside a block each line is a **param** (`KEY=value`), a **comment** (starting with `#`, `;`, `!`, or `/`), blank, a marker, or a **peak**. Every other line inside a block counts as a peak, so a line zmz cannot read is never passed over in silence: it fails when you read the peaks.
- Outside a block a line that starts with a number (a Mascot mass-fingerprint query, or stray text) is kept as an **other** line and never read as a peak.
- Keys compare without regard to case (`title` finds `TITLE`), and keys and values are trimmed. The text as written stays in the block's bytes.

## Reading

```zig
const std = @import("std");
const mgf = @import("zmz").mgf;

pub fn main(init: std.process.Init) !void {
    const file = try std.Io.Dir.cwd().openFile(init.io, "run7.mgf", .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try mgf.Reader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();

    var mz: std.ArrayList(f64) = .empty;
    defer mz.deinit(init.gpa);
    var intensity: std.ArrayList(f64) = .empty;
    defer intensity.deinit(init.gpa);

    while (try reader.next()) |block| {
        const title = block.title() orelse "(untitled)";
        var precursors = block.precursors();
        const precursor = try precursors.next();
        try mz.resize(init.gpa, block.peakCount());
        try intensity.resize(init.gpa, block.peakCount());
        _ = try block.readPeaks(.{ .mz = mz.items, .intensity = intensity.items });
        std.debug.print("{s}: {d} peaks, precursor {?d}\n", .{ title, mz.items.len, if (precursor) |p| p.mz else null });
    }
}
```

- `next()` returns a block that stays valid until the next call. Memory holds one block and the header, whatever the size of the file.
- `header()` returns the header, and `trailer()` returns the trailer once `next()` has returned null. Both have the same accessors as a block. A key that Matrix lets the header set for every block (`CHARGE`, `TOL`, `INSTRUMENT`) is read from the header; nothing is merged into the blocks.
- `block.lines()` walks every line with its kind, text, line number, and byte offset; `get(key)`, `getAll(key)`, and `allParams()` give params from a small table kept while reading, without walking the peaks.
- A block keeps its text, that table, and where its peaks are; there is no per-line storage for peaks. The table costs 28 bytes a param line, so memory is the largest block plus 28 bytes for each of its params.

## Values on request

| Accessor | Reads | Returns |
|---|---|---|
| `title()` | `TITLE` | text |
| `precursors()` | each `PEPMASS` | precursors |
| `charges(buffer)` | `CHARGE` | charge list |
| `retentionTime()` | `RTINSECONDS` | seconds |
| `retentionTimes()` | `RTINSECONDS` | values and ranges |
| `scans()` | `SCANS` | values and ranges |
| `readPeaks(output)` | peak lines | your slices |

- **Numbers** are decimal with an optional exponent, or `NaN` and infinity in the spellings tools print (`nan`, `inf`, `Infinity`, any case). A comma inside a number (`100,5`) is refused rather than guessed at: it could be a European decimal or a thousands separator. In `RTINSECONDS` and `SCANS` a comma separates list items, so `1,234.5` there reads as two values, 1 and 234.5. Conversion is exact, bit for bit what Zig's own parser gives.
- **Charges** come in the spellings tools write: `2+`, `2-`, `+2`, `2`, `-2-` (OpenMS), `-2+` (pyteomics and Comet, for −2), `0` (GNPS, unknown), and lists such as `2+ and 3+` or `2+,3+`. A sign before the number wins.
- **PEPMASS** is `mz [intensity [charge]]`; several `PEPMASS` lines are several precursors of one chimeric spectrum.
- **Ranges** such as `SCANS=1278,1280-1284` or `RTINSECONDS=95-97` come back as start and end; a range that runs backwards or holds NaN is refused, and `retentionTime()` refuses a range, since it has no single value.
- **Empty values** (`CHARGE=`) read as absent; an empty `PEPMASS=` and a `CHARGE=` of separators only are refused.
- **Peaks** come back in file order, unsorted, as written. A peak line with only an m/z has no intensity and is refused. A third column is read as a fragment charge only when you pass a `charge` slice; anything after it is ignored.

A value that does not parse returns `error.InvalidValue` (`error.Overflow` for a finite number too large), and the block saves a diagnostic naming the line (`block.diagnostic()`). It does not stop the reader: interpreting one value is not reading the file.

## Writing

```zig
var writer = mgf.Writer.init(sink);
try writer.param("COM", "peaks from run 7");
try writer.begin();
try writer.param("TITLE", "run7.1034.1034.2");
try writer.precursor(.{ .mz = 445.12, .intensity = 1.2e5 });
try writer.charges(&.{ 2, 3 });               // CHARGE=2+ and 3+
try writer.retentionTime(1834.12);
try writer.peaks(&mz, &intensity, null);
try writer.end();
try writer.finish();
```

- Params must come before peaks in each block, as Matrix requires and as several readers assume; a param after a peak is `error.InvalidState`.
- Numbers are the shortest decimal that reads back to the same value. Charges are written `2+` and `2-`, the form Mascot defines and pyteomics, mzdata, and ProteoWizard read.
- `retentionTimes(ranges)` and `scans(ranges)` write lists of values and ranges.
- A key or value that a reader would read differently is `error.InvalidValue`: one holding a line break, a key holding `=`, either with spaces at its ends, and a key starting with a digit, a sign, a point, or a comment mark, which would read back as a peak or a comment.
- A refused call writes nothing, and the writer goes on; only a failure of the sink itself stops it.
- `copy(block)` writes a block, the header, or the trailer exactly as the reader kept it, so a filter that drops or reorders blocks changes nothing else. A copied part without a final line break gets one before anything follows it, a part that ends in a lone CR gets an LF before a part that starts with LF (the two would read as one line ending), and a byte-order mark that began the input is left out when the part is not the first thing written, since anywhere else it would read as text.

## Finding blocks

```zig
var index = try mgf.IndexedReader.build(gpa, .{ .file = .{ .handle = file, .io = io } }, .{});
defer index.deinit();
var block = (try index.byTitle(gpa, "run7.1034.1034.2")).?;
defer block.deinit();
```

`build` reads the file once and keeps each block's position and title. `at(position)` and `byTitle(title)` return a block that owns its bytes. The index holds about 40 bytes a block for titles that are fixed text around integers, and about the title's length more for others. A title that occurs more than once is `error.AmbiguousId` by title and still reachable by position. A file that changes after the index was built is `error.StaleSource`; each lookup checks before it reads and again after.

## Limits and errors

`Reader.Limits` bounds a line (1 MiB), a block and the trailer (256 MiB), the lines of any part (16 million), and the header (64 MiB); the index also bounds its blocks and bytes. A limit error names the limit.

| Input | Error |
|---|---|
| nested `BEGIN IONS` | `InvalidStructure` |
| stray `END IONS` | `InvalidStructure` |
| truncated block | `TruncatedSource` |
| limit passed | `LimitExceeded` |
| UTF-16 or UTF-32 | `UnsupportedEncoding` |
| gzip, not decompressed | `UnsupportedEncoding` |

- A `.mgf.gz` reads through the decompressor that [Reading](Reading#gzipped-files) shows, and writes through the compressor under [Writing](Writing#gzipped-output).
- A nested `BEGIN IONS` is one inside an open block; a stray `END IONS` is one outside any block.

The reader stops at the first of these, or at an allocation failure, and saves a diagnostic with the line number and byte offset (`reader.diagnostic()`), in the same `[ZMZnnnn]` format as mzML's ([Errors and diagnostics](Errors-and-diagnostics)). For a truncated block the line is the open block's `BEGIN IONS`.

## Speed

On one core, a 140 MB MGF file with 4.6 million peaks scans in 0.05 s, has every value read in 0.23 s, and copies byte for byte in 0.06 s, with peak memory under 2 MiB whatever the file size. Peak lines are found 64 bytes at a time in the input's own buffer. A number of up to 19 digits is converted in one pass, correctly rounded; a longer one, or one with a large exponent, goes to the standard library's parser and takes longer. A value from 1e-5 to below 1e16 is written without the general float formatter.

## Not supported yet

- Finding blocks by `SCANS`.
- Mascot's search parameters (`CLE`, `MODS`, `TOL`) as typed values; they are text, read with `get`.
