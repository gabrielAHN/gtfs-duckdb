-- Fixes: the edits that clear a notice, worked out from the feed's own data (docs/validation.md, Fixes).
-- Macro section: only CREATE OR REPLACE MACRO statements (registered as gtfs extension functions). They read what
-- PRAGMA gtfs_validate leaves in the session: gtfs_validation_notices and the typed rows gtfs_v_<table>.
-- A fix is only offered when the data leaves one answer and the rule accepts the new value. A row the validator could
-- not read is not in gtfs_v_*, one with an id the other file does not have can belong to another id, and of two rows
-- with one key only a person knows which is right. So a fix that needs something to be absent, or the only one, checks
-- gtfs_validation_parsed() of its files, unless the notice's own rule does, and gtfs_vf_rows_known() of its ids. One
-- that takes a value from another row checks gtfs_vf_shared_ids().
-- gtfs_vf_* are helpers; each table one returns (code, notice, filename, csv_row_number, action, field, old_value,
-- new_value, description).

-- The codes with a fix, in the order their edits apply (step). A later fix of the same cell builds on the earlier ones.
CREATE OR REPLACE MACRO gtfs_vf_codes() AS TABLE
SELECT * FROM (VALUES
  (1, 'leading_or_trailing_whitespaces', 'Remove the spaces around the value.'),
  (2, 'new_line_in_value', 'Replace the line break with a space.'),
  (3, 'invalid_color', 'Write the color as six hexadecimal digits.'),
  (4, 'invalid_date', 'Write the date as YYYYMMDD.'),
  (5, 'invalid_time', 'Write the time as HH:MM:SS.'),
  (6, 'invalid_integer', 'Remove the ".0" from the whole number.'),
  (7, 'invalid_float', 'Write the coordinate with a decimal point.'),
  (8, 'invalid_timezone', 'Write the timezone as the tz database does.'),
  (9, 'number_out_of_range', 'Empty an optional pathway value of 0, which GTFS does not allow.'),
  (10, 'foreign_key_violation', 'Write the id as the other file does (case, leading zeros or a ".0").'),
  (11, 'mixed_case_recommended_field', 'Write the text in mixed case, the likeliest spelling.'),
  (12, 'route_long_name_contains_short_name', 'Remove the short name from the long name.'),
  (13, 'route_short_name_too_long', 'Keep the text as the long name only.'),
  (14, 'same_name_and_description_for_route', 'Empty the description that repeats the name.'),
  (15, 'same_name_and_description_for_stop', 'Empty the description that repeats the name.'),
  (16, 'same_stop_and_route_url', 'Empty the stop URL that repeats the route URL.'),
  (17, 'route_color_contrast', 'Use black or white text, whichever contrasts more.'),
  (18, 'forbidden_continuous_pickup_drop_off', 'Empty the continuous pickup and drop-off of the route.'),
  (19, 'missing_stop_name', 'Use the name of the parent station.'),
  (20, 'missing_recommended_field', 'Use the headsign of the stops or of the route''s other trips, or the last stop.'),
  (21, 'station_with_parent_station', 'Empty the parent station of a station.'),
  (22, 'wrong_parent_location_type', 'Mark the parent as a station.'),
  (23, 'stop_access_specified_for_stop_with_no_parent_station', 'Empty the stop access.'),
  (24, 'stop_access_specified_for_incorrect_location', 'Empty the stop access.'),
  (25, 'bidirectional_exit_gate', 'Make the exit gate one-way.'),
  (26, 'irrelevant_max_slope_set_for_pathway_mode', 'Empty the slope.'),
  (27, 'forbidden_arrival_or_departure_time', 'Empty the times of a stop with a pickup or drop-off window.'),
  (28, 'stop_time_with_only_arrival_or_departure_time', 'Use the time that is there for both.'),
  (29, 'missing_trip_edge', 'Use the time that is there for both.'),
  (30, 'stop_time_timepoint_without_times', 'Use the time that is there for both, or mark the times as approximate.'),
  (31, 'missing_timepoint_value', 'Write the timepoint an empty value stands for.'),
  (32, 'forbidden_shape_dist_traveled', 'Empty the distance.'),
  (33, 'invalid_pickup_drop_off_window', 'Count the hours after midnight on from 24.'),
  (34, 'start_and_end_range_out_of_order', 'Count the hours after midnight on from 24.'),
  (35, 'stop_time_with_arrival_before_previous_departure_time', 'Count the hours after midnight on from 24.'),
  (36, 'service_has_no_active_day_of_the_week', 'Delete the calendar row: calendar_dates.txt has the days.'),
  (37, 'duplicate_key', 'Delete the identical copy of the row.'),
  (38, 'equal_shape_distance_diff_coordinates', 'Spread the distances along the line.'),
  (39, 'equal_shape_distance_diff_coordinates_distance_below_threshold', 'Spread the distances along the line.'),
  (40, 'equal_shape_distance_same_coordinates', 'Delete the repeated shape point.'),
  (41, 'trip_distance_exceeds_shape_distance', 'Put the last stop at the end of the shape.'),
  (42, 'trip_distance_exceeds_shape_distance_below_threshold', 'Put the last stop at the end of the shape.'),
  (43, 'unused_shape', 'Delete the points of the shape no trip uses.'),
  (44, 'empty_row', 'Delete the empty row.')
) t(step, code, fix);

-- ---------------------------------------------------------------- values

-- The GTFS form of a value the validator cannot read, NULL when there is not exactly one.
-- Colors: '#' or '0x' before the digits, CSS shorthand with its '#', and digits that lost their leading zeros in a
-- spreadsheet. Three digits without '#' could be either of the last two, which agree on '000' only.
CREATE OR REPLACE MACRO gtfs_vf_color(v) AS (
  CASE WHEN regexp_full_match(v, '(#|0[xX])[0-9A-Fa-f]{6}') THEN right(v, 6)
       WHEN regexp_full_match(v, '#[0-9A-Fa-f]{3}') THEN concat(v[2], v[2], v[3], v[3], v[4], v[4])
       WHEN regexp_full_match(v, '[0-9]{1,2}|000|[0-9]{4,5}') THEN lpad(v, 6, '0') END
);
-- Dates: the year first with one kind of separator, with or without a midnight time, or a '.0' after the digits. A
-- date that ends in the year does not say which part is the month.
CREATE OR REPLACE MACRO gtfs_vf_date(v) AS (
  CASE WHEN regexp_full_match(v, '[0-9]{8}\.0') THEN left(v, 8)
       WHEN regexp_full_match(v, '[0-9]{4}(-[0-9]{1,2}-|/[0-9]{1,2}/|\.[0-9]{1,2}\.)[0-9]{1,2}([ T]00:00(:00(\.0+)?)?)?')
       THEN left(v, 4) || lpad(regexp_extract(v, '^.{5}([0-9]+)', 1), 2, '0')
            || lpad(regexp_extract(v, '^.{5}[0-9]+.([0-9]+)', 1), 2, '0') END
);
-- Times: parts without their leading zero, no seconds (H:MM), seconds with a zero fraction, a 12-hour clock with AM or
-- PM, or a number of days before the time ('1 days 00:05:00', as pandas writes a duration). An AM time before 4 can be
-- one of the night before, which GTFS counts on from 24.
CREATE OR REPLACE MACRO gtfs_vf_time(v) AS (
  list_transform([regexp_extract(v,
      '^(?:([0-9]{1,2}) days? )?([0-9]{1,3}):([0-9]{1,2})(?::([0-9]{1,2})(?:\.0+)?)? ?(?:([AaPp])\.?[Mm]\.?)?$',
      ['d', 'h', 'm', 's', 'half'])],
    lambda p: CASE
      WHEN p.h = '' OR (p.s = '' AND length(p.m) < 2) OR p.m::INTEGER > 59 OR coalesce(TRY_CAST(p.s AS INTEGER), 0) > 59
           OR (p.half <> '' AND (p.d <> '' OR p.h::INTEGER NOT BETWEEN 1 AND 12))
           OR (lower(p.half) = 'a' AND p.h::INTEGER % 12 < 4) THEN NULL
      ELSE gtfs_validation_time_text(coalesce(TRY_CAST(p.d AS INTEGER), 0) * 86400
        + CASE WHEN p.half = '' THEN p.h::INTEGER
               ELSE p.h::INTEGER % 12 + CASE WHEN lower(p.half) = 'p' THEN 12 ELSE 0 END END * 3600
        + p.m::INTEGER * 60 + coalesce(TRY_CAST(p.s AS INTEGER), 0)) END)[1]
);

-- One value of one row, from the notice's own text: these rows may have been rejected, so they are not in gtfs_v_*.
CREATE OR REPLACE MACRO gtfs_vf_cells() AS TABLE
WITH n AS (
  SELECT n.code, n.notice, n.filename, n.csv_row_number, n.notice->>'$.fieldName' AS field,
    n.notice->>'$.fieldValue' AS v, gtfs_vc_trim(n.notice->>'$.fieldValue') AS t
  FROM gtfs_validation_notices n
  WHERE n.code IN ('leading_or_trailing_whitespaces', 'new_line_in_value', 'invalid_color', 'invalid_date',
                   'invalid_time', 'invalid_integer', 'invalid_float', 'invalid_timezone', 'number_out_of_range')
),
-- new_v: '' empties the value, NULL is no fix.
fixed AS (
  SELECT n.*, s.level = 'REQUIRED' AS required, CASE n.code
      WHEN 'leading_or_trailing_whitespaces' THEN n.t
      -- A line break inside an id, a URL or a number is not known to be a space.
      WHEN 'new_line_in_value' THEN CASE WHEN s.kind = 'text' OR NOT regexp_matches(n.t, '[\r\n]')
                                         THEN regexp_replace(n.t, '[ \t]*[\r\n][ \t\r\n]*', ' ', 'g') END
      WHEN 'invalid_color' THEN gtfs_vf_color(n.t)
      WHEN 'invalid_date' THEN CASE WHEN gtfs_vc_date_ascii(gtfs_vf_date(n.t)) IS NOT NULL THEN gtfs_vf_date(n.t) END
      WHEN 'invalid_time' THEN gtfs_vf_time(n.t)
      WHEN 'invalid_integer' THEN CASE WHEN regexp_full_match(n.t, '[+-]?[0-9]{1,9}\.0*')
                                       THEN TRY_CAST(split_part(n.t, '.', 1) AS INTEGER)::VARCHAR END
      -- Read as a thousands separator, the comma would put the coordinate far out of range.
      WHEN 'invalid_float' THEN CASE WHEN s.kind IN ('latitude', 'longitude')
                                       AND regexp_full_match(n.t, '[+-]?[0-9]{1,3},[0-9]{3,}')
                                       AND abs(TRY_CAST(replace(n.t, ',', '.') AS DOUBLE))
                                           <= CASE s.kind WHEN 'latitude' THEN 90 ELSE 180 END
                                     THEN replace(n.t, ',', '.') END
      WHEN 'invalid_timezone' THEN list_filter(gtfs_vc_zone_ids(),
                                               lambda z: lower(z) = lower(replace(n.t, ' ', '_')))[1]
      WHEN 'number_out_of_range' THEN CASE WHEN n.filename = 'pathways.txt' AND TRY_CAST(n.t AS DOUBLE) = 0
                                             AND n.field IN ('traversal_time', 'stair_count', 'min_width') THEN '' END
    END AS new_v
  FROM n LEFT JOIN gtfs_vc_schema() s ON s.filename = n.filename AND s.column_name = n.field
)
SELECT f.code, f.notice, f.filename, f.csv_row_number, 'update' AS action, f.field, f.v AS old_value,
  nullif(f.new_v, '') AS new_value,
  CASE f.code
    WHEN 'leading_or_trailing_whitespaces' THEN 'Remove the spaces around the value.'
    WHEN 'new_line_in_value' THEN 'Replace the line break with a space.'
    WHEN 'invalid_color' THEN 'Write the color as six hexadecimal digits.'
    WHEN 'invalid_date' THEN 'Write the date as YYYYMMDD.'
    WHEN 'invalid_time' THEN 'Write the time as HH:MM:SS.'
    WHEN 'invalid_integer' THEN 'Remove the ".0" from the whole number.'
    WHEN 'invalid_float' THEN 'Write the coordinate with a decimal point.'
    WHEN 'invalid_timezone' THEN 'Write the timezone as the tz database does.'
    ELSE 'Empty the 0: GTFS does not allow it here, and the field is optional.' END AS description
