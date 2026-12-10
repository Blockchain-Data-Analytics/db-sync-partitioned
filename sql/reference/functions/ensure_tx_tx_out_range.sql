-- FUNCTION: analytics.ensure_tx_tx_out_range()

-- DROP FUNCTION IF EXISTS analytics.ensure_tx_tx_out_range();

CREATE OR REPLACE FUNCTION analytics.ensure_tx_tx_out_range()
    RETURNS trigger
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE NOT LEAKPROOF
AS $BODY$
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
$BODY$;
