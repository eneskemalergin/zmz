# Binary arrays

One real MS1 spectrum holds 19,914 m/z values. In its mzML file they are 212,416 characters of text, and in another encoding of the same standard they would be 15,628, nearly as exact. What lies between is a short pipeline that every array goes through, and that zmz undoes while it reads and applies while it writes.

## The pipeline

```mermaid
flowchart LR
    v["the values<br/>f32, f64, i32, i64"] == as they are ==> c["zlib or Zstandard"]
    v -- "MS-Numpress:<br/>fewer digits" --> c
    v -- "byte shuffle:<br/>reordered bytes" --> z[Zstandard]
    c ==> b[Base64] ==> t([text in the<br/>binary element])
    z --> b
    v -. no compression .-> b
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> From numbers to text; reading goes the other way. The thick line is the most common route. MS-Numpress may also go straight to Base64, without a compressor.</sub></p>

Two parameters on the array name the route, one for the type and one for everything else. They are `encoding.primitive` and `encoding.pipeline` of a decoded array:

| Accession    | Name           | zmz        | Zig type |
| ------------ | -------------- | ---------- | -------- |
| `MS:1000521` | 32-bit float   | `.float32` | `f32`    |
| `MS:1000523` | 64-bit float   | `.float64` | `f64`    |
| `MS:1000519` | 32-bit integer | `.int32`   | `i32`    |
| `MS:1000522` | 64-bit integer | `.int64`   | `i64`    |

| Accession    | Pipeline        | Transform       | Compression | Exact         |
| ------------ | --------------- | --------------- | ----------- | ------------- |
| `MS:1000576` | `.none`         |                 |             | yes           |
| `MS:1000574` | `.zlib`         |                 | zlib        | yes           |
| `MS:1003780` | `.zstd`         |                 | Zstandard   | yes           |
| `MS:1003781` | `.shuffle_zstd` | byte shuffle    | Zstandard   | yes           |
| `MS:1002312` | `.linear`       | Numpress Linear |             | no            |
| `MS:1002313` | `.pic`          | Numpress PIC    |             | integers only |
| `MS:1002314` | `.slof`         | Numpress SLOF   |             | no            |
| `MS:1002746` | `.linear_zlib`  | Numpress Linear | zlib        | no            |
| `MS:1002747` | `.pic_zlib`     | Numpress PIC    | zlib        | integers only |
| `MS:1002748` | `.slof_zlib`    | Numpress SLOF   | zlib        | no            |
| `MS:1003783` | `.linear_zstd`  | Numpress Linear | Zstandard   | no            |
| `MS:1003784` | `.pic_zstd`     | Numpress PIC    | Zstandard   | integers only |
| `MS:1003785` | `.slof_zstd`    | Numpress SLOF   | Zstandard   | no            |

- Primitive bytes are little-endian, and every bit of a float is kept: even a `NaN`'s payload survives a round trip.
- Every Numpress array decodes to `f64`, whatever it declares, and also when it declares no type. With `DecodedArrays.Options.numpress_precision = .declared`, an array declared 32-bit float comes back as `f32`.
- An array of zero values may have no text at all, whatever its pipeline. ProteoWizard writes empty spectra that way.
- [MS-Numpress](MS-Numpress) has a page of its own: what the three transforms do, and how to choose the error.

> [!WARNING]
> The vocabulary has encodings that zmz does not decode: 16-bit floats, null-terminated text, dictionary-encoded Zstandard (`MS:1003782`), truncation, and coordinate grids. They fail with `UnsupportedEncoding` instead of coming back as something they are not. Reading the array's metadata, skipping it with a [selector](Reading#decode-only-what-you-need), and copying its text unchanged still work. An array of an [imzML](imzML) document is refused here too, since its numbers lie in another file.

## What each encoding costs

This program takes one spectrum and stores its arrays in all thirteen ways:

<!-- file: encodings.zig -->
```zig
const std = @import("std");
const zmz = @import("zmz");
const arrays = zmz.arrays;
const numpress = zmz.numpress;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);

    const source: zmz.mzml.IndexedReader.Source = .{ .file = .{ .handle = file, .io = init.io } };
    var index = try zmz.mzml.IndexedReader.build(init.gpa, source, .{});
    defer index.deinit();
    var decoded = zmz.mzml.DecodedArrays.init(init.gpa, .{});
    defer decoded.deinit();
    var record = try index.atDecoded(init.gpa, .spectrum, 0, &decoded) orelse return;
    defer record.deinit();

    for (0..decoded.len()) |i| {
        const array = decoded.get(i).?;
        switch (array.values) {
            inline .float32, .float64 => |values| {
                std.debug.print("{t}, {d} values, {t}\n", .{
                    array.role.?, values.len, array.encoding.primitive,
                });
                for (std.enums.values(arrays.Pipeline)) |pipeline|
                    try measure(init.gpa, values, pipeline);
            },
            else => {},
        }
    }
}

