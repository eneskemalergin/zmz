//! The XML that mzML needs: a cursor that reads it from a forward reader, and a writer. Neither
//! knows mzML's elements. DTDs, external entities, XML 1.1, and names that are not ASCII are
//! refused.
//!
//! The cursor puts one event at a time into `current`; what it holds is borrowed until the next,
//! and offsets count source bytes. A scan of the buffer that cannot take what it finds leaves it
//! unread for the path that reads one character at a time, so both give the same events and errors.
//! The writer checks and escapes as it writes. Its `...Trusted` functions take names from the mzML
//! writer's own tables, or ones the cursor has read. `binds` compares a namespace name once for all
//! uses of the same memory, until `forgetInput` says that the caller may have changed it.
//!
//! Nothing here limits how much a document holds, except that elements nest at most `MAX_DEPTH`
//! deep. What is quick for the few attributes and namespaces of a real document has a second way
//! for very many: repeats are found by sorting, and prefixes through hash tables. An element that
//! is kept on its own declares all namespaces in scope, or only those it uses when they are many.
//!
//! Internal. The event types, `Cursor.Namespace`, `ReadError`, `Rule`, and `MAX_DEPTH` reach
//! callers through `mzml.Events`, `Diagnostic`, and `mzml.MAX_DEPTH`.

const std = @import("std");
const builtin = @import("builtin");
const kernel = @import("kernel_options");
const base64 = @import("../binary/base64.zig");
const core = @import("../binary/core.zig");
const PositionTable = @import("../text_table.zig").PositionTable;
const overlaps = core.overlaps;

pub const NAMESPACE = "http://psi.hupo.org/ms/mzml";
pub const NAMESPACE_1_0 = "http://psi.hupo.org/schema_revision/mzML_1.0.0";
pub const XSI = "http://www.w3.org/2001/XMLSchema-instance";
pub const XMLNS_NAMESPACE = "http://www.w3.org/2000/xmlns/";
pub const XML_NAMESPACE = "http://www.w3.org/XML/1998/namespace";
pub const MAX_DEPTH = 64;
const FEW_ATTRIBUTES = 64;
const FEW_NAMESPACES = 64;
const FEW_NAMESPACE_BYTES = 4096;

pub const ReadError = error{
    InvalidXml,
    InvalidEncoding,
    UnsupportedEncoding,
    UnsupportedVersion,
    DtdForbidden,
    ReadFailed,
    LimitExceeded,
    InvalidState,
};

pub const Rule = enum {
    unexpected_end,
    mismatched_end_tag,
    unexpected_text,
    content_after_root,
    malformed_tag,
    less_than_in_attribute,
    malformed_markup,
    malformed_declaration,
    invalid_name,
    duplicate_attribute,
    unbound_prefix,
    invalid_namespace_declaration,
    unknown_entity,
    invalid_character_reference,
    invalid_character,
};

pub const InitError = error{InvalidOptions};
pub const Error = ReadError || std.mem.Allocator.Error || error{
    WrongNamespace,
    UnexpectedEnd,
};
pub const AdvanceError = ReadError || std.mem.Allocator.Error;
pub const CopyError = AdvanceError || WriterError || error{UnexpectedEnd};

pub const ExpandedName = struct {
    prefix: ?[]const u8,
    local: []const u8,
    namespace_uri: ?[]const u8,
};

pub const Name = struct {
    raw: []const u8,
    expanded: ExpandedName,

    pub fn eql(self: Name, namespace_uri: ?[]const u8, local: []const u8) bool {
        const expanded = self.expanded;
        if (!optionalSliceEql(expanded.namespace_uri, namespace_uri)) return false;
        return std.mem.eql(u8, expanded.local, local);
    }
};

pub const Attribute = struct {
    name: Name,
    value: []const u8,
    offset: u64,
};

pub const StartElement = struct {
    name: Name,
    attributes: []const Attribute,
    empty_element_syntax: bool,

    pub fn attribute(self: StartElement, namespace_uri: ?[]const u8, local: []const u8) ?Attribute {
        for (self.attributes) |attribute_value| {
            if (attribute_value.name.eql(namespace_uri, local)) return attribute_value;
        }
        return null;
    }

    pub fn attributeRaw(self: StartElement, raw: []const u8) ?Attribute {
        for (self.attributes) |attribute_value| {
            if (std.mem.eql(u8, attribute_value.name.raw, raw)) return attribute_value;
        }
        return null;
    }
};

pub const EndElement = struct {
    name: Name,
};

pub const Text = struct {
    bytes: []const u8,
};

pub const Event = struct {
    span: struct { start: u64, end: u64 },
    data: EventData,
};

pub const Ancestors = struct {
    depth: usize,
    names: usize,
    namespace_bytes: usize,
    bindings: usize,
    encoding: Encoding,
    mzml_namespace: []const u8,
    pending_empty: bool,
};

pub const PlainElement = struct {
    name: []const u8,
    attributes: []const PlainElement.Attribute,

    pub const Attribute = struct { name: []const u8, slot: usize };
};

