# Validating a feed

`PRAGMA gtfs_validate` checks a GTFS feed with the rules of the
[MobilityData GTFS validator](https://github.com/MobilityData/gtfs-validator), ported to DuckDB SQL. For the files
`gtfs_import` reads, it reports the notices the official validator reports: the same codes, severities and fields.

```sql
LOAD gtfs;
PRAGMA gtfs_validate('feed');                -- the GTFS files in the folder feed/, validated as of today
PRAGMA gtfs_validate('feed', '2026-11-24');  -- as of another date (rules about expired or future service)
```

The PRAGMA returns one row per notice code, errors first:

| severity | code | total_notices |
|---|---|---|
| ERROR | foreign_key_violation | 2 |
| WARNING | stops_too_close | 1 |
| INFO | unused_station | 3 |

`ERROR` notices make a feed invalid; `WARNING` and `INFO` notices are recommendations. No rows means no notice.

Every notice is in the `gtfs_validation_notices` table of the session. `notice` is the JSON object the official
validator writes to `report.json`, with the same field names:

```sql
SELECT code, filename, csv_row_number, notice
FROM gtfs_validation_notices
WHERE severity = 'ERROR'
ORDER BY code, filename, csv_row_number;

SELECT notice->>'stopId' AS stop_id, notice->>'tripId' AS trip_id, (notice->>'geoDistanceToShape')::DOUBLE AS meters
FROM gtfs_validation_notices
WHERE code = 'stop_too_far_from_shape';
```

The table keeps every notice. The official `report.json` keeps at most 1,000 sample notices per code, and its
`totalNotices` counts the rest.

`gtfs_validation_rules()` lists every rule: its code, severity, notice fields and a summary.

```sql
SELECT code, severity, summary FROM gtfs_validation_rules() ORDER BY code;
```

`gtfs_validate` does not import the feed and does not change the dataset or pending edits. It keeps its results in
temporary tables named `gtfs_validation_*` and `gtfs_v_*`, which the next validation replaces, and works in temporary
tables named `gtfs_vc_*`, which it empties when it finishes. Do not use these names for your own tables. Pass `''` to
read the files in the working directory. A directory that does not exist, a file path or NULL is an error, and so is
a directory whose path has `*`, `?` or `[`, or outside Windows a backslash: DuckDB reads such a path as a file
pattern, which can match another directory's files or none. Rename it, or validate it through a link.

The rules need DuckDB's `json` extension. Most DuckDB builds include it, and others load it automatically on first
use. If automatic loading is turned off, run `LOAD json;` first.

From the command line, [GTFS Tools](https://github.com/gabrielAHN/gtfs-tools) runs it on a zip, a folder or a URL:
`gtfs-tools validate feed.zip`.

## Fixes

`gtfs_validation_fixes()` returns the edits that clear notices of the last validation, worked out from the feed's own
data. It changes nothing: write the edits to the files, then validate them again.

```sql
PRAGMA gtfs_validate('feed');
SELECT code, filename, csv_row_number, action, field, old_value, new_value
FROM gtfs_validation_fixes()
ORDER BY step, filename, csv_row_number;
```

| code | filename | csv_row_number | action | field | old_value | new_value |
|---|---|---|---|---|---|---|
| invalid_date | calendar.txt | 2 | update | start_date | 2026-01-05 | 20260105 |
| mixed_case_recommended_field | stops.txt | 3 | update | stop_name | ATLANTIC AV/108 ST | Atlantic Av/108 St |
| duplicate_key | stops.txt | 9 | delete | NULL | NULL | NULL |

Each row is one edit:

- `code`, `severity` and `notice` are the notice it is for. A notice can need several edits, and one edit can clear
  several notices. Make the edits of a shape's `shape_dist_traveled` together: some of them alone can put its distances
  out of order.
- `filename` and `csv_row_number` are the record to edit: the one that ends on that line of the file. The header is
  line 1, and a line break in a quoted value makes a record longer than a line.
- `action` is `update`, which writes `new_value` in the column `field` (NULL: empty), or `delete`, which removes the
  record. When the file has no such column, add it.
- `old_value` is the value now. Numbers, dates and times are written as the validator reads them, so `1.50` is `1.5`.
- `step` is the order the edits apply in, one number for each code. When several edits write one cell, the last one is
  the result: it includes the ones before it. A deleted record needs none of its other edits.
- `description` says what the edit does.

A notice has a fix only when the data leaves one answer and the rule accepts it. `route-5` in `trips.txt` becomes
`Route-5` when that is the only route it can be; a stop time at `central` stays when `Central` is a station, because
trips stop at its platforms; one of trip `t1` stays when it does not fit among those of `T1` (it has the `stop_sequence`
of one of them, or between the two trips' the times go back or the distances do not go up); `01/02/2026` stays, because
it can be a day in January or February. A service that ends before it starts stays too: its dates can be swapped, or one
of them can have the wrong year. So does an arrival a few minutes after its own departure: the two can be swapped, or
either can be wrong.
`gtfs_validation_fixable_codes()` lists the 44 of the 111 codes that can have one, and what it does:

| Edit | Codes |
|---|---|
| Write the value the way GTFS does | `leading_or_trailing_whitespaces`, `new_line_in_value`, `invalid_color`, `invalid_date`, `invalid_time`, `invalid_integer`, `invalid_float`, `invalid_timezone` |
| Write the id as the other file does | `foreign_key_violation` |
| Write a name in mixed case, without text it repeats, or as a related row has it | `mixed_case_recommended_field`, `route_long_name_contains_short_name`, `route_short_name_too_long`, `missing_stop_name`, `missing_recommended_field` (a trip's headsign) |
| Empty a value that is not allowed there or repeats another | `same_name_and_description_for_route`, `same_name_and_description_for_stop`, `same_stop_and_route_url`, `number_out_of_range`, `forbidden_continuous_pickup_drop_off`, `station_with_parent_station`, `stop_access_specified_for_stop_with_no_parent_station`, `stop_access_specified_for_incorrect_location`, `irrelevant_max_slope_set_for_pathway_mode`, `forbidden_arrival_or_departure_time`, `forbidden_shape_dist_traveled` |
| Write the value the other rows and columns call for | `route_color_contrast`, `wrong_parent_location_type`, `bidirectional_exit_gate`, `stop_time_with_only_arrival_or_departure_time`, `missing_trip_edge`, `stop_time_timepoint_without_times`, `missing_timepoint_value`, `invalid_pickup_drop_off_window`, `start_and_end_range_out_of_order` (a departure after midnight), `stop_time_with_arrival_before_previous_departure_time` |
| Write distances that grow along the shape | `equal_shape_distance_diff_coordinates`, `equal_shape_distance_diff_coordinates_distance_below_threshold`, `trip_distance_exceeds_shape_distance`, `trip_distance_exceeds_shape_distance_below_threshold` |
| Delete a row nothing needs | `empty_row`, `duplicate_key` (an exact copy), `equal_shape_distance_same_coordinates`, `unused_shape`, `service_has_no_active_day_of_the_week` |

The other codes have none, because the feed does not hold the answer (a missing coordinate, a broken URL, next season's
dates) or more than one would do (two stops too close to each other, a trip that is too fast).

Names are the exception: capitals hide how a name is spelled, so `mixed_case_recommended_field` writes the likeliest
spelling, not a certain one. It writes a word the way most of the feed's other names do, and in a tie the way with fewer
capitals. A name whose words in capitals all have up to four letters always counts for this: `KING HWY/E 35 St` keeps
`HWY` in capitals in the other names. One with a longer word in capitals counts only when its other words are ordinary
ones: `SEPTA Regional Rail` keeps `SEPTA`, and `FRANKLIN Av/Elm St` keeps `FRANKLIN`, but `KINGS HWY/E 35 St` says
nothing. When no name has the word, the name stays as it is if the word can be an acronym or a small word (up to four
letters and not a common street word, such as `US` or `DE`) or can be written in two ways (`MACDONALD`). Any other word
of five letters or more is written as a word, also a name with a capital inside or a long acronym: `LASALLE` becomes
`Lasalle`, and `SEPTA` becomes `Septa`. Read these edits before you apply them.

A trip without a headsign gets the one its stops show (`stop_headsign`), else the one of the route's other trips with
the same stops in the same direction (their own, or the one their stops show), else the name of its last stop. It gets
none when that name does not say where the trip goes: the trip has another stop of that name, or the route's other trips
that end there, or at another stop of that name, show something else.

A time more than 12 hours before the one it follows is a time after midnight: `23:50:00`, then `00:10:00`, becomes
`24:10:00`, and a pickup window from `22:00:00` to `01:00:00` ends at `25:00:00`. A shorter step back has no fix.

A color of one, two, four or five digits gets back the leading zeros that a spreadsheet removes: `4080` becomes
`004080`. Three digits stay as they are, because `123` can also be short for `112233`.

Then validate the edited feed again. Rules that could not read a value before now can, so a fix can bring up a notice
that was hidden: once a time is readable, or a stop time has its trip's id again, the trip can turn out to be too fast
or to overlap another one of its block; once a line break is gone, a name can turn out to be in capitals. Some fixes
also wait until every row of a file can be read, because the row that cannot may hold another answer. A fix that needs
all the rows of a trip, route, shape or stop waits for its ids too: while a stop time refers to a trip `t1` that is not
there, trip `T1` gets no headsign from its last stop, because that row can be its last one. And while two rows have one
key (`duplicate_key`), the fixes that read one of them wait until you have deleted a row or changed its key. Fix and
validate until there are no edits left.

What the edits do on real feeds, all of them applied and the feed validated again (DuckDB v2.0.0, 2 threads, on the Mac
described under [Speed](#speed)):

| Feed | Errors | Warnings | Edits | Time to find them |
|---|---|---|---|---|
| BART | 0 | 146 → 12 | 2,004 | 0.1 s |
| New York City Subway | 0 | 538 → 538 | 0 | 0.1 s |
| New York City Subway (Mobility Database mdb-511) | 0 | 611 → 611 | 0 | 0.3 s |
| San Diego MTS | 953 → 0 | 18,420 → 681 | 19,193 | 0.3 s |
| MTA Brooklyn bus | 0 | 60,504 → 7,269 | 53,235 | 0.4 s |
| MBTA | 0 | 1,996 → 1,608 | 400 | 0.5 s |
| Chicago CTA | 102,962 → 0 | 96,311 → 6,162 | 194,780 | 3.6 s |
| Budapest BKK | 1,883 → 1,725 | 7,585 → 7,171 | 581 | 0.6 s |

## Speed

With GTFS Tools' 2 threads, validation takes about as long as the official validator's command line, or less. Measured
on a Mac (Apple M4, 10 cores, 16 GB) as the median of 3 runs: the statements of `gtfs_validate_sql` run one by one in
the DuckDB v2.0.0 CLI on the unzipped feed with `memory_limit='4096MB'`, at 2 threads and at 1; the official validator
(8.0.2-SNAPSHOT, Java 17) runs on the zip with its default of 1 thread.

| Feed | stop_times.txt | 2 threads | 1 thread | Official validator |
|---|---|---|---|---|
| BART | 4 MB | 1.1 s | 1.1 s | 1.3 s |
| New York City Subway | 37 MB | 1.7 s | 2.3 s | 2.2 s |
| San Diego MTS | 69 MB | 3.2 s | 4.2 s | 3.3 s |
| New York City Subway (Mobility Database mdb-511) | 141 MB | 3.5 s | 5.4 s | 4.3 s |
| MTA Brooklyn bus | 155 MB | 4.1 s | 6.2 s | 5.2 s |
| MBTA | 252 MB | 7.7 s | 13.1 s | 8.7 s |
| Chicago CTA | 362 MB | 11.8 s | 22.4 s | 12.4 s |
| Budapest BKK | 380 MB | 12.0 s | 20.3 s | 10.5 s |
| Paris IDFM | 809 MB | 18.5 s | 33.2 s | 20.4 s |

The official validator's one thread is not the only one its process runs: Java compiles and collects garbage on
others. Its process uses about as much CPU time as `gtfs_validate` does on 2 threads: 32.7 s and 33.0 s on Paris,
20.3 s and 21.2 s on Budapest, 19.1 s and 21.2 s on Chicago.

## Memory

Each file is read whole. DuckDB v2.0 runs the whole PRAGMA as one transaction, so it keeps everything it loads until
the PRAGMA ends: about 10 times the size of `stop_times.txt`, plus the other files, held in memory up to
`memory_limit` and in `temp_directory` beyond it. Measured on a Mac (Apple M4, 10 cores, 16 GB) at the default number of
threads, as the peak resident memory of the DuckDB process. v2.0.0 runs the built extension; v1.4.3 runs the same
statements in the stock DuckDB CLI, because the extension has no native v1.4 build (only the browser one).

| DuckDB | stop_times.txt | memory_limit | Peak memory | Time |
|---|---|---|---|---|
| v2.0.0 | 37 MB (New York City Subway) | default | 1.2 GiB | 2.4 s |
| v2.0.0 | 37 MB | `'2GB'` | 1.3 GiB | 2.3 s |
| v2.0.0 | 37 MB | `'1GB'` | 1.2 GiB | 2.7 s |
| v2.0.0 | 37 MB | `'512MB'` | 0.9 GiB | 2.8 s |
| v2.0.0 | 150 MB (the same feed, 4 times over) | default | 2.8 GiB | 4.3 s |
| v2.0.0 | 150 MB | `'2GB'` | 2.5 GiB | 5.0 s |
| v2.0.0 | 150 MB | `'1GB'` | 1.8 GiB | 6.0 s |
| v1.4.3 | 37 MB | default | 2.1 GiB | 3.4 s |
| v1.4.3 | 37 MB | `'2GB'` | 2.1 GiB | 3.0 s |
| v1.4.3 | 37 MB | `'1.5GB'` | 2.1 GiB | 3.3 s |
| v1.4.3 | 37 MB | `'1GB'` | out of memory | |
| v1.4.3 | 150 MB | `'2GB'` or `'3GB'` | out of memory | |

`SET memory_limit` lowers the peak by spilling to disk, at some cost in time; the peak can exceed the limit. What
does not fit in memory must fit in the temp directory, which DuckDB caps at `max_temp_directory_size` (by default 90%
of the free disk). With GTFS Tools' settings (2 threads, `memory_limit='4096MB'`), the Chicago CTA feed (362 MB
`stop_times.txt`) failed with 1.4 GiB of temp space and finished with 3 GiB, in 40 s with a 4.8 GiB peak; the Paris
feed (809 MB) ran out of temp space at 3 GiB. At 10 times the file, a 1 GB `stop_times.txt`, as some national feeds
have, needs about 10 GB of memory and temp space together (an estimate, not measured).

DuckDB v1.4, the version of DuckDB-WASM that GTFS Viz runs in the browser, commits each statement, but needs more
memory for the same feed. With `SET threads=1` the New York feed takes 6.0 s at `memory_limit='2GB'` (1.9 GiB), and
the 150 MB file runs out of memory at 2 GB on one thread too. Use DuckDB v2.0 for feeds larger than New York City's.

With the browser's limits (DuckDB 1.4.3, `SET threads=1`, `memory_limit='3.1GiB'`, no temp directory, each statement
its own transaction), the MTA Brooklyn bus feed (155 MB `stop_times.txt`, 2.4 million rows, 58,357 trips) validates in
8.1 s with a 2.1 GiB peak. It used to run out of memory in the duplicate-trips rule; the travel-speed rule and the
stop-to-shape matching ran out of memory on their own too. Each stop_times rule now peaks at 1.0 GiB or less, the
0.4 GiB of loaded tables included (stop-to-shape matching 1.0 GiB, travel speed 0.8 GiB, arrival and departure times
0.6 GiB). On DuckDB v2.0 with GTFS Tools' settings (2 threads, `memory_limit='4096MB'`), the rules section takes 2.2 s
on that feed and 0.7 s on New York City's.

Run one statement at a time in DuckDB-WASM 1.4.3 (headless Chromium, `SET threads=1`, each file unregistered once its
`load` statement has run), the Chicago CTA feed (362 MB `stop_times.txt`) validates at `memory_limit='3500MB'` in 32 s,
with a 3.4 GiB peak for the browser's renderer process, and the Budapest BKK feed (380 MB) at `'3000MB'` in 27 s, with
a 2.8 GiB peak. CTA used to run out of memory at 3.5 GB in the stop-to-shape matching, which built its lists with
ordered aggregates (`list(x ORDER BY y)`); those buffer and sort every group's rows, so the rule now sorts each
finished list with `list_sort` instead. The notices did not change.

For large feeds on DuckDB v2.0, run the statements one by one instead of the PRAGMA (next section).

## Running the statements one by one

`gtfs_validate_sql(directory[, date])` takes the PRAGMA's arguments and returns the statements the PRAGMA runs, one
row each, without running them:

| Column | Type | Content |
|---|---|---|
| `step` | BIGINT | 1, 2, … in the order the PRAGMA runs them |
| `section` | VARCHAR | `schema`, `begin`, `load`, `missing` or `finish` |
| `file` | VARCHAR | the file a `load` or `missing` statement reads or records, such as `stops.txt`; NULL otherwise |
| `sql` | VARCHAR | one statement, ending with `;` |

It checks its arguments as the PRAGMA does, with the same errors, and looks only at which files exist.

Why: DuckDB v2.0 runs every statement a PRAGMA expands into as one transaction, so nothing the validation writes is
freed before it ends, and its memory and temp space must hold everything it wrote. Run as separate queries, each
statement commits on its own, and a working table that a statement replaces or empties is freed at that commit. With
2 threads and `memory_limit='4096MB'` on DuckDB v2.0.0, the Paris feed (809 MB `stop_times.txt`) ran out of 3 GiB of
temp space as a PRAGMA, and finished in 56 s with 1.35 GiB of temp space one statement at a time.

Run the statements in `step` order, in one connection (the tables are temporary), each as its own query and outside
any explicit transaction. The last one returns the PRAGMA's result, the summary, and `gtfs_validation_notices` then
holds the same notices as after the PRAGMA.

In the DuckDB CLI, write them to a script and read it; the CLI runs each statement of a script as its own query:

```sql
LOAD gtfs;
.mode list
.headers off
.output validate.sql
SELECT sql FROM gtfs_validate_sql('feed', '2026-11-24') ORDER BY step;
.output
.mode duckbox
.read validate.sql
```

In Python:

```python
import duckdb

con = duckdb.connect()
con.execute("LOAD gtfs")
statements = [row[0] for row in con.sql("SELECT sql FROM gtfs_validate_sql('feed', '2026-11-24') ORDER BY step").fetchall()]
for sql in statements[:-1]:
    con.execute(sql)
summary = con.execute(statements[-1]).fetchall()  # the PRAGMA's result, one row per notice code
```

## What is validated

The 8 files `gtfs_import` reads: `stops.txt`, `pathways.txt`, `routes.txt`, `trips.txt`, `stop_times.txt`,
`shapes.txt`, `calendar.txt` and `calendar_dates.txt`:

- reading the files: CSV syntax, encoding, line endings, headers, required and recommended columns and fields,
  field types and ranges, colors, dates, times, URLs and time zones;
- primary keys, and references between these files (a trip's route, a stop time's trip and stop, a stop's parent
  station, a pathway's ends, a trip's shape and service);
- the validator's rules over stops and stations, pathways, trips and stop times, routes, services and shapes, such as
  stops too close to each other, unusable or unused trips, fast travel between stops, expired calendars and stops too
  far from their trip's shape.

URLs are checked as the official validator checks them, internationalized domain names such as `https://例え.jp/`
included. As Java 17 does, an authority with a non-ASCII character is first converted whole, with user info, host and
port, by `IDN.toASCII`: nameprep (mapping, case folding and NFKC) first, then punycode for each label that is still
non-ASCII. As in the official validator, a field that fails its check (an `invalid_url`, for example) is an error that
makes its whole file unparsable, and the rules that need that file are then skipped.

## Not validated

Other files and the rules that need them: `agency.txt`, `feed_info.txt`, `frequencies.txt`, `transfers.txt`,
`levels.txt`, `translations.txt`, `attributions.txt`, `licenses.txt`, fares (v1 and v2) and GTFS-Flex
(`locations.geojson`, `location_groups.txt`, `booking_rules.txt`). References into those files (a route's
`agency_id`, a stop's `level_id`) are not checked. Rules of the 8 files that also look at one of those files run as
if it were valid, or, for `frequencies.txt`, absent. A feed the official validator flags only for these files passes
here.

A rule that needs `frequencies.txt` to compute its result is not ported, even though it reads the 8 files too:
`trip_coverage_not_active_for_next7_days` (Java `DateTripsValidator`, a WARNING with no file field: the span of dates
with most of the feed's trips starts after the validation date or ends less than 7 days after it). It counts the trips
of each service date from `calendar.txt`, `calendar_dates.txt`, `trips.txt` and `frequencies.txt` and judges the
coverage of the whole feed, which is out of scope here. The official validator reports it on ordinary feeds without
`frequencies.txt` too, so its report can have this warning where ours has none.

## Known differences

The rules follow the official validator's Java code, but a few cases can still come out differently:

- Rules that also read a file this port does not. The official validator skips `stops_too_close` for stops on
  different levels (`levels.txt`), and counts a stop used through `location_group_stops.txt` as used. It does not ask
  for `shapes.txt` when demand-responsive trips serve only location groups (`location_groups.txt`). This port
  reports all three.
- Text compared without case, such as a stop's name and description or a trip's headsign, follows Java's
  `equalsIgnoreCase` one letter at a time through DuckDB's `upper()` and `lower()`. Whether a route's long name starts
  with its short name lowercases the whole names, where Java applies context rules such as the Greek final sigma, so a
  name built for it can come out differently. Unicode letter classes come from DuckDB's regular expressions, whose
  Unicode version can differ from Java 17's for recently added letters.
- The official validator asks for `shapes.txt` (`missing_recommended_file`) only when every file of the feed parses,
  `agency.txt` and the other files this port does not read included. This port checks only the files it reads, so a
  feed with a missing or broken `agency.txt` still gets the notice.
- File names must be lowercase, such as `stops.txt`, as for `gtfs_import`. The official validator also reads
  `Stops.txt`. On a case-insensitive file system, such as macOS's default one, DuckDB finds it too.
- In the message of `csv_parsing_failed`, the CSV parser the official validator uses (univocity) drops NUL characters
  from some quoted values; this port keeps them. Univocity's note about line separators shows its whole
  4096-character buffer, not only the parsed content. Two failures leave that buffer partly filled: a row of more
  than 512 columns, and a value whose whitespace after the closing quote (`"…"  x`) runs past the limit. There the
  official validator's note can show NUL characters or text left over from an earlier value, or appear because of
  that text alone. This port builds the note from the parsed content only, and leaves it out for a row of more than
  512 columns.
- When the 4096-unit limit of `csv_parsing_failed` splits a character above U+FFFF (an emoji counts two UTF-16 units),
  this port's `parsedContent` and the end of its message leave that character out. The official validator writes half
  of it (a lone surrogate) in both, so its `report.json` is not valid JSON.
- A quote inside a quoted value that is not doubled, as in `"Main "Street" Stop"` or `"First" "Stop"`. Since 9.0.0,
  the official validator stops reading the file there and reports `csv_parsing_failed` ("Unescaped quote character"
  or "Unexpected character … following quoted value"), with no notices for that row or the rows after it. This port
  reads such a value as releases before 9.0.0 did, and checks those rows. A quote inside a value that does not start
  with one (`First "Big" Stop`) is read the same way by both. Rules that run only when every file parses, such as
  asking for `shapes.txt`, then run here and not in the official validator.
- URLs. Since 9.0.0, the official validator checks URLs with commons-validator 1.11.0; this port follows
  commons-validator 1.6, which earlier releases used. 1.11.0 also refuses a URL that Java's `java.net.URI` cannot
  parse, such as one with a `%` not followed by two hex digits (`https://example.com/%zz`), a second `#`, or a
  zero-width joiner in its host, and a port above 65535 after an IPv6 address (`http://[2001:db8::1]:99999999999/`).
  Such a URL gets `invalid_url` from the official validator and none from this port; when it is the file's only error,
  rules that run only on files without errors, such as asking for `shapes.txt`, then run here and not there. Its list
  of top-level domains is also newer, so a host under a recently added or removed one can come out either way.
- When trips follow the same stops and times, `fast_travel_between_consecutive_stops` reports the first trip in Java's
  hash map order. This port reproduces that order, except when a single hash bucket holds 8 or more trips.
- Java's check for overlapping trips in a block treats services whose first common date is 1 January 1970 as never
  overlapping. This port reports those trips.
- Distances add up in a different order, and DuckDB's `sin`, `cos` and `atan2` can differ from Java's in the last
  bit. A distance or speed within about 10⁻¹² of a limit can fall on the other side of it, and a match location in a
  shape notice (`match`, `match1`, `match2`) can differ in its last digit.

## How it is tested

Each rule has small feeds whose expected notices are the official validator's own output (the 9.0.1 CLI, release
`v9.0.1`), compared notice by notice, field by field, on DuckDB v2.0.0 and v1.4.3. A feed that shows one of the known
differences above lists the notices that differ, and the test requires exactly those. Decimal fields such as
distances and speeds must match to 6 significant digits, and coordinates to 9. A whole real feed, the New York City
Subway, is compared the same way on both versions.

The fixes of every such feed are applied to its files and the result is validated again: the notices the edits
are for must be gone. For the feeds made for the fixes, with an example of every code, no other notice may appear
either, and nothing may be left to fix. See [validation-internals.md](validation-internals.md#testing).
