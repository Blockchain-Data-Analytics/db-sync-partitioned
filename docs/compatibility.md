# Compatibility

`compat/tested-versions.tsv` lists the db-sync releases (and their `schema_version`) that the tools have been
run against. `partitionctl preflight` refuses untested versions (exit 3).

Why this is strict: partitioning changes primary keys (the partition key must be part of any unique constraint),
and db-sync relies on `ON CONFLICT`, id-range deletes on rollback, and its own `ALTER TABLE` migrations on startup.
A db-sync upgrade that touches a partitioned table can fail or silently change behaviour.
