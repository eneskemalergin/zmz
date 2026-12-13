//! Reads an imzML pair forward: the document through the mzML reader, and each record's arrays
//! from the binary file.
//!
//! The reader borrows the document's input and the binary file's source until deinit; neither
//! reader may be copied or moved. Header metadata lasts until deinit, and each read invalidates
//! the record before it. The first failure sets `diagnostic()` and later reads return
//! `FailedState`. A call made while another runs, as from a selection callback, returns
//! `InvalidState` and leaves the running call unharmed.
//!
//! A record is the mzML record, unchanged; `position` reads its place in the image. The document
//! is read with its array text kept, which is empty in an imzML file, so an array's parameters
//! are complete before its values are fetched. An array with an external offset is read from the
//! binary file, and one without is decoded from its Base64 text as mzML decodes it.

const std = @import("std");
const cv = @import("../cv/source.zig");
const model = @import("../mzml/model.zig");
const StreamReader = @import("../mzml/stream_reader.zig").StreamReader;
const DecodedArrays = @import("../mzml/decoded_arrays.zig");
const Diagnostic = @import("diagnostic.zig");
const External = @import("external.zig");
const Ibd = @import("ibd.zig");
const parameters = @import("parameters.zig");

const Reader = @This();

pub const Options = struct {
    /// The document's limits and array selection, as the mzML reader takes them. `payload` is
    /// not used: array text is always kept, since it says whether an array is in the document.
    /// The selector is called with each record and array complete, parameters after the binary
    /// element included; an array it skips is read from neither file.
    reader: StreamReader.Options = .{},
    /// Whether the document's UUID must equal the binary file's first 16 bytes. Under `check` a
    /// document without the term is refused too.
    uuid: enum { check, ignore } = .check,
};

pub const Error = StreamReader.Error || Ibd.ReadError || External.Error || error{PairMismatch};

inner: StreamReader,
source: Ibd.Source,
options: Options,
binary: ?Ibd = null,
// Spectra and chromatograms returned so far, for the report of a failure.
counts: [2]usize = .{ 0, 0 },
failure: ?Diagnostic = null,
// A call is in progress. A selection callback runs inside one, and a call from it would parse
// the next record into the storage the running call still reads.
active: bool = false,

/// Checks the options without consuming input; nothing is read from either file until the first
/// read.
pub fn init(allocator: std.mem.Allocator, document: *std.Io.Reader, binary: Ibd.Source, options: Options) error{InvalidOptions}!Reader {
    var inner_options = options.reader;
    inner_options.payload = .retain;
    inner_options.array_selector = null;
    return .{ .inner = try StreamReader.init(allocator, document, inner_options), .source = binary, .options = options };
}

/// Leaves both inputs open.
pub fn deinit(self: *Reader) void {
    self.inner.deinit();
    self.* = undefined;
}

/// Reads the document's header and opens the binary file, once; repeated calls return the header
/// without reading. Under `Options.uuid = .check` the two UUIDs must be equal: a document without
/// one, or with another, is `PairMismatch`.
pub fn readHeader(self: *Reader) Error!*const model.Header {
    try self.enter();
    defer self.active = false;
    return self.openHeader();
}

fn enter(self: *Reader) error{InvalidState}!void {
    if (self.active) return error.InvalidState;
    self.active = true;
}

// The header read once, and the binary file opened and checked against it.
fn openHeader(self: *Reader) Error!*const model.Header {
    if (self.failure != null) return error.FailedState;
    const header = self.inner.readHeader() catch |err| return self.failDocument(err, .read_header);
    if (self.binary != null) return header;
    var binary = Ibd.open(self.source) catch |err| return self.fail(err, .open, .binary, .none);
    if (self.options.uuid == .check) {
        const declared = parameters.uuid(header) catch |err| return self.fail(err, .read_header, .document, .none);
        if (declared) |value| {
            binary.expect(value) catch |err| {
                self.failure = binary.diagnostic();
                return err;
            };
        } else return self.fail(error.PairMismatch, .open, .document, .{ .pair = .{ .declared = null, .found = binary.uuid() } });
    }
    self.binary = binary;
    return header;
}

/// The binary file, once the header is read: its UUID, and `verify` for a declared checksum.
pub fn ibd(self: *Reader) ?*Ibd {
    return if (self.binary) |*binary| binary else null;
}

/// Returns the next spectrum or chromatogram with its selected arrays decoded into `output`, or
/// null after the last one. A null `output` reads metadata only: no array is read from the
/// binary file, which the header read has opened. `output` holds the record's arrays in document
/// order, each with its position among them, and lasts until it is reused; the end and a failure
/// leave it empty.
pub fn next(self: *Reader, output: ?*DecodedArrays) Error!?model.Record {
    while (try self.nextItem(output)) |item| {
        if (item == .record) return item.record;
    }
    return null;
}

