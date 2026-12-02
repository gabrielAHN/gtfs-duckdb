#!/usr/bin/env python3
"""Generate the per-table loader tables and macros of PRAGMA gtfs_validate (stdlib only).

    python3 test/validation/gen_loader.py          rewrite the LOADER-GENERATED blocks
    python3 test/validation/gen_loader.py --check  exit 1 when a block is out of date

Input: gtfs_vc_schema() in sql/validate_core.sql (per schema column: order, kind, Java type, level, bounds) and the
gtfs_v_<table> columns in sql/validate_schema.sql.
Output, between the LOADER-GENERATED-BEGIN and LOADER-GENERATED-END lines:
  sql/validate_schema.sql  gtfs_vc_wide_<table>: one row per data row, with row_length (NULL when the row has the
                           header's length), the raw value r_<column> of each schema column (NULL when the header lacks
                           it) and, for typed kinds, the value p_<column> Java parses; a typed column keeps its raw value
                           only where a notice can read it (the row is not plain, or the value does not parse)
  sql/validate_core.sql    gtfs_vc_wide_build_<table>(), gtfs_vc_cell_notices_<table>(), gtfs_vc_entities_<table>()
The checks are RowParser's and DefaultFieldValidator's, one column at a time (docs/validation-internals.md).
"""

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
CORE = REPO / "sql" / "validate_core.sql"
SCHEMA = REPO / "sql" / "validate_schema.sql"
BEGIN = "-- LOADER-GENERATED-BEGIN (test/validation/gen_loader.py; do not edit)"
END = "-- LOADER-GENERATED-END"

PARSE = {
    "integer": "gtfs_vc_int",
    "enum": "gtfs_vc_int",
    "time": "gtfs_vc_time",
    "color": "gtfs_vc_color",
    "float": "gtfs_vc_double",
    "latitude": "gtfs_vc_double",
    "longitude": "gtfs_vc_double",
    "date": "gtfs_vc_date",
}
SQL_TYPE = {
    "integer": "INTEGER",
    "enum": "INTEGER",
    "time": "INTEGER",
    "color": "INTEGER",
    "float": "DOUBLE",
    "latitude": "DOUBLE",
    "longitude": "DOUBLE",
    "date": "DATE",
}
INVALID = {
    "integer": "invalid_integer",
    "enum": "invalid_integer",
    "time": "invalid_time",
    "color": "invalid_color",
    "float": "invalid_float",
    "latitude": "invalid_float",
    "longitude": "invalid_float",
    "date": "invalid_date",
}
# gtfs_vc_wide_build_<table>() parses the trimmed value with these: the same results as PARSE's, cheaper.
PARSE_TRIMMED = {
    **PARSE,
    "integer": "gtfs_vc_wide_int",
    "enum": "gtfs_vc_wide_int",
    "time": "gtfs_vc_wide_time",
    "float": "gtfs_vc_wide_double",
    "latitude": "gtfs_vc_wide_double",
    "longitude": "gtfs_vc_wide_double",
}
STRING_KINDS = {"text", "id", "url", "timezone"}
BOUND_TEXT = {"POSITIVE": "positive ", "NON_NEGATIVE": "non-negative ", "NON_ZERO": "non-zero "}
BOUND_TEST = {"POSITIVE": "<= 0", "NON_NEGATIVE": "< 0", "NON_ZERO": "= 0"}


def schema():
    """{table: [column dict in schema order]} from gtfs_vc_schema()."""
    text = CORE.read_text()
    body = text.split("CREATE OR REPLACE MACRO gtfs_vc_schema() AS TABLE", 1)[1].split(") s(filename", 1)[0]
    row = re.compile(r"\('(\w+)\.txt', (\d+), '(\w+)', '(\w+)', '(\w+)', '(\w+)', (NULL|'\w+')\)")
    tables = {}
    for m in row.finditer(body):
        table, order, name, kind, java_type, level, bounds = m.groups()
        tables.setdefault(table, []).append(
            {
                "order": int(order),
                "name": name,
                "kind": kind,
                "java_type": java_type,
                "level": level,
                "bounds": None if bounds == "NULL" else bounds.strip("'"),
            }
        )
    for table, cols in tables.items():
        assert [c["order"] for c in cols] == list(range(1, len(cols) + 1)), table
        for c in cols:
            assert c["kind"] in STRING_KINDS or c["kind"] in PARSE, (table, c)
            assert c["bounds"] is None or c["kind"] in ("integer", "float"), (table, c)
    return tables


