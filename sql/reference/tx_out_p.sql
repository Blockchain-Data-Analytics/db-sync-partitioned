-- partition table public.tx_out
--
-- Per plan_tx_partitioning.md: "own-id" range partitioning (lower-risk path).
-- Partition key = existing bigserial "id" (NOT tx_id) -> no FK/PK ripple,
-- no partitionwise-join pruning on tx_out<->tx_in either (that would need
-- PARTITION BY RANGE (tx_id), a separate, higher-risk change -- see doc
-- section "pg_partman on the tx* tables", not attempted here).
--
-- Current tx_out (2026-07-11 reading): 116G total, 66G table, 50G indexes,
-- 351,504,096 rows. Break-even for hot-partition cache fit in 8GB
-- shared_buffers is roughly N=16-64 (see doc). Width below targets that.

---

-- run first, fill in below:
SELECT MIN(id), MAX(id) FROM public.tx_out; -- MIN expected 1, MAX: 353498973

---

CREATE TABLE tx_out_p (
    id bigint NOT NULL DEFAULT nextval('tx_out_id_seq'::regclass),
    tx_id bigint NOT NULL,
    index txindex NOT NULL,
    address varchar NOT NULL,
    address_has_script boolean NOT NULL,
    payment_cred hash28type NULL,
    stake_address_id bigint NULL,
    value lovelace NOT NULL,
    data_hash hash32type NULL,
    inline_datum_id bigint NULL,
    reference_script_id bigint NULL,
    consumed_by_tx_id bigint NULL,
    CONSTRAINT tx_out_p_pkey PRIMARY KEY (id),
    -- id appended: partitioned tables require every unique constraint
    -- to include the partition key column.
    CONSTRAINT unique_txout_p UNIQUE (tx_id, index, id)
) PARTITION BY RANGE (id);

---

-- fixed-width partitions, 5,000,000 ids each (~64 partitions at MAX(id)=~350M;
-- adjust WIDTH/END_I once MIN/MAX(id) above is known -- keep width fixed as
-- the table grows, per doc's "fixed width, not fixed count" recommendation).

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 80; -- ceil(MAX(id) / width) -- SET THIS from the query above
BEGIN
    FOR i IN 0..end_i LOOP
        EXECUTE format(
            'CREATE TABLE tx_out_part_%s
             PARTITION OF tx_out_p
             FOR VALUES FROM (%s) TO (%s)',
            i, i::bigint * width, (i+1)::bigint * width
        );
        -- carry over the same autovacuum tuning tx_out already has
        -- (migration-4-0010) -- storage params on a partitioned parent
        -- do NOT propagate to partitions automatically, must set per-child.
        EXECUTE format(
            'ALTER TABLE tx_out_part_%s SET (
                autovacuum_analyze_scale_factor = 0.01,
                autovacuum_analyze_threshold = 2000,
                autovacuum_vacuum_cost_limit = 2000
            )', i
        );
    END LOOP;
END $$;

CREATE TABLE tx_out_part_default
PARTITION OF tx_out_p DEFAULT;
-- monitor this one: rows here (ids beyond end_i*width, i.e. new chain tip
-- inserts once this table is live) get none of the partition-pruning
-- benefit. Premake more partitions ahead of chain tip before swapping in,
-- same caveat as pg_partman's p_premake in the doc.

