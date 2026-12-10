-- workload: recent_blocks_tx
-- kind: read
-- params: window
-- origin: "hot window" scan: tx and fees for blocks in a recent time window.

WITH bounds AS (
  SELECT now() - (:'window')::interval AS after_ts
),
block_bounds AS (
  SELECT (SELECT b.id FROM public.block b, bounds WHERE b.time >= bounds.after_ts ORDER BY b.time ASC LIMIT 1) AS min_block_id
)
SELECT count(*) AS tx_count, sum(tx.fee) AS fees
FROM public.tx tx, block_bounds bb
WHERE tx.block_id >= bb.min_block_id;
