# Upgrading db-sync on a partitioned database

*Stub. To be written in plan.md phase 5.* Outline:

1. Read the release notes and diff `schema/migration-*.sql` between the tested and the target version.
2. Does any new migration touch a partitioned table (`ALTER TABLE`, new PK/unique, new FK, `CREATE INDEX`)?
3. Test on a restored copy: `partitionctl preflight`, start new db-sync, let it migrate, `partitionctl verify`.
4. Roll back procedure for the db-sync binary and the schema.
5. Add the new version to `compat/tested-versions.tsv`.
