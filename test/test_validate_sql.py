"""Tests for gtfs_validate_sql(directory[, date]) with the built extension (stdlib only).

gtfs_validate_sql returns the statements PRAGMA gtfs_validate runs, one row each. Run one at a time in a DuckDB CLI,
each in its own transaction, they must leave the same gtfs_validation_notices as the PRAGMA, and the last one must
return the PRAGMA's summary.

Needs GTFS_EXTENSION (the built gtfs.duckdb_extension) and a matching DuckDB CLI (DUCKDB_BIN); skipped without it.

Run: python3 -m unittest discover -s test -p 'test_validate_sql.py' -v     (from the repository root)
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "validation"))
import harness  # noqa: E402

# Its notices come from several rule groups, and it has a pathways.txt that base lacks.
SEVERAL_GROUPS = "stops-pathways-fields"


def quote(text):
    return harness.quote(str(text))


@unittest.skipUnless(os.environ.get("GTFS_EXTENSION"), "needs GTFS_EXTENSION (the built extension)")
class ValidateSqlTest(unittest.TestCase):
    maxDiff = None

    def setup_statements(self):
        """What each CLI session runs first: loading the extension."""
        return [f"LOAD {quote(Path(os.environ['GTFS_EXTENSION']).resolve())};"]

    def run_cli(self, tmp, name, script):
        path = Path(tmp) / f"{name}.sql"
        path.write_text("\n".join(self.setup_statements() + script) + "\n")
        env = {k: v for k, v in os.environ.items() if k != "AI_AGENT"}
        cmd = [harness.duckdb_bins()[0], "-bail", "-batch", "-unsigned", ":memory:", "-c", f".read {path}"]
        return subprocess.run(cmd, capture_output=True, text=True, env=env, cwd=tmp, timeout=600)

    def cli(self, tmp, name, script):
        proc = self.run_cli(tmp, name, script)
        self.assertEqual(proc.returncode, 0, proc.stderr[-4000:])
        self.assertNotIn("Error", proc.stderr)

    @staticmethod
    def read_json(path):
        # The CLI writes nothing (DuckDB v1.4) or [] (v2.0) for a query without rows.
        text = Path(path).read_text().strip() if Path(path).exists() else ""
        return json.loads(text) if text else []

    def notices_copy(self, tmp, name):
        target = os.path.join(tmp, f"{name}-notices.json")
        return target, f"COPY ({harness.QUERIES['notices']}) TO {quote(target)} (FORMAT JSON, ARRAY true);"

    def statements(self, tmp, feed, date):
        target = os.path.join(tmp, "statements.json")
        sql = f"SELECT * FROM gtfs_validate_sql({quote(feed)}, {quote(date)}) ORDER BY step"
        self.cli(tmp, "statements", [f"COPY ({sql}) TO {quote(target)} (FORMAT JSON, ARRAY true);"])
        return self.read_json(target)

    def run_one_by_one(self, tmp, statements):
        """Runs each statement as its own query, in one session; returns (last statement's rows, notices)."""
        summary = os.path.join(tmp, "statements-summary.json")
        notices, copy = self.notices_copy(tmp, "statements")
        script = [row["sql"] for row in statements[:-1]]
        script += [".mode json", f".output {summary}", statements[-1]["sql"], ".output stdout", copy]
        self.cli(tmp, "one-by-one", script)
        return self.read_json(summary), self.read_json(notices)

    def pragma_statements(self, feed, date, summary):
        """Runs PRAGMA gtfs_validate with its result written to `summary`."""
        pragma = f"PRAGMA gtfs_validate({quote(feed)}, {quote(date)});"
        return [".mode json", f".output {summary}", pragma, ".output stdout"]

    def run_pragma(self, tmp, feed, date):
        """Returns (the PRAGMA's result, notices)."""
        summary = os.path.join(tmp, "pragma-summary.json")
        notices, copy = self.notices_copy(tmp, "pragma")
        self.cli(tmp, "pragma", self.pragma_statements(feed, date, summary) + [copy])
        return self.read_json(summary), self.read_json(notices)

    def check_columns(self, feed, statements):
        # (c) step counts from 1 in execution order; the sections come in the PRAGMA's order, one load or missing
        # section per file in the order it loads them; file is set for exactly those.
        self.assertTrue(statements)
        self.assertEqual([row["step"] for row in statements], list(range(1, len(statements) + 1)))
        runs = []
        for row in statements:
            key = (row["section"], row["file"])
            if not runs or runs[-1] != key:
                runs.append(key)
        expected = [("schema", None), ("begin", None)]
        for table in harness.FILES:
            expected.append(("load" if (Path(feed) / f"{table}.txt").is_file() else "missing", f"{table}.txt"))
        expected.append(("finish", None))
        self.assertEqual(runs, expected)
        for row in statements:
            self.assertTrue(row["sql"].endswith(";"), row)
            self.assertNotEqual(row["sql"].strip(), ";", row)

    def check(self, feed, date=harness.DEFAULT_DATE):
        """Checks (a), (b) and (c) for one feed; returns (summary, notices)."""
        with tempfile.TemporaryDirectory(prefix="gtfs-validate-sql-") as tmp:
            statements = self.statements(tmp, feed, date)
            self.check_columns(feed, statements)
            summary, notices = self.run_one_by_one(tmp, statements)
            pragma_summary, pragma_notices = self.run_pragma(tmp, feed, date)
        # (a) the same notices as the PRAGMA.
        self.assertEqual(notices, pragma_notices)
        # (b) the last statement returns the PRAGMA's result, the summary: one row per notice code.
        self.assertEqual(summary, pragma_summary)
        self.assertEqual({row["code"]: row["total_notices"] for row in summary}, Counter(n["code"] for n in notices))
        return summary, notices

    def test_base(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed")
            summary, _ = self.check(feed)
        self.assertIn("missing_recommended_file", {row["code"] for row in summary})

    def test_notices_from_several_groups(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize(SEVERAL_GROUPS, Path(tmp) / "feed")
            _, notices = self.check(feed, harness.expected(SEVERAL_GROUPS)["date"])
        rules = harness.registry()
        groups = {owner for row in notices for owner in rules[row["code"]]["owners"]}
        self.assertGreaterEqual(len(groups), 3, groups)

    def test_directory_with_quote_semicolon_and_line_break(self):
        # The directory sits inside quoted literals, so splitting the statements on ';' or at line breaks would break
        # them, and a '--' left outside a literal would comment out the rest of its line.
        with tempfile.TemporaryDirectory() as tmp:
            plain = harness.materialize("base", Path(tmp) / "feed")
            odd = harness.materialize("base", Path(tmp) / "it's; a\n-- feed")
            _, plain_notices = self.check(plain)
            _, odd_notices = self.check(odd)
        self.assertEqual(odd_notices, plain_notices)

    @unittest.skipIf(os.name == "nt", "a backslash separates paths on Windows")
    def test_directory_with_backslash_is_an_error(self):
        # DuckDB's glob reads a backslash as an escape outside Windows: "feed\1" would match feed1, or no file.
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed\\1")
            harness.materialize("base", Path(tmp) / "feed1")
            for name, sql in (
                ("function", f"SELECT * FROM gtfs_validate_sql({quote(feed)});"),
                ("pragma", f"PRAGMA gtfs_validate({quote(feed)});"),
            ):
                proc = self.run_cli(tmp, name, [sql])
                self.assertNotEqual(proc.returncode, 0, proc.stdout[-2000:])
                self.assertIn("which DuckDB reads as a file pattern", proc.stderr)

    def test_impossible_date_is_an_error(self):
        # Both refuse a YYYY-MM-DD text that names no day before returning or running any statement.
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed")
            for date in ("2026-02-30", "1900-02-29", "2026-00-10", "2026-04-31"):
                for name, sql in (
                    ("function", f"SELECT * FROM gtfs_validate_sql({quote(feed)}, {quote(date)});"),
                    ("pragma", f"PRAGMA gtfs_validate({quote(feed)}, {quote(date)});"),
                ):
                    with self.subTest(date=date, name=name):
                        proc = self.run_cli(tmp, name, [sql])
                        self.assertNotEqual(proc.returncode, 0, proc.stdout[-2000:])
                        self.assertIn(f"the date must be YYYY-MM-DD, got {date}", proc.stderr)


if __name__ == "__main__":
    unittest.main()
