# MGF API

Everything in `zmz.mgf`. Guide: [MGF peak lists](MGF). The [conventions](API-reference#conventions) are on the index page.

- Read: [`Reader`](#reader), [`Block`](#block), [`IndexedReader`](#indexedreader)
- Write: [`Writer`](#writer)
- Failures: [`Diagnostic`](#diagnostic)

## Reader

Reads a file forward, one block at a time.

<!-- zig: skip interface -->
```zig
pub fn init(
    allocator: std.mem.Allocator,
    input: *std.Io.Reader,
    options: Options,
) error{InvalidOptions}!Reader
pub fn deinit(self: *Reader) void

pub fn header(self: *Reader) Error!*Block
pub fn next(self: *Reader) Error!?*Block
pub fn trailer(self: *Reader) *Block
pub fn diagnostic(self: *const Reader) ?Diagnostic

pub const Options = struct {
    limits: Limits = .{},
    gzip: ?*zlib.gzip.Decompressor = null,
};
pub const Limits = struct {
    line_bytes: usize = 1024 * 1024,
    block_bytes: usize = 256 * 1024 * 1024,
    lines: usize = 16_000_000,
    header_bytes: usize = 64 * 1024 * 1024,
};
```

- **`next`** returns the next block, valid until the next call, or null at the end of the file. A block holds the lines from the end of the last one through its own `END IONS`.
- **`header`** is the lines before the first block, valid until `deinit`. It may be asked for at any time.
- **`trailer`** is the lines after the last block, empty until `next` has returned null.
- **`options.gzip`** is the decompressor whose reader is `input`, so that a report can name damage in the `.gz`.

## Block

One spectrum's lines, or the header's or the trailer's. Values are read from the text when you ask.

<!-- zig: skip interface -->
```zig
pub fn title(self: *const Block) ?[]const u8
pub fn precursors(self: *Block) PrecursorIterator
pub fn charges(self: *Block, buffer: []i32) PeakError!?[]i32
pub fn retentionTime(self: *Block) ValueError!?f64
pub fn retentionTimes(self: *Block) ?RangeIterator(f64)
pub fn scans(self: *Block) ?RangeIterator(u64)

pub fn peakCount(self: *const Block) usize
pub fn readPeaks(self: *Block, output: PeakOutput) PeakError!usize

pub fn get(self: *const Block, name: []const u8) ?[]const u8
pub fn getAll(self: *const Block, name: []const u8) ParamIterator
pub fn allParams(self: *const Block) ParamIterator
pub fn lines(self: *const Block) LineIterator
pub fn lineCount(self: *const Block) usize
pub fn diagnostic(self: *const Block) ?Diagnostic

pub const Precursor = struct { mz: f64, intensity: ?f64, charge: ?i32 };
pub const PeakOutput = struct { mz: []f64, intensity: []f64, charge: ?[]i32 = null };
pub const Line = struct {
    kind: Kind,
    text: []const u8,
    number: u64,
    offset: u64,
    pub fn key(self: Line) ?[]const u8
    pub fn value(self: Line) ?[]const u8
};
pub const Kind = enum { begin, end, blank, comment, peak, param, other };
pub fn parseCharge(text: []const u8) ValueError!i32

pub const ValueError = error{ InvalidValue, Overflow };
pub const PeakError = ValueError || error{OutputTooSmall};
```

- **`precursors`** has a `next()` that returns `ValueError!?Precursor`, one for each `PEPMASS` line. Keep the iterator in a `var`.
- **`charges`** fills `buffer` and returns the part it used, or null when there is no `CHARGE` or an empty one. Give it eight places or more: a longer list is `OutputTooSmall`.
- **`retentionTime`** is one number, in seconds. **`retentionTimes`** and **`scans`** have a `next()` that returns `ValueError!?Range(T)`, with `.start` and `.end`, equal for a single value.
- **`readPeaks`** needs slices of at least `peakCount()` places. A `charge` slice also reads the third column, 0 where there is none.
- **`get`** and **`getAll`** match keys in any case. `getAll`, `allParams`, and `lines` have a `next()` that returns `?Line`. `Line.number` counts from 1 in the file, and `Line.offset` is a byte offset.
- A value that does not parse saves a report on the block, which keeps the first one.
- `mgf.Range(T)`, `mgf.Line`, `mgf.Kind`, `mgf.Precursor`, and `mgf.PeakOutput` are the types above under shorter names.

## Writer

<!-- zig: skip interface -->
```zig
pub fn init(sink: *std.Io.Writer) Writer

pub fn param(self: *Writer, key: []const u8, value: []const u8) Error!void
pub fn begin(self: *Writer) Error!void
pub fn precursor(self: *Writer, value: Precursor) Error!void
pub fn charges(self: *Writer, values: []const i32) Error!void
pub fn retentionTime(self: *Writer, seconds: f64) Error!void
pub fn retentionTimes(self: *Writer, values: []const Block.Range(f64)) Error!void
pub fn scans(self: *Writer, values: []const Block.Range(u64)) Error!void
pub fn peaks(
    self: *Writer,
    mz: []const f64,
    intensity: []const f64,
    charge: ?[]const i32,
) Error!void
pub fn end(self: *Writer) Error!void
pub fn copy(self: *Writer, block: *const Block) Error!void
pub fn finish(self: *Writer) Error!void
pub fn diagnostic(self: *const Writer) ?Diagnostic

pub const Precursor = struct { mz: f64, intensity: ?f64 = null, charge: ?i32 = null };
pub const Error = error{ WriteFailed, InvalidValue, InvalidState, FailedState };
```

- **Order:** `param` and `charges` for the header, then for each block `begin`, its params, `peaks`, `end`, and at last `finish`, which flushes the sink. There is no `deinit`: the writer owns nothing.
- **`param`** refuses what would read back as something else (`InvalidValue`), such as a line break in a value or a key that starts with a digit.
- **`precursor`** needs an intensity to write a charge, since the charge is the third number on the line.
- **`peaks`** may be called more than once in a block. The slices must be equally long, and the numbers finite.
- **`copy`** writes a block, a header, or a trailer byte for byte as it was read. Only outside a block.
- A refused call writes nothing and the writer goes on. After `WriteFailed` every call returns `FailedState`.

## IndexedReader

<!-- zig: skip interface -->
```zig
pub fn build(
    allocator: std.mem.Allocator,
    source: Source,
    options: Options,
) Error!IndexedReader
pub fn buildWithDiagnostic(
    allocator: std.mem.Allocator,
    source: Source,
    options: Options,
    failure: *?Diagnostic,
) Error!IndexedReader
pub fn deinit(self: *IndexedReader) void

pub fn entryCount(self: *const IndexedReader) usize
pub fn at(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    position: usize,
) Error!?OwnedBlock
pub fn byTitle(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    title: []const u8,
) Error!?OwnedBlock
pub fn diagnostic(self: *const IndexedReader) ?Diagnostic

pub const Options = struct {
    records: usize = 16_000_000,
    index_bytes: usize = 1024 * 1024 * 1024,
    limits: Reader.Limits = .{},
};
pub const OwnedBlock = struct {
    block: Block,
    pub fn deinit(self: *OwnedBlock) void
};
```

- **`build`** reads the source once. `Source` is the same union as for [mzML](API-mzML#indexedreader): `.{ .file = .{ .handle = file, .io = io } }` or `.{ .bytes = slice }`.
- **`at`**, **`byTitle`** return a block of your own, read through `.block`, or null. A title of several blocks is `AmbiguousId`.

## Diagnostic

<!-- zig: skip interface -->
```zig
id: Id,
code: anyerror,
operation: Operation,
line: ?u64 = null,
offset: ?u64 = null,
detail: Detail = .none,

pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void

pub const Operation = enum { read, interpret, write, index };
pub const Field = enum { pepmass, charge, rtinseconds, scans, peak };
pub const Detail = union(enum) {
    none,
    limit: struct { name: Limit, maximum: u64, needed: ?u64 = null },
    field: Field,
};
```

`line` counts from 1, and `offset` is where that line starts in the file. The [IDs](Errors-and-diagnostics#the-ids) are the same as for mzML.
