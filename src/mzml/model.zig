//! mzML's elements as plain values: a tree of `Node`, each with its attributes, parameters,
//! children, and text in source order, and typed views of the records, scans, ions, and arrays in
//! it.
//!
//! Slices borrow from their owner: a reader's records and items until the next read, its header
//! until the reader's `deinit`, an owned copy until its own. Null means that the document does not
//! say. A repeated or contradicting parameter is an error, never resolved to one of its copies. A
//! writer uses a record's `node`; the parsed fields beside it are for reading.

const std = @import("std");
const cv = @import("../cv/source.zig");
const encoding = @import("../binary/encoding.zig");
const arrays = @import("../binary/arrays.zig");

pub const Kind = enum {
    mzml,
    cv_list,
    cv,
    file_description,
    file_content,
    source_file_list,
    source_file,
    contact,
    referenceable_param_group_list,
    referenceable_param_group,
    sample_list,
    sample,
    software_list,
    software,
    software_param,
    acquisition_settings_list,
    acquisition_settings,
    scan_settings_list,
    scan_settings,
    source_file_ref_list,
    source_file_ref,
    target_list,
    target,
    instrument_configuration_list,
    instrument_configuration,
    component_list,
    source,
    analyzer,
    detector,
    software_ref,
    data_processing_list,
    data_processing,
    processing_method,
    run,
    spectrum_list,
    spectrum,
    spectrum_description,
    acquisition_list,
    acquisition,
    scan_list,
    scan,
    scan_window_list,
    scan_window,
    precursor_list,
    precursor,
    isolation_window,
    selected_ion_list,
    selected_ion,
    activation,
    product_list,
    product,
    binary_data_array_list,
    binary_data_array,
    binary,
    chromatogram_list,
    chromatogram,
    indexed_mzml,
    index_list,
    index,
    offset,
    index_list_offset,
    file_checksum,

    pub fn xmlName(self: Kind) []const u8 {
        return switch (self) {
            .mzml => "mzML",
            .indexed_mzml => "indexedmzML",
            inline else => |kind| comptime camelCase(@tagName(kind)),
        };
    }
};

pub const Attribute = cv.Attribute;

pub const Item = union(enum) {
    list_start: struct { kind: Kind, list: RecordList },
    record: Record,
    xml: []const u8,
    list_end,
    run_end,
};

pub const Content = struct {
    pub const Item = union(enum) { params: usize, children: usize, xml: []const u8 };

    items: []const Content.Item,
};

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

    pub fn attribute(self: Node, name: []const u8) ?[]const u8 {
        for (self.attributes) |attr| {
            if (attr.namespace_uri == null and std.mem.eql(u8, name, attr.name)) return attr.value;
        }
        return null;
    }

    pub fn child(self: Node, kind: Kind) ?Node {
        for (self.children) |node| if (node.kind == kind) return node;
        return null;
    }

    pub fn declaredCount(self: Node) cv.ValueError!?usize {
        const value = self.attribute("count") orelse return null;
        return try cv.parseInteger(usize, value);
    }

    pub fn cvDeclaration(self: Node) error{UnexpectedElement}!cv.Declaration {
        if (self.kind != .cv) return error.UnexpectedElement;
        return .{
            .id = self.attribute("id"),
            .full_name = self.attribute("fullName"),
            .uri = self.attribute("URI"),
            .version = self.attribute("version"),
        };
    }

    pub fn parameter(self: Node, groups: []const cv.Group, accession: cv.Accession) ParameterError!?cv.Param {
        return switch (try cv.findOne(self.params, groups, accession)) {
            .missing => null,
            .one => |param| param,
            .repeated => error.RepeatedParameter,
        };
    }

    pub fn integer(self: Node, comptime T: type, groups: []const cv.Group, accession: cv.Accession) (ParameterError || cv.ValueError)!?T {
        const param = try self.parameter(groups, accession) orelse return null;
        return try cv.parseInteger(T, param.value);
    }

    pub fn number(self: Node, groups: []const cv.Group, accession: cv.Accession) (ParameterError || cv.ValueError)!?Number {
        const param = try self.parameter(groups, accession) orelse return null;
        return .{ .value = try cv.parseFloat(f64, param.value), .parameter = param };
    }

    pub fn scanStartTime(self: Node, groups: []const cv.Group) FieldError!?Number {
        if (self.kind != .scan) return error.UnexpectedElement;
        return self.number(groups, Terms.SCAN_START_TIME);
    }

    pub fn selectedIons(self: Node) error{UnexpectedElement}![]const Node {
        if (self.kind != .precursor) return error.UnexpectedElement;
        return listItems(self, .selected_ion_list);
    }

    pub fn selectedIonValues(self: Node, groups: []const cv.Group) FieldError!SelectedIon {
        const fields = try self.selectedIonFields(groups);
        return .{ .mz = try fields.mz, .charge = try fields.charge, .intensity = try fields.intensity };
    }

    pub fn selectedIonFields(self: Node, groups: []const cv.Group) error{UnexpectedElement}!SelectedIonFields {
        if (self.kind != .selected_ion) return error.UnexpectedElement;
        const mz = self.number(groups, Terms.SELECTED_ION_MZ);
        return .{
            .mz = if (mz) |found| found orelse self.number(groups, Terms.HISTORICAL_SELECTED_ION_MZ) else |err| err,
            .charge = self.integer(i32, groups, Terms.CHARGE_STATE),
            .intensity = self.number(groups, Terms.PEAK_INTENSITY),
        };
    }

    pub fn isolationWindowValues(self: Node, groups: []const cv.Group) FieldError!IsolationWindow {
        const fields = try self.isolationWindowFields(groups);
        return .{ .target = try fields.target, .lower_offset = try fields.lower_offset, .upper_offset = try fields.upper_offset };
    }

    pub fn isolationWindowFields(self: Node, groups: []const cv.Group) error{UnexpectedElement}!IsolationWindowFields {
        if (self.kind != .isolation_window) return error.UnexpectedElement;
        return .{
            .target = self.number(groups, Terms.ISOLATION_TARGET_MZ),
            .lower_offset = self.number(groups, Terms.ISOLATION_LOWER_OFFSET),
            .upper_offset = self.number(groups, Terms.ISOLATION_UPPER_OFFSET),
        };
    }
};

