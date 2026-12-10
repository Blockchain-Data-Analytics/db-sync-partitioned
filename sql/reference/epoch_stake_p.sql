-- partition table public.epoch_stake

-- CREATE TABLE IF NOT EXISTS public.epoch_stake
-- (
--     id bigint NOT NULL DEFAULT nextval('epoch_stake_id_seq'::regclass),
--     addr_id bigint NOT NULL,
--     pool_id bigint NOT NULL,
--     amount lovelace NOT NULL,
--     epoch_no word31type NOT NULL,
--     CONSTRAINT epoch_stake_pkey PRIMARY KEY (id),
--     CONSTRAINT unique_epoch_stake UNIQUE (epoch_no, addr_id, pool_id)
-- )

-- TABLESPACE pg_default;

-- ALTER TABLE IF EXISTS public.epoch_stake
--     OWNER to cardano;

-- REVOKE ALL ON TABLE public.epoch_stake FROM readonly_users;

-- GRANT ALL ON TABLE public.epoch_stake TO cardano;

-- GRANT SELECT ON TABLE public.epoch_stake TO readonly_users;

CREATE TABLE epoch_stake_p (
    id bigint NOT NULL DEFAULT nextval('epoch_stake_id_seq'::regclass),
    addr_id bigint NOT NULL,
    pool_id bigint NOT NULL,
    amount lovelace NOT NULL,
    epoch_no word31type NOT NULL,
    CONSTRAINT epoch_stake_pkey PRIMARY KEY (id, epoch_no),
    CONSTRAINT unique_epoch_stake UNIQUE (epoch_no, addr_id, pool_id)
) PARTITION BY RANGE (epoch_no);

---
SELECT MIN(epoch_no) FROM public.epoch_stake; -- 210


DO $$
DECLARE
    i integer;
BEGIN
    FOR i IN 21..80 LOOP
        EXECUTE format(
            'CREATE TABLE epoch_stake_part_%s
             PARTITION OF epoch_stake_p
             FOR VALUES FROM (%s) TO (%s)',
            i*10,
            i*10,
            (i+1)*10
        );
    END LOOP;
END $$;

CREATE TABLE epoch_stake_part_0
PARTITION OF epoch_stake_p
FOR VALUES FROM (0) TO (210);

CREATE TABLE epoch_stake_part_default
PARTITION OF epoch_stake_p DEFAULT;

DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT inhrelid::regclass AS child
    FROM pg_inherits
    WHERE inhparent = 'epoch_stake_p'::regclass
  LOOP
    -- EXECUTE format('ALTER TABLE %s OWNER TO cardano_preprod', r.child);
    -- EXECUTE format('ALTER TABLE %s OWNER TO cardano_preview', r.child);
    EXECUTE format('ALTER TABLE %s OWNER TO cardano', r.child);
  END LOOP;
END $$;

---

INSERT INTO epoch_stake_p (
    id,
    addr_id,
    pool_id,
    amount,
    epoch_no
)
SELECT
    id,
    addr_id,
    pool_id,
    amount,
    epoch_no
FROM epoch_stake ORDER BY epoch_no, id;

-- INSERT 0 466781920
-- Query returned successfully in 47 min 5 secs.

-- count of original "epoch_stake": 466781920

---

SELECT COUNT(*) FROM epoch_stake; -- 466781920
SELECT COUNT(*) FROM epoch_stake_p; -- 466781920

---

BEGIN;

LOCK TABLE epoch_stake IN ACCESS EXCLUSIVE MODE;

ALTER TABLE epoch_stake RENAME TO epoch_stake_old;
ALTER TABLE epoch_stake_p RENAME TO epoch_stake;

COMMIT;

--

-- ALTER TABLE IF EXISTS public.epoch_stake
--     OWNER to cardano_preprod;
-- ALTER TABLE IF EXISTS public.epoch_stake
--     OWNER to cardano_preview;
ALTER TABLE IF EXISTS public.epoch_stake
    OWNER to cardano;

REVOKE ALL ON TABLE public.epoch_stake FROM readonly_users;
GRANT SELECT ON TABLE public.epoch_stake TO readonly_users;

