# Vocabulary API

Everything in `zmz.cv`: the types a file's parameters come in, which every program meets, and the vocabularies that explain them, which are optional. Guides: [Metadata and parameters](Metadata-and-parameters), [Vocabulary](Vocabulary).

- Parameters: [`Entry`, `Param`, `Unit`](#parameters), [`EffectiveIterator`](#groups), [number parsing](#values)
- Vocabularies: [`Resolver`](#resolver), [`Vocabulary`](#vocabulary), [`Term`](#term)

## Parameters

A node's `params` is a list of entries, in the order of the file:

<!-- zig: skip interface -->
```zig
pub const Entry = union(enum) {
    group_ref: GroupRef,
    cv: Param,
    user: UserParam,
};
pub const Param = struct {
    cv_ref: ?[]const u8 = null,
    accession: ?Accession = null,
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    unit: Unit = .{},
    xml: ?*const ParameterXml = null,
};
pub const UserParam = struct {
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    value_type: ?[]const u8 = null,
    unit: Unit = .{},
    xml: ?*const ParameterXml = null,
};
pub const Unit = struct {
    cv_ref: ?[]const u8 = null,
    accession: ?Accession = null,
    name: ?[]const u8 = null,
    pub fn isAbsent(self: Unit) bool
    pub fn isComplete(self: Unit) bool
};
pub const GroupRef = struct {
    ref: ?[]const u8 = null,
    xml: ?*const ParameterXml = null,
    position: ?usize = null,
};
pub const Group = struct {
    id: []const u8,
    entries: []const Entry,
};
pub const Accession = struct {
    raw: []const u8,
    pub fn curie(self: Accession) ?Curie
    pub fn eql(self: Accession, other: Accession) bool
};
pub const Curie = struct {
    prefix: []const u8,
    local: []const u8,
    pub fn numericLocal(self: Curie, comptime T: type) error{Overflow}!?T
};
pub const Attribute = struct {
    name: []const u8,
    namespace_uri: ?[]const u8 = null,
    value: []const u8,
};
pub const Declaration = struct {
    id: ?[]const u8 = null,
    full_name: ?[]const u8 = null,
    uri: ?[]const u8 = null,
    version: ?[]const u8 = null,
};
pub const ParameterXml = struct {
    pub const Part = union(enum) { text: []const u8, xml: []const u8 };
    attributes: []const Attribute,
    content: []const Part = &.{},
};
```

- **Null is an absent attribute,** and `""` an empty one. Text is as the file has it.
- **`Accession`** holds the whole text: `.{ .raw = "MS:1000511" }`. `curie()` splits it at the first colon, null if there is none.
- **`cv_ref`** is the ID of a declaration in the file's `cvList`, usually `MS` or `UO`.
- **`position`** in a `GroupRef` is a shortcut that readers fill in. Leave it null in one you make.
- **`xml`** is what a file put into the element beyond the standard's attributes: foreign attributes, text, or child elements. It is almost always null.
- **`Unit.isComplete`** says that all three attributes are there, not that they are right.

## Groups

<!-- zig: skip interface -->
```zig
pub const EffectiveIterator = struct {
    entries: []const Entry,
    groups: []const Group,
    pub fn next(self: *EffectiveIterator) ExpansionError!?Entry
};
pub fn findOne(
    entries: []const Entry,
    groups: []const Group,
    accession: Accession,
) ExpansionError!Match
pub const Match = union(enum) { missing, one: Param, repeated };
pub const ExpansionError = error{
    MissingGroup,
    DuplicateGroup,
    NestedGroup,
    ExpansionLimit,
};
pub const EXPANSION_WORK = 1_000_000;
```

- **`EffectiveIterator`** walks a node's parameters with every group reference replaced by the group's own: `var it: cv.EffectiveIterator = .{ .entries = node.params, .groups = header.groups };`. It returns `.cv` and `.user` entries only.
- **`findOne`** is what `node.parameter` is made of. It tells "not there" from "more than once" without an error.

## Values

<!-- zig: skip interface -->
```zig
pub fn parseInteger(comptime T: type, value: ?[]const u8) ValueError!T
pub fn parseFloat(comptime T: type, value: ?[]const u8) ValueError!T
pub fn parseBoolean(value: ?[]const u8) error{ MissingValue, EmptyValue, InvalidValue }!bool
pub const ValueError = error{ MissingValue, EmptyValue, InvalidValue, Overflow };
```

They read the number formats of XML Schema, `INF` and `NaN` included, and trim white space. A comma, a hexadecimal number, or a digit separator is `InvalidValue`.

## Resolver

Says what a parameter means, from the vocabularies its file declares.

<!-- zig: skip interface -->
```zig
pub fn init(declarations: []const cv.Declaration) Resolver
pub fn resolve(self: Resolver, parameter: cv.Param) Error!Parameter
pub fn quantity(
    self: Resolver,
    comptime T: type,
    parameter: cv.Param,
) (cv.ValueError || Error)!Quantity(T)

resources: []const Vocabulary,
declarations: []const cv.Declaration,
bindings: []const Binding = &.{},
known_versions: []const KnownVersion = &.{},
max_work: usize = 100_000,

pub const BUNDLED: []const Vocabulary = &generated_data.RESOURCES;

pub const Parameter = struct {
    source: cv.Param,
    term: Resolution,
    unit: Resolution,
    unit_fields: enum { absent, partial, complete },
    unit_allowed: enum { unresolved, not_declared, allowed, disallowed },
};
pub const Resolution = struct {
    declaration: ?*const cv.Declaration = null,
    resource: ?*const Vocabulary = null,
    match: ?Vocabulary.Match = null,
    version: Version = .unrecognized_resource,
    issues: Issues = .{},
};
pub const Version = enum {
    absent,
    empty,
    exact,
    historical,
    future,
    unrecognized_version,
    unrecognized_resource,
};
pub const Issues = struct {
    missing_reference: bool = false,
    missing_declaration: bool = false,
    unrecognized_resource: bool = false,
    missing_accession: bool = false,
    unknown_accession: bool = false,
    namespace_mismatch: bool = false,
    stale_name: bool = false,
    former_name: bool = false,
    obsolete: bool = false,
    resource_mismatch: bool = false,
    unrecognized_uri: bool = false,
    unrecognized_declaration_name: bool = false,
};
pub const Binding = struct { declaration_id: []const u8, resource_key: []const u8 };
pub const KnownVersion = struct {
    resource_key: []const u8,
    version: []const u8,
    relationship: enum { historical, future },
};
```

- **`init`** takes `try header.cvDeclarations(allocator)` and uses the two bundled vocabularies. It borrows the declarations. The resolver is a plain value: change `resources`, `bindings`, or `max_work` on it as you like.
- **`resolve`** answers for the term and for its unit. What a file gets wrong is a flag in `issues`, and an error only means that the question itself has no single answer. `match` is null for an accession the vocabulary does not have, and also when the file refers to a vocabulary that the resolver does not have, with `issues.unrecognized_resource`.
- **`Quantity(T)`** is `.value`, not converted, with `.parameter`, the same as `resolve` returns.
- **`unit_allowed`** is `not_declared` when the vocabulary lists no unit for the term, which forbids none.
- **`BUNDLED[0]`** is PSI-MS, key `psi-ms`, and **`BUNDLED[1]`** the Unit Ontology, key `uo`.
- **`bindings`** ties a declaration's ID to a vocabulary's key, for files whose declaration names neither.

## Vocabulary

One vocabulary: a bundled one, or one you parsed.

<!-- zig: skip interface -->
```zig
pub fn lookup(self: *const Vocabulary, accession: []const u8) ?Match
pub fn isA(
    self: *const Vocabulary,
    child: []const u8,
    parent: []const u8,
) error{UnknownTerm}!bool
pub fn valueTypes(
    self: *const Vocabulary,
    accession: []const u8,
    output: [][]const u8,
    max_work: usize,
) GraphError![][]const u8
pub fn count(self: *const Vocabulary) usize
pub fn term(self: *const Vocabulary, index: usize) Term
pub fn header(self: *const Vocabulary, index: usize) ?Field
pub fn releases(self: *const Vocabulary) Strings
pub fn findRelease(self: *const Vocabulary, version: []const u8) ?usize
pub fn parseObo(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    identity: Identity,
) ParseError!*Owned

pub const Match = struct { term: Term, alternate_id: bool };
pub const Field = struct { tag: []const u8, value: []const u8 };
pub const Owned = struct {
    vocabulary: Vocabulary,
    pub fn deinit(self: *Owned) void
};
pub const Strings = struct {
    pub fn count(self: Strings) usize
    pub fn get(self: Strings, index: usize) []const u8
};
pub const Identity = struct {
    key: []const u8,
    version: []const u8,
    namespace: []const u8,
    full_name: []const u8 = "",
    uri: []const u8 = "",
    source_version: []const u8 = "",
    declaration_uris: []const []const u8 = &.{},
    declaration_names: []const []const u8 = &.{},
};
```

- **`lookup`** finds a term by its accession or by an alternate one, and says which.
- **`isA`** is true for the term itself and for everything above it.
- **`valueTypes`** follows `has_value_type` from a term to the types its value may have, such as `xsd:float`, and fills `output` with them.
- **`count`** and **`term(i)`** walk all terms in the order of their accessions.
- **`parseObo`** reads an OBO file of up to 32 MiB. It borrows the strings of `identity`, which must outlive the result, and copies the rest. Hand `parsed.vocabulary` to a resolver. `namespace` is the prefix of its accessions, such as `IMS`, and `uri`, `declaration_uris`, and the names are how files declare it. A `source_version` that you set must match the file.
- `Identity` has more fields that record where a vocabulary came from: `repository`, `commit`, `path`, `retrieved`, `license`, `attribution`, `sha256`, `artifact_version`, and `counts`. All have defaults.
- The other types in `cv.Vocabulary` (`Core`, `Tiers`, `Lists`, and so on) are the layout of the tables, which only generated code and `parseObo` build.

## Term

<!-- zig: skip interface -->
```zig
pub const Term = struct {
    pub fn id(self: Term) []const u8
    pub fn name(self: Term) []const u8
    pub fn obsolete(self: Term) bool
    pub fn eql(self: Term, other: Term) bool
    pub fn definition(self: Term) ?Text

    pub fn parents(self: Term) TermIterator
    pub fn ancestors(self: Term) TermIterator
    pub fn targets(self: Term, relation: []const u8) Targets
    pub fn relationships(self: Term) Relationships

    pub fn synonyms(self: Term) TextIterator
    pub fn xrefs(self: Term) TextIterator
    pub fn alternateIds(self: Term) StringIterator
    pub fn replacedBy(self: Term) StringIterator
    pub fn consider(self: Term) StringIterator
    pub fn subsets(self: Term) StringIterator
    pub fn inSubset(self: Term, subset: []const u8) bool

    pub fn firstRelease(self: Term) ?[]const u8
    pub fn obsoleteSince(self: Term) ?[]const u8
    pub fn formerNames(self: Term) FormerNames
    pub fn fields(self: Term) FieldIterator
};
pub const Text = struct { value: []const u8, suffix: []const u8 = "" };
pub const Target = struct { id: []const u8, term: ?Term };
pub const Relationship = struct { kind: []const u8, target: Target, modifiers: []const u8 };
```

- Every iterator has a `next()` that returns null at the end, and nothing here allocates. A `TermIterator` gives terms, a `StringIterator` text (`?[]const u8`), and a `TextIterator` a `Text`. A term is valid as long as its vocabulary.
- **`parents`** and **`ancestors`** follow `is_a`. **`targets("has_units")`** lists the units a term may have: `next()` gives their accessions, `nextTarget()` also the terms, null for one the vocabulary does not hold.
- **`firstRelease`** and **`obsoleteSince`** are null for what was so before the first release on record, and in a vocabulary without a history.
- **`formerNames`** gives each earlier name with its `last_release`.
- **`fields`** lists the stanza of an OBO file as written. It is empty for the bundled vocabularies.
