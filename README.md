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
  <a href="https://ziglang.org/download/"><img src="https://img.shields.io/badge/zig-0.16.0-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Zig 0.16.0" /></a>
  <a href="#status-and-limits"><img src="https://img.shields.io/badge/status-early%20development-C17D10?style=flat-square" alt="Early development" /></a>
  <a href="https://github.com/eneskemalergin/zmz/releases/latest"><img src="https://img.shields.io/github/v/release/eneskemalergin/zmz?style=flat-square&amp;label=version&amp;color=8B5CF6" alt="Latest version" /></a>
  <a href="https://github.com/eneskemalergin/zmz/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/eneskemalergin/zmz/ci.yml?branch=main&amp;style=flat-square&amp;logo=github&amp;label=CI" alt="CI" /></a>
  <a href="#license"><img src="https://img.shields.io/badge/license-Apache%202.0-0066CC?style=flat-square" alt="Apache 2.0 License" /></a>
</p>

<p align="center">
  <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/changelog-CHANGELOG-E05D44?style=flat-square" alt="Changelog" /></a>
  <a href="https://github.com/eneskemalergin/zmz/wiki"><img src="https://img.shields.io/badge/documentation-wiki-4B9D6E?style=flat-square" alt="Documentation" /></a>
  <a href="#benchmarks"><img src="https://img.shields.io/badge/benchmarks-6%20readers-0066CC?style=flat-square" alt="Benchmarks" /></a>
  <a href="https://github.com/eneskemalergin/zmz/issues"><img src="https://img.shields.io/badge/issues-GitHub-8B5CF6?style=flat-square" alt="GitHub issues" /></a>
</p>

<!-- markdownlint-enable MD041 -->

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

