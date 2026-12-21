//! The forward mzML reader: header metadata, then records or items, from a byte stream.
//!
//! It borrows its input until `deinit`, and neither may be copied or moved. The header lasts until
//! `deinit`, a record or an item until the next call. The `nextDecoded...` calls decode the
//! selected arrays into the caller's `DecodedArrays`, which the end and an error leave empty.
//!
//! The first failure is final: `diagnostic()` returns it, and later reads return `FailedState`. A
//! call made while another runs, as from a selection callback, the input, or the allocator, returns
//! `InvalidState` and leaves that one unharmed.

const std = @import("std");
const model = @import("model.zig");
const DecodedArrays = @import("decoded_arrays.zig");
const Diagnostic = @import("diagnostic.zig");
const Engine = @import("internal/reader_engine.zig");

pub const StreamReader = struct {
    pub const Limits = Engine.Limits;
    pub const Payload = Engine.Payload;
    pub const ArraySelector = Engine.ArraySelector;
    pub const Selection = Engine.Selection;
    pub const Options = Engine.Options;
    pub const Error = Engine.Error;

    inner: Engine,

    pub fn init(allocator: std.mem.Allocator, input: *std.Io.Reader, options: Options) error{InvalidOptions}!StreamReader {
        return .{ .inner = try Engine.init(allocator, input, options) };
    }

    pub fn deinit(self: *StreamReader) void {
        self.inner.deinit();
        self.* = undefined;
    }

    pub fn readHeader(self: *StreamReader) Error!*const model.Header {
        return self.inner.readHeader();
    }

    pub fn nextRecord(self: *StreamReader) Error!?model.Record {
        return self.inner.nextRecord();
    }

    pub fn nextItem(self: *StreamReader) Error!?model.Item {
        return self.inner.nextItem();
    }

    pub fn nextDecodedItem(self: *StreamReader, output: *DecodedArrays) Error!?model.Item {
        return self.inner.nextDecodedItem(output);
    }

    pub fn nextDecodedRecord(self: *StreamReader, output: *DecodedArrays) Error!?model.Record {
        return self.inner.nextDecodedRecord(output);
    }

    pub fn diagnostic(self: *const StreamReader) ?Diagnostic {
        return self.inner.diagnostic();
    }

    pub fn indexTrailer(self: *const StreamReader) ?[]const model.Node {
        if (!self.inner.done or !self.inner.header.indexed or !self.inner.options.retain_index)
            return null;
        return &self.inner.index_trailer;
    }
};