pub const ParameterError = cv.ExpansionError || error{RepeatedParameter};
pub const LookupError = ParameterError || error{RepeatedArray};

pub const Number = struct { value: f64, parameter: cv.Param };

pub const FieldError = ParameterError || cv.ValueError || error{UnexpectedElement};
pub const MetadataError = FieldError || error{ ConflictingParameter, RepeatedArray };

pub const Polarity = enum { positive, negative };

pub const Representation = enum { centroid, profile };

pub const SelectedIon = struct { mz: ?Number, charge: ?i32, intensity: ?Number };

pub const SelectedIonFields = struct { mz: FieldError!?Number, charge: FieldError!?i32, intensity: FieldError!?Number };

pub const IsolationWindow = struct { target: ?Number, lower_offset: ?Number, upper_offset: ?Number };

pub const IsolationWindowFields = struct {
    target: FieldError!?Number,
    lower_offset: FieldError!?Number,
    upper_offset: FieldError!?Number,
};

pub const Terms = struct {
    pub const MS_LEVEL: cv.Accession = .{ .raw = "MS:1000511" };
    pub const POSITIVE_SCAN: cv.Accession = .{ .raw = "MS:1000130" };
    pub const NEGATIVE_SCAN: cv.Accession = .{ .raw = "MS:1000129" };
    pub const CENTROID_SPECTRUM: cv.Accession = .{ .raw = "MS:1000127" };
    pub const PROFILE_SPECTRUM: cv.Accession = .{ .raw = "MS:1000128" };
    pub const SCAN_START_TIME: cv.Accession = .{ .raw = "MS:1000016" };
    pub const SELECTED_ION_MZ: cv.Accession = .{ .raw = "MS:1000744" };
    pub const HISTORICAL_SELECTED_ION_MZ: cv.Accession = .{ .raw = "MS:1000040" };
    pub const CHARGE_STATE: cv.Accession = .{ .raw = "MS:1000041" };
    pub const PEAK_INTENSITY: cv.Accession = .{ .raw = "MS:1000042" };
    pub const ISOLATION_TARGET_MZ: cv.Accession = .{ .raw = "MS:1000827" };
    pub const ISOLATION_LOWER_OFFSET: cv.Accession = .{ .raw = "MS:1000828" };
    pub const ISOLATION_UPPER_OFFSET: cv.Accession = .{ .raw = "MS:1000829" };
    pub const MZ_ARRAY: cv.Accession = .{ .raw = "MS:1000514" };
    pub const INTENSITY_ARRAY: cv.Accession = .{ .raw = "MS:1000515" };
    pub const TIME_ARRAY: cv.Accession = .{ .raw = "MS:1000595" };
};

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
    ) (std.mem.Allocator.Error || error{UnexpectedElement})![]cv.Declaration {
        const nodes = if (self.document.child(.cv_list)) |list| list.children else &.{};
        const declarations = try allocator.alloc(cv.Declaration, nodes.len);
        errdefer allocator.free(declarations);
        for (declarations, nodes) |*declaration, node| declaration.* = try node.cvDeclaration();
        return declarations;
    }
};

