-- workload: tx_by_hash
-- kind: read
-- params: txhash
-- origin: lookup by a column that is NOT the partition key; every partition's hash index gets probed.
-- Expected to be the worst case for id-range partitioning: tracks the cost of partitioning.

SELECT tx.id, tx.block_id, tx.block_index, tx.fee, tx.out_sum
FROM public.tx tx
WHERE tx.hash = decode(:'txhash', 'hex');
