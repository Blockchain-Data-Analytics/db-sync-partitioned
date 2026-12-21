-- example: unspent outputs (UTxOs) of an address, one page
-- usage:
--   psql "$DSN" -v address='addr1...' -v offset=0 -v limit=21 -f sql/examples/list_address_utxos.sql
-- Fetch page_size+1 rows (limit = page_size + 1): an extra row means "has next page". No COUNT(*).
--
-- Spent check: needs both tx_out.consumed_by_tx_id IS NULL and no tx_in row. Depending on db-sync's
-- consumed_by_tx_id setting and migration state, spending is recorded in tx_in only, in consumed_by_tx_id only,
-- or in both; checking both gives the right answer on any of them with one query shape.
--
-- Payment credential variant: replace the address filter with
--   txout.payment_cred = decode(:'cred_hex', 'hex') AND txout.address_has_script = :is_script
--
-- JIT: SET LOCAL jit = off. JIT compilation (hundreds of ms) dwarfs the execution time (ms) of a multi-CTE
-- query that runs once per request.
BEGIN;
SET LOCAL jit = off;

WITH filtered AS MATERIALIZED (
    SELECT txout.id, txout.tx_id, txout.index, txout.address, txout.value,
           txout.data_hash, txout.inline_datum_id, txout.reference_script_id
    FROM public.tx_out txout
    WHERE txout.address = :'address'
      AND txout.consumed_by_tx_id IS NULL
      AND NOT EXISTS (
          SELECT 1 FROM public.tx_in txin
          WHERE txin.tx_out_id = txout.tx_id AND txin.tx_out_index = txout.index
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
    WHERE maout.tx_out_id = paged.id  -- ma_tx_out is partitioned by tx_out_id: pruned per output
) assets ON true
ORDER BY paged.tx_hash, paged.index;

COMMIT;
