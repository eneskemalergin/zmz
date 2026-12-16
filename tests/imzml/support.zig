//! Builds small imzML pairs in memory for the imzML suites: the document as text, and the binary
//! file as bytes, each array placed where its terms say.

const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;

pub const FLOAT32 = "MS:1000521";
pub const FLOAT64 = "MS:1000523";
pub const INT32 = "MS:1000519";
pub const INT64 = "MS:1000522";
pub const INT8 = "IMS:1100000";
pub const INT16 = "IMS:1100001";
pub const NO_COMPRESSION = "MS:1000576";
pub const ZLIB = "MS:1000574";
pub const MZ = "MS:1000514";
pub const INTENSITY = "MS:1000515";

/// The UUID the definition gives as its example, and the bytes it says a binary file starts with.
pub const UUID_TEXT = "5233f9e6-09b9-4a00-ab01-af5df4be3815";
pub const UUID: imzml.Uuid = .{ .bytes = .{ 0x52, 0x33, 0xf9, 0xe6, 0x09, 0xb9, 0x4a, 0x00, 0xab, 0x01, 0xaf, 0x5d, 0xf4, 0xbe, 0x38, 0x15 } };

/// One array of a record: the bytes that go into the binary file and the terms that describe
/// them. A null field leaves its term out; `offset` overrides where the terms say it lies, and
/// `stored = false` keeps the bytes out of the file.
pub const Array = struct {
    bytes: []const u8 = &.{},
    count: ?u64 = null,
    type_term: ?[]const u8 = FLOAT32,
    compression: ?[]const u8 = NO_COMPRESSION,
    role: ?[]const u8 = null,
    encoded_length: ?u64 = null,
    offset: ?u64 = null,
    stored: bool = true,
    /// Base64 text for the `binary` element; with `external = false` the array has no offset.
    text: []const u8 = "",
    external: bool = true,
    /// For an array kept in the document: its `arrayLength`.
    array_length: ?usize = null,

    pub fn of(comptime T: type, values: []const T, role: ?[]const u8) Array {
        return .{
            .bytes = std.mem.sliceAsBytes(values),
            .count = values.len,
            .type_term = switch (T) {
                f32 => FLOAT32,
                f64 => FLOAT64,
                i32 => INT32,
                i64 => INT64,
                i8 => INT8,
                i16 => INT16,
                else => @compileError("no array type term"),
            },
            .role = role,
        };
    }
};

pub const Position = struct { x: ?u32 = null, y: ?u32 = null, z: ?u32 = null };