FROM fixed f
WHERE f.new_v IS NOT NULL AND f.new_v IS DISTINCT FROM f.v AND NOT (f.new_v = '' AND coalesce(f.required, false));

-- ---------------------------------------------------------------- references

-- An id without what a spreadsheet or a number column changes: the case, and for digits the leading zeros and a '.0'.
CREATE OR REPLACE MACRO gtfs_vf_loose_id(id) AS (
  CASE WHEN regexp_full_match(id, '[0-9]+(\.0)?') THEN coalesce(nullif(ltrim(split_part(id, '.', 1), '0'), ''), '0')
       ELSE lower(id) END
);

-- The ids of a kind ('trip_id') that two rows share (duplicate_key): of a trip with two rows or with two stop times of
-- one stop_sequence, a shape with two such points, a service with two rows or two of one date, a stop, route or pathway
-- with two rows. gtfs_vf_recased() reads the names of both rows all the same: its spelling is the likeliest, not a
-- certain one.
CREATE OR REPLACE MACRO gtfs_vf_shared_ids(kind) AS TABLE
SELECT CASE WHEN contains(n.notice->>'$.fieldName1', ',') THEN regexp_replace(n.notice->>'$.fieldValue1', ',[^,]*$', '')
            ELSE n.notice->>'$.fieldValue1' END AS id
FROM gtfs_validation_notices n
WHERE n.code = 'duplicate_key' AND split_part(n.notice->>'$.fieldName1', ',', 1) = kind;

-- Whether all the rows of file `child` that refer to an id of file `parent` are known: both files can be read, no
-- foreign_key_violation is about the same id written differently, and no two rows share the id. The row of an id
-- written differently can be one more of the trip, route, shape or stop.
CREATE OR REPLACE MACRO gtfs_vf_rows_known(id, parent, child) AS (
  gtfs_validation_parsed([parent, child])
  AND gtfs_vf_loose_id(id) NOT IN (
    SELECT gtfs_vf_loose_id(n.notice->>'$.fieldValue') FROM gtfs_validation_notices n
    WHERE n.code = 'foreign_key_violation' AND n.filename = child AND (n.notice->>'$.parentFilename') = parent)
  AND id NOT IN (SELECT s.id FROM gtfs_vf_shared_ids(replace(parent, 's.txt', '_id')) s)
);

