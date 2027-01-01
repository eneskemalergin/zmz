//! Fixtures and helpers for the mzML suites, and what the other suites share with them.
//!
//! `PeakAllocator` never grows a block in place, so a peak counts both buffers of every growth, the
//! same on every platform. A fuzz target takes its choices from `Draws`: the fuzzer's `Smith`, or,
//! in an ordinary run, a generator seeded by that run, since Zig 0.16 does not build tests in fuzz
//! mode and a `Smith` over plain bytes varies nothing.

const std = @import("std");
const mzml = @import("zmz").mzml;

pub const HISTORICAL = @embedFile("data/historical.mzML");
pub const EXTENSIONS = @embedFile("data/extensions.mzML");
pub const STREAM_EXTENSIONS = @embedFile("data/stream_extensions.mzML");
pub const KNOWN_CHILDREN = @embedFile("data/known_children.mzML");
pub const REPEATED_CONTAINERS = @embedFile("data/repeated_containers.mzML");
pub const ORDERED_METADATA = @embedFile("data/ordered_metadata.mzML");

pub const HEADER =
    "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1.0' id='example'>" ++
    "<cvList count='1'><cv id='MS' fullName='PSI-MS' URI='urn:test' version=''/></cvList>" ++
    "<fileDescription><fileContent><cvParam cvRef='MS' accession='X:future' name='A&amp;B' value=''/></fileContent></fileDescription>" ++
    "<referenceableParamGroupList count='1'><referenceableParamGroup id='encoding'>" ++
    "<cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/>" ++
    "<cvParam cvRef='MS' accession='MS:1000576' name='no compression'/>" ++
    "</referenceableParamGroup></referenceableParamGroupList>" ++
    "<softwareList count='1'><software id='sw' version='1'/></softwareList>" ++
    "<instrumentConfigurationList count='1'><instrumentConfiguration id='ic'/></instrumentConfigurationList>" ++
    "<dataProcessingList count='1'><dataProcessing id='dp'><processingMethod order='0' softwareRef='sw'/></dataProcessing></dataProcessingList>" ++
    "<run id='r' defaultInstrumentConfigurationRef='ic'>";
pub const ARRAYS =
    "<binaryDataArrayList count='2'>" ++
    "<binaryDataArray encodedLength='12'><referenceableParamGroupRef ref='encoding'/>" ++
    "<cvParam cvRef='MS' accession='X:unknown-role' name='future array'/>" ++
    "<binary>AAAA<![CDATA[AAAA]]>8D8&#61;</binary></binaryDataArray>" ++
    "<binaryDataArray encodedLength='12' arrayLength='1'><referenceableParamGroupRef ref='encoding'/>" ++
    "<binary>AAAAAAAA8D8=</binary></binaryDataArray></binaryDataArrayList>";
pub const SPECTRUM = "<spectrum id='native=a&amp;b' index='0' defaultArrayLength='1'>" ++
    "<scanList count='1'><scan><scanWindowList count='1'><scanWindow/></scanWindowList></scan></scanList>" ++
    "<precursorList count='1'><precursor spectrumRef='earlier'><selectedIonList count='1'>" ++
    "<selectedIon><userParam name='note' value=''/></selectedIon></selectedIonList><activation/></precursor></precursorList>" ++
    "<productList count='1'><product><isolationWindow/></product></productList>" ++ ARRAYS ++ "</spectrum>";
pub const DOCUMENT = HEADER ++ "<spectrumList count='1' defaultDataProcessingRef='dp'>" ++ SPECTRUM ++
    "</spectrumList><chromatogramList count='1' defaultDataProcessingRef='dp'>" ++
    "<chromatogram id='tic' index='0' defaultArrayLength='1'>" ++ ARRAYS ++
    "</chromatogram></chromatogramList></run></mzML>";

pub const REFERENCED_DOCUMENT = HEADER ++ "<spectrumList count='2' defaultDataProcessingRef='dp'>" ++
    "<spectrum id='scan=1' index='0' defaultArrayLength='1' dataProcessingRef='dp'>" ++
    "<scanList count='1'><scan spectrumRef='scan=2' instrumentConfigurationRef='ic'/></scanList>" ++
    "<precursorList count='1'><precursor spectrumRef='scan=2'><selectedIonList count='1'>" ++
    "<selectedIon><userParam name='quantity' unitCvRef='MS'/></selectedIon></selectedIonList><activation/>" ++
    "</precursor></precursorList>" ++ ARRAYS ++ "</spectrum>" ++
    "<spectrum id='scan=2' index='1' defaultArrayLength='0'/></spectrumList>" ++
    "<chromatogramList count='1' defaultDataProcessingRef='dp'>" ++
    "<chromatogram id='tic' index='0' defaultArrayLength='1' dataProcessingRef='dp'>" ++
    "<precursor spectrumRef='scan=1'><activation/></precursor>" ++ ARRAYS ++
    "</chromatogram></chromatogramList></run></mzML>";

