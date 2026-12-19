# Performance

zmz is built to read a file at close to the speed the disk delivers it, in memory that does not grow with the file. Where that speed comes from decides how your own code keeps it or loses it.

## Where the time and memory go

```mermaid
flowchart LR
    file[(mzML file)] --> buf["your read buffer"]
    buf --> xml["XML cursor<br/>one event at a time"]
    xml --> rec["record storage<br/>reused every record"]
    xml --> win["Base64 window<br/>64 KiB, fixed"]
    win --> inflate["zlib / Numpress<br/>streaming"]
    inflate --> out["DecodedArrays<br/>reused every record"]
```

- **One pass, one record.** The reader holds the current record and nothing else. Storage for a record is reused for the next, so after the first few records a read loop stops allocating. Up to 1 MiB of it is kept; an outlier record's larger storage is released after it, so one huge record does not raise the memory held for the rest of the file.
- **No copies you did not ask for.** Records borrow from the reader's storage; that is the deal described in [Ownership and lifetimes](Ownership-and-lifetimes).
- **Parameters are read in place.** Most elements of an mzML document are `cvParam`s. One written the usual way (double quotes, one space before each attribute, ASCII text without entities) goes from the read buffer straight into the record. Written any other way it goes through the XML events, which gives the same values and takes longer.
- **Arrays decode as they stream.** Base64 text goes through a fixed 64 KiB window into zlib or Numpress and straight into the typed output. A 200 MB compressed array never exists in memory as a 200 MB string. Zstandard is the exception: its compressed bytes are kept until the array's text ends, then decoded straight into the values ([Binary arrays](Binary-arrays#zstandard)).
- **Skipping is cheap.** A skipped array's text is scanned to find its end and nothing else: no Base64, no zlib, no storage.

The result is that peak memory follows the largest record, not the file. In the bundled benchmark, every case stays within a few MiB of peak memory, on the inputs four times larger too. What grows with the file is an index, by its entries.

## CPU-specific code

These hot paths have faster versions for newer CPUs:

- **Base64** encoding and decoding use AVX2 on x86-64.
- **XML text scanning**, which finds where long text such as Base64 ends, uses AVX2 on x86-64.
- **SHA-1**, for indexed output's checksum, uses the x86 SHA extensions.
- **zlib and Zstandard decoding** go through [zipir](https://github.com/eneskemalergin/zipir), with their decoders also built as a separate x86-64-v3 object that is chosen at run time on a CPU that has it.

zmz builds for the baseline CPU by default and picks these at run time, once, after checking the CPU's features and that the operating system enables them. So one binary runs everywhere and is fast where it can be. Every path produces identical results; CI runs the tests on both.

- `-Dkernel-backend=portable` leaves CPU-specific code out entirely.
- `-Dcpu=native` builds the whole program for your CPU, which lets the compiler vectorize the rest too.

> [!IMPORTANT]
> Measure in ReleaseFast. A Debug build is many times slower: it runs every safety check and none of the optimizations, and its self-hosted code generator leaves out the AVX2 and SHA kernels, so it runs the portable code.

## Fast code in your own program

Most of the speed is in the library, but a few choices in your loop matter:

1. **Decode only what you use.** An [array selector](Reading#choosing-what-to-decode) that keeps the m/z array of MS1 spectra skips most of the binary text in a typical DDA file. If you need no numbers at all, `.payload = .skip`.
2. **Reuse one `DecodedArrays`** for the whole file, not one per record. It keeps its buffers.
3. **Do not allocate per record.** Copying every record into an `owned.Record` costs more than reading it. Keep the few values you need.
4. **Give the reader a real buffer.** 64 KiB, as in the examples, works well; a tiny buffer means a system call every few bytes.
5. **Write to a file with `initFile`.** It streams zlib and Zstandard arrays straight to disk and patches their lengths afterwards. A plain `init` writer must compress each of them whole first to learn its length.

## Measuring

```sh
zig build bench
```

The benchmark needs nothing from outside the repository. It writes mzML of five shapes, an MGF peak list, and an imzML pair in each storage mode, at two sizes, through zmz itself, and times these operations on them:

- **Shapes:** metadata-heavy, centroid, profile, zlib, and MS-Numpress.
- **Operations:** metadata-only reading, full decoding, raw XML events, indexed lookup of every tenth spectrum, rebuilding the index by scanning, copying to plain and to indexed mzML, writing, and re-encoding every array with zlib, with Zstandard (alone and after a byte shuffle), or with MS-Numpress (Linear for m/z, SLOF for the others); for MGF, scanning blocks, reading every value, copying, writing, and looking every tenth block up by position and title; for imzML, reading every spectrum forward with its arrays from the binary file, and building the index by pixel and reading every tenth pixel through it.

Every case runs in its own process, so peak memory is per case, and always in ReleaseFast whatever you pass. Each prints a checksum of what it read; when you compare two versions, the checksums must match, or the faster one is reading something different. With `zebrac` on the `PATH` it also counts instructions, which are steadier than wall time on a busy machine.

The generated inputs are kept between runs and reused while the generator is unchanged, so two commits are measured on the same bytes.

How zmz compares with other mzML readers on real instrument files, correctness first and then speed and memory, is on the [Benchmarks](Benchmarks) page.
