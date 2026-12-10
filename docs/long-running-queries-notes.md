# List of long-running queries


## tx_metadata

2026-07-22 20:25:16.498 GMT [1148984] cardano mainnet LOG:  duration: 16485.942 ms  execute 118: WITH deleted AS (  DELETE FROM tx_metadata  WHER
E id >= $1  RETURNING *)SELECT COUNT(*)::bigint FROM deleted

2026-07-22 19:39:27.454 GMT [1148984] cardano mainnet LOG:  duration: 50579.511 ms  execute 118: WITH deleted AS (  DELETE FROM tx_metadata  WHERE id >= $1  RETURNING *)SELECT COUNT(*)::bigint FROM deleted
2026-07-22 19:39:27.454 GMT [1148984] cardano mainnet DETAIL:  parameters: $1 = '137732268'

-> added index on (id)

CREATE INDEX idx_tx_metadata_id ON ONLY public.tx_metadata
    USING btree (id) TABLESPACE fastidx;
...
    
## ma_tx_out

2026-07-22 20:09:01.760 GMT [1148984] cardano mainnet LOG:  duration: 3433.253 ms  bind 89: WITH deleted AS (  DELETE FROM ma_tx_out  WHERE id >=
 $1  RETURNING *)SELECT COUNT(*)::bigint FROM deleted
2026-07-22 20:09:01.760 GMT [1148984] cardano mainnet DETAIL:  parameters: $1 = '1139976963'

## collateral_tx_in

2026-07-22 19:38:34.199 GMT [1148984] cardano mainnet LOG:  duration: 12790.771 ms  execute 91: SELECT id FROM collateral_tx_in WHERE tx_in_id >= $1 LIMIT 10000
2026-07-22 19:38:34.199 GMT [1148984] cardano mainnet DETAIL:  parameters: $1 = '123273394'

-> CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_collateral_tx_in_tx_in_id
    ON public.collateral_tx_in USING btree
    (tx_in_id ASC NULLS LAST)
    TABLESPACE fastidx;

## tx_out