-- foreign_key_violation: the only id of the other file that is the same one written differently, when the row can refer
-- to it. A parent must be a location the stop can have as its parent, no farther away than the validator allows; a
-- station has none. A trip stops at stops only. A pathway leads from one location to another, but not to a station, a
-- stop that is a parent or one with its own access (PathwayEndpointTypeValidator, PathwayStopAccessValidator). Stop
-- times that share a stop_sequence with the trip's own are another trip's, as are those between which and the trip's own
-- the times go back or the distances do not go up. An error that the right id only brings to light (a trip past the end
-- of its shape) does not hold it back.
CREATE OR REPLACE MACRO gtfs_vf_references() AS TABLE
WITH n AS (
  SELECT n.code, n.notice, n.filename, n.csv_row_number, n.notice->>'$.childFieldName' AS field,
    n.notice->>'$.fieldValue' AS v, split_part(n.notice->>'$.parentFilename', '.', 1) AS parent
  FROM gtfs_validation_notices n WHERE n.code = 'foreign_key_violation'
),
wanted AS (SELECT DISTINCT n.parent, n.v, gtfs_vf_loose_id(n.v) AS loose FROM n),
ids AS (
  SELECT 'stops' AS parent, stop_id AS id FROM gtfs_v_stops
  UNION ALL SELECT 'routes', route_id FROM gtfs_v_routes
  UNION ALL SELECT 'trips', trip_id FROM gtfs_v_trips
  UNION ALL SELECT 'shapes', shape_id FROM (SELECT DISTINCT shape_id FROM gtfs_v_shapes)
  UNION ALL SELECT 'calendar', service_id FROM gtfs_v_calendar
  UNION ALL SELECT 'calendar', service_id FROM gtfs_v_calendar_dates
),
hit AS (
  SELECT w.parent, w.v, min(i.id) AS id
  FROM wanted w JOIN ids i ON i.parent = w.parent AND gtfs_vf_loose_id(i.id) = w.loose
  GROUP BY w.parent, w.v HAVING count(DISTINCT i.id) = 1
),
parents AS (
  SELECT c.csv_row_number, p.stop_id AS id
  FROM n JOIN gtfs_v_stops c ON c.csv_row_number = n.csv_row_number AND coalesce(c.location_type, 0) <> 1
  JOIN gtfs_v_stops p ON gtfs_vf_loose_id(p.stop_id) = gtfs_vf_loose_id(n.v) AND p.stop_id <> c.stop_id
    AND coalesce(p.location_type, 0) = CASE WHEN c.location_type = 4 THEN 0 ELSE 1 END
    AND coalesce(gtfs_validation_distance_m(c.stop_lat, c.stop_lon, p.stop_lat, p.stop_lon), 0) <= 1000
  WHERE n.field = 'parent_station' AND p.stop_id NOT IN (SELECT s.id FROM gtfs_vf_shared_ids('stop_id') s)
),
unfit AS (
  SELECT 'stop_times.txt' AS filename, stop_id AS id FROM gtfs_v_stops WHERE location_type <> 0
  UNION ALL
  SELECT 'pathways.txt', stop_id FROM gtfs_v_stops
  WHERE location_type = 1 OR stop_access = 1
    OR (coalesce(location_type, 0) = 0 AND gtfs_vf_loose_id(stop_id) IN (
          SELECT gtfs_vf_loose_id(c.parent_station) FROM gtfs_v_stops c WHERE c.parent_station IS NOT NULL))
),
-- A stop time that has one of its two times has both once that is fixed: here the one stands for the other.
calls AS (
  SELECT gtfs_vf_loose_id(t.trip_id) AS loose, t.trip_id, t.stop_sequence,
    gtfs_vr_stoptimes_order_key(t.stop_sequence, t.csv_row_number) AS k,
    coalesce(t.arrival_time, t.departure_time) AS a, coalesce(t.departure_time, t.arrival_time) AS d,
    t.shape_dist_traveled AS dist
  FROM gtfs_v_stop_times t
  WHERE t.trip_id IN (SELECT v FROM wanted WHERE parent = 'trips' UNION ALL SELECT id FROM hit WHERE parent = 'trips')
),
-- In the trips written in several ways: the stop times that go back behind any earlier one. Only these, which are few,
-- are then compared one by one with those written in another way.
back AS (
  SELECT c.loose, c.trip_id, c.k, c.a, c.dist FROM calls c
  WHERE c.loose IN (SELECT loose FROM calls GROUP BY loose HAVING min(trip_id) <> max(trip_id))
  WINDOW w AS (PARTITION BY c.loose ORDER BY c.k ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
  QUALIFY c.a < max(c.d) OVER w OR c.dist <= max(c.dist) OVER w
),
mixed AS (
  SELECT loose FROM calls GROUP BY loose, stop_sequence HAVING count(*) > 1
  UNION
  SELECT b.loose FROM back b JOIN calls c ON c.loose = b.loose AND c.trip_id <> b.trip_id AND c.k < b.k
    AND (b.a < c.d OR b.dist <= c.dist)
)
SELECT n.code, n.notice, n.filename, n.csv_row_number, 'update' AS action, n.field, n.v AS old_value, h.id AS new_value,
  'Write the id as ' || (n.notice->>'$.parentFilename') || ' does.' AS description
FROM n JOIN hit h ON h.parent = n.parent AND h.v = n.v
WHERE (n.field <> 'parent_station'
       OR EXISTS (SELECT 1 FROM parents p WHERE p.csv_row_number = n.csv_row_number AND p.id = h.id))
  AND (n.filename <> 'pathways.txt'
       OR NOT EXISTS (SELECT 1 FROM gtfs_v_pathways p WHERE p.csv_row_number = n.csv_row_number
                        AND gtfs_vf_loose_id(p.from_stop_id) = gtfs_vf_loose_id(p.to_stop_id)))
  AND (n.parent <> 'stops' OR NOT EXISTS (SELECT 1 FROM unfit u WHERE u.filename = n.filename AND u.id = h.id))
  AND (n.field <> 'trip_id' OR gtfs_vf_loose_id(n.v) NOT IN (SELECT loose FROM mixed));

-- ---------------------------------------------------------------- names

-- A word with a capital and a small letter: a text with one is never reported as mixed_case_recommended_field.
CREATE OR REPLACE MACRO gtfs_vf_mixed_word() AS ('\p{Lu}\p{L}*\p{Ll}|\p{Ll}\p{L}*\p{Lu}');

-- Short words of place names that are no acronyms: how streets and buildings are abbreviated, then words and names that
-- several feeds write with one capital. Any other word of two to four letters could be an acronym ("US", "UCLA") or a
-- small word ("de", "in").
CREATE OR REPLACE MACRO gtfs_vf_short_words() AS (string_split(
  'ALY APT APTS AV AVE AVES AVS BCH BL BLDG BLVD BR BRG BYP CIR CRES CRK CT CTR CTS CV DR ELEM EXPY EXT FT FWY '
  || 'GDNS GRV HBR HOSP HTS HWY JCT LK LN LNDG MED MT MTN PK PKWY PKY PL PLZ PT RD RDG RTE SCH SQ ST STA STN STR '
  || 'STS TER TERR TPKE TR TRL UNIV VLG XING AIR ARCH AREA ARMY ASH BANK BASE BAY BELL BEND BIG BLUE BOX BUS CAFE '
  || 'CAMP CITY CLUB COVE CURB DALE DAM DAY DEER DOCK DOWN EAST EDGE ELM END EXIT FAIR FARM FERN FIRE FISH FIVE '
  || 'FLAT FORD FORK FORT FOUR GATE GLEN GOLD GOLF GRAY GREY HALL HIGH HILL HOME HOPE INN IRON KING LAKE '
  || 'LAND LANE LINE LONG LOOP LOT LOTS LOW MAIN MALL MART MILE MILL NAVY NEAR NECK NEW OAK OAKS OFF OLD ONE OPEN '
  || 'PAGE PARK PASS PIER PIKE PINE PLUM POLE POND POOL PORT POST RAIL RAMP RED REED RIDE RING ROAD ROCK ROSE ROW '
  || 'RUN SALT SAN SAND SEA SHIP SHOP SIDE SITE SIX SKY SPUR STAR STOP SUN TAXI TECH TEN TOP TOWN TREE TWIN TWO '
  || 'VIEW VINE WALK WALL WARD WAY WELL WEST WOOD YARD ZOO DEAN JACK JAY JOHN KENT LEE LYNN MARY PAUL ROSS RYAN '
  || 'TAFT TROY YALE YORK', ' '));

-- Words that stay small inside a name.
CREATE OR REPLACE MACRO gtfs_vf_small_words() AS (['and', 'at', 'for', 'from', 'of', 'the', 'to', 'via']);

-- Each text reported as mixed_case_recommended_field with its mixed-case form, the way the feed writes its other names.
-- A word is written as its mixed-case names write it most often ("JFK", "de"), else with a capital first letter.
-- Ordinals after a digit and letters after an apostrophe are small ("5th", "John's"), compass points and Roman numerals
-- capitals. A word of up to four capitals is an acronym and stays when no ordinary word of the text is in capitals and
-- either the text has small words ("KFKI étterem") or the feed most names in mixed case. Small words next to capitals
-- are small on purpose and stay.
-- A text gets no fix when a word that no mixed-case name has can be written in two ways: a short one that is not in the
-- list above ("US", "DE"), a letter that is a word in some languages ("PLACE D'ITALIE", "CALLE 5 Y 10"), a state after a
-- comma ("HARTFORD, CT"), "MACDONALD", one in letters other than Latin ones, whose capitals can hide accents, or any word
-- in a feed that writes names as sentences ("Keleti pályaudvar"): it could be a name or not.
-- Any other word of five letters or more is written as a word, also a name with a capital inside ("LASALLE") or a long
-- acronym ("SEPTA"): this is the likeliest spelling, not the only one. A row that cannot be read can hold another one,
-- so no text is recased until every row with a name can.
CREATE OR REPLACE MACRO gtfs_vf_recased() AS TABLE
WITH reported AS (
  SELECT DISTINCT n.notice->>'$.fieldValue' AS value
  FROM gtfs_validation_notices n WHERE n.code = 'mixed_case_recommended_field'
    AND gtfs_validation_parsed(['stops.txt', 'pathways.txt', 'routes.txt', 'trips.txt'])
),
names AS (
  SELECT value, regexp_matches(value, gtfs_vf_mixed_word()) AS mixed FROM (
    SELECT stop_name AS value FROM gtfs_v_stops
    UNION SELECT signposted_as FROM gtfs_v_pathways
    UNION SELECT reversed_signposted_as FROM gtfs_v_pathways
    UNION SELECT route_short_name FROM gtfs_v_routes
    UNION SELECT route_long_name FROM gtfs_v_routes
    UNION SELECT route_desc FROM gtfs_v_routes
    UNION SELECT trip_headsign FROM gtfs_v_trips
    UNION SELECT trip_short_name FROM gtfs_v_trips
  ) WHERE EXISTS (SELECT 1 FROM reported) AND regexp_matches(value, '\p{L}{2}')
),
-- Not those of a name that is partly in capitals, such as "McDONALD AV/CHURCH AV" or "KINGS HWY/E 35 St". One long word
-- in capitals next to ordinary ones is an acronym: "SEPTA Regional Rail".
words AS (
  SELECT word, i = 1 AS starts, count(*) AS uses
  FROM (SELECT unnest(cut) AS word, unnest(range(1, len(cut) + 1)) AS i
        FROM (SELECT value, regexp_extract_all(value, '[0-9]*\p{L}+') AS cut FROM names WHERE mixed)
        WHERE NOT regexp_matches(value, '\p{Lu}{5}')
           OR (len(list_filter(cut, lambda w: regexp_matches(w, '\p{Lu}{2}'))) = 1
               AND len(list_filter(cut, lambda w: regexp_full_match(w, '\p{Lu}{5,}'))) = 1
               AND len(list_filter(cut, lambda w: regexp_full_match(w, '\p{Lu}\p{Ll}+'))) > 0))
  -- The end of a number is no word: "1st" does not say how "ST" is written.
  WHERE regexp_full_match(word, '\p{L}+')
  GROUP BY word, starts
),
style AS (
  SELECT (SELECT count(*) FILTER (WHERE mixed) * 2 > count(*) FROM names) AS mixed,
    -- More than a quarter of the long words inside its names are small (1% in English feeds, 65% in Budapest's).
    coalesce(4 * sum(uses) FILTER (WHERE word = lower(word)) > sum(uses), false) AS sentences
  FROM words WHERE NOT starts AND length(word) > 3
),
-- The most used spelling; of two, the one with fewer capitals.
spelling AS (
  SELECT lower(word) AS k, starts,
    arg_max(word, {'uses': uses, 'small': length(regexp_replace(word, '\p{Lu}', '', 'g')), 'word': word}) AS word
  FROM words GROUP BY k, starts
),
-- The text cut into words and what is between them, in turns.
parts AS (
  SELECT value, i, part, before, after, lower(part) AS k, regexp_matches(value, '\p{Lu}{2}') AS has_capitals, has_small,
    i > 2 AND regexp_matches(upper(cut[i - 2]), '^AVE?(NUE)?$') AS on_avenue,
    list_contains(gtfs_vf_short_words(), upper(part)) AS is_short_word,
    i = 1 OR (i = 2 AND NOT regexp_matches(before, '[0-9]')) AS starts
  FROM (SELECT value, cut, i, cut[i] AS part, CASE WHEN i > 1 THEN cut[i - 1] ELSE '' END AS before,
          coalesce(cut[i + 1], '') AS after,
          len(list_filter(cut, lambda w: regexp_full_match(w, '\p{Ll}{2,}')
                                         AND NOT list_contains(gtfs_vf_small_words(), w))) > 0 AS has_small
        FROM (SELECT value, cut, unnest(range(1, len(cut) + 1)) AS i
              FROM (SELECT value, regexp_extract_all(value, '\p{L}+|[^\p{L}]+') AS cut FROM reported)))
),
spelled AS (
  SELECT p.*, y.mixed, y.sentences, coalesce(s.word, CASE WHEN p.starts OR NOT y.sentences THEN o.word END) AS word
  FROM parts p CROSS JOIN style y
  LEFT JOIN spelling s ON s.k = p.k AND s.starts = p.starts
  LEFT JOIN spelling o ON o.k = p.k AND o.starts <> p.starts
),
-- shouts: an ordinary word of the text is in capitals, so capitals do not mark an acronym there.
heard AS (
  SELECT *, coalesce(bool_or(regexp_full_match(part, '\p{Lu}{2,}')
                             AND (length(part) > 4 OR is_short_word OR coalesce(word <> part, false)))
                       OVER (PARTITION BY value), false) AS shouts
  FROM spelled
),
recased AS (
  SELECT value, i, CASE
      WHEN NOT regexp_matches(part, '^\p{L}') THEN part
      WHEN regexp_matches(before, '[0-9]$') AND k IN ('st', 'nd', 'rd', 'th', 'er', 'ere', 'ère', 'eme', 'ème') THEN k
      WHEN NOT starts AND before IN (chr(39), chr(8217)) AND length(part) <= 2 THEN k
      WHEN NOT starts AND part = k AND (has_capitals OR sentences) THEN part
      -- d' and l' (French, Italian), "y" (Spanish) and "e" (Portuguese, Italian) or an initial, "Avenue Y", "E 5th St":
      -- only a small one in the feed's other names tells, a capital there can be the initial.
      WHEN NOT starts AND part <> k AND after <> '' AND word IS DISTINCT FROM k
           AND ((k IN ('d', 'l') AND after IN (chr(39), chr(8217)))
                OR (k = 'y' AND regexp_full_match(before || after, '[\s0-9]+') AND NOT on_avenue)
                OR (k = 'e' AND regexp_full_match(before || after, '\s+') AND NOT on_avenue)) THEN NULL
      WHEN word IS NOT NULL THEN CASE WHEN starts THEN upper(word[1]) || word[2:] ELSE word END
      WHEN length(part) > 1 AND regexp_full_match(upper(part), 'N[EW]|S[EW]|X{0,3}(IX|IV|V?I{0,3})') THEN upper(part)
      WHEN length(part) = 1 AND (starts OR part <> k) THEN upper(part)
      WHEN NOT starts AND list_contains(gtfs_vf_small_words(), k) THEN k
      WHEN length(part) BETWEEN 2 AND 4 AND part <> k AND part = upper(part) AND NOT is_short_word
           AND (mixed OR has_small) AND NOT shouts THEN part
      -- "O'HARE" has no acronym after the apostrophe.
      WHEN (length(part) <= 4 AND NOT is_short_word AND NOT (before IN (chr(39), chr(8217)) AND NOT starts))
           OR (length(part) = 2 AND regexp_matches(before, ',\s*$')) OR regexp_full_match(k, 'mac.{4,}')
           OR NOT regexp_full_match(part, '\p{Latin}+') OR (sentences AND NOT starts) THEN NULL
      WHEN regexp_full_match(k, 'mc.{3,}') THEN 'Mc' || upper(part[3]) || lower(part[4:])
      ELSE upper(part[1]) || lower(part[2:]) END AS new_part
  FROM heard
)
SELECT value, string_agg(new_part, '' ORDER BY i) AS new_value FROM recased
GROUP BY value
HAVING count(*) = count(new_part) AND regexp_matches(string_agg(new_part, '' ORDER BY i), gtfs_vf_mixed_word());

-- route_long_name_contains_short_name's own test.
CREATE OR REPLACE MACRO gtfs_vf_repeats_name(long_name, short_name) AS (
  starts_with(lower(long_name), lower(short_name))
  AND (length(long_name) = length(short_name)
       OR regexp_full_match(substr(long_name, length(short_name) + 1),
                            '[ \t\n\x0B\f\r]?[ \t\n\x0B\f\r\-()][^\n\r\x{85}\x{2028}\x{2029}]*'))
);
-- What follows the first `skip` chars of a name, without the separator before it or the parentheses around it.
CREATE OR REPLACE MACRO gtfs_vf_name_after(name, skip) AS (
  regexp_replace(regexp_replace(substr(name, skip + 1), '^[ \t\n\x0B\f\r\-:|/\x{2013}\x{2014}]+', ''),
                 '^\(([^()]*)\)$', '\1')
);

-- Whether the short name is put before the long name and not a word of it: a sign is between them ("Q - Main Street",
-- "Q (Main Street)"), or it has a digit ("12 Main Street") and is not the number of the street ("5 Avenue Local"). In
-- "Red Line" and "Event Shuttle" it is a word of the name.
CREATE OR REPLACE MACRO gtfs_vf_puts_before(long_name, short_name) AS (
  regexp_matches(substr(long_name, length(short_name) + 1), '^(\s*\(|\s+[\-:|/\x{2013}\x{2014}]+\s|\s*$)')
  OR (regexp_matches(short_name, '[0-9]')
      AND NOT (regexp_full_match(short_name, '[0-9]+')
               AND regexp_matches(lower(substr(long_name, length(short_name) + 1)),
                                  '^\s*(ave?|avenue|str?|street|rd|road|pl|place|miles?)\b')))
);
-- Whether mixed_case_recommended_field accepts a name: a fix must not trade one warning for another.
CREATE OR REPLACE MACRO gtfs_vf_is_mixed(name) AS (
  regexp_matches(name, gtfs_vf_mixed_word()) OR NOT regexp_matches(name, '\p{L}{2}')
  OR regexp_full_match(name, '\p{Lu}+')
);

-- Fixes of names, which use the mixed-case form of a name when it is reported too.
CREATE OR REPLACE MACRO gtfs_vf_names() AS TABLE
WITH recased AS MATERIALIZED (SELECT value, new_value FROM gtfs_vf_recased()),
routes AS (
  SELECT n.code, n.notice, r.csv_row_number, r.route_short_name AS short_name, r.route_long_name AS long_name,
    r.route_desc, coalesce(s.new_value, r.route_short_name) AS new_short, coalesce(l.new_value, r.route_long_name) AS new_long,
    -- A long name repeats a short name that is too long: the short one goes, no text is lost.
    length(r.route_short_name) > 12 AS too_long,
    r.route_long_name IS NOT NULL AND gtfs_vf_repeats_name(r.route_long_name, r.route_short_name) AS repeats
  FROM gtfs_validation_notices n
  JOIN gtfs_v_routes r ON r.csv_row_number = n.csv_row_number
  LEFT JOIN recased s ON s.value = r.route_short_name
  LEFT JOIN recased l ON l.value = r.route_long_name
  WHERE n.code IN ('route_long_name_contains_short_name', 'route_short_name_too_long')
),
shortened AS (
  SELECT * FROM (SELECT r.*, gtfs_vf_name_after(r.new_long, length(r.short_name)) AS rest
                 FROM routes r WHERE r.repeats AND NOT r.too_long)
  WHERE gtfs_vf_puts_before(long_name, short_name)
    AND (rest = '' OR (NOT gtfs_vf_repeats_name(rest, short_name) AND NOT regexp_matches(rest, '^[)\]]')
                       -- "Line" alone, left of "1 Line", is no name.
                       AND NOT regexp_full_match(lower(rest), '(line|train|bus|tram|metro|rail|ferry|route|service|'
                                                              || 'shuttle|express|local|limited|rapid|night|school|'
                                                              || 'linie|ligne|l[ií]nea|linha|lijn)')))
),
-- Trips without a headsign and the stops they serve, named as riders know them: by their station.
trips AS (
  SELECT n.code, n.notice, t.csv_row_number, t.trip_id, t.route_id
  FROM gtfs_validation_notices n JOIN gtfs_v_trips t ON t.csv_row_number = n.csv_row_number
  WHERE n.code = 'missing_recommended_field' AND n.filename = 'trips.txt'
    AND (n.notice->>'$.fieldName') = 'trip_headsign'
    AND gtfs_validation_parsed(['trips.txt', 'stop_times.txt', 'stops.txt'])
    AND gtfs_vf_rows_known(t.trip_id, 'trips.txt', 'stop_times.txt')
),
calls AS (
  SELECT s.trip_id, s.stop_id, s.stop_headsign, gtfs_vr_stoptimes_order_key(s.stop_sequence, s.csv_row_number) AS k
  FROM gtfs_v_stop_times s WHERE s.trip_id IN (SELECT trip_id FROM trips)
),
-- The first row of each stop_id, as the validator takes it. is_clear: it is the only one.
stops AS (
  SELECT f.stop_id, f.parent_station, nullif(f.stop_name, '') AS stop_name, n.is_clear
  FROM gtfs_vr_stops_first() f
  JOIN (SELECT stop_id, count(*) = 1 AS is_clear FROM gtfs_v_stops GROUP BY stop_id) n ON n.stop_id = f.stop_id
),
-- place and name are NULL when the station is not known.
stop_names AS (
  SELECT s.stop_id, s.stop_name AS own_name,
    s.is_clear AND (s.parent_station IS NULL OR p.stop_id IS NOT NULL) AS has_place,
    CASE WHEN has_place THEN coalesce(p.stop_id, s.stop_id) END AS place,
    CASE WHEN has_place AND coalesce(p.is_clear, true) THEN coalesce(c.new_value, p.stop_name, s.stop_name) END AS name
  FROM stops s
  LEFT JOIN stops p ON p.stop_id = s.parent_station AND s.is_clear
  LEFT JOIN recased c ON c.value = coalesce(p.stop_name, s.stop_name)
),
-- Where each trip goes, as the feed says it best: the headsign all of its stops show (the last one can have none), else
-- the headsign of the route's other trips that make the same stops in the same direction, else the name of its last
-- stop, unless an earlier stop has it too (or no name that is known) or the route's other trips that end there, or at
-- another stop of that name, show something else: a loop, or an express. Two headsigns are no answer.
-- What another trip shows is its headsign, or without one that of its stops, as the fix of its own row leaves it. So a
-- trip that gets a headsign gets the same one after the others are fixed.
last_calls AS (
  SELECT trip_id, max(k) AS k, arg_max({'id': stop_id}, k).id AS stop_id, nullif(max(stop_headsign), '') AS shown,
    min(stop_headsign) = max(stop_headsign)
      AND coalesce(min(k) FILTER (WHERE stop_headsign IS NULL) = max(k), true) AS is_one
  FROM calls GROUP BY trip_id
),
-- What each trip shows, on the routes where a trip and its stops show nothing. is_one: not two headsigns.
shows AS (
  SELECT t.csv_row_number, t.trip_id, t.route_id, t.direction_id,
    CASE WHEN t.trip_headsign <> '' THEN coalesce(h.new_value, t.trip_headsign) ELSE l.shown END AS headsign,
    CASE WHEN t.trip_headsign <> '' THEN true ELSE l.is_one END AS is_one
  FROM gtfs_v_trips t LEFT JOIN last_calls l ON l.trip_id = t.trip_id LEFT JOIN recased h ON h.value = t.trip_headsign
  WHERE t.route_id IN (SELECT x.route_id FROM trips x JOIN last_calls l ON l.trip_id = x.trip_id WHERE l.shown IS NULL)
),
-- The stops of these trips, by station, when one of the route shows something. is_known: all of them are stops (a flex
-- zone is none). is_clear: the station of each stop is known. The list is sorted last: see gtfs_vr_stoptimes_order_key.
paths AS (
  SELECT t.csv_row_number, t.route_id, t.direction_id, t.headsign, t.is_one,
    list_transform(list_sort(list({'k': gtfs_vr_stoptimes_order_key(s.stop_sequence, s.csv_row_number),
                                   'place': coalesce(n.place, s.stop_id)})), lambda x: x.place) AS places,
    arg_max({'name': n.name}, gtfs_vr_stoptimes_order_key(s.stop_sequence, s.csv_row_number)).name AS end_name,
    count(s.stop_id) = count(*) AS is_known, count(s.stop_id) = count(n.place) AS is_clear
  FROM shows t JOIN gtfs_v_stop_times s ON s.trip_id = t.trip_id
  LEFT JOIN stop_names n ON n.stop_id = s.stop_id
  WHERE t.route_id IN (SELECT route_id FROM shows WHERE headsign IS NOT NULL)
  GROUP BY t.csv_row_number, t.route_id, t.direction_id, t.headsign, t.is_one
),
-- Routes where another trip can show something else: one that can be of the route, one with two rows, or one whose
-- stop times or stations are not all known.
unclear AS (
  SELECT t.route_id FROM gtfs_v_trips t
  WHERE t.route_id IN (SELECT route_id FROM trips)
    AND NOT (gtfs_vf_rows_known(t.route_id, 'routes.txt', 'trips.txt')
             AND gtfs_vf_rows_known(t.trip_id, 'trips.txt', 'stop_times.txt'))
  UNION SELECT route_id FROM paths WHERE headsign IS NOT NULL AND NOT is_clear
),
same_way AS (
  SELECT route_id, direction_id, places, min(headsign) AS name,
    bool_and(is_one) AND min(headsign) = max(headsign) AS is_one
  FROM paths WHERE headsign IS NOT NULL AND is_known GROUP BY route_id, direction_id, places
),
-- Whether all the route's trips that end at the last stop of a trip, or at another stop of its name, show that name.
same_end AS (
  SELECT x.route_id, x.stop_id, bool_and(e.is_one AND gtfs_validation_equals_ignore_case(e.headsign, n.name)) AS agrees
  FROM (SELECT DISTINCT t.route_id, l.stop_id FROM trips t JOIN last_calls l ON l.trip_id = t.trip_id) x
  JOIN stop_names n ON n.stop_id = x.stop_id
  JOIN (SELECT DISTINCT route_id, places[-1] AS place, end_name, headsign, is_one FROM paths
        WHERE headsign IS NOT NULL) e
    ON e.route_id = x.route_id AND (e.place = n.place OR gtfs_validation_equals_ignore_case(e.end_name, n.name))
  GROUP BY x.route_id, x.stop_id
),
named AS (
  SELECT t.csv_row_number, t.trip_id, l.k,
    CASE WHEN l.shown IS NOT NULL THEN 1 WHEN w.name IS NOT NULL THEN 2 ELSE 3 END AS source,
    CASE WHEN l.shown IS NOT NULL THEN CASE WHEN l.is_one THEN l.shown END
         WHEN t.route_id IN (SELECT route_id FROM unclear) THEN NULL
         WHEN w.name IS NOT NULL THEN CASE WHEN w.is_one THEN w.name END
         WHEN coalesce(e.agrees, true) THEN n.name END AS name
  FROM trips t JOIN last_calls l ON l.trip_id = t.trip_id
  LEFT JOIN stop_names n ON n.stop_id = l.stop_id
  LEFT JOIN paths p ON p.csv_row_number = t.csv_row_number AND p.is_known
  LEFT JOIN same_way w ON w.route_id = p.route_id AND w.direction_id IS NOT DISTINCT FROM p.direction_id
    AND w.places = p.places
  LEFT JOIN same_end e ON e.route_id = t.route_id AND e.stop_id = l.stop_id
),
destinations AS (
  SELECT d.csv_row_number, d.source, d.name FROM named d
  WHERE d.name IS NOT NULL AND gtfs_vf_is_mixed(d.name)
    AND NOT (d.source = 3
             AND EXISTS (SELECT 1 FROM calls c LEFT JOIN stop_names e ON e.stop_id = c.stop_id
                         WHERE c.trip_id = d.trip_id AND c.k < d.k
                           AND (e.name IS NULL OR gtfs_validation_equals_ignore_case(e.name, d.name)
                                OR gtfs_validation_equals_ignore_case(e.own_name, d.name))))
)
SELECT n.code, n.notice, n.filename, n.csv_row_number, 'update' AS action, n.notice->>'$.fieldName' AS field,
  c.value AS old_value, c.new_value, 'Write the text in mixed case. This is its likeliest spelling: check it.' AS description
FROM gtfs_validation_notices n JOIN recased c ON c.value = (n.notice->>'$.fieldValue')
WHERE n.code = 'mixed_case_recommended_field'
UNION ALL
SELECT code, notice, 'routes.txt', csv_row_number, 'update', 'route_long_name', long_name, nullif(rest, ''),
  'Remove the short name from the long name.'
FROM shortened
UNION ALL
SELECT code, notice, 'routes.txt', csv_row_number, 'update', 'route_desc', route_desc, NULL,
  'Empty the description, which repeats the new long name.'
FROM shortened WHERE gtfs_validation_equals_ignore_case(route_desc, rest)
UNION ALL
SELECT code, notice, 'routes.txt', csv_row_number, 'update', 'route_long_name', NULL, new_short,
  'Move the text to the long name, which is empty.'
FROM routes WHERE too_long AND long_name IS NULL
UNION ALL
SELECT code, notice, 'routes.txt', csv_row_number, 'update', 'route_short_name', short_name, NULL,
  CASE WHEN repeats THEN 'Empty the short name, which the long name repeats.'
       ELSE 'Empty the short name, now the long name.' END
FROM routes WHERE too_long AND (repeats OR long_name IS NULL)
UNION ALL
-- A platform: riders know it by its station. An entrance has a name of its own.
SELECT n.code, n.notice, 'stops.txt', s.csv_row_number, 'update', 'stop_name', NULL,
  coalesce(c.new_value, p.stop_name), 'Use the name of the parent station.'
FROM gtfs_validation_notices n
JOIN gtfs_v_stops s ON s.csv_row_number = n.csv_row_number
JOIN stops p ON p.stop_id = s.parent_station AND p.is_clear
LEFT JOIN recased c ON c.value = p.stop_name
WHERE n.code = 'missing_stop_name' AND p.stop_name IS NOT NULL AND coalesce(s.location_type, 0) = 0
  AND gtfs_validation_parsed(['stops.txt'])
UNION ALL
SELECT t.code, t.notice, 'trips.txt', t.csv_row_number, 'update', 'trip_headsign', NULL, d.name,
  CASE d.source WHEN 1 THEN 'Use the headsign its stops show.'
                WHEN 2 THEN 'Use the headsign of the route''s other trips with the same stops.'
                ELSE 'Use the name of the last stop.' END
FROM trips t JOIN destinations d ON d.csv_row_number = t.csv_row_number;

-- ---------------------------------------------------------------- stops, routes and pathways

-- One value GTFS does not allow, or that repeats another, in the row of the notice.
CREATE OR REPLACE MACRO gtfs_vf_rows() AS TABLE
WITH windowed AS (
  SELECT DISTINCT n.code, n.notice, r.route_id, r.csv_row_number, r.continuous_pickup, r.continuous_drop_off
  FROM gtfs_validation_notices n
  JOIN gtfs_v_routes r ON r.csv_row_number = TRY_CAST(n.notice->>'$.routeCsvRowNumber' AS BIGINT)
  WHERE n.code = 'forbidden_continuous_pickup_drop_off'
),
-- Routes with a stop time that has no window and takes a value from the route, which it would lose, or can have one.
needed AS (
  SELECT t.route_id FROM gtfs_v_trips t JOIN gtfs_v_stop_times s ON s.trip_id = t.trip_id
  WHERE t.route_id IN (SELECT route_id FROM windowed)
    AND s.start_pickup_drop_off_window IS NULL AND s.end_pickup_drop_off_window IS NULL
    AND (s.continuous_pickup IS NULL OR s.continuous_drop_off IS NULL)
  UNION
  SELECT t.route_id FROM gtfs_v_trips t
  WHERE t.route_id IN (SELECT route_id FROM windowed)
    AND NOT (gtfs_vf_rows_known(t.route_id, 'routes.txt', 'trips.txt')
             AND gtfs_vf_rows_known(t.trip_id, 'trips.txt', 'stop_times.txt'))
)
SELECT n.code, n.notice, 'routes.txt' AS filename, r.csv_row_number, 'update' AS action, 'route_desc' AS field,
  r.route_desc AS old_value, NULL::VARCHAR AS new_value, 'Empty the description that repeats the name.' AS description
FROM gtfs_validation_notices n JOIN gtfs_v_routes r ON r.csv_row_number = n.csv_row_number
WHERE n.code = 'same_name_and_description_for_route'
UNION ALL
SELECT n.code, n.notice, 'stops.txt', s.csv_row_number, 'update', 'stop_desc', s.stop_desc, NULL,
  'Empty the description that repeats the name.'
FROM gtfs_validation_notices n JOIN gtfs_v_stops s ON s.csv_row_number = n.csv_row_number
WHERE n.code = 'same_name_and_description_for_stop'
UNION ALL
SELECT n.code, n.notice, 'stops.txt', s.csv_row_number, 'update', 'stop_url', s.stop_url, NULL,
  'Empty the stop URL that repeats the route URL.'
FROM gtfs_validation_notices n
JOIN gtfs_v_stops s ON s.csv_row_number = TRY_CAST(n.notice->>'$.stopCsvRowNumber' AS BIGINT)
WHERE n.code = 'same_stop_and_route_url'
  AND (n.notice->>'$.routeId') NOT IN (SELECT r.id FROM gtfs_vf_shared_ids('route_id') r)
UNION ALL
SELECT n.code, n.notice, 'routes.txt', r.csv_row_number, 'update', 'route_text_color',
  substr(gtfs_validation_color_text(r.route_text_color), 2),
  CASE WHEN gtfs_vr_routescal_luma(r.route_color) >= 128 THEN '000000' ELSE 'FFFFFF' END,
  'Use the text color that contrasts most with the route color.'
FROM gtfs_validation_notices n JOIN gtfs_v_routes r ON r.csv_row_number = n.csv_row_number
WHERE n.code = 'route_color_contrast'
UNION ALL
SELECT r.code, r.notice, 'routes.txt', r.csv_row_number, 'update', f.field, f.value::VARCHAR, NULL,
  'Empty the value: the stops of the route have pickup or drop-off windows.'
FROM windowed r,
LATERAL (VALUES ('continuous_pickup', r.continuous_pickup),
                ('continuous_drop_off', r.continuous_drop_off)) f(field, value)
WHERE gtfs_vr_stoptimes_is_continuous(coalesce(f.value, 1)) AND r.route_id NOT IN (SELECT route_id FROM needed)
UNION ALL
-- A station that other locations are in and no trip stops at. Any other could be a platform or entrance marked as one.
SELECT n.code, n.notice, 'stops.txt', s.csv_row_number, 'update', 'parent_station', s.parent_station, NULL,
  'Empty the parent station: a station cannot have one.'
FROM gtfs_validation_notices n JOIN gtfs_v_stops s ON s.csv_row_number = n.csv_row_number
WHERE n.code = 'station_with_parent_station'
  AND EXISTS (SELECT 1 FROM gtfs_v_stops c WHERE c.parent_station = s.stop_id AND c.location_type IS DISTINCT FROM 4
                AND c.stop_id NOT IN (SELECT d.id FROM gtfs_vf_shared_ids('stop_id') d))
  AND NOT EXISTS (SELECT 1 FROM gtfs_v_stop_times t WHERE t.stop_id = s.stop_id)
  AND gtfs_vf_rows_known(s.stop_id, 'stops.txt', 'stop_times.txt')
UNION ALL
SELECT n.code, n.notice, 'stops.txt', s.csv_row_number, 'update', 'stop_access', s.stop_access::VARCHAR, NULL,
  'Empty the stop access, which only a stop in a station can have.'
FROM gtfs_validation_notices n JOIN gtfs_v_stops s ON s.csv_row_number = n.csv_row_number
WHERE n.code IN ('stop_access_specified_for_stop_with_no_parent_station', 'stop_access_specified_for_incorrect_location')
UNION ALL
-- The parent is a station when only its children say what it is: no trip stops there, no pathway leads there and it has
-- no parent itself.
SELECT n.code, n.notice, 'stops.txt', p.csv_row_number, 'update', 'location_type', p.location_type::VARCHAR, '1',
  'Mark ' || p.stop_id || ' as a station: it is the parent of this location.'
FROM gtfs_validation_notices n
JOIN gtfs_v_stops p ON p.csv_row_number = TRY_CAST(n.notice->>'$.parentCsvRowNumber' AS BIGINT)
WHERE n.code = 'wrong_parent_location_type' AND TRY_CAST(n.notice->>'$.expectedLocationType' AS INTEGER) = 1
  AND coalesce(p.location_type, 0) = 0 AND p.parent_station IS NULL
  AND (n.notice->>'$.stopId') NOT IN (SELECT d.id FROM gtfs_vf_shared_ids('stop_id') d)
  AND NOT EXISTS (SELECT 1 FROM gtfs_v_stops c
                  WHERE c.location_type = 4
                    AND (c.parent_station = p.stop_id
                         OR (gtfs_vf_loose_id(c.parent_station) = gtfs_vf_loose_id(p.stop_id)
                             AND c.parent_station NOT IN (SELECT o.stop_id FROM gtfs_v_stops o))))
  AND NOT EXISTS (SELECT 1 FROM gtfs_v_stop_times t WHERE t.stop_id = p.stop_id)
  AND NOT EXISTS (SELECT 1 FROM gtfs_v_pathways w WHERE p.stop_id IN (w.from_stop_id, w.to_stop_id))
  AND gtfs_vf_rows_known(p.stop_id, 'stops.txt', 'stop_times.txt')
  AND gtfs_vf_rows_known(p.stop_id, 'stops.txt', 'pathways.txt')
UNION ALL
SELECT n.code, n.notice, 'pathways.txt', p.csv_row_number, 'update', 'max_slope', p.max_slope::VARCHAR, NULL,
  'Empty the slope, which only walkways and moving sidewalks have.'
FROM gtfs_validation_notices n JOIN gtfs_v_pathways p ON p.csv_row_number = n.csv_row_number
WHERE n.code = 'irrelevant_max_slope_set_for_pathway_mode';

-- bidirectional_exit_gate: one-way, when the gate leads out as it is written and riders have another way in. It leads
-- out when its end gets to an entrance without a gate and its start does not, or when its start is a platform or its end
-- the entrance. Written the other way round, the ends would have to be swapped too. A pathway with two rows, or a stop
-- with two that a pathway leads to, can be a way in or out in one of them only.
CREATE OR REPLACE MACRO gtfs_vf_exit_gates() AS TABLE
WITH RECURSIVE gates AS (
  SELECT n.code, n.notice, p.csv_row_number, p.from_stop_id, p.to_stop_id
  FROM gtfs_validation_notices n JOIN gtfs_v_pathways p ON p.csv_row_number = n.csv_row_number
  WHERE n.code = 'bidirectional_exit_gate' AND gtfs_validation_parsed(['stops.txt', 'pathways.txt'])
    AND NOT EXISTS (SELECT 1 FROM gtfs_vf_shared_ids('pathway_id'))
    AND NOT EXISTS (SELECT 1 FROM gtfs_v_pathways w JOIN gtfs_vf_shared_ids('stop_id') d
                    ON d.id IN (w.from_stop_id, w.to_stop_id))
),
-- The ways through the stations once every exit gate is one-way.
ways AS (
  SELECT from_stop_id AS a, to_stop_id AS b, coalesce(pathway_mode IN (6, 7), false) AS is_gate FROM gtfs_v_pathways
  UNION ALL
  SELECT to_stop_id, from_stop_id, coalesce(pathway_mode = 6, false) FROM gtfs_v_pathways
  WHERE is_bidirectional = 1 AND pathway_mode IS DISTINCT FROM 7
),
outside(id) AS (
  SELECT stop_id FROM gtfs_v_stops WHERE location_type = 2 AND stop_id IS NOT NULL AND EXISTS (SELECT 1 FROM gates)
  UNION
  SELECT w.a FROM outside o JOIN ways w ON w.b = o.id WHERE NOT w.is_gate AND w.a IS NOT NULL
),
entered(id) AS (
  SELECT stop_id FROM gtfs_v_stops WHERE location_type = 2 AND stop_id IS NOT NULL AND EXISTS (SELECT 1 FROM gates)
  UNION
  SELECT w.b FROM entered e JOIN ways w ON w.a = e.id WHERE w.b IS NOT NULL
)
SELECT g.code, g.notice, 'pathways.txt' AS filename, g.csv_row_number, 'update' AS action, 'is_bidirectional' AS field,
  '1' AS old_value, '0' AS new_value, 'Make the exit gate one-way.' AS description
FROM gates g
JOIN gtfs_vr_stops_first() f ON f.stop_id = g.from_stop_id
JOIN gtfs_vr_stops_first() t ON t.stop_id = g.to_stop_id
WHERE f.location_type IS DISTINCT FROM 2 AND coalesce(t.location_type, 0) NOT IN (0, 4)
  AND g.to_stop_id IN (SELECT id FROM outside) AND g.from_stop_id IN (SELECT id FROM entered)
  AND (coalesce(f.location_type, 0) IN (0, 4) OR t.location_type = 2
       -- Unless a pathway leads to or from a stop that is not there: it can be the way out.
       OR (g.from_stop_id NOT IN (SELECT id FROM outside)
           AND NOT EXISTS (SELECT 1 FROM gtfs_validation_notices
                           WHERE code = 'foreign_key_violation' AND filename = 'pathways.txt')));

-- ---------------------------------------------------------------- stop times

-- Times and timepoint of one stop time. A stop time with a pickup or drop-off window cannot have times, so every fix
-- there empties them, when it is a zone or riders book it by phone: else the window could be what is wrong. Elsewhere a
-- missing arrival or departure is the other one.
CREATE OR REPLACE MACRO gtfs_vf_stop_times() AS TABLE
WITH x AS (
  SELECT n.code, n.notice, s.csv_row_number, s.arrival_time AS a, s.departure_time AS d, s.timepoint AS tp,
    s.start_pickup_drop_off_window IS NOT NULL OR s.end_pickup_drop_off_window IS NOT NULL AS has_window
  FROM gtfs_validation_notices n JOIN gtfs_v_stop_times s ON s.csv_row_number = n.csv_row_number
  WHERE n.code IN ('forbidden_arrival_or_departure_time', 'stop_time_with_only_arrival_or_departure_time',
                   'missing_trip_edge', 'stop_time_timepoint_without_times', 'missing_timepoint_value')
    AND NOT (has_window AND (a IS NOT NULL OR d IS NOT NULL)
             AND s.stop_id IS NOT NULL AND s.pickup_type IS DISTINCT FROM 2 AND s.drop_off_type IS DISTINCT FROM 2)
    AND NOT (n.code = 'missing_trip_edge' AND a IS NULL AND d IS NULL)
),
e AS (
  SELECT x.code, x.notice, x.csv_row_number, f.field, f.old_value, f.new_value, f.description
  FROM x, LATERAL (VALUES
    ('arrival_time', gtfs_validation_time_text(x.a),
     CASE WHEN NOT x.has_window THEN gtfs_validation_time_text(coalesce(x.a, x.d)) END,
     CASE WHEN x.has_window THEN 'Empty the time: the stop has a pickup or drop-off window.'
          ELSE 'Use the departure time.' END),
    ('departure_time', gtfs_validation_time_text(x.d),
     CASE WHEN NOT x.has_window THEN gtfs_validation_time_text(coalesce(x.d, x.a)) END,
     CASE WHEN x.has_window THEN 'Empty the time: the stop has a pickup or drop-off window.'
          ELSE 'Use the arrival time.' END),
    ('timepoint', x.tp::VARCHAR,
     CASE WHEN x.has_window OR (x.a IS NULL AND x.d IS NULL)
          THEN CASE WHEN x.tp = 1 OR x.code = 'missing_timepoint_value' THEN '0' ELSE x.tp::VARCHAR END
          WHEN x.code = 'missing_timepoint_value' THEN '1' ELSE x.tp::VARCHAR END,
     CASE WHEN x.has_window OR (x.a IS NULL AND x.d IS NULL) THEN 'Mark the times as approximate: there are none.'
          ELSE 'Mark the times as exact, as an empty value does.' END)
  ) f(field, old_value, new_value, description)
)
SELECT e.code, e.notice, 'stop_times.txt' AS filename, e.csv_row_number, 'update' AS action, e.field, e.old_value,
  e.new_value, e.description
FROM e WHERE e.old_value IS DISTINCT FROM e.new_value
UNION ALL
SELECT n.code, n.notice, 'stop_times.txt', s.csv_row_number, 'update', 'shape_dist_traveled',
  s.shape_dist_traveled::VARCHAR, NULL, 'Empty the distance, which only a stop on the shape has.'
FROM gtfs_validation_notices n JOIN gtfs_v_stop_times s ON s.csv_row_number = n.csv_row_number
WHERE n.code = 'forbidden_shape_dist_traveled'
UNION ALL
-- A window that ends more than 12 hours before it starts ends the next day.
SELECT n.code, n.notice, 'stop_times.txt', s.csv_row_number, 'update', 'end_pickup_drop_off_window',
  gtfs_validation_time_text(s.end_pickup_drop_off_window),
  gtfs_validation_time_text(s.end_pickup_drop_off_window + 86400), 'Count the hours after midnight on from 24.'
FROM gtfs_validation_notices n JOIN gtfs_v_stop_times s ON s.csv_row_number = n.csv_row_number
WHERE n.code = 'invalid_pickup_drop_off_window'
  AND s.start_pickup_drop_off_window - s.end_pickup_drop_off_window > 43200;

-- Times that go back within a trip. A step back of more than 12 hours is midnight: that time and every later one of
-- the trip gain 24 hours, when all of them are then in order and at most 12 hours apart (a longer step forward says that
-- one time is wrong). A shorter step back has no fix: an arrival after its own departure can be swapped with it, or
-- either of the two can be wrong.
CREATE OR REPLACE MACRO gtfs_vf_trip_times() AS TABLE
WITH bad AS MATERIALIZED (
  SELECT n.code, n.notice, s.trip_id, s.csv_row_number
  FROM gtfs_validation_notices n JOIN gtfs_v_stop_times s ON s.csv_row_number = n.csv_row_number
  WHERE (n.code = 'stop_time_with_arrival_before_previous_departure_time'
         OR (n.code = 'start_and_end_range_out_of_order' AND n.filename = 'stop_times.txt'))
    AND gtfs_vf_rows_known(s.trip_id, 'trips.txt', 'stop_times.txt')
),
-- Each trip's times in order; a missing arrival or departure is the other one, as in gtfs_vf_stop_times().
times AS (
  SELECT s.trip_id, s.csv_row_number, f.field, f.old_t, f.t,
    row_number() OVER w AS i, lag(f.t) OVER w AS prev_t
  FROM gtfs_v_stop_times s,
    LATERAL (VALUES ('arrival_time', 1, s.arrival_time, coalesce(s.arrival_time, s.departure_time)),
                    ('departure_time', 2, s.departure_time, coalesce(s.departure_time, s.arrival_time))) f(field, o, old_t, t)
  WHERE s.trip_id IN (SELECT trip_id FROM bad) AND f.t IS NOT NULL
  WINDOW w AS (PARTITION BY s.trip_id ORDER BY coalesce(s.stop_sequence, 0), s.csv_row_number, f.o)
),
days AS (
  SELECT t.*, sum(CASE WHEN t.prev_t - t.t > 43200 THEN 1 ELSE 0 END)
                OVER (PARTITION BY t.trip_id ORDER BY t.i ROWS UNBOUNDED PRECEDING)::INTEGER AS day
  FROM times t
),
next_day AS (
  SELECT d.*, d.t + 86400 * d.day AS new_t,
    bool_and(d.prev_t IS NULL
             OR d.t + CASE WHEN d.prev_t - d.t > 43200 THEN 86400 ELSE 0 END - d.prev_t BETWEEN 0 AND 43200)
      OVER (PARTITION BY d.trip_id) AND max(d.day) OVER (PARTITION BY d.trip_id) > 0 AS in_order
  FROM days d
)
SELECT b.code, b.notice, 'stop_times.txt' AS filename, d.csv_row_number, 'update' AS action, d.field,
  gtfs_validation_time_text(d.old_t) AS old_value, gtfs_validation_time_text(d.new_t) AS new_value,
  'Count the hours after midnight on from 24.' AS description
FROM bad b JOIN next_day d ON d.trip_id = b.trip_id
WHERE d.in_order AND d.day > 0;

-- ---------------------------------------------------------------- calendar

-- A service that ends before it starts has no fix: its dates can be swapped or have the wrong year (December to March).
CREATE OR REPLACE MACRO gtfs_vf_calendar() AS TABLE
-- A service without a weekday runs on the days calendar_dates.txt adds, with or without its calendar row. A service with
-- a weekday stays in the file, which would be empty otherwise.
SELECT n.code, n.notice, 'calendar.txt' AS filename, c.csv_row_number, 'delete' AS action, NULL::VARCHAR AS field,
  NULL::VARCHAR AS old_value, NULL::VARCHAR AS new_value,
  'Delete the row: the service only runs on the days calendar_dates.txt adds.' AS description
FROM gtfs_validation_notices n JOIN gtfs_v_calendar c ON c.csv_row_number = n.csv_row_number
WHERE n.code = 'service_has_no_active_day_of_the_week'
  AND gtfs_validation_parsed(['calendar_dates.txt'])
  AND c.service_id NOT IN (SELECT d.id FROM gtfs_vf_shared_ids('service_id') d)
  AND EXISTS (SELECT 1 FROM gtfs_v_calendar_dates d WHERE d.service_id = c.service_id AND d.exception_type = 1)
  AND EXISTS (SELECT 1 FROM gtfs_v_calendar o
              WHERE 1 IN (o.monday, o.tuesday, o.wednesday, o.thursday, o.friday, o.saturday, o.sunday)
                AND o.service_id NOT IN (SELECT d.id FROM gtfs_vf_shared_ids('service_id') d));

-- ---------------------------------------------------------------- rows to delete

-- duplicate_key: the later row, when every value is the first row's. A file with a column GTFS does not define is left
-- alone: its values are not read, so the rows could differ there.
CREATE OR REPLACE MACRO gtfs_vf_duplicates() AS TABLE
WITH n AS (
  SELECT n.code, n.notice, n.filename, TRY_CAST(n.notice->>'$.oldCsvRowNumber' AS BIGINT) AS first_row,
    TRY_CAST(n.notice->>'$.newCsvRowNumber' AS BIGINT) AS later_row
  FROM gtfs_validation_notices n
  WHERE n.code = 'duplicate_key'
    AND NOT EXISTS (SELECT 1 FROM gtfs_validation_columns c
                    LEFT JOIN gtfs_vc_schema() s ON s.filename = c.filename AND s.column_name = c.column_name
                    WHERE c.filename = n.filename AND s.column_name IS NULL)
),
wanted AS (SELECT filename, first_row AS r FROM n UNION SELECT filename, later_row FROM n),
bodies AS (
  SELECT 'stops.txt' AS filename, t.csv_row_number AS r, to_json(t) AS body FROM gtfs_v_stops t
  WHERE t.csv_row_number IN (SELECT r FROM wanted WHERE filename = 'stops.txt')
  UNION ALL SELECT 'pathways.txt', t.csv_row_number, to_json(t) FROM gtfs_v_pathways t
  WHERE t.csv_row_number IN (SELECT r FROM wanted WHERE filename = 'pathways.txt')
  UNION ALL SELECT 'routes.txt', t.csv_row_number, to_json(t) FROM gtfs_v_routes t
  WHERE t.csv_row_number IN (SELECT r FROM wanted WHERE filename = 'routes.txt')
  UNION ALL SELECT 'trips.txt', t.csv_row_number, to_json(t) FROM gtfs_v_trips t
  WHERE t.csv_row_number IN (SELECT r FROM wanted WHERE filename = 'trips.txt')
  UNION ALL SELECT 'stop_times.txt', t.csv_row_number, to_json(t) FROM gtfs_v_stop_times t
  WHERE t.csv_row_number IN (SELECT r FROM wanted WHERE filename = 'stop_times.txt')
  UNION ALL SELECT 'shapes.txt', t.csv_row_number, to_json(t) FROM gtfs_v_shapes t
  WHERE t.csv_row_number IN (SELECT r FROM wanted WHERE filename = 'shapes.txt')
  UNION ALL SELECT 'calendar.txt', t.csv_row_number, to_json(t) FROM gtfs_v_calendar t
  WHERE t.csv_row_number IN (SELECT r FROM wanted WHERE filename = 'calendar.txt')
  UNION ALL SELECT 'calendar_dates.txt', t.csv_row_number, to_json(t) FROM gtfs_v_calendar_dates t
  WHERE t.csv_row_number IN (SELECT r FROM wanted WHERE filename = 'calendar_dates.txt')
)
SELECT n.code, n.notice, n.filename, n.later_row AS csv_row_number, 'delete' AS action, NULL::VARCHAR AS field,
  NULL::VARCHAR AS old_value, NULL::VARCHAR AS new_value,
  'Delete the row: it is the same as row ' || n.first_row || '.' AS description
FROM n JOIN bodies a ON a.filename = n.filename AND a.r = n.first_row
JOIN bodies b ON b.filename = n.filename AND b.r = n.later_row
WHERE json_merge_patch(a.body, '{"csv_row_number": null}') = json_merge_patch(b.body, '{"csv_row_number": null}');

-- Shape points to delete: the later of two points at one place and distance, while the shape keeps two points; and
-- every point of a shape no trip uses, unless the shape_id of a trip, as it is or as its fix writes it, is of no shape:
-- the trip could be the one of the unused shape.
CREATE OR REPLACE MACRO gtfs_vf_shapes() AS TABLE
WITH repeated AS (
  SELECT n.code, n.notice, n.csv_row_number, n.notice->>'$.shapeId' AS shape_id FROM gtfs_validation_notices n
  WHERE n.code = 'equal_shape_distance_same_coordinates'
    AND (n.notice->>'$.shapeId') NOT IN (SELECT d.id FROM gtfs_vf_shared_ids('shape_id') d)
),
kept AS (
  SELECT s.shape_id FROM gtfs_v_shapes s
  WHERE s.shape_id IN (SELECT shape_id FROM repeated)
    AND NOT EXISTS (SELECT 1 FROM repeated r WHERE r.csv_row_number = s.csv_row_number)
  GROUP BY s.shape_id HAVING count(*) >= 2
),
used AS (
  SELECT DISTINCT coalesce(f.new_value, t.shape_id) AS shape_id
  FROM gtfs_v_trips t
  LEFT JOIN (SELECT csv_row_number, new_value FROM gtfs_vf_references()
             WHERE filename = 'trips.txt' AND field = 'shape_id') f ON f.csv_row_number = t.csv_row_number
  WHERE t.shape_id IS NOT NULL AND EXISTS (SELECT 1 FROM gtfs_validation_notices WHERE code = 'unused_shape')
),
unused AS (
  SELECT n.code, n.notice, n.notice->>'$.shapeId' AS shape_id FROM gtfs_validation_notices n
  WHERE n.code = 'unused_shape'
    AND (n.notice->>'$.shapeId') NOT IN (SELECT shape_id FROM used)
    AND NOT EXISTS (SELECT 1 FROM used u WHERE NOT EXISTS (SELECT 1 FROM gtfs_v_shapes s WHERE s.shape_id = u.shape_id))
)
SELECT r.code, r.notice, 'shapes.txt' AS filename, r.csv_row_number, 'delete' AS action, NULL::VARCHAR AS field,
  NULL::VARCHAR AS old_value, NULL::VARCHAR AS new_value,
  'Delete the point: row ' || (r.notice->>'$.prevCsvRowNumber') || ' is at the same place and distance.' AS description
FROM repeated r WHERE r.shape_id IN (SELECT shape_id FROM kept)
UNION ALL
SELECT u.code, u.notice, 'shapes.txt', s.csv_row_number, 'delete', NULL, NULL, NULL,
  'Delete the point: no trip uses the shape.'
FROM unused u JOIN gtfs_v_shapes s ON s.shape_id = u.shape_id
WHERE EXISTS (SELECT 1 FROM gtfs_v_shapes o WHERE o.shape_id NOT IN (SELECT shape_id FROM unused));

-- Points at different places that share a distance: a run. One point of a run keeps the distance: the one nearest to
-- the stops trips have at that distance, else the first; in the first run its first point and in the last run its last
-- one, so the shape keeps its ends. The points between two that keep theirs get one by how far along the line they are.
-- The edits before, or after, the kept point of a run belong together: a code with a notice there lists all of them.
CREATE OR REPLACE MACRO gtfs_vf_shape_distances() AS TABLE
WITH bad AS MATERIALIZED (
  SELECT n.code, n.notice, n.csv_row_number, n.notice->>'$.shapeId' AS shape_id FROM gtfs_validation_notices n
  WHERE n.code IN ('equal_shape_distance_diff_coordinates',
                   'equal_shape_distance_diff_coordinates_distance_below_threshold')
    AND gtfs_validation_parsed(['trips.txt', 'stop_times.txt', 'stops.txt'])
    AND gtfs_vf_rows_known(n.notice->>'$.shapeId', 'shapes.txt', 'trips.txt')
),
steps AS (
  SELECT s.shape_id, s.csv_row_number, s.shape_dist_traveled AS d, coalesce(s.shape_pt_lat, 0) AS lat,
    coalesce(s.shape_pt_lon, 0) AS lon, row_number() OVER w AS i,
    lag(s.shape_dist_traveled) OVER w IS DISTINCT FROM s.shape_dist_traveled AS new_run,
    -- In whole micrometres: sums of them are exact, so points at one place are equally far along the line.
    CASE WHEN i = 1 THEN 0
         ELSE round(1000000 * gtfs_validation_distance_m(coalesce(s.shape_pt_lat, 0), coalesce(s.shape_pt_lon, 0),
                                                         lag(coalesce(s.shape_pt_lat, 0)) OVER w,
                                                         lag(coalesce(s.shape_pt_lon, 0)) OVER w)) END::BIGINT AS step_um
  FROM gtfs_v_shapes s
  WHERE s.shape_id IN (SELECT shape_id FROM bad)
  WINDOW w AS (PARTITION BY s.shape_id ORDER BY s.shape_pt_sequence, s.csv_row_number)
),
points AS MATERIALIZED (
  SELECT s.shape_id, s.csv_row_number, s.d, s.lat, s.lon, s.i, sum(s.step_um) OVER w AS along,
    count(*) FILTER (WHERE s.new_run OR s.i = 1) OVER w AS run
  FROM steps s WINDOW w AS (PARTITION BY s.shape_id ORDER BY s.i ROWS UNBOUNDED PRECEDING)
),
-- Materialized: joined with the runs on the distance first, every trip met the runs of every shape (four minutes for
-- Chicago's feed, now two seconds).
served AS MATERIALIZED (
  SELECT DISTINCT t.shape_id, s.shape_dist_traveled AS d, s.stop_id
  FROM gtfs_v_stop_times s JOIN gtfs_v_trips t ON t.trip_id = s.trip_id
  WHERE s.shape_dist_traveled IS NOT NULL AND t.shape_id IN (SELECT shape_id FROM bad)
),
-- Shapes with a trip whose stops are not all known, or with a stop that has two rows.
unclear AS (
  SELECT shape_id FROM served
  WHERE stop_id NOT IN (SELECT stop_id FROM gtfs_v_stops)
    OR stop_id IN (SELECT d.id FROM gtfs_vf_shared_ids('stop_id') d)
  UNION SELECT t.shape_id FROM gtfs_v_trips t
  WHERE t.shape_id IN (SELECT shape_id FROM bad) AND NOT gtfs_vf_rows_known(t.trip_id, 'trips.txt', 'stop_times.txt')
),
-- The stops at the distance of a run, once for each shape.
stops AS (
  SELECT DISTINCT r.shape_id, r.d, x.stop_lat AS lat, x.stop_lon AS lon
  FROM (SELECT shape_id, d FROM points GROUP BY shape_id, run, d HAVING count(*) > 1) r
  JOIN served s ON s.shape_id = r.shape_id AND s.d = r.d
  JOIN gtfs_vr_stops_first() x ON x.stop_id = s.stop_id
  WHERE x.stop_lat IS NOT NULL AND x.stop_lon IS NOT NULL
),
near AS (
  SELECT p.shape_id, p.i, round(avg(gtfs_validation_distance_m(p.lat, p.lon, s.lat, s.lon)), 3) AS m
  FROM points p JOIN stops s ON s.shape_id = p.shape_id AND s.d = p.d GROUP BY p.shape_id, p.i
),
kept AS (
  SELECT k.shape_id, k.run, k.i, k.d, k.along, lead(k.d) OVER w AS next_d, lead(k.along) OVER w AS next_along
  FROM (SELECT * FROM (SELECT p.*, n.m, max(p.run) OVER (PARTITION BY p.shape_id) AS last_run
                       FROM points p LEFT JOIN near n ON n.shape_id = p.shape_id AND n.i = p.i)
        QUALIFY row_number() OVER (PARTITION BY shape_id, run
          ORDER BY CASE WHEN run = 1 THEN i WHEN run = last_run THEN -i END, m, i) = 1) k
  WINDOW w AS (PARTITION BY k.shape_id ORDER BY k.run)
),
-- Each point with the last kept point up to it (d0, a0) and the next one (d1, a1).
spread AS (
  SELECT p.shape_id, p.run, p.csv_row_number, p.i, p.d, p.along, k.d AS d0, k.along AS a0, k.next_d AS d1, k.next_along AS a1,
    p.run > k.run AS before, k.i = p.i AS is_kept,
    round(d0 + (d1 - d0) * (p.along - a0) / (a1 - a0), least(6, greatest(0, 5 - floor(log10(d1 - d0))))::INTEGER) AS new_d
  FROM points p ASOF JOIN kept k ON k.shape_id = p.shape_id AND k.i <= p.i
  WHERE d1 > d0 AND a1 > a0
),
-- Not where rounding would give two points one distance.
edits AS (
  SELECT s.shape_id, s.run, s.before, s.csv_row_number, s.i + s.before::INTEGER AS pair, s.d, s.new_d, s.d0, s.d1
  FROM (SELECT * FROM spread
        WINDOW span AS (PARTITION BY shape_id, d0, a0)
        QUALIFY bool_and(is_kept OR new_d <> d OR along IN (a0, a1)) OVER span
            AND bool_and(is_kept OR before OR new_d < d1) OVER span
            AND count(DISTINCT along) OVER span = count(DISTINCT new_d) OVER span) s
  WHERE s.new_d <> s.d
),
-- `pair`: the point whose notice is about it and the point before, which the edit moves apart.
named AS (
  SELECT e.*, c.code,
    coalesce(last_value(CASE WHEN b.code = c.code THEN e.pair END IGNORE NULLS)
               OVER (PARTITION BY c.code, e.shape_id, e.run, e.before ORDER BY e.pair ROWS UNBOUNDED PRECEDING),
             min(CASE WHEN b.code = c.code THEN e.pair END) OVER (PARTITION BY c.code, e.shape_id, e.run, e.before)) AS named_pair
  FROM edits e JOIN points p ON p.shape_id = e.shape_id AND p.i = e.pair
  LEFT JOIN bad b ON b.csv_row_number = p.csv_row_number, (SELECT DISTINCT code FROM bad) c
)
SELECT n.code, b.notice, 'shapes.txt' AS filename, n.csv_row_number, 'update' AS action, 'shape_dist_traveled' AS field,
  n.d::VARCHAR AS old_value, n.new_d::VARCHAR AS new_value,
  'Spread the distances from ' || n.d0 || ' to ' || n.d1 || ' along the line.' AS description
FROM named n JOIN points p ON p.shape_id = n.shape_id AND p.i = n.named_pair
JOIN bad b ON b.csv_row_number = p.csv_row_number AND b.code = n.code
WHERE n.shape_id NOT IN (SELECT shape_id FROM unclear);

-- A trip whose last stop is past the end of its shape: that stop is at the end, when no other one is there or past it
-- and it lies within 100 m of it (the validator's own limit for a stop and its shape).
CREATE OR REPLACE MACRO gtfs_vf_trip_distances() AS TABLE
WITH n AS (
  SELECT n.code, n.notice, n.notice->>'$.tripId' AS trip_id, n.notice->>'$.maxShapeDistanceTraveled' AS shape_d
  FROM gtfs_validation_notices n
  WHERE n.code IN ('trip_distance_exceeds_shape_distance', 'trip_distance_exceeds_shape_distance_below_threshold')
    AND TRY_CAST(n.notice->>'$.geoDistanceToShape' AS DOUBLE) <= 100
    AND gtfs_vf_rows_known(n.notice->>'$.tripId', 'trips.txt', 'stop_times.txt')
    AND (n.notice->>'$.shapeId') NOT IN (SELECT d.id FROM gtfs_vf_shared_ids('shape_id') d)
)
SELECT n.code, n.notice, 'stop_times.txt' AS filename, min(s.csv_row_number) AS csv_row_number, 'update' AS action,
  'shape_dist_traveled' AS field, min(s.shape_dist_traveled)::VARCHAR AS old_value, n.shape_d AS new_value,
  'Put the last stop at the end of the shape.' AS description
FROM n JOIN gtfs_v_stop_times s ON s.trip_id = n.trip_id AND s.shape_dist_traveled >= n.shape_d::DOUBLE
GROUP BY n.code, n.notice, n.trip_id, n.shape_d
HAVING count(*) = 1 AND min(s.stop_id) NOT IN (SELECT d.id FROM gtfs_vf_shared_ids('stop_id') d);

-- ---------------------------------------------------------------- all of them

-- The codes gtfs_validation_fixes() can fix, with what it does. Not every notice of these codes has a fix.
CREATE OR REPLACE MACRO gtfs_validation_fixable_codes() AS TABLE
SELECT c.code, r.severity, c.fix, c.step FROM gtfs_vf_codes() c JOIN gtfs_validation_rules() r ON r.code = c.code
ORDER BY c.step;

-- The edits that fix the notices of the last PRAGMA gtfs_validate, one row per edit. action 'update' writes new_value
-- (NULL: empty) into `field` of the record that ends on line csv_row_number of `filename`, a column to add when the
-- file does not have it; 'delete' removes that record. When edits meet in a cell the highest step wins, and a delete
-- wins over updates. A notice can need several edits, and an edit can fix several notices: `notice` is the notice the
-- edit is for.
CREATE OR REPLACE MACRO gtfs_validation_fixes() AS TABLE
SELECT c.step, f.code, r.severity, f.filename, f.csv_row_number, f.action, f.field, f.old_value, f.new_value,
  f.description, f.notice
FROM (
  SELECT * FROM gtfs_vf_cells()
  UNION ALL SELECT * FROM gtfs_vf_references()
  UNION ALL SELECT * FROM gtfs_vf_names()
  UNION ALL SELECT * FROM gtfs_vf_rows()
  UNION ALL SELECT * FROM gtfs_vf_exit_gates()
  UNION ALL SELECT * FROM gtfs_vf_stop_times()
  UNION ALL SELECT * FROM gtfs_vf_trip_times()
  UNION ALL SELECT * FROM gtfs_vf_calendar()
  UNION ALL SELECT * FROM gtfs_vf_duplicates()
  UNION ALL SELECT * FROM gtfs_vf_shapes()
  UNION ALL SELECT * FROM gtfs_vf_shape_distances()
  UNION ALL SELECT * FROM gtfs_vf_trip_distances()
  UNION ALL SELECT n.code, n.notice, n.filename, n.csv_row_number, 'delete', NULL, NULL, NULL, 'Delete the empty row.'
            FROM gtfs_validation_notices n WHERE n.code = 'empty_row'
) f
JOIN gtfs_vf_codes() c ON c.code = f.code
JOIN gtfs_validation_rules() r ON r.code = f.code;
