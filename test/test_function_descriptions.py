"""Tests for community/docs/function_descriptions.csv (stdlib only).

The DuckDB community extensions page lists every function `LOAD gtfs` registers. The page's generator
(duckdb/community-extensions, scripts/generate_md.sh) fills the description, comment and examples columns from
extensions/gtfs/docs/function_descriptions.csv, joined on the function name, and shows NULL for a function the file
lacks. This file pins that CSV: one row per registered function, no empty cell, one example that runs.

Always run: the CSV is well formed, and its names equal the functions `LoadInternal` (src/gtfs_extension.cpp) registers,
derived from the sources: the C++ pragma and table function registrations and the CREATE MACRO statements of the SQL
sections its loop loads.

With GTFS_EXTENSION and DUCKDB_BIN (as CI sets them): the functions that `LOAD` adds to duckdb_functions() equal the CSV's
names, the generator's join leaves no NULL, and every example runs without error on a small test feed
(test/fixtures/normalized.sql, `PRAGMA gtfs_init`; for the validation functions also `PRAGMA gtfs_validate` over
test/validation/feeds/base). Examples that need the spatial extension load it from GTFS_DEPENDENCY_CACHE, as the other
tests do.

Run: python3 -m unittest discover -s test -p 'test_function_descriptions.py' -v     (from the repository root)
"""

import csv
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CSV_PATH = ROOT / "community" / "docs" / "function_descriptions.csv"
HEADER = ["function", "description", "comment", "example"]
FIXTURE = (ROOT / "test" / "fixtures" / "normalized.sql").read_text()
VALIDATION_FEED = ROOT / "test" / "validation" / "feeds" / "base"
VALIDATION_DATE = "2026-11-24"
# The columns a normalize pragma reads from <table>_raw without adding them first.
RAW_KEY_COLUMNS = {
    "stops": ["stop_id", "stop_name", "stop_lat", "stop_lon"],
    "pathways": ["pathway_id", "from_stop_id", "to_stop_id"],
}
INTERNAL_COMMENT = "Internal part of PRAGMA gtfs_validate; can change in any release."
INTERNAL_FIX_COMMENT = "Internal part of gtfs_validation_fixes; can change in any release."
MAX_COMMENT = 225  # the page shows it in a table column; get_pathways_filtered, with 8 arguments, is the longest


def quote(text):
    return "'" + str(text).replace("'", "''") + "'"


def read_rows():
    with open(CSV_PATH, newline="", encoding="utf-8") as handle:
        return list(csv.reader(handle))


def unrecognised_registrations(body):
    """The loader.RegisterFunction calls whose function name this test cannot derive; they must not be skipped silently."""
    table_sets = set(re.findall(r"TableFunctionSet\s+(\w+)\s*\(", body))
    macro_infos = set(re.findall(r"auto\s*&\s*(\w+)\s*=[^;]*Cast<CreateMacroInfo>", body))
    unknown = []
    for call in re.split(r"\bRegisterFunction\s*\(", body)[1:]:
        call = " ".join(call.split())
        if re.match(r'PragmaFunction::Pragma(?:Statement|Call)\(\s*"\w+"', call):
            continue
        if re.match(r"(\w+)\)", call) and re.match(r"(\w+)\)", call).group(1) in table_sets | macro_infos:
            continue
        unknown.append(call[:100])
    return unknown