pub const BARE_HEADER: mzml.model.Header = .{
    .document = .{ .kind = .mzml, .attributes = &.{.{ .name = "version", .value = "1.1.0" }} },
    .run = .{ .kind = .run },
};

pub const MZ_OPTIONS: mzml.Builder.ArrayOptions = .{
    .cv_ref = "MS",
    .role = .{ .cv_ref = "MS", .accession = mzml.model.Terms.MZ_ARRAY, .name = "m/z array" },
};

pub const PeakAllocator = struct {
    child: std.mem.Allocator,
    held: usize = 0,
    peak: usize = 0,
    allocations: usize = 0,

    pub fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.held += len;
        self.peak = @max(self.peak, self.held);
        self.allocations += 1;
        return memory;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
        self.held -= memory.len;
    }
};

pub const TempFile = struct {
    directory: std.testing.TmpDir,
    handle: std.Io.File,

    pub fn init(bytes: []const u8) !TempFile {
        var directory = std.testing.tmpDir(.{});
        errdefer directory.cleanup();
        const handle = try directory.dir.createFile(std.testing.io, "file", .{ .read = true });
        errdefer handle.close(std.testing.io);
        try handle.writeStreamingAll(std.testing.io, bytes);
        return .{ .directory = directory, .handle = handle };
    }

    pub fn deinit(self: *TempFile) void {
        self.handle.close(std.testing.io);
        self.directory.cleanup();
    }

    pub fn source(self: TempFile) mzml.IndexedReader.Source {
        return .{ .file = .{ .handle = self.handle, .io = std.testing.io } };
    }
};

