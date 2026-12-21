# Motivating example queries

Two read queries from our API which summarize UTxOs for an address, or list rewards on a staking address. The queries are limited to pages so a user or their agent can iterate through the results. This implies that the query should return fast and not travers the whole data space available. This is excactly what partitioning should achieve: the data is organized in chronological order like an append-only blockchain behaves. And, the reading queries touch only the data of interest. So scanning through an index and accessing data becomes a smaller job and touches less memory and storage buffers, thus becoming "fast".

| File | What it returns | Needs |
|---|---|---|
| `list_address_utxos.sql` | Unspent outputs of an address, one page | partitioned `tx_out`, `tx_in`, `ma_tx_out` |
| `list_staking_rewards.sql` | Rewards and withdrawals of a stake address in a time window | `analytics.block_tx_ranges`, partitioned `reward`, `tx` |

## Preliminary results

Status: preliminary. One run each, 2026-12-18, on a partitioned mainnet database (PostgreSQL 16, db-sync schema 15.47)
as a read-only user, one sample address and one sample stake address. Plans were taken with
`EXPLAIN (ANALYZE, BUFFERS)` on a warm cache, so every buffer was a cache hit. There is no comparison with an
unpartitioned database yet, so these numbers say nothing about speed-up.

| | `list_address_utxos.sql` | `list_staking_rewards.sql` |
|---|---|---|
| Shared buffers | 312,820 hit (about 2.4 GB), 0 read | 361 hit, 0 read |
| Execution / planning time | 72.9 ms / 28.9 ms | 2.5 ms / 8.4 ms |
| Partition pruning | none for `tx_in` | 111 plan nodes "never executed" |
| First run on a cold cache | about 27 s | 5 to 10 s |

### `list_address_utxos.sql`

- The address has about 5,500 outputs. `consumed_by_tx_id IS NULL` removes 3,720, which leaves 1,771 candidates for
  the `NOT EXISTS (... tx_in ...)` spent-check.
- The spent-check takes about 97% of all buffers (312,813 of 312,820).
- `tx_in` is partitioned by `id`, but the probe is on `tx_out_id`, so partitions cannot be pruned. Each of the
  1,771 probes visits about 56 `tx_in` partitions, around 100,000 index lookups. This is the likely cause of the
  slow cold run: the cold pages are those partition indexes.
- Ideas, not tried: skip the `tx_in` check where `consumed_by_tx_id` is reliably populated, or bound the probe
  with `analytics.tx_tx_in_ranges` (a spending `tx_in.id` cannot come before the range of the creating tx).

### `list_staking_rewards.sql`

- Pruning works. Only the epoch partitions of `reward` and the block range of `tx` that the window needs are executed.
- The 5 to 10 s timings seen first were cold cache, not plan cost. A stake address without rewards still pays for
  the epoch series and the per-epoch probes.

## Split versions: explicit bounds in a separate step

`list_address_utxos_split.sql` and `list_staking_rewards_split.sql` do the same job in two steps in one transaction.
Step 1 is a small query that resolves the bounds (`\gset` stores them as psql variables). Step 2 gets them as literals,
so partitions are pruned at plan time and do not depend on the planner finding it. Result rows are identical to the
originals for every case below.

Test: 2026-12-18, same mainnet database and session as above, `EXPLAIN (ANALYZE, BUFFERS)` of each statement.
10 addresses (every 36th `addr1` address of the benchmark seed list, so mixed activity) and 8 stake addresses with a reward
in epoch 670, window from 2026-09-01. Buffers are hit + read.

**Caveat on times.** In this first test the original ran first and the split second for every case, so the split found a
warmer cache (its reads are all 0). Only buffers are a fair comparison there. The execution times of the tables below
show the effect of caching more than of the query shape. The alternating timing run further down corrects this.

### UTxOs of an address (step 2 only, and step 1)

