-- example: rewards and withdrawals of a stake address in a time window (partition-aware, uses block_tx_ranges)
-- usage:
--   psql "$DSN" -v stake='stake1...' -v after='' -v before='' -v offset=0 -v limit=21 -f sql/examples/list_staking_rewards.sql
-- after/before: timestamps, empty string = default (after = now - 30 days, before = now).
-- limit = page_size + 1; an extra row means "has next page".
--
-- Needs analytics.block_tx_ranges (sql/reference/block_tx_ranges.sql).
--
-- Notes on the shape:
-- * Epoch boundaries are computed from public.meta.start_time, not read from public.epoch: db-sync can leave holes
--   in that table, which would silently drop every reward spendable in a missing epoch. Every epoch is 432000 s
--   (Byron 21600 slots x 20 s, Shelley 432000 x 1 s), so start = genesis + no * 432000 s. Uses seconds,
--   not INTERVAL '5 days' (DST-safe).
-- * block_bounds comes from block_tx_ranges (a small table), not public.block. The result is within one bucket
--   (10000 blocks) of the exact bounds. b.time stays the authoritative filter, so a wider approximation only affects
--   pruning, not correctness. With no newer bucket yet, max_block_id falls back to the newest bucket + 10000.
-- * reward uses a per-epoch LATERAL so each probe hits one epoch partition (public.reward is partitioned by epoch).
-- * reward_rest (treasury/reserves and proposal refund payouts, no pool) is a plain join: it has no index on addr_id,
--   a LATERAL would seq-scan it once per epoch; the plain join scans it once. Small table.
BEGIN;
SET LOCAL jit = off;

WITH bounds AS (
    SELECT COALESCE(NULLIF(:'after', '')::timestamptz, now() - INTERVAL '30 days') AS after_ts,
           COALESCE(NULLIF(:'before', '')::timestamptz, now()) AS before_ts
),
epoch_blocktime AS (
    SELECT g.no AS epoch_no, GREATEST(es.start_time, t.after_ts) AS blocktime
    FROM bounds t
    CROSS JOIN public.meta m
    CROSS JOIN generate_series(0, (SELECT MAX(epoch_no) FROM public.block)) AS g(no)
    CROSS JOIN LATERAL (SELECT m.start_time + g.no * 432000 * INTERVAL '1 second' AS start_time) es
    WHERE es.start_time + 432000 * INTERVAL '1 second' >= t.after_ts
      AND es.start_time < t.before_ts
),
recent_ranges AS (
    SELECT r.first_block_id, r.first_block_time FROM analytics.block_tx_ranges r
),
block_bounds AS (
    SELECT
        (SELECT r.first_block_id FROM recent_ranges r WHERE r.first_block_time <= bnd.after_ts ORDER BY r.first_block_time DESC LIMIT 1) AS min_block_id,
        COALESCE(
            (SELECT r.first_block_id FROM recent_ranges r WHERE r.first_block_time >= bnd.before_ts ORDER BY r.first_block_time LIMIT 1),
            (SELECT MAX(first_block_id) FROM analytics.block_tx_ranges) + 10000
        ) AS max_block_id
    FROM bounds bnd
)
SELECT blocktime::text AS blocktime, epoch_no::integer, trunc(reward)::text AS reward, trunc(withdrawal)::text AS withdrawal
FROM (
    SELECT eb.blocktime, r.spendable_epoch AS epoch_no, r.amount::numeric AS reward, 0::numeric AS withdrawal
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
    SELECT eb.blocktime, rr.spendable_epoch AS epoch_no, rr.amount::numeric AS reward, 0::numeric AS withdrawal
    FROM public.stake_address sa
    JOIN public.reward_rest rr ON rr.addr_id = sa.id
    JOIN epoch_blocktime eb ON eb.epoch_no = rr.spendable_epoch
    WHERE sa.view = :'stake'
    UNION ALL
    SELECT b.time, b.epoch_no, 0::numeric AS reward, w.amount::numeric AS withdrawal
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
OFFSET :offset LIMIT :limit;

COMMIT;