pub const RecordList = struct {
    attributes: []const Attribute,
    declared_count: ?usize,
    observed_count: usize = 0,
};

pub const Record = struct {
    node: Node,
    id: []const u8,
    index: ?usize,
    default_array_length: ?usize,

    pub fn msLevel(self: Record, groups: []const cv.Group) FieldError!?i32 {
        if (self.node.kind != .spectrum) return error.UnexpectedElement;
        return self.node.integer(i32, groups, Terms.MS_LEVEL);
    }

    pub fn polarity(self: Record, groups: []const cv.Group) (ParameterError || error{ UnexpectedElement, ConflictingParameter })!?Polarity {
        if (self.node.kind != .spectrum and self.node.kind != .chromatogram)
            return error.UnexpectedElement;
        const positive = try recordFlags(self.node, groups, Terms.POSITIVE_SCAN, Terms.NEGATIVE_SCAN) orelse return null;
        return if (positive) .positive else .negative;
    }

    pub fn representation(
        self: Record,
        groups: []const cv.Group,
    ) (ParameterError || error{ UnexpectedElement, ConflictingParameter })!?Representation {
        if (self.node.kind != .spectrum) return error.UnexpectedElement;
        const centroid = try recordFlags(self.node, groups, Terms.CENTROID_SPECTRUM, Terms.PROFILE_SPECTRUM) orelse return null;
        return if (centroid) .centroid else .profile;
    }

    pub fn scans(self: Record) []const Node {
        if (self.node.child(.spectrum_description)) |description| return firstChild(description, .scan);
        return listItems(self.node, .scan_list);
    }

    pub fn precursors(self: Record) []const Node {
        return recordChildren(self.node.child(.spectrum_description) orelse self.node, .precursor_list, .precursor);
    }

    pub fn products(self: Record) []const Node {
        return recordChildren(self.node, .product_list, .product);
    }

    pub fn binaryArrays(self: Record) []const Node {
        const list = self.node.child(.binary_data_array_list) orelse return &.{};
        return list.children;
    }

    pub fn arrays(self: Record, groups: []const cv.Group) BinaryArrayIterator {
        return .{
            .nodes = self.binaryArrays(),
            .groups = groups,
            .default_length = self.default_array_length,
        };
    }

    pub fn arrayByRole(self: Record, groups: []const cv.Group, role: cv.Accession) LookupError!?Node {
        var result: ?Node = null;
        for (self.binaryArrays()) |node| {
            if (try node.parameter(groups, role) == null) continue;
            if (result != null) return error.RepeatedArray;
            result = node;
        }
        return result;
    }
};

pub const Primitive = encoding.Primitive;
pub const Encoding = encoding.Encoding;
pub const EncodingTerm = encoding.EncodingTerm;
pub const encodingTerm = encoding.encodingTerm;
pub const ArrayRole = enum { mz, intensity, time, other };

pub const EncodingError = encoding.Error || error{UnexpectedElement};

pub const BinaryArray = struct {
    node: Node,
    encoding: Encoding,
    length: usize,

    pub fn init(
        node: Node,
        default_length: ?usize,
        groups: []const cv.Group,
    ) (EncodingError || cv.ValueError || error{MissingAttribute})!BinaryArray {
        const descriptor = try arrayEncoding(node, groups);
        const length = if (node.attribute("arrayLength")) |value|
            try cv.parseInteger(usize, value)
        else
            default_length orelse return error.MissingAttribute;
        return .{ .node = node, .encoding = descriptor, .length = length };
    }

    pub fn decode(
        self: BinaryArray,
        comptime T: type,
        output: []T,
        scratch: arrays.Scratch,
    ) (arrays.DecodeError || error{PayloadNotRetained})![]T {
        if (self.encoding.decodedPrimitive() != Primitive.of(T)) return error.TypeMismatch;
        if (output.len < self.length) return error.OutputTooSmall;
        const values = output[0..self.length];
        const binary = self.node.child(.binary) orelse return error.PayloadNotRetained;
        const text = binary.text orelse return error.PayloadNotRetained;
        const pipeline = self.encoding.payloadPipeline(self.length, std.mem.trim(u8, text, cv.XML_WHITESPACE).len == 0);
        try arrays.decode(T, values, text, pipeline, scratch);
        return values;
    }
};

