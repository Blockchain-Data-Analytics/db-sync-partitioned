-- We maintain a relationship of block.id and their minimum tx.id
-- so we can compute for a given time window the range of blocks (block.id)
-- and the range of tx.id that cover this.

-- These identifiers are stored in a table "block_tx_ranges" for ranges of 10000 blocks.

-- Using these identifiers enables PostgreSQL to arrive at deterministic pruning of partition
-- tables in query planning. This can eliminate very costly queries when the query planner
-- is confused and falls back onto a save plan.
-- The result can be 10-20x query speed improvement.
-- 
-- The ranges are updated by a trigger on the "tx" table that only fires every 10000 blocks.

-- the relation table:
CREATE TABLE analytics.block_tx_ranges (
    first_block_id   bigint PRIMARY KEY,
    first_block_time timestamptz NOT NULL,
    min_tx_id        bigint NOT NULL
);

-- explicit invariant
ALTER TABLE analytics.block_tx_ranges
    ADD CONSTRAINT block_tx_ranges_min_tx_id_unique
    UNIQUE (min_tx_id);

ALTER TABLE analytics.block_tx_ranges
    ADD CONSTRAINT block_tx_ranges_alignment_chk
    CHECK (first_block_id % 10000 = 0);

-- index
CREATE INDEX IF NOT EXISTS block_tx_ranges_first_block_time_idx
    ON analytics.block_tx_ranges (first_block_time);


-- initially populating:
WITH ranges AS (
    SELECT
        (id / 10000) * 10000 AS first_block_id,
        MIN(id) AS actual_first_block_id
    FROM public.block
    GROUP BY (id / 10000) * 10000
)
INSERT INTO analytics.block_tx_ranges (
    first_block_id,
    first_block_time,
    min_tx_id
)
SELECT
    r.first_block_id,
    b.time,
    MIN(tx.id)
FROM ranges r
JOIN public.block b
  ON b.id = r.actual_first_block_id
JOIN public.tx tx
  ON tx.block_id >= r.first_block_id
 AND tx.block_id < r.first_block_id + 10000
GROUP BY
    r.first_block_id,
    b.time
ORDER BY
    r.first_block_id;


-- trigger function
CREATE OR REPLACE FUNCTION analytics.ensure_block_tx_range_anchor()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_first_block_id   bigint;
    v_first_block_time timestamptz;
    v_inserted         bigint;
BEGIN
    v_first_block_id :=
        (NEW.block_id / 10000) * 10000;

    -- first existing block of the window: the block with id = v_first_block_id
    -- may be gone (rollback) or never have existed (id gaps)
    SELECT b.time
    INTO v_first_block_time
    FROM public.block b
    WHERE b.id >= v_first_block_id
      AND b.id <  v_first_block_id + 10000
    ORDER BY b.id
    LIMIT 1;

    INSERT INTO analytics.block_tx_ranges (
        first_block_id,
        first_block_time,
        min_tx_id
    )
    VALUES (
        v_first_block_id,
        v_first_block_time,
        NEW.id
    )
    ON CONFLICT (first_block_id) DO NOTHING
    RETURNING first_block_id
    INTO v_inserted;

    IF v_inserted IS NOT NULL THEN
        RAISE NOTICE
            'Added block_tx_range: first_block_id=%, first_block_time=%, min_tx_id=%',
            v_first_block_id,
            v_first_block_time,
            NEW.id;
    END IF;

    RETURN NEW;
END;
$$;

-- set trigger
CREATE TRIGGER tx_block_tx_range_anchor
AFTER INSERT ON public.tx
FOR EACH ROW
EXECUTE FUNCTION analytics.ensure_block_tx_range_anchor();






-- for the records

-- check invariant: every tx.id (b1) > tx.id (b1 - 1)
WITH block_tx AS (
    SELECT
        b.id AS block_id,
        MIN(tx.id) AS min_tx_id,
        MAX(tx.id) AS max_tx_id
    FROM public.block b
    JOIN public.tx tx
      ON tx.block_id = b.id
    GROUP BY b.id
),
ordered AS (
    SELECT
        block_id,
        min_tx_id,
        max_tx_id,
        MAX(max_tx_id) OVER (
            ORDER BY block_id
            ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ) AS previous_max_tx_id
    FROM block_tx
)
SELECT COUNT(*) AS violations
FROM ordered
WHERE min_tx_id < previous_max_tx_id;

