-- workload: list_staking_rewards
-- kind: read
-- params: stake window
-- origin: production API query shape (see docs/benchmarking.md)
-- note: reads public.epoch, a table up to schema 15.47 and a view over epoch_finalized since 15.49 (migration 2-0049):
--       not comparable across those schema versions

WITH bounds AS (
	  SELECT now() - (:'window')::interval AS after_ts,
			 now() AS before_ts
	),
	epoch_blocktime AS (
	  SELECT e.no AS epoch_no, GREATEST(e.start_time, t.after_ts) AS blocktime
	  FROM public.epoch e
	  JOIN bounds t ON TRUE
	  WHERE e.end_time >= t.after_ts
		AND e.start_time < t.before_ts
	),
	block_bounds AS (
	  SELECT
		(SELECT b.id FROM public.block b WHERE b.time >= bnd.after_ts  ORDER BY b.time ASC  LIMIT 1) AS min_block_id,
		(SELECT b.id FROM public.block b WHERE b.time <  bnd.before_ts ORDER BY b.time DESC LIMIT 1) AS max_block_id
	  FROM bounds bnd
	)
SELECT blocktime::text AS blocktime, epoch_no::INTEGER, reward, withdrawal,
	   COUNT(*) OVER() AS total_count
FROM (
  SELECT eb.blocktime, r.spendable_epoch AS epoch_no, (r.amount / 1e6)::double precision AS reward, 0.0 AS withdrawal
  FROM public.stake_address sa
  CROSS JOIN epoch_blocktime eb
  JOIN LATERAL (
    SELECT amount, spendable_epoch
    FROM public.reward
    WHERE spendable_epoch = eb.epoch_no
      AND addr_id = sa.id
    OFFSET 0
  ) r ON true
  WHERE sa.view = :'stake'
  UNION ALL
  SELECT b.time, b.epoch_no, 0.0 AS reward, (w.amount / 1e6)::double precision AS withdrawal
  FROM public.stake_address sa
  JOIN public.withdrawal w ON w.addr_id = sa.id
  JOIN public.tx tx ON tx.id = w.tx_id
  CROSS JOIN block_bounds bb
  JOIN public.block b ON b.id = tx.block_id
  JOIN bounds t ON TRUE
  WHERE sa.view = :'stake'
	AND tx.block_id BETWEEN bb.min_block_id AND bb.max_block_id
	AND b.time >= t.after_ts
	AND b.time < t.before_ts
) AS query
ORDER BY blocktime
OFFSET 0 LIMIT 100;