pub const CallingAllocator = struct {
    child: std.mem.Allocator,
    context: *anyopaque,
    hook: *const fn (context: *anyopaque) void,

    pub fn allocator(self: *CallingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CallingAllocator = @ptrCast(@alignCast(context));
        self.hook(self.context);
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CallingAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

pub const Refusals = struct {
    refused: usize = 0,
    accepted: usize = 0,

    pub fn tally(self: *Refusals, result: anytype) void {
        if (result) |_| {
            self.accepted += 1;
        } else |err| if (err == error.InvalidState) {
            self.refused += 1;
        } else {
            self.accepted += 1;
        }
    }

    pub fn expectAll(self: Refusals) !void {
        try std.testing.expectEqual(0, self.accepted);
        try std.testing.expect(self.refused != 0);
    }
};

pub const CallingReader = struct {
    interface: std.Io.Reader,
    rest: []const u8,
    hook: *const fn (context: *anyopaque) void,
    context: ?*anyopaque = null,
    inside: bool = false,

    pub fn init(buffer: []u8, bytes: []const u8, hook: *const fn (context: *anyopaque) void) CallingReader {
        return .{
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
            .rest = bytes,
            .hook = hook,
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *CallingReader = @alignCast(@fieldParentPtr("interface", r));
        if (self.context) |context| if (!self.inside) {
            self.inside = true;
            defer self.inside = false;
            self.hook(context);
        };
        if (self.rest.len == 0) return error.EndOfStream;
        const length = limit.minInt(@min(self.rest.len, 7));
        try w.writeAll(self.rest[0..length]);
        self.rest = self.rest[length..];
        return length;
    }
};

pub const CallingWriter = struct {
    interface: std.Io.Writer,
    out: *std.Io.Writer,
    hook: *const fn (context: *anyopaque) void,
    context: ?*anyopaque = null,
    inside: bool = false,

    pub fn init(buffer: []u8, out: *std.Io.Writer, hook: *const fn (context: *anyopaque) void) CallingWriter {
        return .{ .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .out = out, .hook = hook };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CallingWriter = @alignCast(@fieldParentPtr("interface", w));
        if (self.context) |context| if (!self.inside) {
            self.inside = true;
            defer self.inside = false;
            self.hook(context);
        };
        try self.out.writeAll(w.buffered());
        w.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.out.writeAll(bytes);
            written += bytes.len;
        }
        for (0..splat) |_| try self.out.writeAll(data[data.len - 1]);
        return written + data[data.len - 1].len * splat;
    }
};

pub const CountingIo = struct {
    calls: usize = 0,
    reads: usize = 0,
    fail_at: ?usize = null,
    vtable: std.Io.VTable = undefined,

    pub fn io(self: *CountingIo) std.Io {
        self.vtable = std.Io.failing.vtable.*;
        self.vtable.fileStat = stat;
        self.vtable.fileReadPositional = read;
        return .{ .userdata = self, .vtable = &self.vtable };
    }

    pub fn restart(self: *CountingIo, fail_at: ?usize) void {
        self.calls = 0;
        self.reads = 0;
        self.fail_at = fail_at;
    }

    fn stat(data: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
        const self: *CountingIo = @ptrCast(@alignCast(data.?));
        self.calls += 1;
        var result = try file.stat(std.testing.io);
        if (self.fail_at == self.calls) result.size += 1;
        return result;
    }

    fn read(data: ?*anyopaque, file: std.Io.File, slices: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        const self: *CountingIo = @ptrCast(@alignCast(data.?));
        self.reads += 1;
        return std.testing.io.vtable.fileReadPositional(std.testing.io.userdata, file, slices, offset);
    }
};

pub fn replaced(source: []const u8, old: []const u8, new: []const u8) ![]u8 {
    try std.testing.expect(std.mem.indexOf(u8, source, old) != null);
    return std.mem.replaceOwned(u8, std.testing.allocator, source, old, new);
}

pub fn corpusDocument(comptime document: []const u8) []const u8 {
    return comptime std.mem.toBytes(@as(u32, document.len)) ++ document;
}

pub const Draws = union(enum) {
    smith: *std.testing.Smith,
    seeded: *Seeded,

    pub const Weight = std.testing.Smith.Weight;

    pub const Seeded = struct {
        random: std.Random,
        document: ?[]const u8 = null,
    };

    pub fn more(self: Draws, go: u64, stop: u64) bool {
        return switch (self) {
            .smith => |smith| !smith.eosWeightedSimple(go, stop),
            .seeded => |seeded| seeded.random.uintLessThan(u64, go + stop) < go,
        };
    }

    pub fn chance(self: Draws, yes: u64, no: u64) bool {
        return switch (self) {
            .smith => |smith| smith.boolWeighted(no, yes),
            .seeded => |seeded| seeded.random.uintLessThan(u64, yes + no) < yes,
        };
    }

    pub fn index(self: Draws, len: usize) usize {
        return switch (self) {
            .smith => |smith| smith.index(len),
            .seeded => |seeded| seeded.random.uintLessThan(usize, len),
        };
    }

    pub fn valueRangeAtMost(self: Draws, comptime T: type, at_least: T, at_most: T) T {
        return switch (self) {
            .smith => |smith| smith.valueRangeAtMost(T, at_least, at_most),
            .seeded => |seeded| seeded.random.intRangeAtMost(T, at_least, at_most),
        };
    }

    pub fn value(self: Draws, comptime T: type) T {
        return switch (self) {
            .smith => |smith| smith.value(T),
            .seeded => |seeded| if (@typeInfo(T) == .@"enum") seeded.random.enumValue(T) else seeded.random.int(T),
        };
    }

    pub fn valueWeighted(self: Draws, weights: []const Weight) u8 {
        const seeded = switch (self) {
            .smith => |smith| return smith.valueWeighted(u8, weights),
            .seeded => |seeded| seeded,
        };
        var total: u64 = 0;
        for (weights) |weight| total += (weight.max - weight.min + 1) * weight.weight;
        var at = seeded.random.uintLessThan(u64, total);
        for (weights) |weight| {
            const span = (weight.max - weight.min + 1) * weight.weight;
            if (at < span) return @intCast(weight.min + at / weight.weight);
            at -= span;
        }
        unreachable;
    }

    pub fn sliceWeightedBytes(self: Draws, buffer: []u8, weights: []const Weight) usize {
        const seeded = switch (self) {
            .smith => |smith| return smith.sliceWeightedBytes(buffer, weights),
            .seeded => |seeded| seeded,
        };
        if (seeded.document) |document| {
            seeded.document = null;
            const len = @min(document.len, buffer.len);
            @memcpy(buffer[0..len], document[0..len]);
            return len;
        }
        const len = seeded.random.uintAtMost(usize, buffer.len);
        for (buffer[0..len]) |*byte| byte.* = self.valueWeighted(weights);
        return len;
    }
};

pub fn underSmith(
    comptime Context: type,
    comptime testOne: fn (Context, Draws) anyerror!void,
) fn (Context, *std.testing.Smith) anyerror!void {
    return struct {
        fn run(context: Context, smith: *std.testing.Smith) anyerror!void {
            return testOne(context, .{ .smith = smith });
        }
    }.run;
}

pub fn fuzzSeeded(
    context: anytype,
    comptime testOne: fn (@TypeOf(context), Draws) anyerror!void,
    corpus: []const []const u8,
    count: usize,
) !void {
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    var bytes: [8192]u8 = undefined;
    for (0..count) |_| {
        var seeded: Draws.Seeded = .{ .random = random };
        if (corpus.len != 0) {
            const document = corpus[random.uintLessThan(usize, corpus.len)][4..];
            var len = document.len;
            @memcpy(bytes[0..len], document);
            if (len != 0) for (0..random.uintAtMost(usize, 8)) |_| {
                bytes[random.uintLessThan(usize, len)] = random.int(u8);
            };
            if (random.uintLessThan(u8, 8) == 0) len = random.uintAtMost(usize, len);
            seeded.document = bytes[0..len];
        }
        try testOne(context, .{ .seeded = &seeded });
    }
}

fn tagAfter(document: []const u8, from: usize) ?[2]usize {
    const start = std.mem.indexOfScalarPos(u8, document, from, '<') orelse return null;
    const end = std.mem.indexOfScalarPos(u8, document, start, '>') orelse return null;
    return .{ start, end + 1 };
}

fn elementAfter(document: []const u8, from: usize) ?[2]usize {
    var first = tagAfter(document, from) orelse return null;
    while (document[first[0] + 1] == '!') first = tagAfter(document, first[1]) orelse return null;
    if (document[first[0] + 1] == '/') return null;
    var at = first[0];
    var depth: usize = 0;
    while (tagAfter(document, at)) |tag| {
        at = tag[1];
        switch (document[tag[0] + 1]) {
            '/' => depth -|= 1,
            '!' => {},
            else => depth += @intFromBool(document[at - 2] != '/'),
        }
        if (depth == 0) return .{ first[0], at };
    }
    return null;
}

fn elementAnywhere(document: []const u8, draws: Draws) ?[2]usize {
    var found = elementAfter(document, 0) orelse return null;
    while (true) {
        var children: [16][2]usize = undefined;
        var count: usize = 0;
        var at = tagAfter(document, found[0]).?[1];
        while (count != children.len) : (count += 1) {
            children[count] = elementAfter(document[0..found[1]], at) orelse break;
            at = children[count][1];
        }
        if (count == 0) return found;
        found = children[draws.index(count)];
        if (draws.chance(1, 1)) return found;
    }
}

const STRAY_CONTENT = [_][]const u8{
    "<cvParam cvRef='MS' accession='MS:1000511' name='ms level' value='1'/>", "<userParam name='n'>text</userParam>",
    "<referenceableParamGroupRef ref='encoding'/>",                           "<other a='1'><scan/>text</other>",
    "text",                                                                   "<!-- comment -->",
};

pub fn restructured(allocator: std.mem.Allocator, draws: Draws, source: []const u8) ![]u8 {
    var document: std.ArrayList(u8) = .empty;
    errdefer document.deinit(allocator);
    try document.appendSlice(allocator, source);
    while (draws.more(3, 1)) {
        const start, const end = elementAnywhere(document.items, draws) orelse break;
        const element = try allocator.dupe(u8, document.items[start..end]);
        defer allocator.free(element);
        const name_end = std.mem.indexOfAny(u8, element, " \t\r\n/>").?;
        switch (draws.value(enum { drop, move, repeat, rename, surround })) {
            .drop => document.replaceRangeAssumeCapacity(start, element.len, ""),
            .move => {
                document.replaceRangeAssumeCapacity(start, element.len, "");
                const place = elementAnywhere(document.items, draws) orelse break;
                try document.insertSlice(allocator, place[draws.index(place.len)], element);
            },
            .repeat => try document.insertSlice(allocator, end, element),
            .rename => {
                const name = draws.value(mzml.model.Kind).xmlName();
                const closing = start + std.mem.lastIndexOfScalar(u8, element, '<').?;
                if (closing != start) try document.replaceRange(allocator, closing + 2, name_end - 1, name);
                try document.replaceRange(allocator, start + 1, name_end - 1, name);
            },
            .surround => try document.insertSlice(allocator, if (draws.chance(1, 1)) start else end, STRAY_CONTENT[draws.index(STRAY_CONTENT.len)]),
        }
    }
    return document.toOwnedSlice(allocator);
}

pub fn nest(nodes: []mzml.model.Node) mzml.model.Node {
    var index = nodes.len - 1;
    nodes[index] = .{ .kind = .scan };
    while (index != 0) : (index -= 1) nodes[index - 1] = .{ .kind = .scan, .children = nodes[index..][0..1] };
    return nodes[0];
}

pub fn expectItem(expected: mzml.model.Item, actual: mzml.model.Item) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .record => |record| try expectNode(record.node, actual.record.node),
        .xml => |bytes| try std.testing.expectEqualStrings(bytes, actual.xml),
        .list_start => |start| try std.testing.expectEqualDeep(start, actual.list_start),
        else => {},
    }
}