def entity_columns(table):
    """[(name, type)] of gtfs_v_<table> in validate_schema.sql, after csv_row_number."""
    text = SCHEMA.read_text()
    body = text.split(f"CREATE OR REPLACE TEMP TABLE gtfs_v_{table} (", 1)[1].split(");", 1)[0]
    cols = [tuple(part.split()) for part in body.replace("\n", " ").split(",")]
    assert cols[0] == ("csv_row_number", "BIGINT"), table
    return cols[1:]


def value(c):
    """The trimmed value (CsvRow.asString): the parser already trimmed every value of a plain row."""
    return f"CASE WHEN plain THEN r_{c['name']} ELSE gtfs_vc_trim(r_{c['name']}) END"


def wide_table(table, cols):
    parts = ["csv_row_number BIGINT", "plain BOOLEAN", "row_length INTEGER"]
    for c in cols:
        parts.append(f"r_{c['name']} VARCHAR")
        if c["kind"] in PARSE:
            parts.append(f"p_{c['name']} {SQL_TYPE[c['kind']]}")
    return f"CREATE OR REPLACE TEMP TABLE gtfs_vc_wide_{table} (\n  " + ",\n  ".join(parts) + ");"


def wide_parsers():
    """Parsers of a trimmed value for gtfs_vc_wide_build_<table>(): same results as gtfs_vc_int, _time, _double."""
    return (
        "-- gtfs_vc_int, cheaper for the common values: one ASCII digit, or 2 to 9 of them (both match its pattern, and\n"
        "-- the cast of 9 digits cannot overflow); a single other byte matches no part of the pattern.\n"
        "CREATE OR REPLACE MACRO gtfs_vc_wide_int(s) AS (\n"
        "  CASE WHEN strlen(s) = 1 THEN CASE WHEN s BETWEEN '0' AND '9' THEN ascii(s) - 48 END\n"
        "       WHEN strlen(s) <= 9 AND NOT (s GLOB '*[!0-9]*') THEN TRY_CAST(s AS INTEGER) ELSE gtfs_vc_int(s) END\n"
        ");\n"
        "-- gtfs_vc_time of a trimmed value: the INTERVAL cast of an H:MM:SS text that matches the pattern gives the same\n"
        "-- seconds as adding up its parts (checked for every matching text, on DuckDB v2.0 and v1.4), in less time.\n"
        "CREATE OR REPLACE MACRO gtfs_vc_wide_time(s) AS (\n"
        "  CASE WHEN regexp_full_match(s, '[0-9]{1,3}:[0-5][0-9]:[0-5][0-9]') THEN epoch(TRY_CAST(s AS INTERVAL))::INTEGER END\n"
        ");\n"
        "-- gtfs_vc_double of a trimmed value (trimming it again changes nothing). A number without NaN, Infinity or a\n"
        "-- suffix (the common case) matches the first pattern and is cast as it is: one regex instead of two.\n"
        "CREATE OR REPLACE MACRO gtfs_vc_wide_double(s) AS (\n"
        "  CASE WHEN regexp_full_match(s, '[+-]?(?:[0-9]+\\.?[0-9]*|\\.[0-9]+)(?:[eE][+-]?[0-9]+)?') THEN TRY_CAST(s AS DOUBLE)\n"
        "       WHEN regexp_full_match(s, '[+-]?(?:NaN|Infinity|(?:[0-9]+\\.?[0-9]*|\\.[0-9]+)(?:[eE][+-]?[0-9]+)?[fFdD]?)')\n"
        "       THEN TRY_CAST(CASE WHEN regexp_matches(s, '[fFdD]$') THEN regexp_replace(s, '[fFdD]$', '') ELSE s END AS DOUBLE)\n"
        "       WHEN regexp_full_match(s, gtfs_vc_hex_double_re()) THEN gtfs_vc_hex_double(s)\n"
        "  END\n"
        ");"
    )


