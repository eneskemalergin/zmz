//! Implements forward mzML reading and the private fragment operations used by indexing.
//!
//! `Limits`, `Payload`, `Selection`, `ArraySelector`, and `Options` reach callers through
//! `StreamReader`; everything else here serves the readers only.

const std = @import("std");
const Arena = @import("arena.zig");
const text_table = @import("../../text_table.zig");
const TextTable = text_table.TextTable;
const cv = @import("../../cv/source.zig");
const encoding = @import("../../binary/encoding.zig");
const zlib = @import("../../binary/zlib.zig");
const xml = @import("../../xml/mzml_adapter.zig");
const model = @import("../model.zig");
const schema = @import("../schema.zig");
const owned = @import("../owned.zig");
const DecodedArrays = @import("../decoded_arrays.zig");
const Diagnostic = @import("../diagnostic.zig");

const Engine = @This();

/// Byte limits count stored slices, excluding allocator bookkeeping and scratch capacity.
pub const Limits = struct {
    attributes: usize = 64,
    attribute_bytes: usize = 1024 * 1024,
    header_bytes: usize = 32 * 1024 * 1024,
    record_bytes: usize = 256 * 1024 * 1024,
    nodes: usize = 100_000,
    list_entries: usize = 100_000,
    /// Parameters in one parameter group: every element that references a group reads them again.
    group_params: usize = 1_000,
    /// Also bounds the text of the index's offset, `indexListOffset`, and `fileChecksum` elements.
    binary_text_bytes: usize = 256 * 1024 * 1024,
};

/// Whether ordinary reads keep each array's binary text; other XML is always kept.
pub const Payload = enum { retain, skip };

/// What a selection callback sees. Every slice borrows only for the call.
pub const Selection = struct {
    /// The `binaryDataArray` for select, the record for `select_record`: its attributes and the
    /// unexpanded parameters read so far, without text. For `select_record`, also the children
    /// read so far, each complete, in source order.
    node: model.Node,
    /// Zero-based array position within the record; zero for `select_record`.
    position: usize = 0,
    /// The header's parameter groups, for lookups such as `node.parameter`.
    groups: []const cv.Group,
};

/// Chooses arrays after their leading parameters and before their binary text.
/// Keep `user_data` valid while reading. Reentering the reader, or reusing the decoded output it
/// fills, returns `InvalidState` and leaves the read in progress unharmed. A returned error
/// fails the read with a diagnostic. Later checks can still fail a selected array.
pub const ArraySelector = struct {
    user_data: ?*anyopaque = null,
    select: *const fn (?*anyopaque, Selection) model.MetadataError!Payload,
    /// Called once before the array list, only for a record that has one. Returning skip skips
    /// every array without calling select. It sees the children before the array list, such as
    /// the precursors; neither callback sees later parameters or children, and selection never
    /// removes metadata.
    select_record: ?*const fn (?*anyopaque, Selection) model.MetadataError!Payload = null,
};

pub const Options = struct {
    limits: Limits = .{},
    payload: Payload = .retain,
    /// Chooses the arrays whose text ordinary reads keep (with payload retain) or whose
    /// values decoded reads decode.
    array_selector: ?ArraySelector = null,
    /// Retains the index trailer within header limits for `StreamReader.indexTrailer()`.
    retain_index: bool = false,
    /// The decompressor whose `startReader` returned the input, kept in place while reading. The
    /// end of the records then also checks the rest of the gzip file, and the diagnostic of a
    /// damaged one, whose reads return `ReadFailed`, names the cause. Ignored for other inputs.
    gzip: ?*zlib.gzip.Decompressor = null,
};

pub const Error = xml.Error || model.MetadataError || DecodedArrays.Error || std.mem.Allocator.Error || error{
    InvalidStructure,
    MissingAttribute,
    FailedState,
    InvalidOptions,
};
pub const Scope = struct { start: u64, end: u64, name: []const u8 };

allocator: std.mem.Allocator,
cursor: xml.Cursor,
options: Options,
header_store: Storage,
record_store: Storage,
header: model.Header = undefined,
header_ready: bool = false,
// The groups that references in records resolve against, and each unique ID's position in
// them (REPEATED_ID for a repeated ID), built once per groups slice.
reference_groups: []const cv.Group = &.{},
group_ids: TextTable = .{},
group_positions: std.ArrayList(usize) = .empty,
group_positions_of: []const cv.Group = &.{},
done: bool = false,
failure: ?Diagnostic = null,
active_list: ?model.Kind = null,
position: enum { list_start, list, run, run_end, document } = .run_end,
current_kind: ?model.Kind = null,
index_trailer: [3]model.Node = undefined,
scopes: [3]Scope = undefined,
scope_count: usize = 0,
list_scopes: [2]?Scope = .{ null, null },
child_scratch: std.ArrayList(model.Node) = .empty,
param_scratch: std.ArrayList(cv.Entry) = .empty,
decoded_arrays: ?*DecodedArrays = null,
// The in-scope namespace declarations built for one scope and storage (scopeDeclarations).
scope_declarations: struct {
    storage: ?*const Storage = null,
    resets: usize = 0,
    scope: u64 = 0,
    attributes: []const model.Attribute = &.{},
} = .{},
record_default_length: ?usize = null,
// The current binaryDataArray's encodedLength, a size hint for its retained text.
encoded_length: ?usize = null,
// A call is in progress. Caller code runs inside it (selection callbacks, the input reader,
// the allocator); reentering would reset storage the parse still uses.
active: bool = false,
decode_binary: bool = false,
fragment_ancestors: ?xml.Ancestors = null,

pub fn init(allocator: std.mem.Allocator, input: *std.Io.Reader, options: Options) xml.InitError!Engine {
    if (options.limits.nodes == 0 or options.limits.list_entries == 0) return error.InvalidOptions;
    var kept = options;
    kept.gzip = zlib.gzip.Decompressor.behind(input, options.gzip);
    return .{
        .allocator = allocator,
        .cursor = try xml.Cursor.init(allocator, input, options.limits.attributes, options.limits.attribute_bytes),
        .options = kept,
        .header_store = Storage.init(allocator, options.limits.header_bytes),
        .record_store = Storage.init(allocator, options.limits.record_bytes),
    };
}

pub fn deinit(self: *Engine) void {
    self.cursor.deinit();
    self.child_scratch.deinit(self.allocator);
    self.param_scratch.deinit(self.allocator);
    self.group_ids.deinit(self.allocator);
    self.group_positions.deinit(self.allocator);
    self.header_store.arena.deinit();
    self.record_store.arena.deinit();
    self.* = undefined;
}

pub fn readHeader(self: *Engine) Error!*const model.Header {
    try self.enter();
    defer self.active = false;
    return self.ensureHeader();
}

pub fn nextRecord(self: *Engine) Error!?model.Record {
    try self.enter();
    defer self.active = false;
    return self.nextRecordFor(.tree);
}

pub fn nextIndexRecord(self: *Engine) Error!?model.Record {
    try self.enter();
    defer self.active = false;
    return self.nextRecordFor(.entry);
}

pub fn nextItem(self: *Engine) Error!?model.Item {
    try self.enter();
    defer self.active = false;
    return self.nextItemFor(.tree, true);
}

pub fn nextDecodedItem(self: *Engine, output: *DecodedArrays) Error!?model.Item {
    try self.enter();
    defer self.active = false;
    return self.nextDecoded(model.Item, nextTreeItem, output);
}

pub fn nextDecodedRecord(self: *Engine, output: *DecodedArrays) Error!?model.Record {
    try self.enter();
    defer self.active = false;
    return self.nextDecoded(model.Record, nextTreeRecord, output);
}

pub fn diagnostic(self: *const Engine) ?Diagnostic {
    return self.failure;
}

fn enter(self: *Engine) Error!void {
    if (self.active) return error.InvalidState;
    self.active = true;
}

fn ensureHeader(self: *Engine) Error!*const model.Header {
    if (self.failure != null) return error.FailedState;
    if (!self.header_ready) self.readHeaderInner() catch |err| {
        self.fail(err, .read_header);
        return err;
    };
    return &self.header;
}

const Retention = enum { tree, entry, none };

fn nextRecordFor(self: *Engine, comptime retention: Retention) Error!?model.Record {
    while (try self.nextItemFor(retention, false)) |item| {
        if (item == .record) return item.record;
    }
    return null;
}