2026-07-22 19:39:26.459 GMT [92611] cardano_preprod preprod LOG:  duration: 1673.158 ms  execute 35: INSERT INTO tx_out (tx_id, index, address, a
ddress_has_script, payment_cred, stake_address_id, value, data_hash, inline_datum_id, reference_script_id, consumed_by_tx_id)  SELECT tx_id, inde
x, address, address_has_script, payment_cred, stake_address_id, value, data_hash, inline_datum_id, reference_script_id, consumed_by_tx_id FROM UN
NEST ($1::bigint[], $2::bigint[], $3::text[], $4::boolean[], $5::bytea[], $6::bigint[], $7::numeric[], $8::bytea[], $9::bigint[], $10::bigint[], 
$11::bigint[]) AS t(tx_id, index, address, address_has_script, payment_cred, stake_address_id, value, data_hash, inline_datum_id, reference_scrip
t_id, consumed_by_tx_id)  RETURNING id
2026-07-22 19:39:26.459 GMT [92611] cardano_preprod preprod DETAIL:  parameters: $1 = '{6313463,6313463,6313464,6313464,6313465,6313465,6313466,6
313466,6313467,6313467,6313468,6313468}', $2 = '{0,1,0,1,0,1,0,1,0,1,0,1}', $3 = '{addr_test1wrkgqyfrz7qhlhu737nf4v5dllypylasaqruphlul5jhpeczfzjzl,addr_test1qr7c97zmce0qegxp72px8te6xa2lkk9htdh50gm99fy4nycufea8senk73se9h75r52nrf25908j6xs0m47z0ad9th5qwumnug,addr_test1qp4dh5etpe4g55cgsg4uhlfm0hrhzn35287ur57aksgqjwm2m0fjkrn23ffs3q3te07nklw8w98rg50ac8famdqspyasj9caxm,addr_test1qzjnwf8dx60gax4vhkcuphtg8tl3xw97mkpw0jul3r2emv49xujw6d5736d2e0d3crwkswhlzvutahvzul9elzx4nkeqhwwf4c,addr_test1wrkgqyfrz7qhlhu737nf4v5dllypylasaqruphlul5jhpeczfzjzl,addr_test1qzsez4u8uhhzgsdw5e34sej986yrcjk429harqnk6m2qfkdeglk4rvycslshy84anfq4m82gw3n3f0jen6wck3t5zkwssqh9lu,addr_test1wrkgqyfrz7qhlhu737nf4v5dllypylasaqruphlul5jhpeczfzjzl,addr_test1qzuary28svg9ctfp20keeheujq3y5n0hhn25sv7z7ha65gxvmpuw6mwfraeyywakyen4xat4vjgsetkf6ahh39g09easd499ds,addr_test1wrkgqyfrz7qhlhu737nf4v5dllypylasaqruphlul5jhpeczfzjzl,addr_test1qqpw5gr5g7k7u3nnp6x58z9yn3hfnemc6gac6pv8e69hh97c3hwedsfsfwd0hmmjdqcnnue2xudn5dhjf7w6vgfrntaqsryfw4,addr_test1qqt5krv93wuv7xj2f3pnx59rtg8jxkd6ucpk22vafczqnf40lm9phvz92z6355xptgv6nq0af3y0cek8g8r8hphg5jzsv24sr4,addr_test1qqt5krv93wuv7xj2f3pnx59rtg8jxkd6ucpk22vafczqnf40lm9phvz92z6355xptgv6nq0af3y0cek8g8r8hphg5jzsv24sr4}', $4 = '{t,f,f,f,t,f,t,f,t,f,f,f}', $5 = '{"\\xec80112317817fdf9e8fa69ab28dffc8127fb0e807c0dffcfd2570e7","\\xfd82f85bc65e0ca0c1f28263af3a3755fb58b75b6f47a3652a495993","\\x6adbd32b0e6a8a5308822bcbfd3b7dc7714e3451fdc1d3ddb410093b","\\xa53724ed369e8e9aacbdb1c0dd683aff1338bedd82e7cb9f88d59db2","\\xec80112317817fdf9e8fa69ab28dffc8127fb0e807c0dffcfd2570e7","\\xa1915787e5ee2441aea6635866453e883c4ad5516fd18276d6d404d9","\\xec80112317817fdf9e8fa69ab28dffc8127fb0e807c0dffcfd2570e7","\\xb9d1914783105c2d2153ed9cdf3c90224a4df7bcd54833c2f5fbaa20","\\xec80112317817fdf9e8fa69ab28dffc8127fb0e807c0dffcfd2570e7","\\x02ea207447adee46730e8d4388a49c6e99e778d23b8d0587ce8b7b97","\\x174b0d858bb8cf1a4a4c433350a35a0f2359bae60365299d4e0409a6","\\x174b0d858bb8cf1a4a4c433350a35a0f2359bae60365299d4e0409a6"}', $6 = '{NULL,539013,176318,176247,NULL,545132,NULL,544861,NULL,548399,548423,548423}', $7 = '{2000000,19614174,1000000,5555257117,2000000,87659356,2000000,185836884,2000000,9996856886,2000000,9997818780}', $8 = '{"\\x4d6fc9cab90771b5beb441b992707ea5da1e2157b638122ad8e33b877a9d1780",NULL,NULL,NULL,"\\x0935b2ae9847c655fe36d31e2348a2f0362fe7c627cfc55b3a58e91beeadca22",NULL,"\\x71bace3a214ccf9e7bb48da89304a6482aa8ff177758702a83d72ec1c966e564",NULL,"\\x7dfcb24b912b67ad15723a40c3c3438c1c6695a34199e53fbf08f69ce3a1ce29",NULL,NULL,NULL}', $9 = '{4910889,NULL,NULL,NULL,4910890,NULL,4910891,NULL,4910892,NULL,NULL,NULL}', $10 = '{NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL}', $11 = '{NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL}'

## tx

2026-07-22 19:39:44.191 GMT [1148984] cardano mainnet LOG:  duration: 1670.383 ms  execute 21: SELECT id FROM tx WHERE hash = $1
2026-07-22 19:39:44.191 GMT [1148984] cardano mainnet DETAIL:  parameters: $1 = '\xb6a330a406d09c422eff9ecd0bd5e66ee7f5a41ab62d176ed3580ceea6c304ec'

-> doing a REINDEX CONCURRENTLY TABLE public.tx;