pub const BinaryArrayIterator = struct {
    nodes: []const Node,
    groups: []const cv.Group,
    default_length: ?usize,
    position: usize = 0,
    failed: ?(EncodingError || cv.ValueError || error{MissingAttribute}) = null,

    pub fn next(self: *BinaryArrayIterator) (EncodingError || cv.ValueError || error{MissingAttribute})!?BinaryArray {
        if (self.failed) |failure| return failure;
        if (self.position == self.nodes.len) return null;
        const node = self.nodes[self.position];
        self.position += 1;
        return BinaryArray.init(node, self.default_length, self.groups) catch |failure| {
            self.failed = failure;
            return failure;
        };
    }
};

pub fn arrayRole(node: Node, groups: []const cv.Group) cv.ExpansionError!ArrayRole {
    var role: ArrayRole = .other;
    var params: cv.ParamIterator(&ROLE_TERMS) = .{ .entries = node.params, .groups = groups };
    while (try params.next()) |param| {
        const accession = param.accession orelse continue;
        inline for (ROLE_TERMS, 0..) |term, rank| if (rank < @intFromEnum(role) and std.mem.eql(u8, accession.raw, term)) {
            role = @enumFromInt(rank);
        };
    }
    return role;
}

const ROLE_TERMS = [_][]const u8{ Terms.MZ_ARRAY.raw, Terms.INTENSITY_ARRAY.raw, Terms.TIME_ARRAY.raw };

pub fn arrayEncoding(node: Node, groups: []const cv.Group) EncodingError!Encoding {
    if (node.kind != .binary_data_array) return error.UnexpectedElement;
    return encoding.classify(node.params, groups);
}

pub fn decodeArray(
    comptime T: type,
    output: []T,
    node: Node,
    default_length: ?usize,
    groups: []const cv.Group,
    scratch: arrays.Scratch,
) (EncodingError || cv.ValueError || arrays.DecodeError || error{ MissingAttribute, PayloadNotRetained })![]T {
    return (try BinaryArray.init(node, default_length, groups)).decode(T, output, scratch);
}

fn camelCase(comptime snake: []const u8) []const u8 {
    @setEvalBranchQuota(10_000);
    var result: []const u8 = "";
    var upper = false;
    for (snake) |byte| {
        if (byte == '_') {
            upper = true;
            continue;
        }
        result = result ++ &[_]u8{if (upper) std.ascii.toUpper(byte) else byte};
        upper = false;
    }
    return result;
}

fn listItems(node: Node, kind: Kind) []const Node {
    const list = node.child(kind) orelse return &.{};
    return list.children;
}

fn recordChildren(node: Node, list_kind: Kind, item_kind: Kind) []const Node {
    if (node.kind != .chromatogram) return listItems(node, list_kind);
    return firstChild(node, item_kind);
}

fn firstChild(node: Node, kind: Kind) []const Node {
    for (node.children, 0..) |child, i|
        if (child.kind == kind) return node.children[i .. i + 1];
    return &.{};
}

fn recordFlags(
    node: Node,
    groups: []const cv.Group,
    first: cv.Accession,
    second: cv.Accession,
) (ParameterError || error{ConflictingParameter})!?bool {
    var result = try exclusiveFlags(node, groups, first, second);
    const description = node.child(.spectrum_description) orelse return result;
    for ([_]?Node{ description, description.child(.scan) }) |placement| {
        const found = try exclusiveFlags(placement orelse continue, groups, first, second) orelse continue;
        if (result != null and result.? != found) return error.ConflictingParameter;
        result = found;
    }
    return result;
}

fn exclusiveFlags(
    node: Node,
    groups: []const cv.Group,
    first: cv.Accession,
    second: cv.Accession,
) (ParameterError || error{ConflictingParameter})!?bool {
    const a = try node.parameter(groups, first);
    const b = try node.parameter(groups, second);
    if (a != null and b != null) return error.ConflictingParameter;
    return if (a != null) true else if (b != null) false else null;
}