-- this should return 0


-- querying the bounds
BEGIN;

WITH recent_ranges AS (
    SELECT
        r.first_block_id,
        r.first_block_time,
        r.min_tx_id,
        LAG(r.min_tx_id) OVER (
            ORDER BY r.first_block_id
        ) AS previous_min_tx_id
    FROM analytics.block_tx_ranges r
),
recent_deltas AS (
    SELECT
        min_tx_id - previous_min_tx_id AS tx_span
    FROM recent_ranges
    WHERE previous_min_tx_id IS NOT NULL
    ORDER BY first_block_id DESC
    LIMIT 2
),
tx_estimate AS (
    SELECT
        AVG(tx_span) * 1.20 AS estimated_span
    FROM recent_deltas
),
bounds AS (
    SELECT
        (
            SELECT r.min_tx_id
            FROM recent_ranges r
            WHERE r.first_block_time <= COALESCE(
                NULLIF(NULL, ''::text)::timestamptz,  --- <<<< earlier date
                now() - interval '30 days'
            )
            ORDER BY r.first_block_time DESC
            LIMIT 1
        ) AS min_tx_id,

        (
            SELECT r.first_block_id
            FROM recent_ranges r
            WHERE r.first_block_time <= COALESCE(
                NULLIF(NULL, ''::text)::timestamptz,  --- <<<< earlier date
                now() - interval '30 days'
            )
            ORDER BY r.first_block_time DESC
            LIMIT 1
        ) AS min_block_id,

        (
            SELECT r.min_tx_id
            FROM recent_ranges r
            WHERE r.first_block_time >= COALESCE(
                NULLIF(NULL, ''::text)::timestamptz,  --- <<<< later date
                now()
            )
            ORDER BY r.first_block_time
            LIMIT 1
        ) AS next_min_tx_id,

        (
            SELECT r.first_block_id
            FROM recent_ranges r
            WHERE r.first_block_time >= COALESCE(
                NULLIF(NULL, ''::text)::timestamptz,  --- <<<< later date
                now()
            )
            ORDER BY r.first_block_time
            LIMIT 1
        ) AS next_block_id,

        (
            SELECT r.min_tx_id
            FROM recent_ranges r
            ORDER BY r.first_block_id DESC
            LIMIT 1
        ) AS current_min_tx_id
)
SELECT
    b.min_tx_id,
    COALESCE(
        b.next_min_tx_id,
        b.current_min_tx_id + e.estimated_span::bigint
    ) AS max_tx_id,
    b.min_block_id,
    COALESCE(
        b.next_block_id,
        (
            SELECT MAX(first_block_id)
            FROM analytics.block_tx_ranges
        ) + 10000
    ) AS max_block_id
FROM bounds b
CROSS JOIN tx_estimate e;
-- "min_tx_id"  "max_tx_id"  "min_block_id"  "max_block_id"
-- 123107858    123766590    13780000        13920000

ROLLBACK;

-- example usage in a query with bounds; this should now query very little partition tables,
-- and finish in short time
EXPLAIN (ANALYZE, BUFFERS, VERBOSE)
SELECT b.time::text AS blocktime, b.epoch_no::integer,
       tm.key::bigint AS key, encode(tx.hash, 'hex') AS txid,
       (tx.out_sum / 1e6)::double precision AS value
FROM public.tx_metadata tm
JOIN public.tx tx ON tx.id = tm.tx_id
JOIN public.block b ON b.id = tx.block_id
WHERE tm.key = 1997::bigint -- $7
AND b.id >= 13780000 -- $3
AND b.id < 13920000 -- $4
AND tx.id >= 123107858 -- $1
AND tx.id < 123766590  -- $2
AND tm.tx_id >= 123107858 -- $1
AND tm.tx_id < 123766590  -- $2
  AND b.time >= COALESCE(NULLIF(NULL, ''::text)::timestamptz, now() - INTERVAL '30 days') -- $5
  AND b.time < COALESCE(NULLIF(NULL, ''::text)::timestamptz, now()) -- $6
ORDER BY blocktime
OFFSET 0 LIMIT 20; -- $7 $8
