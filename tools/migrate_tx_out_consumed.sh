#!/usr/bin/env bash
set -u

START_TIME=$(date +%s)
GOAL=$(psql -X -t -A -c "SELECT max(id) FROM tx_in;")
echo "goal: ${GOAL} records"
BINWIDTH=10000
TxInA=304140001
TxInDone=0
LOGFILE="migrate_tx_out_consumed.progress"
touch "$LOGFILE"

while [ "$TxInA" -lt "$GOAL" ]; do
    TxInO=$((TxInA + BINWIDTH - 1))

    if grep -qx "${TxInA}-${TxInO}" "$LOGFILE"; then
        echo "skip ${TxInA}-${TxInO} (already done)"
        TxInA=$((TxInO + 1))
        continue
    fi

    #Q="UPDATE tx_out t SET consumed_by_tx_id = ti.tx_in_id
    #   FROM tx_in ti
    #   WHERE t.tx_id = ti.tx_out_id
    #     AND t.index = ti.tx_out_index
    #     AND t.consumed_by_tx_id IS NULL
    #     AND ti.id BETWEEN ${TxInA} AND ${TxInO};"
    Q="SET enable_hashjoin = off;
       SET enable_mergejoin = off;
       UPDATE tx_out t SET consumed_by_tx_id = ti.tx_in_id
       FROM tx_in ti
       WHERE t.tx_id = ti.tx_out_id
         AND t.index = ti.tx_out_index
         AND t.consumed_by_tx_id IS NULL
         AND ti.id BETWEEN ${TxInA} AND ${TxInO};"

    echo "going from ${TxInA} to ${TxInO}"
    OUT=$(psql -v ON_ERROR_STOP=1 -X -q -c "$Q" 2>&1)
    RC=$?

    if [ $RC -ne 0 ]; then
        echo "ERROR in range ${TxInA}-${TxInO}:"
        echo "$OUT"
        exit 1
    fi

    echo "$OUT"
    echo "${TxInA}-${TxInO}" >> "$LOGFILE"

    TxInDone=$((TxInDone + BINWIDTH))
    NOW=$(date +%s)
    ELAPSED=$((NOW - START_TIME))
    REMAINING=$((GOAL - TxInO))

    awk -v done="$TxInDone" -v elapsed="$ELAPSED" -v remaining="$REMAINING" -v pos="$TxInO" -v goal="$GOAL" 'BEGIN {
        pct = (goal > 0) ? (pos / goal * 100) : 0
        if (elapsed <= 0 || done <= 0) { printf "pct: %.1f%%, rate: warming up\n", pct; exit }
        rate = done / elapsed
        eta = remaining / rate
        printf "pct: %.1f%%, rate: %.0f id/s, elapsed: %dm%02ds, ETA: %dh%02dm\n", \
            pct, rate, elapsed/60, elapsed%60, eta/3600, (eta%3600)/60
    }'

    TxInA=$((TxInO + 1))
    echo -n "sleep 2s .."
    sleep 2
    echo
done

echo "done."
