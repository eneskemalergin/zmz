# Versions and compatibility

Whether a program with zmz in it works depends on the version of mzML a file is written in, the Zig and the machine it is built for, and the version of zmz.

## Versions of mzML

A document says what it is by its XML namespace, and that is what zmz goes by:

| Format            | Read | Written |
| ----------------- | ---- | ------- |
| mzML 1.0 and 1.1  | yes  | yes     |
| imzML 1.1         | yes  | yes     |
| mzML 0.93 to 0.99 | no   | no      |

The revision 1.1.1 of either format counts as 1.1.

- **Any other namespace** is `WrongNamespace`, the drafts before 1.0 included.
- **No namespace at all** is read as mzML 1.1. MSFragger 3.6 and ThermoRawFileParser 1.2.3 wrote such files. Written again, they get the namespace that they lack.
- **The `version` attribute decides nothing.** Converters write `version="1.1.0"` on files with newer terms, and some write nothing. zmz keeps what it finds.

### Files from 2008

mzML 1.0 was replaced after a year, but converters kept writing it, and archives are full of it. It is laid out differently:

- A spectrum's scans, precursors, and its polarity and centroid flags sit inside a `spectrumDescription` element.
- Terms are older. A selected ion's m/z, for example, is the generic `MS:1000040`, where current files write `MS:1000744`.
- An index entry may carry a `nativeID` or a `spotID`.

The [helpers](Metadata-and-parameters#the-common-fields) know both layouts, so one program reads both. The tree underneath is not converted: a 1.0 record keeps its `spectrumDescription` node, and written again it is mzML 1.0 again.

> [!NOTE]
> zmz never upgrades a file. Moving elements around and replacing terms is a decision, and it belongs to a converter that knows what it is changing.

## Character encodings

- **UTF-8**, and **UTF-16** in either byte order, with or without a byte-order mark.
- **ISO-8859-1** and **US-ASCII,** when the XML declaration names them.
- Any other declared encoding, such as windows-1252, is `UnsupportedEncoding`. UTF-32 is not recognized as XML and is `InvalidXml`.

Text comes back as UTF-8 whatever the source used, offsets keep counting the file's own bytes, and the writer writes UTF-8.

## Zig and machines

- **Zig 0.16.0.** Each version of zmz names the one Zig version it builds with.
- **64-bit and little-endian.** The arrays of mzML are little-endian by definition, and zmz reads them in place, with sizes and offsets of 64 bits. Any other target is a compile error that says so, not a program with wrong numbers.
- **Tested on** x86_64 and aarch64 Linux in Debug and ReleaseFast, and on x86_64 Linux without [CPU-specific code](Performance#cpu-specific-code).
- **Not supported for now:** macOS, since version 0.5.0. The [README](https://github.com/eneskemalergin/zmz#install) says why.
- **No C library.** zlib and Zstandard come from [zipir](https://github.com/eneskemalergin/zipir), a Zig package that is fetched by its hash.

## Versions of zmz

Before 1.0, any version may change the API. The [changelog](https://github.com/eneskemalergin/zmz/blob/main/CHANGELOG.md) lists every breaking change under its version. Pin a release in your `build.zig.zon`, as [Getting started](Getting-started#1-make-a-project) does, and upgrade on purpose.

What does not change with the version:

- **Diagnostic IDs.** `ZMZ0011` means the same in every release, and a retired number is not used again.
- **Decoded values.** A file decodes to the same numbers bit for bit, on every platform and in every version. Now and then a version refuses a file that an earlier one decoded, and the changelog says so.

Within one version, the same calls also write the same bytes. Between versions, compressed arrays may come out as other bytes that hold the same values.

## Versions of the vocabularies

PSI-MS and the Unit Ontology are built into each release, so newer ones arrive with a newer zmz. A program that cannot wait [parses an OBO file](Vocabulary#another-release-or-another-vocabulary) at run time.

A file states the release it was written with, and the resolver says how that relates to the one it has: `exact` for the same, `historical` for an earlier one that the library's history records, and `unrecognized_version` for all others, newer or older, because version strings are never compared to guess at age. If you know better, tell the resolver through `known_versions`. Lookups use the vocabularies in the library either way.
