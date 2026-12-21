-- example: rewards and withdrawals of a stake address in a window; two steps with explicit bounds
-- usage: same as list_staking_rewards.sql
--   psql "$DSN" -v stake='stake1...' -v after='' -v before='' -v offset=0 -v limit=21 -f sql/examples/list_staking_rewards_split.sql
--
-- Step 1 resolves the window and all bounds: after/before timestamps, first and last epoch, block id range
-- (from analytics.block_tx_ranges, within one 10000-block bucket; b.time stays the exact filter).
-- Step 2 gets them as literals, so reward is pruned to the epochs of the window and tx/block to the block range
-- at plan time, not at run time. Epoch numbers are computed from public.meta.start_time (every epoch is 432000 s),
-- not read from public.epoch, which can have holes. The epoch range is widened by one on each side;
-- the exact epoch filter stays in step 2. Both steps run in one transaction.
BEGIN;
SET LOCAL jit = off;

-- step 1: bounds (psql \gset stores the columns as variables)
WITH bounds AS (
    SELECT COALESCE(NULLIF(:'after', '')::timestamptz, now() - INTERVAL '30 days') AS after_ts,
           COALESCE(NULLIF(:'before', '')::timestamptz, now()) AS before_ts
)
SELECT t.after_ts::text AS after_ts,
       t.before_ts::text AS before_ts,
       GREATEST(0, floor(extract(epoch FROM t.after_ts - m.start_time) / 432000)::int - 1) AS min_epoch,
       LEAST((SELECT MAX(epoch_no) FROM public.block),
             floor(extract(epoch FROM t.before_ts - m.start_time) / 432000)::int + 1) AS max_epoch,
       COALESCE((SELECT r.first_block_id FROM analytics.block_tx_ranges r
                 WHERE r.first_block_time <= t.after_ts ORDER BY r.first_block_time DESC LIMIT 1), 0) AS min_block_id,
       COALESCE((SELECT r.first_block_id FROM analytics.block_tx_ranges r
                 WHERE r.first_block_time >= t.before_ts ORDER BY r.first_block_time LIMIT 1),
                (SELECT MAX(first_block_id) FROM analytics.block_tx_ranges) + 10000) AS max_block_id
FROM bounds t
CROSS JOIN public.meta m
\gset

-- step 2: data, with the bounds as literals
WITH epoch_blocktime AS (
    SELECT g.no AS epoch_no, GREATEST(es.start_time, :'after_ts'::timestamptz) AS blocktime
    FROM generate_series(:min_epoch, :max_epoch) AS g(no)
    CROSS JOIN public.meta m
    CROSS JOIN LATERAL (SELECT m.start_time + g.no * 432000 * INTERVAL '1 second' AS start_time) es
    WHERE es.start_time + 432000 * INTERVAL '1 second' >= :'after_ts'::timestamptz
      AND es.start_time < :'before_ts'::timestamptz
)
SELECT blocktime::text AS blocktime, epoch_no::integer, trunc(reward)::text AS reward, trunc(withdrawal)::text AS withdrawal
FROM (
    SELECT eb.blocktime, r.spendable_epoch AS epoch_no, r.amount::numeric AS reward, 0::numeric AS withdrawal
    FROM public.stake_address sa
    CROSS JOIN epoch_blocktime eb
    JOIN LATERAL (
        SELECT amount, spendable_epoch
        FROM public.reward
        WHERE spendable_epoch BETWEEN :min_epoch AND :max_epoch
          AND spendable_epoch = eb.epoch_no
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
    JOIN public.block b ON b.id = tx.block_id
    WHERE sa.view = :'stake'
      AND tx.block_id BETWEEN :min_block_id AND :max_block_id
      AND b.id BETWEEN :min_block_id AND :max_block_id
      AND b.time >= :'after_ts'::timestamptz
      AND b.time < :'before_ts'::timestamptz
) AS query
ORDER BY blocktime
OFFSET :offset LIMIT :limit;

COMMIT;
