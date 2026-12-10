-- partition table public.tx_in
--
-- Per plan_tx_partitioning.md: "own-id" range partitioning (lower-risk
-- path), same as tx_out_p.sql/tx_p.sql/datum_p.sql -- tx_in was already on
-- the own-id candidate list (block/tx/tx_out/tx_in/datum) in the doc's
-- Recommendation section. Sized in the "Real numbers" table: 40G total,
-- 20G table, 20G indexes, 340,114,272 rows (2026-07-11 reading).
--
-- Deliberately NOT join-column partitioning by tx_in_id or tx_out_id,
-- despite the ma_tx_out/tx_metadata precedent -- checked real usage in
-- ../code_blockchain-applied_com__BCA__api_blockchain-applied_com.git and
-- both candidates fail one of the two criteria the doc uses:
--   - tx_in_id (spending tx's own id, same insert batch, good
--     correlation): only the PRIMARY filter in 2 of ~7 real sites
--     (tx.rs:147-148, txview.rs:348 -- single-tx detail views,
--     `txin.tx_in_id = tx.id`). Partitioning by it would starve the
--     other 5 sites of any pruning.
--   - tx_out_id (the spent output's creating tx, can be years old):
--     used by the other 5 sites (list_addr_tx.rs:152, address.rs:106,
--     staking_view.rs:144, list_staking_tx.rs:162, tx.rs's second join)
--     as a "was this UTXO spent" reverse lookup. But tx_out_id values are
--     scattered uniformly across all of chain history -- a 2018 UTXO is
--     as likely to get spent today as last week's. Partitioning by it
--     would prune to 1 partition per lookup, but WHICH partition is
--     random -- every partition, including years-old ones, stays
--     permanently hot. Same failure mode the doc used to reject
--     stake_address: matches a real filter, but doesn't concentrate hot
--     data into a few partitions.
-- Net: own-id is the correct choice here, not a fallback -- zero
-- query-pruning benefit for any real site (same honest tradeoff as
-- tx_out's own-id choice), but real vacuum/maintenance locality on a
-- 340M-row table.
--
-- No PK/unique blocker: unique_txin(tx_out_id, tx_out_index) was already
-- dropped entirely (migration-2-0021-20221019) and never re-added -- same
-- clean situation as tx_metadata, no weakening tradeoff either way. All
-- three FKs (tx_in_id, tx_out_id, redeemer_id) already dropped too.
-- PK is a plain PRIMARY KEY (id) -- partition key already alone, nothing
-- to invert like ma_tx_out. idx_tx_in_tx_out_id and idx_tx_in_redeemer_id
-- both stay -- neither is made redundant by a single-column id PK.

---

-- run first, fill in below:
SELECT MIN(id), MAX(id) FROM public.tx_in; -- MIN: 1, MAX: 342012936

---

CREATE TABLE tx_in_p (
    id bigint NOT NULL DEFAULT nextval('tx_in_id_seq'::regclass),
    tx_in_id bigint NOT NULL,
    tx_out_id bigint NOT NULL,
    tx_out_index txindex NOT NULL,
    redeemer_id bigint NULL,
    CONSTRAINT tx_in_p_pkey PRIMARY KEY (id)
) PARTITION BY RANGE (id);

---

-- fixed-width partitions -- adjust WIDTH/END_I once MIN/MAX(id) above is
-- known. tx_in's row count (340M) is close to tx_out's (351M) -- reusing
-- tx_out_p.sql's width (6,000,000) as a starting point, but no
-- cross-table bound-matching requirement here (tx_in isn't join-partitioned
-- against anything) -- adjust freely based on tx_in's own id range.

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 80; -- ceil(MAX(id) / width) -- SET THIS from the query above
BEGIN
    FOR i IN 0..end_i LOOP
        EXECUTE format(
            'CREATE TABLE tx_in_part_%s
             PARTITION OF tx_in_p
             FOR VALUES FROM (%s) TO (%s)',
            i, i::bigint * width, (i+1)::bigint * width
        );
        -- carry over the same autovacuum tuning tx_in already has
        -- (migration-4-0010) -- storage params on a partitioned parent
        -- do NOT propagate to partitions automatically, must set per-child.
        EXECUTE format(
            'ALTER TABLE tx_in_part_%s SET (
                autovacuum_analyze_scale_factor = 0.01,
                autovacuum_analyze_threshold = 2000,
                autovacuum_vacuum_cost_limit = 2000
            )', i
        );
    END LOOP;
END $$;

CREATE TABLE tx_in_part_default
PARTITION OF tx_in_p DEFAULT;
-- monitor this one: rows here (ids beyond end_i*width, i.e. new chain tip
-- inserts once this table is live) get none of the partition-pruning
-- benefit. Premake more partitions ahead of chain tip before swapping in,
-- same caveat as pg_partman's p_premake in the doc.

ALTER TABLE tx_in_part_default SET (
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
    WHERE inhparent = 'tx_in_p'::regclass
  LOOP
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

-- Data copy, batched per partition width -- NOT a single INSERT...SELECT.
-- Same reasoning as the other _p.sql files: no resume point if a giant
-- single INSERT fails partway. Same batching shape as
-- migrate_tx_out_consumed.sh -- run each chunk, resumable on failure.

DO $$
DECLARE
    i integer;
    width bigint := 6000000;
    end_i integer := 80; -- same as above
BEGIN
    FOR i IN 0..end_i LOOP
        RAISE NOTICE 'copying id range % to %', i::bigint*width, (i+1)::bigint*width - 1;
        INSERT INTO tx_in_p (id, tx_in_id, tx_out_id, tx_out_index, redeemer_id)
        SELECT id, tx_in_id, tx_out_id, tx_out_index, redeemer_id
        FROM tx_in
        WHERE id >= i::bigint*width AND id < (i+1)::bigint*width;
        COMMIT;
    END LOOP;
END $$;

-- catch anything at/after the premade range (chain tip moved on during copy)
-- -- keep the upper bound (81 below) in sync with end_i+1 above before running.
INSERT INTO tx_in_p (id, tx_in_id, tx_out_id, tx_out_index, redeemer_id)
SELECT id, tx_in_id, tx_out_id, tx_out_index, redeemer_id
FROM tx_in
WHERE id >= 81::bigint*6000000; -- keep in sync with end_i above

---

SELECT COUNT(*) FROM tx_in;   -- 340824159
SELECT COUNT(*) FROM tx_in_p; -- 340824159

---

-- swap in. This needs an ACCESS EXCLUSIVE lock and db-sync must be paused
-- (or briefly blocked) around this -- tx_in is hot-write (every spent
-- input inserts here). Re-run the "catch anything" INSERT above
-- immediately before this block to minimize the gap.

ALTER TABLE IF EXISTS public.tx_in_p
    OWNER to cardano;

BEGIN;

LOCK TABLE tx_in IN ACCESS EXCLUSIVE MODE;

ALTER TABLE tx_in RENAME TO tx_in_old;
ALTER TABLE tx_in_p RENAME TO tx_in;
ALTER SEQUENCE tx_in_id_seq OWNED BY tx_in.id;

COMMIT;

--

REVOKE ALL ON TABLE public.tx_in FROM readonly_users;
GRANT ALL ON TABLE public.tx_in TO cardano;
GRANT SELECT ON TABLE public.tx_in TO readonly_users;

---

-- recreate on the (renamed) partitioned parent -- CREATE INDEX on a
-- partitioned table auto-propagates to every existing + future partition.
-- None of these three is redundant with the PK (id alone).

-- MISSED in the first draft of this file -- exists in the live schema
-- (migration-4-0003-20210116.sql:25), backs the tx.rs/txview.rs
-- `txin.tx_in_id = tx.id` join (own-id partitioning doesn't prune that
-- query, per the header, but the index itself still matters regardless).
CREATE INDEX IF NOT EXISTS idx_tx_in_tx_in_id
    ON public.tx_in USING btree (tx_in_id ASC NULLS LAST) TABLESPACE fastidx;

CREATE INDEX IF NOT EXISTS idx_tx_in_tx_out_id
    ON public.tx_in USING btree (tx_out_id ASC NULLS LAST) TABLESPACE fastidx;

CREATE INDEX IF NOT EXISTS idx_tx_in_redeemer_id
    ON public.tx_in USING btree (redeemer_id ASC NULLS LAST) TABLESPACE fastidx;

-- also needed:
CREATE INDEX IF NOT EXISTS idx_tx_in_tx_out_id_index
    ON public.tx_in USING btree (tx_out_id, tx_out_index) TABLESPACE fastidx;

---

-- find views that refer to 'tx_in', will refer to 'tx_in_old' after swap
SELECT DISTINCT dependent_ns.nspname AS schema, dependent_view.relname AS view_name
FROM pg_depend
JOIN pg_rewrite ON pg_depend.objid = pg_rewrite.oid
JOIN pg_class AS dependent_view ON pg_rewrite.ev_class = dependent_view.oid
JOIN pg_class AS source_table ON pg_depend.refobjid = source_table.oid
JOIN pg_namespace dependent_ns ON dependent_ns.oid = dependent_view.relnamespace
WHERE source_table.relname = 'tx_in_old'
  AND dependent_view.relkind = 'v';

---

-- test query planner for partition pruning:

-- no real query site filters tx_in by its own id -- confirms the
-- own-id choice buys locality, not query-pruning, for this table.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_in WHERE id = 150000000;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_in_old WHERE id = 150000000;

-- the tx_in_id-primary case (tx.rs, txview.rs): expect Append across all
-- partitions -- confirms the doc's prediction, not a regression, since
-- own-id was never expected to prune this.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_in WHERE tx_in_id = 100000000;

-- the tx_out_id reverse-lookup case (list_addr_tx.rs, address.rs,
-- staking_view.rs, list_staking_tx.rs): also expect Append across all
-- partitions -- this is the one flagged as unfixable by ANY partition
-- key choice, since tx_out_id values don't concentrate by recency.
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM public.tx_in WHERE tx_out_id = 50000000 AND tx_out_index = 0;