/// Like `next`, returning list transitions and XML between records as well, as
/// `StreamReader.nextDecodedItem` does. Only a record fills `output`.
pub fn nextItem(self: *Reader, output: ?*DecodedArrays) Error!?model.Item {
    try self.enter();
    defer self.active = false;
    // Emptied first, so that no failure below leaves another read's arrays in it.
    if (output) |arrays| {
        if (arrays.busy) return error.InvalidState;
        arrays.reset();
    }
    if (self.failure != null) return error.FailedState;
    const header = try self.openHeader();
    const item = self.inner.nextItem() catch |err| return self.failDocument(err, .read_record);
    const record = switch (item orelse return null) {
        .record => |record| record,
        else => return item,
    };
    const kind: usize = @intFromBool(record.node.kind != .spectrum);
    defer self.counts[kind] += 1;
    if (output) |arrays| self.decode(record, header.groups, arrays) catch |err| {
        if (self.failure == null) self.failure = Diagnostic.init(err, .read_array, .document, .none);
        self.failure.?.record = .of(record.node.kind, self.counts[kind]);
        return err;
    };
    return item;
}

/// Returns a copy of the first failure that outlives later reads.
pub fn diagnostic(self: *const Reader) ?Diagnostic {
    return self.failure;
}

fn decode(self: *Reader, record: model.Record, groups: []const cv.Group, output: *DecodedArrays) Error!void {
    errdefer output.reset();
    output.busy = true;
    defer output.busy = false;
    try output.snapshotRanges();
    const binary = &self.binary.?;
    // A report the binary file kept from an earlier call, such as a failed `verify`, is not this
    // record's.
    binary.failure = null;
    const selector = self.options.reader.array_selector;
    const nodes = record.binaryArrays();
    const selected = nodes.len != 0 and selected: {
        const select = (selector orelse break :selected true).select_record orelse break :selected true;
        break :selected try select(selector.?.user_data, .{ .node = record.node, .groups = groups }) == .retain;
    };
    var external = false;
    if (selected) for (nodes, 0..) |node, position| {
        errdefer |err| self.failArray(err, binary, output, position);
        if (selector) |chosen| {
            if (try chosen.select(chosen.user_data, .{ .node = node, .position = position, .groups = groups }) == .skip) continue;
        }
        const place = try External.read(node, groups) orelse {
            try output.decodeRetained(node, record.default_array_length, groups, position);
            continue;
        };
        // Two sources of values for one array cannot both be right.
        if (node.child(.binary)) |element| if (element.text) |text| {
            if (std.mem.trim(u8, text, cv.XML_WHITESPACE).len != 0) return error.InvalidStructure;
        };
        if (!external) try binary.check(.read_array);
        external = true;
        try binary.fill(place, output, position);
    };
    if (external) binary.check(.read_array) catch |err| {
        self.failure = binary.diagnostic();
        return err;
    };
    output.complete();
}

// Saves the report of an array's failure: the binary file's when it has one, the owner's limit
// when that stopped an array decoded from text, and otherwise the error alone.
fn failArray(self: *Reader, err: Error, binary: *const Ibd, output: *const DecodedArrays, position: usize) void {
    if (self.failure != null) return;
    self.failure = binary.diagnostic() orelse Diagnostic.init(err, .read_array, .document, detail: {
        const failure = output.failure orelse break :detail .none;
        break :detail switch (failure.detail) {
            .limit => |limit| .{ .limit = .{ .name = limit.name, .maximum = limit.maximum, .needed = limit.needed } },
            .size => |size| .{ .size = .{ .expected = size.expected, .actual = size.actual } },
            else => .none,
        };
    });
    self.failure.?.array_position = position;
}

fn fail(self: *Reader, err: anytype, operation: Diagnostic.Operation, file: Diagnostic.File, detail: Diagnostic.Detail) @TypeOf(err) {
    if (self.failure == null) self.failure = Diagnostic.init(err, operation, file, detail);
    return err;
}

fn failDocument(self: *Reader, err: StreamReader.Error, operation: Diagnostic.Operation) StreamReader.Error {
    // A call made while another runs leaves the mzML reader unharmed, and this one too.
    if (err == error.InvalidState) return err;
    if (self.failure == null) self.failure = if (self.inner.diagnostic()) |report|
        Diagnostic.ofDocument(report, operation)
    else
        Diagnostic.init(err, operation, .document, .none);
    return err;
}
