# MGF peak lists

MGF (Mascot Generic Format) is what search engines and spectral tools like to be fed: for each spectrum the ion it came from and its peaks, as plain text. `zmz.mgf` keeps every line of such a file as written and reads a value only when you ask for it. So a file read and written back is the same byte for byte, and a value that nobody asks for cannot fail.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/mgf-block-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/mgf-block-light.png">
    <img alt="Nine lines of an MGF block, each with its kind and the call that reads its value. A comment line before BEGIN IONS is kept and never interpreted. TITLE, PEPMASS, CHARGE, and RTINSECONDS are params, read by title, precursors, charges, and retentionTime. Two peak lines are read together by readPeaks." src="assets/mgf-block-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> One block, line by line. Lines between two blocks belong to the one that follows, so a filter that drops this block drops the comment above it too.</sub></p>

The format has no standard. Its one written definition is Matrix Science's [Mascot help page](https://www.matrixscience.com/help/data_file_help.html), and every producer adds keys and title forms of its own. zmz follows that page where tools agree with it, and reads what tools actually write where they do not.

## Read a file

The rest of this page uses this file, `run7.mgf`:

<!-- file: run7.mgf -->
```text
COM=peaks from run 7
CHARGE=2+ and 3+

BEGIN IONS
TITLE=run7.1033.1033
PEPMASS=620.34
RTINSECONDS=1833.3
147.11 2100
262.14 880.5
276.16 1750
END IONS

# exported 12 May
BEGIN IONS
TITLE=run7.1034.1034.2
PEPMASS=445.12 120000
CHARGE=2+
RTINSECONDS=1834.12
120.08 3400
175.11 9100 1+
END IONS
```

`Reader.next` returns one block at a time, valid until the next call. The program reads its values and its peaks:

<!-- file: read-mgf.zig -->
```zig
const std = @import("std");
const mgf = @import("zmz").mgf;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try mgf.Reader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{f}\n", .{report});
    const header = try reader.header();

    var mz: std.ArrayList(f64) = .empty;
    defer mz.deinit(init.gpa);
    var intensity: std.ArrayList(f64) = .empty;
    defer intensity.deinit(init.gpa);

    while (try reader.next()) |block| {
        errdefer if (block.diagnostic()) |report| std.debug.print("{f}\n", .{report});
        var precursors = block.precursors();
        const precursor = try precursors.next();
        // A block without a charge takes the header's.
        var storage: [8]i32 = undefined;
        const charges = try block.charges(&storage) orelse try header.charges(&storage);

        try mz.resize(init.gpa, block.peakCount());
        try intensity.resize(init.gpa, block.peakCount());
        _ = try block.readPeaks(.{ .mz = mz.items, .intensity = intensity.items });

        std.debug.print("{?s}: {d} peaks at {?d} s", .{
            block.title(), mz.items.len, try block.retentionTime(),
        });
        if (precursor) |ion| std.debug.print(", ion {d}", .{ion.mz});
        std.debug.print(", charge {any}\n", .{charges});
    }
}
```

```console
$ read-mgf run7.mgf
run7.1033.1033: 3 peaks at 1833.3 s, ion 620.34, charge { 2, 3 }
run7.1034.1034.2: 2 peaks at 1834.12 s, ion 445.12, charge { 2 }
```

- **The header** is every line before the first `BEGIN IONS`, comments included, and `reader.header()` returns it as a block without peaks. Mascot lets it set `CHARGE`, `TOL`, and `INSTRUMENT` for every block that has none of its own. zmz does not merge them in: ask the block first and the header second, as the program does.
- **The trailer** is whatever follows the last block. `reader.trailer()` holds it once `next` has returned null.
- **Memory** is one block, the header, and the trailer, whatever the size of the file.
- **A `.mgf.gz`** needs a decompressor in front of the reader ([Gzipped files](Gzipped-files)).

## Values on request

