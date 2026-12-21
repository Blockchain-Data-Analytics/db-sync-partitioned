-- example: unspent outputs of an address, one page; two steps with explicit bounds
-- usage: same as list_address_utxos.sql
--   psql "$DSN" -v address='addr1...' -v offset=0 -v limit=21 -f sql/examples/list_address_utxos_split.sql
--
-- Step 1 finds the oldest candidate output of the address and from it a lower bound for tx_in.id
-- (analytics.tx_tx_in_ranges, sql/reference/tx_tx_in_out_ranges.sql). A spending tx_in row always has a
-- higher id than the first tx_in row of the window of the creating tx, so older tx_in partitions cannot
-- hold a spend. Step 2 puts the bound into the spent-check as a literal: tx_in is partitioned by id, the
-- probe is on tx_out_id, so without it every probe visits every tx_in partition.
-- The anchor lookup takes the newest anchor at or below the tx id, so a missing window only widens the bound.
-- Both steps run in one transaction.
BEGIN;
SET LOCAL jit = off;

-- step 1: bounds (psql \gset stores the columns as variables)
SELECT COALESCE((
         SELECT r.min_tx_in_id FROM analytics.tx_tx_in_ranges r
         WHERE r.min_tx_id <= c.min_tx_id
         ORDER BY r.min_tx_id DESC LIMIT 1), 0) AS min_tx_in_id
FROM (
    -- OFFSET 0 is a fence: without it the planner turns min() into an ordered scan of the tx_id index over
    -- all partitions, filtered by address, which reads most of tx_out for an address with few unspent outputs.
    SELECT COALESCE(min(s.tx_id), 0) AS min_tx_id
    FROM (
        SELECT txout.tx_id
        FROM public.tx_out txout
        WHERE txout.address = :'address'
          AND txout.consumed_by_tx_id IS NULL
        OFFSET 0
    ) s
) c
\gset

-- step 2: data, with the bound as a literal
WITH filtered AS MATERIALIZED (
    SELECT txout.id, txout.tx_id, txout.index, txout.address, txout.value,
           txout.data_hash, txout.inline_datum_id, txout.reference_script_id
    FROM public.tx_out txout
    WHERE txout.address = :'address'
      AND txout.consumed_by_tx_id IS NULL
      AND NOT EXISTS (
          SELECT 1 FROM public.tx_in txin
          WHERE txin.id >= :min_tx_in_id
            AND txin.tx_out_id = txout.tx_id AND txin.tx_out_index = txout.index
      )
),
paged AS (
    SELECT f.id, f.index, f.address, f.value, f.data_hash, f.inline_datum_id,
           f.reference_script_id, tx.hash AS tx_hash
    FROM filtered f
    JOIN public.tx tx ON tx.id = f.tx_id
    ORDER BY tx.hash, f.index
    OFFSET :offset LIMIT :limit
)
SELECT encode(paged.tx_hash,'hex') AS tx_hash, paged.index::int4 AS output_index, paged.address,
       paged.value::text AS lovelace,
       encode(paged.data_hash,'hex') AS datum_hash,
       encode(sc.hash,'hex') AS reference_script_hash,
       encode(d.bytes,'hex') AS inline_datum,
       sc.type::text AS reference_script_type,
       COALESCE(assets.assets, '[]') AS assets
FROM paged
LEFT JOIN public.datum d ON d.id = paged.inline_datum_id
LEFT JOIN public.script sc ON sc.id = paged.reference_script_id
LEFT JOIN LATERAL (
    SELECT json_agg(json_build_object(
        'policy_id', encode(ma.policy,'hex'),
        'asset_name', encode(ma.name,'hex'),
        'quantity', maout.quantity::text
    )) AS assets
    FROM public.ma_tx_out maout
    JOIN public.multi_asset ma ON ma.id = maout.ident
    WHERE maout.tx_out_id = paged.id
) assets ON true
ORDER BY paged.tx_hash, paged.index;

COMMIT;
