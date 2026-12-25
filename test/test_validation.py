"""Parity tests for PRAGMA gtfs_validate against the MobilityData gtfs-validator (stdlib only).

Every fixture in test/validation/feeds/<name>/ (base files + overlay, see harness.materialize) carries expected.json:
the in-scope notices the official validator jar (harness.ORACLE) reported for it, and for a few fixtures the
known_differences this port is known to report differently (harness.known_differences): those must occur exactly.
Each fixture runs on every DuckDB CLI in harness.duckdb_bins() (DuckDB 2.0.0 and 1.4.3 by default). The fixes-*
fixtures also carry fixes.json: the edits gtfs_validation_fixes() proposes for them (written by harness.py fixes, to be
read before it is committed).

GTFS_VALIDATION_SCOPE=<group>[,<group>] (groups: core, generated, stops, stoptimes, routescal, shapes) limits the comparison to
codes owned by those groups: a code owned only by in-scope groups must match exactly; a code shared with an
out-of-scope group must produce no notice the oracle lacks. Unset means every group, compared exactly.

Run: python3 -m unittest test.test_validation -v     (from the repository root)
"""

import json
import math
import os
import random
import re
import subprocess
import sys
import tempfile
import unittest
import zipfile
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "validation"))
import harness  # noqa: E402

GROUPS = ["core", "generated", "stops", "stoptimes", "routescal", "shapes"]


def scope():
    raw = os.environ.get("GTFS_VALIDATION_SCOPE", "").strip()
    groups = [g.strip() for g in raw.split(",") if g.strip()] or GROUPS
    unknown = set(groups) - set(GROUPS)
    if unknown:
        raise ValueError(f"unknown GTFS_VALIDATION_SCOPE groups: {sorted(unknown)}")
    return set(groups)


RULES = harness.registry()
SCOPE = scope()
EXACT = {c for c, r in RULES.items() if set(r["owners"]) <= SCOPE}
NO_EXTRA = {c for c, r in RULES.items() if set(r["owners"]) & SCOPE} - EXACT


SQL_DIR = Path(harness.__file__).resolve().parents[2] / "sql"
RULE_STATEMENT = re.compile(r"INSERT INTO gtfs_vc_rule_notices SELECT code, notice FROM (gtfs_vr_\w+)\(\);")
GROUP_HEADER = re.compile(r"-- (gtfs_validate_rules_\w+)\(\)")


def rule_lists(finish_text=None):
    """The rule macros of each gtfs_validate_rules_<group>() macro; the ones validate_finish.sql runs under each group's
    comment, read from its list of group comments and statements, which ends at its first other line; and the other
    lines of validate_finish.sql naming a rule macro, and the group comments after that list. A rule's line must be its
    whole statement, so a statement commented out, edited or moved is reported instead of counted."""
    groups = {}
    for path in sorted(SQL_DIR.glob("validate_rules_*.sql")):
        text = re.sub(r"--[^\n]*", "", path.read_text())
        match = re.search(r"MACRO (gtfs_validate_rules_\w+)\(\) AS TABLE(.*?);", text, re.S)
        groups[match.group(1)] = re.findall(r"\bFROM (gtfs_vr_\w+)\(\)", match.group(2))
    if finish_text is None:
        finish_text = (SQL_DIR / "validate_finish.sql").read_text()
    finish, group, ended, stray = {}, None, False, []
    for line in finish_text.splitlines():
        header, statement = GROUP_HEADER.fullmatch(line), RULE_STATEMENT.fullmatch(line)
        if header and not ended:
            group = finish.setdefault(header.group(1), [])
        elif statement and group is not None:
            group.append(statement.group(1))
        else:
            if header or "gtfs_vr_" in line:
                stray.append(line)
            if finish:
                group, ended = None, True
    return groups, finish, stray


def compare_in_scope(ours, theirs):
    ours = [r for r in ours if r["code"] in EXACT | NO_EXTRA]
    theirs = [r for r in theirs if r["code"] in EXACT | NO_EXTRA]
    missing, extra = harness.compare(ours, theirs)
    missing = [r for r in missing if r["code"] in EXACT]
    return missing, extra


