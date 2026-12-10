-- partition table public.reward

CREATE TABLE reward_p (
    addr_id bigint NOT NULL,
    type rewardtype NOT NULL,
    amount lovelace NOT NULL,
    spendable_epoch integer NOT NULL,
    pool_id bigint NOT NULL,

    earned_epoch integer NOT NULL GENERATED ALWAYS AS (
        CASE
            WHEN type = 'refund' THEN spendable_epoch
            WHEN spendable_epoch >= 2 THEN spendable_epoch - 2
            ELSE 0
        END
    ) STORED,

	-- epoch_bucket integer NOT NULL,

    CONSTRAINT unique_reward_p UNIQUE (spendable_epoch, addr_id, type, pool_id)
) PARTITION BY RANGE (spendable_epoch);

---

DO $$
DECLARE
    i integer;
BEGIN
    FOR i IN 0..80 LOOP
        EXECUTE format(
            'CREATE TABLE reward_part_%s
             PARTITION OF reward_p
             FOR VALUES FROM (%s) TO (%s)',
            i*10,
            i*10,
            (i+1)*10
        );
    END LOOP;
END $$;

CREATE TABLE reward_part_default
PARTITION OF reward_p DEFAULT;

DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT inhrelid::regclass AS child
    FROM pg_inherits
    WHERE inhparent = 'reward'::regclass
  LOOP
    -- EXECUTE format('ALTER TABLE %s OWNER TO cardano_preprod', r.child);
    -- EXECUTE format('ALTER TABLE %s OWNER TO cardano_preview', r.child);
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

INSERT INTO reward_p (
    addr_id,
    type,
    amount,
    spendable_epoch,
    pool_id
)
SELECT
    addr_id,
    type,
    amount,
    spendable_epoch,
    pool_id
FROM reward;

---

SELECT COUNT(*) FROM reward; -- 433372408
SELECT COUNT(*) FROM reward_p; -- 433372408
SELECT COUNT(*) FROM reward_old; -- 433372408

---

BEGIN;

LOCK TABLE reward IN ACCESS EXCLUSIVE MODE;

ALTER TABLE reward RENAME TO reward_old;
ALTER TABLE reward_p RENAME TO reward;

COMMIT;

--

-- ALTER TABLE IF EXISTS public.reward
--     OWNER to cardano_preprod;
-- ALTER TABLE IF EXISTS public.reward
--     OWNER to cardano_preview;
ALTER TABLE IF EXISTS public.reward
    OWNER to cardano;

REVOKE ALL ON TABLE public.reward FROM readonly_users;

-- GRANT ALL ON TABLE public.reward TO cardano_preprod;
-- GRANT ALL ON TABLE public.reward TO cardano_preview;
GRANT ALL ON TABLE public.reward TO cardano;

GRANT SELECT ON TABLE public.reward TO readonly_users;

---

DROP INDEX IF EXISTS public.idx_reward_addr_id;
CREATE INDEX IF NOT EXISTS idx_reward_addr_id
    ON public.reward USING btree
    (addr_id ASC NULLS LAST);

DROP INDEX IF EXISTS public.idx_reward_earned_epoch;
CREATE INDEX IF NOT EXISTS idx_reward_earned_epoch
    ON public.reward USING btree
    (earned_epoch ASC NULLS LAST);

DROP INDEX IF EXISTS public.idx_reward_pool_id;
CREATE INDEX IF NOT EXISTS idx_reward_pool_id
    ON public.reward USING btree
    (pool_id ASC NULLS LAST);

DROP INDEX IF EXISTS public.idx_reward_spendable_epoch;
CREATE INDEX IF NOT EXISTS idx_reward_spendable_epoch
    ON public.reward USING btree
    (spendable_epoch ASC NULLS LAST);

---

-- test query planner for partition pruning:

EXPLAIN (ANALYZE, BUFFERS) SELECT SUM(amount) FROM public.reward WHERE pool_id = 333 AND spendable_epoch = 621;


EXPLAIN (ANALYZE, BUFFERS) SELECT SUM(amount) FROM public.reward WHERE pool_id = 333 AND epoch_bucket = 62;

---

-- repair: unique_reward constraint exists on parent but has no attached
-- partition indexes (constraint/parent index present, per-partition indexes
-- missing). Same pattern as tx_out_p.sql's idx_tx_out_stake_address_id repair,
-- except the parent index+constraint already exist here, so no "ON ONLY"
-- stub step is needed -- just build + attach the missing children.

-- 0. diagnose: parent index validity and how many children are attached
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indexrelid = 'unique_reward'::regclass;
-- indexrelid   | indisvalid
-- ---------------+------------
-- unique_reward | t


SELECT count(*) FROM pg_inherits WHERE inhparent = 'reward'::regclass; -- total partitions, expect 82
-- 82
SELECT count(*) FROM pg_inherits WHERE inhparent = 'unique_reward'::regclass; -- currently attached, expect 0
-- 82

-- 1. build the unique index on every partition, one CONCURRENTLY build at a
-- time (psql only, not a DO block: CONCURRENTLY can't run inside a transaction):
SELECT format(
    'CREATE UNIQUE INDEX CONCURRENTLY %I ON %I (spendable_epoch, addr_id, type, pool_id);',
    c.relname || '_unique_reward_idx', c.relname
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'reward'::regclass
ORDER BY c.relname;
\gexec

-- 2. attach each to the existing parent constraint index (fast, catalog-only):
SELECT format(
    'ALTER INDEX unique_reward ATTACH PARTITION %I;',
    c.relname || '_unique_reward_idx'
)
FROM pg_inherits i
JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'reward'::regclass
ORDER BY c.relname;
\gexec

-- 3. confirm valid + all partitions attached (parent index/constraint flips
-- to indisvalid=true automatically once every child is attached, no ADD
-- CONSTRAINT step needed since the constraint already exists on the parent)
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indexrelid = 'unique_reward'::regclass;

SELECT count(*) FROM pg_inherits WHERE inhparent = 'unique_reward'::regclass;
-- must equal count from step 0 (82)


-- fixing the REPLICA IDENTITY on all partitions:
-- uses the index "unique_reward"
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT c.relname AS child, ci.relname AS idx
    FROM pg_inherits i
    JOIN pg_class c ON c.oid = i.inhrelid
    JOIN pg_index pgi ON pgi.indrelid = c.oid
    JOIN pg_class ci ON ci.oid = pgi.indexrelid
    JOIN pg_inherits ii ON ii.inhrelid = pgi.indexrelid AND ii.inhparent = 'unique_reward'::regclass
    WHERE i.inhparent = 'reward'::regclass
  LOOP
    EXECUTE format('ALTER TABLE %I REPLICA IDENTITY USING INDEX %I', r.child, r.idx);
  END LOOP;
END $$;

-- checking the use of the index (i) on the parent and all partitions:
-- relreplident: d=default(needs PK), n=nothing, f=full, i=uses index
SELECT c.relname, c.relreplident
FROM pg_class c
WHERE c.oid = 'reward'::regclass
   OR c.oid IN (SELECT inhrelid FROM pg_inherits WHERE inhparent = 'reward'::regclass)
ORDER BY c.relname;