fn nextItemFor(self: *Engine, comptime retention: Retention, comptime retain_xml: bool) Error!?model.Item {
    if (self.failure != null) return error.FailedState;
    errdefer |err| self.fail(err, if (retain_xml) .read_item else .read_record);
    _ = try self.ensureHeader();
    self.record_store.reset();
    self.releaseScratch();
    if (self.done) return null;
    return self.nextItemInner(retention, retain_xml);
}

fn nextTreeItem(self: *Engine) Error!?model.Item {
    return self.nextItemFor(.tree, true);
}

fn nextTreeRecord(self: *Engine) Error!?model.Record {
    return self.nextRecordFor(.tree);
}

// Reads the next item or record, decoding its arrays into output; results become visible
// only once the record completes.
fn nextDecoded(self: *Engine, comptime T: type, comptime next: fn (*Engine) Error!?T, output: *DecodedArrays) Error!?T {
    if (output.busy) return error.InvalidState;
    output.reset();
    errdefer output.reset();
    output.busy = true;
    defer output.busy = false;
    self.decoded_arrays = output;
    defer self.decoded_arrays = null;
    const value = try next(self) orelse return null;
    const is_record = if (T == model.Item) value == .record else true;
    if (is_record) output.complete();
    return value;
}

// A parsed spectrum or chromatogram node, whose id the parser has checked.
fn recordOf(self: *Engine, node: model.Node) Error!model.Record {
    return .{
        .node = node,
        .id = node.attribute("id").?,
        .index = try self.integerAttribute(node, .index),
        .default_array_length = try self.integerAttribute(node, .default_array_length),
    };
}

fn captureScope(self: *Engine) Error!Scope {
    const event = self.cursor.current orelse return error.UnexpectedEnd;
    return .{ .start = event.span.start, .end = event.span.end, .name = try self.header_store.copy(u8, event.data.start_element.name.raw) };
}

fn fail(self: *Engine, err: FragmentError, operation: Diagnostic.Operation) void {
    self.capture(err, .metadata, .none);
    self.failure.?.operation = operation;
}

fn capture(self: *Engine, err: FragmentError, stage: Diagnostic.Stage, detail: Diagnostic.Detail) void {
    if (self.failure != null) return;
    var report = Diagnostic.init(err, .read_record, stage, detail);
    if (Diagnostic.ofGzip(self.options.gzip, err, .read_record)) |found| {
        report = found;
    } else if (self.cursor.failure != null) {
        report = Diagnostic.init(err, .read_record, .xml, Diagnostic.xmlDetail(&self.cursor));
    } else if (self.decoded_arrays != null and self.decoded_arrays.?.failure != null) {
        const decoded = self.decoded_arrays.?.failure.?;
        report = Diagnostic.init(err, .read_record, decoded.stage, decoded.detail);
    } else if (self.record_store.exceeded or self.header_store.exceeded) {
        const record = self.record_store.exceeded;
        report = Diagnostic.init(err, .read_record, .metadata, .{ .limit = .{
            .name = if (record) .record_bytes else .header_bytes,
            .maximum = if (record) self.record_store.limit else self.header_store.limit,
            .needed = if (record) self.record_store.needed else self.header_store.needed,
        } });
    }
    report.location = .{ .input_event = self.cursor.offset };
    report.element = self.current_kind;
    self.failure = report;
}

fn limitError(self: *Engine, stage: Diagnostic.Stage, name: Diagnostic.Limit, maximum: usize, needed: ?usize) Error!noreturn {
    self.capture(error.LimitExceeded, stage, .{ .limit = .{ .name = name, .maximum = maximum, .needed = needed } });
    return error.LimitExceeded;
}

fn attributeError(self: *Engine, err: Error, attribute: Diagnostic.Attribute) Error!noreturn {
    self.capture(err, .metadata, .{ .attribute = attribute });
    return err;
}

fn integerAttribute(self: *Engine, node: model.Node, attribute: Diagnostic.Attribute) Error!?usize {
    const value = node.attribute(attribute.xmlName()) orelse return null;
    return cv.parseInteger(usize, value) catch |err| return try self.attributeError(err, attribute);
}

fn readHeaderInner(self: *Engine) Error!void {
    try self.cursor.advance(false);
    var indexed = false;
    if (try self.kind() == .indexed_mzml) {
        indexed = true;
        self.scopes[self.scope_count] = try self.captureScope();
        self.scope_count += 1;
        try self.cursor.advance(false);
    }
    if (try self.kind() != .mzml) return error.InvalidStructure;
    self.scopes[self.scope_count] = try self.captureScope();
    self.scope_count += 1;
    var document = try self.startNodeFor(&self.header_store, .mzml, true);
    try self.cursor.advance(false);
    const sections = schema.children(.mzml);
    var seen = std.EnumSet(model.Kind).initEmpty();
    var metadata: std.ArrayList(model.Node) = .empty;
    defer metadata.deinit(self.allocator);
    try metadata.ensureTotalCapacity(self.allocator, sections.len - 1);
    var document_params: usize = 0;
    var content: std.ArrayList(model.Content.Item) = .empty;
    defer content.deinit(self.allocator);
    while (true) {
        const before = document_params;
        const current = self.cursor.current orelse return error.UnexpectedEnd;
        if (current.data != .start_element) return error.InvalidStructure;
        if (self.paramKind(&current.data.start_element) != null and
            metadata.items.len != 0 and content.items.len == 0)
            try self.startContent(&content, document_params, metadata.items.len);
        try self.parseParams(&self.header_store, true, &document_params);
        if (content.items.len != 0 and document_params != before)
            try content.append(self.allocator, .{ .params = document_params - before });
        const kind_value = self.firstChildKind(.mzml, seen) orelse {
            if (content.items.len == 0) try self.startContent(&content, document_params, metadata.items.len);
            const fragment = try self.readXml(&self.header_store, true);
            try content.append(self.allocator, .{ .xml = fragment });
            try self.cursor.advance(false);
            continue;
        };
        if (kind_value == .run) break;
        seen.insert(kind_value);
        try metadata.append(self.allocator, try self.parseNodeFor(&self.header_store, 1, true, self.options.payload, .tree));
        if (content.items.len != 0) try content.append(self.allocator, .{ .children = 1 });
    }
    document.params = try self.header_store.copy(cv.Entry, self.param_scratch.items);
    self.param_scratch.clearRetainingCapacity();
    document.children = try self.header_store.copy(model.Node, metadata.items);
    document.content = try saveContent(&self.header_store, content.items);
    content.clearRetainingCapacity();
    metadata.clearRetainingCapacity();
    var run = try self.startNodeFor(&self.header_store, .run, true);
    self.scopes[self.scope_count] = try self.captureScope();
    self.scope_count += 1;
    try self.cursor.advance(false);
    var param_count: usize = 0;
    while (true) {
        const before = param_count;
        const current = self.cursor.current orelse return error.UnexpectedEnd;
        if (current.data == .start_element and self.paramKind(&current.data.start_element) != null and
            metadata.items.len != 0 and content.items.len == 0)
            try self.startContent(&content, param_count, metadata.items.len);
        try self.parseParams(&self.header_store, true, &param_count);
        if (content.items.len != 0 and param_count != before)
            try content.append(self.allocator, .{ .params = param_count - before });
        const event = self.cursor.current orelse return error.UnexpectedEnd;
        if (event.data == .end_element) break;
        const kind_value = self.childKind(.run);
        if (kind_value != null and kind_value != .source_file_ref_list) break;
        if (kind_value == .source_file_ref_list and metadata.items.len == 0) {
            try metadata.append(self.allocator, try self.parseNodeFor(&self.header_store, 1, true, self.options.payload, .tree));
            if (content.items.len != 0) try content.append(self.allocator, .{ .children = 1 });
        } else {
            if (content.items.len == 0) try self.startContent(&content, param_count, metadata.items.len);
            try content.append(self.allocator, .{ .xml = try self.readXml(&self.header_store, true) });
            try self.cursor.advance(false);
        }
    }
    run.params = try self.header_store.copy(cv.Entry, self.param_scratch.items);
    self.param_scratch.clearRetainingCapacity();
    run.children = try self.header_store.copy(model.Node, metadata.items);
    run.content = try saveContent(&self.header_store, content.items);
    const group_list = document.child(.referenceable_param_group_list);
    const group_nodes = if (group_list) |list| list.children else &.{};
    const groups = try self.header_store.alloc(cv.Group, group_nodes.len);
    for (group_nodes, groups) |node, *group| {
        if (node.params.len > self.options.limits.group_params)
            return try self.limitError(.metadata, .group_params, self.options.limits.group_params, null);
        group.* = .{ .id = node.attribute("id") orelse return error.MissingAttribute, .entries = node.params };
    }
    self.header = .{ .document = document, .run = run, .namespace_uri = self.cursor.mzml_namespace, .groups = groups, .indexed = indexed };
    self.header_ready = true;
    self.reference_groups = groups;
    try self.openList();
}