pub const Cursor = struct {
    pub const Namespace = struct { prefix: []const u8, uri: []const u8 };

    allocator: std.mem.Allocator,
    source: Source,
    current: ?Event = null,
    offset: u64 = 0,
    document_started: bool = false,
    document_ended: bool = false,
    root_closed: bool = false,
    depth: usize = 0,
    in_cdata: bool = false,
    cdata_brackets: u2 = 0,
    normal_text_brackets: u2 = 0,
    mzml_namespace: []const u8 = NAMESPACE,
    frames: [MAX_DEPTH]Frame = undefined,
    pending_empty: bool = false,
    event_bytes: std.ArrayList(u8) = .empty,
    text_bytes: std.ArrayList(u8) = .empty,
    declaration_bytes: std.ArrayList(u8) = .empty,
    attribute_ranges: std.ArrayList(AttributeRange) = .empty,
    namespace_declarations: std.ArrayList(NamespaceDeclaration) = .empty,
    attributes: std.ArrayList(Attribute) = .empty,
    openings: [8]Opening = @splat(.of("id=\"            ".*, 4)),
    open_names: std.ArrayList(u8) = .empty,
    namespaces: Namespaces = .{},
    default_namespace: ?[]const u8 = null,
    mzml_is_default: bool = false,
    additional_namespaces: ?bool = null,
    namespace_scope: u64 = 0,
    used_namespaces: std.ArrayList(u32) = .empty,
    declarations: std.ArrayList(u8) = .empty,
    declarations_scope: ?u64 = null,
    skip_whitespace_text: bool = false,
    text_pieces: bool = false,
    chunk_used: usize = 0,
    failure: ?Error = null,
    too_deep: bool = false,
    xml_rule: ?Rule = null,
    failure_offset: ?u64 = null,
    declaration_start: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, input: *std.Io.Reader) InitError!Cursor {
        if (input.buffer.len == 0 and input.vtable != std.Io.Reader.ending.vtable) return error.InvalidOptions;
        return .{ .allocator = allocator, .source = .{ .reader = input } };
    }

    pub fn deinit(self: *Cursor) void {
        self.event_bytes.deinit(self.allocator);
        self.text_bytes.deinit(self.allocator);
        self.declaration_bytes.deinit(self.allocator);
        self.attribute_ranges.deinit(self.allocator);
        self.namespace_declarations.deinit(self.allocator);
        self.attributes.deinit(self.allocator);
        self.open_names.deinit(self.allocator);
        self.namespaces.deinit(self.allocator);
        self.used_namespaces.deinit(self.allocator);
        self.declarations.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn reset(self: *Cursor, input: *std.Io.Reader) void {
        self.source = .{ .reader = input };
        self.resetState(false);
    }

    pub fn detachFragment(self: *Cursor) void {
        self.source = .{ .reader = null };
        self.resetState(true);
    }

    pub fn ancestors(self: *const Cursor) Ancestors {
        return .{
            .depth = self.depth,
            .names = self.open_names.items.len,
            .namespace_bytes = self.namespaces.bytes.items.len,
            .bindings = self.namespaces.bindings.items.len,
            .encoding = self.source.encoding,
            .mzml_namespace = self.mzml_namespace,
            .pending_empty = self.pending_empty,
        };
    }

    pub fn resetToAncestors(self: *Cursor, input: *std.Io.Reader, saved: Ancestors, prefix_length: usize) void {
        self.source = .{ .reader = input, .detected = true, .encoding = saved.encoding, .position = prefix_length };
        self.resetState(true);
        self.offset = prefix_length;
        self.document_started = true;
        self.depth = saved.depth;
        self.open_names.items = self.open_names.allocatedSlice()[0..saved.names];
        self.namespaces.cutTo(saved.bindings, saved.namespace_bytes);
        self.mzml_namespace = saved.mzml_namespace;
        self.scopeChanged();
        self.pending_empty = saved.pending_empty;
    }

    pub fn advance(self: *Cursor, text: bool) Error!void {
        return self.advanceInner(text, true);
    }

    pub fn advanceFragment(self: *Cursor, text: bool) AdvanceError!void {
        return self.advanceInner(text, false);
    }

    pub fn isMzml(self: *const Cursor, name: *const ExpandedName) bool {
        if (name.prefix == null) return self.mzml_is_default;
        return std.mem.eql(u8, name.namespace_uri orelse "", self.mzml_namespace);
    }

    pub fn hasAdditionalNamespaces(self: *Cursor) bool {
        if (self.additional_namespaces) |value| return value;
        for (0..self.namespaces.bindings.items.len) |i| {
            const prefix = self.namespaces.text(.prefix, i);
            const uri = self.namespaces.text(.uri, i);
            if (prefix.len == 0 and std.mem.eql(u8, uri, self.mzml_namespace)) continue;
            if (std.mem.eql(u8, prefix, "xsi") and std.mem.eql(u8, uri, XSI)) continue;
            if (std.mem.eql(u8, prefix, "xml") and std.mem.eql(u8, uri, XML_NAMESPACE)) continue;
            self.additional_namespaces = true;
            return true;
        }
        self.additional_namespaces = false;
        return false;
    }

    pub fn namespaceAt(self: *const Cursor, position: *usize) ?Namespace {
        while (position.* < self.namespaces.bindings.items.len) {
            const index = position.*;
            position.* += 1;
            const prefix = self.namespaces.text(.prefix, index);
            if (self.namespaces.bindings.items[index].shadowed or std.mem.eql(u8, prefix, "xml")) continue;
            return .{ .prefix = prefix, .uri = self.namespaces.text(.uri, index) };
        }
        return null;
    }

    pub fn namespacesAreMany(self: *const Cursor) bool {
        return self.namespaces.bindings.items.len > FEW_NAMESPACES;
    }

    pub fn namespacesOf(self: *Cursor, start: *const StartElement) error{OutOfMemory}![]const u32 {
        const all = self.namespaces.bindings.items.len;
        const many = self.namespacesAreMany();
        self.forgetUses();
        if (many) try self.usePrefix("", all);
        for (if (many) self.outerNamespaces() else 0..all) |index| {
            if (!self.namespaces.bindings.items[index].shadowed) try self.use(index);
        }
        if (many) try self.useNames(start, all);
        return self.used_namespaces.items;
    }

    pub fn namespaceOf(self: *const Cursor, index: usize) struct { prefix: []const u8, uri: []const u8, serial: u64 } {
        return .{
            .prefix = self.namespaces.text(.prefix, index),
            .uri = self.namespaces.text(.uri, index),
            .serial = self.namespaces.bindings.items[index].serial,
        };
    }

    pub fn findNamespace(self: *const Cursor, prefix: []const u8) ?usize {
        return self.namespaces.find(.prefix, prefix);
    }

    pub fn outerNamespaces(self: *const Cursor) usize {
        return self.frames[self.depth - 1].binding_start;
    }

    fn forgetUses(self: *Cursor) void {
        self.used_namespaces.clearRetainingCapacity();
        self.namespaces.uses += 1;
    }

    fn useNames(self: *Cursor, start: *const StartElement, outer: usize) error{OutOfMemory}!void {
        if (start.name.expanded.prefix) |prefix| try self.usePrefix(prefix, outer);
        for (start.attributes) |*attribute| {
            if (attribute.name.expanded.prefix) |prefix| try self.usePrefix(prefix, outer);
            try self.useValue(attribute.value, outer);
        }
    }

    fn useValue(self: *Cursor, value: []const u8, outer: usize) error{OutOfMemory}!void {
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, value, from, ':')) |colon| : (from = colon + 1) {
            var start = colon;
            while (start > from and isAsciiNameChar(value[start - 1])) start -= 1;
            try self.usePrefix(value[start..colon], outer);
        }
    }

    fn usePrefix(self: *Cursor, prefix: []const u8, outer: usize) error{OutOfMemory}!void {
        const index = self.namespaces.find(.prefix, prefix) orelse return;
        if (index < outer) try self.use(index);
    }

    fn use(self: *Cursor, index: usize) error{OutOfMemory}!void {
        const binding = &self.namespaces.bindings.items[index];
        if (binding.used == self.namespaces.uses or std.mem.eql(u8, self.namespaces.text(.prefix, index), "xml")) return;
        try self.used_namespaces.append(self.allocator, @intCast(index));
        binding.used = self.namespaces.uses;
    }

    pub fn copyElement(self: *Cursor, output: *std.Io.Writer.Allocating) CopyError!void {
        const name_end = "<".len + self.current.?.data.start_element.name.raw.len;
        const outer = self.outerNamespaces();
        const many = self.namespacesAreMany() or self.namespaces.bytes.items.len > FEW_NAMESPACE_BYTES;
        self.forgetUses();
        if (!many and self.declarations_scope != self.namespace_scope) {
            for (0..outer) |index| if (!self.namespaces.bindings.items[index].shadowed) try self.use(index);
            try self.declareUsed();
            self.declarations_scope = self.namespace_scope;
        }
        var writer = Writer.init(self.allocator, &output.writer, .{ .fragment = true });
        defer writer.deinit();
        try self.writeElementUsing(&writer, if (many) outer else null);
        if (many) {
            self.declarations_scope = null;
            try self.declareUsed();
        }
        if (self.declarations.items.len == 0) return;
        var bytes = output.toArrayList();
        defer output.* = .fromArrayList(output.allocator, &bytes);
        try bytes.insertSlice(output.allocator, name_end, self.declarations.items);
    }

    fn declareUsed(self: *Cursor) CopyError!void {
        var output: std.Io.Writer.Allocating = .fromArrayList(self.allocator, &self.declarations);
        defer self.declarations = output.toArrayList();
        output.clearRetainingCapacity();
        var writer = Writer.init(self.allocator, &output.writer, .{ .fragment = true });
        defer writer.deinit();
        for (self.used_namespaces.items) |index| {
            const used = self.namespaceOf(index);
            try writer.writeNamespace(used.prefix, used.uri);
        }
    }

    pub fn writeElement(self: *Cursor, output: *Writer) CopyError!void {
        return self.writeElementUsing(output, null);
    }

    fn writeElementUsing(self: *Cursor, output: *Writer, outer: ?usize) CopyError!void {
        std.debug.assert(self.current.?.data == .start_element);
        const outside = self.depth - 1;
        if (outer) |count| try self.usePrefix("", count);
        while (self.current) |*event| {
            switch (event.data) {
                .start_element => |*start| {
                    try output.startElementTrusted(start.name.raw);
                    var position = self.frames[self.depth - 1].binding_start;
                    while (self.namespaceAt(&position)) |declared| try output.scope(declared.prefix, declared.uri);
                    if (!output.fragment and self.depth == outside + 1 and self.namespaces.find(.prefix, "") == null)
                        try output.scope("", "");
                    if (outer) |count| try self.useNames(start, count);
                    for (start.attributes) |*attribute| try output.attributeTrusted(attribute.name.raw, attribute.value, false);
                },
                .end_element => {
                    try output.endElement();
                    if (self.depth == outside) return;
                },
                .text => |*text| {
                    if (outer) |count| try self.useValue(text.bytes, count);
                    try output.text(text.bytes);
                },
            }
            try self.advanceFragment(true);
        }
        return error.UnexpectedEnd;
    }

    pub fn closeEmpty(self: *Cursor) void {
        std.debug.assert(self.pending_empty and self.depth != 0);
        self.pending_empty = false;
        self.popFrame(&self.frames[self.depth - 1]);
    }

    pub fn takePlainElement(self: *Cursor, comptime shapes: []const PlainElement, values: []?[]const u8) ?usize {
        if (self.pending_empty or self.in_cdata or self.chunk_used != 0 or self.source.borrowed_len != 0) return null;
        if (self.depth == 0 or self.depth == MAX_DEPTH or !self.source.bytesAreCharacters()) return null;
        const reader = self.source.reader orelse return null;
        const bytes = reader.buffered();
        const opening = whitespaceRun(bytes[0..@min(bytes.len, TEXT_CHUNK_BYTES)]);
        if (opening == bytes.len or bytes[opening] != '<') return null;
        inline for (shapes, 0..) |shape, i| {
            if (bytes.len - opening > shape.name.len and std.mem.eql(u8, bytes[opening + 1 ..][0..shape.name.len], shape.name)) {
                const taken = plainAttributes(shape.attributes, bytes, opening + 1 + shape.name.len, values) orelse return null;
                if (!self.mzml_is_default) return null;
                const end = std.math.add(u64, self.source.position, taken) catch return null;
                self.current = null;
                self.offset = self.source.position + opening;
                self.normal_text_brackets = 0;
                reader.toss(taken);
                self.source.position = end;
                return i;
            }
        }
        return null;
    }

    pub fn skipElement(self: *Cursor) (AdvanceError || error{UnexpectedEnd})!void {
        std.debug.assert(self.current.?.data == .start_element);
        const outside = self.depth - 1;
        while (self.current) |event| {
            if (event.data == .end_element and self.depth == outside) return;
            try self.advanceFragment(true);
        }
        return error.UnexpectedEnd;
    }

    fn resetState(self: *Cursor, keep_ancestors: bool) void {
        self.failure = null;
        self.too_deep = false;
        self.xml_rule = null;
        self.failure_offset = null;
        self.current = null;
        self.offset = 0;
        self.document_started = false;
        self.document_ended = false;
        self.root_closed = false;
        self.depth = 0;
        self.in_cdata = false;
        self.cdata_brackets = 0;
        self.normal_text_brackets = 0;
        self.chunk_used = 0;
        self.mzml_namespace = NAMESPACE;
        self.pending_empty = false;
        self.event_bytes.clearRetainingCapacity();
        self.text_bytes.clearRetainingCapacity();
        self.declaration_bytes.clearRetainingCapacity();
        self.attribute_ranges.clearRetainingCapacity();
        self.namespace_declarations.clearRetainingCapacity();
        self.attributes.clearRetainingCapacity();
        if (!keep_ancestors) {
            self.open_names.clearRetainingCapacity();
            self.namespaces.truncate(0);
        }
        self.scopeChanged();
    }

    fn advanceInner(
        self: *Cursor,
        text: bool,
        comptime mzml_root: bool,
    ) (if (mzml_root) Error else AdvanceError)!void {
        errdefer |err| self.failure = err;
        self.current = null;
        const ended_before = self.document_ended;
        while (true) {
            const produced = self.nextEvent(!text or self.skip_whitespace_text) catch |err| {
                self.offset = self.failedAt(err);
                if (err == error.EndOfStream) self.xml_rule = .unexpected_end;
                return switch (err) {
                    error.EndOfStream => error.InvalidXml,
                    else => |other| other,
                };
            };
            if (!produced) {
                self.current = null;
                self.offset = self.source.currentOffset();
                if (mzml_root and ended_before) return error.UnexpectedEnd;
                return;
            }
            const event = &self.current.?;
            self.offset = event.span.start;
            switch (event.data) {
                .start_element => |*start| {
                    if (mzml_root and self.depth == 1) try self.adoptBareRoot(&start.name);
                    if (self.depth == 1 and optionalSliceEql(start.name.expanded.namespace_uri, NAMESPACE_1_0)) {
                        self.mzml_namespace = NAMESPACE_1_0;
                        self.scopeChanged();
                    }
                    if (mzml_root and self.depth == 1 and
                        !optionalSliceEql(start.name.expanded.namespace_uri, self.mzml_namespace))
                    {
                        self.current = null;
                        return error.WrongNamespace;
                    }
                    return;
                },
                .end_element => return,
                .text => |value| {
                    if (text and self.depth != 0) {
                        if (!self.skip_whitespace_text or !isXmlWhitespaceRun(value.bytes) or self.textGoesOn()) return;
                    } else if (!isXmlWhitespaceRun(value.bytes)) {
                        self.current = null;
                        self.xml_rule = .unexpected_text;
                        return error.InvalidXml;
                    }
                    self.current = null;
                },
            }
        }
    }

    fn skipBufferedWhitespace(self: *Cursor) void {
        if (!self.source.bytesAreCharacters()) return;
        const reader = self.source.reader orelse return;
        const bytes = reader.buffered();
        const bound = @min(bytes.len, TEXT_CHUNK_BYTES);
        const length = whitespaceRun(bytes[0..bound]);
        if (length == 0 or length == bound or bytes[length] != '<') return;
        const end = std.math.add(u64, self.source.position, length) catch return;
        reader.toss(length);
        self.source.position = end;
        self.normal_text_brackets = 0;
    }

    fn nextEvent(self: *Cursor, ignore_whitespace: bool) ParserError!bool {
        try self.source.commitBorrowed();
        self.text_bytes.clearRetainingCapacity();
        if (self.document_ended) return false;
        if (!self.document_started) {
            try self.prepareDocument();
            self.document_started = true;
        }

        if (self.pending_empty) {
            self.pending_empty = false;
            const end = self.frames[self.depth - 1].opening_end;
            try self.closeElement(end, end, end);
            return true;
        }
        if (self.chunk_used != 0) {
            const closes = if (try self.source.peekSingleByte()) |bytes|
                bytes[0] == '<'
            else if (try self.source.peekCodepoint()) |next| next.value == '<' else true;
            if (closes) {
                self.endTextChunk();
                return true;
            }
        }

        while (true) {
            if (self.in_cdata) {
                if (try self.readCdataText()) return true;
                continue;
            }
            if (ignore_whitespace) self.skipBufferedWhitespace();
            var buffered_text = false;
            if (self.source.bytesAreCharacters()) if (self.source.reader) |reader| {
                const bytes = reader.buffered();
                if (bytes.len >= 2 and bytes[0] == '<' and (isAsciiNameStart(bytes[1]) or bytes[1] == '/')) {
                    const opening_start = self.source.position;
                    self.normal_text_brackets = 0;
                    if (bytes[1] == '/') {
                        reader.toss(2);
                        try self.source.addPosition(2);
                        self.source.last_start = opening_start + 1;
                        try self.readEndElement(opening_start);
                        return true;
                    }
                    reader.toss(1);
                    try self.source.addPosition(1);
                    self.source.last_start = opening_start;
                    if (!try self.readBufferedStartElement(opening_start)) try self.readStartElement(opening_start);
                    return true;
                }
                buffered_text = bytes.len != 0 and bytes[0] != '<';
            };
            const first: u21 = if (buffered_text) 0 else (try self.source.peekCodepoint() orelse {
                if (!self.root_closed) return self.malformed(.unexpected_end);
                self.document_ended = true;
                return false;
            }).value;
            if (buffered_text or first != '<') {
                if (try self.readScalarText()) return true;
                continue;
            }
            self.normal_text_brackets = 0;

            const opening = try self.requiredCodepoint();
            if (try self.readBufferedStartElement(opening.start)) return true;
            const marker = try self.requiredCodepoint();
            switch (marker.value) {
                '/' => {
                    try self.readEndElement(opening.start);
                    return true;
                },
                '?' => {
                    try self.readProcessingInstruction(false);
                    continue;
                },
                '!' => {
                    const declaration_marker = try self.requiredCodepoint();
                    if (declaration_marker.value == '-') {
                        const second_dash = try self.requiredCodepoint();
                        if (second_dash.value != '-') return self.malformed(.malformed_markup);
                        try self.readComment();
                        continue;
                    }
                    if (declaration_marker.value == '[') {
                        try self.readCdataStart(opening.start);
                        continue;
                    }
                    return error.DtdForbidden;
                },
                else => {
                    try self.source.unread(marker);
                    try self.readStartElement(opening.start);
                    return true;
                },
            }
        }
    }

    fn prepareDocument(self: *Cursor) ParserError!void {
        const first = try self.source.peekCodepoint() orelse return;
        if (first.value != '<') return;

        const opening = try self.requiredCodepoint();
        const marker = try self.source.peekCodepoint();
        if (marker == null or marker.?.value != '?') return self.source.unread(opening);
        _ = try self.requiredCodepoint();
        try self.readProcessingInstruction(true);
    }

    fn skipLineFeed(self: *Cursor) AdvanceError!void {
        const next = try self.source.peekCodepoint() orelse return;
        if (next.value == '\n') _ = try self.requiredCodepoint();
    }

    fn requiredCodepoint(self: *Cursor) AdvanceError!Codepoint {
        return self.source.readCodepoint() catch |err| switch (err) {
            error.EndOfStream => self.malformed(.unexpected_end),
            else => |other| other,
        };
    }

    fn appendCodepoint(self: *Cursor, value: u21) AdvanceError!void {
        var encoded: [4]u8 = undefined;
        try self.event_bytes.appendSlice(self.allocator, encodeChar(value, &encoded) orelse return self.malformed(.invalid_character));
    }

    fn appendTextCodepoint(self: *Cursor, value: u21) AdvanceError!void {
        var encoded: [4]u8 = undefined;
        const bytes = encodeChar(value, &encoded) orelse return self.malformed(.invalid_character);
        try self.appendText(bytes);
    }

    fn appendText(self: *Cursor, bytes: []const u8) error{OutOfMemory}!void {
        std.debug.assert(bytes.len <= self.textRoom());
        if (bytes.len > self.text_bytes.capacity - self.text_bytes.items.len) try self.growText(bytes.len);
        self.text_bytes.appendSliceAssumeCapacity(bytes);
    }

    noinline fn growText(self: *Cursor, more: usize) error{OutOfMemory}!void {
        const needed = self.text_bytes.items.len + more;
        try self.text_bytes.ensureTotalCapacityPrecise(self.allocator, @min(TEXT_CHUNK_BYTES, std.ArrayList(u8).growCapacity(needed)));
    }

    noinline fn textGoesOn(self: *Cursor) bool {
        @branchHint(.cold);
        if (self.source.borrowed_len != 0) return false;
        const next = self.source.peekCodepoint() catch return false;
        return next != null and next.?.value == '&';
    }

    fn skipWhitespace(self: *Cursor) ParserError!void {
        while (true) {
            if (try self.source.peekSingleByte()) |bytes| {
                var length: usize = 0;
                while (length < bytes.len and isXmlWhitespace(bytes[length])) : (length += 1) {}
                if (length != 0) {
                    self.source.borrowed_len = length;
                    try self.source.commitBorrowed();
                }
                if (length < bytes.len) return;
                continue;
            }
            const value = try self.source.peekCodepoint() orelse return;
            if (!isXmlWhitespace(value.value)) return;
            _ = try self.requiredCodepoint();
        }
    }

    fn parseQName(self: *Cursor) ParserError!NameRange {
        const start = self.event_bytes.items.len;
        var prefix_len: usize = 0;
        var segment_start = true;
        while (true) {
            if (!segment_start) {
                if (try self.source.peekSingleByte()) |bytes| {
                    var length: usize = 0;
                    while (length < bytes.len and isAsciiNameChar(bytes[length])) : (length += 1) {}
                    const finished = length < bytes.len and isNameDelimiter(bytes[length]);
                    if (length != 0) {
                        try self.event_bytes.appendSlice(self.allocator, bytes[0..length]);
                        self.source.borrowed_len = length;
                        try self.source.commitBorrowed();
                    }
                    if (finished) break;
                    if (length != 0) continue;
                }
            }
            const value = try self.requiredCodepoint();
            if (value.value > 0x7F) return self.malformed(.invalid_name);
            const byte: u8 = @intCast(value.value);
            if (byte == ':') {
                if (prefix_len != 0 or segment_start) return self.malformed(.invalid_name);
                prefix_len = self.event_bytes.items.len - start;
                segment_start = true;
                try self.event_bytes.append(self.allocator, byte);
                continue;
            }
            if (segment_start) {
                if (!isAsciiNameStart(byte)) return self.malformed(.invalid_name);
                segment_start = false;
                try self.event_bytes.append(self.allocator, byte);
                continue;
            }
            if (isAsciiNameChar(byte)) {
                try self.event_bytes.append(self.allocator, byte);
                continue;
            }
            if (isNameDelimiter(value.value)) {
                try self.source.unread(value);
                break;
            }
            return self.malformed(.invalid_name);
        }
        return .{ .start = start, .len = self.event_bytes.items.len - start, .prefix_len = prefix_len };
    }

    fn parseAttributeValue(self: *Cursor, quote: u21) ParserError!Range {
        const start = self.event_bytes.items.len;
        while (true) {
            if (try self.source.peekSingleByte()) |bytes| {
                const length = ordinaryAttributeRun(bytes, @intCast(quote));
                if (length != 0) {
                    try self.event_bytes.appendSlice(self.allocator, bytes[0..length]);
                    self.source.borrowed_len = length;
                    try self.source.commitBorrowed();
                    continue;
                }
            }
            const value = try self.requiredCodepoint();
            if (value.value == quote) break;
            if (value.value == '<') return self.malformed(.less_than_in_attribute);
            if (value.value == '&') {
                try self.appendCodepoint(try self.readEntity());
                continue;
            }
            if (value.value == '\r' or value.value == '\n' or value.value == '\t') {
                if (value.value == '\r') try self.skipLineFeed();
                try self.event_bytes.append(self.allocator, ' ');
            } else {
                try self.appendCodepoint(value.value);
            }
        }
        return .{ .start = start, .len = self.event_bytes.items.len - start };
    }

    fn readEntity(self: *Cursor) AdvanceError!u21 {
        const start = self.source.last_start;
        const first = (try self.requiredCodepoint()).value;
        if (first != '#') {
            var name: [4]u8 = undefined;
            var length: usize = 0;
            var value = first;
            while (value != ';') : (value = (try self.requiredCodepoint()).value) {
                if (value > 0x7F or length == name.len) return self.malformedAt(.unknown_entity, start);
                name[length] = @intCast(value);
                length += 1;
            }
            return namedEntity(name[0..length]) orelse self.malformedAt(.unknown_entity, start);
        }

        var value = (try self.requiredCodepoint()).value;
        var base: u8 = 10;
        if (value == 'x') {
            base = 16;
            value = (try self.requiredCodepoint()).value;
        }
        var number: u32 = 0;
        var digits: usize = 0;
        while (value != ';') : (value = (try self.requiredCodepoint()).value) {
            if (value > 0x7F) return self.malformedAt(.invalid_character_reference, start);
            number = referenceDigit(number, @intCast(value), base) orelse return self.malformedAt(.invalid_character_reference, start);
            digits += 1;
        }
        return referenceValue(number, digits) orelse self.malformedAt(.invalid_character_reference, start);
    }

    fn readBufferedStartElement(self: *Cursor, start_offset: u64) AdvanceError!bool {
        if (!self.source.bytesAreCharacters()) return false;
        const reader = self.source.reader orelse return false;
        const bytes = reader.buffered();
        const element = bufferedName(bytes, 0) orelse return false;
        const attributes = self.attributes.allocatedSlice();
        const room = @min(attributes.len, FEW_ATTRIBUTES);
        var count: usize = 0;
        var entities = false;
        var position = element.len;
        const empty = while (true) {
            const unspaced = position;
            while (position < bytes.len and isXmlWhitespace(bytes[position])) position += 1;
            if (position == bytes.len) return false;
            if (bytes[position] == '>') break false;
            if (bytes[position] == '/') {
                position += 1;
                if (position == bytes.len or bytes[position] != '>') return false;
                break true;
            }
            if (position == unspaced or count == room) return false;
            const name_start = position;
            const name, const quote = opening: {
                const last = &self.openings[count % self.openings.len];
                if (bytes.len - position >= Opening.WIDTH and last.starts(bytes[position..][0..Opening.WIDTH].*)) {
                    position += last.len;
                    break :opening .{ bytes[name_start..][0 .. last.len - 2], bytes[position - 1] };
                }
                const found = bufferedName(bytes, name_start) orelse return false;
                if (std.mem.eql(u8, found, "xmlns")) return false;
                position += found.len;
                while (position < bytes.len and isXmlWhitespace(bytes[position])) position += 1;
                if (position == bytes.len or bytes[position] != '=') return false;
                position += 1;
                while (position < bytes.len and isXmlWhitespace(bytes[position])) position += 1;
                if (position == bytes.len) return false;
                const mark = bytes[position];
                if (mark != '\'' and mark != '"') return false;
                position += 1;
                if (position - name_start == found.len + 2 and found.len + 2 <= Opening.WIDTH and bytes.len - name_start >= Opening.WIDTH)
                    last.* = .of(bytes[name_start..][0..Opening.WIDTH].*, found.len + 2);
                break :opening .{ found, mark };
            };
            for (attributes[0..count]) |*previous| {
                const other = previous.name.raw;
                if (other.len == name.len and other[0] == name[0] and std.mem.eql(u8, other, name)) return false;
            }
            const value_start = position;
            position += ordinaryAttributeRun(bytes[position..], quote);
            if (position != bytes.len and bytes[position] == '&') {
                position = bufferedEntityValue(bytes, position, quote) orelse return false;
                entities = true;
            }
            if (position == bytes.len or bytes[position] != quote) return false;
            attributes[count] = .{
                .name = .{ .raw = name, .expanded = .{ .prefix = null, .local = name, .namespace_uri = null } },
                .value = bytes[value_start..position],
                .offset = self.source.position + name_start,
            };
            count += 1;
            position += 1;
        };
        position += 1;
        if (entities and position > self.event_bytes.capacity) return false;
        const end = std.math.add(u64, self.source.position, position) catch return false;
        self.attributes.items.len = count;
        if (entities) self.decodeEntities();
        reader.toss(position);
        self.source.position = end;
        try self.checkOpening(start_offset);
        try self.openElement(
            element,
            0,
            self.default_namespace,
            start_offset,
            empty,
            self.namespaces.bindings.items.len,
        );
        return true;
    }

    noinline fn decodeEntities(self: *Cursor) void {
        self.event_bytes.clearRetainingCapacity();
        for (self.attributes.items) |*attribute| {
            var raw = attribute.value;
            if (std.mem.indexOfScalar(u8, raw, '&') == null) continue;
            const start = self.event_bytes.items.len;
            while (raw.len != 0) {
                if (raw[0] != '&') {
                    const run = std.mem.indexOfScalar(u8, raw, '&') orelse raw.len;
                    self.event_bytes.appendSliceAssumeCapacity(raw[0..run]);
                    raw = raw[run..];
                    continue;
                }
                const entity = bufferedEntity(raw).?;
                var encoded: [4]u8 = undefined;
                self.event_bytes.appendSliceAssumeCapacity(encodeChar(entity.value, &encoded).?);
                raw = raw[entity.len..];
            }
            attribute.value = self.event_bytes.items[start..];
        }
    }

    fn readStartElement(self: *Cursor, start_offset: u64) ParserError!void {
        self.event_bytes.clearRetainingCapacity();
        self.attribute_ranges.clearRetainingCapacity();
        self.namespace_declarations.clearRetainingCapacity();
        self.attributes.clearRetainingCapacity();
        const name_offset = self.source.currentOffset();
        const name_range = try self.parseQName();
        var empty = false;

        while (true) {
            const unspaced = self.source.currentOffset();
            try self.skipWhitespace();
            const marker = try self.requiredCodepoint();
            if (marker.value == '>') break;
            if (marker.value == '/') {
                const close = try self.requiredCodepoint();
                if (close.value != '>') return self.malformed(.malformed_tag);
                empty = true;
                break;
            }
            try self.source.unread(marker);

            const attribute_offset = self.source.currentOffset();
            const attribute_name = try self.parseQName();
            if (attribute_offset == unspaced) return self.malformedAt(.malformed_tag, attribute_offset);
            const quote: u21 = opening: {
                if (try self.source.peekSingleByte()) |bytes| {
                    if (bytes.len >= 2 and bytes[0] == '=' and (bytes[1] == '\'' or bytes[1] == '"')) {
                        const value = bytes[1];
                        self.source.borrowed_len = 2;
                        try self.source.commitBorrowed();
                        break :opening value;
                    }
                }
                try self.skipWhitespace();
                const equals = try self.requiredCodepoint();
                if (equals.value != '=') return self.malformed(.malformed_tag);
                try self.skipWhitespace();
                const value = try self.requiredCodepoint();
                if (value.value != '\'' and value.value != '"') return self.malformed(.malformed_tag);
                break :opening value.value;
            };
            const attribute_value = try self.parseAttributeValue(quote);
            const raw_name = self.event_bytes.items[attribute_name.start..][0..attribute_name.len];
            if (self.attribute_ranges.items.len < FEW_ATTRIBUTES) for (self.attribute_ranges.items) |previous| {
                if (std.mem.eql(u8, self.event_bytes.items[previous.name.start..][0..previous.name.len], raw_name))
                    return self.malformedAt(.duplicate_attribute, attribute_offset);
            };
            const declared: ?Range = if (std.mem.eql(u8, raw_name, "xmlns"))
                .{ .start = attribute_name.start, .len = 0 }
            else if (std.mem.startsWith(u8, raw_name, "xmlns:"))
                .{ .start = attribute_name.start + 6, .len = attribute_name.len - 6 }
            else
                null;
            if (declared) |prefix| try self.namespace_declarations.append(
                self.allocator,
                .{ .prefix = prefix, .uri = attribute_value, .offset = attribute_offset },
            );
            try self.attribute_ranges.append(self.allocator, .{
                .name = attribute_name,
                .value = attribute_value,
                .namespace_declaration = declared != null,
                .offset = attribute_offset,
            });
        }

        const bytes = self.event_bytes.items;
        const binding_start = self.namespaces.bindings.items.len;
        try self.checkOpening(start_offset);
        try self.installNamespaces();
        const element = bytes[name_range.start..][0..name_range.len];
        const element_namespace = if (name_range.prefix_len == 0)
            self.default_namespace
        else
            self.namespaces.resolve(element[0..name_range.prefix_len]) orelse return self.malformedAt(.unbound_prefix, name_offset);
        const few = self.attribute_ranges.items.len <= FEW_ATTRIBUTES;
        try self.attributes.ensureTotalCapacity(self.allocator, self.attribute_ranges.items.len);
        for (self.attribute_ranges.items) |range| {
            if (range.namespace_declaration) continue;
            const raw = bytes[range.name.start..][0..range.name.len];
            const prefix = if (range.name.prefix_len == 0) null else raw[0..range.name.prefix_len];
            const namespace_uri = if (prefix) |value|
                self.namespaces.resolve(value) orelse return self.malformedAt(.unbound_prefix, range.offset)
            else
                null;
            const local = if (prefix) |value| raw[value.len + 1 ..] else raw;
            if (namespace_uri != null and few) for (self.attributes.items) |*previous| {
                const other = previous.name.expanded.namespace_uri orelse continue;
                if (other.ptr == namespace_uri.?.ptr and std.mem.eql(u8, previous.name.expanded.local, local))
                    return self.malformedAt(.duplicate_attribute, range.offset);
            };
            self.attributes.appendAssumeCapacity(.{
                .name = .{ .raw = raw, .expanded = .{ .prefix = prefix, .local = local, .namespace_uri = namespace_uri } },
                .value = bytes[range.value.start..][0..range.value.len],
                .offset = range.offset,
            });
        }
        if (!few) try self.checkRepeats();
        try self.openElement(element, name_range.prefix_len, element_namespace, start_offset, empty, binding_start);
    }

    noinline fn checkRepeats(self: *Cursor) AdvanceError!void {
        const names = try self.allocator.alloc(Named, self.attribute_ranges.items.len);
        defer self.allocator.free(names);
        for (self.attributes.items, names[0..self.attributes.items.len]) |*attribute, *name| name.* = .{
            .uri = attribute.name.expanded.namespace_uri,
            .local = attribute.name.expanded.local,
            .place = attribute.offset,
        };
        var next = self.attributes.items.len;
        for (self.attribute_ranges.items) |range| if (range.namespace_declaration) {
            names[next] = .{ .uri = null, .local = self.event_bytes.items[range.name.start..][0..range.name.len], .place = range.offset };
            next += 1;
        };
        if (firstRepeat(names)) |offset| return self.malformedAt(.duplicate_attribute, offset);
    }

    fn checkOpening(self: *Cursor, start_offset: u64) AdvanceError!void {
        if (self.root_closed) return self.malformedAt(.content_after_root, start_offset);
        if (self.depth == MAX_DEPTH) {
            self.too_deep = true;
            self.failure_offset = start_offset;
            return error.LimitExceeded;
        }
    }

    inline fn openElement(
        self: *Cursor,
        raw: []const u8,
        prefix_len: usize,
        namespace_uri: ?[]const u8,
        start_offset: u64,
        empty: bool,
        binding_start: usize,
    ) AdvanceError!void {
        const name_start = self.open_names.items.len;
        try self.open_names.ensureUnusedCapacity(self.allocator, raw.len);
        copyShort(self.open_names.items.ptr + name_start, raw);
        self.open_names.items.len += raw.len;
        self.frames[self.depth] = .{
            .name_start = name_start,
            .name_len = raw.len,
            .prefix_len = prefix_len,
            .binding_start = binding_start,
            .opening_end = self.source.position,
        };
        self.depth += 1;
        self.pending_empty = empty;
        self.current = .{
            .span = .{ .start = start_offset, .end = self.source.position },
            .data = .{ .start_element = .{
                .name = splitName(raw, prefix_len, namespace_uri),
                .attributes = self.attributes.items,
                .empty_element_syntax = empty,
            } },
        };
    }

    fn installNamespaces(self: *Cursor) AdvanceError!void {
        for (self.namespace_declarations.items) |declaration| {
            const prefix = self.event_bytes.items[declaration.prefix.start..][0..declaration.prefix.len];
            const uri = self.event_bytes.items[declaration.uri.start..][0..declaration.uri.len];
            if (std.mem.eql(u8, prefix, "xmlns")) return self.malformedAt(.invalid_namespace_declaration, declaration.offset);
            if (std.mem.eql(u8, prefix, "xml")) {
                if (!std.mem.eql(u8, uri, XML_NAMESPACE)) return self.malformedAt(.invalid_namespace_declaration, declaration.offset);
            } else if (std.mem.eql(u8, uri, XML_NAMESPACE)) {
                return self.malformedAt(.invalid_namespace_declaration, declaration.offset);
            }
            if (std.mem.eql(u8, uri, XMLNS_NAMESPACE)) return self.malformedAt(.invalid_namespace_declaration, declaration.offset);
            if (prefix.len != 0 and uri.len == 0) return self.malformedAt(.invalid_namespace_declaration, declaration.offset);
            try self.namespaces.add(self.allocator, prefix, uri);
        }
        if (self.namespace_declarations.items.len != 0) self.scopeChanged();
    }

    fn adoptBareRoot(self: *Cursor, name: *Name) AdvanceError!void {
        if (self.namespaces.resolve("") != null) return;
        if (!name.eql(null, "mzML") and !name.eql(null, "indexedmzML")) return;
        try self.namespaces.add(self.allocator, "", NAMESPACE);
        self.scopeChanged();
        name.expanded.namespace_uri = self.default_namespace;
    }

    fn scopeChanged(self: *Cursor) void {
        self.namespace_scope +%= 1;
        self.additional_namespaces = null;
        const uri = self.namespaces.resolve("") orelse "";
        self.default_namespace = if (uri.len == 0) null else uri;
        self.mzml_is_default = std.mem.eql(u8, uri, self.mzml_namespace);
    }

    fn popFrame(self: *Cursor, frame: *const Frame) void {
        self.depth -= 1;
        self.open_names.items.len = frame.name_start;
        if (self.namespaces.bindings.items.len != frame.binding_start) {
            self.namespaces.truncate(frame.binding_start);
            self.scopeChanged();
        }
        if (self.depth == 0) self.root_closed = true;
    }

    fn readEndElement(self: *Cursor, start_offset: u64) ParserError!void {
        if (self.depth == 0) return self.malformedAt(.mismatched_end_tag, start_offset);
        const frame = &self.frames[self.depth - 1];
        const expected = self.open_names.items[frame.name_start..][0..frame.name_len];
        const name_offset = self.source.currentOffset();
        if (self.source.bytesAreCharacters()) if (self.source.reader) |reader| {
            const bytes = reader.buffered();
            if (bytes.len > expected.len and bytes[expected.len] == '>' and std.mem.eql(u8, bytes[0..expected.len], expected)) {
                reader.toss(expected.len + 1);
                try self.source.addPosition(expected.len + 1);
                return self.closeElement(name_offset, start_offset, self.source.position);
            }
        };
        self.event_bytes.clearRetainingCapacity();
        const name_range = try self.parseQName();
        try self.skipWhitespace();
        const close = try self.requiredCodepoint();
        if (close.value != '>') return self.malformed(.malformed_tag);
        const raw = self.event_bytes.items[name_range.start..][0..name_range.len];
        if (!std.mem.eql(u8, raw, expected)) return self.malformedAt(.mismatched_end_tag, start_offset);
        return self.closeElement(name_offset, start_offset, self.source.position);
    }

    fn closeElement(self: *Cursor, name_offset: u64, start: u64, end: u64) AdvanceError!void {
        const frame = &self.frames[self.depth - 1];
        const raw = self.open_names.items[frame.name_start..][0..frame.name_len];
        const namespace_uri = if (frame.prefix_len == 0)
            self.default_namespace
        else
            self.namespaces.resolve(raw[0..frame.prefix_len]) orelse return self.malformedAt(.unbound_prefix, name_offset);
        self.current = .{
            .span = .{ .start = start, .end = end },
            .data = .{ .end_element = .{ .name = splitName(raw, frame.prefix_len, namespace_uri) } },
        };
        self.popFrame(frame);
    }

    fn textRoom(self: *const Cursor) usize {
        return TEXT_CHUNK_BYTES - self.chunk_used - self.text_bytes.items.len;
    }

    fn endTextChunk(self: *Cursor) void {
        const offset = self.source.currentOffset();
        self.chunk_used = 0;
        self.setText("", offset, offset);
    }

    inline fn setText(self: *Cursor, bytes: []const u8, start: u64, end: u64) void {
        self.current = .{ .span = .{ .start = start, .end = end }, .data = .{ .text = .{ .bytes = bytes } } };
    }

    fn readScalarText(self: *Cursor) ParserError!bool {
        const start = self.source.currentOffset();
        while (self.textRoom() != 0) {
            if (self.normal_text_brackets == 0) {
                if (try self.source.peekSingleByte()) |bytes| {
                    const room = self.textRoom();
                    var length = ordinaryTextRun(bytes, room);
                    while (length < @min(bytes.len, room) and (bytes[length] == '\n' or bytes[length] == '\t'))
                        length += 1 + ordinaryTextRun(bytes[length + 1 ..], room - length - 1);
                    if (length != 0) {
                        if (self.text_bytes.items.len == 0) {
                            const ends = length == room or (length < bytes.len and bytes[length] == '<');
                            if (ends or (self.text_pieces and length == bytes.len)) {
                                self.source.borrowed_len = length;
                                self.chunk_used = if (ends) 0 else self.chunk_used + length;
                                self.setText(bytes[0..length], start, start + length);
                                return true;
                            }
                        }
                        try self.appendText(bytes[0..length]);
                        self.source.borrowed_len = length;
                        try self.source.commitBorrowed();
                        continue;
                    }
                    if (bytes.len >= 2 and bytes[0] == '\r' and bytes[1] == '\n') {
                        try self.appendText("\n");
                        self.source.borrowed_len = 2;
                        try self.source.commitBorrowed();
                        continue;
                    }
                }
            }
            const value = try self.source.peekCodepoint() orelse break;
            if (value.value == '<') break;
            if (value.value == '&') {
                if (self.text_bytes.items.len != 0 or self.chunk_used != 0) break;
                _ = try self.requiredCodepoint();
                try self.appendTextCodepoint(try self.readEntity());
                self.normal_text_brackets = 0;
                continue;
            }
            const encoded_len = std.unicode.utf8CodepointSequenceLength(value.value) catch return self.malformed(.invalid_character);
            if (encoded_len > self.textRoom()) break;
            _ = try self.requiredCodepoint();
            if (value.value == ']') {
                if (self.normal_text_brackets < 2) self.normal_text_brackets += 1;
                try self.appendTextCodepoint(value.value);
            } else if (value.value == '>' and self.normal_text_brackets == 2) {
                return self.malformedAt(.malformed_markup, value.start - 2 * self.source.unitWidth());
            } else if (value.value == '\r') {
                self.normal_text_brackets = 0;
                try self.skipLineFeed();
                try self.appendTextCodepoint('\n');
            } else {
                self.normal_text_brackets = 0;
                try self.appendTextCodepoint(value.value);
            }
        }
        if (self.text_bytes.items.len == 0) {
            if (self.chunk_used == 0) return false;
            self.endTextChunk();
            return true;
        }
        self.chunk_used = 0;
        self.setText(self.text_bytes.items, start, self.source.currentOffset());
        return true;
    }

    fn readCdataStart(self: *Cursor, start_offset: u64) AdvanceError!void {
        if (self.depth == 0) return self.malformedAt(.malformed_markup, start_offset);
        for ("CDATA[") |expected| {
            const value = try self.requiredCodepoint();
            if (value.value != expected) return self.malformed(.malformed_markup);
        }
        self.in_cdata = true;
        self.cdata_brackets = 0;
    }

    fn readCdataText(self: *Cursor) ParserError!bool {
        const start = self.source.currentOffset();
        while (self.text_bytes.items.len < TEXT_CHUNK_BYTES) {
            const value = try self.source.peekCodepoint() orelse return self.malformed(.unexpected_end);
            const output_length = if (value.value == ']')
                if (self.cdata_brackets == 2) @as(usize, 1) else 0
            else if (value.value == '>' and self.cdata_brackets == 2)
                0
            else
                (if (value.value == '\r') 1 else std.unicode.utf8CodepointSequenceLength(value.value) catch
                    return self.malformed(.invalid_character)) + @as(usize, self.cdata_brackets);
            if (output_length > TEXT_CHUNK_BYTES - self.text_bytes.items.len) break;
            _ = try self.source.readCodepoint();
            if (value.value == ']') {
                if (self.cdata_brackets < 2) {
                    self.cdata_brackets += 1;
                } else {
                    try self.appendTextCodepoint(']');
                }
                continue;
            }
            if (value.value == '>' and self.cdata_brackets == 2) {
                self.cdata_brackets = 0;
                self.in_cdata = false;
                break;
            }
            while (self.cdata_brackets != 0) : (self.cdata_brackets -= 1) {
                try self.appendTextCodepoint(']');
            }
            if (value.value == '\r') {
                try self.skipLineFeed();
                try self.appendTextCodepoint('\n');
            } else {
                try self.appendTextCodepoint(value.value);
            }
        }
        if (self.text_bytes.items.len == 0) return false;
        self.setText(self.text_bytes.items, start, self.source.currentOffset());
        return true;
    }

    fn readComment(self: *Cursor) AdvanceError!void {
        var after_dash = false;
        while (true) {
            const value = try self.requiredCodepoint();
            if (value.value != '-') {
                if (!isXmlChar(value.value)) return self.malformed(.invalid_character);
                after_dash = false;
                continue;
            }
            if (after_dash) {
                const close = try self.requiredCodepoint();
                return if (close.value != '>') self.malformed(.malformed_markup);
            }
            after_dash = true;
        }
    }

    fn readProcessingInstruction(self: *Cursor, initial: bool) ParserError!void {
        self.event_bytes.clearRetainingCapacity();
        const target_offset = self.source.currentOffset();
        const target = try self.parseQName();
        const target_bytes = self.event_bytes.items[target.start..][0..target.len];
        const separator = try self.requiredCodepoint();
        if (!isXmlWhitespace(separator.value) and separator.value != '?') return self.malformed(.malformed_markup);
        const declaration = initial and std.mem.eql(u8, target_bytes, "xml");
        if (std.ascii.eqlIgnoreCase(target_bytes, "xml") and !declaration) return self.malformedAt(.malformed_markup, target_offset);
        self.declaration_bytes.clearRetainingCapacity();
        self.declaration_start = self.source.currentOffset();
        if (separator.value == '?') {
            const close = try self.requiredCodepoint();
            if (close.value != '>') return self.malformed(.malformed_markup);
        } else {
            while (true) {
                const value = try self.requiredCodepoint();
                if (value.value == '?') {
                    const following = try self.requiredCodepoint();
                    if (following.value == '>') break;
                    if (declaration) try self.declaration_bytes.append(self.allocator, '?');
                    try self.source.unread(following);
                    continue;
                }
                if (!isXmlChar(value.value)) return self.malformed(.invalid_character);
                if (declaration) {
                    if (value.value > 0x7F) return self.malformed(.malformed_declaration);
                    try self.declaration_bytes.append(self.allocator, @intCast(value.value));
                }
            }
        }
        if (declaration) try self.parseXmlDeclaration();
    }

    fn malformed(self: *Cursor, rule: Rule) AdvanceError {
        return self.malformedAt(rule, if (rule == .unexpected_end) self.source.currentOffset() else self.source.last_start);
    }

    fn malformedAt(self: *Cursor, rule: Rule, offset: u64) AdvanceError {
        self.xml_rule = rule;
        self.failure_offset = offset;
        return error.InvalidXml;
    }

    fn declarationError(self: *Cursor, position: usize, err: AdvanceError) AdvanceError {
        const offset = self.declaration_start + position * self.source.unitWidth();
        if (err == error.InvalidXml) return self.malformedAt(.malformed_declaration, offset);
        self.failure_offset = offset;
        return err;
    }

    fn failedAt(self: *const Cursor, err: ParserError) u64 {
        if (self.failure_offset) |offset| return offset;
        if (err == error.InvalidEncoding) return self.source.last_start;
        return self.source.currentOffset();
    }

    fn parseXmlDeclaration(self: *Cursor) AdvanceError!void {
        const bytes = self.declaration_bytes.items;
        var position = whitespaceRun(bytes);
        var version: ?[]const u8 = null;
        var version_at: usize = 0;
        var encoding: ?[]const u8 = null;
        var encoding_at: usize = 0;
        var passed: u2 = 0;
        while (position != bytes.len) {
            const name_start = position;
            if (!isAsciiNameStart(bytes[position])) return self.declarationError(position, error.InvalidXml);
            position += 1;
            while (position < bytes.len and isAsciiNameChar(bytes[position])) position += 1;
            const name = bytes[name_start..position];
            position += whitespaceRun(bytes[position..]);
            if (position == bytes.len or bytes[position] != '=') return self.declarationError(position, error.InvalidXml);
            position += 1;
            position += whitespaceRun(bytes[position..]);
            if (position == bytes.len) return self.declarationError(position, error.InvalidXml);
            const quote = bytes[position];
            if (quote != '\'' and quote != '"') return self.declarationError(position, error.InvalidXml);
            position += 1;
            const value_start = position;
            while (position < bytes.len and bytes[position] != quote) position += 1;
            if (position == bytes.len) return self.declarationError(position, error.InvalidXml);
            const value = bytes[value_start..position];
            position += 1;
            if (std.mem.eql(u8, name, "version")) {
                if (passed != 0) return self.declarationError(name_start, error.InvalidXml);
                version = value;
                version_at = value_start;
                passed = 1;
            } else if (std.mem.eql(u8, name, "encoding")) {
                if (passed != 1) return self.declarationError(name_start, error.InvalidXml);
                encoding = value;
                encoding_at = value_start;
                passed = 2;
            } else if (std.mem.eql(u8, name, "standalone")) {
                if (passed == 0 or passed == 3) return self.declarationError(name_start, error.InvalidXml);
                if (!std.mem.eql(u8, value, "yes") and !std.mem.eql(u8, value, "no"))
                    return self.declarationError(value_start, error.InvalidXml);
                passed = 3;
            } else {
                return self.declarationError(name_start, error.InvalidXml);
            }
            if (position == bytes.len) break;
            if (!isXmlWhitespace(bytes[position])) return self.declarationError(position, error.InvalidXml);
            position += whitespaceRun(bytes[position..]);
        }
        const version_value = version orelse return self.declarationError(0, error.InvalidXml);
        if (!std.mem.eql(u8, version_value, "1.0")) return self.declarationError(version_at, error.UnsupportedVersion);
        if (encoding) |value| {
            if (std.ascii.eqlIgnoreCase(value, "UTF-8")) {
                if (self.source.encoding != .utf8) return self.declarationError(encoding_at, error.InvalidEncoding);
            } else if (std.ascii.eqlIgnoreCase(value, "UTF-16")) {
                if (self.source.unitWidth() == 1) return self.declarationError(encoding_at, error.InvalidEncoding);
            } else if (std.ascii.eqlIgnoreCase(value, "ISO-8859-1") or
                std.ascii.eqlIgnoreCase(value, "US-ASCII") or std.ascii.eqlIgnoreCase(value, "ASCII"))
            {
                const bom = std.mem.startsWith(u8, self.source.probe[0..self.source.probe_len], "\xef\xbb\xbf");
                if (self.source.encoding != .utf8 or bom) return self.declarationError(encoding_at, error.InvalidEncoding);
                self.source.encoding = if (std.ascii.eqlIgnoreCase(value, "ISO-8859-1")) .latin1 else .ascii;
            } else {
                return self.declarationError(encoding_at, error.UnsupportedEncoding);
            }
        }
    }
};

