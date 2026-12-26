"""Dev and test harness for PRAGMA gtfs_validate (stdlib only).

Without GTFS_EXTENSION it emulates the PRAGMA with a stock DuckDB CLI: the same sql/*.sql sections, the same
placeholder substitution and the same order the C++ PRAGMA uses. With GTFS_EXTENSION=<path to gtfs.duckdb_extension>
it runs the real PRAGMA instead.

Environment:
  GTFS_VALIDATION_DUCKDB_BINS  os.pathsep-separated DuckDB CLIs to test with (default: DUCKDB_BIN, else the two
                               reference CLIs under GTFS_VALIDATION_REF, else `duckdb`)
  GTFS_VALIDATION_REF          optional directory of reference tools: tools/duckdb-2.0.0/duckdb, tools/duckdb-1.4.3/duckdb,
                               tools/oracle/jar/gtfs-validator-9.0.1-cli.jar and an oracle-cache/ directory
  GTFS_EXTENSION               run the real extension PRAGMA instead of the emulation
  GTFS_VALIDATION_FIXTURES     glob over fixture names to run (default *)
  GTFS_VALIDATOR_JAR / GTFS_VALIDATOR_JAVA   the MobilityData oracle and a Java 17 binary (default `java`); only
                               `expect` and `diff` use them
  GTFS_VALIDATOR_ORACLE_CACHE  where oracle reports are cached (default GTFS_VALIDATION_REF/oracle-cache)

CLI:
  python3 test/validation/harness.py run <feed dir> [--date D] [--bin B]        our notices, summarized
  python3 test/validation/harness.py expect <fixture> [...] [--known REASON]    write <fixture>/expected.json from the oracle
                                   (--known records the fixture's current differences: see known_differences())
  python3 test/validation/harness.py diff <feed dir|zip> [--date D] [--bin B]   ours vs oracle (in-scope notices)
"""

import fnmatch
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from collections import Counter, defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SQL = REPO / "sql"
FEEDS = Path(__file__).resolve().parent / "feeds"
REF = Path(os.environ["GTFS_VALIDATION_REF"]).expanduser() if os.environ.get("GTFS_VALIDATION_REF") else None
DEFAULT_DATE = "2026-11-24"
# The official validator release the fixtures' expected.json files come from (MobilityData/gtfs-validator v9.0.1).
ORACLE_JAR = "gtfs-validator-9.0.1-cli.jar"
ORACLE = "gtfs-validator 9.0.1 (6bc66da)"

# The validated files, in the order PRAGMA gtfs_validate loads them, and GtfsTableDescriptor.isRequired().
FILES = ["stops", "pathways", "routes", "trips", "stop_times", "shapes", "calendar", "calendar_dates"]
REQUIRED = {"routes", "trips", "stop_times"}
GTFS_FILENAMES = {f + ".txt" for f in FILES}
# Sections whose CREATE OR REPLACE MACRO statements the extension registers at LOAD.
MACRO_SECTIONS = [
    "validate_common",
    "validate_registry",
    "validate_core",
    "validate_rules_stops",
    "validate_rules_stop_times",
    "validate_rules_routes_calendar",
    "validate_rules_shapes",
    "validate_rules_generated",
    "validate_fixes",
]
# Sections PRAGMA gtfs_validate executes, with placeholders replaced before parsing.
STATEMENT_SECTIONS = ["validate_schema", "validate_begin", "validate_load", "validate_missing", "validate_finish"]


def duckdb_bins():
    env = os.environ.get("GTFS_VALIDATION_DUCKDB_BINS")
    if env:
        return [b for b in env.split(os.pathsep) if b]
    if os.environ.get("DUCKDB_BIN"):
        return [os.environ["DUCKDB_BIN"]]
    refs = [REF / "tools/duckdb-2.0.0/duckdb", REF / "tools/duckdb-1.4.3/duckdb"] if REF else []
    found = [str(p) for p in refs if p.exists()]
    return found or ["duckdb"]


def section(name):
    return (SQL / f"{name}.sql").read_text()