| Case | Buffers original | Buffers split | Step 1 buffers | Exec original (reads) | Exec split | Plan original / split / step 1 |
|---|---|---|---|---|---|---|
| a1 | 312,820 | 20,360 | 8,067 | 74 ms (0) | 29 ms | 33 / 14 / 17 ms |
| a2 | 1,558 | 217 | 117 | 659 ms (130) | 22 ms | 22 / 14 / 10 ms |
| a3 | 802 | 129 | 75 | 495 ms (97) | 23 ms | 20 / **393** / 10 ms |
| a4 | 83,517 | 19,653 | 7,039 | **21,592 ms** (8,205) | 62 ms | 19 / 115 / 11 ms |
| a5 | 750 | 279 | 72 | 737 ms (123) | 24 ms | 21 / **336** / 11 ms |
| a6 | 3,833 | 354 | 82 | 890 ms (134) | 22 ms | 21 / 15 / 13 ms |
| a7 | 512 | 257 | 241 | 1,280 ms (244) | 22 ms | 22 / 14 / 10 ms |
| a8 | 364 | 94 | 93 | 496 ms (89) | 23 ms | 20 / 15 / 10 ms |
| a9 | 17,109 | 982 | 340 | 1,417 ms (520) | 22 ms | 19 / 13 / 10 ms |
| a10 | 192,697 | 7,608 | 1,189 | 6,921 ms (3,433) | 25 ms | 19 / 16 / 11 ms |

- Buffers: the split step 2 needs 1.2 to 25 times fewer than the original in all 10 cases; step 1 adds 0.4 to 40 percent
  of the split's buffers (step 1 scans the address rows once, so it grows with the number of outputs of the address).
  Even with step 1 added, the total is below the original in every case (a7: 498 against 512 is nearly even).
- The two heavy cases (a4, a10) went from 21.6 s and 6.9 s with many disk reads to about 60 and 25 ms. Most of that is cache
  warmth (see caveat), but the original also touched 4 to 25 times more pages to get there.
- Planning is the cost of the split: each step is planned separately (about 10 ms for step 1 and 14 ms for step 2,
  against about 20 ms for the original). For addresses that are cheap anyway, the two plans cost as much as the
  buffers saved. Three planning times (a3, a4, a5: 115 to 393 ms) are outliers, probably partition catalog entries
  not yet loaded in the backend; not investigated.

### Rewards of a stake address

| Case | Buffers original | Buffers split | Step 1 buffers | Exec original (reads) | Exec split | Plan original / split / step 1 |
|---|---|---|---|---|---|---|
| r1 | 368 | 259 | 14 | 4.1 ms (0) | 0.6 ms | 28.4 / 3.6 / 0.7 ms |
| r2 | 199 | 163 | 14 | 694 ms (73) | 0.5 ms | 4.9 / 3.9 / 0.2 ms |
| r3 | 382 | 266 | 14 | 1,755 ms (197) | 0.7 ms | 4.8 / 2.9 / 0.7 ms |
| r4 | 136 | 128 | 14 | 687 ms (54) | 0.5 ms | 5.0 / 3.1 / 0.3 ms |
| r5 | 398 | 270 | 14 | 1,664 ms (191) | 0.7 ms | 5.3 / 3.0 / 0.3 ms |
| r6 | 163 | 143 | 14 | 433 ms (48) | 0.5 ms | 5.6 / 3.4 / 0.3 ms |
| r7 | 163 | 143 | 14 | 563 ms (45) | 0.8 ms | 5.4 / 5.0 / 0.5 ms |
| r8 | 135 | 127 | 14 | 451 ms (53) | 0.8 ms | 8.8 / 5.6 / 0.5 ms |

- The gain is small: 5 to 30 percent fewer buffers, plus 14 for step 1. The original is already well pruned
  (see the first section). The 0.4 to 1.8 s of the original are disk reads on first touch, not plan cost, and
  the split's 0.5 ms is mostly the warm cache. The planning time is lower by 1 to 3 ms, the first original run
  (r1) aside.
- Conclusion for rewards: the split does not hurt, but it is not worth a second statement on this evidence.
  The stake addresses of the seed list (8 more cases, not shown) have no rewards at all; they cost about 100 buffers either way.

### Alternating timing run

To remove the order effect: for every case, original and split ran alternately, four times each (8 runs), starting with
the original in odd cases and with the split in even cases. Wall time of the whole request as seen by the client
(`clock_timestamp()` before and after, includes both steps and `BEGIN`/`COMMIT` of the split and the round trips), one run each,
2026-12-18, directly after the runs above, so **every page was already in cache**: this is warm-cache timing only.
Order of the four values is run 1 to run 4.

UTxOs of an address:

| Case | Original, runs 1-4 (ms) | Split, runs 1-4 (ms) | Median original | Median split | Ratio split / original |
|---|---|---|---|---|---|
| a1 | 209 / 102 / 121 / 144 | 85 / 78 / 134 / 114 | 133 | 99 | 0.75 |
| a2 | 96 / 101 / 99 / 100 | 73 / 106 / 108 / 105 | 99 | 106 | 1.06 |
| a3 | 94 / 60 / 55 / 56 | 65 / 55 / 50 / 55 | 58 | 55 | 0.95 |
| a4 | 104 / 115 / 138 / 122 | 123 / 118 / 163 / 132 | 118 | 128 | 1.08 |
| a5 | 58 / 70 / 59 / 57 | 67 / 68 / 70 / 64 | 58 | 68 | 1.16 |
| a6 | 56 / 58 / 62 / 66 | 60 / 59 / 60 / 59 | 60 | 59 | 0.99 |
| a7 | 70 / 60 / 59 / 57 | 59 / 65 / 58 / 58 | 59 | 59 | 0.99 |
| a8 | 62 / 59 / 58 / 54 | 55 / 61 / 50 / 50 | 58 | 53 | 0.90 |
| a9 | 58 / 53 / 54 / 58 | 57 / 52 / 56 / 58 | 56 | 56 | 1.01 |
| a10 | 79 / 86 / 94 / 100 | 63 / 53 / 64 / 65 | 90 | 64 | 0.71 |

Rewards of a stake address:

| Case | Original, runs 1-4 (ms) | Split, runs 1-4 (ms) | Median original | Median split | Ratio split / original |
|---|---|---|---|---|---|
| r1 | 48 / 15 / 13 / 24 | 22 / 8 / 10 / 17 | 20 | 14 | 0.68 |
| r2 | 11 / 11 / 16 / 11 | 9 / 8 / 10 / 12 | 11 | 10 | 0.85 |
| r3 | 13 / 12 / 16 / 18 | 14 / 10 / 12 / 8 | 14 | 11 | 0.74 |
| r4 | 10 / 16 / 9 / 12 | 12 / 13 / 9 / 11 | 11 | 12 | 1.05 |
| r5 | 16 / 17 / 11 / 17 | 9 / 9 / 14 / 8 | 17 | 9 | 0.52 |
| r6 | 13 / 16 / 14 / 13 | 14 / 9 / 11 / 15 | 14 | 13 | 0.92 |
| r7 | 16 / 15 / 13 / 12 | 11 / 12 / 13 / 8 | 14 | 11 | 0.81 |
| r8 | 11 / 11 / 16 / 10 | 9 / 11 / 9 / 8 | 11 | 9 | 0.79 |

- Warm cache, the split is not faster for most addresses: the median over the 10 cases is 60 ms for the original and
  62 ms for the split. Only the two addresses with the most buffers gain clearly (a1 133 to 99 ms, a10 90 to 64 ms).
  For small addresses (a5, a6, a7, a9: about 55 to 70 ms either way) the second plan and the extra round trips cost as
  much as the buffers saved. a2 and a4 are slightly slower with the split (1.06 and 1.08).
- Rewards: median 14 ms for the original and 11 ms for the split; the split is faster in 7 of 8 cases, by up to 48 percent,
  but the absolute gain is a few ms and within the spread of single runs.
- The runs do not trend: after the first run, the values stay flat. The first run of the original in a1, a3 and r1 is
  the slowest (209, 94, 48 ms), which is the cost of a plan that is not cached in the backend yet.
- Single runs vary by 10 to 20 percent between repeats; differences below that are noise.
- Reading: for a public API the typical request is cheap either way, but any user can query a heavy address. The split
  cuts that tail: the three heaviest addresses (a1, a10, a4) need 312,820, 192,697 and 83,517 buffers with the original
  and 20,360, 7,608 and 19,653 with the split (step 2; step 1 adds 8,067, 1,189 and 7,039). Less data touched per
  request means less cold I/O and less cache pollution for other users. It works as risk management against the extreme
  of the distribution, not as a speed-up of the median request.
  Under load the cache is effectively smaller than in these runs: other queries compete for it, so the warm times above
  are a best case, and the buffer counts matter more than the times. On this instance `shared_buffers` is 1,048,576
  pages (8 GiB), so one request of the original touches 30 percent of it for a1 (312,820 pages), 18 percent for a10 and 8 percent
  for a4; the split needs 2.0, 0.7 and 1.9 percent. (The pages counted are buffer accesses; the same page hit several times
  is counted each time, so the share of distinct pages is lower.)
  What supports it: buffers (all cases) and warm times (a1, a10). What does not yet: a4 is not faster warm despite 4 times
  fewer buffers, a cold run of the split was not measured, and no address with millions of outputs was tested.

### Cold addresses

20 other addresses of the seed list (every 18th starting at the 9th; none queried before in this session). Per
address four runs in order: first variant, other variant, first variant, other variant; the first variant alternates
(original in odd cases, split in even cases). Cell format: wall time / block reads of the whole database during the run
(`pg_stat_database.blks_read`, so other sessions add some noise). Run 1 of the first variant is cold; run 1 of the other
variant already finds the pages that the first one loaded, so the comparison of cold costs is between the odd and the
even cases, not within a row.