const TEXT_CHUNK_BYTES = 64 * 1024;

const ParserError = AdvanceError || error{EndOfStream};

const EventData = union(enum) {
    start_element: StartElement,
    end_element: EndElement,
    text: Text,
};

const Encoding = enum {
    utf8,
    latin1,
    ascii,
    utf16_le,
    utf16_be,
};

const Range = struct {
    start: usize,
    len: usize,
};

const NameRange = struct {
    start: usize,
    len: usize,
    prefix_len: usize,
};

const Codepoint = struct {
    value: u21,
    start: u64,
};

// --- Buffered scans ---

fn optionalSliceEql(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn isXmlWhitespace(value: u21) bool {
    return value == ' ' or value == '\t' or value == '\r' or value == '\n';
}

fn whitespaceRun(bytes: []const u8) usize {
    if (bytes.len == 0 or !isXmlWhitespace(bytes[0])) return 0;
    const Vector = @Vector(16, u8);
    var length: usize = 0;
    while (bytes.len - length >= 16) {
        const run: Vector = bytes[length..][0..16].*;
        const space = (run == @as(Vector, @splat(' '))) | (run == @as(Vector, @splat('\n'))) |
            (run == @as(Vector, @splat('\r'))) | (run == @as(Vector, @splat('\t')));
        const mask: u16 = @bitCast(space);
        if (mask != 0xffff) return length + @ctz(~mask);
        length += 16;
    }
    while (length < bytes.len and isXmlWhitespace(bytes[length])) : (length += 1) {}
    return length;
}

fn isXmlWhitespaceRun(bytes: []const u8) bool {
    for (bytes) |byte| if (!isXmlWhitespace(byte)) return false;
    return true;
}

fn isXmlChar(value: u21) bool {
    return value == 0x9 or value == 0xA or value == 0xD or
        (value >= 0x20 and value <= 0xD7FF) or
        (value >= 0xE000 and value <= 0xFFFD) or
        (value >= 0x10000 and value <= 0x10FFFF);
}

fn isAsciiNameStart(value: u8) bool {
    return (value >= 'A' and value <= 'Z') or
        (value >= 'a' and value <= 'z') or
        value == '_';
}

fn isAsciiNameChar(value: u8) bool {
    return NAME_CHARS[value];
}

const NAME_CHARS = blk: {
    var table: [256]bool = @splat(false);
    for (0..256) |byte| table[byte] = isAsciiNameStart(byte) or (byte >= '0' and byte <= '9') or byte == '-' or byte == '.';
    break :blk table;
};

fn bufferedName(bytes: []const u8, start: usize) ?[]const u8 {
    if (start == bytes.len or !isAsciiNameStart(bytes[start])) return null;
    var end = start + 1;
    while (end < bytes.len and isAsciiNameChar(bytes[end])) end += 1;
    return if (end != bytes.len and isNameDelimiter(bytes[end])) bytes[start..end] else null;
}

inline fn splitName(raw: []const u8, prefix_len: usize, namespace_uri: ?[]const u8) Name {
    return .{ .raw = raw, .expanded = .{
        .prefix = if (prefix_len == 0) null else raw[0..prefix_len],
        .local = if (prefix_len == 0) raw else raw[prefix_len + 1 ..],
        .namespace_uri = namespace_uri,
    } };
}

fn isNameDelimiter(value: u21) bool {
    return isXmlWhitespace(value) or value == '/' or value == '>' or value == '=' or value == '?';
}

fn ordinaryTextRun(bytes: []const u8, limit: usize) usize {
    const bounded = bytes[0..@min(bytes.len, limit)];
    if (comptime USE_AVX2) {
        if (bounded.len >= 96) {
            const first = ordinaryRun(32, bounded[0..32], .{ '<', '&', ']' });
            if (first < 32) return first;
            if (!core.hasAvx2()) return 32 + ordinaryRun(32, bounded[32..], .{ '<', '&', ']' });
            const scanned = 32 + textRunAvx2(bounded[32..]);
            const whole_blocks = bounded.len - (bounded.len - 32) % 32;
            if (scanned != whole_blocks) return scanned;
            return scanned + ordinaryRun(32, bounded[scanned..], .{ '<', '&', ']' });
        }
    }
    return ordinaryRun(32, bounded, .{ '<', '&', ']' });
}

const USE_AVX2 = builtin.cpu.arch == .x86_64 and kernel.dispatch and builtin.zig_backend == .stage2_llvm;

const TEXT_AVX2: [4][32]u8 align(32) = .{ @splat(0x1f), @splat('<'), @splat('&'), @splat(']') };

noinline fn textRunAvx2(bytes: []const u8) usize {
    var source: usize = undefined;
    var remaining: usize = undefined;
    var mask: u32 = undefined;
    asm volatile (
        \\vmovdqa 0(%[tables]), %%ymm4
        \\vmovdqa 32(%[tables]), %%ymm5
        \\vmovdqa 64(%[tables]), %%ymm6
        \\vmovdqa 96(%[tables]), %%ymm7
        \\mov $-1, %[mask]
        \\test %[remaining], %[remaining]
        \\jz 2f
        \\1:
        \\vmovdqu (%[source]), %%ymm0
        \\vpcmpgtb %%ymm4, %%ymm0, %%ymm1
        \\vpcmpeqb %%ymm5, %%ymm0, %%ymm2
        \\vpcmpeqb %%ymm6, %%ymm0, %%ymm3
        \\vpor %%ymm3, %%ymm2, %%ymm2
        \\vpcmpeqb %%ymm7, %%ymm0, %%ymm3
        \\vpor %%ymm3, %%ymm2, %%ymm2
        \\vpandn %%ymm1, %%ymm2, %%ymm1
        \\vpmovmskb %%ymm1, %[mask]
        \\cmp $-1, %[mask]
        \\jne 2f
        \\add $32, %[source]
        \\dec %[remaining]
        \\jnz 1b
        \\2:
        \\vzeroupper
        : [source] "=&r" (source),
          [remaining] "=&r" (remaining),
          [mask] "=&r" (mask),
        : [_] "0" (@intFromPtr(bytes.ptr)),
          [_] "1" (bytes.len / 32),
          [tables] "r" (&TEXT_AVX2),
        : .{
          .ymm0 = true,
          .ymm1 = true,
          .ymm2 = true,
          .ymm3 = true,
          .ymm4 = true,
          .ymm5 = true,
          .ymm6 = true,
          .ymm7 = true,
          .cc = true,
          .memory = true,
        });
    const offset = source - @intFromPtr(bytes.ptr);
    return if (mask == 0xffff_ffff) offset else offset + @ctz(~mask);
}

pub inline fn copyShort(destination: [*]u8, source: []const u8) void {
    const n = source.len;
    if (n > 16) return @memcpy(destination[0..n], source);
    if (n >= 8) {
        const head = std.mem.readInt(u64, source[0..8], .little);
        const tail = std.mem.readInt(u64, source[n - 8 ..][0..8], .little);
        std.mem.writeInt(u64, destination[0..8], head, .little);
        std.mem.writeInt(u64, destination[n - 8 ..][0..8], tail, .little);
    } else if (n >= 4) {
        const head = std.mem.readInt(u32, source[0..4], .little);
        const tail = std.mem.readInt(u32, source[n - 4 ..][0..4], .little);
        std.mem.writeInt(u32, destination[0..4], head, .little);
        std.mem.writeInt(u32, destination[n - 4 ..][0..4], tail, .little);
    } else if (n != 0) {
        destination[0] = source[0];
        destination[n / 2] = source[n / 2];
        destination[n - 1] = source[n - 1];
    }
}

const Opening = struct {
    bytes: @Vector(WIDTH, u8),
    past: u16,
    len: usize,

    const WIDTH = 16;

    inline fn of(bytes: @Vector(WIDTH, u8), len: usize) Opening {
        return .{ .bytes = bytes, .past = @truncate(~@as(u32, 0) << @intCast(len)), .len = len };
    }

    inline fn starts(self: *const Opening, bytes: @Vector(WIDTH, u8)) bool {
        return @as(u16, @bitCast(bytes == self.bytes)) | self.past == 0xffff;
    }
};

fn plainAttributes(
    comptime attributes: []const PlainElement.Attribute,
    bytes: []const u8,
    name_end: usize,
    values: []?[]const u8,
) ?usize {
    const openings, const slots = comptime openings: {
        var result: [2 * attributes.len]Opening = undefined;
        var places: [attributes.len]usize = undefined;
        for (attributes, 0..) |attribute, i| {
            const text = " " ++ attribute.name ++ "=\"";
            const padding: [Opening.WIDTH - text.len]u8 = @splat(0);
            result[i] = .of((text ++ padding).*, text.len);
            result[i + attributes.len] = result[i];
            places[i] = attribute.slot;
        }
        break :openings .{ result, places };
    };
    @memset(values, null);
    var at = name_end;
    var next: usize = 0;
    while (bytes.len - at >= Opening.WIDTH) {
        const start = bytes[at..][0..Opening.WIDTH].*;
        if (!openings[next].starts(start)) {
            if (std.mem.eql(u8, start[0..2], "/>")) return at + 2;
            if (std.mem.eql(u8, start[0..3], " />")) return at + 3;
            next = for (next + 1..next + attributes.len) |i| {
                if (openings[i].starts(start)) break if (i < attributes.len) i else i - attributes.len;
            } else return null;
        }
        const slot = slots[next];
        if (values[slot] != null) return null;
        const value_start = at + openings[next].len;
        at = value_start + ordinaryAttributeRun(bytes[value_start..], '"');
        if (at == bytes.len or bytes[at] != '"') return null;
        values[slot] = bytes[value_start..at];
        at += 1;
        next = if (next + 1 == attributes.len) 0 else next + 1;
    }
    return null;
}

fn ordinaryAttributeRun(bytes: []const u8, quote: u8) usize {
    return ordinaryRun(16, bytes, .{ quote, '&', '<' });
}

fn needsNoEscape(value: []const u8) bool {
    const stops = .{ '"', '&', '<' };
    const n = value.len;
    if (n >= 16) {
        var at: usize = 0;
        while (n - at > 16) : (at += 16) if (exceptionalBytes(16, value[at..][0..16].*, stops) != 0) return false;
        return exceptionalBytes(16, value[n - 16 ..][0..16].*, stops) == 0;
    }
    const words: [2]u64 = if (n >= 8)
        .{ std.mem.readInt(u64, value[0..8], .little), std.mem.readInt(u64, value[n - 8 ..][0..8], .little) }
    else if (n >= 4)
        @splat(@as(u64, std.mem.readInt(u32, value[0..4], .little)) | @as(u64, std.mem.readInt(u32, value[n - 4 ..][0..4], .little)) << 32)
    else if (n != 0)
        @splat((value[0] | @as(u64, value[n / 2]) << 8 | @as(u64, value[n - 1]) << 16 | @as(u64, value[0]) << 24) * 0x100000001)
    else
        return true;
    return exceptionalBytes(16, @bitCast(@as(@Vector(2, u64), words)), stops) == 0;
}

inline fn exceptionalBytes(comptime width: usize, run: @Vector(width, u8), stops: [3]u8) @Int(.unsigned, width) {
    const Vector = @Vector(width, u8);
    var exceptional = (run < @as(Vector, @splat(0x20))) | (run >= @as(Vector, @splat(0x80)));
    inline for (stops) |stop| exceptional |= run == @as(Vector, @splat(stop));
    return @bitCast(exceptional);
}

fn ordinaryRun(comptime max_width: usize, bytes: []const u8, stops: [3]u8) usize {
    const width = @min(max_width, std.simd.suggestVectorLength(u8) orelse 16);
    var length: usize = 0;
    while (bytes.len - length >= width) {
        const mask = exceptionalBytes(width, bytes[length..][0..width].*, stops);
        if (mask != 0) return length + @ctz(mask);
        length += width;
    }
    if (length == bytes.len) return length;
    const tail = bytes[length..];
    var padded: [width]u8 = @splat('a');
    @memcpy(padded[0..tail.len], tail);
    const mask = exceptionalBytes(width, padded, stops);
    return if (mask != 0) length + @ctz(mask) else bytes.len;
}

// --- Input decoding ---

const Source = struct {
    reader: ?*std.Io.Reader,
    detected: bool = false,
    probe: [4]u8 = undefined,
    probe_len: usize = 0,
    probe_pos: usize = 0,
    encoding: Encoding = .utf8,
    position: u64 = 0,
    pending: [2]Codepoint = undefined,
    pending_len: usize = 0,
    borrowed_len: usize = 0,
    last_start: u64 = 0,

    fn ensureDetected(self: *Source) ParserError!void {
        if (self.detected) return;
        const reader = self.reader orelse return error.EndOfStream;
        while (self.probe_len < self.probe.len) {
            self.probe[self.probe_len] = reader.takeByte() catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return error.ReadFailed,
            };
            self.probe_len += 1;
        }
        const starts = [_]struct { []const u8, Encoding, usize }{
            .{ "\xef\xbb\xbf", .utf8, 3 },
            .{ "\xff\xfe", .utf16_le, 2 },
            .{ "\xfe\xff", .utf16_be, 2 },
            .{ "<\x00", .utf16_le, 0 },
            .{ "\x00<", .utf16_be, 0 },
        };
        for (starts) |start| {
            if (!std.mem.startsWith(u8, self.probe[0..self.probe_len], start[0])) continue;
            self.encoding = start[1];
            self.probe_pos = start[2];
            self.position = start[2];
            break;
        }
        self.detected = true;
    }

    fn addPosition(self: *Source, amount: usize) AdvanceError!void {
        self.position = std.math.add(u64, self.position, amount) catch return error.LimitExceeded;
    }

    fn readByte(self: *Source) ParserError!u8 {
        try self.ensureDetected();
        if (self.probe_pos < self.probe_len) {
            const byte = self.probe[self.probe_pos];
            self.probe_pos += 1;
            try self.addPosition(1);
            return byte;
        }
        const reader = self.reader orelse return error.EndOfStream;
        const byte = try reader.takeByte();
        try self.addPosition(1);
        return byte;
    }

    fn readUtf16Unit(self: *Source) ParserError!u16 {
        const first = try self.readByte();
        const second = self.readByte() catch |err| return switch (err) {
            error.EndOfStream => error.InvalidEncoding,
            else => |other| other,
        };
        return if (self.encoding == .utf16_le)
            @as(u16, first) | (@as(u16, second) << 8)
        else
            (@as(u16, first) << 8) | @as(u16, second);
    }

    fn readCodepoint(self: *Source) ParserError!Codepoint {
        if (self.pending_len != 0) {
            const value = self.pending[0];
            self.pending[0] = self.pending[1];
            self.pending_len -= 1;
            self.last_start = value.start;
            return value;
        }

        try self.ensureDetected();
        const start = self.position;
        self.last_start = start;
        if (self.unitWidth() == 2) {
            const unit = try self.readUtf16Unit();
            if (unit >= 0xD800 and unit <= 0xDBFF) {
                const next_start = self.position;
                const next = self.readUtf16Unit() catch |err| return self.brokenAt(next_start, err);
                if (next < 0xDC00 or next > 0xDFFF) return self.brokenAt(next_start, error.InvalidEncoding);
                const value: u21 = 0x10000 +
                    (@as(u21, unit - 0xD800) << 10) +
                    @as(u21, next - 0xDC00);
                return .{ .value = value, .start = start };
            }
            if (unit >= 0xDC00 and unit <= 0xDFFF) return error.InvalidEncoding;
            return .{ .value = unit, .start = start };
        }

        const first = try self.readByte();
        if (first < 0x80 or self.encoding == .latin1) return .{ .value = first, .start = start };
        if (self.encoding == .ascii) return self.brokenAt(start, error.InvalidEncoding);
        const length: u3, const low: u8, const high: u8 = switch (first) {
            0xC2...0xDF => .{ 2, 0x80, 0xBF },
            0xE0 => .{ 3, 0xA0, 0xBF },
            0xE1...0xEC, 0xEE, 0xEF => .{ 3, 0x80, 0xBF },
            0xED => .{ 3, 0x80, 0x9F },
            0xF0 => .{ 4, 0x90, 0xBF },
            0xF1...0xF3 => .{ 4, 0x80, 0xBF },
            0xF4 => .{ 4, 0x80, 0x8F },
            else => return error.InvalidEncoding,
        };
        var value: u21 = first & (@as(u8, 0x7F) >> length);
        for (1..length) |index| {
            const byte_start = self.position;
            const byte = self.readByte() catch |err| return self.brokenAt(byte_start, err);
            if (byte < (if (index == 1) low else 0x80) or byte > (if (index == 1) high else 0xBF))
                return self.brokenAt(byte_start, error.InvalidEncoding);
            value = (value << 6) | (byte & 0x3F);
        }
        return .{ .value = value, .start = start };
    }

    fn brokenAt(self: *Source, offset: u64, err: ParserError) ParserError {
        if (err != error.EndOfStream and err != error.InvalidEncoding) return err;
        self.last_start = offset;
        return error.InvalidEncoding;
    }

    fn unread(self: *Source, value: Codepoint) AdvanceError!void {
        if (self.pending_len == self.pending.len) return error.InvalidState;
        self.pending[1] = self.pending[0];
        self.pending[0] = value;
        self.pending_len += 1;
    }

    noinline fn peekCodepoint(self: *Source) AdvanceError!?Codepoint {
        if (self.pending_len != 0) return self.pending[0];
        const value = self.readCodepoint() catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |other| return other,
        };
        try self.unread(value);
        return value;
    }

    fn currentOffset(self: *const Source) u64 {
        return if (self.pending_len != 0) self.pending[0].start else self.position;
    }

    fn unitWidth(self: *const Source) u64 {
        return switch (self.encoding) {
            .utf8, .latin1, .ascii => 1,
            .utf16_le, .utf16_be => 2,
        };
    }

    fn commitBorrowed(self: *Source) AdvanceError!void {
        if (self.borrowed_len == 0) return;
        const reader = self.reader.?;
        reader.toss(self.borrowed_len);
        try self.addPosition(self.borrowed_len);
        self.borrowed_len = 0;
    }

    fn bytesAreCharacters(self: *const Source) bool {
        return self.unitWidth() == 1 and self.probe_pos == self.probe_len and self.pending_len == 0;
    }

    fn peekSingleByte(self: *Source) ParserError!?[]const u8 {
        try self.ensureDetected();
        if (!self.bytesAreCharacters()) return null;
        const reader = self.reader orelse return error.EndOfStream;
        return reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => null,
            error.ReadFailed => error.ReadFailed,
        };
    }
};