def quote(text):
    return "'" + str(text).replace("'", "''") + "'"


def subst(text, **values):
    for key, value in values.items():
        text = text.replace("{{" + key + "}}", value)
    return text


def date_expr(date):
    return "current_date" if date is None else f"DATE {quote(date)}"


def file_values(table, path):
    # Same order as the C++ PRAGMA: the user-supplied path last, so its text is never rescanned.
    return {
        "TABLE": table,
        "FILE": quote(table + ".txt"),
        "REQUIRED": "true" if table in REQUIRED else "false",
        "PATH": quote(path),
    }


def pragma_sql(feed_dir, date):
    """The statements PRAGMA gtfs_validate(feed_dir, date) executes (src/gtfs_extension.cpp mirrors this)."""
    feed_dir = Path(feed_dir)
    # Outside Windows DuckDB's glob also reads a backslash as an escape.
    names = "*, ? or [" if os.name == "nt" else "*, ?, [ or \\"
    if any(c in str(feed_dir) for c in ("*?[" if os.name == "nt" else "*?[\\")):
        raise RuntimeError(f"gtfs_validate: {feed_dir} has {names}, which DuckDB reads as a file pattern")
    if not any((feed_dir / f"{table}.txt").is_file() for table in FILES) and not feed_dir.is_dir():
        raise RuntimeError(f"gtfs_validate: {feed_dir} is not a directory")
    parts = [
        section("validate_schema"),
        subst(section("validate_begin"), DATE=date_expr(date), DIRECTORY=quote(str(feed_dir))),
    ]
    for table in FILES:
        path = feed_dir / f"{table}.txt"
        name = "validate_load" if path.is_file() else "validate_missing"
        parts.append(subst(section(name), **file_values(table, str(path))))
    parts.append(section("validate_finish"))
    return parts


QUERIES = {
    "notices": "SELECT code, severity, filename, csv_row_number, notice::VARCHAR AS notice "
    "FROM gtfs_validation_notices ORDER BY ALL",
    "files": "SELECT * FROM gtfs_validation_files ORDER BY filename",
}


_ONE_TRANSACTION = {}


def pragma_in_one_transaction(bin):
    """Whether `bin` runs PRAGMA gtfs_validate in one transaction. DuckDB v2.0 runs a statement that expands into
    several in one transaction; v1.4 commits each. It matters: a table written in an open transaction gives the optimizer
    no statistics, and a replaced or emptied one keeps its memory until the transaction ends."""
    if bin not in _ONE_TRANSACTION:
        env = {k: v for k, v in os.environ.items() if k != "AI_AGENT"}
        sql = "SELECT library_version FROM pragma_version();"
        proc = subprocess.run(
            [bin, "-batch", "-noheader", "-list", ":memory:", "-c", sql],
            capture_output=True,
            text=True,
            env=env,
            timeout=120,
        )
        lines = proc.stdout.strip().splitlines()
        if proc.returncode != 0 or not lines:
            raise RuntimeError(f"{bin} failed ({proc.returncode}): {proc.stderr.strip()[-2000:]}")
        _ONE_TRANSACTION[bin] = not lines[-1].strip().lstrip("v").startswith(("0.", "1."))
    return _ONE_TRANSACTION[bin]


def emulated_pragma(feed_dir, date, bin, then=()):
    """The statements PRAGMA gtfs_validate runs, then `then`. Where `bin` runs the PRAGMA in one transaction
    (pragma_in_one_transaction), all of them run in one, so `then` sees what the PRAGMA's own statements see: an EXPLAIN
    plans without the statistics of the tables the PRAGMA wrote, as its rules are planned."""
    parts = pragma_sql(feed_dir, date) + list(then)
    if pragma_in_one_transaction(bin):
        parts = ["BEGIN TRANSACTION;"] + parts + ["COMMIT;"]
    return parts


