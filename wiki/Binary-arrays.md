# Binary arrays

The numbers in an mzML file, the m/z and intensity values that are the whole point of the file, are stored as Base64 text inside `<binary>` elements, after up to two transformations that make them smaller: one that rearranges or approximates the values, and one general-purpose compressor. zmz undoes them while it reads, applies them while it writes, and lets you call each codec directly.

## The pipeline

Every array goes through the same steps, some of them optional:

```mermaid
flowchart LR
    values["typed values<br/>f32, f64, i32, i64"] --> np["MS-Numpress"]
    values --> sh["byte shuffle"]
    values -.->|no transform| z
    np --> z["zlib or Zstandard"]
    sh --> zs["Zstandard"]
    np -.->|no compression| b64
    values -.->|neither| b64
    z --> b64[Base64]
    zs --> b64
    b64 --> text["text of the binary element"]
```

Decoding runs it backwards. Two `cvParam`s on the array say which steps were used: one data type and one compression term.

Data types:

| Accession | Name | zmz type |
|---|---|---|
| `MS:1000521` | 32-bit float | `f32` |
| `MS:1000523` | 64-bit float | `f64` |
| `MS:1000519` | 32-bit integer | `i32` |
| `MS:1000522` | 64-bit integer | `i64` |

Compression:

| Accession | Pipeline | Lossy |
|---|---|---|
| `MS:1000576` | `.none` | no |
| `MS:1000574` | `.zlib` | no |
| `MS:1002312` | `.linear` | yes |
| `MS:1002313` | `.pic` | integers kept |
| `MS:1002314` | `.slof` | yes |
| `MS:1002746` | `.linear_zlib` | yes |
| `MS:1002747` | `.pic_zlib` | integers kept |
| `MS:1002748` | `.slof_zlib` | yes |
| `MS:1003780` | `.zstd` | no |
| `MS:1003781` | `.shuffle_zstd` | no |
| `MS:1003783` | `.linear_zstd` | yes |
| `MS:1003784` | `.pic_zstd` | integers kept |
| `MS:1003785` | `.slof_zstd` | yes |

- PIC keeps integer input exactly and rounds any other value to the nearest integer, so it is lossy only for non-integers.

- Primitive bytes are little-endian, and float bits are kept exactly: a `NaN` payload survives a round trip.
- Every MS-Numpress array decodes to `f64`. Set `DecodedArrays.Options.numpress_precision = .declared` to get `f32` back for arrays declared as 32-bit floats.
- A term repeated through a parameter group must agree with the array's own, or the read fails with `ConflictingPrimitive` or `ConflictingCompression`. A missing one is `MissingPrimitive` or `MissingCompression`.

> [!WARNING]
> Some encodings exist in the vocabulary that zmz does not implement: 16-bit floats, null-terminated text, dictionary-encoded Zstandard (`MS:1003782`), truncation, and coordinate grids. They fail with `UnsupportedEncoding` instead of being decoded as something they are not. Reading such an array's metadata, skipping it with a selector, or copying its text unchanged still works.
>
> The same holds for an array of an imzML document, whose values lie in a second file at the offset `IMS:1000102` gives: the document holds none of them, so decoding it is `UnsupportedEncoding`, not an empty array.

## MS-Numpress