fn openList(self: *Engine) Error!void {
    const event = self.cursor.current orelse return error.UnexpectedEnd;
    if (event.data == .end_element) return;
    const kind_value = try self.kind();
    const slot: *?model.RecordList = switch (kind_value) {
        .spectrum_list => if (self.header.spectrum_list != null or self.header.chromatogram_list != null)
            return error.InvalidStructure
        else
            &self.header.spectrum_list,
        .chromatogram_list => if (self.header.chromatogram_list != null) return error.InvalidStructure else &self.header.chromatogram_list,
        else => return error.InvalidStructure,
    };
    const node = try self.startNodeFor(&self.header_store, kind_value, true);
    slot.* = .{ .attributes = node.attributes, .declared_count = try self.integerAttribute(node, .count) };
    self.active_list = kind_value;
    self.position = .list_start;
    self.list_scopes[if (kind_value == .spectrum_list) @as(usize, 0) else 1] = try self.captureScope();
}

fn nextItemInner(self: *Engine, comptime retention: Retention, comptime retain_xml: bool) Error!?model.Item {
    while (true) switch (self.position) {
        .list_start => {
            self.position = .list;
            const kind_value = self.active_list.?;
            return .{ .list_start = .{
                .kind = kind_value,
                .list = if (kind_value == .spectrum_list) self.header.spectrum_list.? else self.header.chromatogram_list.?,
            } };
        },
        .list => {
            const list_kind = self.active_list.?;
            try self.cursor.advance(false);
            const event = self.cursor.current orelse return error.UnexpectedEnd;
            if (event.data == .end_element) {
                try self.consumeEnd(list_kind, false);
                self.active_list = null;
                self.position = .run;
                return .list_end;
            }
            _ = self.childKind(list_kind) orelse
                return .{ .xml = try self.readXml(&self.record_store, retain_xml) };
            const list = if (list_kind == .spectrum_list) &self.header.spectrum_list.? else &self.header.chromatogram_list.?;
            const ordinal = list.observed_count;
            errdefer |err| {
                self.capture(err, .metadata, .none);
                self.failure.?.record = .{ .kind = if (list_kind == .spectrum_list) .spectrum else .chromatogram, .ordinal = ordinal };
            }
            const node = try self.parseNodeFor(&self.record_store, 1, false, self.options.payload, retention);
            list.observed_count = std.math.add(usize, list.observed_count, 1) catch return error.LimitExceeded;
            return .{ .record = try self.recordOf(node) };
        },
        .run => {
            try self.cursor.advance(false);
            const event = self.cursor.current orelse return error.UnexpectedEnd;
            if (event.data == .end_element) {
                self.position = .run_end;
                continue;
            }
            if (self.childKind(.run) == null)
                return .{ .xml = try self.readXml(&self.record_store, retain_xml) };
            try self.openList();
        },
        .run_end => {
            try self.consumeEnd(.run, false);
            self.position = .document;
            return .run_end;
        },
        .document => {
            try self.cursor.advance(false);
            const event = self.cursor.current orelse return error.UnexpectedEnd;
            if (event.data == .end_element) {
                try self.consumeEnd(.mzml, false);
                break;
            }
            if (self.childKind(.mzml) != null) return error.InvalidStructure;
            return .{ .xml = try self.readXml(&self.record_store, retain_xml) };
        },
    };
    if (self.header.indexed and !self.options.retain_index) {
        // The checksum that covers the records lies after the index.
        if (self.options.gzip) |gz| gz.finish() catch return error.ReadFailed;
        self.done = true;
        return null;
    }
    try self.cursor.advance(false);
    if (self.header.indexed) {
        inline for (.{ model.Kind.index_list, .index_list_offset, .file_checksum }, 0..) |expected, i| {
            if (try self.kind() != expected) return error.InvalidStructure;
            self.index_trailer[i] = try self.parseNodeFor(&self.header_store, 1, true, self.options.payload, .tree);
        }
        try self.consumeEnd(.indexed_mzml, true);
    }
    if (self.cursor.current != null) return error.InvalidStructure;
    self.done = true;
    return null;
}

fn consumeEnd(self: *Engine, kind_value: model.Kind, advance: bool) Error!void {
    const event = self.cursor.current orelse return error.UnexpectedEnd;
    if (event.data != .end_element or
        !std.mem.eql(u8, event.data.end_element.name.expanded.local, kind_value.xmlName()))
        return error.InvalidStructure;
    if (kind_value == .run) self.header.run.end_offset = event.span.end;
    if (kind_value == .mzml) self.header.document.end_offset = event.span.end;
    if (advance) try self.cursor.advance(false);
}

fn kind(self: *Engine) Error!model.Kind {
    return self.knownKind() orelse error.InvalidStructure;
}

fn knownKind(self: *Engine) ?model.Kind {
    const event = if (self.cursor.current) |*current| current else return null;
    if (event.data != .start_element) return null;
    const name = &event.data.start_element.name.expanded;
    if (!std.mem.eql(u8, name.namespace_uri orelse "", self.cursor.mzml_namespace)) return null;
    const value = schema.kindOf(name.local) orelse return null;
    self.current_kind = value;
    return value;
}

fn childKind(self: *Engine, parent: model.Kind) ?model.Kind {
    const value = self.knownKind() orelse return null;
    return if (schema.CHILD_KINDS.get(parent).allowed.contains(value)) value else null;
}

fn firstChildKind(self: *Engine, parent: model.Kind, seen: std.EnumSet(model.Kind)) ?model.Kind {
    const value = self.childKind(parent) orelse return null;
    if (value != .binary and seen.contains(value) and schema.CHILD_KINDS.get(parent).singular.contains(value)) return null;
    return value;
}

// --- Indexed fragments ---

// Returned records use the requested allocator; parser and list scratch remain owned by this
// reader. No source bytes remain borrowed.
pub fn readFragment(
    self: *Engine,
    allocator: std.mem.Allocator,
    input: *std.Io.Reader,
    ancestors: usize,
    physical_start: u64,
    prefix_length: usize,
    complete: bool,
    reuse_ancestors: bool,
    expected: FragmentTarget,
) FragmentError!owned.Record {
    // IndexedReader keeps a lookup reader that never reads a header, captures at most four
    // ancestors, and looks up only spectra and chromatograms placed after their prefix.
    std.debug.assert(!self.header_ready and ancestors <= 4 and physical_start >= prefix_length);
    std.debug.assert(expected.kind == .spectrum or expected.kind == .chromatogram);
    try self.enter();
    defer self.active = false;
    self.failure = null;
    self.current_kind = null;
    errdefer self.fragment_ancestors = null;
    if (reuse_ancestors) {
        self.cursor.resetToAncestors(input, self.fragment_ancestors.?, prefix_length);
    } else {
        self.fragment_ancestors = null;
        self.cursor.reset(input);
    }
    defer self.cursor.detachFragment();
    self.record_store.arena.deinit();
    self.record_store = Storage.init(allocator, self.options.limits.record_bytes);
    defer {
        self.record_store.arena.deinit();
        self.record_store = Storage.init(self.allocator, self.options.limits.record_bytes);
    }
    errdefer |err| self.fail(err, .lookup_record);
    for (0..if (reuse_ancestors) 0 else ancestors) |i| {
        try self.cursor.advance(false);
        if ((self.cursor.current orelse return error.UnexpectedEnd).data != .start_element)
            return error.InvalidStructure;
        if (i + 1 == ancestors) self.fragment_ancestors = self.cursor.ancestors();
    }
    self.cursor.advance(false) catch |err| try self.offsetFault(err);
    {
        errdefer |err| self.capture(err, .index, .none);
        if (self.knownKind() != expected.kind) return error.InvalidIndex;
        const start = self.cursor.current.?.data.start_element;
        const id = start.attributeRaw("id") orelse return try self.attributeError(error.MissingAttribute, .id);
        if (!std.mem.eql(u8, id.value, expected.id)) return error.InvalidIndex;
    }
    var node = try self.parseNodeFor(&self.record_store, 1, complete, self.options.payload, .tree);
    if (complete) {
        for (0..ancestors) |_| {
            if ((self.cursor.current orelse return error.UnexpectedEnd).data != .end_element)
                return error.InvalidStructure;
            try self.cursor.advance(false);
        }
        if (self.cursor.current != null) return error.InvalidStructure;
    }
    try shiftOffsets(&node, physical_start - prefix_length);
    const record = try self.recordOf(node);
    const arena = self.record_store.arena;
    self.record_store.arena = .init(allocator);
    return .{ .arena = arena, .value = record };
}

