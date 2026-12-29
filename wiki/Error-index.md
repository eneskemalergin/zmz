# Error index

An error name says what went wrong, and its group below says whose move it is: the file's, yours, or the machine's. The ID after a name is what a [diagnostic](Errors-and-diagnostics) prints for it, and stays the same between releases. Search this page for the name you got.

- [The document cannot be read](#the-document-cannot-be-read)
- [An array cannot be decoded](#an-array-cannot-be-decoded)
- [A value cannot be interpreted](#a-value-cannot-be-interpreted)
- [An index or a source does not work](#an-index-or-a-source-does-not-work)
- [A limit was reached](#a-limit-was-reached)
- [The call was wrong](#the-call-was-wrong)
- [Writing was refused](#writing-was-refused)
- [A vocabulary cannot be used](#a-vocabulary-cannot-be-used)
- [The system said no](#the-system-said-no)

## The document cannot be read

The file breaks a rule of XML or of mzML's structure. Reading stops there: open the file again after repairing it, or ask for a new export.

- **`DtdForbidden`** (ZMZ0011): the file has a `DOCTYPE`. Often it is a web page, saved in place of the download. zmz refuses every one, since a document type can define entities that blow up or point at other files. No mzML file needs it: delete the line.
- **`InvalidEncoding`** (ZMZ0011): bytes that are not text in the file's encoding, such as Latin-1 letters in a file that says UTF-8, or a declaration that contradicts the file's first bytes. Convert the file, or correct its `encoding`.
- **`InvalidStructure`** (ZMZ0012): well-formed XML whose elements are not where mzML puts them: no `run`, chromatograms before spectra, a second `spectrumList`, two `binary` elements in one array. In MGF, a marker in the wrong place. The [writer](#writing-was-refused) returns it too.
- **`InvalidXml`** (ZMZ0011): not well-formed XML, and the report's `xml_rule` names the rule. `unexpected_end` is a file cut short. `mismatched_end_tag`, `malformed_tag`, and `unknown_entity` (a bare `&`) come from editing or from a faulty writer. `invalid_character` at byte 0 is often a file that is still gzipped ([Gzipped files](Gzipped-files)).
- **`MissingAttribute`** (ZMZ0005): an attribute zmz cannot do without, named in the report: the `id` of a record or a parameter group, an array's length when neither the array nor its record states one, or the `index` of a record you write.
- **`TruncatedSource`** (ZMZ0026): the bytes end before what was asked for: an MGF file that ends inside a block, an imzML array that runs past the binary file, a file that shrank.
- **`UnexpectedEnd`** (ZMZ0011): the document ended where an element still had to come. A file cut short is normally `InvalidXml` with `unexpected_end` instead.
- **`UnsupportedEncoding`** (ZMZ0003): a character encoding other than UTF-8, UTF-16, ISO-8859-1, and US-ASCII, such as windows-1252. Convert the file. MGF returns it for UTF-16, UTF-32, and gzip bytes. For arrays see [below](#an-array-cannot-be-decoded).
- **`UnsupportedVersion`** (ZMZ0011): an XML version other than 1.0. It is about the first line of the file and not about the version of mzML.
- **`WrongNamespace`** (ZMZ0011): the root element is not mzML. The file is something else, such as mzXML, mzData, or mzIdentML, or a draft of mzML from before 1.0.

## An array cannot be decoded

The report gives the record and the array's position. These stop a reader, so to get at the other records, skip arrays with a [selector](Reading#decode-only-what-you-need), read with `nextRecord` and decode each array yourself, or go through an [index](Indexed-access).

- **`ChecksumMismatch`** (ZMZ0010): a compressed array's own check value is wrong, so its bytes are damaged. The same name from `imzml.Ibd.verify` is ZMZ0033: the whole binary file is not the one the document describes.
- **`ConflictingCompression`**, **`ConflictingPrimitive`** (ZMZ0020): the array names two compressions, or two number types.
- **`DecodedSizeMismatch`** (ZMZ0007): the array decodes to more or fewer values than its record declares. The report gives both sizes when it knows them. Usual causes are a wrong `defaultArrayLength`, and an array declared as 64-bit that holds 32-bit numbers.
- **`InvalidCharacter`**, **`InvalidPadding`**, **`NonCanonicalTail`** (ZMZ0006): text that is not Base64: a foreign character, a misplaced `=`, or stray bits after the last byte.
- **`InvalidData`** (ZMZ0010): bytes that the declared compression cannot have produced. Often the array is not compressed that way at all.
- **`InvalidFixedPoint`** (ZMZ0010): an MS-Numpress array whose scaling factor is not usable. When writing, it is about [your options](#the-call-was-wrong).
- **`MissingCompression`**, **`MissingPrimitive`** (ZMZ0020): the array does not say how it is compressed, or which number type it holds. mzML requires both, "no compression" included, and zmz does not guess. Only an MS-Numpress array reads without a type, since it always holds 64-bit floats.
- **`TrailingInput`** (ZMZ0010): bytes after the end of the compressed data.
- **`TruncatedInput`** (ZMZ0006 or ZMZ0010): the Base64 text or the compressed data ends too early.
- **`UnsupportedDictionary`** (ZMZ0010): the compressed data needs a dictionary that the file does not carry.
- **`UnsupportedEncoding`** (ZMZ0004): a number type or compression zmz [does not decode](Binary-arrays), such as 16-bit floats, or an imzML array whose numbers lie in the binary file and that was read as mzML: use [`imzml.Reader`](imzML).

## A value cannot be interpreted

Most of these come from the metadata helpers, and are about one value and not the file. They stop nothing: catch them where you ask, and go on ([Metadata and parameters](Metadata-and-parameters#the-rules-behind-every-helper)). In a reader's report they mean that the reader needed the value itself, such as an array's length, and did stop.

- **`ConflictingParameter`** (ZMZ0013): two terms that exclude each other, such as positive and negative scan. The imzML writer returns it when a parameter group already says something else about the pair.
- **`DuplicateGroup`**, **`MissingGroup`**, **`NestedGroup`** (ZMZ0019): a reference to a parameter group that is defined twice, not at all, or itself refers to a group.
- **`EmptyValue`**, **`MissingValue`** (ZMZ0013): the term is there, but its value is empty, or it has none.
- **`InvalidValue`** (ZMZ0013): text that is not the number, the range, or the identifier it should be. In MGF the report names the line. The MGF writer returns it for text that would read back as something else.
- **`Overflow`** (ZMZ0013): a number that does not fit the type you asked for, or a negative one where only positive ones make sense.
- **`RepeatedArray`** (ZMZ0013): two arrays with the role you asked for. Go through `record.arrays(groups)` and choose.
- **`RepeatedParameter`** (ZMZ0013): the same term twice on one node, even with the same value. Go through `node.params` and choose.
- **`UnexpectedElement`** (ZMZ0012): a helper called on the wrong kind of node, such as `msLevel` on a chromatogram. Test `record.node.kind` first.

## An index or a source does not work

- **`AmbiguousId`** (ZMZ0023): the ID names both a spectrum and a chromatogram, or an MGF title names several blocks. Look the record up by position with `at`.
- **`DuplicateId`** (ZMZ0022): two spectra, or two chromatograms, have the same ID, so no index can tell them apart. The file breaks the standard. Read it forward.
- **`InvalidIndex`** (ZMZ0008): an offset in the file's index does not lead to the record it names. Most often somebody edited the file after it was indexed. Open it with `.policy = .rebuild`, or [write it a new index](Recipes#give-a-file-an-index). From a writer it means that a record's `index` attribute is not the next number.
- **`MissingIndex`** (ZMZ0021): plain mzML, or a file whose end is missing or damaged. The remedy is the same.
- **`PairMismatch`** (ZMZ0032): the two files of an [imzML](imzML#what-the-reader-refuses) data set carry different UUIDs, or the document has none.
- **`StaleSource`** (ZMZ0024): the file's size or modification time changed since the index was built. Build it again.
- **`UnsupportedSource`** (ZMZ0025): a pipe, a directory, or a gzip file, none of which can be read at an offset. [Unpack a gzip file first](Gzipped-files#look-records-up).

## A limit was reached

- **`LengthOverflow`** (ZMZ0016): a length that does not fit this machine's integers.
- **`LimitExceeded`** (ZMZ0002): the report names the bound and its maximum: elements that nest too deep, more records than an index can number, an MGF block of 4 GiB, or the limit you set for a gzip file. [Limits and safety](Limits-and-safety#the-fixed-bounds) has them all. When the ID is ZMZ0016, an offset or a size is too large to represent.
- **`OutOfMemory`** (ZMZ0001): the allocator you passed gave no more. With an allocator that has a limit, this is where a file that holds too much stops.

## The call was wrong

Your program, not the file. The fix is in the code.

- **`AlreadyFinished`** (ZMZ0014): `finish` or `update` on a streaming Base64 or MS-Numpress decoder that has finished. Start a new one.
- **`FailedState`** (ZMZ0014): an earlier call on this reader or writer failed, and this one did nothing. Look at the first error: `diagnostic()` still holds it.
- **`InvalidOptions`** (ZMZ0015): options that contradict each other or the call. Common cases:
  - an input reader without a buffer
  - a `null` count without `initFile`, or `initFile` on a file that already holds bytes
  - a `Builder.record` whose arrays are not as long as its `default_length`, or without an ID
  - an array role or a `cvDeclaration` that lacks a required field
  - a streamed array with MS-Numpress or the shuffle, or one with compression on an output other than `initFile`
  - a spectrum with other m/z values in a continuous imzML pair
- **`InvalidState`** (ZMZ0014): a call out of order, such as `beginList` before `writeHeader`. Or a call from inside another call on the same object, from a callback, the allocator, or the sink. Or a prepared array used after its builder was reset.
- **`MissingCompressor`** (ZMZ0015): a compressed pipeline without an encoder or compressor.
- **`MissingFixedPoint`**, **`UnexpectedFixedPoint`**, **`InvalidFixedPoint`** (ZMZ0015): MS-Numpress Linear and SLOF need a `fixed_point`, every other pipeline refuses one, and it must be finite and positive, or 0 for an empty array ([MS-Numpress](MS-Numpress)).
- **`OutputTooSmall`** (ZMZ0017): the slice you passed is shorter than the result.
- **`OverlappingBuffers`** (ZMZ0017): input and output share memory. Use separate buffers.
- **`PayloadNotRetained`** (ZMZ0018): decoding or writing an array whose text was not kept, because the record was read with `.payload = .skip`, by a decoding call, or past a selector. Read it with `nextRecord` or `nextItem`, or give the writer numbers.
- **`ToleranceUnattainable`**: no fixed point keeps these values within the error you asked `linearFixedPointForAbsoluteError` for. Accept a larger error, or store the array with zlib.
- **`TypeMismatch`** (ZMZ0020, writing ZMZ0015): the Zig type does not match the array. Decode into the type the array declares, and MS-Numpress into `f64`.
- **`ValueOutOfRange`** (ZMZ0010): a value that MS-Numpress cannot hold at this fixed point. Lower the fixed point, or choose zlib.

## Writing was refused

The writer keeps to what a reader could read back.

- **`CountMismatch`** (ZMZ0029): more or fewer records than the list declared, values than the array declares, or payloads than the record has arrays. With `initFile`, pass `null` and let the writer count.
- **`DuplicateId`** (ZMZ0022): a second spectrum, or a second chromatogram, with an ID that the index already has. Without an index the writer does not look.
- **`DuplicateAttribute`**, **`InvalidName`**, **`InvalidCharacter`**, **`InvalidNamespace`** (ZMZ0011): metadata that XML cannot hold: an attribute twice, a name with a space, a control character in a value, a prefix without a namespace. (`InvalidCharacter` with ZMZ0006 is about [Base64](#an-array-cannot-be-decoded) instead.)
- **`GroupRewriteRequired`**: a new encoding for an array that takes its old one from a shared parameter group it cannot leave. Use `Builder.reencoding` ([Rewriting files](Rewriting-files#change-the-numbers-or-how-they-are-stored)).
- **`InvalidStructure`** (ZMZ0012): an element where mzML does not allow it, a list opened twice, XML of your own that a reader would take for the run or a list, or a `Node.content` that no longer matches the parameters and children you changed.
- **`SourceFailed`** (ZMZ0031): your own value stream reported a failure. Its cause is in your state.
- **`UnknownAttribute`** (ZMZ0012): an attribute with a `namespace_uri` but no prefix in its name, so the writer cannot say which namespace it belongs to. Name it `prefix:name`, and declare the prefix. An attribute without a namespace is written as it is, whether mzML defines it or not.
- **`WriteFailed`** (ZMZ0009): the sink failed. Ask it for the cause: a `std.Io.File.Writer` keeps it in `err`.

## A vocabulary cannot be used

From `cv.Resolver`, about the declarations of a file and the vocabularies you gave it:

- **`AmbiguousResource`**: two of the resolver's vocabularies answer to one declaration. Bind the declaration to one of them.
- **`ConflictingVersion`**: two `known_versions` entries for one version, or one that calls a recorded release a future one.
- **`DuplicateDeclaration`**: the file's `cvList` has two entries with one ID.
- **`InvalidBinding`**: two bindings for one declaration, or one to a vocabulary that is not there.

From `Vocabulary.parseObo`, about the OBO file:

- **`DuplicateId`**, **`DuplicateField`**, **`MissingField`**: an identifier defined twice, a field given twice, or a required one that is absent.
- **`InvalidObo`**, **`InvalidEscape`**: text that does not follow the format.
- **`MissingTerms`**: a file without terms.
- **`SourceVersionMismatch`**: the file is not the version you said it is.
- **`TooLarge`**: 4 GiB or more, or more ancestors, subsets, or kinds of relation than its tables can number: 2^32 - 1 of the first and 65,536 of the others.
- **`UnsupportedOboVersion`**, **`UnsupportedStanza`**: a format version other than 1.2 and 1.4, or a section other than `[Term]` and `[Typedef]`.

From both and from questions to a vocabulary:

- **`Cycle`**: a term that is its own ancestor.
- **`TraversalLimit`**: a question that needs more steps than you allowed.
- **`UnknownTerm`**: an accession the vocabulary does not have.

## The system said no

- **`Canceled`** (ZMZ0028): the `std.Io` operation was canceled.
- **`ReadFailed`** (ZMZ0027): your input failed. Ask it for the cause: a `std.Io.File.Reader` keeps it in `err`. As ZMZ0034, the gzip file under it is damaged, and the report's error is the cause.
- **File errors** (ZMZ0027) come through from Zig's standard library when an index, an imzML pair, or `initFile` works on a file: `AccessDenied`, `BrokenPipe`, `DeviceBusy`, `DiskQuota`, `FileBusy`, `FileTooBig`, `InputOutput`, `IsDir`, `LockViolation`, `NoDevice`, `NoSpaceLeft`, `NotOpenForReading`, `NotOpenForWriting`, `PermissionDenied`, `Streaming`, `SystemResources`, `Unexpected`, `Unseekable`, and `WouldBlock`. For `NotOpenForReading` from an indexed `initFile`, open the file with `.read = true`.