[MS-Numpress](https://github.com/ms-numpress/ms-numpress) is a family of three lossy transforms that make mass-spec arrays compress far better, at a precision cost you choose. zmz's encoder writes the same bytes as the C++ reference wherever the reference's input is valid.

All three end in the same integer code: each integer is written as a variable number of half-bytes, so small numbers take one or two half-bytes instead of four bytes.

### Linear prediction

For sorted, evenly growing values like m/z. Each value is scaled by a **fixed point** $f$ and rounded:

```math
x_i = \left\lfloor v_i f + \tfrac{1}{2} \right\rfloor
```

The first two are stored as they are. Every later value is predicted from the two before it, and only the residual is stored:

```math
r_i = x_i - \left(2x_{i-1} - x_{i-2}\right)
```

For an m/z array the prediction is almost right, so the residuals are tiny, and the half-byte code stores most of them in a byte or less. Decoding reverses it exactly, so the only loss is the first rounding:

```math
\left| \hat v_i - v_i \right| \le \frac{1}{2f}
```

The largest $f$ that keeps every residual in 32 bits gives the best precision; `numpress.optimalLinearFixedPoint` computes it, as the reference does. To ask for a precision instead, `linearFixedPointForAbsoluteError(values, max_abs_error)` returns $f = 1/(2\varepsilon)$, or `ToleranceUnattainable` when that does not fit.

### Positive integer compression (PIC)

For counts, like ion intensities from a counting detector. Each value is rounded to the nearest integer and written with the half-byte code; no fixed point is involved. Values must lie in $[0, 2^{32}-1]$. Integer input comes back exactly.

### Short logged float (SLOF)

For intensities, where relative precision matters and absolute precision does not. Each value is stored in 16 bits on a log scale:

```math
x_i = \mathrm{round}\big(f \ln(1+v_i)\big), \qquad \hat v_i = e^{x_i / f} - 1
```

Since $x_i$ is off by at most a half, the error is relative:

```math
\left| \ln\frac{1+\hat v_i}{1+v_i} \right| \le \frac{1}{2f}
```

`numpress.optimalSlofFixedPoint` picks $f = \lfloor 65535 / \max(1, \max_i \ln(1+v_i)) \rfloor$, the largest $f$ for which every code fits in 16 bits, capped at 65535 as the reference caps it.

> [!NOTE]
> SLOF depends on `exp` and `log`, and different math libraries round them differently in the last bit, which changes a code now and then. zmz computes them exactly as glibc does, so its SLOF bytes and values match C++ ms-numpress and numpress-rs on Linux. glibc itself has two forms, with and without fused multiply-add, which disagree on a small fraction of inputs; zmz uses the fused form when the build target has FMA (x86-64-v3, aarch64) and the plain form otherwise, so a baseline x86-64 build matches glibc's plain form, and `-Dcpu=native` on an FMA machine matches the fused one.

## Zstandard

[Zstandard](https://datatracker.ietf.org/doc/html/rfc8878) compresses the same bytes zlib would. On its own it gains little on mass-spec arrays: rewriting seven real mzML files at the `fast` preset, Zstandard came out from 0.1% larger to 16% smaller than zlib. The byte shuffle in front of it (`.shuffle_zstd`) is what pays: it stores byte 0 of every value, then byte 1 of every value, and so on, in little-endian order, so the exponent bytes of neighbouring floats sit together and compress well. On the same files the shuffled arrays were 2% to 23% smaller than zlib, encoded 10% to 21% faster, and decoded 4% to 31% faster. The planes follow the declared type, four of them for 32-bit values and eight for 64-bit ones, as OpenMS writes them; the Numpress pipelines compress the Numpress bytes in one Zstandard frame.

- **Reading** accepts what other writers produce: one or more frames, skippable frames, frames with or without a checksum or content size, windows up to a window log of 31. A checksum or content size that is present is checked. A frame that needs a dictionary is `UnsupportedDictionary`, bytes after the last frame are `TrailingInput`, and a cut frame is `TruncatedInput`, the same errors as for zlib.
- **Memory.** zlib arrays decode as their text arrives, but a Zstandard array keeps its compressed bytes until its text ends and then decodes straight into the values. A shuffled array then unshuffles through the same buffer, so it needs the larger of its compressed and decoded sizes; a Numpress array needs scratch for its Numpress bytes. `DecodedArrays.Options.array_bytes` bounds the compressed bytes too, so a payload padded with skippable frames cannot grow without limit.
- **Writing** gives one frame with a checksum, and with the content size when it is known before encoding (everything but Numpress). The encoder's Zstandard compressor is about 4.8 MiB and is allocated on the first Zstandard array, so programs that write only zlib never pay for it.
- **Streams.** A value stream (`Builder.prepareStreamArray`) can use `.zstd` on file output, as it can zlib; the shuffle needs every value before its first byte, so a shuffled stream is `InvalidOptions`, as Numpress is.

## Using the codecs directly

Readers decode for you, but the codecs are public too: `mzml.arrays` for whole pipelines, plus `numpress`, `base64`, `zlib`, `zstd`, and `sha1` on their own. This encodes four m/z values with Linear prediction and zlib, decodes them, and checks the bound above:

```zig
fn roundTrip(allocator: std.mem.Allocator) !void {
    const values = [_]f64{ 400.1234, 400.2468, 400.3702, 401.0 };
    const fixed_point = try mzml.numpress.optimalLinearFixedPoint(&values);

    var encoder = mzml.arrays.Encoder.init(allocator, .fast);
    defer encoder.deinit();
    const wire = try encoder.encode(f64, &values, .{ .pipeline = .linear_zlib, .fixed_point = fixed_point });

    var decoded: [values.len]f64 = undefined;
    var transformed: [64]u8 = undefined;
    try mzml.arrays.decodeWire(f64, &decoded, wire, .linear_zlib, &transformed);
    for (values, decoded) |before, after| std.debug.assert(@abs(before - after) <= 0.5 / fixed_point);
}
```

- **"Wire" bytes** are everything before Base64. `arrays.encode` and `arrays.decode` include the Base64 step; `encodeWire` and `decodeWire` stop before it.
- **Only `arrays.Encoder` and the compressor state allocate.** The encoder owns the zlib and Zstandard compressors and one output buffer per encoded array until its `reset`; `zlib.Compressor`, `zlib.Decompressor`, `zstd.Compressor`, and `zstd.Decoder`, used directly, allocate their state at `init`. Every other function works in buffers you pass, and refuses overlapping ones with `OverlappingBuffers`; the one exception is `decodeWire` with `.none`, which converts in place when the source starts at the output's address. `arrays.encode` and `encodeWire` take the compressor that matches the pipeline, as `.{ .zlib = &compressor }` or `.{ .zstd = &compressor }`.
- **Presets** are `.fast`, `.even`, and `.dense`, from fastest to smallest, for zlib and Zstandard alike. Compressed bytes can differ between implementations and versions; they always decode to the same values.
- **Streaming.** `DecodedArrays` decodes text as it arrives, and `numpress.Decoder` takes a payload in fragments of any size, giving the same values and errors for every split.

## How fast

Base64 decodes with AVX2, zlib and Zstandard decode with decoders built for x86-64-v3, and both are picked at run time on CPUs that have them, with portable code everywhere else. [Performance](Performance) explains how that works and how to turn it off.