// The stored offset must lead to a record's opening tag. Text, an end tag, or the middle of a
// character there is the offset's fault, and the rule it broke stays as the detail. Markup that
// opens there and does not parse is the document's.
fn offsetFault(self: *Engine, err: xml.Error) FragmentError!noreturn {
    switch (err) {
        error.InvalidEncoding => {},
        error.InvalidXml => if (self.cursor.xml_rule != .unexpected_text and self.cursor.xml_rule != .mismatched_end_tag) return err,
        else => return err,
    }
    self.failure = Diagnostic.init(error.InvalidIndex, .lookup_record, .index, Diagnostic.xmlDetail(&self.cursor));
    self.failure.?.location = .{ .input_event = self.cursor.offset };
    return error.InvalidIndex;
}

// Bytes start with the original indexed-wrapper opening, followed by the index offset, checksum,
// wrapper closing tag, and EOF.
pub fn parseFooter(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    options: Options,
    physical_start: u64,
    prefix_length: usize,
    failure: *?Diagnostic,
) Error!ParsedFooter {
    std.debug.assert(physical_start >= prefix_length);
    failure.* = null;
    var input = std.Io.Reader.fixed(bytes);
    var reader = try init(allocator, &input, options);
    defer reader.deinit();
    errdefer |err| {
        reader.fail(err, .open_index);
        failure.* = reader.failure;
        failure.*.?.translate(physical_start, bytes.len - prefix_length, prefix_length);
    }
    try reader.cursor.advance(false);
    if (try reader.kind() != .indexed_mzml) return error.InvalidStructure;
    try reader.cursor.advance(false);
    var nodes: [2]model.Node = .{ .{ .kind = .index_list_offset }, .{ .kind = .file_checksum } };
    for (&nodes) |*node| {
        if (try reader.kind() != node.kind) return error.InvalidStructure;
        node.* = try reader.parseNodeFor(&reader.header_store, 1, true, reader.options.payload, .tree);
        try shiftOffsets(node, physical_start - prefix_length);
    }
    try reader.consumeEnd(.indexed_mzml, true);
    if (reader.cursor.current != null) return error.InvalidStructure;
    const arena = reader.header_store.arena;
    reader.header_store.arena = .init(allocator);
    return .{ .arena = arena, .nodes = nodes };
}

// Locates a chromatogram-list opening after the final indexed spectrum. The caller supplies
// original ancestors and source bytes; the cursor is left on no input.
pub fn resumeFollowingList(
    self: *Engine,
    input: *std.Io.Reader,
    ancestors: usize,
    physical_start: u64,
    prefix_length: usize,
) FragmentError!void {
    // openEmbedded calls this on its own reader, with the spectrum list open and its context.
    std.debug.assert(self.active_list == .spectrum_list and ancestors == self.scope_count + 1);
    std.debug.assert(physical_start >= prefix_length);
    const replacement = try xml.Cursor.init(self.allocator, input, self.options.limits.attributes, self.options.limits.attribute_bytes);
    self.cursor.deinit();
    self.cursor = replacement;
    // The input is the caller's for this call only; the cursor must not keep it.
    defer self.cursor.detachFragment();
    errdefer |err| self.fail(err, .open_index);
    try self.cursor.advance(false);
    for (0..ancestors) |_| {
        if ((self.cursor.current orelse return error.UnexpectedEnd).data != .start_element) return error.InvalidStructure;
        try self.cursor.advance(false);
    }
    // The index promised a spectrum here and a chromatogram list after the spectra.
    if (try self.kind() != .spectrum) return error.InvalidIndex;
    var budget: usize = std.math.maxInt(usize);
    try self.cursor.skipElement(&budget);
    try self.cursor.advance(false);
    try self.finishSpectrumList();
    if (self.active_list != .chromatogram_list) return error.InvalidIndex;
    const scope = &self.list_scopes[1].?;
    scope.start = std.math.add(u64, scope.start, physical_start - prefix_length) catch return error.LimitExceeded;
    scope.end = std.math.add(u64, scope.end, physical_start - prefix_length) catch return error.LimitExceeded;
}

// For an empty spectrum list preceding chromatograms when opening an index.
pub fn finishEmptySpectrumList(self: *Engine) FragmentError!void {
    std.debug.assert(self.active_list == .spectrum_list);
    errdefer |err| self.fail(err, .open_index);
    try self.cursor.advance(false);
    try self.finishSpectrumList();
    if (self.active_list != .chromatogram_list) return error.InvalidIndex;
}

const FragmentError = Error || error{InvalidIndex};
const FragmentTarget = struct { kind: model.Kind, id: []const u8 };

// Parsed indexed-wrapper children. Release its arena once.
const ParsedFooter = struct {
    arena: Arena,
    nodes: [2]model.Node,
};

fn skipExtraXml(self: *Engine, parent: model.Kind) Error!void {
    while (self.cursor.current) |event| {
        if (event.data != .start_element or self.childKind(parent) != null) break;
        self.record_store.reset();
        _ = try self.readXml(&self.record_store, false);
        try self.cursor.advance(false);
    }
}

fn finishSpectrumList(self: *Engine) Error!void {
    try self.skipExtraXml(.spectrum_list);
    try self.consumeEnd(.spectrum_list, true);
    self.active_list = null;
    try self.skipExtraXml(.run);
    try self.openList();
}

fn shiftOffsets(node: *model.Node, delta: u64) Error!void {
    node.start_offset = std.math.add(u64, node.start_offset, delta) catch return error.LimitExceeded;
    node.content_offset = std.math.add(u64, node.content_offset, delta) catch return error.LimitExceeded;
    node.end_offset = std.math.add(u64, node.end_offset, delta) catch return error.LimitExceeded;
    for (@constCast(node.children)) |*child| try shiftOffsets(child, delta);
}

// --- Element parsing ---

fn startNodeFor(self: *Engine, storage: *Storage, kind_value: model.Kind, comptime retain: bool) Error!model.Node {
    if (storage.nodes == self.options.limits.nodes) return try self.limitError(.metadata, .nodes, self.options.limits.nodes, null);
    storage.nodes += 1;
    const event = if (self.cursor.current) |*current| current else return error.UnexpectedEnd;
    const attributes = try self.copyAttributes(
        storage,
        &event.data.start_element,
        kind_value == .referenceable_param_group or kind_value == .spectrum or kind_value == .chromatogram,
        retain,
    );
    return .{
        .kind = kind_value,
        .attributes = attributes,
        .start_offset = event.span.start,
        .content_offset = event.span.end,
    };
}

// Memory a record's storage and scratch lists keep for the next record. Above a normal record's
// metadata, so reading reuses it, and far below an outlier's, which is released after it.
const RETAINED_BYTES = 1024 * 1024;

// Frees a scratch list that grew past RETAINED_BYTES; it is empty between records.
fn releaseScratch(self: *Engine) void {
    inline for (.{ &self.child_scratch, &self.param_scratch }) |list| {
        std.debug.assert(list.items.len == 0);
        if (list.capacity * @sizeOf(@TypeOf(list.items[0])) > RETAINED_BYTES) list.clearAndFree(self.allocator);
    }
}

// The most retained binary text reserved from its declared encodedLength before the first
// fragment arrives; longer text grows as it is appended. It covers the largest arrays of common
// instrument files, while a declaration that lies cannot make an array reserve more, and the
// unused part of each reservation counts against the room later arrays of the record may reserve.
const RESERVE_BYTES = 2 * 1024 * 1024;

