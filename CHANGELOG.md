<!-- markdownlint-disable MD024 MD034 -->

# Changelog

All notable changes to zmz are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project follows [Semantic Versioning](https://semver.org/). Until 1.0, any version may change the API.

## [Unreleased]

Two changes need action:

- **Take the limits out of your calls.** The options that set them are gone, and so are the arguments that carried them, as in this call. `mzml.Writer.init` takes no `try` any more. The compiler names every place. If your program relied on `array_bytes` to refuse large arrays, compare an array's length with your own bound before you decode it.

  ```zig
  var writer = try mzml.Writer.initFile(allocator, &output, .{}, .{}); // 0.5.0
  var writer = try mzml.Writer.initFile(allocator, &output, .{});
  ```

- **Give files from strangers an allocator with a limit.** The defaults used to stop a small file that unpacks to gigabytes, and now only the allocator does. [Limits and safety](https://github.com/eneskemalergin/zmz/wiki/Limits-and-safety#a-ceiling-for-files-from-strangers) has a program.

### Added

- **Files of any size** (`mzml`, `mgf`, `imzml`, `cv.Vocabulary.parseObo`): zmz refuses no file for how much it holds. Before, it stopped at 4,000,000 records in an index, 100,000 elements in a list, 192 MiB in an array, 1,000 parameters in a group, 32 MiB of OBO text, and IDs that share too many hash slots, among others.
  - Memory goes by the data that is there. A length or a count that a file only claims reserves at most 16 MiB.
  - Elements nest at most 64 deep, as before, and the bounds of integers remain. [Limits and safety](https://github.com/eneskemalergin/zmz/wiki/Limits-and-safety#the-fixed-bounds) lists them.

### Changed

- **Speed**: files with Zstandard arrays are read faster, most of all those with long profile spectra, and so are MGF files and most files with zlib arrays. Writing compressed arrays takes less time too.
- **Zstandard arrays that zmz writes**: can differ slightly in size from those of 0.5.0. Each version reads the other's files. Files with zlib arrays are the same byte for byte.
- **Size of programs**: one that reads or writes compressed arrays grows by 40 to 115 KB.

### Removed

- **Size limits**: `StreamReader.Limits`, `mgf.Reader.Limits`, `mzml.Writer.Limits`, `owned.Limits`, the sizes in the options of the indexes, of `Events`, and of `DecodedArrays`, `cv.Resolver.max_work`, `cv.EXPANSION_WORK`, the error `ExpansionLimit`, and `needed` in a diagnostic. The `output_bytes` of a gzip file stays.

### Fixed

- **A header that ends after a parameter** (`mzml.StreamReader`, `mzml.IndexedReader`, and the imzML readers): an `mzML` element without a `run` is refused with `InvalidStructure` when a parameter stands last in it too. Before, such a file aborted a build with safety checks and left any other in an undefined state.
- **Files that zmz could not read again** (`mzml.Writer`, `imzml.Writer`): the writers refuse what would keep a reader from opening their output.
  - A spectrum, chromatogram, or parameter group without an `id` is `MissingAttribute`. Before, only indexed output refused such a record.
  - A `defaultArrayLength` that is not a number is refused, as an `index` is.
  - XML that a program adds itself is `InvalidStructure` where a reader would take it for the run, a list, or the text of an array.
- **MS-Numpress arrays** (`mzml`): two forms that other tools read are read here too.
  - An empty array may have no text, which is how ProteoWizard writes an empty spectrum. Before, the first one in a file stopped the reader with `TruncatedInput`.
  - An array may leave out its number type, and decodes to 64-bit floats like every other MS-Numpress array. Before, it was `MissingPrimitive`.
- **Files without a namespace** (`mzml`): a document whose root declares none is read as mzML 1.1. MSFragger 3.6 and ThermoRawFileParser 1.2.3 wrote such files. Before, they were refused with `WrongNamespace`.
- **A list whose `count` is not a number** (`mzml`): a spectrum or chromatogram list with an empty count, or one such as `count="20000.0"`, reads in full. `declared_count` is null then, and the attribute keeps its text. Before, such a file was refused with `InvalidValue`.
- **Damaged Zstandard arrays without a checksum**: one whose damage leaves bits over at the end of a literal stream is refused with `InvalidData`, as the format asks. Before, a longer array of that kind was read as wrong values, without an error.
- **An MGF input without a buffer** (`mgf.Reader`): `init` refuses it with `InvalidOptions`, as the mzML readers do. Before, the first read aborted a build with safety checks and left any other in an undefined state.
- **Spectra inside extensions** (`mzml.Writer`): a record that holds a `spectrum` element somewhere inside an extension can be copied. Before, the copy stopped with `InvalidStructure`.
- **Comparison with other libraries**: the figures in the README and on the [Benchmarks](https://github.com/eneskemalergin/zmz/wiki/Benchmarks) page are measured again, each library in its newest release. The earlier ones were unfair to mzdata in two ways:
  - It was built without its default zlib library. With it, mzdata takes 18% to 38% less time.
  - Its writer was not given the chromatograms of a file, so every copy it wrote was called lossy or wrong. With them, most of its copies are right.

## [0.5.0] - 2026-12-23

zmz reads and writes gzipped mzML and MGF files, takes less time to read, copy, and write plain ones, and needs less memory for indexes. Values and written files are the same as with 0.4.0. Some files that 0.4.0 read are refused now, because their XML is broken or because they were made to use up time or memory. This version supports Linux only: macOS is out for the time being.

Four changes need action:

- **Extend a `switch` that lists every diagnostic ID, limit, or stage.** All three have new members, and the compiler names the ones that are missing.
- **Give `Writer.initFile` an empty file.** One that already holds bytes is refused with `InvalidOptions`, because its old end stayed behind the new document. The imzML writer asks the same of its document file. Zig empties a file that it creates, unless told otherwise.
- **Raise `StreamReader.Limits.group_params` to read a file with larger parameter groups.** A group of more than 1,000 parameters is refused, because every reference to a group reads all of its parameters again.
- **Build for a 64-bit target.** A build for any other stops with a message. Before, a program that used only MGF could be built for 32 bits, though that was never tested.

### Added

- **Gzip files** (`zlib.gzip`): a decompressor stands in front of the readers and a compressor behind the writers, as [Gzipped files](https://github.com/eneskemalergin/zmz/wiki/Gzipped-files) shows.
  - The checksums in the file are verified. With the new option `gzip`, a reader's report also names the damage.
  - `Options.output_bytes` bounds what a file may decompress to.
  - Gzip is read and written from front to back only. The indexed readers refuse it, and `Writer.initFile` cannot write it.
  - The MGF reader no longer takes a gzip file for one without spectra. It refuses such a file when no decompressor stands in front.
  - `check-mzml`, `check-mgf`, and the `mzml-stream` example read `.gz` files as they are.

### Changed

- **Speed and memory**: reading, copying, and writing take less time, above all for metadata and for files with many small spectra. Decoding gains little where compressed arrays are nearly all of a file. Indexes and parsed vocabularies take less memory, and so does writing compressed arrays to a stream.
- **API documentation**: the [API reference](https://github.com/eneskemalergin/zmz/wiki/API-reference) in the wiki has every public type, function, and field. The source has no documentation comments any more, so editors show none.
- **Parsed vocabularies** (`cv.Vocabulary.Owned`): the field `storage` holds the tables, in place of `arena`.

### Removed

- **macOS support**: zmz is no longer tested on macOS, so it is not supported for the time being. Nothing was taken out, and it may still work there. The [README](https://github.com/eneskemalergin/zmz#install) says why.

### Fixed

- **Files made to use up time or memory**:
  - IDs that are chosen to collide no longer slow a reader, an index, or `cv.Vocabulary.parseObo` down. A file with too many of them is refused with `LimitExceeded`, or with `TooLarge` when it is a vocabulary.
  - An imzML array that declares more values than its compressed bytes can hold is refused before memory is set aside for it.
- **Byte-shuffled Zstandard arrays** (`DecodedArrays`): decoding one stays within `array_bytes`. Before, an array close to that limit took half as much again.
- **Embedded mzML indexes** (`IndexedReader`):
  - The last record is found whenever it fits `record_span_bytes` itself. Before, the XML that follows it counted too, so the last spectrum of some files could not be read.
  - A wrong offset is reported as `InvalidIndex`. Before, it was `InvalidXml`, which blamed the document.
- **Attributes with no space between them**: a tag such as `<run id="r"startTimeStamp="...">` is not XML and is refused with `InvalidXml`. Before, it was read.
- **OBO files** (`cv.Vocabulary.parseObo`):
  - A relation that names a term by an alternate ID leads to that term. Before, `isA` and `ancestors` missed it.
  - A comment that ends in a backslash ends with its line. Before, such a file was refused, or lost a field or a term.

## [0.4.0] - 2026-12-15

A feature release: imzML, the mass spectrometry imaging format, read and written in a new `zmz.imzml` namespace, with lookup by pixel and a checker for real pairs; the bundled PSI-MS tables at 4.2.24; and fixes across mzML and MGF reading and writing, among them calls back from caller code, which the MGF reader, writer, and index now refuse. The changes listed under Breaking can stop code from compiling or refuse input that 0.3.0 accepted; each says what changed.

### Added

- **imzML:** `zmz.imzml` reads imzML, the mass spectrometry imaging format: an mzML document, which `zmz.mzml` reads as it reads any other, and a binary file that holds the document's arrays.
  - `imzml.uuid`, `imzml.mode`, and `imzml.checksums` give what `fileContent` says of the pair: the UUID (`imzml.Uuid`, parsed from 32 hexadecimal digits with or without hyphens and braces), the declared storage mode, and the checksums of the binary file as written.
  - `imzml.image` and `imzml.imageOf` give the pixel counts, dimensions, and pixel sizes a `scanSettings` declares, sizes with their units. `imzml.position` gives a spectrum's x, y, and z as written, with no base assumed.
  - `imzml.External.read` gives an array's place in the binary file: its offset, value count, encoded length, stored type (mzML's four, and the 8-bit and 16-bit integers of the imaging vocabulary), compression, and role. The place comes from the array's own imaging terms, never from the mzML length attributes, which an imzML document writes as zero.
  - Each of these values looks through referenced parameter groups, is null when its term is absent, and is an error when the term repeats or its value cannot be read. `imzml.Terms` names the accessions.
  - `imzml.Reader` reads a pair forward. Each record is the mzML record, unchanged, and its arrays are decoded into an `mzml.DecodedArrays` from wherever each says it lies: from the binary file for an array with an external offset, from its Base64 text for one without. `next(null)` reads metadata alone, and no array from the binary file. The mzML reader's `array_selector` chooses arrays here too, and an array it skips is read from neither file.
  - Arrays are read by their own offsets, whatever storage mode the document declares, so a file that declares the wrong one reads right. The stored types are mzML's four and the imaging vocabulary's 8-bit and 16-bit integers, which are returned as 32-bit integers; arrays may be uncompressed or zlib.
  - `imzml.Ibd` is the binary file alone: `read` returns one array from its place, `expect` compares the file's UUID with the document's, and `verify` hashes the whole file and compares it with a declared MD5, SHA-1, or SHA-256.
  - The reader refuses what would give wrong values: a pair whose UUIDs differ, or a document without one (`PairMismatch`, unless `Options.uuid` is `.ignore`); an array that starts inside the UUID (`InvalidValue`) or runs past the end of the binary file (`TruncatedSource`), checked before any memory is sized for it; an array with both an offset and Base64 text (`InvalidStructure`); a zlib array that does not hold exactly its values (`DecodedSizeMismatch`); and a binary file that changed while it was read (`StaleSource`). `DecodedArrays.Options.array_bytes` and `record_array_bytes` bound each read.
  - `imzml.Diagnostic` reports a failure with the file it is in, the record and array, and the place, limit, or UUIDs involved; a failure of the document carries the mzML report whole. Two diagnostic numbers are new: `ZMZ0032` (`pair_mismatch`) and `ZMZ0033` (`checksum_mismatch`).
  - `imzml.IndexedReader` finds spectra by pixel. `build` reads the document once and keeps each spectrum's position and the places of its m/z array and its intensity array, 51 bytes a spectrum, under `records` and `index_bytes` limits. `find` returns the spectrum at a position by binary search: with a z, one written in that plane; without, the one in the lowest plane, a spectrum with no z first; and of equal matches the first in the document, with `count` saying how many there are. `read` and `readArray` read a spectrum's arrays from the binary file alone, `position`, `place`, and `bounds` return what the index holds, and `record` returns the spectrum's metadata, indexing the document's records on its first call. A spectrum whose position or array terms cannot be read, or that has two m/z or two intensity arrays (`RepeatedArray`), fails the build with its ordinal.
  - `imzml.Writer` writes a pair: the document through the mzML writer into a file, and the arrays into the binary file, each where the last one ended, little-endian and uncompressed, in the four mzML types. The caller's nodes are written as given except for what makes them a pair: the UUID (given, or drawn at random), the storage mode, and the checksum (SHA-1 or MD5, written over a placeholder by `finish`) replace those terms in `fileContent`; `cvList` gains an entry for the imaging vocabulary when it has none; a position passed with a spectrum replaces the one on its first scan; and each array gets its offset, array length, and encoded length, with `encodedLength` and `defaultArrayLength` set to zero and `binary` empty. A type or compression term already in effect through a parameter group is left there, and so is an external data term that says true, so a pair is copied by passing each spectrum the reader returns, with its decoded arrays, to `writeSpectrum`. In continuous mode the first m/z array is written once and a spectrum with other m/z values is refused; in either mode, so is a spectrum with a second m/z or intensity array. A call the writer refuses writes nothing to either file and leaves the writer usable.
  - `zig build check-imzml -- FILE.imzML [FILE.ibd] ...` reads real pairs end to end: it compares the UUIDs, reads every array, compares lookups by pixel with the forward read, verifies each declared checksum, and counts what a reader gets past (spectra without a position or outside the declared image, repeated positions, arrays kept in the document, arrays without the external data term, encoded lengths that are not the arrays' bytes, overlapping arrays, and unused bytes of the binary file). A pair whose UUIDs differ or whose declared checksum does not match is still read to the end, and the run exits with status 1.
  - An example, `examples/image.zig` (`imzml-image`), prints each pixel's intensity at the m/z nearest a requested one, through the index by pixel.
  - `zig build bench` writes an imzML pair in each storage mode and times the forward read and the read by pixel (`image_full`, `image_index`).

### Changed

- **Breaking:**
  - `Diagnostic.Id` has `pair_mismatch` (ZMZ0032) and `checksum_mismatch` (ZMZ0033), shared by every format; an exhaustive `switch` over it needs new prongs.
  - `owned.Record.init` and `owned.Item.init` return `owned.RecordError` (`OutOfMemory`, `LimitExceeded`). They listed `MissingAttribute` too, which only a header copy can return; a `switch` over their errors with that prong must drop it. `owned.Error` is the header copy's set, as before.
  - `mgf.Reader.Error`, and with it `mgf.IndexedReader.Error`, has `InvalidState`, for a call made while another runs (under Fixed); an exhaustive `switch` over either needs a new prong.
  - Input that 0.3.0 accepted and this version refuses, described under Fixed: decoding an array that carries the imzML external offset term (`UnsupportedEncoding`).
- **Dependencies and data:** the bundled PSI-MS tables are 4.2.24 (were 4.2.18), which `cv.Resolver.BUNDLED` reports: 17 terms more, with the release history through 4.2.24. The Unit Ontology tables are unchanged.

### Fixed

- **Arrays kept in another file:** an array that carries the imzML external offset term (`IMS:1000102`) has its values in the data set's binary file, and the document says its length is zero. `zmz.mzml` decoded such an array as no values, without an error. Classifying or decoding it is now `UnsupportedEncoding`, on every path: decoded reads, `DecodedArrays.decodeRecord` and `decodeArray`, `model.arrayEncoding`, `Record.arrays`, `model.decodeArray`, indexed lookups that decode, and the builder's re-encoding from a source array. Reading the record without decoding, selecting the array away, and writing it back are unchanged; `imzml.Reader` reads such a document with its arrays. A caller that classifies terms itself with `model.encodingTerm` for `decodeArrayText` is not covered: that function still says nothing of the term.
- **Array role after the binary element:** a decoded read (`nextDecodedRecord`, `nextDecodedItem`, `byIdDecoded`, `atDecoded`) takes an array's role from all of its parameters, those after its `binary` element included, as `DecodedArrays.decodeRecord` does. It took the role from the parameters before the element only, so an array whose type term follows its binary element, which the schema does not allow and some files have, was `other` through one route and its role through the other.
- **Builder and repeated group IDs:** `Builder.prepareArrayFrom` and `Reencoding.prepareArray` find the group an annotated reference names as parameter expansion does: the group at the reference's `position` when its ID matches, otherwise the one group with that ID, a repeated ID being `DuplicateGroup`. They took the first group with the ID, which could be another group than the one the array's encoding was read from.
- **Linear fixed point of values far apart:** `numpress.optimalLinearFixedPoint` and `linearFixedPointForAbsoluteError` return `ValueOutOfRange` for values whose distance from their extrapolation passes the largest `f64`, such as `1e308, 0, 1e308`, as `encodeLinear` does. They returned `InvalidValue`, which says a value is not a finite nonnegative number.
- **MGF parts copied from files with different line endings:** `mgf.Writer.copy` writes an LF between a part that ends in a lone CR and a part that starts with LF. Written one after the other they read back as a single CR LF, so the blank first line of the second part was gone. A file copied part by part is unchanged, as before: within one file a CR that an LF follows is one line ending and no part ends between them.
- **Calls back into the MGF reader, writer, and index:** an input reader, sink, or allocator that calls back into the MGF reader, writer, or index running it gets `InvalidState`, and the running call goes on unharmed, as with the mzML reader and writer. The reader's `next`, called from its input reader while `header` ran, stopped a Debug build and was undefined behavior in a release build; a writer's sink could write lines into the middle of another.
- **MGF lookup in a file being rewritten:** `mgf.IndexedReader` checks a file source again after it reads a block's bytes, as the mzML lookup does. It checked only before the read, so a file rewritten during the read could return a block made of both versions without `StaleSource`.

## [0.3.0] - 2026-12-06

Not published as a release of its own: 0.4.0 is the first release that carries these changes.

A feature release: mzML arrays in the five PSI-MS Zstandard encodings, read and written; faster record reading; and fixes across reading, the embedded index, writing, MGF, and the vocabulary, many of them bounds on what damaged or hostile input can make the library do. The changes listed under Breaking can stop code from compiling or refuse input that 0.2.0 accepted; each says what changed.

### Added

- **Zstandard arrays:** the five PSI-MS Zstandard encodings decode through every read path and encode through the encoder, the builder, and the writer: `MS:1003780` (Zstandard), `MS:1003781` (byte shuffle, then Zstandard), and `MS:1003783` to `MS:1003785` (Linear, PIC, and SLOF Numpress, then Zstandard), as `Pipeline.zstd`, `.shuffle_zstd`, `.linear_zstd`, `.pic_zstd`, and `.slof_zstd`.
  - The byte shuffle stores byte 0 of every value, then byte 1, and so on, in little-endian order, four planes for 32-bit values and eight for 64-bit ones, as OpenMS writes them.
  - Reading accepts several frames, skippable frames, and frames with or without a checksum or content size, checking whichever is present; a frame that needs a dictionary is `UnsupportedDictionary`. Writing gives one frame with a checksum and, except for Numpress, the content size.
  - A Zstandard array keeps its compressed bytes until its text ends, then decodes into its values; `DecodedArrays.Options.array_bytes` bounds the compressed bytes as well.
  - `zmz.zstd` (also `zmz.mzml.zstd`) holds the codec: `decompress`, `Decoder`, `Compressor`, and `compressBound`. `arrays.Encoder` allocates its Zstandard compressor, about 4.8 MiB, on the first Zstandard array.
  - A value stream can use `.zstd` on file output, as it can zlib.
  - `arrays.decodeWireWith` is `decodeWire` with a `zstd.Decoder` the caller reuses across arrays, `arrays.unshuffle` gathers byte planes back into 4-byte or 8-byte values, and `arrays.compressBound` gives the largest compressed stream a pipeline's compressor writes for a given size.
  - `zig build vocabulary -- review` reports the five encodings as supported for reading and writing.
- `zig build bench` encodes with Zstandard and with the shuffle (`encode_zstd`, `encode_shuffle`).
- `check-mzml` also opens a file's embedded index the way `IndexedReader` does by default, checks it entry by entry against the index rebuilt from the records, and compares the first, middle, and last records looked up through both; its first line ends with `embedded_index=matches`, `none`, or `refused` (with the reason on standard error; the records are still checked). An accepted index that disagrees with the records stops the file.

### Changed

- **Breaking:**
  - `arrays.Pipeline` has five new members, so an exhaustive `switch` over it needs new prongs.
  - `arrays.encode` and `arrays.encodeWire` take `?arrays.Compressor`, which names the compressor's kind: pass `.{ .zlib = &compressor }` where `&compressor` was passed.
  - `model.encodingTerm` returns `.compression` for the five Zstandard terms, which it returned as `.unsupported`. Code that treats every `.compression` pipeline it does not name as uncompressed must handle `hasZstd()`.
  - The `arena` field of `owned.Record`, `owned.Header`, and `owned.Item` is zmz's own arena, with `deinit`, `reset(limit)`, and `allocator()`, where it was a `std.heap.ArenaAllocator`. Their own `deinit` releases it as before; code that called other `ArenaAllocator` methods on the field must change.
  - Input and calls that 0.2.0 accepted and this version refuses, each described under Fixed:
    - mzML 1.0 polarity or centroid and profile flags that disagree between the places the schema allows (`ConflictingParameter`);
    - a file whose tail is built to make the search for its embedded index run long (`MissingIndex`);
    - an `indexListOffset` that does not lead to the index list, which is `InvalidIndex` where it was `InvalidXml` or `InvalidStructure`;
    - an element whose `schemaLocation` makes the writer declare `xsi` after an earlier attribute of the tag used that prefix under another binding (`InvalidNamespace`);
    - `finishWriter` on a zlib stream begun by `start` (`InvalidState`);
    - an MGF `line_bytes` above 1 GiB (`InvalidOptions`);
    - an MGF index near its `index_bytes`, which each title now charges more;
    - an OBO file past the new bounds of `parseObo` (`TooLarge`, `InvalidObo`).
- `Pipeline.hasZstd`, `isShuffled`, and `compression` describe a pipeline's steps; `Encoder.zstdCompressor` and `compressorFor` return its compressors.
- Dictionary-encoded Zstandard (`MS:1003782`) is still refused with `UnsupportedEncoding`: writers disagree on its index width.
- `Diagnostic.Id.missing_attribute` describes itself as "a required attribute is absent"; it said "operation needs an absent attribute".
- `check-mgf` reads a `CHARGE` list of any length (one of more than 64 items was counted as invalid), names the first malformed value in file order (it named the first in the order it read each kind of value), and reports the third peak column: `fragment_charges` counts the peaks that carry a charge, and `unread_third_columns` the blocks whose third column is not one. Its second line ends with these two counts.
- `check-mzml` names the record a failure stops in, on standard error, as `record: spectrum 12 'scan=13'` (kind, position within the kind from zero, and ID), and prints both counts when the records it read differ from the rebuilt index. It no longer compares a quantity's value with a second parse of the same text, which could not differ; `quantities` counts the quantities resolved.
- **Speed:** reading records allocates from a single-threaded arena, without the atomic operations `std.heap.ArenaAllocator` performs on every allocation, and parameter attributes are matched without a call per attribute. Start tags compare attribute names by length and first byte before their bytes when checking for duplicates, element names find their kind in a table built at compile time, and the writer copies short names and values without calling `memcpy`. `owned.Record`, `owned.Header`, and `owned.Item` keep their copies in that arena (see Breaking).

### Fixed

- **Embedded index after a comment:** a comment after the document whose text starts with `>` or `->`, as in `<!-->note-->`, no longer hides the file's embedded index. The search for the index took such a comment to end inside its own opener, so opening the file returned `MissingIndex`.
- **Embedded index offset:** an `indexListOffset` that does not lead to the index list's opening tag is `InvalidIndex`, reported at the stored offset and, when the bytes there do not parse, with the XML rule they break. Text or broken markup there was reported as `InvalidXml`, and another element as `InvalidStructure`, as though the document were malformed.
- **Embedded index search:** looking for `indexListOffset` in the last `tail_bytes` of a file takes a bounded number of steps, eight for each byte searched, shared by every candidate it checks or parses. A tail built of candidates that each made the reader scan the rest of it cost the square of its size; such a tail ends the search with `MissingIndex`, and `.rebuild` still reads the file. Names that only resemble the tag are each passed once.
- **Retained array text:** when an array's Base64 text outgrows the room reserved for it (its declared `encodedLength`, at most 2 MiB), its buffer grows without leaving a copy behind where the allocator can extend or move the record's memory, as Zig's page-based allocators do on Linux. It was copied to a larger buffer each time, and every outgrown copy stayed in the record's memory until the next record, up to twice the final buffer in all.
- **MGF limit reports:** a `header_bytes` or `block_bytes` failure names the line that passed the limit, by its own number and offset, whatever the input reader's buffer size. A line that arrived across buffer refills was reported as the line after it.
- **Compressors:** `zlib.Compressor.finishWriter` returns `InvalidState` for a stream begun by `start`, which stays open for `finish`, as `zstd.Compressor.finishWriter` does. It ended the stream instead and reported success, which left `finish` to fail.
- **Writing:** a `schemaLocation` attribute given by its local name and the XML Schema instance namespace makes the writer declare `xsi` on its tag. When an earlier attribute of that tag had already used `xsi` under an inherited binding to another namespace, the declaration silently moved that attribute into the XML Schema instance namespace; the write now fails with `InvalidNamespace`.
- **mzML 1.0 metadata:** `Record.polarity` and `Record.representation` read their flags from the spectrum, its `spectrumDescription`, or the description's `scan`, each of which the 1.0 schema allows; declarations in more than one of them must agree (`ConflictingParameter`). Polarity was read only from the scan and the centroid or profile flag only from the description, so a file that placed either elsewhere returned null.
- **MGF diagnostics:** a file read of `mgf.IndexedReader` that is cancelled reports `canceled` (ZMZ0028), and `FailedState` reports `invalid_state` (ZMZ0014), as in mzML; both reported `io_failed`.
- **MGF limits:** `Reader.init` refuses a `line_bytes` above 1 GiB with `InvalidOptions`; a longer line could overflow the number parser's exponent count.
- **MGF index:** `index_bytes` charges each distinct title its stored bytes, 16 bytes for its hash and share of the map, and 4 for its block, as mzML's index charges an ID; it charged the title's length and 4, so an index of many titles could pass its budget by about a fifth.
- **Vocabulary:** `Vocabulary.parseObo` bounds the ancestor sets it builds (16,777,216 entries in all, and 67,108,864 entries copied while building them; `TooLarge` past either) and the relation kinds it keeps (255, as for subsets; `InvalidObo` past that). A small file with a deep `is_a` chain could make it build ancestor sets quadratic in the chain's length, and many distinct relation kinds made it scan quadratically. Real vocabularies are far below these bounds.
- **Reading:** retained array text is still reserved from its declared `encodedLength` (up to 2 MiB an array), but what a record leaves unused of those reservations now counts against the room its later arrays may reserve, so arrays that declare far more text than they hold cannot make one record reserve past `record_bytes`. Which records pass the limit does not change.
- **Vocabulary history:** a term a release adds already obsolete is recorded as obsolete since that release, so `Term.obsoleteSince` answers for it. In the bundled PSI-MS this is `PEFF:0000014`, now obsolete since 4.0.19; terms obsolete before the first recorded release still return null.
- **MGF:** `Writer.copy` leaves out the byte-order mark of a part that began its input when something was written before it, such as a filter's own header. Copied after other output, the mark sat mid-file, where readers take it as text, and the copied block no longer read back.

## [0.2.0] - 2026-12-02

A feature release: MGF peak lists in a new `zmz.mgf` namespace, faster mzML reading and lower memory, control over reading and writing that apps asked for, and fixes across the library, one of them a lookup defect present since 0.1.0. The API changes listed below can break code; each says what to change.

### Added

- **MGF:** `zmz.mgf` reads and writes MGF (Mascot Generic Format) peak lists.
  - `mgf.Reader` streams a file's header, blocks, and trailer, keeping every line as written, so a file copied part by part is unchanged byte for byte. Memory is bounded by the largest block, not the file.
  - Values are read only when asked for: precursors (`PEPMASS`, several per block), charges in every spelling tools write (`2+`, `-2-`, `2+ and 3+`, `2+,3+`), retention times and scans as values and ranges, titles, and peaks with optional fragment charges. A value that does not parse fails alone, with a diagnostic naming its line; the rest of the file still reads.
  - LF, CR LF, and lone CR line endings, a UTF-8 byte-order mark, and lines of any kind between blocks are read; UTF-16 and UTF-32 input is refused with `UnsupportedEncoding` instead of misread.
  - `mgf.Writer` writes params before peaks, charges as `N+` and `N-`, and numbers as the shortest decimal that reads back to the same value; a key or value that would read back differently is refused. `copy` writes a part the reader kept, unchanged.
  - `mgf.IndexedReader` finds blocks by position or title, without reading the file again.
  - `zig build check-mgf` reads real MGF files end to end, and `zig build bench` times MGF reading, writing, and lookup.
- **Reading:**
  - The `select_record` callback sees the record's children read before its array list, such as its precursors, so a record can be chosen on them.
  - `DecodedArrays.Array.text` gives each decoded array's Base64 text counts (`text_bytes`, `significant_bytes`, `decoded_bytes`).
- **Writing:** `Writer.ArrayPayload.stream` and `Builder.prepareStreamArray` write an array the caller never holds whole: the writer pulls its values in pieces while it writes. Uncompressed streams work on any output, zlib streams on file output.
- **Shared modules:** `zmz.cv`, `zmz.base64`, `zmz.zlib`, `zmz.numpress`, `zmz.arrays`, and `zmz.sha1` are reachable at the package root as well, the same modules as under `zmz.mzml`.

### Changed

- **Speed and memory:** mzML reading is faster and uses less memory. Skipped binary text is no longer copied, retained text is reserved once, long text runs are scanned 32 bytes a step on AVX2 CPUs, entities in start tags stay on the fast path, and an outlier record's memory is released after it. The speed work changes no decoded value, event, or written byte. Against 0.1.1 on the same real files, metadata reads run 1.5% to 37% fewer instructions (up to 24% less time), full decodes 1.5% to 4% fewer, copies 3.5% to 6% fewer, and indexed lookup 3% fewer; reading XML events is within about 4% either way. The heap a copy holds falls from 4.9 MiB to 1.8 MiB on one of these files.
- **Breaking:**
  - `DecodedArrays.Array` has a new field, `text`, so positional struct literals of it must name their fields.
  - `Writer.ArrayPayload` has a new member, `stream`; `Writer.Error` has `SourceFailed`; `Diagnostic.Id` has `source_failed` (ZMZ0031); `Diagnostic.SizeUnit` has `values`. An exhaustive `switch` over any of them needs a new prong.
  - Decoded arrays count their storage in whole words against `record_array_bytes`, so a record whose arrays come within a few bytes of the limit may now be refused with `LimitExceeded`.
- **Writing:** the writer refuses three things it used to write:
  - a payload whose number of values differs from its array's `arrayLength` (or the record's `defaultArrayLength`), with `CountMismatch` before the record's first byte, since the file would not decode;
  - retained XML that would be a record of the open list, such as a `<spectrum>` written as an `.xml` item inside a spectrum list, with `InvalidStructure`, since it would be missing from the list's count and the index;
  - more parameters than `Limits.nodes` allows: parameters now count as elements, as the limit always said.
- **Dependencies and data:**
  - zlib goes through zipir 0.5.0 (was 0.3.1). Decoded bytes are unchanged. Compressed bytes are the same at the `fast` preset and differ at `even` and `dense`; both decode to the same values. `NOTICE` carries zipir's notices.
  - The bundled PSI-MS tables are 4.2.18 (were 4.2.17), which `cv.Resolver.BUNDLED` reports.
- **Building and testing:** `zig build test` runs the example, tool, and benchmark tests in Debug only, where their logic is checked, and the library suites in every mode; `-Dtest-filter=TEXT` (repeatable) runs only the tests whose names contain one of the texts.
- **Diagnostics:** the descriptions of `ambiguous_id` ("ID names more than one record") and `xml_encoding_unavailable` ("character encoding is not supported") no longer name mzML, since the IDs are shared with MGF. The numbers are unchanged.

### Fixed

- **Indexed lookup:** an ID was stored wrongly when the ID before it had the same length, differed first at a digit, and had other bytes later in that digit run (`9355`, then `5.a6`), so looking it up returned nothing (and Debug builds panicked). The index the writer and `IndexedReader` keep was affected since 0.1.0.
- **Indexed lookup:** an embedded index that lists no spectrum of a file that has spectra is `InvalidIndex`, not `InvalidStructure`.
- **Indexed lookup:** after a lookup of a record that redeclares a namespace prefix, the outer binding it hid stayed hidden in later lookups; it is restored.
- **`Events`:** with `skip_whitespace_text`, whitespace that a character reference continues (`<a> &amp;</a>`) was dropped with the rest of a whitespace-only run; it is kept as text.
- **`Writer`:** a value stream built without `Builder.prepareStreamArray` is checked for an unexpected fixed point, as the builder checks it.
- **Decoded arrays:** the storage kept for reuse between records could grow past `record_array_bytes` when a large array moved to a new position in every record; it now stays within the limit.
- **Build:** zmz builds in a program that also depends on another package whose generated build options match zmz's byte for byte.

## [0.1.1] - 2026-11-23

A maintenance release: zlib arrays decode faster through zipir 0.3.1, and the bundled PSI-MS tables move to 4.2.17. No API changes; decoded values and written bytes are the same as in 0.1.0, except for the two changes below that a caller can observe.

### Changed

- **Binary arrays:**
  - zlib goes through zipir 0.3.1 (was 0.2.1), which decodes faster, most of all for the few-KiB streams of mzML arrays. Decoded and compressed bytes are unchanged.
  - A zlib stream whose dynamic block declares more than 30 distance codes is now `InvalidData`, as zlib, zlib-ng, and GNU gzip treat it; it used to decode when the extra codes were unused. No zlib-based writer produces such a stream.
- **Vocabulary:**
  - The bundled PSI-MS tables are 4.2.17 (were 4.2.5); the Unit Ontology stays at 2026-10-12. `cv.Resolver.BUNDLED` reports the new version, so a writer that copies it into a `cv` declaration now writes `4.2.17`.
- **Notices:** zipir's decoder derives from libdeflate, so `NOTICE` carries libdeflate's MIT notice.

### Fixed

- `zmz-bench run meta FILE` reads files that hold chromatograms; it failed with `UnexpectedElement` on them.

## [0.1.0] - 2026-10-13

The first release of zmz, a Zig library for mass-spectrometry data, starting with mzML. It streams mzML of any size in flat memory, looks records up by ID or position, decodes and encodes the standard binary-array encodings, and writes plain or indexed mzML, with optional PSI-MS and Unit Ontology lookup. It needs Zig 0.16.0 and nothing else. Not supported yet: whole-file gzip (planned for 0.2.0), Zstandard-compressed arrays, pre-release mzML drafts, and formats other than mzML.

### Added

- **Reading:**
  - `StreamReader` reads mzML forward to the end of the file: the header, then every spectrum and chromatogram. Records borrow from the reader until the next read; `owned` copies keep them as long as you need.
  - `nextDecodedRecord` decodes arrays while it reads, into reusable `DecodedArrays` buffers. `array_selector` and `select_record` decode only the arrays and records you choose. Memory stays flat as files grow.
  - `nextItem` returns the XML between records too, so a file can be copied whole.
  - `Events` exposes every XML event with its source offsets, for tools that work on the raw structure.
  - Reads the mzML 1.1 namespace (1.1.0 and 1.1.1) and the original 1.0.0 namespace, in UTF-8, UTF-16, or declared ISO-8859-1. DTDs and external entities are rejected.
- **Indexed access:**
  - `IndexedReader` opens the embedded `indexedmzML` index or rebuilds one by scanning, then fetches records by ID or by position, with or without decoding their arrays. IDs are stored compactly, so large indexes stay small.
- **Writing:**
  - `Writer` writes plain mzML to any `std.Io.Writer`, indexed mzML with its offsets and SHA-1 checksum, or a file whose unknown counts and lengths are patched in place afterwards.
  - Arrays are encoded while they are written; on file output no buffer holds a whole compressed array.
  - Rewriting keeps every attribute, parameter, and unfamiliar XML element it read. Output is deterministic.
- **Construction:**
  - `Builder` builds headers, records, lists, and arrays from your values, checked against the mzML structure and bounded by its limits. `reencoding` writes a file's arrays in other encodings and keeps the rest of its metadata.
- **Binary arrays:**
  - Decodes and encodes 32- and 64-bit floats and integers with no compression, zlib, or MS-Numpress Linear, PIC, and SLOF, alone or with zlib. zlib comes from zipir, with the presets `fast`, `even`, and `dense`. Numpress bytes match the C++ ms-numpress reference wherever its input is valid.
  - Base64 uses AVX2, SHA-1 the SHA extensions, and zlib decoding an x86-64-v3 build, each chosen at run time when the CPU has them. `-Dkernel-backend=portable` leaves CPU-specific code out.
  - Refuses encodings it does not implement (16-bit floats, Zstandard, truncation, coordinate grids, and null-terminated text) with `UnsupportedEncoding` instead of misreading them.
- **Metadata:**
  - Keeps every `cvParam`, `userParam`, and referenceable parameter group as written, with absent and empty values kept apart. Groups expand on request.
  - Reads scientific fields directly: MS level, polarity, centroid or profile, scan start time, precursors, selected ions, isolation windows, and arrays by role.
- **Vocabulary:**
  - `cv.Resolver` checks parameters against bundled PSI-MS 4.2.5 and Unit Ontology 2026-10-12 tables: names, obsolete terms, allowed units, numeric quantities, and declared versions back to PSI-MS 3.80 and the Unit Ontology's 2011 releases.
  - `cv.Vocabulary` gives each term's name, definition, synonyms, relations, ancestry (`isA`), value types, subsets, and release history. A program links only the tables it uses.
  - `Vocabulary.parseObo` loads a newer PSI-MS release, or another OBO file, at run time.
- **Errors and safety:**
  - Every failure returns a named error, and `Diagnostic` saves where it happened: the operation, element, record, offset, and limit involved. Readers and writers keep their first failure.
  - Limits bound memory and work on untrusted input, and no input reaches undefined behavior, in ReleaseFast too. Fuzz targets and allocation-failure sweeps check the parsers.
- **Tools and examples:**
  - Five example programs (`zig build examples`): streamed reading, selected decoding, indexed access, writing, and rewriting.
  - `zig build check-mzml` reads, decodes, and index-checks real files.
  - `zig build bench` times reading, decoding, lookup, copying, and writing on generated data, with nothing to download.
- **Platforms:**
  - Zig 0.16.0 with no libc dependency, tested on x86_64 and aarch64 Linux and on aarch64 macOS. Big-endian targets are refused at build time.
  - `zmz.version` reports the package version that `build.zig.zon` declares.

[Unreleased]: https://github.com/eneskemalergin/zmz/compare/v0.5.0...HEAD
[0.5.0]: https://github.com/eneskemalergin/zmz/releases/tag/v0.5.0
[0.4.0]: https://github.com/eneskemalergin/zmz/releases/tag/v0.4.0
[0.3.0]: https://github.com/eneskemalergin/zmz/compare/v0.2.0...776b13d1f63f2975a5a599076dbe834b2c7ded98
[0.2.0]: https://github.com/eneskemalergin/zmz/releases/tag/v0.2.0
[0.1.1]: https://github.com/eneskemalergin/zmz/releases/tag/v0.1.1
[0.1.0]: https://github.com/eneskemalergin/zmz/releases/tag/v0.1.0