pub fn utf16(output: []u8, source: []const u8, endian: std.builtin.Endian) void {
    std.mem.writeInt(u16, output[0..2], 0xfeff, endian);
    for (source, 0..) |byte, i| std.mem.writeInt(u16, output[2 + 2 * i ..][0..2], byte, endian);
}

pub fn readAll(allocator: std.mem.Allocator, bytes: []const u8, options: mzml.StreamReader.Options) !void {
    var input = std.Io.Reader.fixed(bytes);
    var reader = try mzml.StreamReader.init(allocator, &input, options);
    defer reader.deinit();
    _ = try reader.readHeader();
    while (try reader.nextRecord()) |_| {}
}

pub fn expectNode(expected: mzml.model.Node, actual: mzml.model.Node) !void {
    try std.testing.expectEqual(expected.kind, actual.kind);
    try std.testing.expectEqualDeep(expected.attributes, actual.attributes);
    try std.testing.expectEqualDeep(expected.params, actual.params);
    try std.testing.expectEqualDeep(expected.text, actual.text);
    try std.testing.expectEqualDeep(expected.content, actual.content);
    try std.testing.expectEqual(expected.children.len, actual.children.len);
    for (expected.children, actual.children) |a, b| try expectNode(a, b);
}

pub fn expectSameDocument(expected: []const u8, actual: []const u8) !void {
    var expected_input = std.Io.Reader.fixed(expected);
    var a = try mzml.StreamReader.init(std.testing.allocator, &expected_input, .{});
    defer a.deinit();
    var actual_input = std.Io.Reader.fixed(actual);
    var b = try mzml.StreamReader.init(std.testing.allocator, &actual_input, .{});
    defer b.deinit();
    const header = try a.readHeader();
    const other = try b.readHeader();
    try std.testing.expectEqualStrings(header.namespace_uri, other.namespace_uri);
    try expectNode(header.document, other.document);
    try expectNode(header.run, other.run);
    while (try a.nextRecord()) |record| try expectNode(record.node, (try b.nextRecord()).?.node);
    try std.testing.expectEqual(null, try b.nextRecord());
}

