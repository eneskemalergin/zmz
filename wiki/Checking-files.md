# Checking files

A file looks odd, a program refuses it, or you want to know what a new instrument writes. The repository has four programs for that. Each reads whole files through the library, says what it found, and checks the library against itself on the way.

They are build steps of the source tree and need no other tools:

```sh
git clone https://github.com/eneskemalergin/zmz
cd zmz
zig build check-mzml -Doptimize=ReleaseFast -- FILE.mzML [FILE.mzML ...]
zig build check-mgf -Doptimize=ReleaseFast -- FILE.mgf [FILE.mgf ...]
zig build check-imzml -Doptimize=ReleaseFast -- FILE.imzML [FILE.ibd] [...]
zig build vocabulary -- scan FILE.mzML [FILE.mzML ...]
```

The transcripts below write only the program's name for all that comes before the file. A run exits with status 1 when a file cannot be read to its end.

## mzML

```console
$ check-mzml tiny.pwiz.1.1.mzML
tiny.pwiz.1.1.mzML: records=6 arrays=12 values=130 lookups=3 embedded_index=matches
metadata: scans=4 precursors=2 selected_ions=1 products=1 quantities=10 unresolved_units=1 disallowed_units=0 invalid_fields=0
```

It rebuilds the index from the records, opens the file's own index, and compares the two. Then it reads every record forward, decodes every array, asks each spectrum for its metadata, and compares the first, middle, and last record with their lookups.

- **`embedded_index`** is `matches`, `none` for a file without one, `refused` when the library will not use it, with the reason on standard error, or `skipped` for a `.gz`, where no offset leads into the file.
- **`quantities`** counts the scan times, selected-ion values, and isolation-window values it read. **`unresolved_units`** are those with no unit, or one the bundled vocabularies do not know: here a precursor's peak intensity, which the sample states without one. **`disallowed_units`** are known units that do not belong to their term, such as a scan time in m/z.
- **`invalid_fields`** counts selected-ion and isolation-window values that do not parse. They are counted and passed over. Any other failure stops the file.

A file that broke off, and one that was edited after it was indexed, look like this:

```console
$ head -c 12000 tiny.pwiz.1.1.mzML > cut.mzML
$ check-mzml cut.mzML
index diagnostic: [ZMZ0011] rebuild_index: XML cannot be processed (InvalidXml); stage=xml; input_event=12000; element=scan; spectrum_ordinal=1; xml_rule=unexpected_end
cut.mzML: InvalidXml
$ echo $?
1
$ sed 's/William Pennington/W. Pennington/' tiny.pwiz.1.1.mzML > edited.mzML
$ check-mzml edited.mzML
embedded index refused: [ZMZ0008] open_index: record index or index entry is invalid (InvalidIndex); stage=index; input_event=24498; xml_rule=unexpected_text
edited.mzML: records=6 arrays=12 values=130 lookups=3 embedded_index=refused
metadata: scans=4 precursors=2 selected_ions=1 products=1 quantities=10 unresolved_units=1 disallowed_units=0 invalid_fields=0
```

The first report says where the text ends: byte 12,000, in a `scan` element of the spectrum at position 1. The second file is readable to the end, and only its index is wrong. [Give it a new one](Recipes#give-a-file-an-index).

## MGF

This file has a decimal comma in a precursor:

<!-- file: comma.mgf -->
```text
BEGIN IONS
TITLE=first
PEPMASS=445,12
CHARGE=2+
120.08 3400
175.11 9100 1+
END IONS
```

```console
$ check-mgf comma.mgf
comma.mgf: blocks=1 peaks=2 lookups=1 copy=exact
values: titles=1 precursors=0 charges=1 retention_times=0 scans=0 invalid_values=1 fragment_charges=1 unread_third_columns=0
first invalid value: [ZMZ0013] interpret: value cannot be interpreted (InvalidValue); line=3; input_byte=23; field=pepmass
```

`copy=exact` says that the file, read and written back, is the same byte for byte. A value that does not parse is counted, and the first one is shown with its line. `fragment_charges` counts the peaks with a charge in their third column, and `unread_third_columns` the blocks whose third column holds something else, such as an annotation.

## imzML

Name the document. Its binary file is looked for beside it, under the same name with `.ibd`, unless the next argument is one:

```console
$ check-imzml Example_Continuous.imzML
Example_Continuous.imzML: spectra=9 chromatograms=0 arrays=18 values=151182 lookups=3 uuid=matches mode=continuous mz_places=1 sha1=matches
oddities: no_position=0 outside_declared_counts=0 repeated_positions=0 inline_arrays=0 no_external_data=0 encoded_length_differs=0 overlapping_arrays=0 unused_bytes=0
```

- **`uuid`** is `matches`, `differs`, `absent`, or `guid_order`, which means the same identifier in the byte order of a Windows GUID. **`sha1`**, **`md5`**, or **`sha256`** appears for each checksum the document declares.
- **`mz_places`** is the number of different m/z arrays: one in a continuous pair.
- **`oddities`** are things a reader gets past, though somebody should know: pixels outside the declared image, two spectra at one position, arrays that overlap, bytes that no array covers.

A pair whose UUIDs or checksums do not match is still read to its end, and the exit status is 1.

## Vocabulary

`vocabulary scan` resolves every parameter of a file against the bundled PSI-MS vocabulary and Unit Ontology, and prints a line of JSON for each finding and one for the total:

```console
$ vocabulary scan tiny.pwiz.1.1.mzML | tail -2
{"format_version":3,"kind":"term","resource":"tiny.pwiz.1.1.mzML","accession":"MS:1000615\tProteoWizard","before":null,"after":{"occurrences":1,"unknown":false,"obsolete":false,"stale_name":true,"former_name":false,"unit_disallowed":false}}
{"format_version":3,"kind":"scan","resource":"","accession":"tiny.pwiz.1.1.mzML","before":null,"after":{"records":6,"parameters":124,"resolved":124,"missing_references":0,"unknown_resources":0,"unknown_accessions":0,"stale_names":4,"former_names":0,"obsolete":0,"units":42,"resolved_units":42,"partial_units":0,"disallowed_units":0}}
```

The sample carries four names that PSI-MS has since changed. The accessions still say what is meant, so nothing breaks, but a program that searches by name would miss them ([Vocabulary](Vocabulary#check-a-file-against-it)).

## What these do not do

They check that zmz can read a file and reads it consistently. They do not check it against the mzML standard: whether required elements are there, or whether terms stand where the mapping rules want them. [mzValidate](https://github.com/eneskemalergin/mzValidate) does that.

> [!TIP]
> Got a file that zmz reads wrong, or refuses though other tools read it? That is the most useful bug report there is. Run the checker on it and attach the output to an [issue](https://github.com/eneskemalergin/zmz/issues). Even without the file, the diagnostic usually says enough to start.
