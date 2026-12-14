# Resource format (`.ember`)

**Source:** `src/engine/assets/resource.zig` · **Plan:** `PLAN_EDITOR_SHADERS_BLUEPRINTS.md` F1

Ember's own text resource format — the equivalent of Godot's `.tres`, designed
here rather than borrowed: one canonical grammar for every non-scene resource
(`Material`, `Shader`, `Blueprint`, `Curve`), diffable in git and round-tripping
bit-exact through the encoder.

## Shape

```
; Ember Resource 1
uid     = "asset_0123456789abcdef"
type    = "Material"
version = 1
deps    = ["res://shaders/dissolve.wgsl"]
shader  = "res://shaders/dissolve.wgsl"
params  = { threshold = 0.35, edge_color = (1.0, 0.55, 0.1, 1.0), curve = Curve { points = [(0.0, 0.0)] } }
```

- **Header (fixed order when encoding).** `uid` is the asset-registry GUID —
  identity lives in the file, so renaming the file does not break references.
  `type` must be one of `known_types` (`Material`, `Shader`, `Blueprint`,
  `Curve`, `Data`); an unknown type is a parse diagnostic, never a silent blob.
  `Data` documents are gameplay records reached from Lua via `data.get`
  (see [`data-resources.md`](data-resources.md)).
  `deps` lists `res://` paths the resource needs (hot-reload cascades through
  the asset registry's dependency graph).
- **Values.** Strings (escapes `\" \\ \n \t`), integers, floats, booleans,
  vectors `(x, y, …)`, arrays `[…]`, tables `{ … }` and typed tables
  `Curve { … }`. Duplicate fields are an error.
- **Floats round-trip.** Encoding uses Zig's shortest round-tripping float
  formatter and appends `.0` when the shortest form has no `.`/`e`, so a
  float can never be re-read as an integer. `parse(encode(parse(x)))`
  re-encodes byte-identical — the same contract `.zson` documents carry.

## Errors

`resource.parse` fills a `Diag` (1-based line + message) on
`error.InvalidResource`; missing header fields, unknown types, duplicate
fields and unterminated strings are all diagnostics. The importer
(`assets/import.zig`, `Format.ember`) detects the format by its
`; Ember Resource` banner — by content, not extension, like every format —
and refuses an invalid document at import instead of at load.

## Scenes stay `.zson`

Scenes and prefabs keep the bit-exact `.zson` document format (M1); `.ember`
covers resources that are not entity documents. Both travel in `.pak`
exports unchanged (the pack format is byte-oriented).

See also: [`shader-materials.md`](shader-materials.md), [`weaves.md`](weaves.md),
[`asset-pipeline.md`](asset-pipeline.md).