def registered_from_sources():
    """The function names LoadInternal registers: pragmas, the table function and the macros of its SQL sections."""
    source = (ROOT / "src" / "gtfs_extension.cpp").read_text()
    body = source[source.index("static void LoadInternal") : source.index("void GtfsExtension::Load")]
    unknown = unrecognised_registrations(body)
    assert not unknown, f"RegisterFunction calls this test cannot derive names from, add support for them: {unknown}"
    names = set(re.findall(r'PragmaFunction::Pragma(?:Statement|Call)\(\s*"(\w+)"', body))
    names |= set(re.findall(r'TableFunctionSet\s+\w+\(\s*"(\w+)"\s*\)', body))
    loop = re.search(r"for \(auto sql : \{(.*?)\}\)", body, re.S)
    assert loop, "LoadInternal's macro loop not found"
    sections = [
        c.removeprefix("GTFS_").removesuffix("_SQL").lower() for c in re.findall(r"GTFS_\w+_SQL", loop.group(1))
    ]
    assert sections, "LoadInternal's macro loop lists no SQL section"
    # IsMacro() accepts every macro and table macro statement, so CREATE [OR REPLACE] [TEMP|TEMPORARY] MACRO|FUNCTION
    # [IF NOT EXISTS] all register a function, whether its name is bare, double-quoted or schema-qualified.
    macro = (
        r'^\s*CREATE\s+(?:OR\s+REPLACE\s+)?(?:(?:LOCAL\s+|GLOBAL\s+)?(?:TEMP|TEMPORARY)\s+)?(?:MACRO|FUNCTION)\s+'
        r'(?:IF\s+NOT\s+EXISTS\s+)?(?:"?\w+"?\s*\.\s*){0,2}"?(\w+)"?\s*\('
    )
    for section in sections:
        text = re.sub(r"--[^\n]*", "", (ROOT / "sql" / f"{section}.sql").read_text())
        names |= set(re.findall(macro, text, re.I | re.M))
    return names


def describe_difference(expected, actual, expected_name, actual_name):
    return f"in {expected_name} but not in {actual_name}: {sorted(expected - actual)}\nin {actual_name} but not in {expected_name}: {sorted(actual - expected)}"


class FunctionDescriptionsFileTest(unittest.TestCase):
    maxDiff = None

    def test_csv_is_well_formed(self):
        self.assertTrue(CSV_PATH.exists(), f"{CSV_PATH} is missing")
        rows = read_rows()
        self.assertEqual(rows[0], HEADER)
        for number, row in enumerate(rows[1:], 2):
            self.assertEqual(len(row), len(HEADER), f"line {number}: {row}")
            for name, cell in zip(HEADER, row):
                with self.subTest(function=row[0], column=name):
                    self.assertTrue(cell.strip(), "empty cell")
                    self.assertEqual(cell, cell.strip(), "leading or trailing whitespace")
                    self.assertNotIn("\n", cell)
                    self.assertNotIn("\r", cell)
        names = [row[0] for row in rows[1:]]
        self.assertEqual(len(names), len(set(names)), "duplicate function names")
        self.assertEqual(names, sorted(names), "rows are not sorted by function name")

    def test_examples_are_one_statement_calling_the_function(self):
        for function, _description, _comment, example in read_rows()[1:]:
            with self.subTest(function=function):
                self.assertRegex(example, r"^(SELECT|FROM|PRAGMA|WITH) ")
                self.assertTrue(example.endswith(";"), example)
                self.assertEqual(example.count(";"), 1, "one statement")
                self.assertRegex(example, rf"\b{function}\b")

    def test_internal_helpers_say_so(self):
        for function, _description, comment, _example in read_rows()[1:]:
            if re.match(r"gtfs_(vc|vr)_|gtfs_validate_rules_", function):
                with self.subTest(function=function):
                    self.assertEqual(comment, INTERNAL_COMMENT)
            if function.startswith("gtfs_vf_"):
                with self.subTest(function=function):
                    self.assertEqual(comment, INTERNAL_FIX_COMMENT)

    def test_comments_stay_short(self):
        long = {row[0]: len(row[2]) for row in read_rows()[1:] if len(row[2]) > MAX_COMMENT}
        self.assertEqual(long, {}, f"over {MAX_COMMENT} characters; put details in docs/functions.md")

    def test_names_equal_the_registered_functions(self):
        documented = {row[0] for row in read_rows()[1:]}
        registered = registered_from_sources()
        self.assertEqual(documented, registered, describe_difference(registered, documented, "sources", "the CSV"))


