# zmz

zmz is a Zig library for mass-spectrometry data. It reads and writes mzML, MGF peak lists, and imzML images, streaming files of any size in flat memory. It finds a record through an index, decodes and encodes the arrays, and when a file is broken it says which record and which byte.

I wrote it because I kept needing the same mzML layer in my own Zig tools, and I wanted that layer to be fast, small, and honest about what it does not know.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/capabilities-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/capabilities-light.svg">
    <img alt="What zmz reads and writes: the formats, with reading, writing, and an index for each; the array encodings; the value types; and what it keeps of a file." src="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/capabilities-light.svg" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> What is in the library today, and what is planned.</sub></p>

## Where to go

**Start here**

- [Getting started](Getting-started): from an empty folder to a program that reads your first file.
- [mzML in brief](mzML-in-brief): what a spectrum, a precursor, and a parameter are, and what zmz calls them.
- [Cheat sheet](Cheat-sheet): the whole library on one page, for a program you want to write now.
- [Recipes](Recipes): complete programs for one job each.
- [AI assistants](AI-assistants): what to give an assistant so that the zmz code it writes compiles and is right.

**Read files**

- [Reading](Reading): the forward reader, one record at a time, and how to decode only what you need.
- [Ownership and lifetimes](Ownership-and-lifetimes): which slice is valid for how long. Read this one early.
- [Metadata and parameters](Metadata-and-parameters): MS level, times, precursors, units, and any other term.
- [Binary arrays](Binary-arrays) and [MS-Numpress](MS-Numpress): how the numbers are stored, and what each encoding costs.
- [Indexed access](Indexed-access): one record by ID or position, without reading the rest.
- [Gzipped files](Gzipped-files): `.mzML.gz` and `.mgf.gz`, read and written.
- [XML events](XML-events): the document as it is written, with byte offsets.
- [Vocabulary](Vocabulary): what a term means, whether its unit fits, and which release named it.

**Write files**

- [Writing](Writing): a new file from your own numbers.
- [Rewriting files](Rewriting-files): copy, filter, edit, or compress an existing one, keeping everything else.

**Other formats**

- [MGF peak lists](MGF): every line kept as written, values read on request.
- [imzML images](imzML): a spectrum for each pixel, with the numbers in a second file.

**Look it up**

- [API reference](API-reference): every public type, call, and field, with what it borrows and what it can return.
- [Error index](Error-index): every error name, its usual cause, and what to do.

**When something is in the way**

- [Checking files](Checking-files): ready-made programs that read a real file end to end and report on it.
- [Troubleshooting](Troubleshooting) and the [FAQ](FAQ).
- [Errors and diagnostics](Errors-and-diagnostics), [Limits and safety](Limits-and-safety), and [Versions and compatibility](Versions-and-compatibility).

**Under the hood**

- [Performance](Performance): where the time and memory go.
- [Benchmarks](Benchmarks): zmz beside five other readers on the same real files, correctness first.
- [Built with zmz](Built-with-zmz) and [Development](Development).

## At a glance

- **Needs:** Zig 0.16.0. No C library, no system packages.
- **Runs on:** x86_64 and aarch64 Linux, and aarch64 macOS, each tested. 64-bit and little-endian only.
- **Memory:** the largest record, not the file. An index adds about 30 bytes a record, more when IDs follow no pattern.
- **Safety:** every input is untrusted. Wrong bytes and calls out of order return errors, in every build mode.
- **Does not:** validate files against the standard, pick peaks, read vendor `.raw` or `.d` data, or start threads.
- **Status:** early development. Before 1.0 any version may change the API, and the [changelog](https://github.com/eneskemalergin/zmz/blob/main/CHANGELOG.md) lists every breaking change.
- **License:** Apache 2.0.
