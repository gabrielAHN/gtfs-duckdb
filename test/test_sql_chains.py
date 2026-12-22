"""Keep long || chains out of the extension's SQL (stdlib only).

DuckDB parses `a || b || c` as nested calls, one level per operator, and walks that nesting recursively. In WebKit
(Safari's engine) DuckDB-WASM ran out of stack on the 128 operators gtfs_vc_parser_settings once chained
("Maximum call stack size exceeded" from gtfs_vc_failure()), so the statements of gtfs_validate_sql failed there while
Chrome and native DuckDB ran them. A long constant string is one concat(...) call instead.

Run: python3 -m unittest discover -s test -p 'test_sql_chains.py' -v     (from the repository root)
"""

import re
import unittest
from pathlib import Path

SQL = Path(__file__).resolve().parent.parent / "sql"
# The longest chain left is in gtfs_vc_failure's csv_parsing_failed message.
LIMIT = 16
TOKEN = re.compile(r"\|\||[(),;]|\b(?:CASE|END|WHEN|THEN|ELSE|AND|OR)\b", re.IGNORECASE)


def strip(sql):
    """sql with comments and string literals blanked out, so a || or ; inside either is not counted.

    One pass, left to right: an apostrophe in a comment does not start a literal, and -- in a literal is no comment.
    """

    def blank(m):
        text = m.group(0)
        return " " * len(text) if text.startswith("--") else "'" + "x" * (len(text) - 2) + "'"

    return re.sub(r"--[^\n]*|'(?:[^']|'')*'", blank, sql)


def chains(sql):
    """Per statement with a ||: (longest run of || between the same parentheses or CASE ... END, first line)."""
    found = []
    start, depth, runs, longest = 0, 0, {0: 0}, 0
    for m in TOKEN.finditer(strip(sql)):
        token = m.group(0).upper()
        if token in ("(", "CASE"):
            depth += 1
            runs[depth] = 0
        elif token in (")", "END"):
            runs.pop(depth, None)
            depth -= 1
        elif token == "||":
            runs[depth] = runs.get(depth, 0) + 1
            longest = max(longest, runs[depth])
        elif token == ";":
            if longest:
                lines = [line.strip() for line in sql[start : m.end()].splitlines()]
                found.append((longest, next(line for line in lines if line and not line.startswith("--"))))
            start, depth, runs, longest = m.end(), 0, {0: 0}, 0
        else:
            runs[depth] = 0
    return found


class SqlChainTest(unittest.TestCase):
    def test_no_long_concatenation_chains(self):
        long_chains = [
            f"{path.name}: {length} || in {first}"
            for path in sorted(SQL.glob("*.sql"))
            for length, first in chains(path.read_text(encoding="utf-8"))
            if length > LIMIT
        ]
        self.assertEqual(long_chains, [], f"chains longer than {LIMIT}: build long strings with concat(...)")

    def test_chains_counts_only_operators(self):
        sql = (
            "-- the oracle's a || b; c\n"
            "CREATE MACRO m() AS ('a' || chr(9) || '||' || CASE WHEN x THEN 'b' || 'c' END || concat(d || e, f));\n"
            "CREATE MACRO n() AS (concat('a', chr(9), 'b'));\n"
        )
        self.assertEqual(
            chains(sql),
            [
                (
                    4,
                    "CREATE MACRO m() AS ('a' || chr(9) || '||' || CASE WHEN x THEN 'b' || 'c' "
                    "END || concat(d || e, f));",
                )
            ],
        )


if __name__ == "__main__":
    unittest.main()
