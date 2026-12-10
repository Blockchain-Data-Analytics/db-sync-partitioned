-- workload: tx_metadata_by_key
-- kind: read
-- params: metakey
-- origin: latest metadata entries for one label (partitioned by tx_id, so no pruning on key).

SELECT m.tx_id, m.key
FROM public.tx_metadata m
WHERE m.key = (:'metakey')::numeric
ORDER BY m.tx_id DESC
LIMIT 50;