class RegistryTest(unittest.TestCase):
    def test_every_rule_has_a_known_owner_and_severity(self):
        self.assertEqual(len(RULES), 111)
        for code, rule in RULES.items():
            self.assertTrue(set(rule["owners"]) <= set(GROUPS), code)
            self.assertIn(rule["severity"], {"ERROR", "WARNING", "INFO"}, code)

    def test_notices_use_registered_codes_and_fields(self):
        # Checked on every fixture: a notice's code is registered and its keys are that code's notice fields.
        for name in harness.fixture_names():
            with tempfile.TemporaryDirectory() as tmp:
                feed = harness.materialize(name, Path(tmp) / "feed")
                for row in harness.notices(feed):
                    self.assertIn(row["code"], RULES, f"{name}: unregistered code")
                    fields = set(RULES[row["code"]]["notice_fields"])
                    self.assertTrue(
                        set(row["notice"]) <= fields,
                        f"{name}: {row['code']} has unknown keys {set(row['notice']) - fields}",
                    )
                    self.assertEqual(row["severity"], RULES[row["code"]]["severity"], f"{name}: {row['code']}")


class FixtureParityTest(unittest.TestCase):
    maxDiff = None

    def test_fixtures_match_the_oracle(self):
        names = harness.fixture_names()
        self.assertTrue(names, "no fixtures found")
        failures = []
        for bin_ in harness.duckdb_bins():
            for name in names:
                with self.subTest(fixture=name, duckdb=bin_):
                    expected = harness.expected(name)
                    with tempfile.TemporaryDirectory() as tmp:
                        feed = harness.materialize(name, Path(tmp) / "feed")
                        ours = harness.strip(harness.notices(feed, expected["date"], bin_))
                    missing, extra = compare_in_scope(ours, expected["notices"])
                    if "known_differences" in expected:
                        known = expected["known_differences"]
                        known = {
                            "missing": [r for r in known["missing"] if r["code"] in EXACT],
                            "extra": [r for r in known["extra"] if r["code"] in EXACT | NO_EXTRA],
                        }
                        missing, extra = harness.known_differences(missing, extra, known)
                    if missing or extra:
                        failures.append(f"{name} [{bin_}]\n{harness.describe(missing, extra)}")
                        self.fail(f"{name}:\n{harness.describe(missing, extra)}")
        if failures:
            Path(os.environ.get("GTFS_VALIDATION_REPORT", os.devnull)).write_text("\n\n".join(failures))