zmz reads and writes mass-spectrometry data in Zig, starting with mzML. It streams files of any size in flat memory, gzipped ones too, looks records up through their index, decodes and encodes binary arrays, and writes plain or indexed mzML. It also reads and writes MGF peak lists, keeping every line as written, and imzML imaging pairs, forward or by pixel. I built it as the mzML layer for my own Zig tools; it takes its model ideas from [mzdata](https://github.com/mobiusklein/mzdata), a Rust library for the same formats.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/capabilities-dark.svg">
    <img src="assets/capabilities-light.svg" alt="What zmz reads and writes: mzML 1.0 and 1.1, MGF, and imzML read, written, and indexed; mzPeak, SDRF, and ProForma planned; every PSI-MS array encoding of zlib, Zstandard, byte shuffle, and MS-Numpress decoded and encoded; gzip files read and written" width="100%">
  </picture>
</p>

New here? [Getting started](https://github.com/eneskemalergin/zmz/wiki/Getting-started) goes from an empty folder to a program that reads a file, and [mzML in brief](https://github.com/eneskemalergin/zmz/wiki/mzML-in-brief) says what is in one.

## Install

zmz needs Zig 0.16.0 and nothing else; zlib and Zstandard come from [zipir](https://github.com/eneskemalergin/zipir), fetched by hash.

> [!NOTE]
> **No macOS support for the time being.** GitHub's CI is the only place where I can test zmz on a Mac, and right now I cannot rely on it. Version 0.5.0 was finished, every other test had passed, and GitHub could not find one free Mac. It waited fifteen minutes, gave up without running a single test, and then did the same thing twice more. I do not have a good replacement, and I will not promise something that I cannot check.
>
> zmz may well run on your Mac. Nothing was taken out, and the tests passed when a machine finally showed up. But if a later version breaks there, you will know before I do. I would like to support macOS properly again, and I will as soon as I can test there. I am sorry about that and, to put it professionally, not amused.

```sh
zig fetch --save git+https://github.com/eneskemalergin/zmz#v0.5.0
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

[The wiki](https://github.com/eneskemalergin/zmz/wiki) has it all, with every example compiled against the library:

- **Start:** [getting started](https://github.com/eneskemalergin/zmz/wiki/Getting-started), [mzML in brief](https://github.com/eneskemalergin/zmz/wiki/mzML-in-brief), and the whole library on one [cheat sheet](https://github.com/eneskemalergin/zmz/wiki/Cheat-sheet).
- **Read:** [the forward reader](https://github.com/eneskemalergin/zmz/wiki/Reading), [what lives how long](https://github.com/eneskemalergin/zmz/wiki/Ownership-and-lifetimes), [metadata](https://github.com/eneskemalergin/zmz/wiki/Metadata-and-parameters), [binary arrays](https://github.com/eneskemalergin/zmz/wiki/Binary-arrays), [indexed access](https://github.com/eneskemalergin/zmz/wiki/Indexed-access), and [gzipped files](https://github.com/eneskemalergin/zmz/wiki/Gzipped-files).
- **Write:** [new files](https://github.com/eneskemalergin/zmz/wiki/Writing) and [changed copies](https://github.com/eneskemalergin/zmz/wiki/Rewriting-files) of existing ones.
- **Other formats:** [MGF](https://github.com/eneskemalergin/zmz/wiki/MGF) and [imzML](https://github.com/eneskemalergin/zmz/wiki/imzML).
- **Solve a problem:** [recipes](https://github.com/eneskemalergin/zmz/wiki/Recipes), [troubleshooting](https://github.com/eneskemalergin/zmz/wiki/Troubleshooting), and what to give an [AI assistant](https://github.com/eneskemalergin/zmz/wiki/AI-assistants) that writes zmz code.
- **Look it up:** the [API reference](https://github.com/eneskemalergin/zmz/wiki/API-reference) and the [error index](https://github.com/eneskemalergin/zmz/wiki/Error-index).

In this repository:

- [Examples](examples/README.md): complete programs for streamed reading, selected decoding, indexed access, building arrays, rewriting files, and reading an imzML image, each with its cleanup and lifetime rules.
- [Vocabulary](vocabularies/README.md): the bundled PSI-MS and Unit Ontology tables, lookup, release history, and how they are updated.

## Benchmarks

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/benchmark-summary-dark.svg">
    <img src="assets/benchmark-summary-light.svg" alt="zmz and five other mzML readers on the same real files: zmz decodes 443 MB/s, peaks at 2.8 MiB on a 673 MB file, and reads 98% of 644 published test files right" width="100%">
  </picture>
</p>

Six mzML libraries read the same real files through their own public APIs. Every value they return is first checked against an independent reference reader, and a library is timed only on files where it did the same work.

| Library           | Language    | Full decode | Peak memory | Test files |
| ----------------- | ----------- | ----------: | ----------: | ---------: |
| **zmz**           | Zig         |    443 MB/s |     2.8 MiB |        98% |
| mzdata            | Rust        |    206 MB/s |      29 MiB |        61% |
| OpenMS (pyopenms) | C++, Python |     61 MB/s |     599 MiB |        83% |
| mzmlpy            | Python      |     36 MB/s |     117 MiB |        99% |
| pymzML            | Python      |     29 MB/s |     154 MiB |        70% |
| pyteomics         | Python      |     13 MB/s |     122 MiB |        99% |

- Full decode is the median over files from 15 MB to 4 GB (673 MB for the Python libraries); peak memory is on a 673 MB file. On a 4 GB file, zmz peaks at 3.8 MiB. Each library is in its newest release of December 2026, with its default options, and all took turns on one core of the same machine; [Benchmarks](https://github.com/eneskemalergin/zmz/wiki/Benchmarks) gives the versions and how each was run.
- Test files are the mzML files that 13 other projects publish with their own tests, 644 that have one right answer. The column gives the share that came back with every value right.
- [Benchmarks](https://github.com/eneskemalergin/zmz/wiki/Benchmarks) in the wiki has the method, machine, versions, per-file numbers, and what each library got wrong.

`zig build bench` measures zmz on its own, with nothing to download: forward reading, full decoding, XML events, indexed lookup, copying, and writing with zlib, Zstandard, and MS-Numpress on generated mzML files, reading, copying, writing, and lookup on a generated MGF peak list, and reading forward and by pixel on generated imzML pairs.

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

zmz is in early development. Until 1.0 the API can change between versions. The tests run on x86_64 and aarch64 Linux on every pull request and every push to `main`; big-endian and 32-bit targets are refused at build time.

Not supported yet:

- macOS, for the reason given under [Install](#install);
- formats other than mzML, MGF, and imzML (mzPeak, SDRF, and ProForma are planned);
- looking records up in a gzip file; `.mzML.gz` and `.mgf.gz` are read and written forward;
- in imzML, writing compressed arrays, the 8-bit and 16-bit integer types, or chromatograms, all of which are read;
- the PSI-MS array encodings beyond zlib, Zstandard, and MS-Numpress (16-bit floats, null-terminated text, dictionary-encoded Zstandard, truncation): such a record still reads with its metadata, and decoding the array returns `UnsupportedEncoding`;
- MGF lookup by `SCANS`;
- pre-release mzML drafts (0.93 and 0.99), which use their own namespaces.

zmz checks what it needs to read and write correctly. Validating a file against the mzML schema and its vocabulary rules is [mzValidate](https://github.com/eneskemalergin/mzValidate)'s job.

## Development

- `zig build test --summary all`: every test in Debug; with `-Doptimize=ReleaseFast`, the library tests in a release build. `-Dtest-filter=TEXT` runs only the tests whose names contain `TEXT`.
- `zig build examples`: builds the example programs; `zig build test-examples` runs them on small fixtures.
- `zig build bench`: the benchmark above.
- `zig build check-mzml -- FILE.mzML ...`: reads, decodes, and index-checks real files, then prints totals.
- `zig build check-mgf -- FILE.mgf ...`: reads every value of real MGF files, checks the copy is byte for byte and the index agrees, then prints totals and the first malformed value.
- `zig build check-imzml -- FILE.imzML [FILE.ibd] ...`: reads every array of real imzML pairs, compares lookups by pixel with the forward read, verifies the declared checksums, then prints totals and what it found odd.
- `zig build vocabulary -- ...` and `zig build libm-data -- ...`: maintain the generated vocabulary and SLOF tables.

CPU-specific code (AVX2 Base64 and XML text scanning, SHA-1 extensions, x86-64-v3 zlib and Zstandard decoders) is chosen at run time; `-Dkernel-backend=portable` leaves it out. Builds target the baseline CPU unless you pass `-Dcpu=native`, which also lets the compiler use your CPU's instructions everywhere, the portable backend included; results are the same either way.

## Contributing

Contributions are welcome; [CONTRIBUTING.md](CONTRIBUTING.md) says what a change needs before it is merged. Report security problems privately, as [SECURITY.md](SECURITY.md) describes. [CHANGELOG.md](CHANGELOG.md) lists what each version changes, and [CITATION.cff](CITATION.cff) says how to cite zmz.

## License

zmz is licensed under the [Apache License, Version 2.0](LICENSE). [`NOTICE`](NOTICE) carries the third-party notices: zipir, the libdeflate code that zipir's zlib decoder and encoder derive from, and Arm's `exp` and `log` tables (all MIT), the libzstd code zipir's Zstandard decoder and encoder derive from (BSD), and the bundled PSI-MS and Unit Ontology tables (Creative Commons Attribution 4.0). The logo and separator in `assets/` adapt the Zig logo and are licensed CC BY-SA 4.0; `NOTICE` has the details. Include `LICENSE` and `NOTICE` with source and binary distributions.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

<p align="center"><sub>Ions fly, then rest<br>as peaks in angle brackets,<br>read in one long pass.</sub></p>
