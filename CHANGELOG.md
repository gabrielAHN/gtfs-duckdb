# Changelog

## 1.2.0

Adds fixes for a validated feed: `gtfs_validation_fixes()` returns the edits that clear the notices the feed's own data can answer. `LOAD` registers 339 functions (312 in 1.1.0).

- `gtfs_validation_fixes()` returns one row per edit after `PRAGMA gtfs_validate`: the notice it is for, the file and row, `update` or `delete`, the column, the value now and the new one. 44 of the 111 codes can have one: values written another way (`2026-01-05`, `#0A5`, `7:05 PM`), ids that differ in case or leading zeros, names in capitals, values GTFS does not allow, times after midnight, equal distances along a shape, and rows nothing needs. A notice gets a fix only when the data leaves one answer; for names in capitals it is the likeliest spelling. It changes no file: apply the edits and validate again. See [docs/validation.md](docs/validation.md#fixes).
- `gtfs_validation_fixable_codes()` lists those codes, what their edits do and the order they apply in.
- `test/test_validation.py` applies the fixes to every fixture and validates the result. Eight new fixtures (`fixes-*`) have an example of every code, next to rows that look like it but have no fix; two more (`fixes-no-answer*`) have only such rows. In these ten nothing else may come up, on DuckDB v2.0.0 and v1.4.3. In the older ones, on one DuckDB, the fixed notices must stay away, but a hidden notice may come up.

## 1.1.0

Adds GTFS validation: `PRAGMA gtfs_validate` checks the files `gtfs_import` reads with the MobilityData GTFS validator's rules (9.0.1). `LOAD` registers 312 functions (96 in 1.0.2).

- `PRAGMA gtfs_validate(directory[, date])` checks the files `gtfs_import` reads (stops, pathways, routes, trips, stop_times, shapes, calendar and calendar_dates) with the rules of the [MobilityData GTFS validator](https://github.com/MobilityData/gtfs-validator), ported to SQL. It reports the notices the official validator (9.0.1) reports for those files, with the same codes, severities and fields, returns one row per code and keeps every notice in the `gtfs_validation_notices` table. It does not import the feed or change the dataset. See [docs/validation.md](docs/validation.md).
- `gtfs_validation_rules()` lists the 111 rules. The other validation macros are internal.
- `gtfs_validate_sql(directory[, date])` returns the statements `PRAGMA gtfs_validate` runs, one row each (`step`, `section`, `file`, `sql`), so that a client can run each as its own query. DuckDB v2.0 runs a PRAGMA's statements as one transaction and frees nothing before it ends, so large feeds such as Paris IDFM run out of memory or temp space as a PRAGMA; run one by one, they finish. See [docs/validation.md](docs/validation.md#running-the-statements-one-by-one).
- Notices follow the official validator 9.0.1: `invalid_line_ending` reports the `lineEnding` it found (`CR` or `CRCRLF`), `trip_distance_exceeds_shape_distance` and `trip_distance_exceeds_shape_distance_below_threshold` report the trip's `csvRowNumber` in `trips.txt`, and the message of `csv_parsing_failed` lists the parser's unescaped-quote setting as `RAISE_ERROR`. Two of 9.0's changes are not ported: a quote inside a quoted value that is not doubled is still read as before 9.0.0 rather than failing parsing, and URLs are still checked as commons-validator 1.6 does, not 1.11.0. See the known differences in [docs/validation.md](docs/validation.md#known-differences).
- `test/test_validation.py` compares the notices for 78 small feeds (the fixtures under `test/validation/feeds`, `base` included) with the official validator's (9.0.1) on DuckDB v2.0.0 and v1.4.3, without building the extension, and CI runs it against the built extension. `test/validation/harness.py diff` compares a feed directory or a zip's root files; the New York City Subway feed matches.
- A value longer than 4096 characters fails CSV parsing as in the official validator: characters are counted in UTF-16 units (an emoji counts two), and the trailing spaces of an unquoted value or of text after a closing quote (`"abc"def `) count, so `csv_parsing_failed` is no longer missed for such values. Its `charIndex`, `lineIndex`, `parsedContent` and message follow the official validator's parser step by step for text after a closing quote (apart from the rare cases listed under known differences in `docs/validation.md`), and the row before the failing one is no longer validated, as the official validator reads one row ahead.
- Integers, enums, dates and colours accept the non-ASCII digits Java's `Integer.parseInt` reads (Arabic-Indic, Devanagari, full-width and every other Unicode decimal digit; full-width A–F in colours), so `٣` is route type 3 rather than an `invalid_integer`.
- Floats accept Java's hexadecimal form (`0x1.4p5` is 40.0) with the value Java computes, rather than an `invalid_float`.
- `gtfs_validate_sql` and `PRAGMA gtfs_validate` refuse a date that names no day (`2026-02-30`) up front with the documented error, rather than returning statements that fail when run.
- `community/docs/function_descriptions.csv` gives every function `LOAD` registers a description, a comment and an example, for the description, comment and examples columns of the DuckDB community extensions page. `test/test_function_descriptions.py` fails when a registered function has no row, and runs every example against the built extension.
- The statements of `gtfs_validate_sql` run in WebKit, Safari's engine. On an https page, DuckDB-WASM there ran out of stack ("Maximum call stack size exceeded") on the 128 `||` that built the parser settings `csv_parsing_failed` quotes, so validation stopped at `stops.txt`. That text and the whitespace set of `gtfs_vc_ws()` (32 `||`) are now one `concat(...)` call each, with the same strings, and `test/test_sql_chains.py` allows at most 16 `||` in a row.

## 1.0.2

Moves native builds to DuckDB v2.0.0, the version DuckDB community extensions build against. No function changes: `LOAD` still registers 96 functions.

- Native builds now target DuckDB v2.0.0, the version the DuckDB community extensions build against. Browser builds stay on DuckDB-WASM v1.4.3, which GTFS Viz uses.
- The extension compiles against both: it uses `Parser::GetBuiltinParser()` and `CreateInfo::SetSchema()` when DuckDB provides them, and quotes `gtfs_import` paths without the deprecated `KeywordHelper::WriteQuoted`.
- CI builds `osx_amd64` explicitly, since extension-ci-tools v2.0 makes it opt-in.
- Tests set `extension_directories` instead of `extension_directory`. DuckDB 2.0 deprecates the old setting and its CLI prints the warning on stdout, which broke `-json` output parsing.

## 1.0.1

Adds sonification macros that turn a feed's schedule into notes. `LOAD` now registers 96 functions.

- `gtfs_sonify_stops`: a note and a pan for every stop served that day, from its place in the network.
- `gtfs_sonify_events`: a note for every departure, taken from its stop, with density, velocity, accent and the route colour's hue. A `p_route_ids` filter returns those routes' rows of the unfiltered result.
- Both take a `p_date` and keep the services that run that day, from `calendar` and `calendar_dates`.
- Helpers: `gtfs_note_midi`, `gtfs_midi_to_hz` and `gtfs_hex_to_hue`.

## 1.0.0

First release of GTFS DuckDB, the `gtfs` DuckDB extension.

- GTFS functions registered at `LOAD` (89 functions), with explicit `gtfs_prepare`, `gtfs_init` and `gtfs_refresh` lifecycle pragmas.
- `PRAGMA gtfs_import(directory)` imports a whole GTFS folder in one call; GTFS Viz uses it for both the web app and the CLI.
- Raw-file normalization, geometry, pathway shortest paths, trip editing and route-shape lane geometry used by GTFS Viz.
- Native builds against DuckDB v1.5.4 (Linux, macOS, Windows) and browser builds against DuckDB-WASM v1.4.3 (EH, MVP).
- GitHub Actions builds, tests and stages an unsigned development repository; signed distribution is through DuckDB community extensions.