const AttributeRange = struct {
    name: NameRange,
    value: Range,
    namespace_declaration: bool,
    offset: u64,
};

const NamespaceDeclaration = struct {
    prefix: Range,
    uri: Range,
    offset: u64,
};

const Named = struct { uri: ?[]const u8, local: []const u8, place: u64 };

fn firstRepeat(names: []Named) ?u64 {
    const order = struct {
        fn of(a: Named, b: Named) std.math.Order {
            return switch (std.math.order(address(a), address(b))) {
                .eq => std.mem.order(u8, a.local, b.local),
                else => |different| different,
            };
        }

        fn address(name: Named) usize {
            return if (name.uri) |uri| @intFromPtr(uri.ptr) else 0;
        }

        fn less(_: void, a: Named, b: Named) bool {
            return switch (of(a, b)) {
                .lt => true,
                .gt => false,
                .eq => a.place < b.place,
            };
        }
    };
    std.mem.sortUnstable(Named, names, {}, order.less);
    var first: ?u64 = null;
    for (names[0 .. names.len - 1], names[1..]) |a, b| {
        if (order.of(a, b) == .eq and (first == null or b.place < first.?)) first = b.place;
    }
    return first;
}

const Namespaces = struct {
    bytes: std.ArrayList(u8) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
    tables: [2]PositionTable = .{ .{}, .{} },
    declared: u64 = 0,
    uses: u64 = 0,

    const Key = enum { prefix, uri };

    const Binding = struct {
        start: usize,
        prefix_len: usize,
        uri_len: usize,
        first_with_uri: usize,
        shadows: ?usize,
        shadowed: bool = false,
        serial: u64,
        used: u64 = 0,
        same: ?[*]const u8 = null,
    };

    const Texts = struct {
        namespaces: *const Namespaces,
        key: Key,
        wanted: []const u8 = "",

        pub fn eql(self: Texts, position: u32) bool {
            return std.mem.eql(u8, self.namespaces.text(self.key, position), self.wanted);
        }

        pub fn len(self: Texts) usize {
            return self.namespaces.bindings.items.len;
        }

        pub fn at(self: Texts, position: usize) ?[]const u8 {
            const binding = &self.namespaces.bindings.items[position];
            const held = if (self.key == .prefix) !binding.shadowed else binding.first_with_uri == position;
            return if (held) self.namespaces.text(self.key, position) else null;
        }
    };

    fn deinit(self: *Namespaces, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
        self.bindings.deinit(allocator);
        for (&self.tables) |*table| table.deinit(allocator);
    }

    fn text(self: *const Namespaces, key: Key, index: usize) []const u8 {
        const binding = &self.bindings.items[index];
        const bytes = self.bytes.items[binding.start..][0 .. binding.prefix_len + binding.uri_len];
        return if (key == .prefix) bytes[0..binding.prefix_len] else bytes[binding.prefix_len..];
    }

    fn find(self: *const Namespaces, key: Key, wanted: []const u8) ?usize {
        var index = self.bindings.items.len;
        if (index > FEW_NAMESPACES) {
            const table = &self.tables[@intFromEnum(key)];
            const found = table.search(table.hashOf(wanted), Texts{ .namespaces = self, .key = key, .wanted = wanted });
            return if (found == .position) found.position else null;
        }
        while (index != 0) {
            index -= 1;
            if (std.mem.eql(u8, self.text(key, index), wanted)) return index;
        }
        return null;
    }

    fn resolve(self: *const Namespaces, prefix: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, prefix, "xml")) return XML_NAMESPACE;
        const index = self.find(.prefix, prefix) orelse return null;
        return self.text(.uri, self.bindings.items[index].first_with_uri);
    }

    fn add(self: *Namespaces, allocator: std.mem.Allocator, prefix: []const u8, uri: []const u8) error{OutOfMemory}!void {
        const count = self.bindings.items.len;
        if (count == std.math.maxInt(u32)) return error.OutOfMemory;
        try self.bindings.ensureUnusedCapacity(allocator, 1);
        try self.bytes.ensureUnusedCapacity(allocator, prefix.len + uri.len);
        const hashed = count >= FEW_NAMESPACES or self.tables[0].len != 0;
        if (hashed) try self.growTables(allocator);
        const shadows = self.find(.prefix, prefix);
        const with_uri = self.find(.uri, uri);
        if (hashed) {
            const position: u32 = @intCast(count);
            const prefixes, const uris = .{ &self.tables[0], &self.tables[1] };
            if (shadows) |hidden|
                prefixes.replace(prefixes.hashOf(prefix), @intCast(hidden), position)
            else
                _ = prefixes.insert(prefix, position, Texts{ .namespaces = self, .key = .prefix, .wanted = prefix });
            if (with_uri == null) _ = uris.insert(uri, position, Texts{ .namespaces = self, .key = .uri, .wanted = uri });
        }
        const start = self.bytes.items.len;
        self.bytes.appendSliceAssumeCapacity(prefix);
        self.bytes.appendSliceAssumeCapacity(uri);
        if (shadows) |hidden| self.bindings.items[hidden].shadowed = true;
        self.declared += 1;
        self.bindings.appendAssumeCapacity(.{
            .start = start,
            .prefix_len = prefix.len,
            .uri_len = uri.len,
            .first_with_uri = if (with_uri) |index| self.bindings.items[index].first_with_uri else count,
            .shadows = shadows,
            .serial = self.declared,
        });
    }

    noinline fn growTables(self: *Namespaces, allocator: std.mem.Allocator) error{OutOfMemory}!void {
        for (&self.tables, [_]Key{ .prefix, .uri }) |*table, key| {
            const texts: Texts = .{ .namespaces = self, .key = key };
            if (table.len != 0) {
                try table.reserve(allocator, texts);
            } else {
                try table.expect(allocator, 2 * FEW_NAMESPACES, texts);
                table.refill(texts);
            }
        }
    }

    fn truncate(self: *Namespaces, count: usize) void {
        if (self.bindings.items.len == count) return;
        while (self.bindings.items.len != count) {
            const position = self.bindings.items.len - 1;
            const binding = &self.bindings.items[position];
            const prefixes, const uris = .{ &self.tables[0], &self.tables[1] };
            if (prefixes.len != 0) {
                const hash = prefixes.hashOf(self.text(.prefix, position));
                if (binding.shadows) |hidden|
                    prefixes.replace(hash, @intCast(position), @intCast(hidden))
                else
                    prefixes.remove(hash, @intCast(position));
            }
            if (uris.len != 0 and binding.first_with_uri == position)
                uris.remove(uris.hashOf(self.text(.uri, position)), @intCast(position));
            if (binding.shadows) |hidden| self.bindings.items[hidden].shadowed = false;
            self.bytes.items.len = binding.start;
            self.bindings.items.len = position;
        }
    }

    fn cutTo(self: *Namespaces, bindings: usize, bytes: usize) void {
        self.bytes.items = self.bytes.allocatedSlice()[0..bytes];
        self.bindings.items = self.bindings.allocatedSlice()[0..bindings];
        for (self.bindings.items) |*binding| {
            binding.shadowed = false;
            if (binding.shadows) |hidden| self.bindings.items[hidden].shadowed = true;
        }
        for (&self.tables, [_]Key{ .prefix, .uri }) |*table, key| {
            if (table.len != 0) table.refill(Texts{ .namespaces = self, .key = key });
        }
    }
};

const Frame = struct {
    name_start: usize,
    name_len: usize,
    prefix_len: usize,
    binding_start: usize,
    opening_end: u64,
};

fn encodeChar(value: u21, buffer: *[4]u8) ?[]const u8 {
    if (!isXmlChar(value)) return null;
    return buffer[0 .. std.unicode.utf8Encode(value, buffer) catch return null];
}

fn namedEntity(name: []const u8) ?u21 {
    const entities = [_]struct { []const u8, u21 }{
        .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "apos", '\'' }, .{ "quot", '"' },
    };
    for (entities) |entity| {
        if (std.mem.eql(u8, name, entity[0])) return entity[1];
    }
    return null;
}

fn referenceDigit(number: u32, value: u8, base: u8) ?u32 {
    const next = number * base + (std.fmt.charToDigit(value, base) catch return null);
    return if (next > 0x10FFFF) null else next;
}

fn referenceValue(number: u32, digits: usize) ?u21 {
    if (digits == 0 or !isXmlChar(@intCast(number))) return null;
    return @intCast(number);
}

noinline fn bufferedEntityValue(bytes: []const u8, from: usize, quote: u8) ?usize {
    var position = from;
    while (true) {
        if (position == bytes.len) return null;
        if (bytes[position] == quote) return position;
        if (bytes[position] != '&') return null;
        position += (bufferedEntity(bytes[position..]) orelse return null).len;
        position += ordinaryAttributeRun(bytes[position..], quote);
    }
}

fn bufferedEntity(bytes: []const u8) ?struct { value: u21, len: usize } {
    std.debug.assert(bytes[0] == '&');
    const end = std.mem.indexOfScalarPos(u8, bytes, 1, ';') orelse return null;
    const body = bytes[1..end];
    if (body.len == 0 or body[0] != '#') return .{ .value = namedEntity(body) orelse return null, .len = end + 1 };
    const base: u8 = if (body.len > 1 and body[1] == 'x') 16 else 10;
    const digits = body[if (base == 16) 2 else 1..];
    var number: u32 = 0;
    for (digits) |digit| number = referenceDigit(number, digit, base) orelse return null;
    return .{ .value = referenceValue(number, digits.len) orelse return null, .len = end + 1 };
}

// --- XML writing ---

pub const WriterError = error{
    InvalidState,
    OverlappingBuffers,
    InvalidName,
    InvalidCharacter,
    InvalidNamespace,
    DuplicateAttribute,
    LimitExceeded,
    WriteFailed,
    OutOfMemory,
};

