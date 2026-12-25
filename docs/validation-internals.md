# Validation internals

`PRAGMA gtfs_validate` ports the [MobilityData GTFS validator](https://github.com/MobilityData/gtfs-validator)
(pinned at release `v9.0.1`, commit `6bc66da`, and its CLI jar) to DuckDB SQL. The rules were ported from commit
`f9f4b9e` (the `8.0.2-SNAPSHOT` jar); up to `v9.0.1`, the changes within scope are the notice fields `lineEnding` and
`csvRowNumber`, ported, and the CSV quote and URL checks listed under known differences in
[validation.md](validation.md#known-differences). This file is the contract for
everyone changing `sql/validate_*.sql`: the pipeline, the tables, the notice format and how parity is tested.
User-facing usage is in [validation.md](validation.md).

## Scope

Only the 8 files `PRAGMA gtfs_import` reads are validated: `stops.txt`, `pathways.txt`, `routes.txt`, `trips.txt`,
`stop_times.txt`, `shapes.txt`, `calendar.txt`, `calendar_dates.txt`. The registry
`SELECT * FROM gtfs_validation_rules()` lists the 111 notice codes that can come from rules over these files (one row
per code: severity, owner groups, notice fields and their JSON types, summary).

Not ported, because they read other files: everything about `agency.txt`, `feed_info.txt`, `frequencies.txt`,
`transfers.txt`, `levels.txt`, `translations.txt`, `attributions.txt`, fares, GTFS-Flex (`locations.geojson`,
`location_groups.txt`, `booking_rules.txt`) and `licenses.txt`; foreign keys into those files; and
`RouteAgencyIdValidator` (`routes.agency_id` required or recommended depending on the agency count). The port behaves
as if those files were valid and `frequencies.txt` were absent. `DateTripsValidator`
(`trip_coverage_not_active_for_next7_days`) is not ported either: it counts trips with `frequencies.txt` and judges
the whole feed's service coverage.

## Sections and ownership

| File | Kind | Owner | Content |
|---|---|---|---|
| `sql/validate_schema.sql` | statements | manager (generated block) + core (below `CORE-TABLES`) | creates every table any validation macro reads |
| `sql/validate_registry.sql` | macros | manager (generated) | `gtfs_validation_rules()`, `gtfs_validation_enum_name()` |
| `sql/validate_common.sql` | macros | manager | shared helpers listed below |
| `sql/validate_core.sql` | macros | core | loader helpers: CSV, header, row and field checks; `gtfs_validation_summary()` |
| `sql/validate_begin.sql` | statements | core | records the validation date and directory |
| `sql/validate_load.sql` | statements | core | loads one existing file into `gtfs_v_<table>` and records its notices |
| `sql/validate_missing.sql` | statements | core | records one missing file |
| `sql/validate_finish.sql` | statements | core | runs every rule macro of every group, one statement each, into `gtfs_validation_notices`; its last statement is the PRAGMA's result |
| `sql/validate_rules_stops.sql` | macros | stops | `gtfs_validate_rules_stops()` |
| `sql/validate_rules_stop_times.sql` | macros | stoptimes | `gtfs_validate_rules_stop_times()` |
| `sql/validate_rules_routes_calendar.sql` | macros | routescal | `gtfs_validate_rules_routes_calendar()` |
| `sql/validate_rules_shapes.sql` | macros | shapes | `gtfs_validate_rules_shapes()` |
| `sql/validate_rules_generated.sql` | macros | generated | `gtfs_validate_rules_generated()`: the validators Java generates from schema annotations (primary and foreign keys, start/end ranges, lat/lon points, mixed case) |
| `sql/validate_fixes.sql` | macros | fixes | `gtfs_validation_fixes()`, `gtfs_validation_fixable_codes()` and their `gtfs_vf_*` helpers; `gtfs_validate` does not run them |

A *macro* section holds only `CREATE OR REPLACE MACRO` statements; the extension registers them as functions at
`LOAD`. A *statement* section holds no macros; `PRAGMA gtfs_validate` executes it.

`PRAGMA gtfs_validate(directory[, date])` executes, in order:

1. `validate_schema.sql`;
2. `validate_begin.sql` with `{{DATE}}` (a DATE expression: `DATE '2026-11-24'`, or `current_date` when the date is
   omitted or NULL) and `{{DIRECTORY}}` (a quoted string literal);
3. for each file in the order stops, pathways, routes, trips, stop_times, shapes, calendar, calendar_dates:
   `validate_load.sql` if `<directory>/<file>` exists, else `validate_missing.sql`, with `{{TABLE}}` (bare name, e.g.
   `stop_times`), `{{FILE}}` (`'stop_times.txt'`), `{{PATH}}` (quoted path) and `{{REQUIRED}}` (`true` for routes,
   trips and stop_times: `GtfsTableDescriptor.isRequired()`);
4. `validate_finish.sql`.

Placeholders are replaced as plain text before parsing, so a placeholder must never appear in a comment: a newline in
a directory name would end the comment and run the rest of the name as SQL (`test_validation.py` checks every section).
`{{DIRECTORY}}` and `{{PATH}}` are replaced last, so the text of a path is never scanned for placeholders. The PRAGMA
raises an error when the directory is NULL, when its path has `*`, `?` or `[` (`read_blob` would read it as a glob
pattern: `feed[1]/stops.txt` matches `feed1/stops.txt`, and DuckDB has no escape for these characters), when it has
a backslash outside Windows (DuckDB's glob reads it as an escape, so `glob` finds no file and every file would be
reported missing), or when it finds no file and the directory does not exist.

`test/validation/harness.py` emulates exactly this with a
stock DuckDB CLI (it creates the macros with `CREATE OR REPLACE MACRO`), so the SQL can be developed and tested without
building the extension. A DuckDB session binds a macro's tables when the macro is created, which is why every table a
macro reads must be created by `validate_schema.sql` (the harness runs it before creating the macros).

DuckDB v2.0 runs all the statements a PRAGMA expands into in one transaction, and refuses a `COMMIT` among them ("A
statement that expands into several cannot contain a transaction statement"); v1.4 commits each statement. The harness
emulates both: on v2.0 it wraps the statements, and the queries a test runs after them, in `BEGIN TRANSACTION` ...
`COMMIT`. Inside that transaction:

- The optimizer has no statistics for the tables the PRAGMA wrote, so a rule's join order can differ from the one an
  `EXPLAIN` after the PRAGMA shows. The plan tests (`harness.plan`, `harness.operator_rows`) run inside it.
- Nothing written is freed before the end: a `DELETE`, `DROP`, `TRUNCATE` or `CREATE OR REPLACE` keeps the old rows'
  memory until the commit, so the PRAGMA's peak memory is everything the loader wrote.

`gtfs_validate_sql(directory[, date])` returns the same statements, one row each (`step`, `section`, `file`, `sql`), so
that clients can run each in its own transaction ([validation.md](validation.md#running-the-statements-one-by-one)).
Both come from one builder in `src/gtfs_extension.cpp`, `ValidateSections`, which checks the arguments and returns the
sections with their placeholders replaced: the PRAGMA joins the sections with line breaks, unchanged, and the table
function splits each section with DuckDB's parser, keeping each statement from its first token to its semicolon (found
by DuckDB's tokenizer, since a path in a quoted literal can hold `;`, `--` or a line break). So a statement must never
rely on one before it in the same transaction, and a section must end with a complete statement.
`test/test_validate_sql.py` checks that running the rows one by one leaves the PRAGMA's notices and summary.

## Tables

All are TEMP tables, recreated empty by `validate_schema.sql` on every run.

- `gtfs_validation_state(validation_date DATE, directory VARCHAR, started_at TIMESTAMP)`: one row.
- `gtfs_validation_files(filename, status, required, parsed, row_count)`: one row per validated file.
  `status` is the Java `TableStatus`: `PARSABLE_HEADERS_AND_ROWS`, `MISSING_FILE`, `EMPTY_FILE`, `INVALID_HEADERS` or
  `UNPARSABLE_ROWS`. `parsed` is `GtfsEntityContainer.isParsedSuccessfully()`: true for `PARSABLE_HEADERS_AND_ROWS`, and
  for `MISSING_FILE` when the file is not required.
- `gtfs_validation_columns(filename, column_name, column_index)`: the header of each loaded file, as `CsvHeader` holds it.
- `gtfs_validation_generic_notices(code, notice)`: notices from the core group.
- `gtfs_validation_notices(code, severity, filename, csv_row_number, notice)`: the result, filled by `validate_finish.sql`.
- `gtfs_vc_*`: the loader's working tables (the lines, records, header, wide rows and notices of the file being
  loaded, see below). `gtfs_vc_records` is usually left empty (step 2 below). `validate_load.sql` replaces the large
  ones with empty tables right after their last reader, which frees them where each statement commits (DuckDB v1.4);
  in one transaction (v2.0) only writing less helps. `validate_finish.sql` empties the rest.
- `gtfs_v_<table>` for the 8 files: the entities. Columns: `csv_row_number BIGINT` and every field of the Java schema
  (`test/validation/typed_schema.json`, generated from `Gtfs*Schema.java`).

### Loading a file

`validate_load.sql` ports `CsvFileLoader.load`. Every step after the first works on one row per line or per record,
so DuckDB spreads it over all threads; a step over the whole text in one row would run on one thread.

1. `gtfs_vc_lines`: the file decoded as Java decodes it (U+FFFD for malformed UTF-8, BOMs stripped) and split on LF.
2. Records: `gtfs_vc_line_records()` gives one record per line. A line without a quote splits on commas. A line whose
   quoted values hold no quote and whose other values need no trimming is split at its quotes, as
   `gtfs_vc_wide_rows()` splits it (step 4): every quoted value of such a line ends on it, so it is never open. Only
   the other quoted lines go through the same tokenizer as the whole-text parser. A line where a quoted value runs
   past its end is marked `open`, and then the whole file is parsed by `gtfs_vc_parse_records()` instead (one token
   stream over the text, single-threaded; rare in real feeds). A record is `plain` when its line has only characters
   from `!` to `~`: none of its values needs trimming or can have a character notice, so those checks skip it (step 4
   counts more lines as plain).
   The records are stored in `gtfs_vc_records` only when a parser needs them: a line is open (the whole-text parser),
   or a line is long enough to hold a value over 4096 chars or more than 512 values (`gtfs_vc_failure`).
   `gtfs_vc_text.records` says which. Otherwise `gtfs_vc_all_records()` parses the lines again each time a step reads
   them, which costs less than writing them: the records took 1.5 GiB for Paris's `stop_times.txt`, more than the
   lines.
   univocity's 4096 is a count of UTF-16 units (`String.length()`; a code point above U+FFFF counts two) of what it
   appends for a value: a quoted value's content, an unquoted value without its leading whitespace but with its
   trailing whitespace (dropped only after the limit is checked). A quoted value with text after its closing quote
   (`"abc"def `) is appended with both quotes and that text, its trailing whitespace included
   (`gtfs_vc_quoted_tail`). `max_len` counts the same way (`gtfs_vc_token_counted`, `gtfs_vc_utf16_length`), and only
   for a line over 4096 bytes: a code point never takes fewer UTF-8 bytes than UTF-16 units, so a shorter line cannot
   reach the limit. For that last shape univocity appends in steps (the content, then the closing quote, the
   whitespace and the first char after it, then the opening quote in front, then the rest), and the step that does
   not fit sets `charIndex`, `parsedContent` and, for the two array copies, the message (`gtfs_vc_failure`). The data
   row before a failing one is not validated either: `CsvFile`'s iterator parses one row ahead
   (`gtfs_vc_state.fail_rec`).
3. The header record (found once and kept in `gtfs_vc_text`, parsing only the first line that is neither empty nor a
   comment), its notices and `gtfs_vc_pos` (each schema column's position in the header).
4. `gtfs_vc_wide_<table>` from `gtfs_vc_wide_build_<table>()`: one row per data row, with `row_length` (NULL when the
   row has the header's length, 0 for an empty row), the raw value `r_<column>` of every schema column (NULL when the
   header lacks it) and, for typed columns, the value Java parses, `p_<column>`. A typed column keeps its raw value only
   where a notice reads it: the row is not plain, or the value does not parse. That NULL saves the text of most times,
   numbers and dates.
   The rows come from `gtfs_vc_wide_rows()`, which splits each line once, as cheaply as the line allows: a line
   whose values need no trimming is only split on commas; a line whose quoted values hold no quote, and whose
   unquoted values need no trimming, is split at its quotes; only the other quoted lines go through the tokenizer.
   An empty value stays `''` there and becomes NULL with one `nullif` per column. It also counts more lines as plain:
   a line of characters from space to `~` whose values neither start nor end with a space can have no character
   notice either (all of the Chicago CTA feed's 5.8 million `stop_times` lines; half of them before). `trimmed` says
   every value is already trimmed, so typed values are parsed without trimming them again, with
   `gtfs_vc_wide_time` (an `INTERVAL` cast: the same seconds as `gtfs_vc_time` for each of the 3,996,000 texts its
   pattern matches, on v2.0.0 and v1.4.3), `gtfs_vc_wide_double` (a plain decimal number is cast after one regex,
   not two) and `gtfs_vc_wide_int` for integers and enums (one digit through `ascii()`, two to nine digits through a
   `GLOB` and a cast, anything else through `gtfs_vc_int`).
   As in Java, `gtfs_vc_int` (`Integer.parseInt`, also for enums and the parts of a date) and `gtfs_vc_color` read
   any Unicode decimal digit (`Character.digit`) and colours also full-width A to F: a value with a byte above 0x7F
   is translated through the digit table that `test/validation/digits/GenDigits.java` generates from the oracle's
   Java 17 (`java test/validation/digits/GenDigits.java sql/validate_core.sql` from the repository root); an ASCII
   value never reaches it. `gtfs_vc_double` and `gtfs_vc_wide_double` read `Double.parseDouble`'s hexadecimal form
   (`0x1.4p5`) after the decimal patterns fail, with `FloatingDecimal.parseHexString`'s rounding (to nearest even,
   subnormals, overflow to Infinity, an exponent beyond int range; `test_hex_floats_round_as_java`).
   The lines and records have no reader after this step and are replaced with empty tables.
5. Row-length notices (from `row_length`), then `gtfs_vc_cell_notices_<table>()`: the RowParser and
   DefaultFieldValidator checks on rows of the header's length. Its scan keeps every row that can have a notice, and
   some that cannot, with cheap tests: for a row that is not plain, one regexp over its ids joined by `,`, one over its
   texts joined by U+FFFF, and a test of the first and last character of each typed value (a parsed value holds no
   U+FFFD, LF or CR). Only the rows kept get the exact checks, all in one `unnest([CASE ... END, ...])` that writes
   each check once; a `UNION ALL` of one branch per check (16 to 80 per table) cost about 60 ms of planning per file,
   even for a 14-row `routes.txt`. Then the entities, `gtfs_vc_entities_<table>()`. It trims values only in rows that
   have a `leading_or_trailing_whitespaces` notice, since `gtfs_vc_trim` changes no other value.

The three per-table macros and the `gtfs_vc_wide_<table>` tables are generated from `gtfs_vc_schema()` by
`python3 test/validation/gen_loader.py` (between the `LOADER-GENERATED` lines); after changing the schema, rerun it.
`test_validation.py` fails when the blocks are out of date, and checks that forcing the whole-text parser on every
fixture changes no notice, file status or entity.

DuckDB details the loader depends on:

- `coalesce(TRY(decode(x)), fallback(x))` evaluates the slow fallback for valid text on DuckDB v2.0; a `CASE` does
  not. Write `TRY(decode(x))` in both the condition and the branch: DuckDB computes a repeated subexpression once,
  before the `CASE`, so a bare `decode(x)` in the branch throws on invalid UTF-8.
- An `UPDATE ... SET c = (uncorrelated subquery) WHERE false` still computes the subquery; put the condition inside it.
- In a projection, DuckDB computes both sides of an `OR` for every row (in a `WHERE` it stops at the first true one).
  Put a cheap test in an earlier `WHEN`: `gtfs_vc_line_records()` tests `ascii(line) > 32` before its whitespace
  regex, which `OR` ran on every line.
- On DuckDB v1.4 a `DELETE` keeps the table's memory; `CREATE OR REPLACE TEMP TABLE t (columns)` frees it, and macros
  that read `t` still work afterwards.
- Never refill a table that was replaced `AS SELECT` in the same transaction: on DuckDB v2.0.0, an `INSERT ... SELECT`
  from a table into it loses all its rows when they are more than a row group (122,880 rows; 100,000 load, 130,000 do
  not) and `preserve_insertion_order` is on, its default; the loss survives the commit. Inserting from `range()`,
  replacing the table by naming its columns, or `preserve_insertion_order = false` avoids it; v1.4.3 is not affected.
  `validate_load.sql` therefore replaces
  `gtfs_vc_lines` and `gtfs_vc_records`, which the next file refills, by naming their columns; it replaces
  `gtfs_vc_wide_<table>` `AS SELECT` only after its last use in the PRAGMA. `test_validation.py` loads two files over
  a row group each with the default settings.

### Entity rows

`gtfs_v_<table>` holds exactly the rows the Java loader turns into entities: rows with the header's length and no
ERROR notice of their own. A row with an ERROR (invalid integer, missing required field, ...) is not an entity; its
notices are still reported. Values are what the Java entity stores:

| Kind (`kind` in typed_schema.json) | SQL type | Value |
|---|---|---|
| text, id, url, timezone | VARCHAR | the parsed text |
| integer, enum | INTEGER | the number as written; an enum value outside the enum stays (Java `UNRECOGNIZED`) |
| float, latitude, longitude | DOUBLE | |
| date | DATE | |
| time | INTEGER | seconds since midnight; may exceed 86400 |
| color | INTEGER | `0xRRGGBB` |

An empty field is NULL. Java `entity.hasX()` is `x IS NOT NULL`. Java `entity.x()` is `coalesce(x, <default>)`, where
the default is the field's `default` in typed_schema.json (`@DefaultValue`), else 0 for numbers and enums, `''` for
text, ids and URLs, `DATE '1970-01-01'` for dates, `0` for times and colors and `'UTC'` for timezones.
`gtfs_validation_enum_name(java_type, value)` gives the Java constant name of an enum value, `'UNRECOGNIZED'` outside the
enum.

### When a Java validator runs (gating)

Reproduce the Java conditions exactly; parity depends on them.

- A `SingleEntityValidator` runs on every entity as the file loads, so it runs on every `gtfs_v_<table>` row whatever
  the file's final status (it injects no tables, only context such as the country code or the date). It is skipped
  when its `shouldCallValidate(header)` is false.
- A `FileValidator` (single- or multi-file) runs only when every table its constructor injects is parsed:
  `gtfs_validation_parsed(['stops.txt', 'stop_times.txt'])`. Injecting `GtfsFeedContainer` means every file. Files
  outside the 8 count as parsed. It is also skipped when `shouldCallValidate()` is false.
- Column presence (`ColumnInspector.hasColumn`, `table.hasColumn(...)`): `gtfs_validation_has_column('trips.txt', 'shape_id')`.
- A file that is missing (optional), empty, has invalid headers or failed CSV parsing at the header has no entities.
- A file with `UNPARSABLE_ROWS` still has its good rows in `gtfs_v_<table>` (single-entity validators ran on them), but
  Java hands every file validator an empty container for it. Nothing is lost: every file validator that reads it is
  skipped by the rule above.
- `duplicate_key` comes from building the table container (`ColumnarEntityList`), so only files with status
  `PARSABLE_HEADERS_AND_ROWS` can have it.
- Notices from a `SingleEntityValidator`, including ERRORs, never change a file's status. Only a row's own parse
  notices (`RowParser`, `DefaultFieldValidator`) decide whether the row becomes an entity.

## Notices

Each rule group's entry macro returns `(code VARCHAR, notice JSON)`, one row per notice. `notice` is the object Gson
writes for the Java notice:

- keys: exactly the notice's fields, `notice_fields` in the registry (the jar's notice schema). Gson leaves out null
  fields: build every notice with `gtfs_validation_notice(json_object(...))`, which drops null values.
- types (`notice_field_types`): `integer` from an INTEGER/BIGINT; `number` from a DOUBLE, even when integral (Java writes
  `5.0`); `string`; `boolean`; `enum` as the Java constant name (`gtfs_validation_enum_name`); a lat/lng pair
  (`S2LatLng`) as `[lat, lng]` of DOUBLEs.
- `GtfsTime` fields: `gtfs_validation_time_text(seconds)` (`'25:01:01'`); `GtfsDate`: `gtfs_validation_date_text(d)`
  (`'20260105'`); `GtfsColor`: `gtfs_validation_color_text(rgb)` (`'#00FF00'`).
- row numbers come from `csv_row_number`.
- distances: `gtfs_validation_distance_m(lat1, lon1, lat2, lon2)` is `S2Earth.getDistanceMeters` (sphere of radius
  6,371,010 m). Divide by 1000 for kilometers as the Java code does.

The severity is not part of the notice: `validate_finish.sql` takes it from the registry.

## Shared helpers (`validate_common.sql`, `validate_registry.sql`)

`gtfs_validation_notice(fields)`, `gtfs_validation_distance_m(lat1, lon1, lat2, lon2)`,
`gtfs_validation_time_text(seconds)`, `gtfs_validation_date_text(d)`, `gtfs_validation_color_text(rgb)`,
`gtfs_validation_parsed(files)`, `gtfs_validation_has_column(file, column)`, `gtfs_validation_date()`,
`gtfs_validation_enum_name(java_type, value)`, `gtfs_validation_rules()`.

## Writing a rule group

- Entry point: `gtfs_validate_rules_<group>()`, a table macro returning `(code, notice)`: the `UNION ALL` of the
  group's rule macros. Name helper macros `gtfs_vr_<group>_<name>`. Add no new tables: derive everything from the
  `gtfs_v_*` tables, `gtfs_validation_files`, `gtfs_validation_columns` and `gtfs_validation_state`.
- List a new rule macro in the entry point and, in the same order, under the group's comment in
  `validate_finish.sql`, which runs each rule macro in its own statement: run as one `UNION ALL`, DuckDB v1.4 kept
  the state of every rule at once and ran out of memory on the New York City Subway feed at `memory_limit='2GB'`.
  `test_validation.py` checks that the two lists match. Write each statement on one line,
  `INSERT INTO gtfs_vc_rule_notices SELECT code, notice FROM <rule macro>();`, and keep the group comments and
  statements together, with no other line between them, not even a blank one: the check reads the list up to its first
  other line and reports any later line naming a rule macro or a group, so a statement commented out or moved is never
  counted as run.
- Name macro parameters so they never equal a column of a table the body reads (`p_trip_id`, not `trip_id`): DuckDB
  reports a conflicting column name or silently binds the column.
- Port the Java classes your group owns, rule for rule, including thresholds, comparison operators, ordering, which
  row a notice reports and the gating above. Read the Java source; do not reconstruct a rule from its documentation.
- Must run on DuckDB 2.0.0 and 1.4.3 (the browser build still uses DuckDB-WASM 1.4), with core functions only: no
  spatial, httpfs or other extension, no `INSTALL`/`LOAD`.
- Build a long string with one `concat(...)` call, not a chain of `||`: DuckDB nests one call per `||` and walks the
  nesting recursively, and DuckDB-WASM in WebKit (Safari's engine) ran out of stack on a chain of 128 that Chrome and
  native DuckDB ran ("Maximum call stack size exceeded"). `test/test_sql_chains.py` allows at most 16 `||` in a row.
- Must scale to a large feed: the NYC subway feed (562,944 stop_times, 5 MB of shapes) must validate in well under a
  minute. Avoid unbounded self-joins: partition by trip, shape or a coordinate grid.
- Order stop times per trip only for the columns a rule reads, inside the rule: a window `PARTITION BY trip_id ORDER BY
  coalesce(stop_sequence, 0), csv_row_number`, or `arg_min`/`arg_max`/`list_sort` by
  `gtfs_vr_stoptimes_order_key(stop_sequence, csv_row_number)` with no sort at all. Never `list(... ORDER BY ...)` per
  trip (it keeps a sort state for every trip: on the MTA Brooklyn bus feed, 58,357 trips, it alone ran out of the
  browser's 3.1 GiB) and never a shared view of every stop_times column with a window over all of them. Restrict the
  expensive part to the trips that can be reported (for example, travel speed pairs far stops only for the end stops
  that some earlier departure could reach too fast, and not at all in a group of trips whose stop times bound every
  pair's speed below the limit). On a trip where every stop time has a location, an arrival and a departure, each
  consecutive pair is a stop time and the one before it, whose distance the far-stop part has already computed (same
  expression, same two points), so travel speed reads those notices from it; only the other trips walk their stop
  times.
- Do no more work than the Java validator does, and less where SQL allows. Java sorts each trip's stop times once,
  while loading, and finds duplicate keys while it builds each table's index; a SQL rule sorts again. So find the
  rows or trips that can produce a notice first, without a sort (a hash aggregate of counts or of sums of hashes per
  trip) or with a per-trip `list_sort` of one column (a HUGEINT packing the order key and the compared values), and
  run the window only on those. The other stop_times rules, duplicate keys and travel speed (once per group of trips
  with the same stop times, as Java does) work this way.
- A hash only selects candidates: DuckDB's `hash()` collides (in the Paris feed, 81 pairs of `trip_id` values such
  as `...CRL12025_94_47389424` and `...CRL12025_93_47389454` share a hash, on v2.0.0 and v1.4.3), so compare the real
  values before reporting.
- To take the first or last row of a group, use `arg_min`/`arg_max` with a key that holds the window's order (ties and
  NULLs included), not `row_number() = 1`. A struct key works; a HUGEINT or BIGINT that packs the same order costs
  less (block overlaps and trip headsigns use one). `arg_min` skips a row whose argument is NULL; when that row can be
  the answer, use `arg_min_null`.
- A trip whose rows are contiguous in the file, with the same `stop_sequence - csv_row_number` on each, is already in
  order: `count`, `min` and `max` settle it without a list or a window. Block order builds lists only for the other
  trips (4% of the Paris feed's stop times).
- Never apply `list_reduce`, or any lambda over a `list_prepend`, directly to an aggregate's `list()` output: on DuckDB
  v1.4.3 and v2.0 it ran about 10 times slower than the same reduce over lists that went through an `ORDER BY` or a
  stored table first (stop-to-shape matching's findBestMatches steps on the CTA feed: 3.5 s, against 0.35 s after an
  `ORDER BY` and 0.18 s from a table). `gtfs_vr_shapes_stop_matching` builds the lists in a CTE ordered by trip and
  reduces them in a `MATERIALIZED` one.
- For geometry within a distance, join plain-column grid cells and filter by a bounding ball. Stop-to-shape matching
  cuts each shape segment into pieces one 500 m cell of the unit sphere long and looks a stop up in the cells within
  the matching distance, instead of pairing every stop with every segment of its shape (61 million pairs on the Paris
  feed). Only a stop with no segment within that distance, and a segment over 50 cells long, meet every segment or
  stop of their shape. As in Java (`tripHash`), only the first trip of each shape and stop pattern is matched. The
  pattern lists each stop's `hash(stop_id)` instead of its `stop_id` when no two stop_ids of `stop_times.txt` share a
  hash, which the rule checks first, and the `stop_id`s otherwise (Paris, 1 thread: 1.3 s instead of 2.2 s).
- DuckDB v1.4.3 plans an ASOF join as a nested loop when it underestimates the probe side (2.9 s on the San Diego
  feed). When the joined value never decreases along the key (a shape's distance traveled along its points), a running
  maximum over the union of both sides, sorted by the key, gives the same rows.
- A windowed `sum` of DOUBLEs adds in an order that depends on its partitioning: keep the `PARTITION BY` of a sum
  whose value reaches a notice (travel speed's `distanceKm`), or the last bits change.
- Join on plain columns. An equality whose sides span three relations, such as `l2.cx = l1.cx + o.dx` over a cross
  join with `o`, is not a join key: DuckDB joins on the other conditions and filters, so a grid lookup became a
  comparison of every stop with every other one. Compute the key in a CTE first. `harness.plan()` returns the
  physical plan of a query after a validation; `PlanTest` uses it to check that the stop distance rules hash-join on
  their grid cells.

## Fixes (`validate_fixes.sql`)

`gtfs_validation_fixes()` unions one table macro per group (`gtfs_vf_cells()`, `gtfs_vf_names()`, ...), each with the
columns `code, notice, filename, csv_row_number, action, field, old_value, new_value, description`, and adds `step` and
`severity`. The macros read what the PRAGMA leaves in the session, `gtfs_validation_notices` and the typed rows, never
the files. A row with a value the validator could not read is not among the typed rows, so `gtfs_vf_cells()` works from
the notice's own text. `gtfs_vf_codes()` lists the codes in the order their edits apply.

A fix must:

1. come from the feed's data alone and be the only answer. Two ids that differ only in case are no answer for a third.
   Two values that contradict each other are none either: a swap clears the notice, but so does changing one of them.
   A rejected row is not among the typed rows. So when a fix needs something to be absent ("no trip stops at this
   station") or the only one (the name of a stop, how the feed spells a word), it checks `gtfs_validation_parsed()` of
   the file that would have it, unless the rule of its notice does. Nor does a join find a row whose id is written
   differently (`t1` for `T1`): a fix that needs all the rows of an id checks `gtfs_vf_rows_known()`, and one that needs
   the row an id refers to must not take a missing one for none. Of two rows with one key (`duplicate_key`) only a
   person knows which is right: `gtfs_vf_rows_known()` is false for their id, and a fix that takes an answer from a row
   of another id checks that id with `gtfs_vf_shared_ids()`;
2. clear its notice, alone and together with all the others, and leave no notice more of any ERROR or WARNING code in
   its fixture and on the real feeds you try it on;
3. in `new_value`, build on the earlier steps' edits of the same cell, because consumers keep only the last one. A
   missing headsign, for example, takes the mixed-case form of the stop's name;
4. give rows that depend on each other the same `notice`, so a consumer that fixes one notice gets all of them. The
   distances of shape points are the exception. Each edit is under one notice of its code, and a consumer makes all the
   edits of the code: listed under every notice that needs them, they would grow with the square of the points that
   share a distance;
5. have the same value after other fixes are made, because a consumer can make them one at a time and keep the rest. So
   read a value that another fix writes as that fix leaves it: a name in mixed case, or for a trip without a headsign
   the one its stops show.

To add a code, add it to `gtfs_vf_codes()` and to a group's macro, put a row that has a fix and one that looks like it
but has none in a `fixes-*` fixture, and list the code in [validation.md](validation.md#fixes).

## URLs with non-ASCII hosts (IDN)

`gtfs_vc_url_ok` ports commons-validator 1.6 `UrlValidator.isValid`, which converts the authority with
`java.net.IDN.toASCII` before the ASCII checks. The `gtfs_vc_idn_*` macros in `validate_core.sql` emulate it (RFC 3491
nameprep, RFC 3492 Punycode) and run only for authorities with a code point above U+007F. The nameprep data comes from
the oracle's own JDK 17 (its internal `StringPrep` and `UCharacter`, read by reflection), never from a Unicode data
file: the code points whose map plus NFKC differs from their NFC (the rest is left to DuckDB's `nfc_normalize()`), the
refused code points (unassigned in Unicode 3.2 or mapped to a prohibited one) and the bidi classes R/AL and L. It sits
between `-- BEGIN GENERATED` and `-- END GENERATED`; regenerate it, and the corpus, from the repository root with

    java --add-opens java.base/java.net=ALL-UNNAMED --add-opens java.base/jdk.internal.icu.text=ALL-UNNAMED --add-exports java.base/jdk.internal.icu.lang=ALL-UNNAMED -cp <gtfs-validator cli jar> test/validation/idn/GenIdn.java sql/validate_core.sql test/validation/idn/corpus.tsv

(Java 17; the output is the same bytes on every run). Use the `8.0.2-SNAPSHOT` jar, whose `UrlValidator` is
commons-validator 1.6's: the 9.0.1 jar bundles 1.11.0, whose answers differ for some URLs (a known difference). CI's
Format Check runs clang-format on `GenIdn.java` too (DuckDB's `scripts/format.py`, run by `make format-check`, covers
`.java` files under `test/`); formatting it does not change its output. `test/validation/idn/corpus.tsv` holds hosts with Java's `IDN.toASCII` result (or `ERROR`) and URLs with
`UrlValidator`'s answer; `test/test_idn.py` checks the SQL against it on every DuckDB binary, without Java. Keep the
lambdas shallow: DuckDB 2.0 binds a lambda body more than once, so the steps are chained through macro arguments instead
of nested lambdas.

## Testing

- Fixtures: `test/validation/feeds/<name>/`. A fixture holds only the files it changes; `harness.materialize` copies
  `feeds/base` first, removes the names listed in an optional `_remove` file, and a `_standalone` file skips the base.
  `expected.json` is the oracle's output, never hand-written: `python3 test/validation/harness.py expect <name>` (needs
  the jar and Java 17; see the harness docstring). A fixture that shows a known difference
  ([validation.md](validation.md#known-differences)) also lists it in expected.json under `known_differences`
  (`reason`, and the oracle's notices we lack and ours it lacks, as `missing` and `extra`): check the differences by
  hand, then record them with `harness.py expect <name> --known '<reason>'`; the test requires exactly those, and a
  later `expect` keeps them. Name fixtures by group: `core-`, `generated-`, `stops-`,
  `stoptimes-`, `routescal-`, `shapes-`, `fixes-`. The oracle exports at most 1000 notices per code; keep fixtures small.
- `python3 -m unittest discover -s test -p 'test_validation.py' -v` runs every fixture on DuckDB 2.0.0 and 1.4.3 and
  compares our notices with expected.json (decimals with a relative tolerance of 1e-6, coordinate pairs such as a
  shape match location with 1e-9; a zero must have the same sign, since report.json prints `-0.0`, and NaN matches
  NaN). `GTFS_VALIDATION_SCOPE=stops`
  (groups: core, generated, stops, stoptimes, routescal, shapes) limits the comparison to codes the stops group owns;
  codes shared with another group must then only produce no extra notice. CI runs the same tests against the built
  extension (`GTFS_EXTENSION`).
- The `fixes-*` fixtures also hold `fixes.json`, the edits `gtfs_validation_fixes()` returns for them, one per line.
  `python3 test/validation/harness.py fixes <name>` writes it: read the edits before you commit it. `FixTest` in
  `test_validation.py` compares the edits, makes them with `harness.apply_fixes` (which keeps every other byte of the
  files) and validates the result, with all edits and with those of each code alone.
- `python3 test/validation/harness.py diff <feed dir or zip>` compares a feed with the oracle, code by code. For a
  zip the oracle reads the zip itself and the port its root files; a zip with GTFS files in a subfolder is an error.
- `python3 test/validation/gen_loader.py --check` fails when the generated loader blocks are out of date.
- `python3 -m unittest discover -s test -p 'test_sql_chains.py' -v` fails when a statement in `sql/` chains more than
  16 `||` (see the constraints above).
- A notice whose file field names alternatives (`calendar.txt or calendar_dates.txt`) is in scope when every
  alternative is one of the 8 files.