def wide_rows():
    """The data rows every gtfs_vc_wide_build_<table>() reads (one macro for all tables)."""
    return (
        "-- Data rows of the file being loaded, as gtfs_vc_data_rows() gives them, for gtfs_vc_wide_build_<table>():\n"
        "-- csv_row_number; plain, true only when no value can have a character notice and every value is trimmed;\n"
        "-- trimmed, true when every value is already trimmed (String.trim()); fields, the row's values, where an empty\n"
        "-- string stands for NULL (nullif(fields[i], '') is the value). When the records are not stored\n"
        "-- (gtfs_vc_text.records) the lines are read here directly, the way gtfs_vc_line_records() parses them\n"
        "-- (never an 'open' line: that sets gtfs_vc_text.records). A line without a quote is only split when no value\n"
        "-- needs trimming: no char <= ' ' next to a comma or at an end. It is plain, besides gtfs_vc_line_records'\n"
        "-- plain lines, when its chars are all from ' ' to '~' (and CRs at its end) and no value starts or ends with a\n"
        "-- space: then its only chars <= ' ' are spaces inside values and the CRs, which trimming removes from the last\n"
        "-- value, so none of the four character notices applies.\n"
        "CREATE OR REPLACE MACRO gtfs_vc_wide_rows() AS TABLE\n"
        "WITH l AS (\n"
        "  SELECT line_no, line, contains(line, '\"') AS q\n"
        "  FROM gtfs_vc_lines, gtfs_vc_state s\n"
        "  WHERE NOT (SELECT records FROM gtfs_vc_text) AND s.header_ok\n"
        "    AND line_no > (SELECT header_rec FROM gtfs_vc_text) AND (s.fail_rec IS NULL OR line_no < s.fail_rec)\n"
        "    -- kind 'row', or 'ws' on the last record (gtfs_vc_data_rows); never 'open' here. A first char above ' '\n"
        "    -- (ascii gives its code point) is not whitespace: no regex for it.\n"
        "    AND line <> '' AND NOT starts_with(line, '#')\n"
        "    AND (ascii(line) > 32 OR regexp_matches(line, '[^\\x00-\\x20]') OR line_no = (SELECT last_rec FROM gtfs_vc_text))\n"
        "),\n"
        "c AS (\n"
        "  SELECT line_no, line, q, CASE WHEN q THEN string_split(line, '\"') END AS qp,\n"
        "    CASE WHEN NOT regexp_matches(line, '[^\\x21-\\x7E\\r]|\\r[^\\r]') THEN true WHEN q THEN false\n"
        "         ELSE NOT regexp_matches(line, '[^\\x20-\\x7E\\r]|\\r[^\\r]|(?:^|,) | (?:,|\\r|$)') END AS plain\n"
        "  FROM l\n"
        ")\n"
        "SELECT line_no AS csv_row_number, plain, NOT q AS trimmed,\n"
        "  -- A line whose values are each either quoted, \"...\" without a quote inside, or unquoted without a quote and\n"
        "  -- without a char <= ' ' at an end: each value is the text between its quotes, or the unquoted text\n"
        "  -- (gtfs_vc_token_value gives the same). Split at its quotes, the even parts are the quoted values and the odd\n"
        "  -- ones the unquoted text around them: an odd part after a quote starts with the comma that ends that quoted\n"
        "  -- value, and one before a quote ends with the comma before it, so their split drops that first or last value.\n"
        "  CASE WHEN q AND regexp_full_match(line,\n"
        "         '(?:\"[^\"]*\"|(?:[^,\"\\x00-\\x20](?:[^,\"]*[^,\"\\x00-\\x20])?)?)(?:,(?:\"[^\"]*\"|(?:[^,\"\\x00-\\x20](?:[^,\"]*[^,\"\\x00-\\x20])?)?))*')\n"
        "       THEN flatten(list_transform(qp, lambda p, i: CASE WHEN i % 2 = 0 THEN [p]\n"
        "              ELSE list_slice(string_split(p, ','), CASE WHEN i = 1 THEN 1 ELSE 2 END,\n"
        "                              CASE WHEN i = len(qp) THEN -1 ELSE -2 END) END))\n"
        "       WHEN q\n"
        "       THEN list_transform(\n"
        "              list_transform(regexp_extract_all(chr(10) || line, gtfs_vc_token_re()),\n"
        "                lambda t: {'b': t[2:], 'lb': gtfs_vc_ltrim(t[2:]), 'c': starts_with(t, chr(10) || '#')}),\n"
        "              lambda x: gtfs_vc_token_value(x.b, x.lb, x.c))\n"
        "       -- a ws line gives [NULL] in every branch: it holds no comma, and trimming empties it\n"
        "       WHEN plain THEN string_split(CASE WHEN contains(line, chr(13)) THEN replace(line, chr(13), '') ELSE line END,\n"
        "                                    ',')\n"
        "       WHEN NOT regexp_matches(line, '(?:^|,)[\\x00-\\x20]|[\\x00-\\x20](?:,|$)') THEN string_split(line, ',')\n"
        "       ELSE list_transform(string_split(line, ','), lambda f: nullif(gtfs_vc_trim(f), '')) END AS fields\n"
        "FROM c\n"
        "UNION ALL\n"
        "SELECT r.csv_row_number, r.plain, r.plain, CASE WHEN r.kind = 'ws' THEN [NULL]::VARCHAR[] ELSE r.fields END\n"
        "FROM gtfs_vc_records r, gtfs_vc_state s\n"
        "WHERE s.header_ok AND r.rec_no > (SELECT header_rec FROM gtfs_vc_text)\n"
        "  AND (r.kind = 'row' OR (r.kind = 'ws' AND r.rec_no = (SELECT last_rec FROM gtfs_vc_text)))\n"
        "  AND (s.fail_rec IS NULL OR r.rec_no < s.fail_rec);"
    )