ALTER TABLE tx_out_part_default SET (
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
    WHERE inhparent = 'tx_out_p'::regclass
  LOOP
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

-- Data copy, batched per partition width -- NOT a single INSERT...SELECT.
-- tx_out is ~66G of heap alone; one giant INSERT..SELECT would hold a
-- multi-hour transaction with no resume point if it fails partway
-- (unlike epoch_stake_p.sql/reward_p.sql, small enough to risk that).
-- Same batching shape as migrate_tx_out_consumed.sh -- run each chunk,
-- log completion, resumable on failure.

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 80; -- same as above
BEGIN
    FOR i IN 0..end_i LOOP
        RAISE NOTICE 'copying id range % to %', i::bigint*width, (i+1)::bigint*width - 1;
        INSERT INTO tx_out_p (
            id, tx_id, index, address, address_has_script, payment_cred,
            stake_address_id, value, data_hash, inline_datum_id,
            reference_script_id, consumed_by_tx_id
        )
        SELECT
            id, tx_id, index, address, address_has_script, payment_cred,
            stake_address_id, value, data_hash, inline_datum_id,
            reference_script_id, consumed_by_tx_id
        FROM tx_out
        WHERE id >= i::bigint*width AND id < (i+1)::bigint*width;
        COMMIT;
    END LOOP;
END $$;

-- Query returned successfully in 1 hr 25 min.

-- -- catch anything at/after the premade range (chain tip moved on during copy)
-- INSERT INTO tx_out_p (
--     id, tx_id, index, address, address_has_script, payment_cred,
--     stake_address_id, value, data_hash, inline_datum_id,
--     reference_script_id, consumed_by_tx_id
-- )
-- SELECT
--     id, tx_id, index, address, address_has_script, payment_cred,
--     stake_address_id, value, data_hash, inline_datum_id,
--     reference_script_id, consumed_by_tx_id
-- FROM tx_out
-- WHERE id >= 81::bigint*6000000; -- keep in sync with end_i above

---

SELECT COUNT(*) FROM tx_out;   -- 351791378
SELECT COUNT(*) FROM tx_out_p; -- 351791378

---

-- swap in. This needs an ACCESS EXCLUSIVE lock and db-sync must be paused
-- (or briefly blocked) around this -- unlike reward/epoch_stake, tx_out is
-- hot-write (every new tx inserts here). Re-run the "catch anything" INSERT
-- above immediately before this block to minimize the gap.

ALTER TABLE IF EXISTS public.tx_out_p
    OWNER to cardano;

BEGIN;

LOCK TABLE tx_out IN ACCESS EXCLUSIVE MODE;

ALTER TABLE tx_out RENAME TO tx_out_old;
ALTER TABLE tx_out_p RENAME TO tx_out;
ALTER SEQUENCE tx_out_id_seq OWNED BY tx_out.id;

COMMIT;

--

REVOKE ALL ON TABLE public.tx_out FROM readonly_users;
GRANT ALL ON TABLE public.tx_out TO cardano;
GRANT SELECT ON TABLE public.tx_out TO readonly_users;

---

-- recreate on the (renamed) partitioned parent -- CREATE INDEX on a
-- partitioned table auto-propagates to every existing + future partition.

√ CREATE INDEX IF NOT EXISTS idx_tx_out_tx_id
    ON public.tx_out USING btree (tx_id ASC NULLS LAST) TABLESPACE fastidx;

CREATE INDEX IF NOT EXISTS idx_tx_out_payment_cred
    ON public.tx_out USING btree (payment_cred ASC NULLS LAST) TABLESPACE fastidx;

CREATE INDEX IF NOT EXISTS idx_tx_out_stake_address_id
    ON public.tx_out USING btree (stake_address_id ASC NULLS LAST) TABLESPACE fastidx;

CREATE INDEX IF NOT EXISTS tx_out_inline_datum_id_idx
    ON public.tx_out USING btree (inline_datum_id ASC NULLS LAST) TABLESPACE fastidx;

CREATE INDEX IF NOT EXISTS tx_out_reference_script_id_idx
    ON public.tx_out USING btree (reference_script_id ASC NULLS LAST) TABLESPACE fastidx;

-- CREATE INDEX IF NOT EXISTS idx_tx_out_consumed_by_tx_id
--    ON public.tx_out USING btree (consumed_by_tx_id ASC NULLS LAST) TABLESPACE fastidx;
√ CREATE INDEX  idx_tx_out_consumed_by_tx_id
    ON tx_out (consumed_by_tx_id) WHERE consumed_by_tx_id IS NULL;


---

-- test query planner for partition pruning:

EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_out WHERE tx_id = 300000000 ORDER BY index;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_out_old WHERE tx_id = 300000000 ORDER BY index;

--- slot number at change:
SELECT max(slot_no) FROM block; -- "max" 192563738

---

-- idx_tx_out_stake_address_id, built lock-free -- CREATE INDEX CONCURRENTLY
-- is disallowed directly on a partitioned table's parent ("cannot create
-- index on partitioned table concurrently"), same as consumed_by_tx_id
-- above. Same three-step dance: invalid parent stub, per-partition
-- CONCURRENTLY builds, attach.

-- 1. invalid parent-only stub -- instant, no data scan
CREATE INDEX idx_tx_out_stake_address_id ON ONLY public.tx_out
    (stake_address_id);

-- 2. build the real index on every partition, one CONCURRENTLY build at a
-- time -- generate then \gexec (psql only, not a DO block: CONCURRENTLY
-- can't run inside a transaction):
SELECT format(
    'CREATE INDEX CONCURRENTLY %I ON %I (stake_address_id);',
    c.relname || '_stake_address_id_idx', c.relname
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 3. attach each to the parent stub (fast, catalog-only):
SELECT format(
    'ALTER INDEX idx_tx_out_stake_address_id ATTACH PARTITION %I;',
    c.relname || '_stake_address_id_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 4. confirm valid + all 82 attached
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indexrelid = 'idx_tx_out_stake_address_id'::regclass;

SELECT count(*) FROM pg_inherits WHERE inhparent = 'idx_tx_out_stake_address_id'::regclass;
-- must read 82

---

-- idx_tx_out_address, same lock-free dance -- but USING hash, not btree.
--
-- FIRST ATTEMPT (btree, default) FAILED LIVE:
--   ERROR: index row requires 28000 bytes, maximum size is 8191
-- address is unbounded varchar -- a btree index entry can't exceed ~1/3 of
-- the 8KB page, and some address value on that partition is 28,000 bytes
-- (Byron-era or malformed/oversized script address). A HASH index stores
-- a fixed-size hash of the value, not the value itself -- immune to this
-- limit entirely, and every real query does exact-match lookups
-- (`WHERE address = $1`, never a range/prefix scan), so nothing is lost.
-- The original schema already anticipated this: migration-4-0001-20200702.sql:10
-- has a commented-out `-- CREATE INDEX ... USING hash (address);`.
--
-- Before rerunning: clean up the failed attempt's invalid leftover index
-- (a failed CONCURRENTLY build leaves an invalid index behind, doesn't
-- retry automatically) --
  -- SELECT c.relname, i.indisvalid
  -- FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
  -- WHERE c.relname LIKE 'tx_out_part_%_address_idx' AND i.indisvalid = false;
-- then DROP INDEX each one found before running the corrected version below.

-- 1. invalid parent-only stub -- instant, no data scan
CREATE INDEX IF NOT EXISTS idx_tx_out_address ON ONLY public.tx_out
    USING hash (address);

-- 2. build the real index on every partition, one CONCURRENTLY build at a
-- time -- generate then \gexec (psql only, not a DO block: CONCURRENTLY
-- can't run inside a transaction):
SELECT format(
    'CREATE INDEX CONCURRENTLY %I ON %I USING hash (address);',
    c.relname || '_address_idx', c.relname
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 3. attach each to the parent stub (fast, catalog-only):
SELECT format(
    'ALTER INDEX idx_tx_out_address ATTACH PARTITION %I;',
    c.relname || '_address_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 4. confirm valid + all 82 attached
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indexrelid = 'idx_tx_out_address'::regclass;

SELECT count(*) FROM pg_inherits WHERE inhparent = 'idx_tx_out_address'::regclass;
-- must read 82


-- this one is for benchmarking:
-- 1. invalid parent-only stub -- instant, no data scan
CREATE INDEX IF NOT EXISTS ix_tx_out_addrhash_id ON ONLY public.tx_out
    USING btree (analytics.addr_hash(address), id);

-- 2. build the real index on every partition, one CONCURRENTLY build at a
-- time -- generate then \gexec (psql only, not a DO block: CONCURRENTLY
-- can't run inside a transaction):
SELECT format(
    'CREATE INDEX CONCURRENTLY %I ON %I USING btree (analytics.addr_hash(address), id);',
    c.relname || '_addrhash_id_idx', c.relname
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 3. attach each to the parent stub (fast, catalog-only):
SELECT format(
    'ALTER INDEX ix_tx_out_addrhash_id ATTACH PARTITION %I;',
    c.relname || '_addrhash_id_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'tx_out'::regclass
ORDER BY c.relname;
\gexec

-- 4. confirm valid + all partitions attached
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indexrelid = 'ix_tx_out_addrhash_id'::regclass;

SELECT count(*) FROM pg_inherits WHERE inhparent = 'ix_tx_out_addrhash_id'::regclass;
SELECT count(*) FROM pg_inherits WHERE inhparent = 'tx_out'::regclass;