pub const Writer = struct {
    allocator: std.mem.Allocator,
    sink: *std.Io.Writer,
    guard: ?*const std.Io.Writer = null,
    state: WriterState = .initial,
    failure: ?WriterError = null,
    logical_offset: u64 = 0,
    offset_valid: bool = true,
    root_written: bool = false,
    frames: [MAX_DEPTH]WriterFrame = undefined,
    frame_count: usize = 0,
    open_names: std.ArrayList(u8) = .empty,
    attribute_names: std.ArrayList(u8) = .empty,
    namespaces: Namespaces = .{},
    fragment: bool = false,
    text_brackets: u2 = 0,
    binary_carry: [3]u8 = undefined,
    binary_carry_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, sink: *std.Io.Writer, options: struct { fragment: bool = false }) Writer {
        return .{
            .allocator = allocator,
            .sink = sink,
            .state = if (options.fragment) .epilog else .initial,
            .fragment = options.fragment,
        };
    }

    pub fn deinit(self: *Writer) void {
        self.open_names.deinit(self.allocator);
        self.attribute_names.deinit(self.allocator);
        self.namespaces.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn overlapsOutput(self: *const Writer, bytes: []const u8) bool {
        const guard = if (self.guard) |writer| writer.buffer else &.{};
        return overlaps(self.sink.buffer, bytes) or overlaps(guard, bytes);
    }

    pub fn byteOffset(self: *const Writer) ?u64 {
        if (!self.offset_valid) return null;
        return self.logical_offset;
    }

    pub fn startDocument(self: *Writer) WriterError!void {
        try self.check(.initial);
        try self.writeBytes("<?xml version=\"1.0\" encoding=\"UTF-8\"?>");
        self.state = .epilog;
    }

    pub fn startElement(self: *Writer, name: []const u8) WriterError!void {
        try self.checkAny();
        try self.checkInput(name);
        validateQName(name) catch |err| return self.fail(err);
        return self.startElementTrusted(name);
    }

    pub fn startElementTrusted(self: *Writer, name: []const u8) WriterError!void {
        try self.checkContent();
        if (self.state == .epilog and self.root_written) return self.fail(error.InvalidState);
        if (self.state != .epilog and self.state != .content and self.state != .start_tag) return self.fail(error.InvalidState);
        if (self.frame_count == MAX_DEPTH) return self.fail(error.LimitExceeded);
        if (self.state == .start_tag) {
            try self.checkOpening();
            try self.writeByte('>');
        }
        const name_start = self.open_names.items.len;
        self.open_names.appendSlice(self.allocator, name) catch return self.fail(error.OutOfMemory);
        self.frames[self.frame_count] = .{
            .name_start = name_start,
            .name_len = name.len,
            .attribute_start = self.attribute_names.items.len,
            .binding_start = self.namespaces.bindings.items.len,
        };
        self.frame_count += 1;
        if (self.frame_count == 1) self.root_written = true;
        self.state = .start_tag;
        try self.writeParts(.{ "<", name });
    }

    pub fn namespace(self: *Writer, prefix: ?[]const u8, uri: []const u8) WriterError!void {
        try self.check(.start_tag);
        try self.checkInput(prefix orelse "");
        try self.checkInput(uri);
        if (prefix) |value| {
            validateQName(value) catch |err| return self.fail(err);
            if (std.mem.indexOfScalar(u8, value, ':') != null or std.mem.eql(u8, value, "xmlns") or uri.len == 0)
                return self.fail(error.InvalidNamespace);
            if (std.mem.eql(u8, value, "xml") != std.mem.eql(u8, uri, XML_NAMESPACE)) return self.fail(error.InvalidNamespace);
        }
        if (std.mem.eql(u8, uri, XMLNS_NAMESPACE) or (prefix == null and std.mem.eql(u8, uri, XML_NAMESPACE)))
            return self.fail(error.InvalidNamespace);
        const frame = &self.frames[self.frame_count - 1];
        const actual_prefix = prefix orelse "";
        if (self.namespaces.find(.prefix, actual_prefix)) |index| if (index >= frame.binding_start) return self.fail(error.DuplicateAttribute);
        if (prefix != null) {
            var position = frame.attribute_start;
            while (position < self.attribute_names.items.len) {
                const name = self.recordedName(&position);
                if (name.len > actual_prefix.len and name[actual_prefix.len] == ':' and std.mem.startsWith(u8, name, actual_prefix))
                    return self.fail(error.InvalidNamespace);
            }
        }
        self.namespaces.add(self.allocator, actual_prefix, uri) catch return self.fail(error.OutOfMemory);
        try self.writeNamespace(actual_prefix, uri);
    }

    fn writeNamespace(self: *Writer, prefix: []const u8, uri: []const u8) WriterError!void {
        try self.writeParts(.{ if (prefix.len == 0) " xmlns" else " xmlns:", prefix, "=\"" });
        try self.writeEscaped(uri, .attribute);
        try self.writeByte('"');
    }

    pub fn scope(self: *Writer, prefix: []const u8, uri: []const u8) WriterError!void {
        if (!self.binds(prefix, uri)) try self.namespace(if (prefix.len == 0) null else prefix, uri);
    }

    pub fn binds(self: *Writer, prefix: []const u8, uri: []const u8) bool {
        const index = self.namespaces.find(.prefix, prefix) orelse
            return !self.fragment and std.mem.eql(u8, self.namespaceUri(prefix) orelse "", uri);
        const binding = &self.namespaces.bindings.items[index];
        if (binding.used == self.namespaces.uses and binding.same == uri.ptr and binding.uri_len == uri.len) return true;
        if (!std.mem.eql(u8, self.namespaces.text(.uri, index), uri)) return false;
        binding.used = self.namespaces.uses;
        binding.same = uri.ptr;
        return true;
    }

    pub fn forgetInput(self: *Writer) void {
        self.namespaces.uses += 1;
    }

    pub fn attributeTrusted(self: *Writer, name: []const u8, value: []const u8, record: bool) WriterError!void {
        try self.check(.start_tag);
        try self.checkInput(value);
        try self.writeAttribute(name, value, record);
    }

    pub fn attribute(self: *Writer, name: []const u8, value: []const u8) WriterError!void {
        try self.check(.start_tag);
        try self.checkInput(name);
        try self.checkInput(value);
        validateQName(name) catch |err| return self.fail(err);
        if (std.mem.eql(u8, name, "xmlns") or std.mem.startsWith(u8, name, "xmlns:"))
            return self.fail(error.InvalidNamespace);
        const prefix_end = std.mem.indexOfScalar(u8, name, ':');
        if (prefix_end) |colon| {
            if (self.namespaceUri(name[0..colon]) == null) return self.fail(error.InvalidNamespace);
        }
        const frame = &self.frames[self.frame_count - 1];
        var position = frame.attribute_start;
        while (frame.attributes <= FEW_ATTRIBUTES and position < self.attribute_names.items.len) {
            const previous = self.recordedName(&position);
            if (std.mem.eql(u8, previous, name) or (prefix_end != null and self.sameAttribute(previous, name, prefix_end.?)))
                return self.fail(error.DuplicateAttribute);
        }
        try self.writeAttribute(name, value, true);
    }

    fn recordedName(self: *const Writer, position: *usize) []const u8 {
        const length = std.mem.bytesToValue(usize, self.attribute_names.items[position.*..][0..@sizeOf(usize)]);
        const name = self.attribute_names.items[position.* + @sizeOf(usize) ..][0..length];
        position.* += @sizeOf(usize) + length;
        return name;
    }

    pub fn emptyElementTrusted(
        self: *Writer,
        comptime name: []const u8,
        comptime attributes: []const []const u8,
        values: *const [attributes.len]?[]const u8,
    ) bool {
        if (self.failure != null or self.binary_carry_len != 0 or self.frame_count == MAX_DEPTH) return false;
        if (self.state != .content) {
            if (self.state != .start_tag) return false;
            self.enterContent() catch return false;
        }
        var total: usize = "<".len + name.len + "/>".len;
        inline for (attributes, values) |attribute_name, value| if (value) |bytes| {
            total +|= bytes.len +| comptime (attribute_name.len + " =\"\"".len);
        };
        const available = self.sink.unusedCapacitySlice();
        if (available.len < total) return false;
        for (values) |value| if (value) |bytes| {
            if (self.overlapsOutput(bytes) or !needsNoEscape(bytes)) return false;
        };
        const next = std.math.add(u64, self.logical_offset, total) catch return false;
        var out = available.ptr;
        out = put(out, "<" ++ name);
        inline for (attributes, values) |attribute_name, value| if (value) |bytes| {
            out = put(out, " " ++ attribute_name ++ "=\"");
            copyShort(out, bytes);
            out = put(out + bytes.len, "\"");
        };
        _ = put(out, "/>");
        self.sink.advance(total);
        self.logical_offset = next;
        self.text_brackets = 0;
        return true;
    }

    inline fn put(out: [*]u8, comptime bytes: []const u8) [*]u8 {
        out[0..bytes.len].* = bytes[0..bytes.len].*;
        return out + bytes.len;
    }

    pub fn text(self: *Writer, value: []const u8) WriterError!void {
        try self.checkContent();
        try self.checkInput(value);
        try self.enterContent();
        try self.writeEscaped(value, .text);
    }

    pub fn binary(self: *Writer, wire: []const u8) WriterError!void {
        try self.binaryPart(wire);
        try self.binaryEnd();
    }

    pub fn binaryPart(self: *Writer, wire: []const u8) WriterError!void {
        try self.checkAny();
        try self.checkInput(wire);
        try self.enterContent();
        var rest = wire;
        if (self.binary_carry_len != 0) {
            const take = @min(3 - self.binary_carry_len, rest.len);
            @memcpy(self.binary_carry[self.binary_carry_len..][0..take], rest[0..take]);
            self.binary_carry_len += take;
            rest = rest[take..];
            if (self.binary_carry_len < 3) return;
            try self.encodeBase64(&self.binary_carry);
            self.binary_carry_len = 0;
        }
        const whole = rest.len / 3 * 3;
        try self.encodeBase64(rest[0..whole]);
        @memcpy(self.binary_carry[0 .. rest.len - whole], rest[whole..]);
        self.binary_carry_len = rest.len - whole;
    }

    pub fn binaryEnd(self: *Writer) WriterError!void {
        try self.checkAny();
        const length = self.binary_carry_len;
        self.binary_carry_len = 0;
        try self.encodeBase64(self.binary_carry[0..length]);
    }

    pub fn endElement(self: *Writer) WriterError!void {
        try self.checkContent();
        if (self.state != .start_tag and self.state != .content) return self.fail(error.InvalidState);
        std.debug.assert(self.frame_count != 0);
        const frame = self.frames[self.frame_count - 1];
        const name = self.open_names.items[frame.name_start..][0..frame.name_len];
        if (self.state == .start_tag) {
            try self.checkOpening();
            try self.writeBytes("/>");
        } else {
            try self.writeParts(.{ "</", name, ">" });
        }
        self.frame_count -= 1;
        self.open_names.items.len = frame.name_start;
        self.attribute_names.items.len = frame.attribute_start;
        self.namespaces.truncate(frame.binding_start);
        self.text_brackets = 0;
        self.state = if (self.frame_count == 0) .epilog else .content;
    }

    pub fn endDocument(self: *Writer) WriterError!void {
        try self.check(.epilog);
        if (!self.root_written) return self.fail(error.InvalidState);
        self.state = .done;
    }

    pub fn namespaceUri(self: *const Writer, prefix: []const u8) ?[]const u8 {
        return self.namespaces.resolve(prefix) orelse if (prefix.len == 0) "" else null;
    }

    fn checkInput(self: *Writer, bytes: []const u8) WriterError!void {
        if (self.overlapsOutput(bytes)) {
            @branchHint(.cold);
            return self.fail(error.OverlappingBuffers);
        }
    }

    fn encodeBase64(self: *Writer, wire: []const u8) WriterError!void {
        var encoded: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < wire.len) {
            const available = self.sink.unusedCapacitySlice();
            const direct_length = @min(wire.len - offset, available.len / 4 * 3);
            if (direct_length != 0) {
                const required = base64.encodedSize(direct_length) catch return self.fail(error.LimitExceeded);
                const next = std.math.add(u64, self.logical_offset, required) catch return self.fail(error.LimitExceeded);
                const value = base64.encode(available, wire[offset..][0..direct_length]) catch return self.fail(error.LimitExceeded);
                self.sink.advance(value.len);
                self.logical_offset = next;
                offset += direct_length;
                continue;
            }
            const length = @min(wire.len - offset, encoded.len / 4 * 3);
            const value = base64.encode(&encoded, wire[offset..][0..length]) catch return self.fail(error.LimitExceeded);
            try self.writeBytes(value);
            offset += length;
        }
        if (wire.len != 0) self.text_brackets = 0;
    }

    fn check(self: *Writer, expected: WriterState) WriterError!void {
        try self.checkAny();
        if (self.state != expected) return self.fail(error.InvalidState);
    }

    fn checkAny(self: *Writer) WriterError!void {
        if (self.failure) |failure| return failure;
    }

    fn checkContent(self: *Writer) WriterError!void {
        try self.checkAny();
        if (self.binary_carry_len != 0) return self.fail(error.InvalidState);
    }

    fn enterContent(self: *Writer) WriterError!void {
        if (self.state != .start_tag and self.state != .content) return self.fail(error.InvalidState);
        if (self.state != .start_tag) return;
        try self.checkOpening();
        try self.writeByte('>');
        self.state = .content;
    }

    fn checkOpening(self: *Writer) WriterError!void {
        const frame = &self.frames[self.frame_count - 1];
        const name = self.open_names.items[frame.name_start..][0..frame.name_len];
        if (!self.fragment) if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
            if (self.namespaceUri(name[0..colon]) == null) return self.fail(error.InvalidNamespace);
        };
        if (frame.attributes > FEW_ATTRIBUTES) try self.checkRepeats(frame);
    }

    noinline fn checkRepeats(self: *Writer, frame: *const WriterFrame) WriterError!void {
        const names = self.allocator.alloc(Named, frame.attributes) catch return self.fail(error.OutOfMemory);
        defer self.allocator.free(names);
        var position = frame.attribute_start;
        for (names) |*name| {
            const raw = self.recordedName(&position);
            const colon = std.mem.indexOfScalar(u8, raw, ':');
            name.* = .{
                .uri = if (colon) |at| self.namespaceUri(raw[0..at]) else null,
                .local = if (colon) |at| raw[at + 1 ..] else raw,
                .place = position,
            };
        }
        if (firstRepeat(names) != null) return self.fail(error.DuplicateAttribute);
    }

    fn writeAttribute(self: *Writer, name: []const u8, value: []const u8, record: bool) WriterError!void {
        if (record) {
            self.frames[self.frame_count - 1].attributes += 1;
            self.attribute_names.appendSlice(self.allocator, std.mem.asBytes(&name.len)) catch return self.fail(error.OutOfMemory);
            self.attribute_names.appendSlice(self.allocator, name) catch return self.fail(error.OutOfMemory);
        }
        if (needsNoEscape(value)) return self.writeParts(.{ " ", name, "=\"", value, "\"" });
        try self.writeByte(' ');
        try self.writeBytes(name);
        try self.writeBytes("=\"");
        try self.writeEscaped(value, .attribute);
        try self.writeByte('"');
    }

    fn sameAttribute(self: *const Writer, a: []const u8, b: []const u8, b_colon: usize) bool {
        const a_colon = std.mem.indexOfScalar(u8, a, ':') orelse return false;
        if (!std.mem.eql(u8, a[a_colon + 1 ..], b[b_colon + 1 ..])) return false;
        const a_uri = self.namespaceUri(a[0..a_colon]) orelse return false;
        return a_uri.ptr == (self.namespaceUri(b[0..b_colon]) orelse return false).ptr;
    }

    fn fail(self: *Writer, failure: WriterError) WriterError {
        if (self.failure == null) self.failure = failure;
        if (failure == error.WriteFailed) self.offset_valid = false;
        return failure;
    }

    fn writeBytes(self: *Writer, bytes: []const u8) WriterError!void {
        const next = std.math.add(u64, self.logical_offset, bytes.len) catch return self.fail(error.LimitExceeded);
        self.sink.writeAll(bytes) catch return self.fail(error.WriteFailed);
        self.logical_offset = next;
    }

    fn writeParts(self: *Writer, parts: anytype) WriterError!void {
        var total: usize = 0;
        inline for (parts) |part| total += part.len;
        const available = self.sink.unusedCapacitySlice();
        if (available.len < total) {
            inline for (parts) |part| try self.writeBytes(part);
            return;
        }
        const next = std.math.add(u64, self.logical_offset, total) catch return self.fail(error.LimitExceeded);
        var position: usize = 0;
        inline for (parts) |part| {
            if (@TypeOf(part) == []const u8)
                copyShort(available[position..].ptr, part)
            else
                @memcpy(available[position..][0..part.len], part);
            position += part.len;
        }
        self.sink.advance(total);
        self.logical_offset = next;
    }

    fn writeByte(self: *Writer, byte: u8) WriterError!void {
        try self.writeBytes(&.{byte});
    }

    fn writeEscaped(self: *Writer, value: []const u8, comptime place: enum { attribute, text }) WriterError!void {
        var plain_start: usize = 0;
        var index: usize = 0;
        var brackets: u2 = if (place == .text) self.text_brackets else 0;
        while (index < value.len) {
            const plain = if (place == .attribute)
                ordinaryAttributeRun(value[index..], '"')
            else if (brackets == 0)
                ordinaryTextRun(value[index..], value.len - index)
            else
                0;
            if (plain != 0) {
                index += plain;
                continue;
            }
            const start = index;
            const codepoint = decodeValue(value, &index) catch |err| return self.fail(err);
            if (!isXmlChar(codepoint)) return self.fail(error.InvalidCharacter);
            const closes_cdata = codepoint == '>' and brackets == 2;
            brackets = if (codepoint == ']') @min(brackets + 1, 2) else 0;
            const replacement: []const u8 = switch (codepoint) {
                '&' => "&amp;",
                '<' => "&lt;",
                '\r' => "&#xD;",
                '>' => if (closes_cdata) "&gt;" else continue,
                '"' => if (place == .attribute) "&quot;" else continue,
                '\t' => if (place == .attribute) "&#x9;" else continue,
                '\n' => if (place == .attribute) "&#xA;" else continue,
                else => continue,
            };
            if (plain_start != start) try self.writeBytes(value[plain_start..start]);
            try self.writeBytes(replacement);
            plain_start = index;
        }
        if (plain_start != value.len) try self.writeBytes(value[plain_start..]);
        if (place == .text) self.text_brackets = brackets;
    }
};

const WriterState = enum {
    initial,
    start_tag,
    content,
    epilog,
    done,
};

const WriterFrame = struct {
    name_start: usize,
    name_len: usize,
    attribute_start: usize,
    attributes: usize = 0,
    binding_start: usize,
};

fn validateQName(name: []const u8) WriterError!void {
    if (name.len == 0) return error.InvalidName;
    var colon_seen = false;
    var segment_start = true;
    for (name) |byte| {
        if (byte == ':') {
            if (colon_seen or segment_start) return error.InvalidName;
            colon_seen = true;
            segment_start = true;
            continue;
        }
        if (segment_start) {
            if (!isAsciiNameStart(byte)) return error.InvalidName;
            segment_start = false;
        } else if (!isAsciiNameChar(byte)) {
            return error.InvalidName;
        }
    }
    if (segment_start) return error.InvalidName;
}

fn decodeValue(value: []const u8, index: *usize) WriterError!u21 {
    const first = value[index.*];
    if (first < 0x80) {
        index.* += 1;
        return first;
    }
    const length: usize = std.unicode.utf8ByteSequenceLength(first) catch return error.InvalidCharacter;
    if (length > value.len - index.*) return error.InvalidCharacter;
    const codepoint = std.unicode.utf8Decode(value[index.* .. index.* + length]) catch return error.InvalidCharacter;
    index.* += length;
    return codepoint;
}

// --- Tests ---

fn inEncoding(buffer: []u8, text: []const u8, encoding: ?std.builtin.Endian) []const u8 {
    const endian = encoding orelse return text;
    std.mem.writeInt(u16, buffer[0..2], 0xfeff, endian);
    for (text, 0..) |byte, i| std.mem.writeInt(u16, buffer[2 + 2 * i ..][0..2], byte, endian);
    return buffer[0 .. 2 + 2 * text.len];
}

fn writeBinaryCase(writer: *Writer, wire: []const u8, direct: bool, prefix: []const u8) WriterError!void {
    try writer.startDocument();
    try writer.startElement("binary");
    try writer.text(prefix);
    if (direct) {
        try writer.binary(wire);
    } else if (wire.len == 0) {
        try writer.text("");
    } else {
        var encoded: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < wire.len) {
            const length = @min(wire.len - offset, encoded.len / 4 * 3);
            try writer.text(std.base64.standard.Encoder.encode(&encoded, wire[offset..][0..length]));
            offset += length;
        }
    }
    try writer.text(">");
    try writer.endElement();
    try writer.endDocument();
}

test "[property] - [mzML XML writer]: generated Base64 preserves text state, offsets, and sink failures" {
    var wire: [6145]u8 = undefined;
    for (&wire, 0..) |*byte, i| byte.* = @truncate(i);
    var output: [2][9000]u8 = undefined;
    for ([_]usize{ 0, 1, 2, 3, 3071, 3072, 3073, wire.len }) |length| {
        for ([_]usize{ 0, 8, 48, 49, 100, 4096, 8192, output[0].len }) |capacity| {
            for ([_][]const u8{ "", "]]" }) |prefix| {
                var lengths: [2]usize = undefined;
                var offsets: [2]?u64 = undefined;
                var failures: [2]?WriterError = .{ null, null };
                for (0..2) |i| {
                    var sink = std.Io.Writer.fixed(output[i][0..capacity]);
                    var writer = Writer.init(std.testing.allocator, &sink, .{});
                    defer writer.deinit();
                    writeBinaryCase(&writer, wire[0..length], i == 1, prefix) catch |err| {
                        failures[i] = err;
                        try std.testing.expectError(err, writer.binary(""));
                    };
                    lengths[i] = sink.buffered().len;
                    offsets[i] = writer.byteOffset();
                    if (failures[i] == null) try std.testing.expectError(error.InvalidState, writer.binary(""));
                }
                try std.testing.expectEqual(failures[0], failures[1]);
                try std.testing.expectEqual(offsets[0], offsets[1]);
                try std.testing.expectEqualSlices(u8, output[0][0..lengths[0]], output[1][0..lengths[1]]);
            }
        }
    }
}

test "[unit] - [mzML XML cursor]: skips declarations, comments, processing instructions, and decodes text" {
    const source = "<?xml version='1.0' encoding='UTF-8'?><?p?><!-- - --><p:mzML xmlns:p='" ++ NAMESPACE ++
        "'><p:child xmlns:q='" ++ XSI ++ "' q:schemaLocation='a&amp;b'>A&amp;B<![CDATA[<x>]]></p:child></p:mzML>";
    var input = std.Io.Reader.fixed(source);
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();

    try cursor.advance(false);
    try std.testing.expectEqualStrings("p:mzML", cursor.current.?.data.start_element.name.raw);
    try cursor.advance(false);
    const child = cursor.current.?.data.start_element;
    try std.testing.expectEqualStrings("p:child", child.name.raw);
    try std.testing.expectEqualStrings("a&b", child.attribute(XSI, "schemaLocation").?.value);
    try cursor.advance(true);
    try std.testing.expectEqualStrings("A", cursor.current.?.data.text.bytes);
    try cursor.advance(true);
    try std.testing.expectEqualStrings("&B", cursor.current.?.data.text.bytes);
    try cursor.advance(true);
    try std.testing.expectEqualStrings("<x>", cursor.current.?.data.text.bytes);
    try cursor.advance(false);
    try std.testing.expectEqual(.end_element, std.meta.activeTag(cursor.current.?.data));
    try cursor.advance(false);
    try std.testing.expectEqualStrings("p:mzML", cursor.current.?.data.end_element.name.raw);
    try cursor.advance(false);
    try std.testing.expectEqual(@as(?Event, null), cursor.current);
    try std.testing.expectError(error.UnexpectedEnd, cursor.advance(false));
}

test "[unit] - [mzML XML cursor]: a written fragment declares its scope once and nested elements their own" {
    const source = "<r xmlns='urn:d' xmlns:a='urn:a'><f xmlns:b='urn:b'><a:x b:y='1' a:y='2'>" ++
        "<c xmlns='' xmlns:a='urn:a2'><a:z/></c><d xmlns:b='urn:b'/></a:x></f></r>";
    var input = std.Io.Reader.fixed(source);
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();
    try cursor.advanceFragment(false);
    try cursor.advanceFragment(false);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try cursor.copyElement(&output);
    try std.testing.expectEqualStrings("<f xmlns=\"urn:d\" xmlns:a=\"urn:a\" xmlns:b=\"urn:b\"><a:x b:y=\"1\" a:y=\"2\">" ++
        "<c xmlns=\"\" xmlns:a=\"urn:a2\"><a:z/></c><d/></a:x></f>", output.written());
}

test "[edge] - [mzML XML cursor]: a fragment declares the namespaces it uses when very many are in scope" {
    const fragment = "<f p1:a=\"p2:x and p3:y\" b=\"q:z\"><p4:e>see p5:name</p4:e><p6:g xmlns:p7=\"urn:own\" p7:h=\"p1:i\"/></f>";
    const own = " p1:a" ++ fragment["<f p1:a".len..];
    const used = "<f xmlns=\"urn:d\" xmlns:p1=\"urn:1\" xmlns:p2=\"urn:2\" xmlns:p3=\"urn:3\" xmlns:p4=\"urn:4\" xmlns:p5=\"urn:5\" xmlns:p6=\"urn:6\"";
    for ([_]usize{ FEW_NAMESPACES - 1, FEW_NAMESPACES, 1000 }) |count| {
        var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer source.deinit();
        var all: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer all.deinit();
        try source.writer.writeAll("<r xmlns=\"urn:d\"");
        for (0..count) |i| try source.writer.print(" xmlns:p{d}=\"urn:{d}\"", .{ i, i });
        try all.writer.print("<f{s}", .{source.written()["<r".len..]});
        try source.writer.print(">{s}</r>", .{fragment});
        var input = std.Io.Reader.fixed(source.written());
        var cursor = try Cursor.init(std.testing.allocator, &input);
        defer cursor.deinit();
        try cursor.advanceFragment(false);
        try cursor.advanceFragment(false);
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        try cursor.copyElement(&output);
        const expected = if (count < FEW_NAMESPACES) all.written() else used;
        try std.testing.expectStringStartsWith(output.written(), expected);
        try std.testing.expectEqualStrings(own, output.written()[expected.len..]);
        try cursor.advanceFragment(false);
        try std.testing.expectEqualStrings("r", cursor.current.?.data.end_element.name.raw);
    }
}

