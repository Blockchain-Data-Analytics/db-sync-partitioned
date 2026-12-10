-- workload: list_staking_tx
-- kind: read
-- params: stake window
-- origin: production API query shape (see docs/benchmarking.md)

WITH bounds AS (
  SELECT now() - (:'window')::interval AS after_ts,
         now() AS before_ts
),
block_bounds AS (
  SELECT
    (SELECT b.id FROM public.block b WHERE b.time >= bnd.after_ts  ORDER BY b.time ASC  LIMIT 1) AS min_block_id,
    (SELECT b.id FROM public.block b WHERE b.time <  bnd.before_ts ORDER BY b.time DESC LIMIT 1) AS max_block_id
  FROM bounds bnd
),
tx_bounds AS (
  SELECT
    (SELECT MIN(tx.id) FROM public.tx tx WHERE tx.block_id = bb.min_block_id) AS min_tx_id
  FROM block_bounds bb
)
SELECT blocktime, epoch_no, outputs, inputs,
       COUNT(*) OVER() AS total_count
FROM (
  SELECT blocktime, epoch_no, SUM(outputs) AS outputs, SUM(inputs) AS inputs
  FROM (
    SELECT b.time::text AS blocktime, b.epoch_no, encode(tx.hash,'hex') AS tx_hash, (txout.value / 1e6)::double precision AS outputs, 0.0 AS inputs
    FROM public.stake_address sa
    CROSS JOIN tx_bounds tb
    JOIN public.tx_out txout ON txout.stake_address_id = sa.id
      AND txout.tx_id >= tb.min_tx_id
    JOIN public.tx tx ON tx.id = txout.tx_id
    JOIN public.block b ON b.id = tx.block_id
    WHERE sa.view = :'stake'
      AND b.time >= now() - (:'window')::interval
      AND b.time < now()
    UNION ALL
    SELECT b.time::text AS blocktime, b.epoch_no, encode(intx.hash,'hex') AS tx_hash, 0.0 AS outputs, (txout.value / 1e6)::double precision AS inputs
    FROM public.stake_address sa
    CROSS JOIN tx_bounds tb
    JOIN public.tx_out txout ON txout.stake_address_id = sa.id
    JOIN public.tx_in txin ON txin.tx_out_id = txout.id AND txin.tx_out_index = txout.index
      AND txin.tx_in_id >= tb.min_tx_id
    JOIN public.tx intx ON intx.id = txin.tx_in_id
    JOIN public.block b ON b.id = intx.block_id
    WHERE sa.view = :'stake'
      AND b.time >= now() - (:'window')::interval
      AND b.time < now()
  ) AS inner_query
  GROUP BY blocktime, epoch_no, tx_hash
) AS query
ORDER BY blocktime
OFFSET 0 LIMIT 100;
