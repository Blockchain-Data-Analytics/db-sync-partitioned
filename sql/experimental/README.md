# Experimental

Scripts for tables that are **not** partitioned in the reference deployment and are not covered by the tools yet.

- `datum_p.sql`: draft partitioning of `datum` by its own `id`. The draft's analysis found most access paths join via
  `datum.id` (e.g. `inline_datum_id`), but `datum` also relates to `tx` through `tx_id`; partitioning by `tx_id` would
  need the same composite-key treatment as `tx_metadata` (primary key `(tx_id, id)`). Which key to use is undecided.
  Not tested in production; do not run. (The draft's comments reference a private repository and are to be scrubbed.)

`block` is deliberately not partitioned: it is small enough that partitioning adds cost without a benefit.
