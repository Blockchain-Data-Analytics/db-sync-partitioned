-- partition table public.tx
--
-- Per plan_tx_partitioning.md: "own-id" range partitioning (lower-risk path),
-- same approach as tx_out_p.sql. Partition key = existing bigserial "id",
-- not slot_no (the doc's original slot_no-as-PK idea was rejected: Byron
-- EBBs have slot_no = NULL, and it would force ~25 tables' FK/Haskell-type
-- churn -- see "Blocker: Byron EBBs..." / "Blast radius..." sections).
--
-- Zero FK ripple: every FK that used to reference tx(id) was already
-- dropped schema-wide (migration-2-0025-20221020 -- tx_out, tx_in,
-- collateral_tx_in/out, reference_tx_in, datum, redeemer, tx_metadata,
-- withdrawal, delegation, stake_registration/deregistration, pool_*,
-- ma_tx_mint, script, treasury, reserve, pot_transfer, param_proposal,
-- redeemer_data, extra_key_witness -- all "noreference" in Haskell too).
-- Same reasoning the doc used to clear `block` for epoch_no partitioning
-- applies here for id partitioning: nothing enforces a real constraint
-- against tx.id anymore.
--
-- Caveat carried over from tx_out_p.sql: partitioning tx by its own id
-- does NOT prune joins filtered by a value stored elsewhere (e.g. `tx_in`
-- joining tx_out via tx_id, or callers looking up tx by block_id/hash).
-- Only queries that filter/range on tx.id itself benefit from pruning.

---

-- run first, fill in below:
SELECT MIN(id), MAX(id) FROM public.tx; -- MIN expected 1, MAX: 123093205

---

CREATE TABLE tx_p (
    id bigint NOT NULL DEFAULT nextval('tx_id_seq'::regclass),
    hash hash32type NOT NULL,
    block_id bigint NOT NULL,
    block_index word31type NOT NULL,
    out_sum lovelace NOT NULL,
    fee lovelace NOT NULL,
    deposit bigint NULL,
    size word31type NOT NULL,
    invalid_before word64type NULL,
    invalid_hereafter word64type NULL,
    valid_contract boolean NOT NULL,
    script_size word31type NOT NULL,
    treasury_donation lovelace NOT NULL DEFAULT 0,
    CONSTRAINT tx_p_pkey PRIMARY KEY (id),
    -- id appended: partitioned tables require every unique constraint
    -- to include the partition key column.
    CONSTRAINT unique_tx_p UNIQUE (hash, id)
) PARTITION BY RANGE (id);

---

-- fixed-width partitions -- adjust WIDTH/END_I once MIN/MAX(id) above is
-- known (tx's id range is smaller than tx_out's, roughly half -- one tx
-- has ~2 outputs on average). Keep width fixed as the table grows, per
-- doc's "fixed width, not fixed count" recommendation.

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 38; -- ceil(MAX(id) / width) -- SET THIS from the query above
BEGIN
    FOR i IN 0..end_i LOOP
        EXECUTE format(
            'CREATE TABLE tx_part_%s
             PARTITION OF tx_p
             FOR VALUES FROM (%s) TO (%s)',
            i, i::bigint * width, (i+1)::bigint * width
        );
        -- carry over the same autovacuum tuning tx already has
        -- (migration-4-0010) -- storage params on a partitioned parent
        -- do NOT propagate to partitions automatically, must set per-child.
        EXECUTE format(
            'ALTER TABLE tx_part_%s SET (
                autovacuum_analyze_scale_factor = 0.01,
                autovacuum_analyze_threshold = 2000,
                autovacuum_vacuum_cost_limit = 2000
            )', i
        );
    END LOOP;
END $$;

CREATE TABLE tx_part_default
PARTITION OF tx_p DEFAULT;
-- monitor this one: rows here (ids beyond end_i*width, i.e. new chain tip
-- inserts once this table is live) get none of the partition-pruning
-- benefit. Premake more partitions ahead of chain tip before swapping in,
-- same caveat as pg_partman's p_premake in the doc.

ALTER TABLE tx_part_default SET (
    autovacuum_analyze_scale_factor = 0.01,
    autovacuum_analyze_threshold = 2000,
    autovacuum_vacuum_cost_limit = 2000
);

DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT inhrelid::regclass AS child
    FROM pg_inherits
    WHERE inhparent = 'tx_p'::regclass
  LOOP
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

-- Data copy, batched per partition width -- NOT a single INSERT...SELECT.
-- Same reasoning as tx_out_p.sql: no resume point if a giant single INSERT
-- fails partway. Same batching shape as migrate_tx_out_consumed.sh --
-- run each chunk, resumable on failure.

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 38; -- same as above
BEGIN
    FOR i IN 0..end_i LOOP
        RAISE NOTICE 'copying id range % to %', i::bigint*width, (i+1)::bigint*width - 1;
        INSERT INTO tx_p (
            id, hash, block_id, block_index, out_sum, fee, deposit, size,
            invalid_before, invalid_hereafter, valid_contract, script_size,
            treasury_donation
        )
        SELECT
            id, hash, block_id, block_index, out_sum, fee, deposit, size,
            invalid_before, invalid_hereafter, valid_contract, script_size,
            treasury_donation
        FROM tx
        WHERE id >= i::bigint*width AND id < (i+1)::bigint*width;
        COMMIT;
    END LOOP;
END $$;

-- Query returned successfully in 27 min 26 secs.

-- catch anything at/after the premade range (chain tip moved on during copy)
-- -- keep the upper bound (81 below) in sync with end_i+1 above before running.
INSERT INTO tx_p (
    id, hash, block_id, block_index, out_sum, fee, deposit, size,
    invalid_before, invalid_hereafter, valid_contract, script_size,
    treasury_donation
)
SELECT
    id, hash, block_id, block_index, out_sum, fee, deposit, size,
    invalid_before, invalid_hereafter, valid_contract, script_size,
    treasury_donation
FROM tx
WHERE id >= 39::bigint*6000000; -- keep in sync with end_i above

---

SELECT COUNT(*) FROM tx;   -- 122466715
SELECT COUNT(*) FROM tx_p; -- 122466715

---

-- swap in. This needs an ACCESS EXCLUSIVE lock and db-sync must be paused
-- (or briefly blocked) around this -- tx is hot-write (every new block
-- inserts here). Re-run the "catch anything" INSERT above immediately
-- before this block to minimize the gap.

ALTER TABLE IF EXISTS public.tx_p
    OWNER to cardano;

BEGIN;

LOCK TABLE tx IN ACCESS EXCLUSIVE MODE;

ALTER TABLE tx RENAME TO tx_old;
ALTER TABLE tx_p RENAME TO tx;
ALTER SEQUENCE tx_id_seq OWNED BY tx.id;

COMMIT;

--

REVOKE ALL ON TABLE public.tx FROM readonly_users;
GRANT ALL ON TABLE public.tx TO cardano;
GRANT SELECT ON TABLE public.tx TO readonly_users;

---

-- recreate on the (renamed) partitioned parent -- CREATE INDEX on a
-- partitioned table auto-propagates to every existing + future partition.

CREATE INDEX IF NOT EXISTS idx_tx_block_id
    ON public.tx USING btree (block_id ASC NULLS LAST) TABLESPACE fastidx;

---

-- test query planner for partition pruning:

EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx WHERE block_id = 250000000;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_old WHERE block_id = 250000000;

-- and confirm own-id lookups (the case this partitioning actually helps)
-- still prune to a single partition:
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx WHERE id = 250000000;
