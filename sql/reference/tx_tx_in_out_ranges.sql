-- We maintain a relationship of tx.id and tx_out.id, tx_in.id
-- so we can compute for a given range of transactions (tx.id)
-- the range of related inputs (tx_in.id) and outpus (tx_out.id) that are contained in these.

-- These identifiers are stored in a table "tx_tx_in_out_ranges" for ranges of 250000 txs.

-- Using these identifiers enables PostgreSQL to arrive at deterministic pruning of partition
-- tables in query planning. This can eliminate very costly queries when the query planner
-- is confused and falls back onto a save plan.
-- The result can be 10-20x query speed improvement.
-- 
-- The ranges are updated by a trigger on the "tx_out","tx_in" tables. The trigger fires 
-- every 250000 times a new tx.id is created.

-- the relation tables:
CREATE TABLE analytics.tx_tx_out_ranges (
    min_tx_id     bigint NOT NULL,
    min_tx_out_id bigint NOT NULL,

    CONSTRAINT tx_tx_out_ranges_pkey
        PRIMARY KEY (min_tx_id),

    CONSTRAINT tx_tx_out_ranges_alignment_chk
        CHECK (min_tx_id % 250000 = 0)
);

CREATE INDEX tx_tx_out_ranges_min_tx_out_id_idx
    ON analytics.tx_tx_out_ranges (min_tx_out_id);


CREATE TABLE analytics.tx_tx_in_ranges (
    min_tx_id    bigint NOT NULL,
    min_tx_in_id bigint NOT NULL,

    CONSTRAINT tx_tx_in_ranges_pkey
        PRIMARY KEY (min_tx_id),

    CONSTRAINT tx_tx_in_ranges_alignment_chk
        CHECK (min_tx_id % 250000 = 0)
);

CREATE INDEX tx_tx_in_ranges_min_tx_in_id_idx
    ON analytics.tx_tx_in_ranges (min_tx_in_id);


-- initially populating:
-- tx_out
INSERT INTO analytics.tx_tx_out_ranges (
    min_tx_id,
    min_tx_out_id
)
SELECT
    (t.min_tx_id / 250000) * 250000 AS min_tx_id,
    MIN(o.id) AS min_tx_out_id
FROM (
    SELECT
        id,
        (id / 250000) * 250000 AS min_tx_id
    FROM public.tx
) t
JOIN public.tx_out o
    ON o.tx_id = t.id
GROUP BY (t.min_tx_id / 250000) * 250000
ORDER BY min_tx_id;

-- tx_in
INSERT INTO analytics.tx_tx_in_ranges (
    min_tx_id,
    min_tx_in_id
)
SELECT
    (t.min_tx_id / 250000) * 250000 AS min_tx_id,
    MIN(i.id) AS min_tx_in_id
FROM (
    SELECT
        id,
        (id / 250000) * 250000 AS min_tx_id
    FROM public.tx
) t
JOIN public.tx_in i
    ON i.tx_in_id = t.id
GROUP BY (t.min_tx_id / 250000) * 250000
ORDER BY min_tx_id;


-- trigger functions
-- tx_out
CREATE OR REPLACE FUNCTION analytics.ensure_tx_tx_out_range()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_min_tx_id bigint;
BEGIN
    -- Only establish the range while we're in its first
    -- 10 transactions.
    IF NEW.tx_id % 250000 >= 10 THEN
        RETURN NEW;
    END IF;

    v_min_tx_id := (NEW.tx_id / 250000) * 250000;

    INSERT INTO analytics.tx_tx_out_ranges (
        min_tx_id,
        min_tx_out_id
    )
    VALUES (
        v_min_tx_id,
        NEW.id
    )
    ON CONFLICT (min_tx_id)
    DO UPDATE
    SET min_tx_out_id =
        LEAST(
            analytics.tx_tx_out_ranges.min_tx_out_id,
            EXCLUDED.min_tx_out_id
        );

    RETURN NEW;
END;
$$;

-- tx_in
CREATE OR REPLACE FUNCTION analytics.ensure_tx_tx_in_range()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_min_tx_id bigint;
BEGIN
    -- Only establish the range while we're in its first
    -- 10 transactions.
    IF NEW.tx_in_id % 250000 >= 10 THEN
        RETURN NEW;
    END IF;

    v_min_tx_id := (NEW.tx_in_id / 250000) * 250000;

    INSERT INTO analytics.tx_tx_in_ranges (
        min_tx_id,
        min_tx_in_id
    )
    VALUES (
        v_min_tx_id,
        NEW.id
    )
    ON CONFLICT (min_tx_id)
    DO UPDATE
    SET min_tx_in_id =
        LEAST(
            analytics.tx_tx_in_ranges.min_tx_in_id,
            EXCLUDED.min_tx_in_id
        );

    RETURN NEW;
END;
$$;

-- set triggers
-- tx_out
CREATE TRIGGER tx_out_create_tx_tx_out_range
AFTER INSERT ON public.tx_out
FOR EACH ROW EXECUTE FUNCTION analytics.ensure_tx_tx_out_range();

-- tx_in
CREATE TRIGGER tx_in_create_tx_tx_in_range
AFTER INSERT ON public.tx_in
FOR EACH ROW EXECUTE FUNCTION analytics.ensure_tx_tx_in_range();
