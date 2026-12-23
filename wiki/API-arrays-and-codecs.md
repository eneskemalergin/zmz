# Arrays and codecs API

The modules between Base64 text and typed numbers. They work on slices, know nothing of mzML, and can be used without it. The readers and writers call them for you; reach for them to decode an array you got some other way, or to make payload bytes yourself. Guides: [Binary arrays](Binary-arrays), [MS-Numpress](MS-Numpress), [Gzipped files](Gzipped-files).

- [`arrays`](#arrays): a whole pipeline in one call
- [Encoding](#encoding): how the types and pipelines are named
- [`numpress`](#numpress), [`zlib`](#zlib), [`zstd`](#zstd), [`base64`](#base64), [`sha1`](#sha1)
- [`zlib.gzip`](#zlibgzip): whole files

Three things hold for all of them. Input and output must not overlap (`OverlappingBuffers`). After an error your output slice holds garbage, and nothing outside it was touched. A type with `init(allocator, ...)` owns memory, is meant to be reused, and must not be copied.

## arrays

"Wire" bytes are what the Base64 text stands for: the values after their transform and compression.

<!-- zig: skip interface -->
```zig
pub const Encoder = struct {
    pub fn init(allocator: std.mem.Allocator, preset: zlib.Preset) Encoder
    pub fn deinit(self: *Encoder) void
    pub fn reset(self: *Encoder) void
    pub fn encode(
        self: *Encoder,
        comptime T: type,
        values: []const T,
        options: EncodeOptions,
    ) (EncodeError || std.mem.Allocator.Error)![]const u8
    pub fn encodeSource(
        self: *Encoder,
        source: Source,
    ) (EncodeError || std.mem.Allocator.Error)![]const u8
    pub fn compressor(self: *Encoder) std.mem.Allocator.Error!*zlib.Compressor
    pub fn zstdCompressor(self: *Encoder) std.mem.Allocator.Error!*zstd.Compressor
    pub fn compressorFor(self: *Encoder, pipeline: Pipeline) std.mem.Allocator.Error!?Compressor
};
pub const EncodeOptions = struct {
    pipeline: Pipeline = .none,
    fixed_point: ?f64 = null,
};
pub const Values = union(encoding.Primitive) {
    float32: []const f32,
    float64: []const f64,
    int32: []const i32,
    int64: []const i64,
    pub fn of(comptime T: type, values: []const T) Values
};
```

- **`Encoder`** is what the writer and the builder take. `encode` returns wire bytes that are valid until `reset` or `deinit`; with `.none` they are the bytes of `values` themselves. Its zlib and Zstandard compressors are allocated on first use, Zstandard's at 4.8 MiB.
- **`reset`** ends the life of everything returned so far and keeps the memory. Call it once a record is written, not between its arrays.
- **`fixed_point`** is required for the Linear and SLOF pipelines and refused for all others, PIC included (`UnexpectedFixedPoint`).

Decoding and encoding in buffers of your own, without an allocator:

<!-- zig: skip interface -->
```zig
pub fn decode(
    comptime T: type,
    output: []T,
    source: []const u8,
    pipeline: Pipeline,
    scratch: Scratch,
) DecodeError!void
pub fn decodeWire(
    comptime T: type,
    output: []T,
    source: []const u8,
    pipeline: Pipeline,
    transformed: []u8,
) WireDecodeError!void
pub fn decodeWireWith(
    comptime T: type,
    output: []T,
    source: []const u8,
    pipeline: Pipeline,
    transformed: []u8,
    decoder: *zstd.Decoder,
) WireDecodeError!void
pub fn encode(
    comptime T: type,
    output: []u8,
    values: []const T,
    options: EncodeOptions,
    scratch: Scratch,
    compressor: ?Compressor,
) EncodeError![]u8
pub fn encodeWire(
    comptime T: type,
    values: []const T,
    options: EncodeOptions,
    scratch: Scratch,
    compressor: ?Compressor,
) EncodeError![]const u8
pub fn wireBound(
    comptime T: type,
    count: usize,
    pipeline: Pipeline,
) error{ LengthOverflow, TypeMismatch }!usize
pub fn compressBound(pipeline: Pipeline, bound: usize) usize
pub fn unshuffle(
    comptime width: usize,
    output: []u8,
    planes: []const u8,
) error{ DecodedSizeMismatch, OverlappingBuffers }!void

pub const Scratch = struct {
    wire: []u8,
    transformed: []u8,
};
pub const Compressor = union(enum) {
    zlib: *zlib.Compressor,
    zstd: *zstd.Compressor,
};
```

- **`decode`** starts from Base64 text, **`decodeWire`** from the bytes after it. `output` has exactly as many places as the array has values (`BinaryArray.decode` also takes a longer one), and `T` is the declared type, or `f64` for MS-Numpress.
- **`Scratch.wire`** holds the bytes after Base64, needed by every pipeline but `.none`. **`Scratch.transformed`** holds the unpacked bytes of a compressed MS-Numpress or shuffled array. Pass empty slices for what a pipeline does not need.
- **`encode`** returns Base64 text, and **`encodeWire`** the bytes before it. `compressor` must fit the pipeline.
- **`decodeWireWith`** takes its Zstandard tables from a decoder that you keep, where `decodeWire` puts 26 KiB on the stack. With the pipeline `.none`, `decodeWire` may read its `source` from the start of `output`, to convert in place.
- **`wireBound`** is the most that `count` values can take before compression, and **`compressBound`** the most that a compressed stream of so many bytes can.
- **`unshuffle`** puts the bytes of [shuffled values](Binary-arrays) back together: byte `i` of value `j` is `planes[i * count + j]`.

`Source` holds values and how to encode them, for a writer that encodes while it writes:

<!-- zig: skip interface -->
```zig
pub const Source = struct {
    values: Values,
    options: EncodeOptions,
    encoder: ?*Encoder = null,

    pub fn of(
        comptime T: type,
        values: []const T,
        options: EncodeOptions,
        encoder: ?*Encoder,
    ) Source
    pub fn check(self: Source) OptionsError!void
    pub fn wireSize(self: Source) ?usize
    pub fn writeTo(self: Source, writer: *std.Io.Writer) WriteError!void
};
```

`check` gives the errors that encoding would, before anything is written, except for values that MS-Numpress cannot take. `wireSize` is null when only encoding would tell. The values stay unchanged until they are written.

## Encoding

In `zmz.mzml.model`, and what every decoded array carries:

<!-- zig: skip interface -->
```zig
pub const Encoding = struct {
    primitive: Primitive,
    pipeline: Pipeline,
    pub fn decodedPrimitive(self: Encoding) Primitive
    pub fn payloadPipeline(self: Encoding, value_count: usize, empty_text: bool) Pipeline
};
pub const Primitive = enum {
    float32,
    float64,
    int32,
    int64,
    pub fn of(comptime T: type) Primitive
    pub fn Type(comptime self: Primitive) type
    pub fn size(self: Primitive) usize
};
pub const Pipeline = enum {
    none,
    zlib,
    linear,
    pic,
    slof,
    linear_zlib,
    pic_zlib,
    slof_zlib,
    zstd,
    shuffle_zstd,
    linear_zstd,
    pic_zstd,
    slof_zstd,

    pub fn transform(self: Pipeline) ?numpress.Transform
    pub fn compression(self: Pipeline) enum { none, zlib, zstd }
    pub fn isNumpress(self: Pipeline) bool
    pub fn isShuffled(self: Pipeline) bool
    pub fn hasZlib(self: Pipeline) bool
    pub fn hasZstd(self: Pipeline) bool
};
pub const EncodingTerm = union(enum) {
    primitive: Primitive,
    compression: Pipeline,
    unsupported: enum { primitive, compression },
};
pub inline fn encodingTerm(accession: []const u8) ?EncodingTerm
```

- **`Pipeline`** is also `arrays.Pipeline`. Its names follow the order of the steps, and [Binary arrays](Binary-arrays#the-pipeline) has their accessions.
- **`decodedPrimitive`** is the type of the decoded values, `.float64` for MS-Numpress whatever the array declares.
- **`payloadPipeline`** covers a habit of some producers, who leave out the compressed stream of an empty array.
- **`encodingTerm`** says what one accession declares, null when it is not about encoding.

## numpress

<!-- zig: skip interface -->
```zig
pub const Transform = enum { linear, pic, slof };

pub fn linearFixedPointForAbsoluteError(
    input: anytype,
    max_abs_error: f64,
) error{ InvalidFixedPoint, InvalidValue, ToleranceUnattainable, ValueOutOfRange }!f64
pub fn optimalLinearFixedPoint(
    input: anytype,
) error{ InvalidFixedPoint, InvalidValue, ValueOutOfRange }!f64
pub fn optimalSlofFixedPoint(input: anytype) error{ InvalidFixedPoint, InvalidValue }!f64
pub fn validateFixedPoint(
    fixed_point: f64,
    allow_zero: bool,
) error{InvalidFixedPoint}!void

pub fn encode(
    transform: Transform,
    input: anytype,
    fixed_point: f64,
    output: []u8,
) EncodeError!usize
pub fn encodeTo(
    transform: Transform,
    input: anytype,
    fixed_point: f64,
    writer: *std.Io.Writer,
) WriteError!usize
pub fn encodedBound(
    transform: Transform,
    value_count: usize,
) error{LengthOverflow}!usize
pub fn decodeExact(
    transform: Transform,
    input: []const u8,
    output: []f64,
) DecodeError!void

pub const Decoder = struct {
    pub fn init(transform: Transform, output: []f64) Decoder
    pub fn initExact(transform: Transform, output: []f64) Decoder
    pub fn update(self: *Decoder, bytes: []const u8) Error!void
    pub fn finish(self: *Decoder) Error!usize
};
```

- `input` is a slice of `f32` or `f64`, finite and not negative (`InvalidValue`). Decoding always gives `f64`.
- **`linearFixedPointForAbsoluteError`** picks the fixed point from the largest error you accept, and is the one to use for m/z. The two `optimal...` calls give the largest that fits. PIC has none: these functions ignore the number you pass for it. Values that are all zero get 2,147,483,647 from `optimalLinearFixedPoint`.
- **`decodeExact`** needs `output` to have exactly as many places as there are values. **`Decoder`** takes a payload in pieces of any size and gives the same values and errors however it is cut; `init` allows for fewer values than places. What depends on the whole payload, such as a cut one, shows in `finish`.
- One transform at a time: `encodeLinear`, `encodePic`, and `encodeSlof` into a slice, `encodeLinearTo`, `encodePicTo`, and `encodeSlofTo` into a writer, `decodeLinear`, `decodePic`, `decodeSlof`, and their `...Exact` forms, `linearEncodedBound`, `picEncodedBound`, and `slofEncodedSize`.

## zlib

One zlib stream per array. `Preset` is `.fast`, `.even`, or `.dense`, from the fastest to the smallest.

<!-- zig: skip interface -->
```zig
pub const Preset = enum { fast, even, dense };

pub fn decompress(output: []u8, source: []const u8) DecompressError![]u8
pub fn compressBound(source_len: usize) usize

pub const Decompressor = struct {
    pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!Decompressor
    pub fn deinit(self: *Decompressor) void
    pub fn start(self: *Decompressor, source: []const u8) void
    pub fn startReader(self: *Decompressor, input: *std.Io.Reader) void
    pub fn next(self: *Decompressor, limit: usize) Error!?[]const u8
    pub fn read(self: *Decompressor, window: []u8) Error!?[]u8
};
pub const Compressor = struct {
    pub fn init(allocator: std.mem.Allocator, preset: Preset) std.mem.Allocator.Error!Compressor
    pub fn deinit(self: *Compressor) void
    pub fn compress(self: *Compressor, output: []u8, source: []const u8) CompressError![]u8
    pub fn start(self: *Compressor, output: []u8) error{OutputTooSmall}!*std.Io.Writer
    pub fn finish(self: *Compressor) error{ OutputTooSmall, InvalidState }![]u8
    pub fn startWriter(
        self: *Compressor,
        destination: *std.Io.Writer,
    ) std.Io.Writer.Error!*std.Io.Writer
    pub fn finishWriter(self: *Compressor) (std.Io.Writer.Error || error{InvalidState})!void
    pub fn cancel(self: *Compressor) void
};
```

- **`decompress`** decodes exactly one stream, checks its Adler-32, and returns the part of `output` it filled. Bytes after the stream are `TrailingInput`.
- **`Decompressor`** hands out a stream in pieces: after `start` or `startReader`, call `next` (up to `limit` bytes from its own buffer) or `read` (into yours) until null, which also means that the checksum was right.
- **`Compressor`** writes one stream per call of `compress`. For a source in pieces, `start` returns a writer for it and `finish` the stream; `startWriter` and `finishWriter` do the same into another writer. `cancel` abandons a stream.

## zlib.gzip

Whole `.gz` files, between a file and any reader or writer of the library.

<!-- zig: skip interface -->
```zig
pub const Options = struct {
    output_bytes: u64 = std.math.maxInt(u64),
};
pub const Decompressor = struct {
    pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!Self
    pub fn deinit(self: *Self) void
    pub fn startReader(self: *Self, input: *std.Io.Reader, options: Options) *std.Io.Reader
    pub fn finish(self: *Self) (Error || error{InvalidState})!void
    pub fn failure(self: *const Self) ?Error
};
pub const Compressor = struct {
    pub fn init(allocator: std.mem.Allocator, preset: Preset) std.mem.Allocator.Error!Self
    pub fn deinit(self: *Self) void
    pub fn startWriter(
        self: *Self,
        destination: *std.Io.Writer,
    ) std.Io.Writer.Error!*std.Io.Writer
    pub fn finishWriter(self: *Self) (std.Io.Writer.Error || error{InvalidState})!void
};
pub const Error = error{
    InvalidData,
    TruncatedInput,
    ChecksumMismatch,
    TrailingInput,
    LimitExceeded,
    ReadFailed,
};
```

- **`startReader`** returns the reader of the unpacked bytes, valid until the next start. Give it to a `StreamReader`, `Events`, `mgf.Reader`, or `imzml.Reader`, and pass the decompressor as `options.gzip` where there is one. A damaged file fails with `ReadFailed`, and `failure` says why.
- **`finish`** checks the rest of the file, for a program that stops before its end.
- **`startWriter`** returns the sink for a writer, and **`finishWriter`** ends the file and flushes it. Without `finishWriter` the file is cut short.
- The decompressor takes 175 KB and the compressor 430 KB, whatever the size of the file.

## zstd

One Zstandard payload per array, with the same names and errors as [zlib](#zlib):

<!-- zig: skip interface -->
```zig
pub fn decompress(output: []u8, source: []const u8) DecompressError![]u8
pub fn compressBound(source_len: usize) usize

pub const Decoder = struct {
    pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!Decoder
    pub fn deinit(self: *Decoder) void
    pub fn decode(self: *Decoder, output: []u8, source: []const u8) DecompressError![]u8
};
pub const Compressor = struct {
    pub fn init(allocator: std.mem.Allocator, preset: Preset) std.mem.Allocator.Error!Compressor
    pub fn deinit(self: *Compressor) void
    pub fn compress(self: *Compressor, output: []u8, source: []const u8) CompressError![]u8
    pub fn start(
        self: *Compressor,
        output: []u8,
        size: ?u64,
    ) error{OutputTooSmall}!*std.Io.Writer
    pub fn finish(self: *Compressor) error{ OutputTooSmall, InvalidState }![]u8
    pub fn startWriter(
        self: *Compressor,
        destination: *std.Io.Writer,
        size: ?u64,
    ) std.Io.Writer.Error!*std.Io.Writer
    pub fn finishWriter(self: *Compressor) (std.Io.Writer.Error || error{InvalidState})!void
    pub fn cancel(self: *Compressor) void
};
```

- **`decompress`** takes a whole payload and puts 26 KiB of tables on the stack. **`Decoder`** keeps them between payloads.
- **`size`**, when you pass it, goes into the frame's header and must be exactly what you then write.

## base64

Standard Base64 with padding. The decoders skip the white space that XML allows between characters.

<!-- zig: skip interface -->
```zig
pub fn encode(output: []u8, source: []const u8) EncodeError![]u8
pub fn encodedSize(source_len: usize) error{LengthOverflow}!usize
pub fn decode(output: []u8, source: []const u8) DecodeError![]u8

pub const Decoder = struct {
    pub fn init(output: []u8) Decoder
    pub fn update(self: *Decoder, text: []const u8) UpdateError!void
    pub fn take(self: *Decoder) []u8
    pub fn retarget(self: *Decoder, output: []u8) void
    pub fn pieceFor(window: usize) usize
    pub fn finish(self: *Decoder) error{ TruncatedInput, AlreadyFinished, FailedState }!Counts
};
pub const Counts = struct {
    text_bytes: usize = 0,
    significant_bytes: usize = 0,
    decoded_bytes: usize = 0,
};
```

- **`Decoder`** takes text in pieces of any size. **`take`** hands out what is decoded so far and starts over at the front of `output`, so a small window can serve a long text. `pieceFor(window)` is how much text always fits.
- **`Counts`** is also what `DecodedArrays.Array.text` holds: characters, characters that count, and the bytes they stand for.

## sha1

<!-- zig: skip interface -->
```zig
pub const Sha1 = struct {
    pub fn update(self: *Sha1, bytes: []const u8) void
    pub fn finalResult(self: *Sha1) [20]u8
};
```

The SHA-1 of the `fileChecksum`: start from `var hash: zmz.sha1.Sha1 = .{};`. It uses the CPU's SHA instructions where there are any, and gives the same digest as `std.crypto.hash.Sha1`.
