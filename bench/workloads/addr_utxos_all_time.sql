-- workload: addr_utxos_all_time
-- kind: read
-- params: address
-- origin: unbounded address lookup (no time window): stress case for tx_out.

SELECT txout.tx_id, txout.index, txout.value, txout.consumed_by_tx_id
FROM public.tx_out txout
WHERE txout.address = :'address'
ORDER BY txout.tx_id DESC
LIMIT 100;