def wide_build(table, cols):
    # Three levels: the raw values of the row, then the parsed ones, then the raw value of a typed column only where a
    # notice can read it. A plain row's parsed value needs no raw one (no character notice applies to it, and a value
    # that parses has no invalid_<type> notice), and NULL takes less memory than the text.
    outer = ["csv_row_number", "plain", "row_length"]
    middle = ["csv_row_number", "plain", "row_length"]
    inner = [
        "d.csv_row_number",
        "d.plain",
        "d.trimmed",
        "CASE WHEN len(d.fields) = 1 AND nullif(d.fields[1], '') IS NULL THEN 0 WHEN len(d.fields) = s.header_n THEN NULL\n"
        "         ELSE len(d.fields) END::INTEGER AS row_length",
    ]
    for c in cols:
        name = c["name"]
        middle.append(f"r_{name}")
        if c["kind"] in PARSE:
            v = f"CASE WHEN trimmed THEN r_{name} ELSE gtfs_vc_trim(r_{name}) END"
            middle.append(f"{PARSE_TRIMMED[c['kind']]}({v}) AS p_{name}")
            outer.append(f"CASE WHEN p_{name} IS NULL OR NOT plain THEN r_{name} END AS r_{name}")
            outer.append(f"p_{name}")
        else:
            outer.append(f"r_{name}")
        inner.append(f"nullif(d.fields[p.pos[{c['order']}]], '') AS r_{name}")
    return (
        f"-- Data rows of {table}.txt: row_length (NULL when the row has the header's length, 0 for an empty row, else\n"
        f"-- its length), the raw value of each schema column (the header's column of that name, NULL without one) and\n"
        f"-- the value Java parses from the trimmed one. A typed column keeps its raw value only when the row is not\n"
        f"-- plain or the value does not parse: no notice reads it otherwise.\n"
        f"CREATE OR REPLACE MACRO gtfs_vc_wide_build_{table}() AS TABLE\n"
        f"SELECT " + ",\n  ".join(outer) + "\n"
        "FROM (\n  SELECT " + ",\n    ".join(middle) + "\n"
        "  FROM (\n    SELECT " + ",\n      ".join(inner) + "\n"
        "    FROM gtfs_vc_wide_rows() d, gtfs_vc_state s, gtfs_vc_pos p));"
    )


