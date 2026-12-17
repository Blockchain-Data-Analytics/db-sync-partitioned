-- FUNCTION: analytics.ensure_block_tx_range_anchor()

-- DROP FUNCTION IF EXISTS analytics.ensure_block_tx_range_anchor();

CREATE OR REPLACE FUNCTION analytics.ensure_block_tx_range_anchor()
    RETURNS trigger
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE NOT LEAKPROOF
AS $BODY$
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
$BODY$;
