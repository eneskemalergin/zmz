# Getting started

Your first program reads the mzML standard's own sample file: six records in 25 kB, small enough that every line the program prints can be checked against the file by eye. You need [Zig 0.16.0](https://ziglang.org/download/) and nothing else, no C library and no system packages.

## 1. Make a project

```sh
mkdir spectra && cd spectra
zig init --minimal
zig fetch --save git+https://github.com/eneskemalergin/zmz#v0.4.0
```

`zig fetch` downloads zmz 0.4.0, and writes its address and content hash into `build.zig.zon`. zlib and Zstandard come with it, from [zipir](https://github.com/eneskemalergin/zipir), a Zig package pinned the same way.

> [!TIP]
> Always fetch a release tag, as above. Without one, `zig fetch` takes whatever the default branch holds that day. To upgrade, run the same command with the newer tag.

Replace `build.zig` with this, which hands the module `zmz` to your program:

<!-- zig: skip the project's build script -->
```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zmz = b.dependency("zmz", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "spectra",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zmz", .module = zmz.module("zmz") }},
        }),
    });
    b.installArtifact(exe);
}
```

## 2. Write the program

Put this in `src/main.zig`. It reads a file forward, one record at a time, and prints what each one holds:

<!-- file: spectra.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{s}: {f}\n", .{ args[1], report });
    const header = try reader.readHeader();
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();

    while (try reader.nextDecodedRecord(&arrays)) |record| {
        const count = if (arrays.get(0)) |first| switch (first.values) {
            inline else => |values| values.len,
        } else 0;
        if (record.node.kind == .spectrum) {
            const level = try record.msLevel(header.groups);
            std.debug.print("{s}: MS{?d}, {d} peaks\n", .{ record.id, level, count });
        } else {
            std.debug.print("{s}: chromatogram, {d} points\n", .{ record.id, count });
        }
    }
}
```

## 3. Run it

Build it, and fetch the sample file from the standard's repository:

```sh
zig build -Doptimize=ReleaseFast
export PATH="$PWD/zig-out/bin:$PATH"
curl -LO https://raw.githubusercontent.com/HUPO-PSI/mzML/master/examples/tiny.pwiz.1.1.mzML
```

```console
$ spectra tiny.pwiz.1.1.mzML
scan=19: MS1, 15 peaks
scan=20: MS2, 10 peaks
scan=21: MS1, 0 peaks
sample=1 period=1 cycle=22 experiment=1: MS1, 15 peaks
tic: chromatogram, 15 points
sic: chromatogram, 10 points
```

Four spectra and two chromatograms, one of the spectra empty. Most pages of this wiki use the same file, and the others name theirs, so you can reproduce each output they show. Every program is built like this one and run by its name.

## What the program does

1. `StreamReader.init` takes an allocator and a `std.Io.Reader`. It reads nothing yet, and the 64 KiB buffer stays yours.
2. `readHeader` reads everything before the first spectrum: vocabulary declarations, instruments, software, and `header.groups`, the shared parameters that records refer to. That is why `msLevel` takes them.
3. `nextDecodedRecord` reads one spectrum or chromatogram, decodes its arrays into `arrays`, and returns null at the end of the file. Memory holds one record, however long the file is.
4. The numbers arrive as the file stores them, in `f32`, `f64`, `i32`, or `i64`, so the `switch` handles all four at once with `inline else`. ([MS-Numpress](MS-Numpress) arrays always come as `f64`, unless you ask otherwise.)

> [!IMPORTANT]
> `record` and the numbers in `arrays` are valid until the next call of `nextDecodedRecord`. To keep something longer, copy it. [Ownership and lifetimes](Ownership-and-lifetimes) is the one page to read before a larger program.

## When a file is broken

Cut the sample in the middle of its second spectrum, and the program stops there:

```console
$ head -c 12000 tiny.pwiz.1.1.mzML > cut.mzML
$ spectra cut.mzML
scan=19: MS1, 15 peaks
cut.mzML: [ZMZ0011] read_record: XML cannot be processed (InvalidXml); stage=xml; input_event=12000; element=scan; spectrum_ordinal=1; xml_rule=unexpected_end
error: InvalidXml
$ echo $?
1
```

The first spectrum was whole, so it was returned. The second was not, and its half is an error, never a short spectrum. The `errdefer` line printed the reader's report of its first failure: the element it was in, the record counted from zero, and the byte. [Errors and diagnostics](Errors-and-diagnostics) reads such a line field by field.

> [!NOTE]
> zmz never guesses. A missing MS level is `null`, not 1; a missing unit stays missing; a malformed number is an error, not zero. Expect optionals and error unions, and handle them.

## Where to go next

- [mzML in brief](mzML-in-brief): what a spectrum, a precursor, and a parameter are, on this same file.
- [Cheat sheet](Cheat-sheet): the library on one page, to keep open while you write.
- [Recipes](Recipes): whole programs for common jobs, such as an ion chromatogram, MGF export, or keeping only the MS2 spectra.
- [Indexed access](Indexed-access): one spectrum by its ID, without reading the rest.
- [Writing](Writing): a file made from your own numbers.
