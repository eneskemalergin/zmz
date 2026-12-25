# mzML API

Everything in `zmz.mzml`. Signatures are the source's own, with the bodies left out; the [conventions](API-reference#conventions) that hold for all of them are on the index page.

- Read: [`StreamReader`](#streamreader), [`DecodedArrays`](#decodedarrays), [`IndexedReader`](#indexedreader), [`Events`](#events)
- What reading returns: [`Record`](#record), [`Node`](#node), [`Header`](#header), [`Item`](#item), [typed values](#typed-values), [binary arrays](#binary-arrays), [`Terms`](#terms), [`owned` copies](#owned)
- Write: [`Writer`](#writer), [`Builder`](#builder)
- Failures: [`Diagnostic`](#diagnostic)

`zmz.mzml` also holds the shared modules `cv`, `arrays`, `numpress`, `zlib`, `zstd`, `base64`, and `sha1`, which are the same as `zmz.cv` and so on, and the constant `MAX_DEPTH`, 64, the deepest nesting of elements it reads or writes.

## StreamReader

Reads a file forward, one record at a time. Guide: [Reading](Reading).

<!-- zig: skip interface -->
```zig
pub const StreamReader = struct {
    pub fn init(
        allocator: std.mem.Allocator,
        input: *std.Io.Reader,
        options: Options,
    ) error{InvalidOptions}!StreamReader
    pub fn deinit(self: *StreamReader) void

    pub fn readHeader(self: *StreamReader) Error!*const model.Header
    pub fn nextRecord(self: *StreamReader) Error!?model.Record
    pub fn nextItem(self: *StreamReader) Error!?model.Item
    pub fn nextDecodedRecord(self: *StreamReader, output: *DecodedArrays) Error!?model.Record
    pub fn nextDecodedItem(self: *StreamReader, output: *DecodedArrays) Error!?model.Item
    pub fn indexTrailer(self: *const StreamReader) ?[]const model.Node
    pub fn diagnostic(self: *const StreamReader) ?Diagnostic
};
```

- **`init`** reads nothing and allocates nothing. It borrows `input`, which needs a buffer (`InvalidOptions` without one), until `deinit`. Neither the reader nor the input may be moved.
- **`readHeader`** reads up to the first record. The header is valid until `deinit`; called again, it returns the same one. The other calls read it when you have not.
- **`nextRecord`** returns the next spectrum or chromatogram, null at the end. The record is valid until the next read call. It keeps the arrays' Base64 text under `payload = .retain`.
- **`nextItem`** returns the same records, and everything between them: list starts and ends, unfamiliar XML, the end of the run. Copy files with this one.
- **`nextDecodedRecord`**, **`nextDecodedItem`** decode the record's arrays into `output`, replacing what it held, and keep no text. A failure, an item without arrays, and the end leave `output` empty.
- **`indexTrailer`** returns the nodes after the records (`index_list`, `index_list_offset`, `file_checksum`) once the end is reached, if `retain_index` was set.

<!-- zig: skip interface -->
```zig
pub const Options = struct {
    limits: Limits = .{},
    payload: Payload = .retain,
    array_selector: ?ArraySelector = null,
    retain_index: bool = false,
    gzip: ?*zlib.gzip.Decompressor = null,
};
pub const Payload = enum { retain, skip };
pub const Limits = struct {
    attributes: usize = 64,
    attribute_bytes: usize = 1024 * 1024,
    header_bytes: usize = 32 * 1024 * 1024,
    record_bytes: usize = 256 * 1024 * 1024,
    nodes: usize = 100_000,
    list_entries: usize = 100_000,
    group_params: usize = 1_000,
    binary_text_bytes: usize = 256 * 1024 * 1024,
};
pub const ArraySelector = struct {
    user_data: ?*anyopaque = null,
    select: *const fn (?*anyopaque, Selection) model.MetadataError!Payload,
    select_record: ?*const fn (?*anyopaque, Selection) model.MetadataError!Payload = null,
};
pub const Selection = struct {
    node: model.Node,
    position: usize = 0,
    groups: []const cv.Group,
};
```

- **`payload`** rules `nextRecord` and `nextItem` only: `.skip` passes over the text of every array.
- **`array_selector`** chooses arrays before they are decoded or kept. `select_record` sees the record up to its array list, once; `select` sees each array up to its text, with its `position` in the record. Both return `.retain` or `.skip`. Their errors stop the reader. [Decode only what you need](Reading#decode-only-what-you-need) has a program.
- **`gzip`** is the decompressor whose `startReader` returned `input`: with it, the report of a damaged `.gz` names the damage, and the end of the records also checks the rest of the file.
- **`Limits`**: what each one counts is in [Limits and safety](Limits-and-safety#the-limits-you-can-set).

## DecodedArrays

Owns the numbers of one record at a time, and reuses its buffers. Make one and keep it for the whole file.

<!-- zig: skip interface -->
```zig
pub fn init(allocator: std.mem.Allocator, options: Options) DecodedArrays
pub fn deinit(self: *DecodedArrays) void
pub fn reset(self: *DecodedArrays) void

pub fn len(self: *const DecodedArrays) usize
pub fn get(self: *const DecodedArrays, position: usize) ?Array

pub fn decodeRecord(
    self: *DecodedArrays,
    record: model.Record,
    groups: []const cv.Group,
) Error!void
pub fn decodeArray(
    self: *DecodedArrays,
    node: model.Node,
    default_length: ?usize,
    groups: []const cv.Group,
) Error!Values
pub fn decodeArrayText(
    self: *DecodedArrays,
    encoding: model.Encoding,
    length: usize,
    source: anytype,
) !Values
pub fn diagnostic(self: *const DecodedArrays) ?Diagnostic

pub const Array = struct {
    source_position: usize,
    encoding: model.Encoding,
    role: ?model.ArrayRole,
    values: Values,
    text: base64.Counts,
};
pub const Values = arrays.Values;
pub const Options = struct {
    array_bytes: usize = 192 * 1024 * 1024,
    record_array_bytes: usize = 512 * 1024 * 1024,
    numpress_precision: enum { decoded, declared } = .decoded,
};
```

- **`get(i)`** counts the arrays that were decoded, from 0 to `len()`, and is null past the end. When a selector skipped some, `source_position` says which of `record.binaryArrays()` it is.
- **`Array.values`** is a union of `[]const f32`, `f64`, `i32`, and `i64`: `switch` on it, or use `inline else`. **`Array.role`** is null only after `decodeArrayText`, which never sees the array's parameters.
- The slices are valid until the next decode into the same `DecodedArrays`, or `reset`, which empties it and keeps the memory.
- **`decodeRecord`** and **`decodeArray`** decode from a record that kept its text (`nextRecord`, or an index lookup). Pass `record.default_array_length` as `default_length`. Without the text they return `PayloadNotRetained`.
- **`decodeArrayText`** is for programs on [`Events`](#events): `source` is a pointer to anything whose `next()` returns pieces of Base64 text and then null.
- **`diagnostic`** is about these three calls. When a reader does the decoding, ask the reader.
- **`numpress_precision = .declared`** returns MS-Numpress arrays declared 32-bit float as `f32`.

## IndexedReader

Finds single records by ID or position. Guide: [Indexed access](Indexed-access).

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

pub fn header(self: *const IndexedReader) *const model.Header
pub fn entryCount(self: *const IndexedReader) usize
pub fn entryAt(self: *IndexedReader, position: usize) ?Entry

pub fn byId(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    id: []const u8,
) Error!?owned.Record
pub fn at(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    kind: model.Kind,
    ordinal: usize,
) Error!?owned.Record
pub fn byIdDecoded(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    id: []const u8,
    output: *DecodedArrays,
) Error!?owned.Record
pub fn atDecoded(
    self: *IndexedReader,
    allocator: std.mem.Allocator,
    kind: model.Kind,
    ordinal: usize,
    output: *DecodedArrays,
) Error!?owned.Record
pub fn diagnostic(self: *const IndexedReader) ?Diagnostic

pub const Source = union(enum) {
    bytes: []const u8,
    file: struct { handle: std.Io.File, io: std.Io },
};
pub const Options = struct {
    policy: Policy = .open_embedded,
    records: usize = 4_000_000,
    index_bytes: usize = 256 * 1024 * 1024,
    record_span_bytes: usize = 256 * 1024 * 1024,
    tail_bytes: usize = 64 * 1024,
    reader: StreamReader.Options = .{},
};
pub const Policy = enum { rebuild, open_embedded };
pub const Entry = struct {
    kind: model.Kind,
    id: []const u8,
    ordinal: usize,
    start: u64,
    end: u64,
};
```

- **`build`** with `.open_embedded` reads the header and the file's own index; with `.rebuild` it reads the whole file once. A missing or broken index is an error and never a silent rescan. The source stays open and unchanged until `deinit`.
- **`buildWithDiagnostic`** also says why it failed. Start `failure` at null.
- **`byId`**, **`at`** return a record of your own, which outlives the index and needs `deinit`, or null when there is none. Read it through `.value`. `kind` is `.spectrum` or `.chromatogram`, and `ordinal` counts from 0 within that kind.
- **`byIdDecoded`**, **`atDecoded`** also decode its arrays into `output`.
- **`entryAt`** lists all entries, spectra first. Its `id` is valid until the next `entryAt`.
- **`header`** is valid until `deinit`. Its `observed_count`s stay 0 with an embedded index.
- **`options.reader`** applies to the header and to lookups: `payload`, `array_selector`, and limits.
- One index serves one thread. A failed lookup does not affect the next one, and each clears the last report.

## Events

The document as XML, piece by piece, without building anything. Guide: [XML events](XML-events).

<!-- zig: skip interface -->
```zig
pub fn init(
    allocator: std.mem.Allocator,
    input: *std.Io.Reader,
    options: Options,
) error{InvalidOptions}!Events
pub fn deinit(self: *Events) void
pub fn next(self: *Events) Error!?Event
pub fn namespaceAt(self: *const Events, position: *usize) ?Namespace
pub fn diagnostic(self: *const Events) ?Diagnostic
pub fn kindOf(name: Name) ?model.Kind

pub const Options = struct {
    attributes: usize = 64,
    attribute_bytes: usize = 1024 * 1024,
    skip_whitespace_text: bool = false,
    gzip: ?*zlib.gzip.Decompressor = null,
};
pub const Event = struct {
    span: struct { start: u64, end: u64 },
    data: EventData, // union(enum): .start_element, .end_element, .text
};
pub const StartElement = struct {
    name: Name,
    attributes: []const Attribute,
    empty_element_syntax: bool,
    pub fn attribute(self: StartElement, namespace_uri: ?[]const u8, local: []const u8) ?Attribute
    pub fn attributeRaw(self: StartElement, raw: []const u8) ?Attribute
};
pub const EndElement = struct { name: Name };
pub const Text = struct { bytes: []const u8 };
pub const Attribute = struct { name: Name, value: []const u8, offset: u64 };
pub const Name = struct {
    raw: []const u8,
    expanded: ExpandedName,
    pub fn eql(self: Name, namespace_uri: ?[]const u8, local: []const u8) bool
};
pub const ExpandedName = struct {
    prefix: ?[]const u8,
    local: []const u8,
    namespace_uri: ?[]const u8,
};
pub const Namespace = struct { prefix: []const u8, uri: []const u8 };
```

- **`next`** returns the next start tag, end tag, or run of text, null at the end of the document. Its slices are valid until the next call. An empty element gives a start and an end event.
- **Text** may come in several pieces: at character references, and every 64 KiB.
- **`span`** counts bytes of the file. **`kindOf`** maps a name to the `model.Kind` of an mzML element, null for others.
- **`namespaceAt`** walks the namespaces in scope: start `position` at 0. At an end event they are those of the element around it.

## Record

What a reader returns for a spectrum or a chromatogram: its node, and three of the node's attributes read out. Guide: [Metadata and parameters](Metadata-and-parameters). All of `Record` to `Terms` is in `zmz.mzml.model`.

<!-- zig: skip interface -->
```zig
pub const Record = struct {
    node: Node,
    id: []const u8,
    index: ?usize,
    default_array_length: ?usize,

    pub fn msLevel(self: Record, groups: []const cv.Group) FieldError!?i32
    pub fn polarity(
        self: Record,
        groups: []const cv.Group,
    ) (ParameterError || error{ UnexpectedElement, ConflictingParameter })!?Polarity
    pub fn representation(
        self: Record,
        groups: []const cv.Group,
    ) (ParameterError || error{ UnexpectedElement, ConflictingParameter })!?Representation
    pub fn scans(self: Record) []const Node
    pub fn precursors(self: Record) []const Node
    pub fn products(self: Record) []const Node
    pub fn binaryArrays(self: Record) []const Node
    pub fn arrays(self: Record, groups: []const cv.Group) BinaryArrayIterator
    pub fn arrayByRole(
        self: Record,
        groups: []const cv.Group,
        role: cv.Accession,
    ) LookupError!?Node
};
pub const Polarity = enum { positive, negative };
pub const Representation = enum { centroid, profile };
```

- `record.node.kind` is `.spectrum` or `.chromatogram`. **`msLevel`** and **`representation`** need a spectrum (`UnexpectedElement` otherwise); **`polarity`** takes both.
- `groups` is `header.groups`, always. Null means the file does not say.
- **`binaryArrays`** returns the nodes of the arrays, and **`arrays`** the same with type, compression, and length read out. Neither has numbers: those are in a `DecodedArrays`.
- The three fields beside `node` are copies for reading. A writer uses `node`: to change an ID, change the node's attribute.

## Node

One element of the document. Everything in a header or a record is a tree of these.

<!-- zig: skip interface -->
```zig
pub const Node = struct {
    kind: Kind,
    attributes: []const Attribute = &.{},
    params: []const cv.Entry = &.{},
    children: []const Node = &.{},
    content: ?*const Content = null,
    text: ?[]const u8 = null,
    start_offset: u64 = 0,
    content_offset: u64 = 0,
    end_offset: u64 = 0,

    pub fn attribute(self: Node, name: []const u8) ?[]const u8
    pub fn child(self: Node, kind: Kind) ?Node
    pub fn declaredCount(self: Node) cv.ValueError!?usize
    pub fn cvDeclaration(self: Node) error{UnexpectedElement}!cv.Declaration

    pub fn parameter(
        self: Node,
        groups: []const cv.Group,
        accession: cv.Accession,
    ) ParameterError!?cv.Param
    pub fn integer(
        self: Node,
        comptime T: type,
        groups: []const cv.Group,
        accession: cv.Accession,
    ) (ParameterError || cv.ValueError)!?T
    pub fn number(
        self: Node,
        groups: []const cv.Group,
        accession: cv.Accession,
    ) (ParameterError || cv.ValueError)!?Number

    pub fn scanStartTime(self: Node, groups: []const cv.Group) FieldError!?Number
    pub fn selectedIons(self: Node) error{UnexpectedElement}![]const Node
    pub fn selectedIonValues(self: Node, groups: []const cv.Group) FieldError!SelectedIon
    pub fn selectedIonFields(
        self: Node,
        groups: []const cv.Group,
    ) error{UnexpectedElement}!SelectedIonFields
    pub fn isolationWindowValues(self: Node, groups: []const cv.Group) FieldError!IsolationWindow
    pub fn isolationWindowFields(
        self: Node,
        groups: []const cv.Group,
    ) error{UnexpectedElement}!IsolationWindowFields
};
pub const Content = struct {
    pub const Item = union(enum) { params: usize, children: usize, xml: []const u8 };
    items: []const Content.Item,
};
pub const Attribute = cv.Attribute;
```

- **`parameter`** finds the one parameter with that accession on this node, through its groups. Two of them are `RepeatedParameter`. **`integer`** and **`number`** also parse its value.
- **`child(kind)`** returns the first child of a kind: `scan.child(.scan_window_list)`, `precursor.child(.isolation_window)`, `precursor.child(.activation)`. `kind.xmlName()` is the element's name in the file.
- **`scanStartTime`** needs a `.scan`, **`selectedIons`** a `.precursor`, **`selectedIonValues`** a `.selected_ion`, **`isolationWindowValues`** an `.isolation_window`. Anything else is `UnexpectedElement`.
- The two `...Fields` calls return each value with its own error, so one bad value does not hide the others.
- **`content`** is null when the parameters simply come before the children. Otherwise it says how parameters, children, and unfamiliar XML interleave, as runs whose lengths must match the slices when the node is written.
- **`text`** is an array's Base64 text, null when it was skipped. The three offsets are bytes in the file, and 0 in a node you made.

`Kind` has a member for each element of mzML 1.1 and 1.0, in snake case: `.spectrum_list`, `.scan_window`, `.binary_data_array`, `.spectrum_description`, and so on.

## Header

<!-- zig: skip interface -->
```zig
pub const Header = struct {
    document: Node,
    run: Node,
    namespace_uri: []const u8 = "http://psi.hupo.org/ms/mzml",
    groups: []const cv.Group = &.{},
    indexed: bool = false,
    spectrum_list: ?RecordList = null,
    chromatogram_list: ?RecordList = null,

    pub fn cvDeclarations(
        self: Header,
        allocator: std.mem.Allocator,
    ) (std.mem.Allocator.Error || error{UnexpectedElement})![]cv.Declaration
};
pub const RecordList = struct {
    attributes: []const Attribute,
    declared_count: ?usize,
    observed_count: usize = 0,
};
```

- **`document`** is the `mzML` element, with the file description, instruments, software, and processing below it. **`run`** is the `run` element, without its records. It is not among the children of `document`: to see every parameter of a header, walk both.
- **`spectrum_list`** and **`chromatogram_list`** are null until the reader reaches them. `declared_count` is the file's claim, and `observed_count` what has been read.
- **`cvDeclarations`** is what `cv.Resolver.init` takes. You free the slice.
- **`indexed`** says that an `indexedmzML` element surrounds the document. It does not say that the index is good. That element's own attributes are not kept; `Events` sees them.

## Item

<!-- zig: skip interface -->
```zig
pub const Item = union(enum) {
    list_start: struct { kind: Kind, list: RecordList },
    record: Record,
    xml: []const u8,
    list_end,
    run_end,
};
```

What `nextItem` returns, in the order of the file. `writer.writeItem` takes each of them.

## Typed values

<!-- zig: skip interface -->
```zig
pub const Number = struct { value: f64, parameter: cv.Param };
pub const SelectedIon = struct { mz: ?Number, charge: ?i32, intensity: ?Number };
pub const IsolationWindow = struct {
    target: ?Number,
    lower_offset: ?Number,
    upper_offset: ?Number,
};
pub const SelectedIonFields = struct {
    mz: FieldError!?Number,
    charge: FieldError!?i32,
    intensity: FieldError!?Number,
};
pub const IsolationWindowFields = struct {
    target: FieldError!?Number,
    lower_offset: FieldError!?Number,
    upper_offset: FieldError!?Number,
};
pub const ParameterError = cv.ExpansionError || error{RepeatedParameter};
pub const LookupError = ParameterError || error{RepeatedArray};
pub const FieldError = ParameterError || cv.ValueError || error{UnexpectedElement};
pub const MetadataError = FieldError || error{ ConflictingParameter, RepeatedArray };
```

A `Number` keeps the parameter it came from, so its unit is `number.parameter.unit`. Values are not converted. The offsets of an isolation window are distances from its target.

## Binary arrays

For programs that decode into buffers of their own. Most use [`DecodedArrays`](#decodedarrays) instead.

<!-- zig: skip interface -->
```zig
pub const BinaryArray = struct {
    node: Node,
    encoding: Encoding,
    length: usize,

    pub fn init(
        node: Node,
        default_length: ?usize,
        groups: []const cv.Group,
    ) (EncodingError || cv.ValueError || error{MissingAttribute})!BinaryArray
    pub fn decode(
        self: BinaryArray,
        comptime T: type,
        output: []T,
        scratch: arrays.Scratch,
    ) (arrays.DecodeError || error{PayloadNotRetained})![]T
};
pub const BinaryArrayIterator = struct {
    pub fn next(
        self: *BinaryArrayIterator,
    ) (EncodingError || cv.ValueError || error{MissingAttribute})!?BinaryArray
};
pub fn arrayRole(node: Node, groups: []const cv.Group) cv.ExpansionError!ArrayRole
pub fn arrayEncoding(node: Node, groups: []const cv.Group) EncodingError!Encoding
pub fn decodeArray(
    comptime T: type,
    output: []T,
    node: Node,
    default_length: ?usize,
    groups: []const cv.Group,
    scratch: arrays.Scratch,
) (EncodingError || cv.ValueError || arrays.DecodeError || error{
    MissingAttribute,
    PayloadNotRetained,
})![]T
pub const ArrayRole = enum { mz, intensity, time, other };
```

- **`decode`** needs the type the array declares, and `f64` for MS-Numpress (`TypeMismatch` otherwise), and an `output` of at least `length` values. It allocates nothing: [`Scratch`](API-arrays-and-codecs#arrays) is your buffer too.
- `Encoding`, `Primitive`, and `Pipeline` are described with [the codecs](API-arrays-and-codecs#encoding). `model.encodingTerm(accession)` classifies one term for programs on `Events`.

## Terms

`model.Terms` names the accessions that the helpers use, each a `cv.Accession` to pass to `parameter`, `integer`, or `number`:

| Name                         | Accession    |
| ---------------------------- | ------------ |
| `MS_LEVEL`                   | `MS:1000511` |
| `POSITIVE_SCAN`              | `MS:1000130` |
| `NEGATIVE_SCAN`              | `MS:1000129` |
| `CENTROID_SPECTRUM`          | `MS:1000127` |
| `PROFILE_SPECTRUM`           | `MS:1000128` |
| `SCAN_START_TIME`            | `MS:1000016` |
| `SELECTED_ION_MZ`            | `MS:1000744` |
| `HISTORICAL_SELECTED_ION_MZ` | `MS:1000040` |
| `CHARGE_STATE`               | `MS:1000041` |
| `PEAK_INTENSITY`             | `MS:1000042` |
| `ISOLATION_TARGET_MZ`        | `MS:1000827` |
| `ISOLATION_LOWER_OFFSET`     | `MS:1000828` |
| `ISOLATION_UPPER_OFFSET`     | `MS:1000829` |
| `MZ_ARRAY`                   | `MS:1000514` |
| `INTENSITY_ARRAY`            | `MS:1000515` |
| `TIME_ARRAY`                 | `MS:1000595` |

For any other term write the accession out: `.{ .raw = "MS:1000285" }`.

## owned

`owned.Record`, `owned.Header`, and `owned.Item` are deep copies that you keep. All three have the same shape, here with `T` for the copied type:

<!-- zig: skip interface -->
```zig
pub fn init(allocator: std.mem.Allocator, source: T, limits: Limits) Failure!@This()
pub fn deinit(self: *@This()) void
value: T,

pub const Limits = struct { bytes: usize = 256 * 1024 * 1024 };
```

Read the copy through `.value`. A record's references to parameter groups stay references, so keep an `owned.Header` with it if you will ask it for parameters. Copying brings back no array text that was skipped.

## Writer

Writes a document from front to back. Guide: [Writing](Writing).

<!-- zig: skip interface -->
```zig
pub fn init(
    allocator: std.mem.Allocator,
    sink: *std.Io.Writer,
    limits: Limits,
) error{InvalidOptions}!Writer
pub fn initIndexed(
    allocator: std.mem.Allocator,
    sink: *std.Io.Writer,
    limits: Limits,
    index_options: IndexOptions,
) (std.mem.Allocator.Error || error{InvalidOptions})!Writer
pub fn initFile(
    allocator: std.mem.Allocator,
    sink: *std.Io.File.Writer,
    limits: Limits,
    index_options: ?IndexOptions,
) (std.mem.Allocator.Error || error{InvalidOptions})!Writer
pub fn deinit(self: *Writer) void

pub fn writeHeader(self: *Writer, header: model.Header) Error!void
pub fn beginList(
    self: *Writer,
    kind: model.Kind,
    count: ?usize,
    processing_ref: []const u8,
) ListError!void
pub fn beginListWithAttributes(
    self: *Writer,
    kind: model.Kind,
    count: ?usize,
    attributes: []const model.Attribute,
) ListError!void
pub fn writeRecord(self: *Writer, node: model.Node) Error!void
pub fn writeRecordWithArrays(
    self: *Writer,
    node: model.Node,
    payloads: []const ArrayPayload,
) Error!void
pub fn writeRecordWithSelectedArrays(
    self: *Writer,
    node: model.Node,
    payloads: []const ?ArrayPayload,
) Error!void
pub fn writeItem(self: *Writer, item: model.Item) Error!void
pub fn endList(self: *Writer) Error!void
pub fn finish(self: *Writer) Error!void

pub fn outputPosition(self: *const Writer) ?u64
pub fn diagnostic(self: *const Writer) ?Diagnostic
```

- **`init`**, **`initIndexed`** write to any `std.Io.Writer`, front to back, and need exact list counts. **`initFile`** writes to an empty file at offset 0, accepts null counts, and writes an index unless `index_options` is null; for the index the file must be open for reading too.
- **`beginList`** opens `.spectrum_list` or `.chromatogram_list`, spectra first, each once at most. `processing_ref` is the ID of a `dataProcessing` in the header. **`beginListWithAttributes`** takes a source list's attributes and replaces its count.
- **`writeRecord`** writes a node with the Base64 text it holds (`PayloadNotRetained` without). **`writeRecordWithArrays`** writes one payload for each array. In **`writeRecordWithSelectedArrays`** a null keeps an array's own text.
- **`writeItem`** writes whatever `nextItem` returned.
- **`finish`** closes the document. It does not flush your sink.
- **`outputPosition`** is the number of bytes written so far, null after the output has failed.
- Records need an `id` (`MissingAttribute`) and consecutive `index` attributes from 0 (`InvalidIndex`). Parameter groups need an `id` too.
- Arguments are borrowed until the call returns, and the sink until `deinit`. After a failure every call returns `FailedState`.

<!-- zig: skip interface -->
```zig
pub const Limits = struct { nodes: usize = 100_000, text_bytes: usize = 256 * 1024 * 1024 };
pub const IndexOptions = struct {
    records: usize = std.math.maxInt(u32),
    id_bytes: usize = std.math.maxInt(u32),
    wrapper_attributes: []const model.Attribute = &.{},
};
pub const ArrayPayload = union(enum) {
    wire: []const u8,
    source: arrays.Source,
    stream: ValueStream,
};
pub const ValueStream = struct {
    primitive: std.meta.Tag(arrays.Values),
    count: usize,
    options: arrays.EncodeOptions,
    encoder: ?*arrays.Encoder = null,
    user_data: ?*anyopaque = null,
    next: *const fn (?*anyopaque) NextError!?arrays.Values,
};
pub const NextError = error{SourceFailed};
```

- **`ArrayPayload.wire`** is finished bytes, written as Base64. **`.source`** is values that the writer encodes as it writes; `Builder` makes it. **`.stream`** pulls the values from you in pieces.
- **`wrapper_attributes`** go on the `indexedmzML` element. Each needs a `namespace_uri`.

## Builder

Makes nodes, records, and array metadata, all owned by the builder until `reset` or `deinit`.

<!-- zig: skip interface -->
```zig
pub fn init(allocator: std.mem.Allocator, limits: owned.Limits) Builder
pub fn deinit(self: *Builder) void
pub fn reset(self: *Builder) void

pub fn header(self: *Builder, source: model.Header) (owned.Error || schema.Error)!model.Header
pub fn node(self: *Builder, source: model.Node) copy.Error!model.Node
pub fn list(
    self: *Builder,
    kind: model.Kind,
    children: []const model.Node,
) copy.Error!model.Node
pub fn cvDeclaration(
    self: *Builder,
    declaration: cv.Declaration,
) (copy.Error || error{InvalidOptions})!model.Node
pub fn number(self: *Builder, parameter: cv.Param, value: f64) copy.Error!cv.Param
pub fn record(
    self: *Builder,
    kind: model.Kind,
    id: []const u8,
    index: usize,
    default_length: usize,
    params: []const cv.Entry,
    children: []const model.Node,
    binary_arrays: []const Array,
) (copy.Error || error{ InvalidOptions, InvalidState })!model.Record

pub fn prepareArray(
    self: *Builder,
    comptime T: type,
    values: []const T,
    options: ArrayOptions,
    encoder: *arrays.Encoder,
) (ArrayError || error{InvalidOptions})!PreparedArray
pub fn prepareStreamArray(
    self: *Builder,
    comptime T: type,
    count: usize,
    options: ArrayOptions,
    encoder: ?*arrays.Encoder,
    user_data: ?*anyopaque,
    next: *const fn (?*anyopaque) Writer.NextError!?arrays.Values,
) (ArrayError || error{InvalidOptions})!PreparedArray
pub fn prepareArrayFrom(
    self: *Builder,
    comptime T: type,
    values: []const T,
    source: model.Node,
    groups: []const cv.Group,
    options: arrays.EncodeOptions,
    encoder: *arrays.Encoder,
) ReencodedArrayError!PreparedArray
pub fn reencoding(
    self: *Builder,
    source: model.Header,
    targets: []const model.Encoding,
) (owned.Error || schema.Error)!Reencoding

pub const ArrayOptions = struct {
    role: cv.Param,
    cv_ref: []const u8,
    encoding: arrays.EncodeOptions = .{},
    data_processing_ref: ?[]const u8 = null,
    empty_values: bool = false,
};
pub const PreparedArray = struct { array: Array, payload: Writer.ArrayPayload };
```

- **`node`** copies a node with everything below it, so that it may outlive what it was made from. **`list`** makes a list element and writes its `count`. **`number`** gives a parameter a numeric value in the spelling XML Schema wants. **`cvDeclaration`** needs `id`, `full_name`, and `uri`.
- **`record`** takes the `.array` of each prepared array, in the order in which you will pass their payloads to `writeRecordWithArrays`. `default_length` must be the length of every array that does not state one of its own, as the m/z, intensity, and time arrays do not.
- **`prepareArray`** copies the metadata and borrows `values` and `encoder` until the record is written. `role` is the array's type term with its unit, and `cv_ref` the ID of the PSI-MS declaration in the header. `empty_values` writes `value=""` on the terms for the type and the compression, as ProteoWizard does.
- **`prepareArrayFrom`** does the same with the metadata of an existing array. It replaces the declared type, which becomes `T`, the compression, and the array's own `arrayLength` if it has one. The record's `defaultArrayLength` is yours to change.
- **`reencoding`** prepares a header whose parameter groups fit new encodings, for the files where `prepareArrayFrom` returns `GroupRewriteRequired`. Its `header` is the one to write, and its `prepareArray` takes the place of `prepareArrayFrom`.
- Arrays prepared before a `reset`, or by another builder, are `InvalidState`.

## Diagnostic

Where and why a call failed, as a plain value. Guide: [Errors and diagnostics](Errors-and-diagnostics).

<!-- zig: skip interface -->
```zig
id: Id,
code: anyerror,
operation: Operation,
stage: Stage,
location: ?Location = null,
element: ?model.Kind = null,
record: ?RecordPosition = null,
array_position: ?usize = null,
detail: Detail = .none,

pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void

pub const Stage = enum { input, xml, metadata, base64, array, index, output };
pub const Location = union(enum) { input_event: u64, output_byte: u64 };
pub const RecordPosition = struct {
    kind: enum { spectrum, chromatogram },
    ordinal: usize,
};
pub const Detail = union(enum) {
    none,
    attribute: Attribute,
    xml: XmlRule,
    limit: struct { name: Limit, maximum: u64, needed: ?u64 = null },
    size: struct { expected: u64, actual: u64, unit: SizeUnit },
};
pub const SizeUnit = enum { bytes, records, arrays, index, values };
```

Print one with `{f}`. `@intFromEnum(report.id)` is the number of the [ID](Errors-and-diagnostics#the-ids), and `report.id.description()` its sentence.

- **`Operation`** is one of `read_event`, `read_header`, `read_record`, `read_item`, `decode_array`, `open_index`, `rebuild_index`, `lookup_record`, `write_header`, `open_list`, `write_record`, `write_item`, `close_list`, `finish`.
- **`XmlRule`** is one of `unexpected_end`, `mismatched_end_tag`, `unexpected_text`, `content_after_root`, `malformed_tag`, `less_than_in_attribute`, `malformed_markup`, `malformed_declaration`, `invalid_name`, `duplicate_attribute`, `unbound_prefix`, `invalid_namespace_declaration`, `unknown_entity`, `invalid_character_reference`, `invalid_character`.
- **`Limit`** has the names of the option fields that set the limits, and four without one: `depth`, `xml_declaration_bytes`, `expansion_work`, and `id_search`. The gzip limit `output_bytes` is called `decompressed_bytes` here.