| Case | First | First, run 1 (time / reads) | Other, run 1 | First, run 2 | Other, run 2 |
|---|---|---|---|---|---|
| c1 | orig | 30.4 s / 17,869 | split: 117 ms / 0 | 220 ms / 0 | 90 ms / 0 |
| c2 | split | 814 ms / 73 | orig: 66 ms / 0 | 65 ms / 0 | 58 ms / 0 |
| c3 | orig | 576 ms / 154 | split: 63 ms / 0 | 59 ms / 0 | 54 ms / 0 |
| c4 | split | timeout 120 s / 433,362 | orig: timeout 120 s / 393,363 | timeout 120 s / 544,066 | 113.5 s / 3,289,473 |
| c5 | orig | 7.5 s / 9,527 | split: 82 ms / 0 | 60 ms / 0 | 61 ms / 0 |
| c6 | split | 7.9 s / 4,318 | orig: 74 ms / 2 | 58 ms / 0 | 72 ms / 0 |
| c7 | orig | 4.6 s / 6,073 | split: 66 ms / 0 | 82 ms / 0 | 64 ms / 0 |
| c8 | split | 4.3 s / 6,892 | orig: 97 ms / 0 | 61 ms / 0 | 100 ms / 0 |
| c9 | orig | 370 ms / 49 | split: 773 ms / 225 | 64 ms / 0 | 78 ms / 0 |
| c10 | split | 906 ms / 65 | orig: 59 ms / 0 | 56 ms / 0 | 58 ms / 0 |
| c11 | orig | 5.2 s / 9,905 | split: 88 ms / 0 | 181 ms / 0 | 89 ms / 0 |
| c12 | split | 1276 ms / 375 | orig: 56 ms / 0 | 68 ms / 0 | 59 ms / 0 |
| c13 | orig | 396 ms / 106 | split: 54 ms / 0 | 56 ms / 0 | 54 ms / 0 |
| c14 | split | 17.5 s / 59,357 | orig: 592 ms / 0 | 173 ms / 0 | 515 ms / 0 |
| c15 | orig | 5.5 s / 13,546 | split: 79 ms / 0 | 154 ms / 0 | 78 ms / 0 |
| c16 | split | 1111 ms / 93 | orig: 57 ms / 0 | 51 ms / 0 | 56 ms / 0 |
| c17 | orig | 51.3 s / 164,075 | split: timeout 120 s / 1,065,639 | 4.2 s / 183,467 | timeout 120 s / 1,045,500 |
| c18 | split | timeout 120 s / 1,278,751 | orig: 63.2 s / 85,703 | timeout 120 s / 1,456,531 | 2.4 s / 82,988 |
| c19 | orig | 17.2 s / 300,823 | split: timeout 120 s / 1,742,416 | 7.0 s / 317,952 | timeout 120 s / 1,761,218 |
| c20 | split | 985 ms / 0 | orig: 73 ms / 823 | 58 ms / 0 | 63 ms / 0 |

The split in c4, c17, c18 and c19 is the **first version of step 1, which had a defect** (next section); those four cells do not
describe the current split.

- Cold, the cost follows how much of the address the query has to read: c1 original 30 s (17,869 reads), c5, c7, c11, c15
  4.6 to 7.5 s (6,000 to 13,500 reads) for the original; c6, c8, c14 4.3 to 17.5 s (4,300 to 59,000 reads) for the split.
  Light cases are under 1.3 s either way. By these numbers, cold, neither version is generally cheaper:
  the first run reads the pages of the address, whichever statement does it. Second runs are warm for both (50 ms to 0.5 s).
- The partitioned database is read-only to me, so the cache could not be emptied; "cold" here means addresses not
  queried before.

### Defect found in step 1 of the split (fixed)

`min(tx_id)` over the address rows was planned by PostgreSQL as an ordered scan of the `tx_id` index across all partitions,
filtered by address (the min/max index optimization). For an address with few unspent outputs that reads most of `tx_out`:
four addresses (c4, c17, c18, c19) ran into the 120 s timeout in step 1 with 0.4 to 1.7 million block reads. The original
finished in 17 to 63 s for c17 to c19; for c4 it also hit the timeout on its first (cold) run. Adding `OFFSET 0` inside the aggregate (`list_address_utxos_split.sql`) makes it use the address index.
The earlier tables in this file (a1 to a10) did not show it because those addresses have unspent outputs early in the
index order.