fn measure(allocator: std.mem.Allocator, values: anytype, pipeline: arrays.Pipeline) !void {
    const T = @typeInfo(@TypeOf(values)).pointer.child;
    var encoder = arrays.Encoder.init(allocator, .even);
    defer encoder.deinit();
    const fixed_point: ?f64 = switch (pipeline.transform() orelse .pic) {
        .linear => try numpress.optimalLinearFixedPoint(values),
        .slof => try numpress.optimalSlofFixedPoint(values),
        .pic => null, // PIC rounds to whole numbers, and the other pipelines round nothing
    };
    const options: arrays.EncodeOptions = .{ .pipeline = pipeline, .fixed_point = fixed_point };
    const wire = try encoder.encode(T, values, options);
    std.debug.print("  {t:<13}{d:>8}  ", .{ pipeline, try zmz.base64.encodedSize(wire.len) });
    if (!pipeline.isNumpress()) return std.debug.print("exact\n", .{});

    const back = try allocator.alloc(f64, values.len);
    defer allocator.free(back);
    const scratch = try allocator.alloc(u8, try arrays.wireBound(T, values.len, pipeline));
    defer allocator.free(scratch);
    try arrays.decodeWire(f64, back, wire, pipeline, scratch);
    var worst: f64 = 0;
    for (values, back) |before, after| {
        if (before > 0) worst = @max(worst, @abs(after - before) / before);
    }
    std.debug.print("off by {e:.1} at most\n", .{worst});
}
```

On the first spectrum of ProteoWizard's [`small.pwiz.1.1.mzML`](https://raw.githubusercontent.com/ProteoWizard/pwiz/master/example_data/small.pwiz.1.1.mzML), a profile spectrum from an LTQ FT, it prints the characters of Base64 text and the largest relative error of any value:

```console
$ encodings small.pwiz.1.1.mzML
mz, 19914 values, float64
  none           212416  exact
  zlib           194976  exact
  linear          28576  off by 2.2e-10 at most
  pic             52264  off by 2.2e-3 at most
  slof            53116  off by 5.8e-5 at most
  linear_zlib     15628  off by 2.2e-10 at most
  pic_zlib         1848  off by 2.2e-3 at most
  slof_zlib        5016  off by 5.8e-5 at most
  zstd           197964  exact
  shuffle_zstd   156860  exact
  linear_zstd     16456  off by 2.2e-10 at most
  pic_zstd         1624  off by 2.2e-3 at most
  slof_zstd        4240  off by 5.8e-5 at most
intensity, 19914 values, float32
  none           106208  exact
  zlib            54908  exact
  linear          65548  off by 1.2e-4 at most
  pic             36664  off by 1.0e0 at most
  slof            53116  off by 3.4e-4 at most
  linear_zlib     63396  off by 1.2e-4 at most
  pic_zlib        31104  off by 1.0e0 at most
  slof_zlib       30232  off by 3.4e-4 at most
  zstd            54992  exact
  shuffle_zstd    58180  exact
  linear_zstd     63460  off by 1.2e-4 at most
  pic_zstd        32152  off by 1.0e0 at most
  slof_zstd       30680  off by 3.4e-4 at most
```

Three things to read from it:

- **The m/z values of a profile spectrum are nearly a straight line,** and only Linear makes use of that. zlib removes 8%, Linear with zlib 93%.
- **The compressor behind a transform matters.** SLOF alone takes two bytes for every value. With zlib behind it, the stretches of the spectrum without signal nearly vanish.
- **An error is only small or large for a purpose.** SLOF is off by 0.034% at most on the intensities, and by only 0.0058% on the m/z values. But that moves a peak at m/z 800 by 0.05, a tenth of the distance between the isotopes of an ion of charge 2, while Linear moves it by less than a millionth.

## The byte shuffle

Zstandard looks for repeated runs of bytes, and an array of floats has few: neighbouring values differ in their low bytes, which sit between their similar high ones. The shuffle moves the similar bytes together first.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/byte-shuffle-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/byte-shuffle-light.png">
    <img alt="Five m/z values as 32-bit floats, four bytes each. After the shuffle, all first bytes come first, then all second bytes, and so on; the fourth bytes are all 44." src="assets/byte-shuffle-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 2.</b> Five real m/z values, in little-endian bytes. Nothing is lost or approximated: the shuffle only changes the order, and the amber run is what the compressor can now see.</sub></p>

There are as many groups as the declared type has bytes, four for 32-bit values and eight for 64-bit ones. What it saves depends on the array: above, 20% against zlib on the m/z values, while the intensities came out 6% larger. Over seven whole files rewritten at the `.fast` preset, `.shuffle_zstd` was 2% to 23% smaller than `.zlib`, encoded 10% to 21% faster, and decoded 4% to 31% faster. Zstandard without the shuffle was from 0.1% larger to 16% smaller than zlib.

## Zstandard

- **Reading** accepts what other writers produce: one or more frames, skippable frames, frames with or without a checksum or a content size. Whatever is present is checked. A frame that needs a dictionary is `UnsupportedDictionary`, bytes after the last frame are `TrailingInput`, and a cut frame is `TruncatedInput`, as for zlib.
- **Memory.** A zlib array decodes while its text arrives. A Zstandard array keeps its compressed bytes until its text ends, and then decodes into the values. `DecodedArrays.Options.array_bytes` bounds those bytes too.
- **Writing** gives one frame with a checksum. The compressor takes about 4.8 MiB and is allocated for the first Zstandard array, so a program that never writes one never pays for it.

## The codecs on their own

The readers and the writer call these for you. They are public for everything else, as the program above shows:

- **Whole pipelines:** `arrays.encode` and `arrays.decode` include Base64. `arrays.encodeWire` and `arrays.decodeWire` stop before it, at the **wire bytes**. `arrays.Encoder` does the same with buffers of its own, and is what most programs want.
- **One step:** `numpress`, `zlib`, `zstd`, `base64`, and `sha1`.
- **Buffers:** besides `Encoder` and the compressors, nothing allocates. You pass output and scratch, they must not overlap (`OverlappingBuffers`), and one that is too small is `OutputTooSmall`.
- **Presets:** `.fast`, `.even`, and `.dense`, from fastest to smallest, for zlib and Zstandard alike. On some arrays they make no difference. Compressed bytes may differ between versions; they always decode to the same values.

Every signature is in [API: arrays and codecs](API-arrays-and-codecs). Which of this runs on AVX2, and how to turn that off, is under [Performance](Performance#cpu-specific-code).