test "[property] - [mzML XML cursor]: finds a repeated attribute among any number of them, and the earliest one" {
    for ([_]usize{ 2, FEW_ATTRIBUTES - 3, FEW_ATTRIBUTES - 2, FEW_ATTRIBUTES, FEW_ATTRIBUTES + 1, 500 }) |count| {
        for ([_]?[2][]const u8{ null, .{ "id", "id" }, .{ "a:id", "a:id" }, .{ "a:id", "b:id" }, .{ "xmlns:c", "xmlns:c" } }) |repeated| {
            for ([_]usize{ 0, (count - 1) / 2 }) |first| {
                var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
                defer source.deinit();
                try source.writer.writeAll("<mzML xmlns='" ++ NAMESPACE ++ "' xmlns:a='urn:t' xmlns:b='urn:t'");
                var expected: usize = 0;
                for (0..count) |i| {
                    expected = source.written().len + 1;
                    const name: ?[]const u8 = if (i == first) "id" else if (i + 1 == count) "a:id" else null;
                    if (repeated) |names| {
                        if (i == first or i + 1 == count) {
                            try source.writer.print(" {s}='urn:{d}'", .{ names[@intFromBool(i != first)], i });
                            continue;
                        }
                    } else if (name) |unlike| {
                        try source.writer.print(" {s}='{d}'", .{ unlike, i });
                        continue;
                    }
                    try source.writer.print(" n{d}='{d}'", .{ i, i });
                }
                if (repeated) |names| if (names[1][0] != 'b') try source.writer.print(" {s}='urn:again'", .{names[0]});
                try source.writer.writeAll("/>");
                var input = std.Io.Reader.fixed(source.written());
                var cursor = try Cursor.init(std.testing.allocator, &input);
                defer cursor.deinit();
                if (repeated == null) {
                    try cursor.advance(false);
                    try std.testing.expectEqual(count, cursor.current.?.data.start_element.attributes.len);
                } else {
                    try std.testing.expectError(error.InvalidXml, cursor.advance(false));
                    try std.testing.expectEqual(Rule.duplicate_attribute, cursor.xml_rule.?);
                    try std.testing.expectEqual(expected, cursor.offset);
                }
            }
        }
    }
}

test "[property] - [mzML XML namespaces]: the newest binding of a prefix and the first of a URI are found as by a plain search" {
    const allocator = std.testing.allocator;
    var state = std.Random.DefaultPrng.init(0x6d7a);
    const random = state.random();
    var namespaces: Namespaces = .{};
    defer namespaces.deinit(allocator);
    var plain: [400][2]u8 = undefined;
    var ends: [401]usize = @splat(0);
    var count: usize = 0;
    for (0..3000) |_| {
        switch (random.uintLessThan(u8, 12)) {
            0 => {
                const kept = random.uintAtMost(usize, count);
                namespaces.truncate(kept);
                count = random.intRangeAtMost(usize, kept, count);
                if (count != kept or random.boolean()) namespaces.cutTo(count, ends[count]);
            },
            else => if (count != plain.len) {
                plain[count] = .{ random.uintLessThan(u8, 120), random.uintLessThan(u8, 120) };
                try namespaces.add(allocator, plain[count][0..1], plain[count][1..]);
                count += 1;
                ends[count] = namespaces.bytes.items.len;
            },
        }
        try std.testing.expectEqual(count, namespaces.bindings.items.len);
        for (0..6) |_| {
            const byte = random.uintLessThan(u8, 120);
            var newest: ?usize = null;
            var first: ?usize = null;
            for (plain[0..count], 0..) |pair, i| {
                if (pair[0] == byte) newest = i;
                if (pair[1] == byte and first == null) first = i;
            }
            const wanted: [1]u8 = .{byte};
            try std.testing.expectEqual(newest, namespaces.find(.prefix, &wanted));
            const found = namespaces.find(.uri, &wanted);
            try std.testing.expectEqual(first, if (found) |index| namespaces.bindings.items[index].first_with_uri else null);
            if (newest) |index| {
                const same = for (plain[0..count], 0..) |pair, i| {
                    if (pair[1] == plain[index][1]) break i;
                } else unreachable;
                try std.testing.expectEqual(namespaces.text(.uri, same).ptr, namespaces.resolve(&wanted).?.ptr);
            }
        }
    }
}

test "[edge] - [mzML XML cursor]: reads a declaration, names, and values far longer than any buffer" {
    const length = 100_000;
    const long = try std.testing.allocator.alloc(u8, length);
    defer std.testing.allocator.free(long);
    @memset(long, 'x');
    const spaces = try std.testing.allocator.alloc(u8, length);
    defer std.testing.allocator.free(spaces);
    @memset(spaces, ' ');
    const source = try std.mem.concat(std.testing.allocator, u8, &.{
        "<?xml version='1.0'", spaces, "?><mzML xmlns='" ++ NAMESPACE ++ "'><", long, " ", long, "='&lt;", long, "'/></mzML>",
    });
    defer std.testing.allocator.free(source);
    var buffer: [64]u8 = undefined;
    var fixed = std.Io.Reader.fixed(source);
    var pieces: std.testing.Reader = .init(&buffer, &.{.{ .buffer = source }});
    for ([_]*std.Io.Reader{ &fixed, &pieces.interface }) |input| {
        var cursor = try Cursor.init(std.testing.allocator, input);
        defer cursor.deinit();
        try cursor.advance(false);
        try cursor.advance(false);
        const start = cursor.current.?.data.start_element;
        try std.testing.expectEqualStrings(long, start.name.raw);
        try std.testing.expectEqualStrings(long, start.attributes[0].name.raw);
        try std.testing.expectEqual(length + 1, start.attributes[0].value.len);
        for (0..2) |_| try cursor.advance(false);
        try std.testing.expectEqualStrings("mzML", cursor.current.?.data.end_element.name.raw);
    }
}

test "[property] - [mzML XML cursor]: decodes Latin-1 attributes, text, and CDATA across refills" {
    var latin1: [128]u8 = undefined;
    var utf8: [256]u8 = undefined;
    for (&latin1, 0..) |*byte, i| {
        byte.* = @intCast(128 + i);
        utf8[2 * i] = 0xc2 + @as(u8, @intCast(i / 64));
        utf8[2 * i + 1] = 0x80 + @as(u8, @intCast(i % 64));
    }
    const source = try std.fmt.allocPrint(std.testing.allocator, "<?xml version='1.0' encoding='ISO-8859-1'?><mzML xmlns='" ++ NAMESPACE ++
        "' value='{s}'>{s}<![CDATA[{s}]]></mzML>", .{ latin1, latin1, latin1 });
    defer std.testing.allocator.free(source);
    var buffer: [4096]u8 = undefined;
    for ([_]usize{ 1, 7, buffer.len }) |size| {
        var input: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = source }});
        input.artificial_limit = .limited(size);
        var cursor = try Cursor.init(std.testing.allocator, &input.interface);
        defer cursor.deinit();
        try cursor.advance(false);
        try std.testing.expectEqualStrings(&utf8, cursor.current.?.data.start_element.attributeRaw("value").?.value);
        try cursor.advance(true);
        try std.testing.expectEqualStrings(&utf8, cursor.current.?.data.text.bytes);
        try std.testing.expectEqual(@as(u64, latin1.len), cursor.current.?.span.end - cursor.current.?.span.start);
        try cursor.advance(true);
        try std.testing.expectEqualStrings(&utf8, cursor.current.?.data.text.bytes);
        try cursor.advance(false);
        try std.testing.expectEqual(@as(u64, source.len - "</mzML>".len), cursor.current.?.span.start);
        try cursor.advance(false);
        try std.testing.expectEqual(null, cursor.current);
    }
}

test "[failure] - [mzML XML cursor]: keeps encoding errors distinct from Latin-1 decoding" {
    const cases = .{
        .{ "<?xml version='1.0' encoding='windows-1252'?><mzML/>", error.UnsupportedEncoding },
        .{ "\xef\xbb\xbf<?xml version='1.0' encoding='ISO-8859-1'?><mzML/>", error.InvalidEncoding },
        .{ "<?xml version='1.0' encoding='UTF-8'?><mzML value='\xe9'/>", error.InvalidEncoding },
        .{ "<?xml version='1.0' encoding='ISO-8859-1'?><mzML value='\x00'/>", error.InvalidXml },
    };
    inline for (cases) |case| {
        var input = std.Io.Reader.fixed(case[0]);
        var cursor = try Cursor.init(std.testing.allocator, &input);
        defer cursor.deinit();
        try std.testing.expectError(case[1], cursor.advance(false));
    }
    const declaration = "<?xml version='1.0' encoding='ISO-8859-1'?><mzML/>";
    var bytes: [2 + declaration.len * 2]u8 = undefined;
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        var input = std.Io.Reader.fixed(inEncoding(&bytes, declaration, endian));
        var cursor = try Cursor.init(std.testing.allocator, &input);
        defer cursor.deinit();
        try std.testing.expectError(error.InvalidEncoding, cursor.advance(false));
    }
}

test "[failure] - [mzML XML cursor]: rejects malformed names, namespace declarations, and XML targets" {
    const cases = .{
        .{ "<mzML xmlns='" ++ NAMESPACE ++ "'><p:1bad/></mzML>", 1 },
        .{ "<mzML xmlns='" ++ NAMESPACE ++ "' xmlns:p='one' xmlns:p='two'/>", 0 },
        .{ "<mzML xmlns='" ++ NAMESPACE ++ "'><?xml version='1.0'?><child/></mzML>", 1 },
    };
    inline for (cases) |case| {
        var input = std.Io.Reader.fixed(case[0]);
        var cursor = try Cursor.init(std.testing.allocator, &input);
        defer cursor.deinit();
        for (0..case[1]) |_| try cursor.advance(false);
        try std.testing.expectError(error.InvalidXml, cursor.advance(false));
    }
}

test "[property] - [mzML XML cursor]: preserves qualified names and namespace restoration across refills" {
    const root = "<m:mzML xmlns='" ++ NAMESPACE ++ "' xmlns:m='" ++ NAMESPACE ++ "' xmlns:a='urn:outer'>";
    const first = "<m:child \r\n a:value \t= \r'one' />";
    const second = "<child xmlns:a='urn:inner' a:value='two'>";
    const closing = "</child \t>";
    const last = "<m:child a:value='three'/>";
    const source = root ++ first ++ second ++ closing ++ last ++ "</m:mzML>";
    const Expected = struct { token: []const u8, raw: []const u8, prefix: ?[]const u8, local: []const u8, opening: bool };
    const expected = [_]Expected{
        .{ .token = root, .raw = "m:mzML", .prefix = "m", .local = "mzML", .opening = true },
        .{ .token = first, .raw = "m:child", .prefix = "m", .local = "child", .opening = true },
        .{ .token = "", .raw = "m:child", .prefix = "m", .local = "child", .opening = false },
        .{ .token = second, .raw = "child", .prefix = null, .local = "child", .opening = true },
        .{ .token = closing, .raw = "child", .prefix = null, .local = "child", .opening = false },
        .{ .token = last, .raw = "m:child", .prefix = "m", .local = "child", .opening = true },
        .{ .token = "", .raw = "m:child", .prefix = "m", .local = "child", .opening = false },
        .{ .token = "</m:mzML>", .raw = "m:mzML", .prefix = "m", .local = "mzML", .opening = false },
    };
    var utf16: [source.len * 2 + 2]u8 = undefined;
    var buffer: [source.len * 2 + 2]u8 = undefined;
    for ([_]?std.builtin.Endian{ null, .little, .big }) |encoding| {
        const bytes = inEncoding(&utf16, source, encoding);
        for ([_]usize{ 4, 7, 16, 31, 64, buffer.len }) |size| {
            var input: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = bytes }});
            input.artificial_limit = .limited(size);
            var cursor = try Cursor.init(std.testing.allocator, &input.interface);
            defer cursor.deinit();
            var child: usize = 0;
            const scale: u64 = if (encoding != null) 2 else 1;
            var offset: u64 = if (encoding != null) 2 else 0;
            for (expected) |item| {
                try cursor.advance(false);
                const event = cursor.current.?;
                try std.testing.expectEqual(item.opening, event.data == .start_element);
                const name = if (item.opening) event.data.start_element.name else event.data.end_element.name;
                try std.testing.expectEqualStrings(item.raw, name.raw);
                try std.testing.expectEqualStrings(item.local, name.expanded.local);
                try std.testing.expectEqualDeep(item.prefix, name.expanded.prefix);
                try std.testing.expectEqualStrings(NAMESPACE, name.expanded.namespace_uri.?);
                try std.testing.expectEqual(offset, event.span.start);
                offset += item.token.len * scale;
                try std.testing.expectEqual(offset, event.span.end);
                if (item.opening and std.mem.eql(u8, item.local, "child")) {
                    const attribute = event.data.start_element.attributes[0];
                    try std.testing.expectEqualStrings("a:value", attribute.name.raw);
                    try std.testing.expectEqualStrings(([_][]const u8{ "one", "two", "three" })[child], attribute.value);
                    try std.testing.expectEqualStrings("a", attribute.name.expanded.prefix.?);
                    try std.testing.expectEqualStrings("value", attribute.name.expanded.local);
                    try std.testing.expectEqualStrings(
                        if (child == 1) "urn:inner" else "urn:outer",
                        attribute.name.expanded.namespace_uri.?,
                    );
                    child += 1;
                }
            }
            try cursor.advance(false);
            try std.testing.expectEqual(null, cursor.current);
        }
    }
}

test "[property] - [mzML XML cursor]: preserves attribute openings across refills" {
    var utf8: [256]u8 = undefined;
    var utf16: [514]u8 = undefined;
    var buffer: [514]u8 = undefined;
    for ([_][]const u8{ "='", "=\"", " = '", "\t=\r\n\"", "= '" }) |opening| {
        const source = try std.fmt.bufPrint(&utf8, "<mzML xmlns='{s}' a{s}x&amp;y{c}/>", .{ NAMESPACE, opening, opening[opening.len - 1] });
        for ([_]?std.builtin.Endian{ null, .little, .big }) |encoding| {
            const bytes = inEncoding(&utf16, source, encoding);
            for ([_]usize{ 4, 5, 7, 16, 64, buffer.len }) |size| {
                var input: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = bytes }});
                input.artificial_limit = .limited(size);
                var cursor = try Cursor.init(std.testing.allocator, &input.interface);
                defer cursor.deinit();
                try cursor.advance(false);
                const event = cursor.current.?;
                const start = event.data.start_element;
                try std.testing.expectEqualStrings("a", start.attributes[0].name.raw);
                try std.testing.expectEqualStrings("x&y", start.attributes[0].value);
                try std.testing.expectEqual(@as(u64, bytes.len), event.span.end);
                try cursor.advance(false);
                try std.testing.expectEqual(.end_element, std.meta.activeTag(cursor.current.?.data));
                try std.testing.expectEqual(@as(u64, bytes.len), cursor.current.?.span.end);
                try cursor.advance(false);
                try std.testing.expectEqual(null, cursor.current);
            }
        }
    }
}

fn scalarTextRun(bytes: []const u8, limit: usize) usize {
    var length: usize = 0;
    while (length < @min(bytes.len, limit)) : (length += 1) {
        const byte = bytes[length];
        if (byte < 0x20 or byte >= 0x80 or byte == '<' or byte == '&' or byte == ']') break;
    }
    return length;
}

test "[property] - [mzML XML cursor]: stops at the same byte as the scalar scan for every byte value at offsets 0 to 63 and at each buffer end" {
    var buffer: [200]u8 = undefined;
    for (0..256) |value| for (0..64) |offset| for ([_]usize{ 0, 64, 128 }) |block| {
        @memset(&buffer, 'A');
        const position = block + offset;
        buffer[position] = @intCast(value);
        for ([_]usize{ position + 1, position + 33, 100, 160, 200 }) |length| {
            if (length > buffer.len or length <= position) continue;
            for ([_]usize{ length, position, 70 }) |limit| {
                const bytes = buffer[0..length];
                try std.testing.expectEqual(scalarTextRun(bytes, limit), ordinaryTextRun(bytes, limit));
            }
        }
    };
    @memset(&buffer, 'A');
    for (0..buffer.len + 1) |length| try std.testing.expectEqual(length, ordinaryTextRun(buffer[0..length], length));
}

test "[edge] - [mzML XML cursor]: ends a text run at a stop byte anywhere in its last 32 bytes" {
    var buffer: [128]u8 = undefined;
    for (64..128) |length| for (length - 32..length) |position| for ([_]u8{ '<', '&', ']', 0x1f, 0x80, 0xff }) |stop| {
        @memset(&buffer, 'z');
        buffer[position] = stop;
        try std.testing.expectEqual(position, ordinaryTextRun(buffer[0..length], length));
    };
}

test "[property] - [mzML XML cursor]: quoted runs stop at the first exceptional byte" {
    var storage: [128]u8 = undefined;
    for ([_]u8{ '\'', '"' }) |quote| {
        for ([_]usize{ 0, 1, 7, 15 }) |alignment| {
            for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 96 }) |length| {
                const bytes = storage[alignment..][0..length];
                @memset(bytes, 'x');
                try std.testing.expectEqual(length, ordinaryAttributeRun(bytes, quote));
                for (0..length) |position| {
                    for (0..256) |value| {
                        const byte: u8 = @intCast(value);
                        bytes[position] = byte;
                        const expected = if (byte < 0x20 or byte >= 0x80 or byte == quote or byte == '&' or byte == '<')
                            position
                        else
                            length;
                        try std.testing.expectEqual(expected, ordinaryAttributeRun(bytes, quote));
                    }
                    bytes[position] = 'x';
                }
                if (length >= 2) {
                    bytes[0] = quote;
                    bytes[1] = 0xff;
                    try std.testing.expectEqual(@as(usize, 0), ordinaryAttributeRun(bytes, quote));
                }
            }
        }
    }
}

test "[property] - [mzML XML cursor]: buffered opening tags match incremental parsing and leave declined input unread" {
    const cases = .{
        .{ "child>", true },
        .{ "child/>", true },
        .{ "child \r\n a = 'one>two' b=\"\"/>", true },
        .{ "child a='one' b='two'>", true },
        .{ "child a='one'a='two'>", false },
        .{ "child a='one'b='two'>", false },
        .{ "child a='&amp;'b='two'>", false },
        .{ "child a='one' b='&amp;'>", true },
        .{ "child a='x&#x1F600;y' b='&#38;&lt;'>", true },
        .{ "child a='one' b='&unknown;'>", false },
        .{ "child a='one' b='&#0;'>", false },
        .{ "child a='one' b='&amp'>", false },
        .{ "child a='one' b='\r\ntwo'>", false },
        .{ "child a='one' b='\xc2\xb5'>", false },
        .{ "child a='one' b='\xff'>", false },
        .{ "child xmlns='http://psi.hupo.org/ms/mzml'>", false },
        .{ "p:child>", false },
        .{ "child p:a='one'>", false },
        .{ "child a='one' b=two>", false },
        .{ "child a='one' b='two' /", false },
        .{ "child a='one' b='two", false },
        .{ "child?", false },
    };
    inline for (cases) |case| {
        for ([_]usize{ 1, 4 }) |room| {
            var input = std.Io.Reader.fixed(case[0]);
            var reference_input = std.Io.Reader.fixed(case[0]);
            var cursor = try Cursor.init(std.testing.allocator, &input);
            defer cursor.deinit();
            var reference = try Cursor.init(std.testing.allocator, &reference_input);
            defer reference.deinit();
            cursor.source.detected = true;
            reference.source.detected = true;
            try cursor.event_bytes.ensureTotalCapacity(std.testing.allocator, 128);
            try cursor.attributes.ensureTotalCapacityPrecise(std.testing.allocator, room);

            const taken = try cursor.readBufferedStartElement(0);
            if (room == 4) try std.testing.expectEqual(case[1], taken);
            if (taken) {
                try reference.readStartElement(0);
                const actual = cursor.current.?;
                try std.testing.expectEqualDeep(reference.current.?, actual);
                if (std.mem.indexOfScalar(u8, case[0], '&') != null) continue;
                try std.testing.expectEqual(@as(usize, 0), cursor.event_bytes.items.len);
                const base = @intFromPtr(case[0].ptr);
                const name = actual.data.start_element.name.raw;
                try std.testing.expect(@intFromPtr(name.ptr) >= base);
                try std.testing.expect(@intFromPtr(name.ptr) + name.len <= base + case[0].len);
                for (actual.data.start_element.attributes) |attribute| {
                    try std.testing.expect(@intFromPtr(attribute.value.ptr) >= base);
                    try std.testing.expect(@intFromPtr(attribute.value.ptr) + attribute.value.len <= base + case[0].len);
                }
            } else {
                try std.testing.expectEqual(@as(u64, 0), cursor.source.position);
                try std.testing.expectEqualStrings(case[0], input.buffered());
                reference.readStartElement(0) catch |err| {
                    try std.testing.expectError(err, cursor.readStartElement(0));
                    try std.testing.expectEqual(reference.source.currentOffset(), cursor.source.currentOffset());
                    continue;
                };
                try cursor.readStartElement(0);
                try std.testing.expectEqualDeep(reference.current, cursor.current);
            }
        }
    }
}