pub fn startWriter(allocator: std.mem.Allocator, sink: *std.Io.Writer, indexed: bool) !mzml.Writer {
    return if (indexed) mzml.Writer.initIndexed(allocator, sink, .{}, .{}) else mzml.Writer.init(allocator, sink, .{});
}

pub fn rewriteDocument(allocator: std.mem.Allocator, source: []const u8, sink: *std.Io.Writer, indexed: bool) !void {
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    var writer = try startWriter(allocator, sink, indexed);
    defer writer.deinit();
    try writer.writeHeader(header.*);
    while (try reader.nextItem()) |item| try writer.writeItem(item);
    try writer.finish();
}

pub const FROZEN_PIPELINES = [_]mzml.arrays.Pipeline{ .none, .zlib, .linear, .pic, .slof, .linear_zlib, .pic_zlib, .slof_zlib };

pub fn constructFixture(allocator: std.mem.Allocator, sink: *std.Io.Writer, indexed: bool, pipelines: []const mzml.arrays.Pipeline) !void {
    var input = std.Io.Reader.fixed(DOCUMENT);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var metadata = mzml.Builder.init(allocator, .{});
    defer metadata.deinit();
    var encoder = mzml.arrays.Encoder.init(allocator, .fast);
    defer encoder.deinit();
    var source_header = (try reader.readHeader()).*;
    var metadata_nodes: [8]mzml.model.Node = undefined;
    @memcpy(metadata_nodes[0..source_header.document.children.len], source_header.document.children);
    const group: mzml.model.Node = .{
        .kind = .referenceable_param_group,
        .attributes = &.{.{ .name = "id", .value = "record-type" }},
        .params = &.{.{ .cv = .{ .cv_ref = "MS", .accession = mzml.model.Terms.MS_LEVEL, .name = "ms level", .value = "1" } }},
    };
    for (metadata_nodes[0..source_header.document.children.len]) |*node| {
        if (node.kind == .referenceable_param_group_list)
            node.* = try metadata.list(.referenceable_param_group_list, &.{ node.children[0], group });
    }
    source_header.document.children = metadata_nodes[0..source_header.document.children.len];
    const header = try metadata.header(source_header);
    var builder = mzml.Builder.init(allocator, .{});
    defer builder.deinit();
    var writer = try startWriter(allocator, sink, indexed);
    defer writer.deinit();
    try writer.writeHeader(header);
    inline for (.{ mzml.model.Kind.spectrum_list, mzml.model.Kind.chromatogram_list }) |list_kind| {
        const spectra = list_kind == .spectrum_list;
        try writer.beginList(list_kind, pipelines.len, "dp");
        for (pipelines, 0..) |pipeline, index| {
            builder.reset();
            encoder.reset();
            const options: mzml.arrays.EncodeOptions = .{ .pipeline = pipeline, .fixed_point = switch (pipeline.transform() orelse .pic) {
                .linear => 1000,
                .slof => 10000,
                .pic => null,
            } };
            var nodes: [2]mzml.Builder.Array = undefined;
            var payloads: [2]mzml.Writer.ArrayPayload = undefined;
            for ([_]struct { mzml.cv.Accession, []const u8 }{
                if (spectra) .{ mzml.model.Terms.MZ_ARRAY, "m/z array" } else .{ mzml.model.Terms.TIME_ARRAY, "time array" },
                .{ mzml.model.Terms.INTENSITY_ARRAY, "intensity array" },
            }, &nodes, &payloads) |role, *node, *payload| {
                const built = try builder.prepareArray(f64, &.{ 1, 2, 3 }, .{
                    .cv_ref = "MS",
                    .encoding = options,
                    .role = .{ .cv_ref = "MS", .accession = role[0], .name = role[1] },
                }, &encoder);
                node.* = built.array;
                payload.* = built.payload;
            }
            var buffer: [64]u8 = undefined;
            const id = try std.fmt.bufPrint(&buffer, "{s}={s}", .{ if (spectra) "scan" else "chromatogram", @tagName(pipeline) });
            const params: []const mzml.cv.Entry = if (spectra) &.{.{ .group_ref = .{ .ref = "record-type" } }} else &.{};
            const record = try builder.record(if (spectra) .spectrum else .chromatogram, id, index, 3, params, &.{}, &nodes);
            try writer.writeRecordWithArrays(record.node, &payloads);
        }
        try writer.endList();
    }
    try writer.finish();
}