def checks(table, c):
    """[(condition, code, json_object)] for one column: gtfs_vc_cell_notices' checks of one cell, in its order."""
    name, kind, raw, v, p = c["name"], c["kind"], f"r_{c['name']}", value(c), f"p_{c['name']}"
    out = []
    if c["level"] in ("REQUIRED", "RECOMMENDED"):
        code = "missing_required_field" if c["level"] == "REQUIRED" else "missing_recommended_field"
        # A typed column's raw value is NULL too where its parsed value stands for it (gtfs_vc_wide_build_<table>).
        out.append((f"{raw} IS NULL AND {p} IS NULL" if kind in PARSE else f"{raw} IS NULL", code, ""))
    # A plain row (gtfs_vc_wide_rows) has only chars from ' ' to '~', CRs only at its end and no value starting or
    # ending with a space (or only chars from '!' to '~'): none of these four notices can apply to it.
    out.append((f"NOT plain AND contains({raw}, chr(65533))", "invalid_character", f", 'fieldValue', {raw}"))
    out.append(
        (
            f"NOT plain AND (contains({raw}, chr(10)) OR contains({raw}, chr(13)))",
            "new_line_in_value",
            f", 'fieldValue', {raw}",
        )
    )
    out.append(
        (f"NOT plain AND gtfs_vc_trim({raw}) <> {raw}", "leading_or_trailing_whitespaces", f", 'fieldValue', {raw}")
    )
    if kind == "id":
        out.append(
            (
                f"NOT plain AND regexp_matches({v}, '[^\\x20-\\x7E]')",
                "non_ascii_or_non_printable_char",
                f", 'fieldValue', {v}",
            )
        )
    if kind == "url":
        out.append((f"{raw} IS NOT NULL AND NOT gtfs_vc_url_ok({v})", "invalid_url", f", 'fieldValue', {v}"))
    if kind == "timezone":
        out.append((f"{raw} IS NOT NULL AND NOT gtfs_vc_timezone_ok({v})", "invalid_timezone", f", 'fieldValue', {v}"))
    if kind in PARSE:
        out.append((f"{raw} IS NOT NULL AND {p} IS NULL", INVALID[kind], f", 'fieldValue', {v}"))
    if kind == "enum":
        out.append(
            (
                enum_unrecognized(c["java_type"], p),
                "unexpected_enum_value",
                f", 'fieldValue', {p}::INTEGER",
            )
        )
    # checkBounds: Integer/Double.compareTo(0) (-0.0 is below 0.0, NaN above), asLatitude / asLongitude ranges
    if kind in ("latitude", "longitude"):
        limit = 90 if kind == "latitude" else 180
        out.append(
            (
                f"isnan({p}) OR NOT (-{limit} <= {p} AND {p} <= {limit})",
                "number_out_of_range",
                f", 'fieldType', '{kind} within [-{limit}, {limit}]', 'fieldValue', to_json({p})",
            )
        )
    elif kind == "integer" and c["bounds"]:
        out.append(
            (
                f"{p} {BOUND_TEST[c['bounds']]}",
                "number_out_of_range",
                f", 'fieldType', '{BOUND_TEXT[c['bounds']]}integer', 'fieldValue', to_json({p}::INTEGER)",
            )
        )
    elif kind == "float" and c["bounds"]:
        out.append(
            (
                f"gtfs_vc_cmp0('float', NULL::INTEGER, {p}) {BOUND_TEST[c['bounds']]}",
                "number_out_of_range",
                f", 'fieldType', '{BOUND_TEXT[c['bounds']]}float', 'fieldValue', to_json({p})",
            )
        )
    return [
        (
            cond,
            code,
            f"json_object('filename', '{table}.txt', 'csvRowNumber', csv_row_number, 'fieldName', '{name}'{extra})",
        )
        for cond, code, extra in out
    ]