test "[property] - [mzML XML cursor]: an element taken in place equals its event, and a declined one stays unread" {
    const shapes = [_]PlainElement{
        .{ .name = "cvParam", .attributes = &.{ .{ .name = "accession", .slot = 3 }, .{ .name = "name", .slot = 0 }, .{ .name = "value", .slot = 1 } } },
        .{ .name = "cv", .attributes = &.{.{ .name = "id", .slot = 2 }} },
    };
    const mzml = "<mzML xmlns='" ++ NAMESPACE ++ "' xmlns:m='" ++ NAMESPACE ++ "'>";
    const Case = struct { text: []const u8, taken: bool = false, root: []const u8 = mzml, quote: u8 = '"' };
    for ([_]Case{
        .{ .text = "<cvParam accession='MS:1' name='a' value='1'/>", .taken = true },
        .{ .text = "<cvParam value='' name='1>0/ and longer than one vector' accession='MS:1' />", .taken = true },
        .{ .text = " \r\n\t<cvParam name=\"it's\" />", .taken = true, .quote = '\'' },
        .{ .text = "<cvParam/>", .taken = true },
        .{ .text = "<cv id='MS' />", .taken = true },
        .{ .text = "<cvParam name='a'></cvParam>" },
        .{ .text = "<cvParam name='a' value='1' name='b'/>" },
        .{ .text = "<cvParam name='a' other='b'/>" },
        .{ .text = "<cvParam names='a'/>" },
        .{ .text = "<cvParam nam='a'/>" },
        .{ .text = "<cvParam name = 'a'/>" },
        .{ .text = "<cvParam  name='a'/>" },
        .{ .text = "<cvParam\nname='a'/>" },
        .{ .text = "<cvParam name='a'\n/>" },
        .{ .text = "<cvParam name='a'/>", .quote = '\'' },
        .{ .text = "<cvParam name='a&amp;b'/>" },
        .{ .text = "<cvParam name='a<b'/>" },
        .{ .text = "<cvParam name='a& value='1'/>" },
        .{ .text = "<cvParam name='a< value='1'/>" },
        .{ .text = "<cvParam name='\xc2\xb5'/>" },
        .{ .text = "<cvParam name='a\nb'/>" },
        .{ .text = "<cvParam name='a\x01'/>" },
        .{ .text = "<cvParam name='a'value='1'/>" },
        .{ .text = "<cvParam name=a/>" },
        .{ .text = "<cvParam name='a' / >" },
        .{ .text = "<cvParam m:name='a'/>" },
        .{ .text = "<cvParam xmlns='urn:other'/>" },
        .{ .text = "<m:cvParam name='a'/>" },
        .{ .text = "<cvParams name='a'/>" },
        .{ .text = "<cvPara name='a'/>" },
        .{ .text = "</mzML>" },
        .{ .text = "<!-- no element --><cvParam name='a'/>" },
        .{ .text = "text<cvParam name='a'/>" },
        .{ .text = "<cvParam name='a'/>", .root = "<m:mzML xmlns:m='" ++ NAMESPACE ++ "'>" },
        .{ .text = "<cvParam name='a'/>", .root = "<m:mzML xmlns:m='" ++ NAMESPACE ++ "' xmlns='urn:other'>" },
    }) |case| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{ case.root, case.text, "<next one='1' two='2' three='3'/>" });
        defer std.testing.allocator.free(source);
        std.mem.replaceScalar(u8, source, '\'', case.quote);
        const tag_end = case.root.len + case.text.len;
        for (case.root.len + 1..source.len + 1) |end| {
            var input = std.Io.Reader.fixed(source);
            var event_input = std.Io.Reader.fixed(source);
            var cursor = try Cursor.init(std.testing.allocator, &input);
            defer cursor.deinit();
            var reference = try Cursor.init(std.testing.allocator, &event_input);
            defer reference.deinit();
            try cursor.advance(false);
            try reference.advance(false);
            input.end = end;
            const position = cursor.source.position;
            var values: [4]?[]const u8 = undefined;
            const taken = cursor.takePlainElement(&shapes, &values);
            if (!case.taken or end < tag_end) try std.testing.expectEqual(null, taken);
            if (case.taken and end >= tag_end + 32) try std.testing.expect(taken != null);
            input.end = source.len;
            if (taken) |i| {
                try reference.advance(false);
                const start = reference.current.?.data.start_element;
                try std.testing.expectEqualStrings(shapes[i].name, start.name.raw);
                var found: usize = 0;
                for (shapes[i].attributes) |attribute| if (start.attributeRaw(attribute.name)) |expected| {
                    try std.testing.expectEqualStrings(expected.value, values[attribute.slot].?);
                    found += 1;
                };
                try std.testing.expectEqual(start.attributes.len, found);
                for (values) |value| found -= @intFromBool(value != null);
                try std.testing.expectEqual(0, found);
                reference.closeEmpty();
                try std.testing.expectEqual(reference.offset, cursor.offset);
                try std.testing.expectEqual(reference.depth, cursor.depth);
            } else try std.testing.expectEqual(position, cursor.source.position);
            try std.testing.expectEqual(reference.source.position, cursor.source.position);
            const expected: ?Error = if (reference.advance(false)) null else |err| err;
            const failure: ?Error = if (cursor.advance(false)) null else |err| err;
            try std.testing.expectEqual(expected, failure);
            try std.testing.expectEqualDeep(reference.current, cursor.current);
            try std.testing.expectEqual(reference.offset, cursor.offset);
            try std.testing.expectEqual(reference.xml_rule, cursor.xml_rule);
        }
    }
}

test "[property] - [mzML XML cursor]: an attribute reads the same after any other at its place" {
    const tags = [_][]const u8{
        "<a id='1' name=\"2\"/>",    "<a id=\"1\" name='2'/>",                                         "<a id = '1'  name\t=\n\"2\"/>",
        "<a idx='1' names='2'/>",    "<a i='1' defaultArrayLength='2'/>",                              "<a defaultArrayLen='1' id='2'/>",
        "<a>",                       "<a a='' b='' c='' d='' e='' f='' g='' h='' i='' id='' name=''>", "<a id='1' id='2'/>",
        "<a id='1'name='2'/>",       "<a id=1/>",                                                      "<a \x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00/>",
        "<a xmlns='urn:x' id='1'/>", "<a id=\"            \"/>",                                       "<a id = '1' b=/>",
        "<a id='1' b=/>",
    };
    for (tags) |before| for (tags) |tag| {
        var source: [512]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&source, "<r>{s}{s}{s}<end  of='the' input='here'/>", .{ before, before, tag });
        var whole = std.Io.Reader.fixed(bytes);
        var buffer: [1]u8 = undefined;
        var pieces: std.testing.Reader = .init(&buffer, &.{.{ .buffer = bytes }});
        var cursor = try Cursor.init(std.testing.allocator, &whole);
        defer cursor.deinit();
        var reference = try Cursor.init(std.testing.allocator, &pieces.interface);
        defer reference.deinit();
        for (0..10) |_| {
            const expected: ?Error = if (reference.advanceFragment(false)) null else |err| err;
            const failure: ?Error = if (cursor.advanceFragment(false)) null else |err| err;
            try std.testing.expectEqual(expected, failure);
            try std.testing.expectEqualDeep(reference.current, cursor.current);
            try std.testing.expectEqual(reference.offset, cursor.offset);
            try std.testing.expectEqual(reference.xml_rule, cursor.xml_rule);
            if (failure != null) break;
        }
    };
}

test "[edge] - [mzML XML cursor]: a value with a reference is decoded however much longer it is than any before" {
    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    const lengths = [_]usize{ 0, 0, 40, 300, 5000, 1, 70_000 };
    try source.writer.writeAll("<r>");
    for (lengths) |length| {
        try source.writer.writeAll("<a v='&lt;");
        try source.writer.splatByteAll('x', length);
        try source.writer.writeAll("&#62;'/>");
    }
    var input = std.Io.Reader.fixed(source.written());
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();
    try cursor.advanceFragment(false);
    for (lengths) |length| {
        try cursor.advanceFragment(false);
        const value = cursor.current.?.data.start_element.attributes[0].value;
        try std.testing.expectEqual(length + 2, value.len);
        try std.testing.expect(value[0] == '<' and value[length + 1] == '>' and std.mem.allEqual(u8, value[1..][0..length], 'x'));
        try cursor.advanceFragment(false);
    }
}

test "[edge] - [mzML XML cursor]: an element is taken in place only where markup comes next" {
    const shapes = [_]PlainElement{.{ .name = "cv", .attributes = &.{.{ .name = "id", .slot = 0 }} }};
    const State = enum { ready, empty_element, open_cdata, open_text, borrowed_text, deepest, two_byte_characters, peeked };
    for (std.enums.values(State)) |state| {
        var input = std.Io.Reader.fixed("<mzML xmlns='" ++ NAMESPACE ++ "'><cv id=\"MS\"/></mzML>                        ");
        var cursor = try Cursor.init(std.testing.allocator, &input);
        defer cursor.deinit();
        try cursor.advance(false);
        switch (state) {
            .ready => {},
            .empty_element => cursor.pending_empty = true,
            .open_cdata => cursor.in_cdata = true,
            .open_text => cursor.chunk_used = 1,
            .borrowed_text => cursor.source.borrowed_len = 1,
            .deepest => cursor.depth = MAX_DEPTH,
            .two_byte_characters => cursor.source.encoding = .utf16_le,
            .peeked => _ = try cursor.source.peekCodepoint(),
        }
        var values: [1]?[]const u8 = undefined;
        try std.testing.expectEqual(@as(?usize, if (state == .ready) 0 else null), cursor.takePlainElement(&shapes, &values));
    }
}

test "[property] - [mzML XML cursor]: closing names survive consumed opening-buffer reuse" {
    const root = "<mzML xmlns='" ++ NAMESPACE ++ "'>";
    const first = "<child value='one'>";
    const close = "</child>";
    const second = "<other value='two'/>";
    var bytes = (root ++ first ++ close ++ second ++ "</mzML>").*;
    var input = std.Io.Reader.fixed(&bytes);
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();
    try cursor.advance(false);
    try cursor.advance(false);
    const value = cursor.current.?.data.start_element.attributes[0].value;
    try std.testing.expectEqualStrings("one", value);
    try std.testing.expectEqual(@intFromPtr(&bytes) + root.len + "<child value='".len, @intFromPtr(value.ptr));
    @memset(bytes[root.len..][0..first.len], '?');
    try cursor.advance(false);
    try std.testing.expectEqualStrings("child", cursor.current.?.data.end_element.name.raw);
    try cursor.advance(false);
    try std.testing.expectEqualStrings("two", cursor.current.?.data.start_element.attributes[0].value);
    @memset(bytes[root.len + first.len + close.len ..][0..second.len], '?');
    try cursor.advance(false);
    try std.testing.expectEqualStrings("other", cursor.current.?.data.end_element.name.raw);
    try cursor.advance(false);
    try std.testing.expectEqualStrings("mzML", cursor.current.?.data.end_element.name.raw);
    try cursor.advance(false);
    try std.testing.expectEqual(null, cursor.current);
}

test "[property] - [mzML XML cursor]: leaves the byte after a name unread, whatever it is" {
    var source: [64]u8 = undefined;
    var buffer: [64]u8 = undefined;
    for ([_][]const u8{ "a", "scan_123", "p:array", "long_prefix:data-array.name" }) |name| {
        for (" \t\r\n/>=?") |delimiter| {
            const bytes = try std.fmt.bufPrint(&source, "{s}{c}x", .{ name, delimiter });
            for ([_]usize{ 4, 7, 31, buffer.len }) |size| {
                var input: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = bytes }});
                var cursor = try Cursor.init(std.testing.allocator, &input.interface);
                defer cursor.deinit();
                try cursor.event_bytes.append(std.testing.allocator, 'z');
                const parsed = try cursor.parseQName();
                try std.testing.expectEqualStrings(name, cursor.event_bytes.items[parsed.start..][0..parsed.len]);
                try std.testing.expectEqual(@as(usize, 1), parsed.start);
                try std.testing.expectEqual(std.mem.indexOfScalar(u8, name, ':') orelse 0, parsed.prefix_len);
                const next = try cursor.requiredCodepoint();
                try std.testing.expectEqual(@as(u21, delimiter), next.value);
                try std.testing.expectEqual(@as(u64, name.len), next.start);
            }
        }
    }
}

test "[failure] - [mzML XML cursor]: enforces expanded names, document CDATA, text delimiters, and declaration order" {
    const cases = .{
        .{ "<mzML xmlns='" ++ NAMESPACE ++ "' xmlns:a='urn:test' xmlns:b='urn:test' a:x='1' b:x='2'/>", 0 },
        .{ "<![CDATA[outside]]><mzML xmlns='" ++ NAMESPACE ++ "'/>", 0 },
        .{ "<mzML xmlns='" ++ NAMESPACE ++ "'>]]></mzML>", 1 },
        .{ "<?xml encoding='UTF-8' version='1.0'?><mzML xmlns='" ++ NAMESPACE ++ "'/>", 0 },
        .{ "<?xml version='1.0'encoding='UTF-8'?><mzML xmlns='" ++ NAMESPACE ++ "'/>", 0 },
    };
    inline for (cases) |case| {
        var input = std.Io.Reader.fixed(case[0]);
        var cursor = try Cursor.init(std.testing.allocator, &input);
        defer cursor.deinit();
        for (0..case[1]) |_| try cursor.advance(false);
        try std.testing.expectError(error.InvalidXml, cursor.advance(false));
    }

    const xml_attribute = "<mzML xmlns='" ++ NAMESPACE ++ "' xml:lang='en'/>";
    var input = std.Io.Reader.fixed(xml_attribute);
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();
    try cursor.advance(false);
    try std.testing.expectEqualStrings(
        XML_NAMESPACE,
        cursor.current.?.data.start_element.attribute(XML_NAMESPACE, "lang").?.name.expanded.namespace_uri.?,
    );
}

test "[property] - [mzML XML cursor]: ignores only XML whitespace when text is not requested" {
    const prefix = "<mzML xmlns='" ++ NAMESPACE ++ "'>";
    const cases = [_]struct { text: []const u8, whitespace: bool }{
        .{ .text = "", .whitespace = true },
        .{ .text = " \t\r\n", .whitespace = true },
        .{ .text = "&#x20;&#x9;&#xD;&#xA;", .whitespace = true },
        .{ .text = "<![CDATA[ \t\r\n]]>", .whitespace = true },
        .{ .text = " x ", .whitespace = false },
        .{ .text = "&#x20;x", .whitespace = false },
        .{ .text = "&#x85;", .whitespace = false },
        .{ .text = "&#xA0;", .whitespace = false },
        .{ .text = "&#x2003;", .whitespace = false },
        .{ .text = "<![CDATA[x]]>", .whitespace = false },
    };
    var utf8: [256]u8 = undefined;
    var utf16: [514]u8 = undefined;
    var buffer: [514]u8 = undefined;
    for (cases) |case| {
        const source = try std.fmt.bufPrint(&utf8, "{s}{s}</mzML>", .{ prefix, case.text });
        for ([_]?std.builtin.Endian{ null, .little, .big }) |encoding| {
            const bytes = inEncoding(&utf16, source, encoding);
            for ([_]usize{ 4, 7, 31, buffer.len }) |size| {
                var input: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = bytes }});
                var cursor = try Cursor.init(std.testing.allocator, &input.interface);
                defer cursor.deinit();
                try cursor.advance(false);
                if (case.whitespace) {
                    try cursor.advance(false);
                    try std.testing.expectEqualStrings("mzML", cursor.current.?.data.end_element.name.raw);
                    try cursor.advance(false);
                    try std.testing.expectEqual(null, cursor.current);
                } else try std.testing.expectError(error.InvalidXml, cursor.advance(false));
            }
        }
    }
}

test "[property] - [mzML XML cursor]: discards complete buffered indentation without moving pending closes" {
    const prefix = "<mzML xmlns='" ++ NAMESPACE ++ "'><child/>";
    const suffix = "</mzML>";
    const allocator = std.testing.allocator;
    const source = try allocator.alloc(u8, prefix.len + TEXT_CHUNK_BYTES + 4 + suffix.len);
    defer allocator.free(source);
    const buffer = try allocator.alloc(u8, source.len);
    defer allocator.free(buffer);
    @memcpy(source[0..prefix.len], prefix);
    for ([_]usize{ 0, 1, 3, 19, TEXT_CHUNK_BYTES - 1, TEXT_CHUNK_BYTES, TEXT_CHUNK_BYTES + 1 }) |length| {
        for (source[prefix.len..][0..length], 0..) |*byte, i| byte.* = " \t\r\n"[i % 4];
        @memcpy(source[prefix.len + length ..][0..suffix.len], suffix);
        const bytes = source[0 .. prefix.len + length + suffix.len];
        for ([_]usize{ 0, 4, 31, buffer.len }) |size| {
            var fixed = std.Io.Reader.fixed(bytes);
            var chunks: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = bytes }});
            var cursor = try Cursor.init(allocator, if (size == 0) &fixed else &chunks.interface);
            defer cursor.deinit();
            try cursor.advance(false);
            try cursor.advance(false);
            const before_close = cursor.source.currentOffset();
            try cursor.advance(false);
            try std.testing.expectEqualStrings("child", cursor.current.?.data.end_element.name.raw);
            try std.testing.expectEqual(before_close, cursor.source.currentOffset());
            try std.testing.expectEqual(prefix.len, cursor.current.?.span.start);
            try cursor.advance(false);
            try std.testing.expectEqualStrings("mzML", cursor.current.?.data.end_element.name.raw);
            try std.testing.expectEqual(prefix.len + length, cursor.current.?.span.start);
            try std.testing.expectEqual(bytes.len, cursor.current.?.span.end);
            if (size == 0 and length < TEXT_CHUNK_BYTES)
                try std.testing.expectEqual(@as(usize, 0), cursor.text_bytes.capacity);
            try cursor.advance(false);
            try std.testing.expectEqual(null, cursor.current);
        }
    }
}

test "[unit] - [mzML XML cursor]: gathers text across refills in a buffer no larger than a chunk" {
    const allocator = std.testing.allocator;
    const pieces = [_][]const u8{ "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "\r\n", "text &amp; text", "\xc3\xa9", "] ]", "\n\t" };
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "<mzML xmlns='" ++ NAMESPACE ++ "'>");
    var length: usize = 0;
    var turn: usize = 0;
    while (length < 3 * TEXT_CHUNK_BYTES) : (turn += 1) {
        try source.appendSlice(allocator, pieces[turn % pieces.len]);
        length += pieces[turn % pieces.len].len;
    }
    try source.appendSlice(allocator, "<![CDATA[");
    try source.appendNTimes(allocator, 'C', 2 * TEXT_CHUNK_BYTES);
    try source.appendSlice(allocator, "]]></mzML>");
    var buffer: [700]u8 = undefined;
    var input: std.testing.Reader = .init(&buffer, &.{.{ .buffer = source.items }});
    var cursor = try Cursor.init(allocator, &input.interface);
    defer cursor.deinit();
    try cursor.advance(false);
    try cursor.advance(true);
    var longest: usize = 0;
    while (cursor.current.?.data == .text) : (try cursor.advance(true)) {
        longest = @max(longest, cursor.current.?.data.text.bytes.len);
        try std.testing.expect(cursor.text_bytes.capacity <= TEXT_CHUNK_BYTES);
    }
    try std.testing.expectEqual(TEXT_CHUNK_BYTES, longest);
}

test "[unit] - [mzML XML cursor]: bounds borrowed ordinary text events" {
    var input = std.Io.Reader.fixed("<mzML xmlns='" ++ NAMESPACE ++ "'>" ++ "A" ** (TEXT_CHUNK_BYTES + 7) ++ "</mzML>");
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();
    try cursor.advance(false);
    try cursor.advance(true);
    try std.testing.expectEqual(TEXT_CHUNK_BYTES, cursor.current.?.data.text.bytes.len);
    try cursor.advance(true);
    try std.testing.expectEqual(@as(usize, 7), cursor.current.?.data.text.bytes.len);
    try cursor.advance(false);
    try std.testing.expectEqual(.end_element, std.meta.activeTag(cursor.current.?.data));
}

test "[regression] - [mzML XML cursor]: preserves text and attribute boundaries" {
    const text_length = TEXT_CHUNK_BYTES - 1;
    var input = std.Io.Reader.fixed("<mzML xmlns='" ++ NAMESPACE ++ "' id='a\r\nb' ref='a&#xD;&#xA;b'>" ++ "A" ** text_length ++ "\xC2\xB5</mzML>");
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();
    try cursor.advance(false);
    const root = cursor.current.?.data.start_element;
    try std.testing.expectEqualStrings("a b", root.attribute(null, "id").?.value);
    try std.testing.expectEqualStrings("a\r\nb", root.attribute(null, "ref").?.value);
    try cursor.advance(true);
    try std.testing.expectEqual(text_length, cursor.current.?.data.text.bytes.len);
    try cursor.advance(true);
    try std.testing.expectEqualStrings("\xC2\xB5", cursor.current.?.data.text.bytes);
}

test "[regression] - [mzML XML cursor]: keeps CDATA codepoints within text chunks" {
    const text_length = TEXT_CHUNK_BYTES - 1;
    var input = std.Io.Reader.fixed("<mzML xmlns='" ++ NAMESPACE ++ "'><![CDATA[" ++ "A" ** text_length ++ "\xC2\xB5]]></mzML>");
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();
    try cursor.advance(false);
    try cursor.advance(true);
    try std.testing.expectEqual(text_length, cursor.current.?.data.text.bytes.len);
    try cursor.advance(true);
    try std.testing.expectEqualStrings("\xC2\xB5", cursor.current.?.data.text.bytes);
}

test "[property] - [mzML XML writer]: preserves text runs, split brackets, and late character failures" {
    const ordinary: [4097]u8 = @splat('A');
    var value_buffer: [8192]u8 = undefined;
    var expected_buffer: [8192]u8 = undefined;
    var output: [8192]u8 = undefined;
    const opening = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><binary";
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 4095, 4096, 4097 }) |length| {
        const value = try std.fmt.bufPrint(&value_buffer, "{s}]]><&\r\xc2\xb5]]", .{ordinary[0..length]});
        const expected = try std.fmt.bufPrint(
            &expected_buffer,
            opening ++ ">]]{s}]]&gt;&lt;&amp;&#xD;\xc2\xb5]]&gt;</binary>",
            .{ordinary[0..length]},
        );
        for ([_]usize{ 0, length / 2, length, length + 1, length + 2, length + 3, value.len }) |split| {
            var sink = std.Io.Writer.fixed(&output);
            var writer = Writer.init(std.testing.allocator, &sink, .{});
            defer writer.deinit();
            try writer.startDocument();
            try writer.startElement("binary");
            try writer.text("]]");
            try writer.text(value[0..split]);
            try writer.text(value[split..]);
            try writer.text(">");
            try writer.endElement();
            try writer.endDocument();
            try std.testing.expectEqualStrings(expected, sink.buffered());
            try std.testing.expectEqual(@as(?u64, expected.len), writer.byteOffset());
        }
        for ([_][]const u8{ "\x00", "\x01", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xef\xbf\xbe", "\xc2" }) |invalid| {
            const bad = try std.fmt.bufPrint(&value_buffer, "{s}&{s}", .{ ordinary[0..length], invalid });
            for ([_]bool{ false, true }) |attribute| {
                var sink = std.Io.Writer.fixed(&output);
                var writer = Writer.init(std.testing.allocator, &sink, .{});
                defer writer.deinit();
                try writer.startDocument();
                try writer.startElement("binary");
                try std.testing.expectError(error.InvalidCharacter, if (attribute) writer.attribute("id", bad) else writer.text(bad));
                const partial = try std.fmt.bufPrint(
                    &expected_buffer,
                    opening ++ "{s}{s}&amp;",
                    .{ if (attribute) " id=\"" else ">", ordinary[0..length] },
                );
                try std.testing.expectEqualStrings(partial, sink.buffered());
                try std.testing.expectEqual(@as(?u64, partial.len), writer.byteOffset());
                try std.testing.expectError(error.InvalidCharacter, writer.text("later"));
                try std.testing.expectError(error.InvalidCharacter, writer.attribute("more", "later"));
            }
        }
    }
}