-- REVOKE ALL ON TABLE public.epoch_stake FROM cardano_preprod;
-- REVOKE ALL ON TABLE public.epoch_stake FROM cardano_preview;
-- REVOKE ALL ON TABLE public.epoch_stake FROM cardano;
-- GRANT ALL ON TABLE public.epoch_stake TO cardano_preprod;
-- GRANT ALL ON TABLE public.epoch_stake TO cardano_preview;
GRANT ALL ON TABLE public.epoch_stake TO cardano;


---

DROP INDEX IF EXISTS public.idx_epoch_stake_addr_id;
CREATE INDEX IF NOT EXISTS idx_epoch_stake_addr_id
    ON public.epoch_stake USING btree
    (addr_id ASC NULLS LAST) TABLESPACE fastidx;

DROP INDEX IF EXISTS public.idx_epoch_stake_pool_id;
CREATE INDEX IF NOT EXISTS idx_epoch_stake_pool_id
    ON public.epoch_stake USING btree
    (pool_id ASC NULLS LAST) TABLESPACE fastidx;

---

-- test query planner for partition pruning:
EXPLAIN (ANALYZE, BUFFERS) SELECT SUM(amount) FROM public.epoch_stake WHERE pool_id = 333 AND epoch_no = 621;
"QUERY PLAN"
"Aggregate  (cost=15306.72..15306.73 rows=1 width=32) (actual time=1.114..1.115 rows=1 loops=1)"
"  Buffers: shared hit=554 read=3"
"  ->  Bitmap Heap Scan on epoch_stake_part_620 epoch_stake  (cost=50.78..15305.56 rows=462 width=7) (actual time=0.463..1.097 rows=56 loops=1)"
"        Recheck Cond: (pool_id = 333)"
"        Filter: ((epoch_no)::integer = 621)"
"        Rows Removed by Filter: 504"
"        Heap Blocks: exact=551"
"        Buffers: shared hit=554 read=3"
"        ->  Bitmap Index Scan on epoch_stake_part_620_pool_id_idx  (cost=0.00..50.66 rows=4564 width=0) (actual time=0.312..0.313 rows=560 loops=1)"
"              Index Cond: (pool_id = 333)"
"              Buffers: shared hit=3 read=3"
"Planning:"
"  Buffers: shared hit=351 read=4"
"Planning Time: 2.106 ms"
"Execution Time: 1.145 ms"
-- "sum"
-- 471027026158
-- Successfully run. Total query runtime: 43 msec.
-- 1 rows affected.

EXPLAIN (ANALYZE, BUFFERS) SELECT SUM(amount) FROM public.epoch_stake_old WHERE pool_id = 333 AND epoch_no = 621;
"QUERY PLAN"
"Aggregate  (cost=13621.16..13621.17 rows=1 width=32) (actual time=318.950..318.952 rows=1 loops=1)"
"  Buffers: shared read=1143"
"  ->  Bitmap Heap Scan on epoch_stake_old  (cost=12455.55..13620.42 rows=292 width=7) (actual time=236.926..318.892 rows=56 loops=1)"
"        Recheck Cond: ((pool_id = 333) AND ((epoch_no)::integer = 621))"
"        Heap Blocks: exact=56"
"        Buffers: shared read=1143"
"        ->  BitmapAnd  (cost=12455.55..12455.55 rows=292 width=0) (actual time=223.347..223.348 rows=0 loops=1)"
"              Buffers: shared read=1087"
"              ->  Bitmap Index Scan on ""idx_epoch_stake_pool_id-old""  (cost=0.00..1489.06 rows=137131 width=0) (actual time=167.809..167.809 rows=23751 loops=1)"
"                    Index Cond: (pool_id = 333)"
"                    Buffers: shared read=24"
"              ->  Bitmap Index Scan on ""idx_epoch_stake_epoch_no-old""  (cost=0.00..10966.10 rows=1014604 width=0) (actual time=54.717..54.717 rows=1354531 loops=1)"
"                    Index Cond: ((epoch_no)::integer = 621)"
"                    Buffers: shared read=1063"
"Planning:"
"  Buffers: shared hit=7"
"Planning Time: 0.517 ms"
"Execution Time: 318.992 ms"
-- "sum"
-- 471027026158
-- Successfully run. Total query runtime: 64 msec.
-- 1 rows affected.