def enum_unrecognized(java_type, p):
    """gtfs_validation_enum_name(java_type, p) = 'UNRECOGNIZED', spelled as the list of the type's values."""
    text = (REPO / "sql" / "validate_registry.sql").read_text()
    head = "CREATE OR REPLACE MACRO gtfs_validation_enum_name(enum_type, value) AS ("
    body = text.split(head, 1)[1].split(");", 1)[0]
    m = re.search(rf"\n\s*WHEN '{java_type}' THEN CASE value ((?:WHEN -?\d+ THEN '\w+' )+)END\n", body)
    assert m, java_type
    values = re.findall(r"WHEN (-?\d+) THEN", m.group(1))
    # NULL stays NULL (no notice), as with the macro; every other value outside the list is UNRECOGNIZED.
    return f"{p} NOT IN ({', '.join(values)})"


def prefilter(c):
    """Conditions, cheap to test, together true for every value of c with a notice other than the character ones."""
    out = []
    for cond, code, _ in checks("", c):
        if code in ("invalid_url", "invalid_timezone"):
            # long expressions: only the second step spells them
            cond = f"r_{c['name']} IS NOT NULL"
        if not cond.startswith("NOT plain AND "):
            out.append(cond)
    return out


def char_prefilter(cols):
    """True for every row where a value can have one of the four character notices (invalid_character,
    new_line_in_value, leading_or_trailing_whitespaces, non_ascii_or_non_printable_char), in fewer tests than the
    up to four per value of checks(). Such a value holds U+FFFD, LF or CR, or starts or ends with a char <= ' ', or
    (only an id) holds a char outside ' '..'~'.
    - A typed value: either it does not parse (invalid_<type>, kept by the plain-independent tests) or it is its parsed
      text, which holds none of U+FFFD, LF and CR, between chars <= ' ': it needs only the first and last char tested
      (x < '!' compares the first byte).
    - Ids, then texts: one regexp per group over the values joined by a separator (NULLs are left out, so a value
      starting or ending with a space follows the start or a separator, or precedes one or the end). A char below ' '
      covers LF, CR and the other chars <= ' '. Texts are joined by U+FFFF (they often hold ', ')."""
    out = [f"r_{c['name']} < '!' OR right(r_{c['name']}, 1) < '!'" for c in cols if c["kind"] in PARSE]
    for kinds, sep, sep_re, chars in (
        ({"id"}, "','", ",", "[^\\x20-\\x7E]"),
        (STRING_KINDS - {"id"}, "chr(65535)", "\\x{FFFF}", "[\\x00-\\x1F\\x{FFFD}]"),
    ):
        names = [f"r_{c['name']}" for c in cols if c["kind"] in kinds]
        if len(names) == 1:
            out.append(f"regexp_matches({names[0]}, '{chars}|^ | $')")
        elif names:
            joined = f"concat_ws({sep}, {', '.join(names)})"
            out.append(f"regexp_matches({joined}, '{chars}|(?:^|{sep_re}) | (?:{sep_re}|$)')")
    return " OR ".join(out)