fn escapeAttributeScalar(output: *std.Io.Writer, value: []const u8) !void {
    for (value) |byte| try output.writeAll(switch (byte) {
        '&' => "&amp;",
        '<' => "&lt;",
        '"' => "&quot;",
        '\t' => "&#x9;",
        '\n' => "&#xA;",
        '\r' => "&#xD;",
        else => &.{byte},
    });
}

test "[property] - [mzML XML writer]: escapes attribute values of lengths 0 to 40 with each stop byte at each position as the scalar escape does" {
    const stops = [_][]const u8{ "&", "<", "\"", "\t", "\n", "\r", ">", "]", "\xc2\xb5", "\x01", "\x80" };
    var value_bytes: [40]u8 = undefined;
    var expected_bytes: [512]u8 = undefined;
    var output: [1024]u8 = undefined;
    for (0..41) |length| for (stops) |stop| for (0..length + 1) |position| {
        if (position < length and position + stop.len > length) continue;
        const value = value_bytes[0..length];
        @memset(value, 'a');
        if (position < length) @memcpy(value[position..][0..stop.len], stop);
        var sink = std.Io.Writer.fixed(&output);
        var writer = Writer.init(std.testing.allocator, &sink, .{});
        defer writer.deinit();
        try writer.startDocument();
        try writer.startElement("x");
        const written = writer.attribute("v", value);
        if (position < length and (stop[0] == 0x01 or stop[0] == 0x80)) {
            try std.testing.expectError(error.InvalidCharacter, written);
            continue;
        }
        try written;
        var expected = std.Io.Writer.fixed(&expected_bytes);
        try expected.writeAll(" v=\"");
        try escapeAttributeScalar(&expected, value);
        try expected.writeAll("\"");
        try std.testing.expect(std.mem.endsWith(u8, sink.buffered(), expected.buffered()));
    };
}

test "[unit] - [mzML XML writer]: escapes attribute values and text" {
    var output: [1024]u8 = undefined;
    var sink = std.Io.Writer.fixed(&output);
    var writer = Writer.init(std.testing.allocator, &sink, .{});
    defer writer.deinit();

    try writer.startDocument();
    try writer.startElement("mzML");
    try writer.namespace(null, NAMESPACE);
    try writer.attribute("id", "a&\"b\t\n\r\xc2\xb5\xe2\x82\xac\xf0\x9f\x98\x80");
    try writer.text("]]> &<\r");
    try writer.endElement();
    try writer.endDocument();
    try std.testing.expectEqualStrings(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><mzML xmlns=\"" ++ NAMESPACE ++
            "\" id=\"a&amp;&quot;b&#x9;&#xA;&#xD;\xc2\xb5\xe2\x82\xac\xf0\x9f\x98\x80\">]]&gt; &amp;&lt;&#xD;</mzML>",
        sink.buffered(),
    );
    try std.testing.expectEqual(@as(?u64, sink.buffered().len), writer.byteOffset());
}

test "[failure] - [mzML XML writer]: keeps duplicate-attribute failures sticky" {
    var output: [128]u8 = undefined;
    var sink = std.Io.Writer.fixed(&output);
    var writer = Writer.init(std.testing.allocator, &sink, .{});
    defer writer.deinit();

    try writer.startDocument();
    try writer.startElement("mzML");
    try writer.attribute("id", "one");
    try std.testing.expectError(error.DuplicateAttribute, writer.attribute("id", "two"));
    try std.testing.expectError(error.DuplicateAttribute, writer.text("later"));
}

test "[failure] - [mzML XML writer]: returns its stored failure before it judges a later call's arguments" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var writer = Writer.init(std.testing.allocator, &output.writer, .{});
    defer writer.deinit();
    try writer.startDocument();
    try writer.startElement("root");
    try writer.attribute("id", "a");
    try std.testing.expectError(error.DuplicateAttribute, writer.attribute("id", "b"));
    const written = output.written().len;
    try std.testing.expectError(error.DuplicateAttribute, writer.startElement("1bad"));
    try std.testing.expectError(error.DuplicateAttribute, writer.startElement(""));
    try std.testing.expectError(error.DuplicateAttribute, writer.startElement(output.written()[0..4]));
    try std.testing.expectError(error.DuplicateAttribute, writer.attribute("1bad", "x"));
    try std.testing.expectError(error.DuplicateAttribute, writer.namespace("1bad", "urn:x"));
    try std.testing.expectError(error.DuplicateAttribute, writer.text(output.written()[0..4]));
    try std.testing.expectEqual(written, output.written().len);
}

test "[failure] - [mzML XML writer]: has no byte offset after a sink failure" {
    var output: [64]u8 = undefined;
    var sink = std.Io.Writer.fixed(&output);
    var writer = Writer.init(std.testing.allocator, &sink, .{});
    defer writer.deinit();
    try writer.startDocument();
    try writer.startElement("mzML");
    try std.testing.expect(writer.byteOffset() != null);
    try std.testing.expectError(error.WriteFailed, writer.attribute("id", "a" ** 80));
    try std.testing.expectEqual(@as(?u64, null), writer.byteOffset());
    try std.testing.expectError(error.WriteFailed, writer.endElement());
}

test "[property] - [mzML XML writer]: gives the same bytes and offsets at every sink buffer size" {
    const Collect = struct {
        writer: std.Io.Writer,
        bytes: std.ArrayList(u8) = .empty,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("writer", w));
            self.bytes.appendSlice(std.testing.allocator, w.buffered()) catch return error.WriteFailed;
            w.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                self.bytes.appendSlice(std.testing.allocator, bytes) catch return error.WriteFailed;
                written += bytes.len;
            }
            for (0..splat) |_| self.bytes.appendSlice(std.testing.allocator, data[data.len - 1]) catch return error.WriteFailed;
            return written + data[data.len - 1].len * splat;
        }

        fn write(sink: *std.Io.Writer) !u64 {
            var writer = Writer.init(std.testing.allocator, sink, .{});
            defer writer.deinit();
            try writer.startDocument();
            try writer.startElement("mzML");
            try writer.namespace(null, NAMESPACE);
            try writer.attributeTrusted("id", "plain value", false);
            try writer.attribute("note", "needs <escaping> & \"quotes\"");
            try writer.startElementTrusted("cvParam");
            try writer.attributeTrusted("accession", "MS:1000511", false);
            try writer.endElement();
            try writer.startElementTrusted("run");
            try writer.text("text\n");
            try writer.endElement();
            try writer.endElement();
            try writer.endDocument();
            return writer.byteOffset().?;
        }
    };
    var whole: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer whole.deinit();
    const length = try Collect.write(&whole.writer);
    try std.testing.expectEqual(@as(u64, whole.written().len), length);
    var buffer: [256]u8 = undefined;
    for (1..whole.written().len + 2) |size| {
        var collect: Collect = .{ .writer = .{ .vtable = &.{ .drain = Collect.drain }, .buffer = buffer[0..size] } };
        defer collect.bytes.deinit(std.testing.allocator);
        try std.testing.expectEqual(length, try Collect.write(&collect.writer));
        try collect.writer.flush();
        try std.testing.expectEqualStrings(whole.written(), collect.bytes.items);
    }
}

fn writeEmptyCase(writer: *Writer, before: enum { start_tag, text, brackets, carry, unbound, deep }, values: [3]?[]const u8, one_step: bool) WriterError!void {
    try writer.startDocument();
    try writer.startElement(if (before == .unbound) "p:root" else "root");
    switch (before) {
        .start_tag, .unbound => {},
        .text => try writer.text("a"),
        .brackets => try writer.text("]]"),
        .carry => try writer.binaryPart("a"),
        .deep => for (1..MAX_DEPTH) |_| try writer.startElement("e"),
    }
    const names = [_][]const u8{ "a", "value", "unitAccession" };
    if (!one_step or !writer.emptyElementTrusted("cvParam", &names, &values)) {
        try writer.startElementTrusted("cvParam");
        for (names, values) |name, value| if (value) |bytes| try writer.attributeTrusted(name, bytes, false);
        try writer.endElement();
    }
    try writer.text(">");
    while (writer.state == .content) try writer.endElement();
    try writer.endDocument();
}

test "[property] - [mzML XML writer]: an empty element written in one step equals the same calls one at a time" {
    const long = "MS:1000511 and more than one vector";
    const cases = [_][3]?[]const u8{
        .{ "MS", "1", "UO:0000031" }, .{ null, null, null },        .{ "", null, "" },      .{ "a", long, "b" },
        .{ "a&b", "1", null },        .{ "a", long ++ "\"", null }, .{ "a", "\t", "\r\n" }, .{ "\xc2\xb5", "1", null },
        .{ "a", "\x01", "b" },        .{ "a", "\xff", "b" },        .{ long, long, long },
    };
    var output: [2][512]u8 = undefined;
    for (cases) |values| for (std.enums.values(@typeInfo(@TypeOf(writeEmptyCase)).@"fn".params[1].type.?)) |before| for (0..output[0].len / 4) |i| {
        var lengths: [2]usize = undefined;
        var offsets: [2]?u64 = undefined;
        var failures: [2]?WriterError = .{ null, null };
        for (0..2) |step| {
            var sink = std.Io.Writer.fixed(output[step][0 .. 4 * i]);
            var writer = Writer.init(std.testing.allocator, &sink, .{});
            defer writer.deinit();
            writeEmptyCase(&writer, before, values, step == 1) catch |err| {
                failures[step] = err;
            };
            lengths[step] = sink.end;
            offsets[step] = writer.byteOffset();
        }
        try std.testing.expectEqual(failures[0], failures[1]);
        try std.testing.expectEqual(offsets[0], offsets[1]);
        try std.testing.expectEqualStrings(output[0][0..lengths[0]], output[1][0..lengths[1]]);
    };

    var sink = std.Io.Writer.fixed(&output[0]);
    var writer = Writer.init(std.testing.allocator, &sink, .{});
    defer writer.deinit();
    try writer.startDocument();
    try writer.startElement("root");
    const names = [_][]const u8{"value"};
    try std.testing.expectEqualStrings("xml", output[0][2..5]);
    try std.testing.expect(!writer.emptyElementTrusted("cvParam", &names, &.{output[0][2..5]}));
    try std.testing.expect(writer.emptyElementTrusted("cvParam", &names, &.{"1"}));
}

test "[property] - [mzML XML writer]: copies attribute names and permits reuse on child and sibling tags" {
    const original: [4096]u8 = @splat('a');
    const changed: [4096]u8 = @splat('b');
    var name: [4096]u8 = undefined;
    var output: [32768]u8 = undefined;
    var expected_buffer: [32768]u8 = undefined;
    for ([_]usize{ 1, 7, 8, 9, 15, 16, 17, 255, 256, 257, 4096 }) |length| {
        var sink = std.Io.Writer.fixed(&output);
        var writer = Writer.init(std.testing.allocator, &sink, .{});
        defer writer.deinit();
        try writer.startDocument();
        try writer.startElement("mzML");
        @memcpy(name[0..length], original[0..length]);
        try writer.attribute(name[0..length], "one");
        @memcpy(name[0..length], changed[0..length]);
        try writer.attribute(name[0..length], "two");
        for (0..2) |_| {
            try writer.startElement("run");
            try writer.attribute(original[0..length], "three");
            try writer.endElement();
        }
        try writer.endElement();
        try writer.endDocument();
        const expected = try std.fmt.bufPrint(
            &expected_buffer,
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><mzML {s}=\"one\" {s}=\"two\"><run {s}=\"three\"/><run {s}=\"three\"/></mzML>",
            .{ original[0..length], changed[0..length], original[0..length], original[0..length] },
        );
        try std.testing.expectEqualStrings(expected, sink.buffered());
        try std.testing.expectEqual(@as(?u64, expected.len), writer.byteOffset());
    }
}

test "[failure] - [mzML XML writer]: rejects undeclared namespace names" {
    {
        var output: [256]u8 = undefined;
        var sink = std.Io.Writer.fixed(&output);
        var writer = Writer.init(std.testing.allocator, &sink, .{});
        defer writer.deinit();

        try writer.startDocument();
        try writer.startElement("mzML");
        try writer.namespace(null, NAMESPACE);
        try std.testing.expectError(error.InvalidNamespace, writer.attribute("xsi:schemaLocation", "location"));
    }
    {
        var output: [256]u8 = undefined;
        var sink = std.Io.Writer.fixed(&output);
        var writer = Writer.init(std.testing.allocator, &sink, .{});
        defer writer.deinit();

        try writer.startDocument();
        try writer.startElement("mzML");
        try writer.namespace(null, NAMESPACE);
        try writer.startElement("p:child");
        try std.testing.expectError(error.InvalidNamespace, writer.endElement());
    }
}

test "[failure] - [mzML XML writer]: refuses to rebind a prefix an attribute of the same tag used" {
    var output: [256]u8 = undefined;
    var sink = std.Io.Writer.fixed(&output);
    var writer = Writer.init(std.testing.allocator, &sink, .{});
    defer writer.deinit();

    try writer.startDocument();
    try writer.startElement("mzML");
    try writer.namespace(null, NAMESPACE);
    try writer.namespace("p", "urn:outer");
    try writer.startElement("run");
    try writer.attribute("id", "r");
    try writer.attribute("p:note", "keep");
    try writer.namespace("q", "urn:q");
    try writer.attribute("q:later", "1");
    try std.testing.expectError(error.InvalidNamespace, writer.namespace("p", "urn:inner"));
    try std.testing.expectError(error.InvalidNamespace, writer.attribute("q:more", "2"));
}

test "[failure] - [mzML XML writer]: declares a prefix once on a tag, and again on each child without holding more" {
    for ([_]?[]const u8{ null, "p" }) |prefix| {
        var output: [512]u8 = undefined;
        var sink = std.Io.Writer.fixed(&output);
        var writer = Writer.init(std.testing.allocator, &sink, .{});
        defer writer.deinit();

        try writer.startDocument();
        try writer.startElement("mzML");
        try writer.namespace(prefix, "urn:outer");
        const held = writer.namespaces.bytes.items.len;
        for (0..3) |_| {
            try writer.startElement("run");
            try writer.namespace(prefix, "urn:inner");
            try writer.endElement();
            try std.testing.expectEqual(held, writer.namespaces.bytes.items.len);
        }
        try writer.startElement("run");
        try writer.namespace(prefix, "urn:inner");
        try std.testing.expectError(error.DuplicateAttribute, writer.namespace(prefix, "urn:other"));
    }
}

test "[integration] - [mzML XML writer]: a prefix declared after other attributes of its tag binds the ones that follow" {
    var output: [256]u8 = undefined;
    var sink = std.Io.Writer.fixed(&output);
    var writer = Writer.init(std.testing.allocator, &sink, .{});
    defer writer.deinit();

    try writer.startDocument();
    try writer.startElement("mzML");
    try writer.namespace(null, NAMESPACE);
    try writer.startElement("run");
    try writer.attribute("id", "r");
    try writer.namespace("q", "urn:q");
    try writer.attribute("q:later", "1");
    try writer.endElement();
    try writer.endElement();
    try writer.endDocument();
    try std.testing.expect(std.mem.indexOf(u8, sink.buffered(), "<run id=\"r\" xmlns:q=\"urn:q\" q:later=\"1\"/>") != null);
}

test "[failure] - [mzML XML cursor]: rejects a lone UTF-16 surrogate after the root" {
    const document = "<mzML xmlns='" ++ NAMESPACE ++ "'/>";
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        var bytes: [2 + document.len * 2 + 2]u8 = undefined;
        _ = inEncoding(&bytes, document, endian);
        std.mem.writeInt(u16, bytes[bytes.len - 2 ..][0..2], 0xd800, endian);
        var input = std.Io.Reader.fixed(&bytes);
        var cursor = try Cursor.init(std.testing.allocator, &input);
        defer cursor.deinit();
        const result: Error!void = while (true) {
            cursor.advance(false) catch |err| break err;
            if (cursor.current == null) break;
        };
        try std.testing.expectError(error.InvalidEncoding, result);
    }
}

fn describeEvents(input: *std.Io.Reader, out: *std.Io.Writer) !void {
    var cursor = try Cursor.init(std.testing.allocator, input);
    defer cursor.deinit();
    while (true) {
        cursor.advance(true) catch |err| {
            try out.print("error {s} at {d} rule {any}\n", .{ @errorName(err), cursor.offset, cursor.xml_rule });
            return;
        };
        const event = cursor.current orelse return;
        try out.print("{d}-{d} ", .{ event.span.start, event.span.end });
        switch (event.data) {
            .start_element => |start| {
                try out.print("<{s}", .{start.name.raw});
                for (start.attributes) |attribute| try out.print(" {s}=[{s}]@{d}", .{ attribute.name.raw, attribute.value, attribute.offset });
                try out.writeAll(">\n");
            },
            .end_element => |end| try out.print("</{s}>\n", .{end.name.raw}),
            .text => |text| try out.print("text [{s}]\n", .{text.bytes}),
        }
    }
}

fn expectSameEventsAtSplits(attributes: []const u8) !void {
    var document_bytes: [1024]u8 = undefined;
    const document = try std.fmt.bufPrint(&document_bytes, "<mzML xmlns='" ++ NAMESPACE ++ "'><run {s}/><run {s}>x</run></mzML>", .{ attributes, attributes });
    var whole_bytes: [4096]u8 = undefined;
    var whole_out = std.Io.Writer.fixed(&whole_bytes);
    var whole = std.Io.Reader.fixed(document);
    try describeEvents(&whole, &whole_out);
    var buffer: [1024]u8 = undefined;
    for (0..document.len + 1) |cut| {
        var split_bytes: [4096]u8 = undefined;
        var split_out = std.Io.Writer.fixed(&split_bytes);
        var split: std.testing.Reader = .init(&buffer, &.{ .{ .buffer = document[0..cut] }, .{ .buffer = document[cut..] } });
        try describeEvents(&split.interface, &split_out);
        try std.testing.expectEqualStrings(whole_out.buffered(), split_out.buffered());
    }
}

test "[property] - [mzML XML cursor]: returns the same events and spans for entities split at every refill" {
    for ([_][]const u8{
        "a='x&quot;y' b=\"&#x1F600;\" c='&#38;&amp;&lt;&gt;&apos;'",
        "a='&#65;&#x42;&#0067;' b='plain'",
        "a='&quot;' b='&quot;&quot;'",
        "a='" ++ "&amp;" ** 40 ++ "'",
        "a='" ++ "&#x1F600;" ** 10 ++ "' b='&quot;'",
        "a='" ++ "x&lt;y" ** 14 ++ "'",
    }) |attributes| try expectSameEventsAtSplits(attributes);
}

test "[edge] - [mzML XML cursor]: declines or refuses numeric references that overflow, that are zero, or that name surrogates, as the per-codepoint path does" {
    for ([_][]const u8{
        "a='&#0;'",       "a='&#x0;'",          "a='&#xD800;'",  "a='&#xDFFF;'",
        "a='&#x110000;'", "a='&#99999999999;'", "a='&#;'",       "a='&#x;'",
        "a='&#xFFFE;'",   "a='&#12a;'",         "a='&unknown;'", "a='&amp'",
        "a='&#x10FFFF;'", "a='&#xD7FF;'",       "a='&#xE000;'",  "a='&'",
    }) |attributes| try expectSameEventsAtSplits(attributes);
}

test "[edge] - [mzML XML cursor]: decodes character references with many leading zeros" {
    const zeros = "0" ** 40;
    var input = std.Io.Reader.fixed(
        "<mzML a='&#" ++ zeros ++ "65;&#x" ++ zeros ++ "42;' xmlns='" ++ NAMESPACE ++ "'>&#" ++ zeros ++ "67;</mzML>",
    );
    var cursor = try Cursor.init(std.testing.allocator, &input);
    defer cursor.deinit();
    try cursor.advance(true);
    try std.testing.expectEqualStrings("AB", cursor.current.?.data.start_element.attributes[0].value);
    try cursor.advance(true);
    try std.testing.expectEqualStrings("C", cursor.current.?.data.text.bytes);
}

test "[property] - [mzML XML writer]: refuses a repeated attribute among any number of them by the end of the tag" {
    var names: [300][8]u8 = undefined;
    for ([_]usize{ 2, FEW_ATTRIBUTES, FEW_ATTRIBUTES + 1, FEW_ATTRIBUTES + 2, names.len }) |count| {
        for ([_]?[]const u8{ null, "n0", "b:q" }) |repeated| {
            var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer output.deinit();
            var writer = Writer.init(std.testing.allocator, &output.writer, .{});
            defer writer.deinit();
            try writer.startDocument();
            try writer.startElement("root");
            try writer.namespace("a", "urn:t");
            try writer.namespace("b", "urn:t");
            const result: WriterError!void = blk: {
                writer.attribute("a:q", "0") catch |err| break :blk err;
                for (names[0 .. count - 2], 0..) |*name, i|
                    writer.attribute(std.fmt.bufPrint(name, "n{d}", .{i}) catch unreachable, "1") catch |err| break :blk err;
                writer.attribute(repeated orelse "last", "2") catch |err| break :blk err;
                break :blk writer.endElement();
            };
            const fails = repeated != null and (count > 2 or repeated.?[0] == 'b');
            try std.testing.expectEqual(if (fails) error.DuplicateAttribute else {}, result);
        }
    }
}

test "[property] - [mzML XML writer]: Base64 in pieces equals Base64 of the whole, and needs its end" {
    var wire: [64]u8 = undefined;
    for (&wire, 0..) |*byte, i| byte.* = @truncate(i * 37 + 11);
    var whole_bytes: [256]u8 = undefined;
    var whole_sink = std.Io.Writer.fixed(&whole_bytes);
    var whole = Writer.init(std.testing.allocator, &whole_sink, .{ .fragment = true });
    defer whole.deinit();
    try whole.startElement("binary");
    try whole.binary(&wire);
    try whole.endElement();
    for (1..8) |piece| {
        var bytes: [256]u8 = undefined;
        var sink = std.Io.Writer.fixed(&bytes);
        var writer = Writer.init(std.testing.allocator, &sink, .{ .fragment = true });
        defer writer.deinit();
        try writer.startElement("binary");
        var at: usize = 0;
        while (at < wire.len) : (at += piece) try writer.binaryPart(wire[at..@min(wire.len, at + piece)]);
        try writer.binaryEnd();
        try writer.endElement();
        try std.testing.expectEqualStrings(whole_sink.buffered(), sink.buffered());
    }
    var bytes: [256]u8 = undefined;
    var sink = std.Io.Writer.fixed(&bytes);
    var writer = Writer.init(std.testing.allocator, &sink, .{ .fragment = true });
    defer writer.deinit();
    try writer.startElement("binary");
    try writer.binaryPart(wire[0..4]);
    try std.testing.expectError(error.InvalidState, writer.endElement());
}