def validate_then(feed_dir, date, bin, tmp, statements, macro_overrides=None):
    """Validates feed_dir (the real PRAGMA with GTFS_EXTENSION, else the emulation), runs `statements` in the same
    session (in the emulation's transaction, see emulated_pragma) and returns the CLI's stdout. macro_overrides (a
    list, possibly empty) forces the emulation and runs its CREATE OR REPLACE MACRO statements after the macro
    sections."""
    ext = os.environ.get("GTFS_EXTENSION")
    if ext and macro_overrides is None:
        args = [f"PRAGMA gtfs_validate({quote(str(feed_dir))}, {quote(date) if date else 'NULL'});"]
        script = [f"LOAD {quote(ext)};"] + args + list(statements)
    else:
        script = [section("validate_schema")] + [section(s) for s in MACRO_SECTIONS] + list(macro_overrides or [])
        script += emulated_pragma(feed_dir, date, bin, statements)
    script_path = os.path.join(tmp, "script.sql")
    Path(script_path).write_text("\n".join(script))
    env = {k: v for k, v in os.environ.items() if k != "AI_AGENT"}
    cmd = [bin, "-bail", "-batch"] + (["-unsigned"] if ext else []) + [":memory:", "-c", f".read {script_path}"]
    proc = subprocess.run(cmd, capture_output=True, text=True, env=env, cwd=tmp, timeout=3600)
    if proc.returncode != 0 or "Error" in proc.stderr:
        raise RuntimeError(f"{bin} failed ({proc.returncode}): {proc.stderr.strip()[-4000:]}")
    return proc.stdout


def run(feed_dir, date=DEFAULT_DATE, bin=None, queries=None, macro_overrides=None):
    """Validates feed_dir and returns {query name: rows} for QUERIES plus `queries` (macro_overrides: validate_then)."""
    bin = bin or duckdb_bins()[0]
    feed_dir = Path(feed_dir).resolve()
    queries = {**QUERIES, **(queries or {})}
    with tempfile.TemporaryDirectory(prefix="gtfs-validate-") as tmp:
        copies = [
            f"COPY ({sql}) TO {quote(os.path.join(tmp, name + '.json'))} (FORMAT JSON, ARRAY true);"
            for name, sql in queries.items()
        ]
        validate_then(feed_dir, date, bin, tmp, copies, macro_overrides)
        out = {}
        for name in queries:
            rows = json.loads(Path(tmp, name + ".json").read_text() or "[]")
            out[name] = rows
        for row in out["notices"]:
            row["notice"] = json.loads(row["notice"]) if row["notice"] is not None else None
        return out


def notices(feed_dir, date=DEFAULT_DATE, bin=None):
    return run(feed_dir, date, bin)["notices"]


def fixes(feed_dir, date=DEFAULT_DATE, bin=None):
    """Validates feed_dir and returns (its notices, the edits gtfs_validation_fixes() proposes for them)."""
    query = "SELECT * REPLACE (notice::VARCHAR AS notice) FROM gtfs_validation_fixes() ORDER BY ALL"
    out = run(feed_dir, date, bin, {"fixes": query})
    for row in out["fixes"]:
        row["notice"] = json.loads(row["notice"])
    return out["notices"], out["fixes"]


# ---------------------------------------------------------------- applying fixes

# gtfs_vc_token_re() of sql/validate_core.sql: one token per value, its separator first (LF starts a record).
TOKEN = re.compile(
    r'\n#[^\n]*|[,\n][\x00-\x09\x0B-\x20]*"(?:[^"]|"")*\Z|[,\n][\x00-\x09\x0B-\x20]*"(?:[^"]|"")*"[^,\n]*|[,\n][^,\n]*'
)
OPEN = re.compile(r'.[\x00-\x20]*"(?:[^"]|"")*', re.S)
SPACES = "".join(map(chr, range(33)))


def _records(text):
    """(line, raw text, LF or nothing) of each CSV record of a file as the validator counts them: `line` is the one the
    record ends on, its csv_row_number. Only a quoted value makes a record longer than a line."""
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        raw = lines[i]
        while '"' in raw and not raw.startswith("#") and i + 1 < len(lines):
            if not OPEN.fullmatch(TOKEN.findall("\n" + raw)[-1]):
                break
            i += 1
            raw += "\n" + lines[i]
        yield i + 1, raw, "\n" if i + 1 < len(lines) else ""
        i += 1


