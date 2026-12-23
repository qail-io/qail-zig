# Changelog

QAIL Zig now tracks its own release notes separately from qail.rs.

## Current Highlights (`v0.9.1`, `2026-12-24`)

- **Install fix:** projects can add qail-zig with `zig fetch --save` on Zig 0.16. The package listed pg.zig, whose build script does not compile there; qail-zig now has no package dependencies.
- The quick starts compile on Zig 0.16.
- `create_sequence` writes its options, such as `start 1000`, instead of dropping or refusing them.
- `alter_sequence` writes `ALTER SEQUENCE`; its options are checked before anything is written.
- `OnConflict.where_conditions` adds a `WHERE` to `DO UPDATE SET`.

## `v0.9.0` Highlights (`2026-06-22`)

- **Breaking:** public raw SQL inputs, cursor SQL helpers, trusted/raw compatibility helpers, and data-safety raw helpers are hidden from the public API.
- **Breaking:** public driver execution and public transpilation fail closed for raw commands and nested raw escape hatches.
- The pool constructor is `PgPool.init(allocator, config)` or `PgPool.initUri(allocator, uri)`.
- Branch-management CLI support and codegen tooling were added.
- Migration tracking has unique version generation, full receipt fields, schema adjustments, and precise column nullability handling.
- Analyzer migration-impact scanning tracks Zig-native `QailCmd` builder chains, AST column arrays, join tables, merge sources, and nested source-query builders.
- SQL value formatting and cursor identifier rendering quote string-like values and identifiers defensively.
- Real PostgreSQL CLI matrix remains validated on live DB paths for `exec` (inline/file/json/tx/dry-run), `seed`, `pull`, and `migrate status|plan|up|down`.
- Migration receipt writes include `applied_at`, `sql_down`, conflict-safe insertion, and generated-version retry semantics.
- AST column-definition SQL rendering preserves nullable-by-default columns correctly; `NOT NULL` is emitted only when explicitly requested.
- The Linux `PgDriver.connect` stack-size fix and pipeline failure metadata from `v0.8.1` remain in place.

For the repository changelog, see:

- [`CHANGELOG.md`](https://github.com/qail-io/qail-zig/blob/main/CHANGELOG.md)