@unittest.skipUnless(
    os.environ.get("GTFS_EXTENSION") and os.environ.get("DUCKDB_BIN"), "needs GTFS_EXTENSION and DUCKDB_BIN"
)
class FunctionDescriptionsExtensionTest(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.extension = str(Path(os.environ["GTFS_EXTENSION"]).resolve())
        cls.duckdb = os.environ["DUCKDB_BIN"]
        cls.cache = os.environ.get("GTFS_DEPENDENCY_CACHE")
        cls.rows = read_rows()[1:]
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        # The examples name this feed as 'feed', relative to the directory every CLI runs in.
        shutil.copytree(VALIDATION_FEED, Path(cls.tmp.name) / "feed")

    def cli(self, script, *flags):
        env = {k: v for k, v in os.environ.items() if k != "AI_AGENT"}
        path = Path(self.tmp.name) / f"{abs(hash(script))}-{os.getpid()}-{id(script)}.sql"
        path.write_text(script)
        return subprocess.run(
            [self.duckdb, "-unsigned", "-bail", "-batch", *flags, ":memory:", "-c", f".read {path}"],
            capture_output=True,
            text=True,
            env=env,
            cwd=self.tmp.name,
            timeout=600,
        )

    def test_names_equal_what_load_adds(self):
        """The same diff as generate_md.sh: functions after LOAD minus functions before."""
        script = (
            "CREATE TABLE before AS SELECT DISTINCT function_name FROM duckdb_functions();\n"
            f"LOAD {quote(self.extension)};\n"
            "COPY (SELECT DISTINCT function_name FROM duckdb_functions() EXCEPT SELECT function_name FROM before"
            " ORDER BY ALL) TO '/dev/stdout' (FORMAT CSV, HEADER false);\n"
        )
        result = self.cli(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        added = set(result.stdout.split())
        documented = {row[0] for row in self.rows}
        self.assertEqual(documented, added, describe_difference(added, documented, "LOAD", "the CSV"))

    def test_generator_join_leaves_no_null(self):
        """The community generator's join (scripts/generate_md.sh) on this CSV, with DuckDB's read_csv."""
        script = (
            "CREATE TABLE before AS SELECT DISTINCT function_name FROM duckdb_functions();\n"
            f"LOAD {quote(self.extension)};\n"
            "CREATE TABLE functions AS SELECT DISTINCT function_name, function_type FROM duckdb_functions()"
            " WHERE function_name NOT IN (SELECT function_name FROM before);\n"
            "COPY (SELECT function_name FROM functions LEFT JOIN"
            f" read_csv({quote(CSV_PATH)}) AS other ON function_name == other.function"
            " WHERE other.description IS NULL OR other.comment IS NULL OR other.example IS NULL"
            " ORDER BY function_name) TO '/dev/stdout' (FORMAT CSV, HEADER false);\n"
        )
        result = self.cli(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.split(), [], "functions shown with a NULL description, comment or example")

    def example_script(self, function, example):
        config = f"SET extension_directories=[{quote(self.cache)}];\n" if self.cache else ""
        lines = [config + "LOAD spatial;", f"LOAD {quote(self.extension)};", FIXTURE, "PRAGMA gtfs_init;"]
        if function.startswith("gtfs_v"):
            lines.append(f"PRAGMA gtfs_validate('feed', {quote(VALIDATION_DATE)});")
        if function.startswith("gtfs_normalize_"):
            # The normalize pragmas turn <table>_raw into <table>, which must not exist yet.
            table = function.removeprefix("gtfs_normalize_")
            columns = RAW_KEY_COLUMNS.get(table, ["dummy"])
            lines.append(
                f"PRAGMA gtfs_drop;\nCREATE TEMP TABLE {table}_raw AS SELECT {', '.join(f'1 AS {c}' for c in columns)};"
            )
        lines += ["SET threads = 2;", "SET memory_limit = '1GB';", example]
        return "\n".join(lines) + "\n"

    def test_every_example_runs(self):
        def run(row):
            function, _description, _comment, example = row
            result = self.cli(self.example_script(function, example))
            return function, example, result.returncode, (result.stderr or result.stdout)[-600:]

        with ThreadPoolExecutor(max_workers=4) as pool:
            outcomes = list(pool.map(run, self.rows))
        failed = [f"{f}: {example}\n    -> {err.strip()}" for f, example, code, err in outcomes if code != 0]
        self.assertEqual(failed, [], f"{len(failed)} of {len(outcomes)} examples failed:\n" + "\n".join(failed))


if __name__ == "__main__":
    unittest.main()