pub fn expectWritten(expected: []const u8, actual: []const u8) !void {
    const allocator = std.testing.allocator;
    const expected_view = try encoderIndependent(allocator, expected);
    defer allocator.free(expected_view);
    const actual_view = try encoderIndependent(allocator, actual);
    defer allocator.free(actual_view);
    try std.testing.expectEqualStrings(expected_view, actual_view);
    if (std.mem.indexOf(u8, actual, "<fileChecksum>") == null) return;
    try expectCompleteIndexed(actual);
    try expectChecksum(actual);
    var embedded = try mzml.IndexedReader.build(allocator, .{ .bytes = actual }, .{});
    defer embedded.deinit();
    var rebuilt = try mzml.IndexedReader.build(allocator, .{ .bytes = actual }, .{ .policy = .rebuild });
    defer rebuilt.deinit();
    try std.testing.expectEqual(rebuilt.entryCount(), embedded.entryCount());
    for (0..rebuilt.entryCount()) |position| {
        const found = rebuilt.entryAt(position).?;
        const listed = embedded.entryAt(position).?;
        try std.testing.expectEqualStrings(found.id, listed.id);
        try std.testing.expectEqual(found.start, listed.start);
    }
}

pub fn kindCounts(index: *mzml.IndexedReader) [2]usize {
    var counts: [2]usize = .{ 0, 0 };
    for (0..index.entryCount()) |position| counts[if (index.entryAt(position).?.kind == .spectrum) 0 else 1] += 1;
    return counts;
}

fn past(document: []const u8, from: usize, text: []const u8) !usize {
    const start = std.mem.indexOfPos(u8, document, from, text) orelse return error.TestUnexpectedResult;
    return start + text.len;
}

pub fn checksumStart(bytes: []const u8) !usize {
    const start = try past(bytes, 0, "<fileChecksum>");
    if (bytes.len - start < 40 + "</fileChecksum>".len or
        !std.mem.startsWith(u8, bytes[start + 40 ..], "</fileChecksum>")) return error.TestUnexpectedResult;
    return start;
}

pub fn expectChecksum(document: []const u8) !void {
    const start = try checksumStart(document);
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(document[0..start], &digest, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), document[start..][0..40]);
}

pub fn expectEncodedLengths(document: []const u8) !void {
    var at: usize = 0;
    var arrays: usize = 0;
    while (std.mem.indexOfPos(u8, document, at, "<binaryDataArray ")) |tag| {
        const length = try past(document, tag, "encodedLength=\"");
        const length_end = std.mem.indexOfScalarPos(u8, document, length, '"') orelse return error.TestUnexpectedResult;
        const text = try past(document, tag, "<binary>");
        const text_end = std.mem.indexOfPos(u8, document, text, "</binary>") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(text_end - text, try std.fmt.parseInt(usize, document[length..length_end], 10));
        arrays += 1;
        at = text_end;
    }
    try std.testing.expect(arrays != 0);
}

pub fn expectCompleteIndexed(bytes: []const u8) !void {
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, bytes, "\n"), "</fileChecksum></indexedmzML>"));
}

pub fn writeSingleRecord(
    allocator: std.mem.Allocator,
    sink: *std.Io.Writer,
    header: mzml.model.Header,
    record: mzml.model.Node,
    indexed: bool,
    arrays: ?[]const mzml.Writer.ArrayPayload,
) !void {
    var writer = try startWriter(allocator, sink, indexed);
    defer writer.deinit();
    try writer.writeHeader(header);
    try writer.beginList(.spectrum_list, 1, "dp");
    if (arrays) |wire| try writer.writeRecordWithArrays(record, wire) else try writer.writeRecord(record);
    try writer.endList();
    try writer.finish();
}

const ZLIB_PIPELINES = [_][]const u8{ "MS:1000574", "MS:1002746", "MS:1002747", "MS:1002748" };