class FixTest(unittest.TestCase):
    maxDiff = None

    def test_every_code_with_a_fix_has_an_example(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed")
            rows = harness.run(feed, queries={"codes": "SELECT * FROM gtfs_validation_fixable_codes()"})["codes"]
        self.assertEqual([r["step"] for r in rows], list(range(1, len(rows) + 1)))
        self.assertEqual({r["severity"] for r in rows}, {"ERROR", "WARNING"})
        examples = {row[0] for name in harness.fixture_names("fixes-*") for row in harness.expected_edits(name)}
        self.assertEqual({r["code"] for r in rows}, examples)

    def more_after(self, feed, before, rows, out, bin_):
        """Makes the edits `rows` of `feed` in `out`, validates it and returns {code: notices} of the codes with more
        notices than `before` had without those the edits are for."""
        after = Counter(n["code"] for n in harness.notices(harness.apply_fixes(feed, rows, out), bin=bin_))
        left = Counter(n["code"] for n in before)
        left -= Counter(code for code, _ in {(r["code"], json.dumps(r["notice"], sort_keys=True)) for r in rows})
        return {code: n for code, n in after.items() if n > left[code]}

    def test_edits_fix_their_notices(self):
        # The fixes-* fixtures: the edits recorded in fixes.json. Made together, or (on one DuckDB) those of each code
        # alone, they leave none of the notices they are for, no other notice more and nothing to fix.
        for bin_ in harness.duckdb_bins():
            for name in harness.fixture_names("fixes-*"):
                with self.subTest(fixture=name, duckdb=bin_), tempfile.TemporaryDirectory() as tmp:
                    feed, fixed = harness.materialize(name, Path(tmp) / "feed"), Path(tmp) / "all"
                    before, rows = harness.fixes(feed, bin=bin_)
                    self.assertEqual(harness.edits(rows), harness.expected_edits(name))
                    self.assertEqual(self.more_after(feed, before, rows, fixed, bin_), {})
                    self.assertEqual(harness.edits(harness.fixes(fixed, bin=bin_)[1]), [])
                    for code in sorted({r["code"] for r in rows}) if bin_ == harness.duckdb_bins()[0] else []:
                        some = [r for r in rows if r["code"] == code]
                        self.assertEqual(self.more_after(feed, before, some, Path(tmp) / code, bin_), {}, code)

    def test_fixed_notices_do_not_come_back(self):
        # Every other fixture. An edit can make a value readable that other rules then find wrong (a time that is there
        # now is too fast): only the codes it is for must not have more notices than were left.
        for name in sorted(set(harness.fixture_names()) - set(harness.fixture_names("fixes-*"))):
            with self.subTest(fixture=name), tempfile.TemporaryDirectory() as tmp:
                feed = harness.materialize(name, Path(tmp) / "feed")
                before, rows = harness.fixes(feed)
                if rows:
                    more = self.more_after(feed, before, rows, Path(tmp) / "all", None)
                    self.assertEqual(set(more) & {r["code"] for r in rows}, set())

    def test_fixes_wait_for_rows_that_cannot_be_read(self):
        # A row with a cell too many is skipped, and what it says could change these fixes.
        waiting = {
            ("fixes-names", "stops.txt"): {
                "mixed_case_recommended_field",
                "missing_recommended_field",
                "missing_stop_name",
            },
            ("fixes-names", "routes.txt"): {"mixed_case_recommended_field"},
            ("fixes-names", "trips.txt"): {"mixed_case_recommended_field", "missing_recommended_field"},
            ("fixes-names", "stop_times.txt"): {"missing_recommended_field"},
            ("fixes-stops", "stops.txt"): {"bidirectional_exit_gate"},
            ("fixes-stops", "pathways.txt"): {"bidirectional_exit_gate"},
            ("fixes-shapes", "trips.txt"): {"equal_shape_distance_diff_coordinates"},
            ("fixes-shapes", "stop_times.txt"): {"equal_shape_distance_diff_coordinates"},
            ("fixes-shapes", "stops.txt"): {"equal_shape_distance_diff_coordinates"},
            ("fixes-rows", "calendar_dates.txt"): {"service_has_no_active_day_of_the_week"},
        }
        for (name, filename), codes in waiting.items():
            with self.subTest(fixture=name, filename=filename), tempfile.TemporaryDirectory() as tmp:
                feed = harness.materialize(name, Path(tmp) / "feed")
                with open(feed / filename, "a") as f:
                    f.write("x" + "," * 30 + "\n")
                notices, rows = harness.fixes(feed)
                self.assertLessEqual(codes, {n["code"] for n in notices})
                self.assertEqual(codes & {r["code"] for r in rows}, set())

    def test_edits_keep_every_other_byte(self):
        # The harness's own apply step: a fix must be all that a fixed feed differs by.
        text = '\ufeff# note\r\nstop_id, stop_name ,"stop_desc"\r\nA, "x ""y""\r\nz" ,1\r\n\r\nB,b,"2"\r\nC,c,3'
        rows = [
            {"step": 1, "csv_row_number": 6, "action": "update", "field": "stop_desc", "new_value": 'say "hi"'},
            {"step": 2, "csv_row_number": 6, "action": "update", "field": "stop_url", "new_value": "a,b"},
            {"step": 1, "csv_row_number": 4, "action": "update", "field": "stop_id", "new_value": "A1"},
            {"step": 1, "csv_row_number": 7, "action": "delete", "field": None, "new_value": None},
        ]
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "feed").mkdir()
            Path(tmp, "feed", "stops.txt").write_bytes(text.encode())
            Path(tmp, "feed", "notes.md").write_bytes(b"\xff\r\n")
            out = harness.apply_fixes(
                Path(tmp, "feed"), [{"filename": "stops.txt", **r} for r in rows], Path(tmp, "out")
            )
            self.assertEqual((out / "notes.md").read_bytes(), b"\xff\r\n")
            self.assertEqual(
                (out / "stops.txt").read_bytes().decode(),
                '\ufeff# note\r\nstop_id, stop_name ,"stop_desc",stop_url\r\nA1, "x ""y""\r\nz" ,1,\r\n\r\n'
                'B,b,"say ""hi""","a,b"\r\n',
            )