// An element's text events, one logical fragment per next(). DecodedArrays pulls binary text
// through it, so a payload decodes as it is read. Each fragment is checked against the text
// limit before it is handed out and retained only on the following call, after its consumer
// has decoded it, so errors keep the order of decoding each fragment as it arrives. Skipped
// text may come in pieces of a fragment; the size is checked where each fragment ends, so the
// verdict and the size reported are the same as for whole fragments.
const TextSource = struct {
    reader: *Engine,
    storage: *Storage,
    retain: bool,
    text: std.ArrayList(u8) = .empty,
    size: usize = 0,
    // The fragment handed out last, still owned by the cursor until it advances.
    pending: ?[]const u8 = null,
    started: bool = false,
    ended: bool = false,

    pub fn next(self: *TextSource) Error!?[]const u8 {
        if (self.ended) return null;
        const reader = self.reader;
        if (self.pending) |bytes| {
            self.pending = null;
            if (self.retain) {
                if (self.size > self.storage.limit -| self.storage.used) return try self.storage.limitError(self.size);
                try self.text.appendSlice(self.storage.arena.allocator(), bytes);
            }
        }
        if (self.started) try reader.cursor.advance(true);
        self.started = true;
        const event = reader.cursor.current orelse {
            self.ended = true;
            return null;
        };
        if (event.data != .text) {
            self.ended = true;
            return null;
        }
        const bytes = event.data.text.bytes;
        self.size = std.math.add(usize, self.size, bytes.len) catch return error.LimitExceeded;
        const maximum = reader.options.limits.binary_text_bytes;
        if (self.size > maximum and !reader.cursor.text_continues)
            return try reader.limitError(.array, .binary_text_bytes, maximum, self.size);
        self.pending = bytes;
        return bytes;
    }
};

fn parseNodeFor(
    self: *Engine,
    storage: *Storage,
    depth: usize,
    advance_after: bool,
    payload: Payload,
    comptime retention: Retention,
) Error!model.Node {
    if (depth > schema.MAX_DEPTH) return try self.limitError(.metadata, .depth, schema.MAX_DEPTH, depth);
    const kind_value = try self.kind();
    if (kind_value == .binary_data_array) {
        // A hint only: an absent or invalid value gives none, and is never an error here.
        const declared = if (payload == .retain) self.cursor.current.?.data.start_element.attribute(null, "encodedLength") else null;
        self.encoded_length = if (declared) |attribute| cv.parseInteger(usize, attribute.value) catch null else null;
    }
    const array_position = storage.arrays;
    var node: model.Node = .{ .kind = kind_value };
    errdefer |err| if (kind_value == .binary_data_array and storage == &self.record_store) {
        self.capture(err, .metadata, .none);
        if (node.end_offset == 0 or self.cursor.offset < node.end_offset)
            self.failure.?.array_position = array_position;
    };
    node = try self.startNodeFor(storage, kind_value, retention != .none);
    var child_payload = payload;
    if (storage == &self.record_store and depth == 1) {
        if (self.decoded_arrays != null) {
            self.record_default_length = try self.integerAttribute(node, .default_array_length);
            child_payload = .retain;
        }
    }
    const has_text = kind_value == .binary or kind_value == .offset or kind_value == .index_list_offset or kind_value == .file_checksum;
    const retain_text = payload == .retain or kind_value != .binary;
    // Skipped binary text is only counted, so it may come in pieces.
    if (has_text) self.cursor.text_pieces = !retain_text and !self.decode_binary;
    errdefer self.cursor.text_pieces = false;
    if (has_text) {
        try self.cursor.advance(true);
        var source: TextSource = .{ .reader = self, .storage = storage, .retain = retain_text };
        if (kind_value == .binary) {
            const hint = self.encoded_length;
            self.encoded_length = null;
            // Reserved once, from a declaration that is never trusted for more than RESERVE_BYTES.
            if (retain_text) if (hint) |declared| try source.text.ensureTotalCapacityPrecise(
                storage.arena.allocator(),
                @min(declared, self.options.limits.binary_text_bytes, storage.limit -| storage.used -| storage.unused, RESERVE_BYTES),
            );
        }
        if (kind_value == .binary and self.decode_binary) {
            try self.decoded_arrays.?.decodeText(&source);
        } else {
            while (try source.next()) |_| {}
        }
        self.cursor.text_pieces = false;
        if (source.retain) {
            storage.used += source.text.items.len;
            storage.unused +|= source.text.capacity - source.text.items.len;
            node.text = source.text.items;
        }
    } else {
        const params_start = self.param_scratch.items.len;
        defer self.param_scratch.shrinkRetainingCapacity(params_start);
        var param_count: usize = 0;
        var content: std.ArrayList(model.Content.Item) = .empty;
        defer content.deinit(self.allocator);
        try self.takeParams(storage, retention == .tree, &param_count);
        try self.cursor.advance(false);
        try self.parseParams(storage, retention == .tree, &param_count);
        if (kind_value == .binary_data_array) {
            while (self.cursor.current) |event| {
                if (event.data != .start_element or self.childKind(kind_value) != null) break;
                if (retention == .tree and content.items.len == 0) try self.startContent(&content, param_count, 0);
                const fragment = try self.readXml(storage, retention == .tree);
                if (retention == .tree) try content.append(self.allocator, .{ .xml = fragment });
                try self.cursor.advance(false);
                const before = param_count;
                try self.parseParams(storage, retention == .tree, &param_count);
                if (retention == .tree and param_count != before) try content.append(self.allocator, .{ .params = param_count - before });
            }
        }
        node.params = self.param_scratch.items[params_start..];
        var decode_array = false;
        if (kind_value == .binary_data_array and storage == &self.record_store) {
            const position = storage.arrays;
            storage.arrays += 1;
            if (child_payload == .retain) {
                if (self.options.array_selector) |selector|
                    child_payload = try selector.select(
                        selector.user_data,
                        .{ .node = node, .position = position, .groups = self.header.groups },
                    );
            }
            if (self.decoded_arrays) |output| {
                decode_array = child_payload == .retain;
                if (decode_array) output.beginArray(node, self.record_default_length, self.header.groups, position) catch |err| {
                    self.capture(err, .array, .none);
                    self.failure.?.element = .binary_data_array;
                    return @as(Error!model.Node, err);
                };
                child_payload = .skip;
            }
            self.decode_binary = decode_array;
        }
        defer if (decode_array) {
            self.decode_binary = false;
        };
        const children = schema.CHILD_KINDS.get(kind_value);
        var seen = std.EnumSet(model.Kind).initEmpty();
        const children_start = self.child_scratch.items.len;
        defer self.child_scratch.shrinkRetainingCapacity(children_start);
        if (retention == .tree and children.allowed.count() != 0)
            try self.child_scratch.ensureUnusedCapacity(
                self.allocator,
                @min(4, self.options.limits.list_entries, (storage.limit -| storage.used) / @sizeOf(model.Node)),
            );
        var child_count: usize = 0;
        // The array's encoding terms classified so far, so each later run is classified once.
        var array_terms: ?encoding.Terms = null;
        while (self.cursor.current) |*event| {
            if (event.data == .end_element) break;
            if (event.data == .start_element and self.paramKind(&event.data.start_element) != null) {
                if (retention == .tree and child_count != 0 and content.items.len == 0)
                    try self.startContent(&content, param_count, child_count);
                const before = param_count;
                const run_start = self.param_scratch.items.len;
                try self.parseParams(storage, retention == .tree, &param_count);
                if (retention == .tree and content.items.len != 0)
                    try content.append(self.allocator, .{ .params = param_count - before });
                if (decode_array) {
                    node.params = self.param_scratch.items[params_start..];
                    // Late declarations must agree with the bytes already decoded. The terms before
                    // the first late run decoded the array, so they classify completely.
                    if (array_terms == null) {
                        array_terms = .{};
                        _ = array_terms.?.add(self.param_scratch.items[params_start..run_start], self.header.groups) catch {};
                    }
                    _ = array_terms.?.add(self.param_scratch.items[run_start..], self.header.groups) catch |err| {
                        self.capture(err, .array, .none);
                        self.failure.?.element = .binary_data_array;
                        return @as(Error!model.Node, err);
                    };
                    // The array's role is read from all of its parameters, as it is for a record
                    // read first and decoded after.
                    self.decoded_arrays.?.setRole(model.arrayRole(node, self.header.groups) catch |err| {
                        self.capture(err, .array, .none);
                        self.failure.?.element = .binary_data_array;
                        return @as(Error!model.Node, err);
                    });
                }
                continue;
            }
            const child_kind = self.firstChildKind(kind_value, seen) orelse {
                if (retention == .tree and content.items.len == 0) try self.startContent(&content, param_count, child_count);
                const fragment = try self.readXml(storage, retention == .tree);
                if (retention == .tree) try content.append(self.allocator, .{ .xml = fragment });
                try self.cursor.advance(false);
                continue;
            };
            if (child_kind == .binary and seen.contains(.binary)) return error.InvalidStructure;
            seen.insert(child_kind);
            if (child_count == self.options.limits.list_entries)
                return try self.limitError(.metadata, .list_entries, self.options.limits.list_entries, null);
            if (child_kind == .binary_data_array_list and storage == &self.record_store and child_payload == .retain) {
                if (self.options.array_selector) |selector| {
                    if (selector.select_record) |select| {
                        var view = node;
                        view.params = self.param_scratch.items[params_start..];
                        view.children = self.child_scratch.items[children_start..];
                        child_payload = try select(selector.user_data, .{ .node = view, .groups = self.header.groups });
                    }
                }
            }
            const child = try self.parseNodeFor(storage, depth + 1, true, child_payload, if (retention == .tree) .tree else .none);
            if (retention == .tree) try self.child_scratch.append(self.allocator, child);
            if (retention == .tree and content.items.len != 0) try content.append(self.allocator, .{ .children = 1 });
            child_count += 1;
        }
        if (decode_array and !seen.contains(.binary)) {
            self.capture(error.PayloadNotRetained, .array, .none);
            return error.PayloadNotRetained;
        }
        self.current_kind = kind_value;
        if (retention == .tree) {
            node.params = try storage.copy(cv.Entry, self.param_scratch.items[params_start..]);
            node.children = try storage.copy(model.Node, self.child_scratch.items[children_start..]);
            node.content = try saveContent(storage, content.items);
        }
    }
    const end = if (self.cursor.current) |*current| current else return error.UnexpectedEnd;
    node.end_offset = end.span.end;
    try self.consumeEnd(kind_value, advance_after);
    return node;
}

