<!-- markdownlint-disable MD033 MD041 -->

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-readme-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-readme-light.svg">
    <img src="assets/logo-readme-light.svg" alt="zmz" width="180">
  </picture>
</p>

<p align="center">
  Mass Spectrometry Open Data Format Library for Zig
</p>

<p align="center">
  <a href="https://github.com/eneskemalergin/zmz/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/eneskemalergin/zmz/ci.yml?branch=main&amp;style=flat-square&amp;logo=github&amp;label=CI" alt="CI"></a>
  <a href="https://github.com/eneskemalergin/zmz/releases/latest"><img src="https://img.shields.io/github/v/release/eneskemalergin/zmz?style=flat-square&amp;label=release&amp;color=2EA043" alt="Latest release"></a>
  <a href="https://ziglang.org/download/"><img src="https://img.shields.io/badge/Zig-0.16.0-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Zig 0.16.0"></a>
  <a href="#status-and-limits"><img src="https://img.shields.io/badge/status-early%20development-C17D10?style=flat-square" alt="Status: early development"></a>
  <a href="#license"><img src="https://img.shields.io/badge/license-Apache%202.0-0066CC?style=flat-square" alt="License: Apache 2.0"></a>
</p>

<p align="center">
  <a href="#install">Install</a> | <a href="#example">Example</a> | <a href="#documentation">Documentation</a> | <a href="#benchmarks">Benchmarks</a> | <a href="#built-with-zmz">Built with zmz</a> | <a href="#status-and-limits">Status</a>
</p>

<!-- markdownlint-enable MD041 -->

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