Heavy addresses after the fix (three runs, alternating; the pages of c17 to c19 were partly loaded by the earlier
original runs; blocks read per run in brackets for c4):

| Case | Split, runs 1 / 2 / 3 | Original, runs 1 / 2 / 3 |
|---|---|---|
| c4 | 24.8 s / 22.0 s / 21.6 s (1.14 to 1.17 M blocks per run) | 35.3 s / 34.1 s / 33.7 s (2.7 to 3.0 M blocks per run) |
| c17 | 9.4 s (183k reads) / 0.70 s / 0.68 s | 1.6 s / 1.5 s / 1.5 s |
| c18 | 6.7 s (67k reads) / 1.0 s / 1.0 s | 0.57 s / 0.56 s / 0.64 s |
| c19 | 13.7 s (632k reads) / 4.6 s / 4.3 s | 4.9 s / 3.6 s / 4.0 s |

- c4 is the case of a working set larger than the cache: every run reads millions of blocks again, original and split alike,
  and the split reads 2.5 times fewer blocks and is 1.5 times faster. This is the cache-too-small case.
- c17 to c19: the split is not generally faster. Its step 1 reads the address rows once more (its first run is expensive
  where the original had not loaded those pages); warm, it is faster for c17 (0.7 against 1.5 s), slower for c18
  (1.0 against 0.6 s) and equal for c19. For these addresses the dominant cost is reading the address rows
  themselves, which both versions do.

### Cache pollution

Six polluter sessions ran in a loop for the whole test (about 12 minutes in total). Each read a random range of
1,000,000 `tx_out` ids through the index, about 5,400 block reads per second for the database, so 8 GiB
of `shared_buffers` turned over in about 3 to 4 minutes. An earlier attempt with polluters that stopped at their first statement
timeout was discarded: the measurement ran after they had died. Here all six were still running after the measurement.

Check before the measurement: the original for a1 read 11,832 of 312,751 pages from disk (3.8 percent; it read none without
pollution), so the pollution does evict part of the working set. The measurement then ran as before (6 addresses, original
and split alternating, 4 runs each, wall time in ms, runs 1 to 4):

| Case | Original, runs 1-4 | Split, runs 1-4 | Median original | Median split | Ratio |
|---|---|---|---|---|---|
| a1 | 170 / 104 / 154 / 118 | 85 / 77 / 80 / 71 | 136 | 78 | 0.58 |
| a2 | 65 / 63 / 58 / 59 | 80 / 53 / 56 / 51 | 61 | 54 | 0.89 |
| a4 | 113 / 102 / 97 / 105 | 619 / 108 / 108 / 111 | 103 | 109 | 1.06 |
| a6 | 60 / 56 / 56 / 56 | 65 / 54 / 52 / 49 | 56 | 53 | 0.95 |
| a9 | 76 / 66 / 66 / 78 | 53 / 61 / 57 / 57 | 71 | 57 | 0.80 |
| a10 | 82 / 81 / 81 / 96 | 283 / 53 / 52 / 53 | 82 | 53 | 0.65 |

- Result: almost the same as without pollution (a1 136 against 133 ms for the original, 78 against 99 ms for the split). The
  only effect is on the first run of the variant that ran first in a case: 619 ms (a4) and 283 ms (a10) for the split, which had
  to reload evicted pages. From the second run on the pages are back, and the final `EXPLAIN` of a1 shows 312,820 hits and no read
  for the original, and 20,372 hits for the split, with all six polluters still active.
- Reason: a request touches its pages again and again, so they stay in the cache; random reads of other
  data at this rate (about 42 MB/s) do not push out pages that are in use. The pollution therefore did not shrink the cache
  for the heavy addresses a1, a4, a10 (working sets of 2.4 GB or less of buffer accesses).
- What it does not show: pollution at a much higher rate or with many concurrent heavy requests, where the working
  sets of the requests together exceed `shared_buffers`. The case c4 above is that situation for one request alone:
  millions of block reads in every run, and the split reads 2.5 times fewer blocks.

### What is not tested

- A cold cache for rewards (only addresses were tested), and many concurrent heavy requests whose working sets together
  exceed the cache (the pollution above was single-request, light random reads).
- The same comparison on an unpartitioned database; the splits have not been compared against stock tables.
- Addresses with millions of outputs (exchange wallets); none of the 10 is of that size (largest: a1 with 1,771 candidates).
- Whether the application can keep the bounds step from costing a round trip (both steps in one transaction on one connection).
