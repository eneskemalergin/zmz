# mzML in brief

A mass spectrometer weighs ions. For as long as a sample flows into it, it takes one spectrum after another, each a list of pairs: the mass-to-charge ratio at which ions arrived, **m/z**, and how many arrived there, the **intensity**. mzML is the XML format that holds such a run, defined by the [HUPO Proteomics Standards Initiative](https://www.psidev.info/mzML).

## A run is a sequence of spectra

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/run-spectra-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/run-spectra-light.png">
    <img alt="Two real spectra. The MS1 spectrum shows all ions, with a window marked at m/z 810.79. A close-up of that window shows four isotope peaks 0.50 apart. The MS2 spectrum below shows the fragments of that ion." src="assets/run-spectra-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> Scans 1 and 3 of ProteoWizard's <code>small.pwiz.1.1.mzML</code>. The instrument surveys everything, picks one ion, and records what it breaks into; mzML keeps the link from the second spectrum to the ion it came from.</sub></p>

- An **MS1** spectrum surveys every ion arriving at that moment. An **MS2** spectrum holds the fragments of a few of them, chosen by an **isolation window** around one m/z. The ion that was chosen is the **precursor**. The number is the **MS level**, and higher levels fragment fragments.
- A **profile** spectrum stores the measured curve: scan 1 above has 19,914 points. A **centroid** spectrum stores one point for each peak. The same file often holds both, as this one does.
- The isotopes of an ion of charge 2 lie half a unit apart, since m/z divides the mass by the charge. The file may state the charge; zmz never works it out.
- A **chromatogram** follows one quantity over the whole run instead, most often the total ion current (`tic`): pairs of time and intensity.

zmz reads what the file says about all of this and computes none of it. It picks no peaks, assigns no charges, and converts no units.

## The shape of the file

```mermaid
flowchart LR
    idx["indexedmzML<br/>(optional)"]:::opt --> doc[mzML]
    idx --> off["indexList, offset,<br/>checksum"]:::opt
    doc --> head["the header:<br/>cvList, instruments,<br/>software, groups"]
    doc --> run["run"]
    run --> spec["spectrumList:<br/>spectrum, ..."]:::rec
    run --> chrom["chromatogramList:<br/>chromatogram, ..."]:::rec
    classDef opt stroke:#8b949e,stroke-width:1.5px,stroke-dasharray:4 3
    classDef rec stroke:#2f81f7,stroke-width:2px
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 2.</b> An mzML document. Blue holds the measured data, nearly all of a real file's bytes; dashed parts exist only in an indexed file.</sub></p>

zmz has two words for this. Everything before the first spectrum is the **header**, read once. Each spectrum or chromatogram is a **record**: the unit you read, look up, copy, and write.

## Inside one spectrum

The second spectrum of the [sample file](Getting-started#3-run-it), shortened by leaving parameters out or naming them in a comment, and what zmz calls each part:

```xml
<spectrum index="1" id="scan=20" defaultArrayLength="10">
  <referenceableParamGroupRef ref="CommonMS2SpectrumParams"/>
  <cvParam cvRef="MS" accession="MS:1000511" name="ms level" value="2"/>
  <cvParam cvRef="MS" accession="MS:1000128" name="profile spectrum" value=""/>
  <scanList count="1">
    <scan>
      <cvParam cvRef="MS" accession="MS:1000016" name="scan start time" value="5.9904999999999999" unitAccession="UO:0000031" unitName="minute"/>
    </scan>
  </scanList>
  <precursorList count="1">
    <precursor spectrumRef="scan=19">
      <isolationWindow><!-- target 445.3, offsets 0.5 and 0.5 --></isolationWindow>
      <selectedIonList count="1">
        <selectedIon><!-- m/z 445.34, charge 2 --></selectedIon>
      </selectedIonList>
    </precursor>
  </precursorList>
  <binaryDataArrayList count="2">
    <binaryDataArray><!-- 64-bit float, no compression, m/z array -->
      <binary>AAAAAAAAAAAAAAAAAAAAQAAAAAAAABBA...</binary>
    </binaryDataArray>
    <binaryDataArray><!-- 64-bit float, no compression, intensity array -->
      <binary>AAAAAAAANEAAAAAAAAAyQAAAAAAAADBA...</binary>
    </binaryDataArray>
  </binaryDataArrayList>
</spectrum>
```

| In the file          | In zmz                          |
| -------------------- | ------------------------------- |
| `id`                 | `record.id`                     |
| `index`              | `record.index`                  |
| `defaultArrayLength` | `record.default_array_length`   |
| `ms level`           | `record.msLevel(groups)`        |
| `profile spectrum`   | `record.representation(groups)` |
| `scan`               | `record.scans()`                |
| `scan start time`    | `scan.scanStartTime(groups)`    |
| `precursor`          | `record.precursors()`           |
| `selectedIon`        | `precursor.selectedIons()`      |
| `binaryDataArray`    | `record.binaryArrays()`         |
| its numbers          | `arrays.get(i)`                 |
| any other `cvParam`  | `node.parameter(...)`           |

- An `id` is text in whatever form the instrument vendor uses. In this file most look like `scan=20`, and one is `sample=1 period=1 cycle=22 experiment=1`. Compare IDs whole; do not cut a scan number out of them unless you know the producer.
- `arrays` is a `DecodedArrays`, which holds a record's numbers once they are decoded. `node.parameter(groups, accession)` finds any other term on the node that carries it.
- `groups` is `header.groups`. The `referenceableParamGroupRef` above stands for two parameters. The header defines them once, all MS2 spectra share them, and each helper looks through the reference.

## Parameters carry the meaning

mzML says almost nothing in element names. That a spectrum is MS2, or a number a time in minutes, is said by parameters:

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/parameter-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/parameter-light.png">
    <img alt="A cvParam element taken apart: accession MS:1000016 is the term, name is its label for people, value 5.9905 is the value as text, unitAccession UO:0000031 is the unit's term, and unitName is its label." src="assets/parameter-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 3.</b> One parameter of the spectrum above. Programs compare the amber parts, the accessions; the grey names are labels, and files carry old ones: this sample has four that PSI-MS has since changed.</sub></p>

- A **`cvParam`** names a term of a controlled vocabulary by its **accession**. The terms come from [PSI-MS](https://github.com/HUPO-PSI/psi-ms-CV), and units from the [Unit Ontology](https://github.com/bio-ontology-research-group/unit-ontology).
- A **`userParam`** is a free name and value, for what no vocabulary covers.
- A **`referenceableParamGroupRef`** stands for the parameters of a group in the header.

The unit is part of the value. In the sample file, two spectra give a start time in minutes, one gives none, and the fourth gives 42.05 **seconds**. [Metadata and parameters](Metadata-and-parameters) shows how to read both safely.

## The numbers are text, and often compressed

A spectrum's peaks are two `binaryDataArray` elements, the m/z values and the intensities, in the same order. Each says by parameters how its numbers were stored, and holds them as Base64 text. On the way they may have been transformed by MS-Numpress, or compressed by zlib or Zstandard. zmz undoes all of it as it reads; [Binary arrays](Binary-arrays) follows one array through each step.

## An index makes it searchable

A plain mzML file has to be read from the start to find a spectrum. **indexedmzML** wraps the document and appends a table: the byte offset of every spectrum and chromatogram by ID, the offset of the table itself, and a SHA-1 checksum. With it, a reader jumps straight to `scan=20`. [Indexed access](Indexed-access) draws where each record of the sample file lies, and what a lookup reads.

## Versions, and two neighbours

mzML 1.1 is the current version, and 1.0 files are still in archives; zmz reads and writes both ([Versions and compatibility](Versions-and-compatibility)). Two other formats have pages of their own. [MGF](MGF) is a plain-text list of peaks that search engines read. [imzML](imzML) is mzML for images: one spectrum for each pixel, with the numbers in a second file.