zmz reads and writes mass-spectrometry data in Zig, starting with mzML. It streams files of any size in flat memory, looks records up through their index, decodes and encodes binary arrays, and writes plain or indexed mzML. It also reads and writes MGF peak lists, keeping every line as written. I built it as the mzML layer for my own Zig tools; it takes its model ideas from [mzdata](https://github.com/mobiusklein/mzdata), a Rust library for the same formats.

- **Reading:** forward streaming, with or without array decoding; `Events` for every XML event with its source offsets; indexed lookup by ID or position through an embedded or rebuilt index.
- **Writing:** plain and indexed mzML, from records you read, edited, or built.
- **Arrays:** 32- and 64-bit floats and integers; zlib and Zstandard, with or without a byte shuffle for Zstandard; MS-Numpress Linear, PIC, and SLOF, alone or with zlib or Zstandard.
- **Metadata:** every parameter kept as written, scientific fields (MS level, scan time, precursors), and optional PSI-MS and Unit Ontology lookup, bundled or loaded from a newer OBO release.
- **Files:** mzML 1.1 and the original 1.0, in UTF-8, UTF-16, or ISO-8859-1.
- **MGF:** peak lists read and written byte for byte, values (precursors, every charge spelling, ranges, peaks) read on request, and lookup by title ([wiki](https://github.com/eneskemalergin/zmz/wiki/MGF)).

## Install

zmz needs Zig 0.16.0 and nothing else; zlib and Zstandard come from [zipir](https://github.com/eneskemalergin/zipir), fetched by hash.

```sh
zig fetch --save git+https://github.com/eneskemalergin/zmz#v0.2.0
```

Then import the module in `build.zig`:

```zig
const zmz = b.dependency("zmz", .{ .target = target, .optimize = optimize });
executable.root_module.addImport("zmz", zmz.module("zmz"));
```

## Example

This program prints each record's ID, MS level, and number of decoded arrays:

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
    const header = try reader.readHeader();
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();

    while (try reader.nextDecodedRecord(&arrays)) |record| {
        const level = if (record.node.kind == .spectrum) try record.msLevel(header.groups) else null;
        std.debug.print("{s} ms_level={?d} arrays={d}\n", .{ record.id, level, arrays.len() });
    }
}
```

## Documentation

[The wiki](https://github.com/eneskemalergin/zmz/wiki) explains each part in depth: getting started, reading, writing, indexed access, binary arrays, vocabulary, errors and diagnostics, limits and safety, performance, benchmarks, and development.

In this repository:

- [Examples](examples/README.md): complete programs for streamed reading, selected decoding, indexed access, building arrays, and rewriting files, each with its cleanup and lifetime rules.
- [Vocabulary](vocabularies/README.md): the bundled PSI-MS and Unit Ontology tables, lookup, release history, and how they are updated.

## Benchmarks

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/benchmark-summary-dark.svg">
    <img src="assets/benchmark-summary-light.svg" alt="zmz and five other mzML readers on the same real files: zmz decodes 272 MB/s, peaks at 3.0 MiB on a 673 MB file, and handles 69 of 69 damaged or unusual files" width="100%">
  </picture>
</p>

Six mzML libraries read the same real files through their own public APIs. Every value they return is first checked against an independent reference reader, and a library is timed only on files where it did the same work.

| Library           | Language    | Full decode | Peak memory | Hard cases |
| ----------------- | ----------- | ----------: | ----------: | ---------: |
| **zmz**           | Zig         |    272 MB/s |     3.0 MiB |      69/69 |
| mzdata            | Rust        |    130 MB/s |      29 MiB |      36/69 |
| OpenMS (pyopenms) | C++, Python |     50 MB/s |     597 MiB |      64/69 |
| mzmlpy            | Python      |     28 MB/s |     116 MiB |      65/69 |
| pymzML            | Python      |     23 MB/s |     151 MiB |      62/69 |
| pyteomics         | Python      |     10 MB/s |     118 MiB |      67/69 |

- Full decode is the median over files from 15 MB to 4 GB (673 MB for the Python libraries); peak memory is on a 673 MB file. On a 4 GB file, zmz peaks at 4.0 MiB. zmz was measured again after 0.2.0; the other libraries' numbers are from the earlier run on the same machine.
- Hard cases are damaged files (cut, stale or missing index) and unusual but valid mzML (encodings, CDATA, comments, number spellings).
- [Benchmarks](https://github.com/eneskemalergin/zmz/wiki/Benchmarks) in the wiki has the method, machine, versions, per-file numbers, and what each library got wrong.

`zig build bench` measures zmz on its own, with nothing to download: forward reading, full decoding, XML events, indexed lookup, copying, and writing, on generated files in five shapes.

## Built with zmz

<p align="center">
  <a href="https://github.com/eneskemalergin/mzValidate"><img src="https://raw.githubusercontent.com/eneskemalergin/mzValidate/main/assets/mzvalidate-icon.svg" alt="mzValidate" width="72"></a>
  &nbsp;
  <a href="https://github.com/eneskemalergin/mzarc"><img src="https://raw.githubusercontent.com/eneskemalergin/mzarc/main/assets/mzarc-icon.svg" alt="mzArc" width="72"></a>
  &nbsp;
  <a href="https://github.com/eneskemalergin/mzDiff"><img src="https://raw.githubusercontent.com/eneskemalergin/mzDiff/main/assets/mzdiff-icon.svg" alt="mzDiff" width="72"></a>
  &nbsp;
  <img src="assets/built-with/mzbridge-private.svg" alt="mzBridge (private)" width="72">
  &nbsp;
  <img src="assets/built-with/mzvigil-private.svg" alt="mzVigil (private)" width="72">
  &nbsp;
  <img src="assets/built-with/mzscry-private.svg" alt="mzScry (private)" width="72">
</p>

- **[mzValidate](https://github.com/eneskemalergin/mzValidate)** validates mzML files in one streaming pass, on zmz's XML events, Base64, zlib, and SHA-1.
- **[mzArc](https://github.com/eneskemalergin/mzarc)** compresses mass-spectrometry spectra with domain-specific codecs, decoding only the arrays it archives.
- **[mzDiff](https://github.com/eneskemalergin/mzDiff)** compares two mzML files and reports every difference a reader would see, spectrum by spectrum and array by array.
- **mzBridge** converts Thermo `.raw` files and Bruker timsTOF `.d` directories to indexed mzML, writing through zmz.
- **mzVigil** is a DIA extraction engine, and **mzScry** a DDA search engine; both read their mzML runs through zmz.

The tools with a lock are not public yet. [Built with zmz](https://github.com/eneskemalergin/zmz/wiki/Built-with-zmz) says what each one uses; open an issue to add yours.

## Status and limits

zmz is in early development. Until 1.0 the API can change between versions. CI runs the tests on x86_64 and aarch64 Linux and on aarch64 macOS; big-endian targets are refused at build time.

Not supported yet:

- formats other than mzML and MGF;
- whole-file gzip (planned for a later release);
- the PSI-MS array encodings beyond zlib, Zstandard, and MS-Numpress (16-bit floats, null-terminated text, dictionary-encoded Zstandard, truncation): such a record still reads with its metadata, and decoding the array returns `UnsupportedEncoding`;
- gzip-compressed MGF and MGF lookup by `SCANS`;
- pre-release mzML drafts (0.93 and 0.99), which use their own namespaces.

zmz checks what it needs to read and write correctly. Validating a file against the mzML schema and its vocabulary rules is [mzValidate](https://github.com/eneskemalergin/mzValidate)'s job.

## Development

- `zig build test --summary all`: every test in Debug; with `-Doptimize=ReleaseFast`, the library tests in a release build. `-Dtest-filter=TEXT` runs only the tests whose names contain `TEXT`.
- `zig build examples`: builds the example programs; `zig build test-examples` runs them on small fixtures.
- `zig build bench`: the benchmark above.
- `zig build check-mzml -- FILE.mzML ...`: reads, decodes, and index-checks real files, then prints totals.
- `zig build check-mgf -- FILE.mgf ...`: reads every value of real MGF files, checks the copy is byte for byte and the index agrees, then prints totals and the first malformed value.
- `zig build vocabulary -- ...` and `zig build libm-data -- ...`: maintain the generated vocabulary and SLOF tables.

CPU-specific code (AVX2 Base64 and XML text scanning, SHA-1 extensions, an x86-64-v3 zlib decoder) is chosen at run time; `-Dkernel-backend=portable` leaves it out. Builds target the baseline CPU unless you pass `-Dcpu=native`.

## Contributing

Contributions are welcome; [CONTRIBUTING.md](CONTRIBUTING.md) says what a change needs before it is merged. Report security problems privately, as [SECURITY.md](SECURITY.md) describes. [CHANGELOG.md](CHANGELOG.md) lists what each version changes, and [CITATION.cff](CITATION.cff) says how to cite zmz.

## License

zmz is licensed under the [Apache License, Version 2.0](LICENSE). [`NOTICE`](NOTICE) carries the third-party notices: zipir, the libdeflate code zipir's decoder derives from, and Arm's `exp` and `log` tables (all MIT), and the bundled PSI-MS and Unit Ontology tables (Creative Commons Attribution 4.0). The logo and separator in `assets/` adapt the Zig logo and are licensed CC BY-SA 4.0; `NOTICE` has the details. Include `LICENSE` and `NOTICE` with source and binary distributions.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

<p align="center"><sub>Ions fly, then rest<br>as peaks in angle brackets,<br>read in one long pass.</sub></p>