def _token_value(token):
    body = token[1:].strip(SPACES)
    if not body.startswith('"'):
        return body
    return re.match(r'"((?:[^"]|"")*)', body).group(1).replace('""', '"')


def _edited(raw, columns, edits, added):
    """The record with each {field: new value} written in and a value for each added column; every other value keeps its
    text."""
    # The CR of a CRLF line belongs to its last token.
    cr = "\r" if raw.endswith("\r") else ""
    tokens = TOKEN.findall("\n" + raw.removesuffix("\r")) + [","] * len(added)
    for field, value in edits.items():
        i, value = (columns + added).index(field), value or ""
        quoted = tokens[i][1:].lstrip(SPACES).startswith('"')
        if value and (quoted or re.search(r'[",\r\n]|^[\x00-\x20#]|[\x00-\x20]\Z', value)):
            value = '"' + value.replace('"', '""') + '"'
        tokens[i] = tokens[i][0] + value
    return "".join(tokens)[1:] + cr


def apply_fixes(feed_dir, fix_rows, out_dir):
    """Copies feed_dir to out_dir with edits of gtfs_validation_fixes() made as it documents: by the line a record ends
    on, the highest step last, a delete over updates, a column the file lacks added. Everything else keeps its bytes."""
    edits = defaultdict(lambda: defaultdict(list))
    for row in sorted(fix_rows, key=lambda r: r["step"]):
        edits[row["filename"]][row["csv_row_number"]].append(row)
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True)
    for path in Path(feed_dir).iterdir():
        if path.name not in edits:
            shutil.copyfile(path, out_dir / path.name)
            continue
        todo, columns, added, out = dict(edits[path.name]), None, [], []
        bom, text = re.match("(\ufeff{0,2})(.*)", path.read_bytes().decode("utf-8", "surrogateescape"), re.S).groups()
        for line, raw, end in _records(text):
            rows = todo.pop(line, [])
            if any(r["action"] == "delete" for r in rows):
                continue
            new = {r["field"]: r["new_value"] for r in rows}
            if columns is None and raw.strip(SPACES) and not raw.startswith("#"):
                columns = [_token_value(t) for t in TOKEN.findall("\n" + raw)]
                fields = [r["field"] for rows in todo.values() for r in rows if r["action"] == "update"]
                added = sorted(set(fields) - set(columns))
                new = {field: field for field in added}
            row = raw.strip(SPACES) and not raw.startswith("#")
            out.append((_edited(raw, columns, new, added) if new or (added and row) else raw) + end)
        if todo:
            raise RuntimeError(f"{path.name} has no record that ends on line {sorted(todo)}")
        (out_dir / path.name).write_bytes((bom + "".join(out)).encode("utf-8", "surrogateescape"))
    return out_dir


def plan(feed_dir, sql, date=DEFAULT_DATE, bin=None):
    """Validates feed_dir, then returns the physical plan of `sql` as a flat list of {"name", "extra_info"} operators."""
    bin = bin or duckdb_bins()[0]
    with tempfile.TemporaryDirectory(prefix="gtfs-validate-") as tmp:
        stdout = validate_then(Path(feed_dir).resolve(), date, bin, tmp, [f"EXPLAIN (FORMAT JSON) {sql};"])
    # The JSON array starts at the only unindented "[" line (DuckDB v1.4 prints a "Physical Plan" box before it).
    lines = stdout.splitlines()
    nodes = json.loads("\n".join(lines[max(i for i, line in enumerate(lines) if line == "[") :]))
    ops = []
    while nodes:
        node = nodes.pop()
        ops.append({"name": node["name"].strip(), "extra_info": node.get("extra_info") or {}})
        nodes.extend(node.get("children", []))
    return ops