const ParamAttributes = struct {
    ref: ?[]const u8 = null,
    cv_ref: ?[]const u8 = null,
    accession: ?[]const u8 = null,
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    value_type: ?[]const u8 = null,
    unit_cv_ref: ?[]const u8 = null,
    unit_accession: ?[]const u8 = null,
    unit_name: ?[]const u8 = null,
};
const ParamKind = std.meta.Tag(cv.Entry);
// Compared in order, each against a name of known length, so a match costs one length check per
// earlier entry and one fixed-size comparison; the common fields come first.
const PARAM_ATTRIBUTES = [_]struct { []const u8, std.meta.FieldEnum(ParamAttributes) }{
    .{ "cvRef", .cv_ref },       .{ "accession", .accession },   .{ "name", .name },
    .{ "value", .value },        .{ "unitCvRef", .unit_cv_ref }, .{ "unitAccession", .unit_accession },
    .{ "unitName", .unit_name }, .{ "type", .value_type },       .{ "ref", .ref },
};

fn paramKind(self: *const Engine, start: *const xml.StartElement) ?ParamKind {
    if (!std.mem.eql(u8, start.name.expanded.namespace_uri orelse "", self.cursor.mzml_namespace)) return null;
    const local = start.name.expanded.local;
    if (std.mem.eql(u8, local, "referenceableParamGroupRef")) return .group_ref;
    if (std.mem.eql(u8, local, "cvParam")) return .cv;
    if (std.mem.eql(u8, local, "userParam")) return .user;
    return null;
}

fn parseParams(self: *Engine, storage: *Storage, comptime retain: bool, count: *usize) Error!void {
    const entries = &self.param_scratch;
    // The event is read where the cursor keeps it, not copied: it was just written there, and a
    // wider copy would wait on those stores.
    while (self.cursor.current) |*event| {
        if (event.data != .start_element) break;
        const start = &event.data.start_element;
        const selected = self.paramKind(start) orelse break;
        if (count.* == self.options.limits.list_entries)
            return try self.limitError(.metadata, .list_entries, self.options.limits.list_entries, null);
        var has_extra = retain and self.cursor.hasAdditionalNamespaces();
        var attrs = paramAttributes(start, selected, &has_extra);
        if (retain) try copyParamAttributes(storage, &attrs);
        const has_content = !start.empty_element_syntax;
        const extra = if (retain and (has_extra or has_content)) try self.copyParamExtra(storage, start.*, selected) else null;
        try self.addParam(selected, &attrs, extra, retain, count);
        if (!has_content) {
            // An empty parameter's end event carries nothing, so the cursor closes it in place.
            self.cursor.closeEmpty();
            try self.takeParams(storage, retain, count);
            try self.cursor.advance(false);
            continue;
        }
        try self.cursor.advance(true);
        var content: std.ArrayList(cv.ParameterXml.Part) = .empty;
        defer content.deinit(self.allocator);
        while (self.cursor.current) |current| {
            const part: cv.ParameterXml.Part = switch (current.data) {
                .end_element => break,
                .start_element => .{ .xml = try self.readXml(storage, retain) },
                .text => blk: {
                    var bytes: std.ArrayList(u8) = .empty;
                    while (self.cursor.current) |text| {
                        if (text.data != .text) break;
                        if (retain) {
                            if (text.data.text.bytes.len > storage.limit -| storage.used -| bytes.items.len)
                                return try storage.limitError(bytes.items.len +| text.data.text.bytes.len);
                            try bytes.appendSlice(storage.arena.allocator(), text.data.text.bytes);
                        }
                        try self.cursor.advance(true);
                    }
                    storage.used += bytes.items.len;
                    break :blk .{ .text = bytes.items };
                },
            };
            if (retain) {
                if (content.items.len == self.options.limits.list_entries)
                    return try self.limitError(.metadata, .list_entries, self.options.limits.list_entries, null);
                try content.append(self.allocator, part);
            }
            if (part != .text) try self.cursor.advance(true);
        }
        if (retain) extra.?.content = try storage.copy(cv.ParameterXml.Part, content.items);
        if (retain and !has_extra and content.items.len == 0) switch (entries.items[entries.items.len - 1]) {
            inline else => |*param| param.xml = null,
        };
        const end = self.cursor.current orelse return error.UnexpectedEnd;
        if (end.data != .end_element) return error.InvalidStructure;
        try self.cursor.advance(false);
    }
}

// Adds a parameter whose attributes are stored, or only counts it.
fn addParam(self: *Engine, selected: ParamKind, attrs: *const ParamAttributes, extra: ?*cv.ParameterXml, comptime retain: bool, count: *usize) Error!void {
    const entries = &self.param_scratch;
    if (retain and count.* == 0) try entries.ensureUnusedCapacity(self.allocator, @min(8, self.options.limits.list_entries));
    const unit: cv.Unit = .{
        .cv_ref = attrs.unit_cv_ref,
        .name = attrs.unit_name,
        .accession = if (attrs.unit_accession) |value| .{ .raw = value } else null,
    };
    const entry: cv.Entry = switch (selected) {
        .group_ref => .{ .group_ref = .{ .ref = attrs.ref, .xml = extra, .position = try self.groupPosition(attrs.ref) } },
        .cv => .{ .cv = .{
            .cv_ref = attrs.cv_ref,
            .name = attrs.name,
            .accession = if (attrs.accession) |value| .{ .raw = value } else null,
            .value = attrs.value,
            .unit = unit,
            .xml = extra,
        } },
        .user => .{ .user = .{
            .name = attrs.name,
            .value = attrs.value,
            .value_type = attrs.value_type,
            .unit = unit,
            .xml = extra,
        } },
    };
    if (retain) try entries.append(self.allocator, entry);
    count.* += 1;
}

// The parameters that come next, as long as the cursor can read them in place. It stops before
// anything else, which the caller reads through the cursor's events, so every limit and fault is
// found there.
fn takeParams(self: *Engine, storage: *Storage, comptime retain: bool, count: *usize) Error!void {
    if (retain and self.cursor.hasAdditionalNamespaces()) return;
    var values: [MAX_PLAIN_FIELDS]?[]const u8 = undefined;
    while (count.* != self.options.limits.list_entries) {
        const shape = self.cursor.takePlainElement(&PLAIN_ELEMENTS, &values) orelse return;
        var attrs: ParamAttributes = .{};
        switch (shape) {
            inline 0...PLAIN_PARAMS.len - 1 => |i| inline for (PLAIN_PARAMS[i].fields, 0..) |field, k| {
                @field(attrs, @tagName(field)) = values[k];
            },
            else => unreachable,
        }
        if (retain) try copyParamAttributes(storage, &attrs);
        try self.addParam(PLAIN_PARAMS[shape].kind, &attrs, null, retain, count);
    }
}

