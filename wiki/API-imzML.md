# imzML API

Everything in `zmz.imzml`. Guide: [imzML images](imzML). Records, nodes, headers, and `DecodedArrays` are those of [`zmz.mzml`](API-mzML), and the [conventions](API-reference#conventions) are on the index page.

- Read: [`Reader`](#reader), [`IndexedReader`](#indexedreader)
- Write: [`Writer`](#writer)
- Pieces: [imaging parameters](#imaging-parameters), [`External`](#external), [`Ibd`](#ibd), [`Uuid`](#uuid), [`Diagnostic`](#diagnostic)

## Reader

Reads a pair forward: records from the document, numbers from the binary file.

<!-- zig: skip interface -->
```zig
pub fn init(
    allocator: std.mem.Allocator,
    document: *std.Io.Reader,
    binary: Ibd.Source,
    options: Options,
) error{InvalidOptions}!Reader
pub fn deinit(self: *Reader) void

pub fn readHeader(self: *Reader) Error!*const model.Header
pub fn next(self: *Reader, output: ?*DecodedArrays) Error!?model.Record
pub fn nextItem(self: *Reader, output: ?*DecodedArrays) Error!?model.Item
pub fn ibd(self: *Reader) ?*Ibd
pub fn diagnostic(self: *const Reader) ?Diagnostic

pub const Options = struct {
    reader: StreamReader.Options = .{},
    uuid: enum { check, ignore } = .check,
};
```

- **`binary`** is a source as for the mzML index, `.{ .file = .{ .handle = file, .io = io } }` or `.{ .bytes = slice }`. Both files stay open until `deinit`.
- **`readHeader`** also opens the binary file and compares the UUIDs (`PairMismatch`). The other calls do it when you have not.
- **`next`** returns the next record, valid until the next call, with its arrays in `output`. With null for `output` no array is read.
- **`ibd`** is the opened binary file, null before the header is read.
- **`options.reader`** has the limits and the `array_selector` of the document. `payload` is not used.

## IndexedReader

Finds spectra by pixel.

<!-- zig: skip interface -->
```zig
pub fn build(
    allocator: std.mem.Allocator,
    document: Source,
    binary: Source,
    options: Options,
) Error!IndexedReader
pub fn buildWithDiagnostic(
    allocator: std.mem.Allocator,
    document: Source,
    binary: Source,
    options: Options,
    failure: *?Diagnostic,
) Error!IndexedReader
pub fn deinit(self: *IndexedReader) void

pub fn len(self: *const IndexedReader) usize
pub fn header(self: *const IndexedReader) *const model.Header
pub fn bounds(self: *const IndexedReader) ?Bounds
pub fn find(self: *const IndexedReader, wanted: Position) ?usize
pub fn count(self: *const IndexedReader, wanted: Position) usize
pub fn position(self: *const IndexedReader, at: usize) ?Position
pub fn place(self: *const IndexedReader, at: usize, role: Role) ?External

pub fn read(self: *IndexedReader, at: usize, output: *DecodedArrays) Error!void
pub fn readArray(
    self: *IndexedReader,
    at: usize,
    role: Role,
    output: *DecodedArrays,
) Error!?DecodedArrays.Values
pub fn record(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    at: usize,
) Error!?owned.Record
pub fn ibd(self: *IndexedReader) *Ibd
pub fn diagnostic(self: *const IndexedReader) ?Diagnostic

pub const Options = struct {
    uuid: enum { check, ignore } = .check,
    records: usize = 4_000_000,
    index_bytes: usize = 256 * 1024 * 1024,
    reader: StreamReader.Options = .{},
};
pub const Role = enum { mz, intensity };
pub const Bounds = struct { x: [2]u32, y: [2]u32, z: ?[2]u32 };
```

- `at` is a spectrum's ordinal, from 0 in the order of the document to `len()`.
- **`find`** returns the ordinal at a position, null for none. Without a `z` it takes the lowest plane, and of several equal ones the first; **`count`** says how many there were.
- **`read`** puts the m/z array and then the intensity array into `output`. A spectrum without one of them gives the other alone, and an ordinal past the end leaves `output` empty.
- **`readArray`** reads one of the two and returns its values, null when there is none.
- **`place`** says where an array lies. Two spectra with the same place share the array.
- **`bounds`** holds the smallest and the largest value of each coordinate. **`position`** is null for a spectrum without one.
- **`record`** is the spectrum's metadata, yours to `deinit`. Its first call reads the document once more.

## Writer

Writes a pair.

<!-- zig: skip interface -->
```zig
pub fn init(
    allocator: std.mem.Allocator,
    document: *std.Io.File.Writer,
    binary: *std.Io.Writer,
    options: Options,
) (std.mem.Allocator.Error || error{InvalidOptions})!Writer
pub fn deinit(self: *Writer) void

pub fn writeHeader(self: *Writer, header: model.Header) Error!void
pub fn beginSpectra(self: *Writer, count: ?usize, processing_ref: []const u8) Error!void
pub fn writeSpectrum(
    self: *Writer,
    node: model.Node,
    groups: []const cv.Group,
    position: ?parameters.Position,
    values: []const arrays.Values,
) Error!void
pub fn finish(self: *Writer) Error!void

pub fn uuid(self: *const Writer) Uuid
pub fn diagnostic(self: *const Writer) ?Diagnostic

pub const Options = struct {
    mode: parameters.Mode = .processed,
    checksum: Ibd.ChecksumKind = .sha1,
    uuid: ?Uuid = null,
    limits: MzmlWriter.Limits = .{},
};
```

- **`document`** is a positional file writer on an empty file, `file.writer(io, &buffer)`. **`binary`** may be any writer. Flush both after `finish`.
- **`beginSpectra`** takes null for a count that is not known yet.
- **`writeSpectrum`** takes a spectrum node with one `binary_data_array` for each slice in `values`, in the same order. The groups are the header's. A null `position` leaves the node's own.
- **`finish`** closes the document and fills in the checksum: `.sha1` or `.md5`. `.sha256` is `InvalidOptions`.
- `uuid = null` draws a random one, which `writer.uuid()` returns.
- What a pair cannot hold (too few slices, a wrong number type, a second m/z array) is refused before anything is written, and the writer goes on. What the document's writer refuses, such as more spectra than declared, and a failing output stop it for good.

## Imaging parameters

Each reads one thing from a header or a record, through parameter groups, and returns null when the file does not say it.

<!-- zig: skip interface -->
```zig
pub fn uuid(header: *const model.Header) Error!?Uuid
pub fn mode(
    header: *const model.Header,
) (model.ParameterError || error{ConflictingParameter})!?Mode
pub fn checksums(
    header: *const model.Header,
) (model.ParameterError || error{MissingValue})!Checksums
pub fn image(header: *const model.Header) Error!?Image
pub fn imageOf(
    settings: model.Node,
    groups: []const cv.Group,
) (Error || error{UnexpectedElement})!Image
pub fn position(record: model.Record, groups: []const cv.Group) Error!?Position

pub const Mode = enum { continuous, processed };
pub const Position = struct { x: u32, y: u32, z: ?u32 = null };
pub const Checksums = struct {
    md5: ?[]const u8 = null,
    sha1: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};
pub const Image = struct {
    pixels_x: ?u32 = null,
    pixels_y: ?u32 = null,
    dimension_x: ?model.Number = null,
    dimension_y: ?model.Number = null,
    pixel_size_x: ?model.Number = null,
    pixel_size_y: ?model.Number = null,
};
```

- **`position`** wants x and y together, and z if there is one. x alone is `InvalidValue`.
- **`image`** reads the first `scanSettings`, **`imageOf`** the one you name. Some writers put the largest coordinate into `pixels_x` and `pixels_y`, and files older than imzML 1.1.1 may hold another quantity in `pixel_size_y`.
- **`imzml.Terms`** has the accessions: `UUID`, `CONTINUOUS`, `PROCESSED`, `IBD_MD5`, `IBD_SHA1`, `IBD_SHA256`, `EXTERNAL_BINARY_URI`, `EXTERNAL_DATA`, `EXTERNAL_OFFSET`, `EXTERNAL_ARRAY_LENGTH`, `EXTERNAL_ENCODED_LENGTH`, `POSITION_X`, `POSITION_Y`, `POSITION_Z`, `MAX_COUNT_OF_PIXELS_X`, `MAX_COUNT_OF_PIXELS_Y`, `MAX_DIMENSION_X`, `MAX_DIMENSION_Y`, `PIXEL_SIZE_X`, `PIXEL_SIZE_Y`, `INT8`, and `INT16`.

## External

Where an array lies in the binary file.

<!-- zig: skip interface -->
```zig
offset: u64,
count: u64,
encoded_length: ?u64,
storage: Storage,
compression: Compression,
role: model.ArrayRole,

pub fn read(array: model.Node, groups: []const cv.Group) Error!?External
pub fn byteLength(self: External) error{ MissingValue, LengthOverflow }!u64

pub const Storage = enum(u3) {
    int8,
    int16,
    int32,
    int64,
    float32,
    float64,
    pub fn size(self: Storage) usize
    pub fn primitive(self: Storage) model.Primitive
};
pub const Compression = enum { none, zlib };
```

**`read`** takes a `binary_data_array` node, and returns null for an array whose numbers are in the document. `storage.primitive()` is the type its values come back in: the two narrow integers become `int32`. `External.declared(array, groups)` returns each term by itself, for programs that check files.

## Ibd

The binary file by itself.

<!-- zig: skip interface -->
```zig
pub fn open(source: Source) OpenError!Ibd
pub fn uuid(self: *const Ibd) Uuid
pub fn expect(self: *Ibd, declared: Uuid) error{PairMismatch}!void
pub fn read(
    self: *Ibd,
    place: External,
    output: *DecodedArrays,
) ReadError!DecodedArrays.Values
pub fn verify(
    self: *Ibd,
    allocator: std.mem.Allocator,
    kind: ChecksumKind,
    text: []const u8,
) VerifyError!void
pub fn diagnostic(self: *const Ibd) ?Diagnostic

pub const HEADER_BYTES = 16;
pub const ChecksumKind = enum {
    md5,
    sha1,
    sha256,
    pub fn size(self: ChecksumKind) usize
};
```

- **`read`** checks the place against the file before it makes room for the array.
- **`verify`** hashes the whole file and compares it with `text`, the digest in hexadecimal as the document declares it.
- It owns nothing and has no `deinit`. Close the file yourself.

## Uuid

<!-- zig: skip interface -->
```zig
pub const Uuid = struct {
    bytes: [16]u8,
    pub fn parse(written: []const u8) error{InvalidValue}!Uuid
    pub fn text(self: Uuid) [36]u8
    pub fn eql(self: Uuid, other: Uuid) bool
    pub fn guidOrder(self: Uuid) Uuid
};
```

`parse` takes 32 hexadecimal digits in either case, with or without hyphens and braces. `text` writes hyphens and lower case, and so does `{f}`.

## Diagnostic

<!-- zig: skip interface -->
```zig
id: Id,
code: anyerror,
operation: Operation,
file: File,
record: ?RecordPosition = null,
array_position: ?usize = null,
detail: Detail = .none,

pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void

pub const File = enum { document, binary };
pub const Detail = union(enum) {
    none,
    document: MzmlDiagnostic,
    place: struct { offset: u64, needed: u64, size: u64 },
    limit: struct { name: Limit, maximum: u64, needed: ?u64 = null },
    size: struct { expected: u64, actual: u64 },
    pair: struct { declared: ?Uuid, found: Uuid, guid_order: bool = false },
};
```

`detail.document` is the whole [mzML report](API-mzML#diagnostic) of a failure in the document. `Operation` is one of `open`, `read_header`, `read_record`, `read_array`, `verify`, `build_index`, `lookup`, `write_header`, `write_record`, and `finish`.