def operator_rows(feed_dir, sql, date=DEFAULT_DATE, bin=None):
    """Validates feed_dir, runs `sql` with EXPLAIN ANALYZE (in the emulation's transaction, see emulated_pragma) and
    returns its operators as a flat list of {"name", "rows", "extra_info"}, rows being what each one output."""
    bin = bin or duckdb_bins()[0]
    with tempfile.TemporaryDirectory(prefix="gtfs-validate-") as tmp:
        stdout = validate_then(Path(feed_dir).resolve(), date, bin, tmp, [f"EXPLAIN (ANALYZE, FORMAT JSON) {sql};"])
    nodes = [json.loads(stdout[stdout.index("{") : stdout.rindex("}") + 1])]
    ops = []
    while nodes:
        node = nodes.pop()
        # DuckDB v2.0 names them type / intermediate_rows, v1.4 operator_type / operator_cardinality.
        rows = node.get("intermediate_rows", node.get("operator_cardinality"))
        if rows is not None:
            name = node.get("type", node.get("operator_type"))
            ops.append({"name": name, "rows": rows, "extra_info": node.get("extra_info") or {}})
        nodes.extend(node.get("operator", []) + node.get("children", []))
    return ops


# ---------------------------------------------------------------- fixtures


def fixture_names(pattern=None):
    pattern = pattern or os.environ.get("GTFS_VALIDATION_FIXTURES", "*")
    return sorted(
        p.name
        for p in FEEDS.iterdir()
        if p.is_dir() and fnmatch.fnmatch(p.name, pattern) and (p / "expected.json").exists()
    )


def materialize(name, dest):
    """Writes fixture `name` into dest: feeds/base + the fixture's files, minus names listed in its _remove file.
    A fixture with a _standalone file does not start from base."""
    src = FEEDS / name
    dest = Path(dest)
    dest.mkdir(parents=True, exist_ok=True)
    if not (src / "_standalone").exists() and name != "base":
        for f in (FEEDS / "base").iterdir():
            if f.is_file() and not f.name.startswith(("_", "expected")):
                shutil.copyfile(f, dest / f.name)
    for f in src.iterdir():
        if f.is_file() and not f.name.startswith("_") and f.name not in ("expected.json", "fixes.json"):
            shutil.copyfile(f, dest / f.name)
    if (src / "_remove").exists():
        for line in (src / "_remove").read_text().split():
            (dest / line).unlink(missing_ok=True)
    return dest


def expected(name):
    return json.loads((FEEDS / name / "expected.json").read_text())


# The columns of gtfs_validation_fixes() that fixes.json lists, one edit per line.
EDIT = ("code", "filename", "csv_row_number", "action", "field", "old_value", "new_value", "description")


def edits(fix_rows):
    """The rows of gtfs_validation_fixes() as fixes.json lists them, in the order they apply."""
    return [[row[k] for k in EDIT] for row in fix_rows]


def expected_edits(name):
    """The edits recorded for a fixture (harness.py fixes), None when it has none."""
    path = FEEDS / name / "fixes.json"
    return json.loads(path.read_text()) if path.exists() else None


# ---------------------------------------------------------------- oracle


def oracle_report(feed, date=DEFAULT_DATE):
    """MobilityData report.json for a feed dir or zip, cached by content."""
    jar = os.environ.get("GTFS_VALIDATOR_JAR")
    if not jar and REF:
        jar = str(REF / "tools/oracle/jar" / ORACLE_JAR)
    if not jar:
        raise RuntimeError("set GTFS_VALIDATOR_JAR or GTFS_VALIDATION_REF to run the official validator")
    java = os.environ.get("GTFS_VALIDATOR_JAVA", "java")
    h = hashlib.sha256(f"{date}\0{Path(jar).name}".encode())
    feed = Path(feed)
    entries = sorted(feed.iterdir()) if feed.is_dir() else [feed]
    for f in entries:
        if f.is_file():
            h.update(f.name.encode() + b"\0" + hashlib.sha256(f.read_bytes()).digest())
    default_cache = REF / "oracle-cache" if REF else Path(tempfile.gettempdir()) / "gtfs-validator-oracle-cache"
    cache = Path(os.environ.get("GTFS_VALIDATOR_ORACLE_CACHE", default_cache))
    cache.mkdir(parents=True, exist_ok=True)
    cached = cache / f"{h.hexdigest()}.json"
    if cached.exists():
        return json.loads(cached.read_text())
    with tempfile.TemporaryDirectory(prefix="oracle-") as out:
        proc = subprocess.run(
            [java, "-jar", jar, "-i", str(feed), "-o", out, "-d", date, "-svu"],
            capture_output=True,
            text=True,
            timeout=7200,
        )
        report = Path(out, "report.json")
        if not report.exists():
            raise RuntimeError(f"oracle failed ({proc.returncode}): {proc.stderr[-3000:]}")
        cached.write_text(report.read_text())
    return json.loads(cached.read_text())