const ParamField = std.meta.FieldEnum(ParamAttributes);
// Each kind of parameter with the fields it has, as `parameterAttribute` allows them.
const PLAIN_PARAMS = [_]struct { kind: ParamKind, name: []const u8, fields: []const ParamField }{
    .{ .kind = .cv, .name = "cvParam", .fields = &.{ .cv_ref, .accession, .name, .value, .unit_cv_ref, .unit_accession, .unit_name } },
    .{ .kind = .user, .name = "userParam", .fields = &.{ .name, .value, .value_type, .unit_cv_ref, .unit_accession, .unit_name } },
    .{ .kind = .group_ref, .name = "referenceableParamGroupRef", .fields = &.{.ref} },
};
const MAX_PLAIN_FIELDS = 7;
const PLAIN_ELEMENTS = blk: {
    var elements: [PLAIN_PARAMS.len]xml.PlainElement = undefined;
    for (PLAIN_PARAMS, &elements) |param, *element| {
        var names: [param.fields.len][]const u8 = undefined;
        for (param.fields, &names) |field, *name| {
            name.* = for (PARAM_ATTRIBUTES) |attribute| {
                if (attribute[1] == field) break attribute[0];
            } else unreachable;
        }
        const final = names;
        element.* = .{ .name = param.name, .attributes = &final };
    }
    break :blk elements;
};

fn paramAttributes(start: *const xml.StartElement, selected: ParamKind, has_extra: *bool) ParamAttributes {
    var result: ParamAttributes = .{};
    for (start.attributes) |*attribute| {
        const field = parameterAttribute(&attribute.name.expanded, selected) orelse {
            has_extra.* = true;
            continue;
        };
        switch (field) {
            inline else => |tag| @field(result, @tagName(tag)) = attribute.value,
        }
    }
    return result;
}

// Moves a parameter's values into storage, in one allocation.
fn copyParamAttributes(storage: *Storage, result: *ParamAttributes) Error!void {
    var length: usize = 0;
    inline for (std.meta.fields(ParamAttributes)) |field| {
        if (@field(result, field.name)) |value| length = std.math.add(usize, length, value.len) catch return error.LimitExceeded;
    }
    const bytes = try storage.alloc(u8, length);
    var position: usize = 0;
    inline for (std.meta.fields(ParamAttributes)) |field| {
        if (@field(result, field.name)) |value| {
            const copied = bytes[position..][0..value.len];
            @memcpy(copied, value);
            @field(result, field.name) = copied;
            position += value.len;
        }
    }
}

// Inline: called for every attribute of every parameter, and as a call its optional result went
// through the stack as two byte stores read back as one word, a store-forwarding stall on each.
inline fn parameterAttribute(name: *const xml.ExpandedName, selected: ParamKind) ?std.meta.FieldEnum(ParamAttributes) {
    if (name.namespace_uri != null) return null;
    const field = inline for (PARAM_ATTRIBUTES) |entry| {
        if (std.mem.eql(u8, name.local, entry[0])) break entry[1];
    } else return null;
    if (selected == .group_ref) return if (field == .ref) field else null;
    return switch (field) {
        .ref => null,
        .cv_ref, .accession => if (selected == .cv) field else null,
        .value_type => if (selected == .user) field else null,
        else => field,
    };
}

fn copyParamExtra(self: *Engine, storage: *Storage, start: xml.StartElement, selected: ParamKind) Error!*cv.ParameterXml {
    const result = &(try storage.alloc(cv.ParameterXml, 1))[0];
    result.* = .{ .attributes = try self.copyForeignAttributes(storage, start, selected) };
    return result;
}

const REPEATED_ID = std.math.maxInt(usize);

// The position of the group a reference names, when its ID is unique in reference_groups.
fn groupPosition(self: *Engine, ref: ?[]const u8) Error!?usize {
    const groups = self.reference_groups;
    const id = ref orelse return null;
    if (groups.len == 0) return null;
    if (groups.ptr != self.group_positions_of.ptr or groups.len != self.group_positions_of.len) {
        self.group_positions_of = &.{};
        self.group_ids.clear();
        self.group_positions.clearRetainingCapacity();
        for (groups, 0..) |group, position| {
            try self.group_positions.ensureUnusedCapacity(self.allocator, 1);
            const found = self.group_ids.add(self.allocator, cv.idKey(group.id)) catch |err| switch (err) {
                error.LimitExceeded => return try self.limitError(.metadata, .id_search, text_table.MAX_STEPS, null),
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (found.added) {
                self.group_positions.appendAssumeCapacity(position);
            } else self.group_positions.items[found.position] = REPEATED_ID;
        }
        self.group_positions_of = groups;
    }
    const found = self.group_ids.find(cv.idKey(id)) orelse return null;
    const position = self.group_positions.items[found];
    return if (position == REPEATED_ID) null else position;
}

fn copyAttributes(
    self: *Engine,
    storage: *Storage,
    start: *const xml.StartElement,
    requires_id: bool,
    comptime retain: bool,
) Error![]const model.Attribute {
    if (requires_id and start.attribute(null, "id") == null) return try self.attributeError(error.MissingAttribute, .id);
    if (retain and self.cursor.hasAdditionalNamespaces()) return self.copyForeignAttributes(storage, start.*, null);
    var byte_count: usize = 0;
    var attribute_count: usize = 0;
    for (start.attributes) |attribute| {
        const name = attribute.name.expanded;
        if (name.namespace_uri) |uri| {
            if (!std.mem.eql(u8, uri, xml.XSI) or !std.mem.eql(u8, name.local, "schemaLocation"))
                return if (retain) self.copyForeignAttributes(storage, start.*, null) else &.{};
        }
        if (retain) {
            attribute_count += 1;
            byte_count = std.math.add(usize, byte_count, name.local.len) catch return error.LimitExceeded;
            byte_count = std.math.add(usize, byte_count, attribute.value.len) catch return error.LimitExceeded;
        }
    }
    if (!retain) return &.{};
    const result = try storage.alloc(model.Attribute, attribute_count);
    const bytes = try storage.alloc(u8, byte_count);
    var offset: usize = 0;
    var position: usize = 0;
    for (start.attributes) |attribute| {
        const name = attribute.name.expanded;
        const copied_name = bytes[offset..][0..name.local.len];
        @memcpy(copied_name, name.local);
        offset += name.local.len;
        const value = bytes[offset..][0..attribute.value.len];
        @memcpy(value, attribute.value);
        offset += attribute.value.len;
        result[position] = .{
            .name = copied_name,
            .namespace_uri = if (name.namespace_uri != null) xml.XSI else null,
            .value = value,
        };
        position += 1;
    }
    return result;
}

// The in-scope declarations, then the element's own attributes (a parameter's fields excluded).
// Nodes and parameters in one scope share the declarations, copied once into storage.
fn copyForeignAttributes(self: *Engine, storage: *Storage, start: xml.StartElement, parameter: ?ParamKind) Error![]const model.Attribute {
    const scope = try self.scopeDeclarations(storage);
    var own: usize = 0;
    for (start.attributes) |attribute| {
        if (parameter) |selected| if (parameterAttribute(&attribute.name.expanded, selected) != null) continue;
        own += 1;
    }
    if (own == 0) return scope;
    const result = try storage.alloc(model.Attribute, scope.len + own);
    @memcpy(result[0..scope.len], scope);
    var i = scope.len;
    for (start.attributes) |attribute| {
        if (parameter) |selected| if (parameterAttribute(&attribute.name.expanded, selected) != null) continue;
        result[i] = .{
            .name = try storage.copy(u8, attribute.name.raw),
            .namespace_uri = if (attribute.name.expanded.namespace_uri) |uri| try storage.copy(u8, uri) else null,
            .value = try storage.copy(u8, attribute.value),
        };
        i += 1;
    }
    return result;
}

// Every in-scope binding as an xmlns attribute, with xmlns="" when no default is bound.
fn scopeDeclarations(self: *Engine, storage: *Storage) Error![]const model.Attribute {
    const cache = &self.scope_declarations;
    if (cache.storage == storage and cache.resets == storage.resets and cache.scope == self.cursor.namespace_scope)
        return cache.attributes;
    var count: usize = 0;
    var position: usize = 0;
    var has_default = false;
    while (self.cursor.namespaceAt(&position)) |binding| {
        count += 1;
        has_default = has_default or binding.prefix.len == 0;
    }
    if (!has_default) count += 1;
    const result = try storage.alloc(model.Attribute, count);
    position = 0;
    var i: usize = 0;
    while (self.cursor.namespaceAt(&position)) |binding| {
        const name = try storage.alloc(u8, if (binding.prefix.len == 0) 5 else 6 + binding.prefix.len);
        @memcpy(name[0..5], "xmlns");
        if (binding.prefix.len != 0) {
            name[5] = ':';
            @memcpy(name[6..], binding.prefix);
        }
        result[i] = .{ .name = name, .namespace_uri = xml.XMLNS_NAMESPACE, .value = try storage.copy(u8, binding.uri) };
        i += 1;
    }
    if (!has_default) result[i] = .{ .name = "xmlns", .namespace_uri = xml.XMLNS_NAMESPACE, .value = "" };
    cache.* = .{ .storage = storage, .resets = storage.resets, .scope = self.cursor.namespace_scope, .attributes = result };
    return result;
}

fn startContent(self: *Engine, content: *std.ArrayList(model.Content.Item), params: usize, children: usize) Error!void {
    try content.append(self.allocator, .{ .params = params });
    try content.append(self.allocator, .{ .children = children });
}

fn saveContent(storage: *Storage, items: []const model.Content.Item) Error!?*const model.Content {
    if (items.len == 0) return null;
    const result = &(try storage.alloc(model.Content, 1))[0];
    result.* = .{ .items = try storage.copy(model.Content.Item, items) };
    return result;
}

fn readXml(self: *Engine, storage: *Storage, comptime retain: bool) Error![]const u8 {
    var remaining = self.options.limits.nodes - storage.nodes;
    if (!retain) {
        self.cursor.skipElement(&remaining) catch |err| return switch (err) {
            error.LimitExceeded => if (self.cursor.limit_failure == .nodes)
                try self.limitError(.metadata, .nodes, self.options.limits.nodes, null)
            else
                err,
            else => err,
        };
        storage.nodes = self.options.limits.nodes - remaining;
        return &.{};
    }
    var output: FragmentBuffer = .{ .allocator = self.allocator, .limit = storage.limit -| storage.used };
    defer output.bytes.deinit(self.allocator);
    var writer = xml.Writer.init(self.allocator, &output.writer, .{ .fragment = true });
    defer writer.deinit();
    self.cursor.writeElement(&writer, &remaining) catch |err| return switch (err) {
        error.WriteFailed => if ((output.failure orelse error.InvalidXml) == error.LimitExceeded)
            try storage.limitError(null)
        else
            output.failure orelse error.InvalidXml,
        error.InvalidName, error.InvalidCharacter, error.InvalidNamespace, error.DuplicateAttribute => error.InvalidXml,
        error.LimitExceeded => if (self.cursor.limit_failure == .nodes)
            try self.limitError(.metadata, .nodes, self.options.limits.nodes, null)
        else if (writer.failure != null)
            try self.limitError(.metadata, .depth, schema.MAX_DEPTH, null)
        else
            error.LimitExceeded,
        else => |other| other,
    };
    storage.nodes = self.options.limits.nodes - remaining;
    return try storage.copy(u8, output.bytes.items);
}

const FragmentBuffer = struct {
    allocator: std.mem.Allocator,
    limit: usize,
    bytes: std.ArrayList(u8) = .empty,
    failure: ?Error = null,
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FragmentBuffer = @alignCast(@fieldParentPtr("writer", writer));
        std.debug.assert(writer.end == 0 and data.len == 1 and splat == 1);
        const bytes = data[0];
        if (bytes.len > self.limit - self.bytes.items.len) {
            self.failure = error.LimitExceeded;
            return error.WriteFailed;
        }
        const needed = self.bytes.items.len + bytes.len;
        if (needed > self.bytes.capacity) {
            const capacity = @min(self.limit, @max(needed, self.bytes.capacity +| self.bytes.capacity / 2 +| 256));
            self.bytes.ensureTotalCapacityPrecise(self.allocator, capacity) catch {
                self.failure = error.OutOfMemory;
                return error.WriteFailed;
            };
        }
        self.bytes.appendSliceAssumeCapacity(bytes);
        return bytes.len;
    }
};