fn encoderIndependent(allocator: std.mem.Allocator, document: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, document, at, '<')) |tag| {
        const rest = document[tag..];
        if (std.mem.startsWith(u8, rest, "<binaryDataArray ")) {
            const text = try past(document, tag, "<binary>");
            const text_end = std.mem.indexOfPos(u8, document, text, "</binary>") orelse return error.TestUnexpectedResult;
            const declaration = document[tag..text];
            for (ZLIB_PIPELINES) |accession| {
                if (std.mem.indexOf(u8, declaration, accession) != null) break;
            } else {
                try out.appendSlice(allocator, document[at..text_end]);
                at = text_end;
                continue;
            }
            const length = try past(declaration, 0, "encodedLength=\"");
            const length_end = std.mem.indexOfScalarPos(u8, declaration, length, '"') orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(text_end - text, try std.fmt.parseInt(usize, declaration[length..length_end], 10));
            try out.appendSlice(allocator, document[at .. tag + length]);
            try out.append(allocator, '#');
            try out.appendSlice(allocator, document[tag + length_end .. text]);
            var wire: [512]u8 = undefined;
            const compressed = try mzml.base64.decode(&wire, document[text..text_end]);
            var reference: [512]u8 = undefined;
            var input = std.Io.Reader.fixed(compressed);
            var plain = std.Io.Writer.fixed(&reference);
            var inflater: std.compress.flate.Decompress = .init(&input, .zlib, &.{});
            _ = try inflater.reader.streamRemaining(&plain);
            var decoded: [512]u8 = undefined;
            try std.testing.expectEqualSlices(u8, plain.buffered(), try mzml.zlib.decompress(&decoded, compressed));
            for (plain.buffered()) |byte| try out.print(allocator, "{x:0>2}", .{byte});
            at = text_end;
        } else if (try sizeDependentValue(rest)) |prefix| {
            try out.appendSlice(allocator, document[at .. tag + prefix]);
            try out.append(allocator, '#');
            at = std.mem.indexOfScalarPos(u8, document, tag + prefix, '<') orelse return error.TestUnexpectedResult;
        } else {
            try out.appendSlice(allocator, document[at .. tag + 1]);
            at = tag + 1;
        }
    }
    try out.appendSlice(allocator, document[at..]);
    return out.toOwnedSlice(allocator);
}

fn sizeDependentValue(tag: []const u8) !?usize {
    inline for (.{ "<indexListOffset>", "<fileChecksum>" }) |open| {
        if (std.mem.startsWith(u8, tag, open)) return open.len;
    }
    if (std.mem.startsWith(u8, tag, "<offset ")) return try past(tag, 0, ">");
    return null;
}

pub fn expectDecodedNode(expected: mzml.model.Node, actual: mzml.model.Node, texts: enum { dropped, selected, kept }) !void {
    try std.testing.expectEqual(expected.kind, actual.kind);
    try std.testing.expectEqualDeep(expected.attributes, actual.attributes);
    try std.testing.expectEqualDeep(expected.params, actual.params);
    try std.testing.expectEqualDeep(expected.content, actual.content);
    try std.testing.expectEqual(expected.start_offset, actual.start_offset);
    try std.testing.expectEqual(expected.content_offset, actual.content_offset);
    try std.testing.expectEqual(expected.end_offset, actual.end_offset);
    const dropped = expected.kind == .binary and (texts == .dropped or texts == .selected and actual.text == null);
    try std.testing.expectEqualDeep(if (dropped) null else expected.text, actual.text);
    try std.testing.expectEqual(expected.children.len, actual.children.len);
    for (expected.children, actual.children) |left, right| try expectDecodedNode(left, right, texts);
}

pub fn expectSameValues(expected: mzml.DecodedArrays.Values, actual: mzml.DecodedArrays.Values) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        inline else => |values, tag| {
            const other = @field(actual, @tagName(tag));
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(values), std.mem.sliceAsBytes(other));
        },
    }
}

pub fn expectDecodedRecord(
    record: mzml.model.Record,
    groups: []const mzml.cv.Group,
    actual: mzml.model.Record,
    output: *const mzml.DecodedArrays,
) !void {
    try expectDecodedNode(record.node, actual.node, .dropped);
    try std.testing.expectEqualStrings(record.id, actual.id);
    try std.testing.expectEqual(record.index, actual.index);
    try std.testing.expectEqual(record.default_array_length, actual.default_array_length);
    try std.testing.expectEqual(record.binaryArrays().len, output.len());
    var arrays = record.arrays(groups);
    var position: usize = 0;
    while (try arrays.next()) |array| : (position += 1) try expectDecodedArray(array, position, output.get(position).?);
}

