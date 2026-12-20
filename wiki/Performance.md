# Performance

A pass over an mzML file costs what you ask of it, and the numbers are by far the most expensive thing to ask for:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/pass-cost-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/pass-cost-light.png">
    <img alt="Bars for one pass over a 94 MB file: every array 180 ms, the m/z arrays of MS1 spectra 78 ms, keeping the Base64 text 63 ms, metadata only 60 ms, XML events 55 ms, and one record by its index 4 ms." src="assets/pass-cost-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> One pass over a 94 MB file of 9,003 records with zlib arrays, on one core of a Ryzen 9 3950X. Peak memory was 4.6 MB with every array and about 2 MB for all others.</sub></p>

The gap between the first bar and the third is Base64 and zlib. How large it is depends on the file: with many small spectra the XML takes the larger share, with few large ones the arrays do. How zmz compares with other libraries is on the [Benchmarks](Benchmarks) page.

## Fast code in your own program

1. **Decode only what you use.** An [array selector](Reading#decode-only-what-you-need) made the second bar out of the first. Without numbers, read with `.payload = .skip`.
2. **Look single records up** through an [index](Indexed-access) instead of reading up to them.
3. **Keep one `DecodedArrays`** for the whole file. It reuses its buffers, and so does the reader: after the first few records a loop hardly allocates. In the file above, 14 of 9,003 records still did.
4. **Copy values, not records.** An `owned.Record` for every record costs more than reading them.
5. **Give the reader 64 KiB of buffer,** as the programs of this wiki do. A tiny one means a system call every few bytes.
6. **Write files with `initFile`.** It streams compressed arrays to disk, while `init` must compress each one whole first.
7. **Use more threads** by opening more readers. zmz starts none of its own, and [this recipe](Recipes#read-one-file-with-several-threads) scales almost with the number of cores.

> [!IMPORTANT]
> Measure with `-Doptimize=ReleaseFast`. A Debug build is 20 to 40 times slower: it has every safety check and no optimization, and it runs the plain versions of Base64, text scanning, and SHA-1.

## Why the memory stays flat

```mermaid
flowchart LR
    file[(file)]:::other --> xml["your buffer,<br/>64 KiB"]
    xml -- metadata --> rec["the record,<br/>storage reused"]:::ok
    xml -- "Base64 text" --> win["a window of 64 KiB,<br/>then zlib or MS-Numpress"] --> out["the numbers,<br/>storage reused"]:::ok
    classDef other stroke:#2f81f7,stroke-width:2px
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 2.</b> The way of a record through the reader. Only the green boxes grow with what a record holds, and nothing grows with the file.</sub></p>

- **One record at a time.** Its storage is used again for the next. After an unusually large record it shrinks back, so one giant does not cost memory for the rest of the file.
- **A decoded array never exists as text.** Base64 goes through a small window into the decompressor and from there into its final place. A 200 MB array is not held as 270 MB of Base64 first. Zstandard is the exception: its compressed bytes are gathered whole, then decoded. Only `nextRecord` and `nextItem` keep the text, for you to write it back.
- **Records borrow** from the reader instead of being copied, which is why [lifetimes](Ownership-and-lifetimes) matter.
- **An index grows,** by about 30 bytes a record when the IDs follow a pattern, and by about their length more when they do not.

## CPU-specific code

Some hot paths have a faster version for newer x86-64 CPUs:

- **Base64** and the search through long **XML text** use AVX2.
- **SHA-1,** for the checksum of an indexed file, uses the SHA instructions.
- **zlib and Zstandard** decoding use a second build of their decoders for x86-64-v3.

zmz checks the CPU once at run time and picks them where they work, so one binary runs everywhere. The results are the same bit for bit, and the tests run both ways.

- **`-Dkernel-backend=portable`** leaves this code out. The build option is zmz's own: pass it as `.@"kernel-backend" = .portable` in your `b.dependency` call.
- **`-Dcpu=native`** builds the whole program for the machine you are on.

## Measure it yourself

```sh
zig build bench
```

In a checkout of zmz, this makes its own inputs and needs nothing else: mzML of five shapes, an MGF file, and imzML pairs, in two sizes. It times reading, decoding, looking up, copying, writing, and re-encoding, each case in a process of its own, always in ReleaseFast. It prints the time, the throughput, the peak memory, and a checksum of what was read. When you compare two versions the checksums must agree, or the faster one read something else.
