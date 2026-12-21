//! The XML events that every zmz reader is built on, for callers who need exact source positions or
//! their own view of the document. It checks the XML rules that reading depends on and nothing
//! about mzML: any root element, any structure.
//!
//! `Events` borrows its input until `deinit`, and neither may be copied or moved. An event's slices
//! last until the next call. Text is returned as UTF-8 in runs of at most 64 KiB, and spans count
//! source bytes. Comments, processing instructions, and the XML declaration give no event.
//!
//! The first failure is final: `diagnostic()` returns it, and later calls return `FailedState`. A
//! call made while another runs returns `InvalidState` and leaves that one unharmed.

const std = @import("std");
const zlib = @import("../binary/zlib.zig");
const xml = @import("../xml/mzml_adapter.zig");
const Diagnostic = @import("diagnostic.zig");
const model = @import("model.zig");
const schema = @import("schema.zig");

const Events = @This();

pub const Name = xml.Name;
pub const ExpandedName = xml.ExpandedName;
pub const Attribute = xml.Attribute;
pub const StartElement = xml.StartElement;
pub const EndElement = xml.EndElement;
pub const Text = xml.Text;
pub const Namespace = xml.Cursor.Namespace;
pub const Error = xml.ReadError || std.mem.Allocator.Error || error{FailedState};

pub const Event = xml.Event;

pub const Options = struct {
    attributes: usize = 64,
    attribute_bytes: usize = 1024 * 1024,
    skip_whitespace_text: bool = false,
    gzip: ?*zlib.gzip.Decompressor = null,
};

cursor: xml.Cursor,
gzip: ?*zlib.gzip.Decompressor,
active: bool = false,
done: bool = false,
failure: ?Diagnostic = null,

pub fn init(allocator: std.mem.Allocator, input: *std.Io.Reader, options: Options) error{InvalidOptions}!Events {
    var cursor = try xml.Cursor.init(allocator, input, options.attributes, options.attribute_bytes);
    cursor.skip_whitespace_text = options.skip_whitespace_text;
    return .{ .cursor = cursor, .gzip = zlib.gzip.Decompressor.behind(input, options.gzip) };
}

pub fn deinit(self: *Events) void {
    self.cursor.deinit();
    self.* = undefined;
}

pub fn next(self: *Events) Error!?Event {
    if (self.active) return error.InvalidState;
    if (self.failure != null) return error.FailedState;
    if (self.done) return null;
    self.active = true;
    defer self.active = false;
    self.cursor.advanceFragment(true) catch |err| {
        var report = Diagnostic.ofGzip(self.gzip, err, .read_event) orelse
            Diagnostic.init(err, .read_event, .xml, Diagnostic.xmlDetail(&self.cursor));
        report.location = .{ .input_event = self.cursor.offset };
        self.failure = report;
        return err;
    };
    return self.cursor.current orelse {
        self.done = true;
        return null;
    };
}

pub fn kindOf(name: Name) ?model.Kind {
    const uri = name.expanded.namespace_uri orelse return null;
    if (!std.mem.eql(u8, uri, xml.NAMESPACE) and !std.mem.eql(u8, uri, xml.NAMESPACE_1_0)) return null;
    return schema.kindOf(name.expanded.local);
}

pub fn namespaceAt(self: *const Events, position: *usize) ?Namespace {
    return self.cursor.namespaceAt(position);
}

pub fn diagnostic(self: *const Events) ?Diagnostic {
    return self.failure;
}