FILE_KEYS = ("filename", "childFilename", "parentFilename")


def out_of_scope_emitter(code, notice):
    """Oracle notices on validated files whose Java emitter reads a file this port does not read."""
    # RouteAgencyIdValidator (agency.txt + routes.txt): routes.agency_id required or recommended by agency count.
    if (
        code in ("missing_required_field", "missing_recommended_field")
        and notice.get("filename") == "routes.txt"
        and notice.get("fieldName") == "agency_id"
    ):
        return True
    return False


def registry(bin=None):
    bin = bin or duckdb_bins()[0]
    env = {k: v for k, v in os.environ.items() if k != "AI_AGENT"}
    proc = subprocess.run(
        [
            bin,
            "-json",
            ":memory:",
            "-c",
            f".read {SQL / 'validate_registry.sql'}",
            "-c",
            "SELECT * FROM gtfs_validation_rules() ORDER BY code",
        ],
        capture_output=True,
        text=True,
        env=env,
        check=True,
    )
    text = proc.stdout[proc.stdout.index("[") :]
    return {r["code"]: r for r in json.loads(text)}


def in_scope(report, rules, strict=True):
    """The oracle notices this port must reproduce: registered codes whose file fields name only validated files.
    Returns (rows, truncated codes). The oracle exports at most 1000 sample notices per code; strict mode (fixtures)
    refuses truncated codes."""
    keep, truncated = [], set()
    for group in report["notices"]:
        if group["code"] not in rules:
            continue
        for n in group.get("sampleNotices", []):
            # A file field can name alternatives ("calendar.txt or calendar_dates.txt" for trips.service_id foreign
            # keys): in scope when every alternative is a validated file.
            files = [f for k in FILE_KEYS if isinstance(n.get(k), str) for f in n[k].split(" or ")]
            if all(f in GTFS_FILENAMES for f in files) and not out_of_scope_emitter(group["code"], n):
                keep.append({"code": group["code"], "severity": group["severity"], "notice": n})
        if group["totalNotices"] > len(group.get("sampleNotices", [])):
            if strict:
                raise RuntimeError(f"oracle truncated {group['code']} samples; use a smaller fixture")
            truncated.add(group["code"])
    return sorted(keep, key=lambda r: (r["code"], json.dumps(r["notice"], sort_keys=True))), truncated


# ---------------------------------------------------------------- comparison


