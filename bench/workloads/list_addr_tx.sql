-- workload: list_addr_tx
-- kind: read
-- params: address window
-- origin: production API query shape (see docs/benchmarking.md)

WITH bounds AS (
  SELECT COALESCE(NULLIF(NULL, ''::text)::timestamptz, now() - (:'window')::interval) AS after_ts, -- $2
         COALESCE(NULLIF(NULL, ''::text)::timestamptz, now()) AS before_ts -- $3
),
block_bounds AS (
  SELECT
    (SELECT b.id FROM public.block b WHERE b.time >= bnd.after_ts  ORDER BY b.time ASC  LIMIT 1) AS min_block_id,
    (SELECT b.id FROM public.block b WHERE b.time <  bnd.before_ts ORDER BY b.time DESC LIMIT 1) AS max_block_id
  FROM bounds bnd
)
SELECT blocktime, epoch_no, outputs, inputs,
        COUNT(*) OVER() AS total_count
FROM (
SELECT b.time::text AS blocktime, b.epoch_no, (txout.value / 1e6)::double precision AS outputs, 0.0 AS inputs
FROM public.tx_out txout
CROSS JOIN block_bounds bb
JOIN public.tx tx ON tx.id = txout.tx_id
    AND tx.block_id BETWEEN bb.min_block_id AND bb.max_block_id
JOIN public.block b ON b.id = tx.block_id
WHERE txout.address = :'address'
UNION ALL
SELECT b.time::text AS blocktime, b.epoch_no, 0.0 AS outputs, (txout.value / 1e6)::double precision AS inputs
FROM public.tx_out txout
CROSS JOIN block_bounds bb
JOIN public.tx_in txin ON txin.tx_out_id = txout.tx_id AND txin.tx_out_index = txout.index
JOIN public.tx intx ON intx.id = txin.tx_in_id
    AND intx.block_id BETWEEN bb.min_block_id AND bb.max_block_id
JOIN public.block b ON b.id = intx.block_id
WHERE txout.address = :'address') AS query
ORDER BY blocktime
OFFSET 0 LIMIT 100;
