-- workload: rollback_delete_tx_metadata
-- kind: write
-- params: rollback_from_tx_id
-- origin: db-sync rollback path: DELETE ... WHERE id >= $1 (see docs/long-running-queries-notes.md).
-- WRITE workload: only runs on targets named with --write-target, and only on a disposable copy.
-- Executed inside BEGIN ... ROLLBACK by the harness.

DELETE FROM public.tx_metadata WHERE tx_id >= (:'rollback_from_tx_id')::bigint;
