"""Tiny psql wrapper. Uses the psql binary so there are no Python dependencies.

Credentials: never pass passwords on the command line; use ~/.pgpass or PGPASSFILE.
"""
import subprocess


class PsqlError(RuntimeError):
    pass


def run_psql(dsn, sql, variables=None, timeout=None):
    """Run `sql` (fed on stdin, so :'var' interpolation works) and return stdout."""
    cmd = ["psql", "-X", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", dsn, "-f", "-"]
    for key, value in (variables or {}).items():
        cmd[1:1] = ["-v", f"{key}={value}"]
    proc = subprocess.run(cmd, input=sql, capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        raise PsqlError(proc.stderr.strip() or f"psql exited with {proc.returncode}")
    return proc.stdout


def query_rows(dsn, sql, variables=None, timeout=None):
    """Return rows of a query as lists of strings (tab separated output)."""
    out = run_psql(dsn, "\\pset fieldsep '\\t'\n" + sql, variables, timeout)
    return [line.split("\t") for line in out.splitlines() if line.strip()]
