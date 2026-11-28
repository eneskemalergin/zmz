# Built with zmz

zmz exists because I kept writing the same mzML layer for every tool I built. These are the tools that now share it. Each one uses a different slice of the library, which is a decent tour of what it can do.

<p align="center">
  <a href="https://github.com/eneskemalergin/mzValidate"><img src="https://raw.githubusercontent.com/eneskemalergin/mzValidate/main/assets/mzvalidate-icon.svg" alt="mzValidate" width="96"></a>
  &nbsp;&nbsp;
  <a href="https://github.com/eneskemalergin/mzarc"><img src="https://raw.githubusercontent.com/eneskemalergin/mzarc/main/assets/mzarc-icon.svg" alt="mzArc" width="96"></a>
  &nbsp;&nbsp;
  <a href="https://github.com/eneskemalergin/mzDiff"><img src="https://raw.githubusercontent.com/eneskemalergin/mzDiff/main/assets/mzdiff-icon.svg" alt="mzDiff" width="96"></a>
</p>

## mzValidate

[mzValidate](https://github.com/eneskemalergin/mzValidate) validates mzML files: XML syntax, mzML structure, binary integrity, index metadata, vocabulary semantics, and references, mostly in one streaming pass and without building a tree. A validator has to see the document exactly as written, so it works below the mzML model:

- `Events` for every element, attribute, and text run with its source byte offset, which is where each finding's location comes from;
- `model.encodingTerm`, so it classifies array encodings exactly as zmz's readers do;
- `base64`, `zlib`, and `sha1` to check binary payloads and the indexedmzML checksum without decoding into a model.

## mzarc

[mzarc](https://github.com/eneskemalergin/mzarc) is a research codec that compresses mass-spectrometry spectra with domain-specific transforms. It needs the numbers fast and nothing else held in memory:

- `StreamReader` with an array selector, so it decodes only the arrays it archives;
- `DecodedArrays`, reused for the whole file, so a run of any size compresses in flat memory;
- the record helpers and `model.Terms` for the metadata each archived spectrum keeps.

## mzDiff

[mzDiff](https://github.com/eneskemalergin/mzDiff) compares a reference mzML with an output under test and reports every difference that changes what a reader would get, classed by severity. It needs both files' numbers side by side and ignores the bookkeeping two converters never agree on:

- `StreamReader` with `DecodedArrays`, so it compares decoded values, not their Base64 or compression;
- `cv` lookups, so a parameter compares by its term, not by how a file spells its name.

## Not public yet

Three more tools are built on zmz and will be published later:

- **mzBridge** converts Thermo `.raw` files and Bruker timsTOF `.d` directories to indexed mzML. It writes through `Builder` and `Writer`, with each array encoded while it is written.
- **mzVigil**, a DIA extraction engine, and **mzScry**, a DDA search engine, read their runs through `StreamReader` and `DecodedArrays`, with `cv` for the metadata they rely on.

## Add yours

Built something on zmz? Open an issue with a link and a line about what it does, and I'll add it here.