def _is_number(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _inexact(v):
    """Decimal scalars, and number lists holding a float (S2LatLng pairs such as `match`), compare with a tolerance."""
    if isinstance(v, float):
        return not float(v).is_integer()
    return isinstance(v, list) and bool(v) and all(map(_is_number, v)) and any(isinstance(x, float) for x in v)


def _split(notice):
    exact, floats = {}, {}
    for k, v in notice.items():
        if _inexact(v):
            floats[k] = v
        else:
            exact[k] = v
    return json.dumps(exact, sort_keys=True), floats


def _near(x, y, rel_tol, abs_tol):
    if isinstance(x, float) and isinstance(y, float):
        if math.isnan(x) and math.isnan(y):
            return True
        if x == 0 and y == 0:
            # report.json prints -0.0 and 0.0 differently, and atan2 tells them apart: the sign must match.
            return math.copysign(1.0, x) == math.copysign(1.0, y)
    return math.isclose(x, y, rel_tol=rel_tol, abs_tol=abs_tol)


def _close(a, b):
    """Decimal fields match to rel_tol 1e-6; coordinate lists to 1e-9 (about 1 cm), which still absorbs last-bit
    differences between DuckDB's and Java's sin, cos and atan2. NaN matches NaN."""
    if set(a) != set(b):
        return False
    for k in a:
        x, y = a[k], b[k]
        if isinstance(x, list) or isinstance(y, list):
            if not (isinstance(x, list) and isinstance(y, list) and len(x) == len(y)):
                return False
            if not all(_near(p, q, 1e-9, 1e-12) for p, q in zip(x, y)):
                return False
        elif not _near(x, y, 1e-6, 1e-9):
            return False
    return True


def compare(ours, theirs):
    """Multiset comparison of [{code, severity, notice}]; inexact fields match as in _close.
    Returns (missing: in theirs not ours, extra: in ours not theirs)."""
    buckets = defaultdict(list)
    for t in theirs:
        exact, floats = _split(t["notice"])
        buckets[(t["code"], t["severity"], exact)].append((floats, t))
    extra = []
    for o in ours:
        exact, floats = _split(o["notice"])
        bucket = buckets.get((o["code"], o["severity"], exact), [])
        hit = next((i for i, (f, _) in enumerate(bucket) if _close(f, floats)), None)
        if hit is None:
            extra.append(o)
        else:
            bucket.pop(hit)
    missing = [t for b in buckets.values() for _, t in b]
    return missing, extra


def known_differences(missing, extra, known):
    """Checks a fixture's differences against its expected.json known_differences ({reason, missing, extra}: the
    oracle notices this port is known to lack, and the notices it is known to add; docs/validation.md, Known
    differences). Returns (missing, extra) left over: differences not listed, and listed ones that did not occur
    (stale) — both must be empty, so a known difference is still checked notice by notice."""
    stale_missing, missing = compare(missing, known.get("missing", []))
    stale_extra, extra = compare(extra, known.get("extra", []))
    return missing + stale_extra, extra + stale_missing


def describe(missing, extra, limit=8):
    lines = []
    for label, rows in (("MISSING (oracle has, we do not)", missing), ("EXTRA (we have, oracle does not)", extra)):
        if rows:
            counts = Counter(r["code"] for r in rows)
            lines.append(f"{label}: " + ", ".join(f"{c}x{n}" for c, n in sorted(counts.items())))
            for r in rows[:limit]:
                lines.append(f"  {r['code']} {json.dumps(r['notice'], sort_keys=True)}")
    return "\n".join(lines)


def strip(rows):
    return [{"code": r["code"], "severity": r["severity"], "notice": r["notice"]} for r in rows]


# ---------------------------------------------------------------- CLI


def _feed_dir(arg, tmp):
    """A feed dir as it is, or a zip's root GTFS files extracted into tmp, as the official validator picks them.

    GtfsZipFileInput lists the entries whose name has no "/" (GtfsZipFileInput.java l.61-65), and GtfsFeedLoader
    matches each to a GTFS file by its lower-cased name (GtfsFeedLoader.java l.131-132): `Stops.txt` or `STOPS.TXT` is
    read as stops.txt, and of two names that differ only in case the first in the zip wins (the other is an
    unknown_file). They are written here under the lower-case name, which this port reads.
    A zip with GTFS file names in a subfolder is refused: the official validator does not read those files (it reports
    invalid_input_files_in_subfolder), and this port only reads a directory's own files. That includes a zip whose
    files sit in a folder named like the zip (`feed.zip` holding `feed/stops.txt`): GtfsZipFileInput strips that folder
    from the names it lists (l.50-58), but reads each file by the stripped name, which is not the entry's, and reports
    csv_parsing_failed for every file.
    """
    p = Path(arg)
    if p.is_dir():
        return p
    with zipfile.ZipFile(p) as z:
        files = [info for info in z.infolist() if not info.is_dir()]
        nested = sorted(
            i.filename for i in files if "/" in i.filename and Path(i.filename).name.lower() in GTFS_FILENAMES
        )
        if nested:
            raise RuntimeError(f"{p} has GTFS files in a subfolder ({', '.join(nested[:5])}); zip them at its root")
        for info in files:
            name = info.filename.lower()
            if "/" not in info.filename and name in GTFS_FILENAMES and not (Path(tmp) / name).exists():
                (Path(tmp) / name).write_bytes(z.read(info))
    return Path(tmp)


def main(argv):
    import argparse

    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["run", "expect", "fixes", "diff"])
    ap.add_argument("targets", nargs="+")
    ap.add_argument("--date", default=DEFAULT_DATE)
    ap.add_argument("--bin")
    ap.add_argument("--known", help="expect: record the fixture's current differences as known, for this reason")
    a = ap.parse_args(argv)
    if a.cmd == "expect":
        rules = registry(a.bin)
        for name in a.targets:
            path = FEEDS / name / "expected.json"
            with tempfile.TemporaryDirectory() as tmp:
                feed = materialize(name, Path(tmp) / "feed")
                rows, _ = in_scope(oracle_report(feed, a.date), rules)
                out = {"date": a.date, "oracle": ORACLE, "notices": rows}
                if a.known:
                    missing, extra = compare(strip(notices(feed, a.date, a.bin)), rows)
                    order = lambda r: (r["code"], json.dumps(r["notice"], sort_keys=True))  # noqa: E731
                    out["known_differences"] = {
                        "reason": a.known,
                        "missing": sorted(missing, key=order),
                        "extra": sorted(extra, key=order),
                    }
                elif path.exists() and "known_differences" in json.loads(path.read_text()):
                    out["known_differences"] = json.loads(path.read_text())["known_differences"]
            path.write_text(json.dumps(out, indent=1, sort_keys=True) + "\n")
            known = out.get("known_differences")
            print(name, Counter(r["code"] for r in rows), f"known: {known['reason']}" if known else "")
        return 0
    if a.cmd == "fixes":
        for name in a.targets:
            with tempfile.TemporaryDirectory() as tmp:
                rows = edits(fixes(materialize(name, Path(tmp) / "feed"), a.date, a.bin)[1])
            lines = ",\n".join(" " + json.dumps(row, ensure_ascii=False) for row in rows)
            (FEEDS / name / "fixes.json").write_text(f"[\n{lines}\n]\n")
            print(name, len(rows), "edits")
        return 0
    with tempfile.TemporaryDirectory() as tmp:
        feed = _feed_dir(a.targets[0], tmp)
        ours = strip(notices(feed, a.date, a.bin))
        if a.cmd == "run":
            for (code, sev), n in sorted(Counter((r["code"], r["severity"]) for r in ours).items()):
                print(f"{sev:8} {code} {n}")
            return 0
        # The oracle reads the zip itself, as a user would run it; ours its root files (_feed_dir).
        report = oracle_report(a.targets[0], a.date)
        theirs, truncated = in_scope(report, registry(a.bin), strict=False)
        totals = {g["code"]: g["totalNotices"] for g in report["notices"]}
        missing, extra = compare(ours, theirs)
        # A truncated oracle code only exports 1000 samples: our extras for it are expected, not a difference.
        extra = [r for r in extra if r["code"] not in truncated]
        codes = sorted({r["code"] for r in ours + theirs})
        oc, tc = Counter(r["code"] for r in ours), Counter(r["code"] for r in theirs)
        for c in codes:
            if c in truncated:
                print(f"TRUNC {c}: ours {oc[c]} oracle total {totals[c]} (all files), in-scope samples {tc[c]}")
            else:
                print(f"{'OK  ' if oc[c] == tc[c] else 'DIFF'} {c}: ours {oc[c]} oracle {tc[c]}")
        print(describe(missing, extra))
        return 1 if missing or extra else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