| Call                | Key           | Returns                   |
| ------------------- | ------------- | ------------------------- |
| `title()`           | `TITLE`       | text                      |
| `precursors()`      | `PEPMASS`     | an iterator of precursors |
| `charges(buffer)`   | `CHARGE`      | signed charges            |
| `retentionTime()`   | `RTINSECONDS` | seconds                   |
| `retentionTimes()`  | `RTINSECONDS` | values and ranges         |
| `scans()`           | `SCANS`       | values and ranges         |
| `readPeaks(output)` | peak lines    | the number of peaks       |
| `get(key)`          | any           | text                      |
| `getAll(key)`       | any           | its lines                 |
| `lines()`           |               | every line                |

Keys match in any case, and an absent one is `null`. So is an empty one, such as `CHARGE=`, except that `title` and `get` return the empty text and an empty `PEPMASS` is refused. What each value may look like comes from what tools write:

- **Charges:** `2+`, `+2`, `2`, `2-`, `-2-` (OpenMS), `-2+` (pyteomics and Comet, for -2), `0` (GNPS, for unknown), and lists such as `2+ and 3+` or `2+,3+`. A sign before the number wins. A list longer than your buffer is `OutputTooSmall`.
- **`PEPMASS`** is `mz [intensity [charge]]`. A chimeric spectrum has several such lines, and each is one precursor.
- **Ranges** such as `SCANS=1278,1280-1284` come back as start and end. `retentionTime` refuses a range, since it has no single value: for a file that has them, take the first item of `retentionTimes()`, whose `start` and `end` are equal when it is no range.
- **Numbers** may have an exponent, or be a NaN or an infinity in the spellings tools print. A comma inside a number is refused and not guessed at: `100,5` could be a European decimal or two values.
- **Peaks** come back in file order, not sorted. Pass a `charge` slice as well to read the third column.

## A value that does not parse

Reading a file and interpreting a value are separate steps, and they fail separately. Take a file with a decimal comma in its `PEPMASS`:

<!-- file: comma.mgf -->
```text
BEGIN IONS
TITLE=first
PEPMASS=445,12
120.08 3400
END IONS
```

```console
$ read-mgf comma.mgf
[ZMZ0013] interpret: value cannot be interpreted (InvalidValue); line=3; input_byte=23; field=pepmass
error: InvalidValue
```

The report belongs to the block, `block.diagnostic()`, and names the line. The reader itself is unharmed: a program that catches the error can go on to the next block. These do stop it:

| Input                   | Error                 |
| ----------------------- | --------------------- |
| nested `BEGIN IONS`     | `InvalidStructure`    |
| stray `END IONS`        | `InvalidStructure`    |
| block cut short         | `TruncatedSource`     |
| [limit](#limits) passed | `LimitExceeded`       |
| UTF-16 or UTF-32 mark   | `UnsupportedEncoding` |
| gzip bytes              | `UnsupportedEncoding` |

A nested `BEGIN IONS` stands inside an open block, and a stray `END IONS` outside any. The encodings are recognized by the first bytes of the file.

## Lines zmz does not know

Inside a block a line is a param (`KEY=value`), a comment (it starts with `#`, `;`, `!`, or `/`), a marker, blank, or else a peak. So a line that zmz cannot place counts as a peak and is not passed over in silence: `peakCount` counts it, and `readPeaks` fails on it with its line number. Outside a block such a line is kept as `other` and never read as a peak, since Mascot also has queries that are plain lists of masses.

`block.lines()` walks everything as written:

```zig
var lines = block.lines();
while (lines.next()) |line| switch (line.kind) {
    .comment => std.debug.print("line {d}: {s}\n", .{ line.number, line.text }),
    .param => std.debug.print("{s} is {s}\n", .{ line.key().?, line.value().? }),
    .begin, .end, .blank, .peak, .other => {},
};
```

A line ends at LF, at CR LF, or at a lone CR, which old Mac tools wrote. A UTF-8 byte-order mark at the start of the file is skipped.

## Write a file

<!-- file: write-mgf.zig -->
```zig
const std = @import("std");
const mgf = @import("zmz").mgf;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().createFile(init.io, args[1], .{ .exclusive = true });
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var output = file.writer(init.io, &buffer);

    var writer = mgf.Writer.init(&output.interface);
    try writer.param("COM", "peaks from run 8");
    try writer.begin();
    try writer.param("TITLE", "run8.77.77");
    try writer.precursor(.{ .mz = 810.79, .intensity = 1.2e5 });
    try writer.charges(&.{ 2, 3 });
    try writer.retentionTime(1834.12);
    try writer.peaks(&.{ 120.08, 175.11 }, &.{ 3400, 9100.5 }, null);
    try writer.end();
    try writer.finish(); // flushes the buffer
}
```

```console
$ write-mgf new.mgf
$ cat new.mgf
COM=peaks from run 8
BEGIN IONS
TITLE=run8.77.77
PEPMASS=810.79 120000
CHARGE=2+ and 3+
RTINSECONDS=1834.12
120.08 3400
175.11 9100.5
END IONS
```

- **Params come before peaks,** as Mascot requires and other readers assume. One after a peak is `InvalidState`.
- **Numbers are the shortest text that reads back to the same value.** NaN and infinities are refused.
- **What would read back differently is refused:** a line break in a value, `=` in a key, spaces at either end, or a key that starts like a peak or a comment. That is `InvalidValue`.
- **A refused call writes nothing,** and the writer goes on. Only a failing sink stops it.

## Filter without changing a byte

`copy` writes a block exactly as the reader kept it, comments, odd keys, and spacing included. Dropping and reordering blocks therefore changes nothing else in the file:

```zig
fn keepLate(reader: *mgf.Reader, writer: *mgf.Writer, seconds: f64) !void {
    try writer.copy(try reader.header());
    while (try reader.next()) |block| {
        const time = try block.retentionTime() orelse continue;
        if (time >= seconds) try writer.copy(block);
    }
    try writer.copy(reader.trailer());
    try writer.finish();
}
```

Parts that meet in a new place cannot run together: when a part without a final line break is followed by another, `copy` puts one between them. A file copied whole is the same byte for byte, with or without a line break at its end.

A block need not have a `PEPMASS` or an `RTINSECONDS`, and either may be broken. Decide what your filter does with such a block: this one drops it when the time is missing or `NaN`, and stops when the time cannot be read.

## Find a block by title

```zig
var index = try mgf.IndexedReader.build(allocator, .{ .file = .{ .handle = file, .io = io } }, .{});
defer index.deinit();
var found = try index.byTitle(allocator, "run7.1034.1034.2") orelse return;
defer found.deinit();
std.debug.print("{d} peaks\n", .{found.block.peakCount()});
```

`build` reads the file once and keeps each block's place and title, about 40 bytes for a title that is fixed text around numbers. `at(position)` finds a block by its position, counted from 0. Each lookup returns a block that owns its bytes.

Titles need not be unique. One that several blocks share returns `AmbiguousId`, and those blocks are still there by position. A file that changed after `build` is `StaleSource`. There is no lookup by `SCANS`.

## Limits

`Reader.Limits` bounds what one file can make the reader hold, and a limit error names the field to raise:

| Field          |    Default | Bounds            |
| -------------- | ---------: | ----------------- |
| `line_bytes`   |      1 MiB | one line          |
| `block_bytes`  |    256 MiB | one block         |
| `header_bytes` |     64 MiB | the header        |
| `lines`        | 16,000,000 | lines of one part |

The trailer is bounded like a block. Mascot's search parameters (`CLE`, `MODS`, `TOL`) are text like any other key: read them with `get`.

## Where to go next

- [Export MS2 spectra as MGF](Recipes#export-ms2-spectra-as-mgf): from mzML, with precursors and times.
- [MGF reference](API-MGF): every call and field.
- [Errors and diagnostics](Errors-and-diagnostics): how to read a report.