def cell_notices(table, cols):
    all_checks = [chk for c in cols for chk in checks(table, c)]
    pre = [cond for c in cols for cond in prefilter(c)]
    cases = [f"CASE WHEN {cond} THEN {{'code': '{code}', 'notice': {notice}}} END" for cond, code, notice in all_checks]
    return (
        f"-- RowParser / DefaultFieldValidator notices of the values of {table}.txt, in rows of the header's length\n"
        f"-- (fieldValue: raw for the character checks, trimmed after). One scan keeps the rows that can have a notice,\n"
        f"-- with cheap tests (the character checks: two regexps per row that is not plain); one projection then makes\n"
        f"-- their notices, each check spelled once (planning a large statement is slow, even for a small file).\n"
        f"CREATE OR REPLACE MACRO gtfs_vc_cell_notices_{table}() AS TABLE\n"
        f"WITH w AS MATERIALIZED (\n  SELECT * FROM gtfs_vc_wide_{table}\n  WHERE row_length IS NULL AND (\n    "
        + "\n    OR ".join(f"({cond})" for cond in pre)
        + f"\n    OR (NOT plain AND ({char_prefilter(cols)})))\n),\n"
        "n AS (\n  SELECT csv_row_number, unnest([\n    " + ",\n    ".join(cases) + "]) AS x\n  FROM w\n)\n"
        "SELECT n.csv_row_number, n.x.code, gtfs_validation_notice(n.x.notice) AS notice, r.severity = 'ERROR' AS err\n"
        "FROM n JOIN gtfs_validation_rules() r ON r.code = n.x.code;"
    )


def entities(table, cols):
    want = entity_columns(table)
    assert [n for n, _ in want] == [c["name"] for c in cols], table
    out = ["w.csv_row_number"]
    for (name, sql_type), c in zip(want, cols):
        expected = "VARCHAR" if c["kind"] in STRING_KINDS else SQL_TYPE[c["kind"]]
        assert sql_type == expected, (table, name, sql_type)
        # value(c): gtfs_vc_trim changes a value only in a row with a leading_or_trailing_whitespaces notice
        trimmed = f"CASE WHEN n.ws THEN gtfs_vc_trim(r_{name}) ELSE r_{name} END"
        out.append(f"({trimmed})::{sql_type} AS {name}" if c["kind"] in STRING_KINDS else f"p_{name} AS {name}")
    return (
        f"-- Entities of {table}.txt: rows of the header's length without an ERROR notice of their own (CsvFileLoader).\n"
        f"-- A value needs trimming only in a row with a leading_or_trailing_whitespaces notice (its test is\n"
        f"-- gtfs_vc_trim(raw) <> raw in a row that is not plain), so only those rows are trimmed.\n"
        f"CREATE OR REPLACE MACRO gtfs_vc_entities_{table}() AS TABLE\n"
        "SELECT " + ",\n  ".join(out) + f"\nFROM gtfs_vc_wide_{table} w\n"
        "LEFT JOIN (SELECT csv_row_number, bool_or(err) AS err, bool_or(code = 'leading_or_trailing_whitespaces') AS ws\n"
        "           FROM gtfs_vc_notices GROUP BY csv_row_number) n ON n.csv_row_number = w.csv_row_number\n"
        "WHERE w.row_length IS NULL AND n.err IS NOT TRUE;"
    )


def blocks():
    tables = schema()
    schema_block = [wide_table(t, cols) for t, cols in tables.items()]
    core_block = [wide_parsers(), wide_rows()] + [
        part for t, cols in tables.items() for part in (wide_build(t, cols), cell_notices(t, cols), entities(t, cols))
    ]
    return {SCHEMA: "\n".join(schema_block), CORE: "\n".join(core_block)}


def replace_block(text, block):
    start, end = text.index(BEGIN), text.index(END)
    return text[: start + len(BEGIN)] + "\n" + block + "\n" + text[end:]


def main(argv):
    check = argv[1:] == ["--check"]
    stale = []
    for path, block in blocks().items():
        text = path.read_text()
        new = replace_block(text, block)
        if new != text:
            stale.append(path.name)
            if not check:
                path.write_text(new)
    if check and stale:
        print(f"out of date: {', '.join(stale)} (run python3 test/validation/gen_loader.py)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
