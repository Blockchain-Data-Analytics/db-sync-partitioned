.PHONY: lint bench-sample bench-run bench-compare bench-footprint
PY ?= python3

lint:
	bash -n tools/partitionctl tools/migrate_tx_out_consumed.sh
	@command -v shellcheck >/dev/null && shellcheck tools/*.sh tools/partitionctl || echo "shellcheck not installed, skipped"
	$(PY) -I -m py_compile bench/pgutil.py bench/sample_params.py bench/run_bench.py bench/compare.py bench/footprint.py

# usage: make bench-sample SOURCE='postgresql://host/stockdb'
bench-sample:
	cd bench && $(PY) sample_params.py --dsn '$(SOURCE)' --out params.json

# usage: make bench-run STOCK=... PART=...
bench-run:
	cd bench && $(PY) run_bench.py --target stock='$(STOCK)' --target part='$(PART)'

# usage: make bench-compare RUN=20261210-101500
bench-compare:
	cd bench && $(PY) compare.py results/$(RUN)

# usage: make bench-footprint STOCK=... PART=...
bench-footprint:
	cd bench && $(PY) footprint.py --target stock='$(STOCK)' --target part='$(PART)'