pub const Pair = struct {
    allocator: std.mem.Allocator,
    header: std.Io.Writer.Allocating,
    body: std.Io.Writer.Allocating,
    document: std.ArrayList(u8) = .empty,
    ibd: std.ArrayList(u8) = .empty,
    spectra: usize = 0,
    chromatograms: usize = 0,
    in_chromatograms: bool = false,

    pub const Options = struct {
        /// The text of the UUID term; null leaves the term out.
        uuid_text: ?[]const u8 = UUID_TEXT,
        /// The first 16 bytes of the binary file.
        uuid_bytes: [16]u8 = UUID.bytes,
        mode: ?[]const u8 = "IMS:1000031",
        /// Extra `cvParam` elements for `fileContent`, as XML.
        file_content: []const u8 = "",
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) !Pair {
        var self: Pair = .{ .allocator = allocator, .header = .init(allocator), .body = .init(allocator) };
        errdefer self.deinit();
        try self.ibd.appendSlice(allocator, &options.uuid_bytes);
        const out = &self.header.writer;
        try out.writeAll("<?xml version='1.0' encoding='UTF-8'?><mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1'>" ++
            "<cvList count='3'><cv id='MS'/><cv id='UO'/><cv id='IMS'/></cvList><fileDescription><fileContent>");
        if (options.uuid_text) |text| try out.print("<cvParam cvRef='IMS' accession='IMS:1000080' name='universally unique identifier' value='{s}'/>", .{text});
        if (options.mode) |mode| try out.print("<cvParam cvRef='IMS' accession='{s}' name='mode'/>", .{mode});
        try out.writeAll(options.file_content);
        try out.writeAll("</fileContent></fileDescription><run id='r'>");
        return self;
    }

    pub fn deinit(self: *Pair) void {
        self.header.deinit();
        self.body.deinit();
        self.document.deinit(self.allocator);
        self.ibd.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn spectrum(self: *Pair, position: Position, arrays: []const Array) !void {
        std.debug.assert(!self.in_chromatograms);
        const out = &self.body.writer;
        try out.print("<spectrum id='Scan={d}' index='{d}' defaultArrayLength='0'><scanList count='1'><scan>", .{ self.spectra + 1, self.spectra });
        inline for (.{ "x", "y", "z" }, .{ "IMS:1000050", "IMS:1000051", "IMS:1000052" }) |axis, accession| {
            if (@field(position, axis)) |value| try out.print("<cvParam cvRef='IMS' accession='{s}' name='position {s}' value='{d}'/>", .{ accession, axis, value });
        }
        try out.writeAll("</scan></scanList>");
        try self.arrayList(arrays);
        try out.writeAll("</spectrum>");
        self.spectra += 1;
    }

    pub fn chromatogram(self: *Pair, arrays: []const Array) !void {
        self.in_chromatograms = true;
        const out = &self.body.writer;
        try out.print("<chromatogram id='tic{d}' index='{d}' defaultArrayLength='0'>", .{ self.chromatograms, self.chromatograms });
        try self.arrayList(arrays);
        try out.writeAll("</chromatogram>");
        self.chromatograms += 1;
    }

    /// Closes the document; `self.document.items` and `self.ibd.items` are then the pair.
    pub fn finish(self: *Pair) !void {
        const body = self.body.written();
        // Spectra come first in the body, then chromatograms.
        const split = std.mem.indexOf(u8, body, "<chromatogram ") orelse body.len;
        try self.document.appendSlice(self.allocator, self.header.written());
        var count: [64]u8 = undefined;
        if (self.spectra != 0) {
            try self.document.appendSlice(self.allocator, try std.fmt.bufPrint(&count, "<spectrumList count='{d}' defaultDataProcessingRef='dp'>", .{self.spectra}));
            try self.document.appendSlice(self.allocator, body[0..split]);
            try self.document.appendSlice(self.allocator, "</spectrumList>");
        }
        if (self.chromatograms != 0) {
            try self.document.appendSlice(self.allocator, try std.fmt.bufPrint(&count, "<chromatogramList count='{d}' defaultDataProcessingRef='dp'>", .{self.chromatograms}));
            try self.document.appendSlice(self.allocator, body[split..]);
            try self.document.appendSlice(self.allocator, "</chromatogramList>");
        }
        try self.document.appendSlice(self.allocator, "</run></mzML>");
    }

    fn arrayList(self: *Pair, arrays: []const Array) !void {
        const out = &self.body.writer;
        if (arrays.len == 0) return;
        try out.print("<binaryDataArrayList count='{d}'>", .{arrays.len});
        for (arrays) |array| {
            if (array.external) try out.writeAll("<binaryDataArray encodedLength='0'>") else {
                try out.print("<binaryDataArray encodedLength='{d}'", .{array.text.len});
                if (array.array_length) |length| try out.print(" arrayLength='{d}'", .{length});
                try out.writeAll(">");
            }
            inline for (.{ "type_term", "compression", "role" }) |field| {
                if (@field(array, field)) |accession| try out.print("<cvParam cvRef='MS' accession='{s}' name='{s}'/>", .{ accession, field });
            }
            if (array.external) {
                try out.print("<cvParam cvRef='IMS' accession='IMS:1000102' name='external offset' value='{d}'/>", .{array.offset orelse self.ibd.items.len});
                if (array.count) |value| try out.print("<cvParam cvRef='IMS' accession='IMS:1000103' name='external array length' value='{d}'/>", .{value});
                if (array.encoded_length) |value| try out.print("<cvParam cvRef='IMS' accession='IMS:1000104' name='external encoded length' value='{d}'/>", .{value});
                if (array.stored) try self.ibd.appendSlice(self.allocator, array.bytes);
            }
            try out.print("<binary>{s}</binary></binaryDataArray>", .{array.text});
        }
        try out.writeAll("</binaryDataArrayList>");
    }
};

/// A reader over a finished pair held in memory.
pub const Opened = struct {
    input: std.Io.Reader,
    reader: imzml.Reader,

    pub fn init(self: *Opened, allocator: std.mem.Allocator, pair: *const Pair, options: imzml.Reader.Options) !void {
        self.input = std.Io.Reader.fixed(pair.document.items);
        self.reader = try imzml.Reader.init(allocator, &self.input, .{ .bytes = pair.ibd.items }, options);
    }
};

/// An `std.Io` that counts the stats and positional reads of the files read through it, and
/// makes one chosen stat report a larger file, as if the file had changed just then.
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

    /// Starts counting again; the stat numbered `fail_at`, from 1, reports the change.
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