# Every line becomes an 'open' record, so validate_load.sql parses every file with the whole-text parser
# (gtfs_vc_parse_records), whose records are never plain.
WHOLE_TEXT_ONLY = """CREATE OR REPLACE MACRO gtfs_vc_line_records() AS TABLE
SELECT line_no AS rec_no, line_no AS csv_row_number, 'open' AS kind, NULL::VARCHAR[] AS fields, NULL::BIGINT AS max_len,
  false AS plain
FROM gtfs_vc_lines;"""


class LoaderTest(unittest.TestCase):
    maxDiff = None

    def test_loader_macros_are_generated(self):
        gen = Path(harness.__file__).resolve().parent / "gen_loader.py"
        proc = subprocess.run([sys.executable, str(gen), "--check"], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_line_records_match_the_whole_text_parser(self):
        # validate_load.sql parses each line on its own (in parallel), skips the per-value character checks of plain
        # rows, and falls back to the whole-text parser only when a quoted value spans lines. Forcing that fallback
        # for every file must not change a notice, a file status or an entity.
        entities = " UNION ALL ".join(
            f"SELECT '{t}' AS t, count(*) AS n, sum(hash(x)) AS h FROM gtfs_v_{t} x" for t in harness.FILES
        )
        queries = {"entities": f"SELECT t, n, h::VARCHAR AS h FROM ({entities}) ORDER BY t"}
        for name in harness.fixture_names():
            with self.subTest(fixture=name):
                with tempfile.TemporaryDirectory() as tmp:
                    feed = harness.materialize(name, Path(tmp) / "feed")
                    lines = harness.run(feed, queries=queries, macro_overrides=[])
                    whole = harness.run(feed, queries=queries, macro_overrides=[WHOLE_TEXT_ONLY])
                for key in ("notices", "files", "entities"):
                    self.assertEqual(lines[key], whole[key], f"{name}: {key}")

    def test_hex_floats_round_as_java(self):
        # Double.parseDouble's hexadecimal form (FloatingDecimal.parseHexString) rounds to nearest even, as Python's
        # float.fromhex does; Java gives Infinity where fromhex overflows. Both parsers and the wide one must agree.
        rnd = random.Random(1202)
        texts = ["0x1.4p5", "-0x1.4p5f", "0X.8P1D", "0x1.p-1074", "0x1p-1075", "0x1.0000000000001p-1075", "-0x0p0"]
        texts += [
            "0x1.fffffffffffff8p1023",
            "0x1.fffffffffffff7ffp1023",
            "0x1.00000000000008p0",
            "0x1.00000000000018p0",
        ]
        texts += ["0x1.000000000000080000000000000000001p0", "0x0.00000000000008p-1022", "0x1p99999999999"]
        for _ in range(400):
            digits = "".join(
                rnd.choice("0123456789abcdefABCDEF") for _ in range(rnd.choice([1, 2, 13, 14, 15, 16, 30]))
            )
            point = rnd.randrange(len(digits) + 1)
            exp = abs(rnd.choice([0, 3, 52, 1000, 1020, 1023, 1030, 1070, 1074, 1080]) + rnd.randint(-6, 6))
            texts.append(f"{rnd.choice(['', '-'])}0x{digits[:point]}.{digits[point:]}p{rnd.choice(['', '-'])}{exp}")

        def expected(text):
            try:
                return float.fromhex(text.rstrip("fFdD"))
            except OverflowError:
                return -math.inf if text.startswith("-") else math.inf

        values = ", ".join(f"('{t}')" for t in texts)
        sql = (
            "SELECT t, gtfs_vc_double(t)::VARCHAR AS d, gtfs_vc_wide_double(t)::VARCHAR AS w"
            f" FROM (VALUES {values}) v(t) ORDER BY t"
        )
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed")
            for bin_ in harness.duckdb_bins():
                rows = harness.run(feed, bin=bin_, queries={"hex": sql})["hex"]
                with self.subTest(bin=bin_):
                    self.assertEqual(len(rows), len(texts))
                    for row in rows:
                        want = expected(row["t"])
                        for k in "dw":
                            got = float(row[k])
                            self.assertEqual((got, math.copysign(1, got)), (want, math.copysign(1, want)), row)

    def test_files_over_one_row_group_load_completely(self):
        # DuckDB v2.0 runs the PRAGMA in one transaction (harness.emulated_pragma). There, an INSERT ... SELECT from a
        # table into a table replaced AS SELECT earlier in the transaction lost its rows when they spanned several row
        # groups (122,880 rows) and preserve_insertion_order was on, its default: stop_times.txt and shapes.txt loaded
        # empty. calendar.txt and calendar_dates.txt, loaded one after the other, each get more rows than a row group
        # (services of one day plus one added date: the calendar rules expand each service into its dates).
        n = 130_000
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed")
            with open(feed / "calendar.txt", "a") as f:
                f.writelines(f"X{i},1,1,1,1,1,1,1,20260704,20260704\n" for i in range(n))
            dates = "".join(f"X{i},20260705,1\n" for i in range(n))
            (feed / "calendar_dates.txt").write_text("service_id,date,exception_type\n" + dates)
            for bin_ in harness.duckdb_bins():
                with self.subTest(bin=bin_):
                    out = harness.run(
                        feed, bin=bin_, queries={"notices": "SELECT * FROM gtfs_validation_notices LIMIT 0"}
                    )
                    rows = {r["filename"]: r["row_count"] for r in out["files"]}
                    self.assertEqual((rows["calendar.txt"], rows["calendar_dates.txt"]), (n + 1, n))


def run_partial(feed, table, stop_at, queries, bin):
    """Runs the emulated PRAGMA's statements up to the text `stop_at` of `table`'s load section (the whole section when
    stop_at is None), then `queries` ({name: SQL}) in the same transaction, and returns {name: rows}."""
    parts = harness.pragma_sql(feed, harness.DEFAULT_DATE)
    index = 2 + harness.FILES.index(table)
    load = parts[index]
    load = load[: load.index(stop_at)] if stop_at else load
    with tempfile.TemporaryDirectory(prefix="gtfs-partial-") as tmp:
        copies = [
            f"COPY ({sql}) TO {harness.quote(os.path.join(tmp, name + '.json'))} (FORMAT JSON, ARRAY true);"
            for name, sql in queries.items()
        ]
        body = parts[:index] + [load] + copies
        if harness.pragma_in_one_transaction(bin):
            body = ["BEGIN TRANSACTION;"] + body + ["COMMIT;"]
        script = [harness.section("validate_schema")] + [harness.section(s) for s in harness.MACRO_SECTIONS] + body
        path = os.path.join(tmp, "script.sql")
        Path(path).write_text("\n".join(script))
        env = {k: v for k, v in os.environ.items() if k != "AI_AGENT"}
        proc = subprocess.run(
            [bin, "-bail", "-batch", ":memory:", "-c", f".read {path}"],
            capture_output=True,
            text=True,
            env=env,
            cwd=tmp,
        )
        if proc.returncode != 0 or "Error" in proc.stderr:
            raise RuntimeError(f"{bin} failed ({proc.returncode}): {proc.stderr.strip()[-4000:]}")
        return {name: json.loads(Path(tmp, name + ".json").read_text() or "[]") for name in queries}


class LoaderMemoryTest(unittest.TestCase):
    # The load section writes as little as it can (DuckDB v2.0 frees nothing before the PRAGMA's end) and empties each
    # large working table after its last reader (where each statement commits, that frees it).

    def feeds(self, tmp):
        """base; base whose stops.txt has a quoted value spanning lines (the whole-text parser); base whose stops.txt
        has a value of 5000 chars (csv_parsing_failed reads the records)."""
        base = harness.materialize("base", Path(tmp) / "base")
        multiline = harness.materialize("base", Path(tmp) / "multiline")
        with open(multiline / "stops.txt", "a") as f:
            f.write('S9,"two\nlines",40.7,-74.0\n')
        long = harness.materialize("base", Path(tmp) / "long")
        with open(long / "stops.txt", "a") as f:
            f.write("S9," + "x" * 5000 + ",40.7,-74.0\n")
        return {"base": base, "multiline": multiline, "long": long}

    def test_records_are_stored_only_when_a_parser_needs_them(self):
        queries = {
            "state": "SELECT records, multiline, (SELECT count(*) FROM gtfs_vc_records) AS stored, "
            "(SELECT count(*) FROM gtfs_vc_lines) AS lines FROM gtfs_vc_text"
        }
        expected = {"base": (False, False), "multiline": (True, True), "long": (True, False)}
        with tempfile.TemporaryDirectory() as tmp:
            feeds = self.feeds(tmp)
            self.assertIn("stop_id,stop_name", (feeds["base"] / "stops.txt").read_text())
            for bin_ in harness.duckdb_bins():
                for name, feed in feeds.items():
                    with self.subTest(feed=name, bin=bin_):
                        out = run_partial(feed, "stops", "INSERT INTO gtfs_vc_wide_stops", queries, bin_)
                        [row] = out["state"]
                        self.assertEqual((row["records"], row["multiline"]), expected[name])
                        self.assertEqual(row["stored"] > 0, expected[name][0])
                        self.assertGreater(row["lines"], 0)

    def test_load_section_leaves_its_large_working_tables_empty(self):
        tables = ["gtfs_vc_lines", "gtfs_vc_records", "gtfs_vc_wide_stops"]
        sql = " UNION ALL ".join(f"SELECT '{t}' AS t, count(*) AS n FROM {t}" for t in tables)
        sql += " UNION ALL SELECT 'gtfs_vc_text.text', count(text) FROM gtfs_vc_text"
        sql += " UNION ALL SELECT 'gtfs_v_stops', count(*) FROM gtfs_v_stops"
        with tempfile.TemporaryDirectory() as tmp:
            for bin_ in harness.duckdb_bins():
                for name, feed in self.feeds(tmp).items():
                    with self.subTest(feed=name, bin=bin_):
                        out = run_partial(feed, "stops", None, {"left": sql}, bin_)
                        left = {r["t"]: r["n"] for r in out["left"]}
                        self.assertGreater(left.pop("gtfs_v_stops"), 0)
                        self.assertEqual(left, {t: 0 for t in tables + ["gtfs_vc_text.text"]})


class PipelineTest(unittest.TestCase):
    def test_summary_and_files_are_reported(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed")
            out = harness.run(feed, queries={"summary": "SELECT * FROM gtfs_validation_summary()"})
        files = {r["filename"]: r for r in out["files"]}
        self.assertEqual(set(files), {f + ".txt" for f in harness.FILES})
        self.assertEqual(files["stops.txt"]["status"], "PARSABLE_HEADERS_AND_ROWS")
        self.assertEqual(files["pathways.txt"]["status"], "MISSING_FILE")
        self.assertTrue(files["pathways.txt"]["parsed"])
        counts = Counter(r["code"] for r in out["notices"])
        self.assertEqual({r["code"]: r["total_notices"] for r in out["summary"]}, dict(counts))

    def test_placeholders_are_not_in_comments(self):
        # The PRAGMA substitutes the directory into every placeholder; inside a -- comment a newline would end the
        # comment and run the rest of the directory name as SQL.
        for path in sorted((Path(harness.__file__).resolve().parents[2] / "sql").glob("validate_*.sql")):
            for number, line in enumerate(path.read_text().splitlines(), 1):
                if "--" in line:
                    self.assertNotIn("{{", line[line.index("--") :], f"{path.name}:{number}")

    def test_directory_text_cannot_run_sql(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "x\nCREATE TABLE pwned AS SELECT 42 AS x;\n--")
            out = harness.run(
                feed, queries={"pwned": "SELECT count(*) AS n FROM duckdb_tables() WHERE table_name = 'pwned'"}
            )
        self.assertEqual(out["pwned"], [{"n": 0}])
        self.assertTrue(out["notices"] is not None)

    def test_working_tables_are_emptied(self):
        tables = ["gtfs_vc_text", "gtfs_vc_lines", "gtfs_vc_records", "gtfs_vc_header", "gtfs_vc_state", "gtfs_vc_pos"]
        tables += [f"gtfs_vc_wide_{t}" for t in harness.FILES]
        tables += ["gtfs_vc_notices", "gtfs_vc_rule_notices", "gtfs_vc_fail"]
        sql = " UNION ALL ".join(f"SELECT '{t}' AS t, count(*) AS n FROM {t}" for t in tables)
        # stops-distance, and a feed whose last loaded file (calendar_dates.txt) fails CSV parsing, so its
        # csv_parsing_failed row is the last one gtfs_vc_fail holds.
        with tempfile.TemporaryDirectory() as tmp:
            feeds = [harness.materialize("stops-distance", Path(tmp) / "feed")]
            failed = harness.materialize("base", Path(tmp) / "failed")
            text = "service_id,date,exception_type\nX" + "x" * 5000 + ",20260101,1\n"
            (failed / "calendar_dates.txt").write_text(text)
            feeds.append(failed)
            for feed in feeds:
                with self.subTest(feed=feed.name):
                    out = harness.run(feed, queries={"left": sql})
                    self.assertTrue(out["notices"])
                    self.assertEqual({r["t"]: r["n"] for r in out["left"]}, {t: 0 for t in tables})
                    if feed is failed:
                        self.assertIn("csv_parsing_failed", {r["code"] for r in out["notices"]})

    def test_finish_runs_every_rule_macro_of_every_group(self):
        # validate_finish.sql runs the rule macros one statement at a time (see its header), listed under a comment
        # naming their group: the lists must be the group macros' own.
        groups, finish, stray = rule_lists()
        self.assertEqual(stray, [])
        self.assertEqual(len(groups), 5)
        self.assertEqual(finish, groups)

    def test_rule_list_check_reports_each_kind_of_drift(self):
        # Each edit of validate_finish.sql below must fail test_finish_runs_every_rule_macro_of_every_group.
        text = (SQL_DIR / "validate_finish.sql").read_text()
        lines = text.splitlines(keepends=True)
        first = next(i for i, line in enumerate(lines) if RULE_STATEMENT.fullmatch(line.rstrip("\n")))
        rule, following = lines[first], lines[first + 1]
        self.assertTrue(RULE_STATEMENT.fullmatch(following.rstrip("\n")))
        last = max(i for i, line in enumerate(lines) if RULE_STATEMENT.fullmatch(line.rstrip("\n")))
        group_of_last = next(line for line in reversed(lines[:last]) if GROUP_HEADER.fullmatch(line.rstrip("\n")))
        edits = {
            "commented out": text.replace(rule, "-- " + rule, 1),
            "removed": text.replace(rule, "", 1),
            "run twice": text.replace(rule, rule + rule, 1),
            "reordered": text.replace(rule + following, following + rule, 1),
            "under another group": text.replace(rule, "", 1).replace(lines[last], lines[last] + rule, 1),
            "after the section": text.replace(rule, "", 1) + rule,
            "last rule after the section": text.replace(lines[last], "", 1) + lines[last],
            "last rule under its group's comment again after the section": text.replace(lines[last], "", 1)
            + group_of_last
            + lines[last],
            "blank line in the section": text.replace(rule, rule + "\n", 1),
            "edited": text.replace(rule, rule.replace("();", "() WHERE false;"), 1),
        }
        for name, edited in edits.items():
            with self.subTest(edit=name):
                self.assertNotEqual(edited, text)
                groups, finish, stray = rule_lists(edited)
                self.assertTrue(stray or finish != groups)

    def test_missing_directory_is_an_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(RuntimeError, "is not a directory"):
                harness.run(Path(tmp) / "no-such-feed")

    def test_directory_with_pattern_characters_is_an_error(self):
        # read_blob reads "feed[1]/stops.txt" as a pattern: with a sibling feed1 it reads feed1/stops.txt instead.
        # Outside Windows a backslash is a glob escape too: "feed\1" matches feed1.
        cases = [("feed[1]", "feed1"), ("feed*", "feedx"), ("feed?", "feedx")]
        if os.name != "nt":
            cases.append(("feed\\1", "feed1"))
        for name, sibling in cases:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                feed = harness.materialize("base", Path(tmp) / name)
                harness.materialize("base", Path(tmp) / sibling)
                with self.assertRaisesRegex(RuntimeError, "which DuckDB reads as a file pattern"):
                    harness.run(feed)

    def test_validation_date_defaults_to_current_date(self):
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed")
            out = harness.run(
                feed,
                date=None,
                queries={"state": "SELECT validation_date = current_date AS today FROM gtfs_validation_state"},
            )
        self.assertEqual(out["state"], [{"today": True}])

    def test_diff_reads_a_zips_root_files(self):
        # harness.py diff <zip>: the root GTFS files only (as the official validator, which reads the zip itself);
        # GTFS file names in a subfolder are an error rather than files silently moved to the root.
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("base", Path(tmp) / "feed")
            root, nested = Path(tmp) / "root.zip", Path(tmp) / "nested.zip"
            with zipfile.ZipFile(root, "w") as z:
                for f in sorted(feed.glob("*.txt")):
                    z.write(f, f.name)
                z.writestr("extra/notes.txt", "x")
            with zipfile.ZipFile(nested, "w") as z:
                for f in sorted(feed.glob("*.txt")):
                    z.write(f, f"gtfs/{f.name}")
            out = Path(tmp) / "out"
            out.mkdir()
            self.assertEqual(
                sorted(p.name for p in harness._feed_dir(root, out).iterdir()),
                sorted(p.name for p in feed.glob("*.txt") if p.name in harness.GTFS_FILENAMES),
            )
            with self.assertRaisesRegex(RuntimeError, "has GTFS files in a subfolder"):
                harness._feed_dir(nested, Path(tmp))


class PlanTest(unittest.TestCase):
    def test_stop_distance_pairs_come_from_a_hash_join_on_grid_cells(self):
        # When the grid cells were not join keys, DuckDB joined every stop with every later one: 40,000 stops took
        # 158 s on DuckDB v1.4.3 and 5.7 s on v2.0.0, against 0.01 s with the hash join.
        with tempfile.TemporaryDirectory() as tmp:
            feed = harness.materialize("stops-distance", Path(tmp) / "feed")
            for bin_ in harness.duckdb_bins():
                with self.subTest(bin=bin_):
                    ops = harness.plan(feed, "SELECT * FROM gtfs_vr_stops_station_distance()", bin=bin_)
                    joins = [op for op in ops if "JOIN" in op["name"] or "PRODUCT" in op["name"]]
                    self.assertEqual({op["name"] for op in joins} - {"HASH_JOIN", "CROSS_PRODUCT"}, set())
                    keys = []
                    for op in joins:
                        if op["name"] == "HASH_JOIN":
                            conditions = op["extra_info"].get("Conditions", [])
                            keys.append([conditions] if isinstance(conditions, str) else conditions)
                    on_cells = [k for k in keys if all(f"c{a} = n{a}" in k or f"n{a} = c{a}" in k for a in "xyz")]
                    self.assertTrue(on_cells, keys)

    def test_stop_to_shape_matching_looks_up_two_points_per_stop(self):
        # The matching rule looks up the shape points before and after each stop. As two joins with the shape's points,
        # DuckDB v2.0 joined those two lookups first inside the PRAGMA's transaction, where the tables it wrote have no
        # statistics: every pair of points of a shape (San Diego's example feed ran out of memory). One shape of n
        # points with k stops on it: no operator may output more than about k rows per point.
        n, k = 2000, 20
        with tempfile.TemporaryDirectory() as tmp:
            feed = long_shape_feed(Path(tmp) / "feed", n, k)
            for bin_ in harness.duckdb_bins():
                with self.subTest(bin=bin_):
                    ops = harness.operator_rows(feed, "SELECT * FROM gtfs_vr_shapes_stop_matching()", bin=bin_)
                    biggest = max(ops, key=lambda op: op["rows"])
                    self.assertLessEqual(biggest["rows"], 2 * n * k, biggest)


def long_shape_feed(dest, n, k):
    """A valid feed of one trip on one straight shape of n points, about 11 m apart, with k stops on shape points and
    shape_dist_traveled on both files."""
    dest.mkdir(parents=True)
    every = n // k
    files = {
        "stops.txt": "stop_id,stop_name,stop_lat,stop_lon\n"
        + "".join(f"s{j},Stop {j},{40 + j * every * 0.0001:.7f},-73.9\n" for j in range(k)),
        "routes.txt": "route_id,route_short_name,route_type\nr1,1,3\n",
        "trips.txt": "route_id,service_id,trip_id,shape_id\nr1,c1,t1,sh1\n",
        "calendar.txt": "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\n"
        "c1,1,1,1,1,1,1,1,20260101,20301231\n",
        "shapes.txt": "shape_id,shape_pt_lat,shape_pt_lon,shape_pt_sequence,shape_dist_traveled\n"
        + "".join(f"sh1,{40 + i * 0.0001:.7f},-73.9,{i + 1},{i * 11.1:.1f}\n" for i in range(n)),
        "stop_times.txt": "trip_id,arrival_time,departure_time,stop_id,stop_sequence,shape_dist_traveled\n"
        + "".join(f"t1,08:{j:02d}:00,08:{j:02d}:00,s{j},{j + 1},{j * every * 11.1:.1f}\n" for j in range(k)),
    }
    for name, text in files.items():
        (dest / name).write_text(text)
    return dest


if __name__ == "__main__":
    unittest.main()
