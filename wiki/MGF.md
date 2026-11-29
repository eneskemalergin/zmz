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

- The **header** is every line before the first `BEGIN IONS`. Lines between two blocks belong to the following block as its leading lines, and lines after the last block are the **trailer**.
- `BEGIN IONS` and `END IONS` match in any case. A UTF-8 byte-order mark at the start of the file is skipped.
- Inside a block each line is a **param** (`KEY=value`), a **comment** (starting with `#`, `;`, `!`, or `/`), blank, a marker, or a **peak**. Every other line inside a block counts as a peak, so a line zmz cannot read is never passed over in silence: it fails when you read the peaks.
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
- `block.line(i)`, for `i` below `lineCount()`, gives each line with its kind, text, line number, and byte offset; `get(key)` and `getAll(key)` give params by key.

## Values on request

| Accessor | Reads | Returns |
|---|---|---|
| `title()` | `TITLE` | text |
| `precursors()` | each `PEPMASS` | m/z, intensity, charge |
| `charges(buffer)` | `CHARGE` | charge list |
| `retentionTime()` | `RTINSECONDS` | seconds |
| `retentionTimes()` | `RTINSECONDS` | values and ranges |
| `scans()` | `SCANS` | values and ranges |
| `readPeaks(output)` | peak lines | your slices |

- **Numbers** are decimal with an optional exponent, or `INF`, `-INF`, `NaN`. A comma decimal (`100,5`) is refused rather than misread.
- **Charges** come in every spelling tools write: `2+`, `2-`, `+2`, `2`, `-2-` (OpenMS), `-2+` (pyteomics and Comet, for −2), `0` (GNPS, unknown), and lists such as `2+ and 3+` or `2+,3+`. A sign before the number wins.
- **PEPMASS** is `mz [intensity [charge]]`; several `PEPMASS` lines are several precursors of one chimeric spectrum.
- **Ranges** such as `SCANS=1278,1280-1284` or `RTINSECONDS=95-97` come back as start and end; `retentionTime()` refuses a range, since it has no single value.
- **Empty values** (`CHARGE=`) read as absent; an empty `PEPMASS=` is refused.
- **Peaks** come back in file order, unsorted, as written. A peak line with only an m/z has no intensity and is refused. A third column is read as a fragment charge only when you pass a `charge` slice; anything after it is ignored.

A value that does not parse returns `error.InvalidValue`, and the block saves a diagnostic naming the line (`block.diagnostic()`). It does not stop the reader: interpreting one value is not reading the file.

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
- Numbers are the shortest decimal that reads back to the same value. Charges are written `2+` and `2-`, the form every reader takes.
- A key or value that a reader would read differently (one holding a line break, a key holding `=`, either with spaces at its ends) is `error.InvalidValue`.
- `copy(block)` writes a block, the header, or the trailer exactly as the reader kept it, so a filter that drops or reorders blocks changes nothing else.

## Finding blocks

```zig
var index = try mgf.IndexedReader.build(gpa, .{ .file = .{ .handle = file, .io = io } }, .{});
defer index.deinit();
var block = (try index.byTitle(gpa, "run7.1034.1034.2")).?;
defer block.deinit();
```

`build` reads the file once and keeps each block's position and title. `at(position)` and `byTitle(title)` return a block that owns its bytes. A title that occurs more than once is `error.AmbiguousId` by title and still reachable by position. A file that changes after the index was built is `error.StaleSource`.

## Limits and errors

`Reader.Limits` bounds a line (1 MiB), a block (256 MiB and 16 million lines), and the header (64 MiB); the index also bounds its blocks and bytes. A limit error names the limit.

| Input | Error |
|---|---|
| `BEGIN IONS` inside a block | `InvalidStructure` |
| `END IONS` outside a block | `InvalidStructure` |
| input ends inside a block | `TruncatedSource` |
| a limit is passed | `LimitExceeded` |

The reader stops at the first of these and saves a diagnostic with the line number and byte offset (`reader.diagnostic()`), in the same `[ZMZnnnn]` format as mzML's ([Errors and diagnostics](Errors-and-diagnostics)).

## Not supported yet

- gzip-compressed `.mgf.gz` files.
- Finding blocks by `SCANS`.
- Mascot's search parameters (`CLE`, `MODS`, `TOL`) as typed values; they are text, read with `get`.