const Storage = struct {
    arena: Arena,
    limit: usize,
    used: usize = 0,
    nodes: usize = 0,
    arrays: usize = 0,
    exceeded: bool = false,
    // The bytes the failed request would have needed, when known.
    needed: ?usize = null,
    // Counts resets, so a slice cached from this storage is not reused after one.
    resets: usize = 0,
    // Capacity reserved for retained binary text and left unused, which later reservations leave
    // room for, so the record's reservations stay within its limit. Not part of `used`: the
    // limit's verdict counts stored bytes.
    unused: usize = 0,

    fn init(allocator: std.mem.Allocator, limit: usize) Storage {
        return .{ .arena = .init(allocator), .limit = limit };
    }

    fn reset(self: *Storage) void {
        self.arena.reset(RETAINED_BYTES);
        self.used = 0;
        self.nodes = 0;
        self.arrays = 0;
        self.exceeded = false;
        self.needed = null;
        self.unused = 0;
        self.resets +%= 1;
    }

    fn charge(self: *Storage, comptime T: type, count: usize) Error!void {
        const bytes = std.math.mul(usize, count, @sizeOf(T)) catch return error.LimitExceeded;
        if (bytes > self.limit -| self.used) return try self.limitError(bytes);
        self.used += bytes;
    }

    fn limitError(self: *Storage, request: ?usize) Error!noreturn {
        self.exceeded = true;
        self.needed = if (request) |bytes| self.used +| bytes else null;
        return error.LimitExceeded;
    }

    fn alloc(self: *Storage, comptime T: type, count: usize) Error![]T {
        try self.charge(T, count);
        return self.arena.allocator().alloc(T, count);
    }

    fn copy(self: *Storage, comptime T: type, values: []const T) Error![]T {
        const result = try self.alloc(T, values.len);
        @memcpy(result, values);
        return result;
    }
};

// --- Tests ---

// Reads one record after a synthetic ancestor prefix, with offsets relative to physical_start in
// the original source.
fn parseFragment(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    options: Options,
    ancestors: usize,
    physical_start: u64,
    prefix_length: usize,
) FragmentError!owned.Record {
    if (prefix_length > bytes.len) return error.InvalidOptions;
    var input = std.Io.Reader.fixed(bytes);
    var reader = try init(allocator, &input, options);
    defer reader.deinit();
    return reader.readFragment(
        allocator,
        &input,
        ancestors,
        physical_start,
        prefix_length,
        true,
        false,
        .{ .kind = .spectrum, .id = "scan=1" },
    );
}

test "[integration] - [mzML fragment parsing]: preserves text boundaries and physical offsets" {
    const prefix = "<mzML xmlns='http://psi.hupo.org/ms/mzml'>";
    const cases = [_]struct { text: []const u8, failure: ?Error }{
        .{ .text = "e\u{301}", .failure = null },
        .{ .text = "value\x01", .failure = error.InvalidXml },
        .{ .text = "value\xff", .failure = error.InvalidEncoding },
    };
    const wrappers = .{
        .{ "<userParam name='note' value='", "'/>", true },
        .{ "<!--", "-->", false },
        .{ "<?note ", "?>", false },
    };
    inline for (wrappers) |wrapper| {
        for (cases) |case| {
            const source = try std.fmt.allocPrint(
                std.testing.allocator,
                "{s}<spectrum id='scan=1' index='0' defaultArrayLength='0'>{s}{s}{s}</spectrum></mzML>",
                .{ prefix, wrapper[0], case.text, wrapper[1] },
            );
            defer std.testing.allocator.free(source);
            const result = parseFragment(std.testing.allocator, source, .{}, 1, 4096, prefix.len);
            if (case.failure) |failure| {
                try std.testing.expectError(failure, result);
            } else {
                var record = try result;
                defer record.deinit();
                if (wrapper[2]) {
                    try std.testing.expectEqualStrings(case.text, record.value.node.params[0].user.value.?);
                } else try std.testing.expectEqual(@as(usize, 0), record.value.node.params.len);
                try std.testing.expectEqual(@as(u64, 4096), record.value.node.start_offset);
            }
        }
    }
}

test "[edge] - [mzML fragment parsing]: retains offsets beyond 32-bit positions" {
    const prefix = "<mzML xmlns='http://psi.hupo.org/ms/mzml'>";
    var record = try parseFragment(
        std.testing.allocator,
        prefix ++ "<spectrum id='scan=1' index='0' defaultArrayLength='0'/></mzML>",
        .{},
        1,
        0x1_0000_0000,
        prefix.len,
    );
    defer record.deinit();
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), record.value.node.start_offset);
}