pub fn expectDecodedArray(array: mzml.model.BinaryArray, position: usize, decoded: mzml.DecodedArrays.Array) !void {
    try std.testing.expectEqual(position, decoded.source_position);
    try std.testing.expectEqualDeep(array.encoding, decoded.encoding);
    switch (decoded.values) {
        inline else => |values| {
            const T = @typeInfo(@TypeOf(values)).pointer.child;
            const expected = try std.testing.allocator.alloc(T, array.length);
            defer std.testing.allocator.free(expected);
            const wire_buffer = try std.testing.allocator.alloc(u8, array.node.child(.binary).?.text.?.len);
            defer std.testing.allocator.free(wire_buffer);
            const bound = try mzml.arrays.wireBound(T, array.length, array.encoding.pipeline);
            const transformed = try std.testing.allocator.alloc(u8, bound);
            defer std.testing.allocator.free(transformed);
            _ = try array.decode(T, expected, .{ .wire = wire_buffer, .transformed = transformed });
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(values));
        },
    }
}

pub fn refusedBuild(expected: anyerror, source: mzml.IndexedReader.Source, options: mzml.IndexedReader.Options) !mzml.Diagnostic {
    var report: ?mzml.Diagnostic = null;
    const result = mzml.IndexedReader.buildWithDiagnostic(std.testing.allocator, source, options, &report);
    try std.testing.expectError(expected, result);
    return report.?;
}

pub fn expectBuildLimit(source: mzml.IndexedReader.Source, options: mzml.IndexedReader.Options, name: mzml.Diagnostic.Limit) !void {
    const report = try refusedBuild(error.LimitExceeded, source, options);
    try std.testing.expectEqual(name, report.detail.limit.name);
}

pub fn crowdedIds() [2100]u32 {
    var ids: [2100]u32 = undefined;
    var number: u32 = 0;
    for (&ids) |*id| {
        while (true) : (number += 1) {
            var buffer: [16]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "scan={d}", .{number}) catch unreachable;
            if (std.hash.Wyhash.hash(0, text) << 32 >> 56 == 0) break;
        }
        id.* = number;
        number += 1;
    }
    return ids;
}

pub const IndentedDocument = struct { bytes: []u8, spectrum_start: usize, chromatogram_start: usize, index_start: usize };

pub fn indentedDocument(allocator: std.mem.Allocator, endian: ?std.builtin.Endian, padded: bool, spectra: usize) !IndentedDocument {
    const spaces: [65537]u8 = @splat(' ');
    const padding: usize = if (padded) spaces.len else 0;
    const width: usize = if (endian != null) 2 else 1;
    const bom: usize = if (endian != null) 2 else 0;
    var source: std.Io.Writer.Allocating = .init(allocator);
    defer source.deinit();
    try source.writer.writeAll("<p:indexedmzML xmlns:p='http://psi.hupo.org/ms/mzml'>" ++ HEADER);
    try source.writer.print("<spectrumList count='{d}' defaultDataProcessingRef='dp'>", .{spectra});
    const spectrum_start = bom + width * source.written().len;
    if (spectra != 0) try source.writer.writeAll("\r\n \t<spectrum id='a&amp;b' index='0' defaultArrayLength='0'/>");
    try source.writer.writeAll(spaces[0..padding]);
    try source.writer.writeAll("</spectrumList><chromatogramList xmlns:q='http://psi.hupo.org/ms/mzml' count='1' defaultDataProcessingRef='dp'>");
    const chromatogram_start = bom + width * source.written().len;
    try source.writer.writeAll(spaces[0..padding]);
    try source.writer.writeAll("\r\n \t<q:chromatogram id='tic' index='0' defaultArrayLength='1'>" ++ ARRAYS ++ "</q:chromatogram></chromatogramList></run></mzML>");
    const index_start = bom + width * source.written().len;
    try source.writer.writeAll(spaces[0..padding]);
    try source.writer.print("\r\n \t<p:indexList count='2'><p:index name='chromatogram'><p:offset idRef='tic'>{d}</p:offset></p:index><p:index name='spectrum'>", .{chromatogram_start});
    try source.writer.writeAll(spaces[0..padding]);
    if (spectra != 0) try source.writer.print("<p:offset idRef='a&amp;b'>{d}</p:offset>", .{spectrum_start});
    try source.writer.print("</p:index></p:indexList><p:indexListOffset>{d}</p:indexListOffset><p:fileChecksum>0000000000000000000000000000000000000000</p:fileChecksum></p:indexedmzML><!-- <indexListOffset>fake -->", .{index_start});
    const bytes = try allocator.alloc(u8, bom + width * source.written().len);
    errdefer allocator.free(bytes);
    if (endian) |order| utf16(bytes, source.written(), order) else @memcpy(bytes, source.written());
    const checksum_start = bom + width * try past(source.written(), 0, "<p:fileChecksum>");
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes[0..checksum_start], &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (endian) |order| {
        for (hex, 0..) |byte, i| std.mem.writeInt(u16, bytes[checksum_start + 2 * i ..][0..2], byte, order);
    } else @memcpy(bytes[checksum_start..][0..hex.len], &hex);
    return .{ .bytes = bytes, .spectrum_start = spectrum_start, .chromatogram_start = chromatogram_start, .index_start = index_start };
}
