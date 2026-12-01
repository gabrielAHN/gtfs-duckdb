-- Validation rules for stop_times.txt and trips.txt (stoptimes workstream).
-- Macro section: only CREATE OR REPLACE MACRO statements. Helper macros are named gtfs_vr_<group>_*; the entry point
-- gtfs_validate_rules_stop_times() returns (code VARCHAR, notice JSON), one row per notice. See docs/validation-internals.md.
--
-- Ports, rule for rule, these MobilityData validators (gtfs-validator f9f4b9e, main/.../validator/):
--   StopTimeIncreasingDistanceValidator, DuplicateTripsValidator, StopTimeTravelSpeedValidator,
--   PickupDropOffWindowValidator, ContinuousPickupDropOffValidator, PickupDropOffTypeValidator,
--   StopTimesGeographyIdPresenceValidator, StopTimesShapeDistTraveledPresenceValidator,
--   InconsistentRouteTypeForBlockIdValidator, BikesAllowanceValidator, StopTimesRecordValidator,
--   TimepointTimeValidator, MissingTripEdgeValidator, StopTimeArrivalAndDepartureTimeValidator,
--   TooManyConsecutiveStopTimesWithSameTimeValidator, TripHeadsignValidator, StopTimesTripBlockOrderValidator,
--   TripUsabilityValidator, TripUsageValidator, TripShapeIdConditionalValidator.

-- ---------------------------------------------------------------------------------------------------- shared helpers

-- GtfsStopTimeTableContainer.byTripId(): the stop times of each trip sorted by stop_sequence, then by file row
-- (ColumnarEntityList.sortBySequence). Each rule orders only the columns it reads, in one window
-- (PARTITION BY trip_id ORDER BY coalesce(stop_sequence, 0), csv_row_number), or without sorting the file: arg_min,
-- arg_max and list_sort by this key. Never list(... ORDER BY ...) per trip: that aggregate keeps a sort state per
-- group, and over MTA Brooklyn bus's 58,000 trips it ran out of DuckDB-WASM's 3.1 GiB on its own; list_sort over the
-- unordered list needs about 0.13 GiB.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_order_key(p_sequence, p_row) AS (
  {'q': coalesce(p_sequence, 0), 'r': p_row}
);

-- GtfsTripTableContainer.byTripId() / GtfsRouteTableContainer.byRouteId() / GtfsStopTableContainer.byStopId(): the
-- first entity with the key wins (later duplicates are reported as duplicate_key and left out of the map).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_trip_by_id() AS TABLE
SELECT * FROM gtfs_v_trips t WHERE t.trip_id IS NOT NULL
QUALIFY row_number() OVER (PARTITION BY t.trip_id ORDER BY t.csv_row_number) = 1;

CREATE OR REPLACE MACRO gtfs_vr_stoptimes_route_by_id() AS TABLE
SELECT * FROM gtfs_v_routes r WHERE r.route_id IS NOT NULL
QUALIFY row_number() OVER (PARTITION BY r.route_id ORDER BY r.csv_row_number) = 1;

-- StopUtil.getOptionalStopOrParentLatLng: the stop's coordinates, else its parent's, else its grandparent's (3 lookups
-- at most). lat/lon are NULL when no location in the chain has both coordinates (Java: Optional.empty()).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_stop_latlng() AS TABLE
WITH s AS (
  SELECT x.stop_id, x.stop_name, x.parent_station, x.stop_lat, x.stop_lon,
    x.stop_lat IS NOT NULL AND x.stop_lon IS NOT NULL AS has_latlon
  FROM gtfs_v_stops x WHERE x.stop_id IS NOT NULL
  QUALIFY row_number() OVER (PARTITION BY x.stop_id ORDER BY x.csv_row_number) = 1
)
SELECT s.stop_id, s.stop_name,
  CASE WHEN s.has_latlon THEN s.stop_lat WHEN p.has_latlon THEN p.stop_lat WHEN g.has_latlon THEN g.stop_lat END AS lat,
  CASE WHEN s.has_latlon THEN s.stop_lon WHEN p.has_latlon THEN p.stop_lon WHEN g.has_latlon THEN g.stop_lon END AS lon
FROM s
LEFT JOIN s p ON NOT s.has_latlon AND p.stop_id = s.parent_station
LEFT JOIN s g ON NOT p.has_latlon AND g.stop_id = p.parent_station;

-- Java String.hashCode() of a text, as an unsigned 32-bit value (UTF-16 code units, surrogate pairs included).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_java_string_hash(p_text) AS (
  CASE WHEN p_text IS NULL OR p_text = '' THEN 0::BIGINT ELSE
  list_reduce(
    list_prepend(0::BIGINT, list_transform(string_split(p_text, ''), lambda ch: unicode(ch)::BIGINT)),
    lambda h, cp: CASE WHEN cp > 65535
      THEN (h * 961 + (55296 + ((cp - 65536) >> 10)) * 31 + (56320 + ((cp - 65536) & 1023))) % 4294967296
      ELSE (h * 31 + cp) % 4294967296 END)
  END
);

-- Bucket of a String key in a java.util.HashMap of p_capacity buckets: (h ^ (h >>> 16)) & (capacity - 1).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_java_bucket(p_text, p_capacity) AS (
  xor(gtfs_vr_stoptimes_java_string_hash(p_text), gtfs_vr_stoptimes_java_string_hash(p_text) >> 16) & (p_capacity - 1)
);

-- GtfsTime arithmetic of StopTimeTravelSpeedValidator.getTimeBetweenStops(arrivalTime, departureTime).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_seconds_between(p_arrival, p_departure) AS (
  CASE WHEN p_arrival - p_departure <= 0 THEN 60
       WHEN p_arrival % 60 = 0 AND p_departure % 60 = 0 THEN p_arrival - p_departure + 60
       ELSE p_arrival - p_departure END
);

-- StopTimeTravelSpeedValidator.getMaxVehicleSpeedKph(routeType)
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_max_speed_kph(p_route_type) AS (
  CASE p_route_type
    WHEN 0 THEN 100.0 WHEN 2 THEN 500.0
    WHEN 1 THEN 150.0 WHEN 12 THEN 150.0 WHEN 3 THEN 150.0 WHEN 11 THEN 150.0
    WHEN 4 THEN 80.0 WHEN 5 THEN 30.0 WHEN 6 THEN 50.0 WHEN 7 THEN 50.0
    ELSE 200.0 END
);

-- GtfsContinuousPickupDropOff ALLOWED (0), MUST_PHONE (2) or ON_REQUEST_TO_DRIVER (3).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_is_continuous(p_value) AS (coalesce(p_value IN (0, 2, 3), false));

-- ---------------------------------------------------------------------------------------- single-entity validators

-- PickupDropOffWindowValidator: forbidden_arrival_or_departure_time, missing_pickup_or_drop_off_window,
-- invalid_pickup_drop_off_window.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_pickup_drop_off_window() AS TABLE
WITH st AS (
  SELECT * FROM gtfs_v_stop_times x
  WHERE (gtfs_validation_has_column('stop_times.txt', 'start_pickup_drop_off_window')
         OR gtfs_validation_has_column('stop_times.txt', 'end_pickup_drop_off_window'))
    AND (x.start_pickup_drop_off_window IS NOT NULL OR x.end_pickup_drop_off_window IS NOT NULL)
)
SELECT 'forbidden_arrival_or_departure_time' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number,
  'arrivalTime', gtfs_validation_time_text(arrival_time),
  'departureTime', gtfs_validation_time_text(departure_time),
  'startPickupDropOffWindow', gtfs_validation_time_text(start_pickup_drop_off_window),
  'endPickupDropOffWindow', gtfs_validation_time_text(end_pickup_drop_off_window))) AS notice
FROM st WHERE arrival_time IS NOT NULL OR departure_time IS NOT NULL
UNION ALL
SELECT 'missing_pickup_or_drop_off_window', gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number,
  'startPickupDropOffWindow', gtfs_validation_time_text(start_pickup_drop_off_window),
  'endPickupDropOffWindow', gtfs_validation_time_text(end_pickup_drop_off_window)))
FROM st WHERE start_pickup_drop_off_window IS NULL OR end_pickup_drop_off_window IS NULL
UNION ALL
SELECT 'invalid_pickup_drop_off_window', gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number,
  'startPickupDropOffWindow', gtfs_validation_time_text(start_pickup_drop_off_window),
  'endPickupDropOffWindow', gtfs_validation_time_text(end_pickup_drop_off_window)))
FROM st WHERE start_pickup_drop_off_window >= end_pickup_drop_off_window;

-- PickupDropOffTypeValidator: forbidden_pickup_type, forbidden_drop_off_type. The notice uses the getters, so an
-- absent window is written as 00:00:00.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_pickup_drop_off_type() AS TABLE
WITH st AS (
  SELECT * FROM gtfs_v_stop_times x
  WHERE (gtfs_validation_has_column('stop_times.txt', 'start_pickup_drop_off_window')
         OR gtfs_validation_has_column('stop_times.txt', 'end_pickup_drop_off_window'))
    AND (x.start_pickup_drop_off_window IS NOT NULL OR x.end_pickup_drop_off_window IS NOT NULL)
)
SELECT 'forbidden_pickup_type' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number,
  'startPickupDropOffWindow', gtfs_validation_time_text(coalesce(start_pickup_drop_off_window, 0)),
  'endPickupDropOffWindow', gtfs_validation_time_text(coalesce(end_pickup_drop_off_window, 0)))) AS notice
FROM st WHERE coalesce(pickup_type, 0) IN (0, 3)
UNION ALL
SELECT 'forbidden_drop_off_type', gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number,
  'startPickupDropOffWindow', gtfs_validation_time_text(coalesce(start_pickup_drop_off_window, 0)),
  'endPickupDropOffWindow', gtfs_validation_time_text(coalesce(end_pickup_drop_off_window, 0))))
FROM st WHERE coalesce(drop_off_type, 0) = 0;

-- StopTimesGeographyIdPresenceValidator: missing_required_field (stop_id), forbidden_geography_id.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_geography_id() AS TABLE
WITH st AS (
  SELECT x.*, (x.stop_id IS NOT NULL)::INTEGER + (x.location_group_id IS NOT NULL)::INTEGER
              + (x.location_id IS NOT NULL)::INTEGER AS presence
  FROM gtfs_v_stop_times x
  WHERE gtfs_validation_has_column('stop_times.txt', 'stop_id')
     OR gtfs_validation_has_column('stop_times.txt', 'location_group_id')
     OR gtfs_validation_has_column('stop_times.txt', 'location_id')
)
SELECT 'missing_required_field' AS code, gtfs_validation_notice(json_object(
  'filename', 'stop_times.txt', 'csvRowNumber', csv_row_number, 'fieldName', 'stop_id')) AS notice
FROM st WHERE presence = 0
UNION ALL
SELECT 'forbidden_geography_id', gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number, 'stopId', stop_id, 'locationGroupId', location_group_id,
  'locationId', location_id))
FROM st WHERE presence > 1;

-- StopTimesShapeDistTraveledPresenceValidator: forbidden_shape_dist_traveled. Getters: absent ids are ''.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_shape_dist_presence() AS TABLE
SELECT 'forbidden_shape_dist_traveled' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', x.csv_row_number, 'tripId', coalesce(x.trip_id, ''),
  'locationGroupId', coalesce(x.location_group_id, ''), 'locationId', coalesce(x.location_id, ''),
  'shapeDistTraveled', x.shape_dist_traveled)) AS notice
FROM gtfs_v_stop_times x
WHERE gtfs_validation_has_column('stop_times.txt', 'shape_dist_traveled')
  AND (gtfs_validation_has_column('stop_times.txt', 'location_id')
       OR gtfs_validation_has_column('stop_times.txt', 'location_group_id'))
  AND x.stop_id IS NULL
  AND (x.location_group_id IS NOT NULL OR x.location_id IS NOT NULL)
  AND x.shape_dist_traveled IS NOT NULL;

-- ---------------------------------------------------------------------------- file validators over stop_times.txt

-- StopTimeIncreasingDistanceValidator: decreasing_or_equal_stop_time_distance. Stop times without stop_id are skipped;
-- the previous stop time is the previous one with a stop_id, whether or not it has shape_dist_traveled.
-- Only the candidate trips are windowed: those whose distances in stop order have one at or below the previous one.
-- Each stop time is packed into one UBIGINT, (coalesce(stop_sequence, 0) + 2^31, distance class), so list_sort
-- orders a trip's stop times by the window's key with no sort of the file whenever the trip's stop_sequences are
-- distinct; two equal stop_sequences, next to each other in the sorted list, make a candidate. The class (low 32
-- bits) keeps the order of the distances, not their exact value (floor(1000 * distance), clamped to +-2^30), so two
-- distances in one class make a candidate too; an absent distance is 2^31 and never compared.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_increasing_distance_entry(p_sequence, p_distance) AS (
  (coalesce(p_sequence, 0)::BIGINT + 2147483648)::UBIGINT * 4294967296
  + CASE WHEN p_distance IS NULL THEN 2147483648
         ELSE least(greatest(floor(p_distance * 1000), -1073741824), 1073741823)::BIGINT + 1073741824 END::UBIGINT
);

CREATE OR REPLACE MACRO gtfs_vr_stoptimes_increasing_distance() AS TABLE
WITH cand AS MATERIALIZED (
  SELECT c.trip_id FROM (
    SELECT s.trip_id,
      list_sort(list(gtfs_vr_stoptimes_increasing_distance_entry(s.stop_sequence, s.shape_dist_traveled))) AS l
    FROM gtfs_v_stop_times s
    WHERE s.stop_id IS NOT NULL
      AND gtfs_validation_parsed(['stop_times.txt'])
      AND gtfs_validation_has_column('stop_times.txt', 'stop_id')
      AND gtfs_validation_has_column('stop_times.txt', 'shape_dist_traveled')
    GROUP BY s.trip_id
  ) c
  -- Same stop_sequence: the high 32 bits are equal, so the xor is below 2^32. A present previous class at or above
  -- the next one makes the next one present too.
  WHERE list_bool_or(list_transform(range(2, len(c.l) + 1),
                                    lambda i: xor(c.l[i - 1], c.l[i]) < 4294967296
                                              OR ((c.l[i - 1] & 4294967295) >= (c.l[i] & 4294967295)
                                                  AND (c.l[i - 1] & 4294967295) < 2147483648)))
)
SELECT 'decreasing_or_equal_stop_time_distance' AS code, gtfs_validation_notice(json_object(
  'tripId', trip_id, 'stopId', stop_id, 'csvRowNumber', csv_row_number,
  'shapeDistTraveled', shape_dist_traveled, 'stopSequence', stop_sequence,
  'prevCsvRowNumber', prev.r, 'prevShapeDistTraveled', prev.d, 'prevStopSequence', prev.q)) AS notice
FROM (
  SELECT x.trip_id, x.stop_id, x.csv_row_number, x.shape_dist_traveled, x.stop_sequence,
    lag({'r': x.csv_row_number, 'd': x.shape_dist_traveled, 'q': x.stop_sequence}) OVER (
      PARTITION BY x.trip_id ORDER BY coalesce(x.stop_sequence, 0), x.csv_row_number) AS prev
  FROM gtfs_v_stop_times x
  WHERE x.stop_id IS NOT NULL
    AND gtfs_validation_parsed(['stop_times.txt'])
    AND gtfs_validation_has_column('stop_times.txt', 'stop_id')
    AND gtfs_validation_has_column('stop_times.txt', 'shape_dist_traveled')
    AND EXISTS (SELECT 1 FROM cand c WHERE c.trip_id IS NOT DISTINCT FROM x.trip_id)
)
WHERE prev.d >= shape_dist_traveled;

-- StopTimesRecordValidator: missing_stop_times_record, for the only stop time of its trip. Getters: absent ids are ''.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_record() AS TABLE
SELECT 'missing_stop_times_record' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', o.csv_row_number, 'tripId', coalesce(o.trip_id, ''),
  'locationGroupId', coalesce(o.location_group_id, ''), 'locationId', coalesce(o.location_id, ''))) AS notice
FROM gtfs_v_stop_times o
WHERE gtfs_validation_parsed(['stop_times.txt'])
  AND gtfs_validation_has_column('stop_times.txt', 'start_pickup_drop_off_window')
  AND gtfs_validation_has_column('stop_times.txt', 'end_pickup_drop_off_window')
  AND gtfs_validation_has_column('stop_times.txt', 'pickup_type')
  AND gtfs_validation_has_column('stop_times.txt', 'drop_off_type')
  AND o.start_pickup_drop_off_window IS NOT NULL AND o.end_pickup_drop_off_window IS NOT NULL
  AND o.pickup_type = 2 AND o.drop_off_type = 2
  AND NOT EXISTS (SELECT 1 FROM gtfs_v_stop_times c
                  WHERE c.trip_id IS NOT DISTINCT FROM o.trip_id AND c.csv_row_number <> o.csv_row_number);

-- TimepointTimeValidator: missing_timepoint_value, stop_time_timepoint_without_times.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_timepoint() AS TABLE
WITH st AS (
  SELECT * FROM gtfs_v_stop_times x
  WHERE gtfs_validation_parsed(['stop_times.txt']) AND gtfs_validation_has_column('stop_times.txt', 'timepoint')
)
SELECT 'missing_timepoint_value' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number, 'tripId', trip_id, 'stopSequence', stop_sequence)) AS notice
FROM st WHERE (arrival_time IS NOT NULL OR departure_time IS NOT NULL) AND timepoint IS NULL
UNION ALL
SELECT 'stop_time_timepoint_without_times', gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number, 'tripId', trip_id, 'stopSequence', stop_sequence, 'specifiedField', f.field))
FROM st, (VALUES ('arrival_time'), ('departure_time')) f(field)
WHERE timepoint = 1
  AND ((f.field = 'arrival_time' AND arrival_time IS NULL) OR (f.field = 'departure_time' AND departure_time IS NULL));

-- MissingTripEdgeValidator: missing_trip_edge on the first and on the last stop time of each trip (both when the trip
-- has a single stop time).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_trip_edge() AS TABLE
WITH ends AS (
  SELECT arg_min(x.e, x.k) AS first_st, arg_max(x.e, x.k) AS last_st
  FROM (
    SELECT s.trip_id, gtfs_vr_stoptimes_order_key(s.stop_sequence, s.csv_row_number) AS k,
      {'csv_row_number': s.csv_row_number, 'stop_sequence': s.stop_sequence, 'trip_id': s.trip_id,
       'arrival_time': s.arrival_time, 'departure_time': s.departure_time,
       'start_window': s.start_pickup_drop_off_window, 'end_window': s.end_pickup_drop_off_window} AS e
    FROM gtfs_v_stop_times s
    WHERE gtfs_validation_parsed(['stop_times.txt'])
      -- only the trips with a stop time that could be reported
      AND EXISTS (SELECT 1 FROM gtfs_v_stop_times c
                  WHERE c.trip_id IS NOT DISTINCT FROM s.trip_id
                    AND c.start_pickup_drop_off_window IS NULL AND c.end_pickup_drop_off_window IS NULL
                    AND (c.arrival_time IS NULL OR c.departure_time IS NULL))
  ) x
  GROUP BY x.trip_id
),
edge AS (
  SELECT unnest([first_st, last_st]) AS e FROM ends
)
SELECT 'missing_trip_edge' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', g.e.csv_row_number, 'stopSequence', g.e.stop_sequence, 'tripId', g.e.trip_id,
  'specifiedField', f.field)) AS notice
FROM edge g, (VALUES ('arrival_time'), ('departure_time')) f(field)
WHERE g.e.start_window IS NULL AND g.e.end_window IS NULL
  AND ((f.field = 'arrival_time' AND g.e.arrival_time IS NULL)
       OR (f.field = 'departure_time' AND g.e.departure_time IS NULL));

-- StopTimeArrivalAndDepartureTimeValidator: stop_time_with_only_arrival_or_departure_time,
-- stop_time_with_arrival_before_previous_departure_time (against the last earlier stop time with a departure).
-- Only the candidate trips are windowed: a trip with a stop time without departure, or two stop times with the same
-- coalesce(stop_sequence, 0), or whose stop times in stop order have an arrival before the previous one's departure
-- (with every departure present, the previous stop time is the one with a departure). Each stop time is packed into
-- one HUGEINT, (coalesce(stop_sequence, 0) + 2^31, arrival + 2^31, departure + 2^31), 64 + 32 + 32 bits, so
-- list_sort orders a trip's stop times by the window's key with no sort of the file whenever their stop_sequences
-- are distinct (equal ones end up next to each other); an absent arrival is packed as the largest arrival, which is
-- never before a departure.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_arrival_departure_entry(p_sequence, p_arrival, p_departure) AS (
  (coalesce(p_sequence, 0)::HUGEINT + 2147483648) * 18446744073709551616
  + ((coalesce(p_arrival, 2147483647)::BIGINT + 2147483648)::UBIGINT * 4294967296
     + (coalesce(p_departure, 0)::BIGINT + 2147483648)::UBIGINT)
);

CREATE OR REPLACE MACRO gtfs_vr_stoptimes_arrival_departure() AS TABLE
WITH cand AS MATERIALIZED (
  SELECT c.trip_id FROM (
    SELECT s.trip_id, count(s.departure_time) < count(*) AS always,
      list_sort(list(gtfs_vr_stoptimes_arrival_departure_entry(s.stop_sequence, s.arrival_time, s.departure_time)))
        AS l
    FROM gtfs_v_stop_times s
    WHERE gtfs_validation_parsed(['stop_times.txt'])
    GROUP BY s.trip_id
  ) c
  WHERE c.always
     OR list_bool_or(list_transform(range(2, len(c.l) + 1),
                                    lambda i: (c.l[i] >> 64) = (c.l[i - 1] >> 64)
                                              OR ((c.l[i] >> 32) & 4294967295) < (c.l[i - 1] & 4294967295)))
),
st AS (
  SELECT x.trip_id, x.csv_row_number, x.arrival_time,
    last_value(CASE WHEN x.departure_time IS NOT NULL THEN {'d': x.departure_time, 'r': x.csv_row_number} END
               IGNORE NULLS) OVER (
      PARTITION BY x.trip_id ORDER BY coalesce(x.stop_sequence, 0), x.csv_row_number
      ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev
  FROM gtfs_v_stop_times x
  WHERE gtfs_validation_parsed(['stop_times.txt'])
    AND EXISTS (SELECT 1 FROM cand c WHERE c.trip_id IS NOT DISTINCT FROM x.trip_id)
)
SELECT 'stop_time_with_only_arrival_or_departure_time' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', x.csv_row_number, 'tripId', x.trip_id, 'stopSequence', x.stop_sequence,
  'specifiedField', CASE WHEN x.arrival_time IS NOT NULL THEN 'arrival_time' ELSE 'departure_time' END)) AS notice
FROM gtfs_v_stop_times x
WHERE gtfs_validation_parsed(['stop_times.txt']) AND (x.arrival_time IS NULL) <> (x.departure_time IS NULL)
UNION ALL
SELECT 'stop_time_with_arrival_before_previous_departure_time', gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number, 'prevCsvRowNumber', prev.r, 'tripId', trip_id,
  'arrivalTime', gtfs_validation_time_text(arrival_time),
  'departureTime', gtfs_validation_time_text(prev.d)))
FROM st WHERE arrival_time < prev.d;

-- TooManyConsecutiveStopTimesWithSameTimeValidator: too_many_consecutive_stop_times_with_same_time.
-- A fully timed stop time either continues the current run (its arrival equals the previous fully timed departure and
-- its own departure) or starts a new run. Stop times without both times only count when a later fully timed stop time
-- continues the run. A run is reported when it counts more than 5 stop times.
-- Only the candidate trips are windowed: a trip with a stop time without both times, or whose sorted departure times
-- (list_sort of the unordered list, no sort of the file) have one shared by more than 5 stop times. When every stop
-- time has both times, the stop times of a run all depart at the same time, so a reported run needs such a time.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_same_time() AS TABLE
WITH cand AS MATERIALIZED (
  SELECT g.trip_id FROM (
    SELECT s.trip_id, count(s.arrival_time) < count(*) OR count(s.departure_time) < count(*) AS partial,
      list_sort(list(s.departure_time)) AS l
    FROM gtfs_v_stop_times s
    WHERE gtfs_validation_parsed(['stop_times.txt'])
    GROUP BY s.trip_id
  ) g
  WHERE g.partial OR list_bool_or(list_transform(range(6, len(g.l) + 1), lambda i: g.l[i] = g.l[i - 5]))
),
full_prev AS MATERIALIZED (
  SELECT x.trip_id, x.idx, x.departure_time,
    coalesce(x.prev_departure = x.arrival_time AND x.arrival_time = x.departure_time, false) AS continues
  FROM (
    SELECT s.trip_id, s.arrival_time, s.departure_time,
      row_number() OVER w AS idx,
      last_value(CASE WHEN s.arrival_time IS NOT NULL THEN s.departure_time END IGNORE NULLS) OVER (
        w ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_departure
    FROM gtfs_v_stop_times s
    WHERE gtfs_validation_parsed(['stop_times.txt'])
      AND EXISTS (SELECT 1 FROM cand c WHERE c.trip_id IS NOT DISTINCT FROM s.trip_id)
    WINDOW w AS (PARTITION BY s.trip_id ORDER BY coalesce(s.stop_sequence, 0), s.csv_row_number)
  ) x
  WHERE x.arrival_time IS NOT NULL AND x.departure_time IS NOT NULL
),
runs AS (
  SELECT f.*, sum((NOT f.continues)::INTEGER) OVER (PARTITION BY f.trip_id ORDER BY f.idx) AS run
  FROM full_prev f
  WHERE f.trip_id IN (SELECT c.trip_id FROM full_prev c WHERE c.continues)
)
SELECT 'too_many_consecutive_stop_times_with_same_time' AS code, gtfs_validation_notice(json_object(
  'tripId', trip_id, 'entityCount', entity_count, 'time', gtfs_validation_time_text(run_time))) AS notice
FROM (
  SELECT trip_id, run,
    (max(idx) - min(idx) + 1)::INTEGER AS entity_count,
    arg_min(departure_time, idx) AS run_time
  FROM runs GROUP BY trip_id, run
)
WHERE entity_count > 5;

-- StopTimesTripBlockOrderValidator: unsorted_stop_times. Uses the file order of the entities. A trip is unsorted when
-- a stop_sequence is at or below the one of the trip's previous stop time in the file. The file order comes from
-- list_sort of HUGEINTs packing (csv_row_number, coalesce(stop_sequence, 0) + 2^31), with no sort of the file.
-- Cost: plain aggregates settle almost every trip first. A trip whose rows are not contiguous is unsorted; a
-- contiguous trip whose coalesce(stop_sequence, 0) - csv_row_number is the same on every row (steady) has its
-- stop_sequence strictly increasing in file order, so it is sorted. Only the other trips build the list.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_block_order() AS TABLE
WITH g AS MATERIALIZED (
  SELECT x.trip_id, count(*) AS row_count, min(x.csv_row_number) AS min_row, max(x.csv_row_number) AS max_row,
    min(coalesce(x.stop_sequence, 0) - x.csv_row_number) = max(coalesce(x.stop_sequence, 0) - x.csv_row_number)
      AS steady
  FROM gtfs_v_stop_times x
  WHERE gtfs_validation_parsed(['stop_times.txt']) AND x.trip_id IS NOT NULL
  GROUP BY x.trip_id
),
unsorted AS (
  SELECT g.trip_id, g.min_row, g.max_row FROM g WHERE g.max_row - g.min_row + 1 > g.row_count
  UNION ALL
  SELECT l.trip_id, l.min_row, l.max_row
  FROM (
    SELECT x.trip_id, min(x.csv_row_number) AS min_row, max(x.csv_row_number) AS max_row,
      list_sort(list(x.csv_row_number::HUGEINT * 4294967296 + (coalesce(x.stop_sequence, 0)::BIGINT + 2147483648)))
        AS l
    FROM gtfs_v_stop_times x
    WHERE x.trip_id IN (SELECT g.trip_id FROM g
                        WHERE coalesce(NOT (g.max_row - g.min_row + 1 > g.row_count)
                                       AND NOT (g.steady AND g.max_row - g.min_row + 1 = g.row_count), true))
    GROUP BY x.trip_id
  ) l
  WHERE coalesce(list_bool_or(list_transform(range(2, len(l.l) + 1),
                                             lambda i: (l.l[i] & 4294967295) <= (l.l[i - 1] & 4294967295))), false)
)
SELECT 'unsorted_stop_times' AS code, gtfs_validation_notice(json_object(
  'tripId', trip_id, 'startCsvRowNumber', min_row, 'endCsvRowNumber', max_row)) AS notice
FROM unsorted;

-- ----------------------------------------------------------------------- file validators over trips.txt and more

-- TripUsabilityValidator (unusable_trip) and TripUsageValidator (unused_trip, once per trip_id).
-- The count depends on trip_id only, so the rows without stop times hold every row of their trip_id, and the first
-- occurrence is numbered among them alone.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_trip_usage() AS TABLE
WITH t AS MATERIALIZED (
  SELECT x.trip_id, x.csv_row_number, coalesce(c.stop_time_count, 0) AS stop_time_count
  FROM gtfs_v_trips x
  LEFT JOIN (SELECT s.trip_id, count(*) AS stop_time_count FROM gtfs_v_stop_times s GROUP BY s.trip_id) c
    ON c.trip_id = x.trip_id
  WHERE gtfs_validation_parsed(['trips.txt', 'stop_times.txt'])
    AND coalesce(c.stop_time_count, 0) <= 1
)
SELECT 'unusable_trip' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', csv_row_number, 'tripId', trip_id)) AS notice
FROM t
UNION ALL
SELECT 'unused_trip', gtfs_validation_notice(json_object('tripId', trip_id, 'csvRowNumber', csv_row_number))
FROM (
  SELECT u.trip_id, u.csv_row_number,
    row_number() OVER (PARTITION BY u.trip_id ORDER BY u.csv_row_number) AS occurrence
  FROM t u WHERE u.stop_time_count = 0
)
WHERE occurrence = 1;

-- DuplicateTripsValidator: duplicate_trips. Trips (file order) whose stop times all have a stop_id are compared on
-- service_id and the ordered (stop_id, arrival, departure) list, an absent time counting as -1. Each trip is reported
-- against the first trip of its class.
-- Equal lists have the same length and the same xor of their elements' hashes, so only the trips that share
-- (service_id, length, hash xor) with another trips.txt row build and compare their lists. Every member of a class
-- with two rows or more is such a trip, so each compared class is complete.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_duplicate_trips() AS TABLE
WITH sig AS MATERIALIZED (
  SELECT x.trip_id, count(*) AS n,
    bit_xor(hash(x.stop_id, coalesce(x.arrival_time, -1), coalesce(x.departure_time, -1))) AS h
  FROM gtfs_v_stop_times x
  WHERE gtfs_validation_parsed(['trips.txt', 'stop_times.txt'])
  GROUP BY x.trip_id
  HAVING count(x.stop_id) = count(*)
),
-- Each trips.txt row's class signature, hashed with its service_id into one UBIGINT: rows with equal (service_id,
-- length, hash xor) get equal keys, so the rows whose key is shared include every row of every class to compare.
keyed AS MATERIALIZED (
  SELECT x.trip_id, hash(x.service_id, sig.n, sig.h) AS k
  FROM gtfs_v_trips x JOIN sig ON sig.trip_id = x.trip_id
),
cand AS MATERIALIZED (
  SELECT DISTINCT y.trip_id FROM keyed y
  WHERE y.k IN (SELECT z.k FROM keyed z GROUP BY z.k HAVING count(*) > 1)
),
st AS (
  SELECT x.trip_id,
    list_transform(
      list_sort(list({'k': gtfs_vr_stoptimes_order_key(x.stop_sequence, x.csv_row_number), 's': x.stop_id,
                      'a': coalesce(x.arrival_time, -1), 'd': coalesce(x.departure_time, -1)}), 'ASC', 'NULLS LAST'),
      lambda e: {'s': e.s, 'a': e.a, 'd': e.d}) AS stop_key,
    arg_min(x.csv_row_number, gtfs_vr_stoptimes_order_key(x.stop_sequence, x.csv_row_number)) AS first_row
  FROM gtfs_v_stop_times x
  WHERE gtfs_validation_parsed(['trips.txt', 'stop_times.txt'])
    AND x.trip_id IN (SELECT c.trip_id FROM cand c)
  GROUP BY x.trip_id
  HAVING bool_and(x.stop_id IS NOT NULL)
),
t AS (
  SELECT x.trip_id, x.csv_row_number, st.first_row,
    first_value(x.trip_id) OVER w AS first_trip_id,
    first_value(st.first_row) OVER w AS first_trip_row,
    row_number() OVER w AS rank_in_class
  FROM gtfs_v_trips x JOIN st ON st.trip_id = x.trip_id
  WINDOW w AS (PARTITION BY x.service_id, st.stop_key ORDER BY x.csv_row_number)
)
SELECT 'duplicate_trips' AS code, gtfs_validation_notice(json_object(
  'tripId1', first_trip_id, 'tripId2', trip_id,
  'csvRowNumberTripId1FirstStopTime', first_trip_row, 'csvRowNumberTripId2FirstStopTime', first_row)) AS notice
FROM t WHERE rank_in_class > 1;

-- ContinuousPickupDropOffValidator: forbidden_continuous_pickup_drop_off. Note the Java operator precedence in
-- shouldCallValidate: continuous_pickup || (continuous_drop_off && (start window || end window)).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_continuous_pickup_drop_off() AS TABLE
SELECT 'forbidden_continuous_pickup_drop_off' AS code, gtfs_validation_notice(json_object(
  'routeCsvRowNumber', r.csv_row_number, 'tripId', t.trip_id, 'stopTimeCsvRowNumber', s.csv_row_number,
  'startPickupDropOffWindow', gtfs_validation_time_text(coalesce(s.start_pickup_drop_off_window, 0)),
  'endPickupDropOffWindow', gtfs_validation_time_text(coalesce(s.end_pickup_drop_off_window, 0)))) AS notice
FROM gtfs_v_routes r
JOIN gtfs_v_trips t ON t.route_id = r.route_id
JOIN gtfs_v_stop_times s ON s.trip_id = t.trip_id
WHERE gtfs_validation_parsed(['routes.txt', 'trips.txt', 'stop_times.txt'])
  AND (gtfs_validation_has_column('routes.txt', 'continuous_pickup')
       OR (gtfs_validation_has_column('routes.txt', 'continuous_drop_off')
           AND (gtfs_validation_has_column('stop_times.txt', 'start_pickup_drop_off_window')
                OR gtfs_validation_has_column('stop_times.txt', 'end_pickup_drop_off_window'))))
  AND (gtfs_vr_stoptimes_is_continuous(coalesce(r.continuous_pickup, 1))
       OR gtfs_vr_stoptimes_is_continuous(coalesce(r.continuous_drop_off, 1)))
  AND (s.start_pickup_drop_off_window IS NOT NULL OR s.end_pickup_drop_off_window IS NOT NULL);

-- TripShapeIdConditionalValidator: missing_required_field (trips.txt shape_id) for a trip without shape_id whose
-- stop times (or route, when the trip has none) have continuous pickup or drop-off.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_trip_shape_id() AS TABLE
WITH t AS (
  SELECT x.trip_id, x.csv_row_number,
    CASE WHEN r.route_id IS NULL THEN 1 ELSE coalesce(r.continuous_pickup, 1) END AS route_pickup,
    CASE WHEN r.route_id IS NULL THEN 1 ELSE coalesce(r.continuous_drop_off, 1) END AS route_drop_off
  FROM gtfs_v_trips x
  LEFT JOIN gtfs_vr_stoptimes_route_by_id() r ON r.route_id = x.route_id
  WHERE x.shape_id IS NULL
    AND gtfs_validation_parsed(['routes.txt', 'trips.txt', 'stop_times.txt'])
    AND (gtfs_validation_has_column('routes.txt', 'continuous_pickup')
         OR gtfs_validation_has_column('routes.txt', 'continuous_drop_off')
         OR gtfs_validation_has_column('stop_times.txt', 'continuous_pickup')
         OR gtfs_validation_has_column('stop_times.txt', 'continuous_drop_off'))
),
behavior AS (
  SELECT t.trip_id, t.csv_row_number,
    CASE WHEN count(s.csv_row_number) = 0
      THEN gtfs_vr_stoptimes_is_continuous(any_value(t.route_pickup))
           OR gtfs_vr_stoptimes_is_continuous(any_value(t.route_drop_off))
      ELSE bool_or(gtfs_vr_stoptimes_is_continuous(coalesce(s.continuous_pickup, t.route_pickup))
                   OR gtfs_vr_stoptimes_is_continuous(coalesce(s.continuous_drop_off, t.route_drop_off)))
    END AS continuous
  FROM t LEFT JOIN gtfs_v_stop_times s ON s.trip_id = t.trip_id
  GROUP BY t.trip_id, t.csv_row_number
)
SELECT 'missing_required_field' AS code, gtfs_validation_notice(json_object(
  'filename', 'trips.txt', 'csvRowNumber', csv_row_number, 'fieldName', 'shape_id')) AS notice
FROM behavior WHERE continuous;

-- BikesAllowanceValidator: missing_bike_allowance for every trip of every ferry route (route_type 4) whose
-- bikes_allowed is absent, 0 or unrecognized.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_bikes_allowance() AS TABLE
SELECT 'missing_bike_allowance' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', t.csv_row_number, 'routeId', t.route_id, 'tripId', t.trip_id)) AS notice
FROM gtfs_v_routes r JOIN gtfs_v_trips t ON t.route_id = r.route_id
WHERE gtfs_validation_parsed(['trips.txt', 'routes.txt'])
  AND r.route_type = 4
  AND coalesce(t.bikes_allowed, 0) NOT IN (1, 2);

-- InconsistentRouteTypeForBlockIdValidator: inconsistent_route_type_for_block_id. Route types (enum names, distinct,
-- in trip file order) of the trips' routes that exist; route ids distinct in trip file order.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_block_route_type() AS TABLE
WITH t AS (
  SELECT x.block_id, x.csv_row_number, coalesce(x.route_id, '') AS route_id,
    CASE WHEN r.route_id IS NOT NULL
      THEN coalesce(gtfs_validation_enum_name('GtfsRouteType', coalesce(r.route_type, 0)), 'UNRECOGNIZED') END
      AS route_type_name
  FROM gtfs_v_trips x
  LEFT JOIN gtfs_vr_stoptimes_route_by_id() r ON r.route_id = x.route_id
  WHERE gtfs_validation_parsed(['trips.txt', 'routes.txt'])
    AND gtfs_validation_has_column('trips.txt', 'block_id')
    AND x.block_id IS NOT NULL AND x.block_id <> ''
),
-- Only the blocks with two route types or more build the ordered texts.
block_types AS MATERIALIZED (
  SELECT block_id, route_type_name, min(csv_row_number) AS first_row FROM t
  WHERE route_type_name IS NOT NULL GROUP BY block_id, route_type_name
),
mixed AS MATERIALIZED (
  SELECT block_id FROM block_types GROUP BY block_id HAVING count(*) > 1
),
types AS (
  SELECT block_id, string_agg(route_type_name, ', ' ORDER BY first_row) AS route_types
  FROM block_types WHERE block_id IN (SELECT m.block_id FROM mixed m)
  GROUP BY block_id
),
ids AS (
  SELECT block_id, string_agg(route_id, ', ' ORDER BY first_row) AS route_ids
  FROM (SELECT block_id, route_id, min(csv_row_number) AS first_row FROM t
        WHERE block_id IN (SELECT m.block_id FROM mixed m) GROUP BY block_id, route_id)
  GROUP BY block_id
)
SELECT 'inconsistent_route_type_for_block_id' AS code, gtfs_validation_notice(json_object(
  'blockId', types.block_id, 'routeIds', ids.route_ids, 'routeTypes', types.route_types)) AS notice
FROM types JOIN ids USING (block_id);

-- TripHeadsignValidator: trip_headsign_matches_intermediate_stop. Every stop time but the last one whose stop name
-- equals the headsign ignoring case; circular trips (first stop_id = last stop_id) are skipped.
-- Cost: the case-insensitive comparison runs once per (distinct headsign, stop), giving the few (headsign, stop_id)
-- pairs that match; only the stop times at one of those stops are joined to their trip, on (headsign, stop_id).
-- The order key of the ends is one HUGEINT, coalesce(stop_sequence, 0) * 2^64 + csv_row_number, in the order of
-- gtfs_vr_stoptimes_order_key.
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_trip_headsign_key(p_sequence, p_row) AS (
  coalesce(p_sequence, 0)::HUGEINT * 18446744073709551616 + p_row
);

CREATE OR REPLACE MACRO gtfs_vr_stoptimes_trip_headsign() AS TABLE
WITH s AS (
  SELECT x.stop_id, x.stop_name FROM gtfs_v_stops x WHERE x.stop_id IS NOT NULL
  QUALIFY row_number() OVER (PARTITION BY x.stop_id ORDER BY x.csv_row_number) = 1
),
headsigns AS (
  SELECT DISTINCT t.trip_headsign FROM gtfs_v_trips t WHERE t.trip_headsign IS NOT NULL
),
pairs AS MATERIALIZED (
  SELECT h.trip_headsign, s.stop_id
  FROM headsigns h
  JOIN s ON s.stop_name IS NOT NULL AND gtfs_validation_equals_ignore_case(s.stop_name, h.trip_headsign)
),
cand AS MATERIALIZED (
  SELECT t.csv_row_number AS trip_row, t.trip_id, t.trip_headsign, o.stop_id, o.stop_sequence,
    o.csv_row_number AS st_row
  FROM (SELECT y.trip_id, y.stop_id, y.stop_sequence, y.csv_row_number FROM gtfs_v_stop_times y
        WHERE y.stop_id IN (SELECT p.stop_id FROM pairs p)) o
  JOIN gtfs_v_trips t ON t.trip_id = o.trip_id
  JOIN pairs p ON p.trip_headsign = t.trip_headsign AND p.stop_id = o.stop_id
  WHERE gtfs_validation_parsed(['trips.txt', 'stop_times.txt', 'stops.txt'])
),
-- The first and last stop times of the trips with a candidate (arg_min_null/arg_max_null keep an absent stop_id);
-- a candidate is the last stop time when its key is the trip's largest.
ends AS (
  SELECT x.trip_id,
    arg_min_null(x.stop_id, gtfs_vr_stoptimes_trip_headsign_key(x.stop_sequence, x.csv_row_number)) AS first_stop_id,
    arg_max_null(x.stop_id, gtfs_vr_stoptimes_trip_headsign_key(x.stop_sequence, x.csv_row_number)) AS last_stop_id,
    max(gtfs_vr_stoptimes_trip_headsign_key(x.stop_sequence, x.csv_row_number)) AS last_key
  FROM gtfs_v_stop_times x
  WHERE x.trip_id IN (SELECT c.trip_id FROM cand c)
  GROUP BY x.trip_id
)
SELECT 'trip_headsign_matches_intermediate_stop' AS code, gtfs_validation_notice(json_object(
  'csvRowNumber', c.trip_row, 'tripId', c.trip_id, 'tripHeadsign', c.trip_headsign,
  'stopId1', coalesce(c.stop_id, ''), 'stopSequence', c.stop_sequence,
  'stopId2', coalesce(e.last_stop_id, ''))) AS notice
FROM cand c
JOIN ends e ON e.trip_id = c.trip_id
WHERE gtfs_vr_stoptimes_trip_headsign_key(c.stop_sequence, c.st_row) <> e.last_key
  AND e.first_stop_id IS DISTINCT FROM e.last_stop_id;

-- StopTimeTravelSpeedValidator: fast_travel_between_consecutive_stops, fast_travel_between_far_stops.
-- Trips are grouped by (route_id, ordered stop_id/arrival/departure list, absent times as 0). Each group is validated
-- on its first trip in the iteration order of byTripIdAsMap(): a java.util.HashMap over the stop_times trip_id
-- dictionary (Maps.newHashMapWithExpectedSize(12): 16 buckets, doubled while size > 0.75 * buckets; insertion = first
-- file appearance; a bucket iterates in insertion order). Consecutive notices
-- carry that first trip's stop times for every trip of the group; far-stop notices carry each trip's own stop times.
-- Cost: a trip whose (route, count, xor of its stop times' hashes) is unique is a group of its own (equal keys have
-- equal signatures), so only the trips sharing a signature get the ordered list key. A trip is keyed by its first
-- stop_times row (first_row, unique): the windows over the lead trips' stop times partition by that integer (but cum's,
-- see seg) and carry numbers only, and the texts of the reported stop times are looked up at the end. As in Java,
-- distances and both checks run once per group, on its lead trip, and the far-stop pass skips the groups that
-- cannot fail it (risky).
CREATE OR REPLACE MACRO gtfs_vr_stoptimes_travel_speed() AS TABLE
WITH trip_sig AS (
  SELECT x.trip_id, min(x.csv_row_number) AS first_row, count(*) AS n,
    bit_xor(hash(coalesce(x.stop_id, ''), coalesce(x.arrival_time, 0), coalesce(x.departure_time, 0))) AS sig
  FROM gtfs_v_stop_times x
  WHERE gtfs_validation_parsed(['routes.txt', 'trips.txt', 'stop_times.txt', 'stops.txt'])
  GROUP BY x.trip_id
),
capacity AS (
  SELECT min(1::BIGINT << r.i) AS buckets FROM range(4, 40) r(i)
  WHERE (SELECT count(*) FROM trip_sig) * 4 <= (1::BIGINT << r.i) * 3
),
trip_k AS MATERIALIZED (
  SELECT d.trip_id, t.csv_row_number AS trip_row, t.route_id, d.first_row,
    count(*) OVER (PARTITION BY coalesce(t.route_id, ''), d.n, d.sig) > 1 AS shared
  FROM trip_sig d
  JOIN gtfs_vr_stoptimes_trip_by_id() t ON t.trip_id = d.trip_id
),
shared_key AS (
  SELECT x.trip_id,
    list_transform(
      list_sort(list({'k': gtfs_vr_stoptimes_order_key(x.stop_sequence, x.csv_row_number),
                      's': coalesce(x.stop_id, ''), 'a': coalesce(x.arrival_time, 0),
                      'd': coalesce(x.departure_time, 0)}), 'ASC', 'NULLS LAST'),
      lambda e: {'s': e.s, 'a': e.a, 'd': e.d}) AS stop_key
  FROM gtfs_v_stop_times x
  WHERE x.trip_id IN (SELECT k.trip_id FROM trip_k k WHERE k.shared)
  GROUP BY x.trip_id
),
-- Each trip with its group's lead trip (lead_tk: the lead's first_row).
member AS MATERIALIZED (
  SELECT k.trip_id, k.trip_row, k.route_id, k.first_row, k.trip_id AS lead_trip_id, k.first_row AS lead_tk
  FROM trip_k k WHERE NOT k.shared
  UNION ALL
  SELECT g.m.trip_id, g.m.trip_row, g.m.route_id, g.m.first_row, g.lead.t AS lead_trip_id, g.lead.f AS lead_tk
  FROM (
    SELECT unnest(h.ms) AS m, h.lead FROM (
      SELECT arg_min({'t': k.trip_id, 'f': k.first_row}, {'b': k.bucket, 'f': k.first_row}) AS lead,
        list({'trip_id': k.trip_id, 'trip_row': k.trip_row, 'route_id': k.route_id, 'first_row': k.first_row}) AS ms
      FROM (
        SELECT k.trip_id, k.trip_row, k.route_id, coalesce(k.route_id, '') AS route_key, d.stop_key,
          gtfs_vr_stoptimes_java_bucket(k.trip_id, capacity.buckets) AS bucket, k.first_row
        FROM trip_k k
        JOIN shared_key d ON d.trip_id = k.trip_id
        CROSS JOIN capacity
      ) k
      GROUP BY k.route_key, k.stop_key
    ) h
  ) g
),
lead_trip AS (
  SELECT m.trip_id, m.first_row AS tk, gtfs_vr_stoptimes_max_speed_kph(r.route_type) AS max_kph
  FROM member m JOIN gtfs_vr_stoptimes_route_by_id() r ON r.route_id = m.route_id
  WHERE m.first_row = m.lead_tk
),
-- The stop times of the lead trips in byTripId order (idx), with their stop's location, and from the same sort:
-- pdep and prow, the departure and file row of the stop time before; (plat, plon), the last location before each stop
-- time, (0, 0) when none (validateFarStops: the first stop counts as located at (0, 0) when it has no location); nice,
-- whether every stop time of the trip has a location, an arrival and a departure (validateConsecutiveStops then ends
-- a pair at every stop time after the first, starting at the one before).
ls AS (
  SELECT y.tk, y.trip_id, y.csv_row_number, y.arrival_time, y.departure_time, y.max_kph, y.stop_found, y.lat, y.lon,
    (row_number() OVER (PARTITION BY y.tk ORDER BY coalesce(y.stop_sequence, 0), y.csv_row_number) - 1)::INTEGER
      AS idx,
    lag(y.departure_time) OVER (PARTITION BY y.tk ORDER BY coalesce(y.stop_sequence, 0), y.csv_row_number) AS pdep,
    lag(y.csv_row_number) OVER (PARTITION BY y.tk ORDER BY coalesce(y.stop_sequence, 0), y.csv_row_number) AS prow,
    coalesce(lag(y.lat IGNORE NULLS) OVER (
      PARTITION BY y.tk ORDER BY coalesce(y.stop_sequence, 0), y.csv_row_number), 0.0) AS plat,
    coalesce(lag(y.lon IGNORE NULLS) OVER (
      PARTITION BY y.tk ORDER BY coalesce(y.stop_sequence, 0), y.csv_row_number), 0.0) AS plon,
    bool_and(y.lat IS NOT NULL AND y.arrival_time IS NOT NULL AND y.departure_time IS NOT NULL) OVER (
      PARTITION BY y.tk ORDER BY coalesce(y.stop_sequence, 0), y.csv_row_number
      ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS nice
  FROM (
    SELECT lt.tk, x.trip_id, x.csv_row_number, x.stop_sequence, x.arrival_time, x.departure_time, lt.max_kph,
      p.stop_id IS NOT NULL AS stop_found, p.lat, p.lon
    FROM gtfs_v_stop_times x JOIN lead_trip lt ON lt.trip_id = x.trip_id
    LEFT JOIN gtfs_vr_stoptimes_stop_latlng() p ON p.stop_id = x.stop_id
  ) y
),
-- validateFarStops: distancesKm[i] is the distance from the last located stop to stop i + 1, 0 when stop i + 1 has
-- no location. cum is its prefix sum.
-- Keep cum's window as it is (by trip_id, over every stop time of the lead trips): a windowed sum adds in an order
-- that depends on where each partition lands among the others, so another key or row set changes distanceKm's last
-- bits.
seg AS MATERIALIZED (
  SELECT l.tk, l.idx, l.csv_row_number, l.arrival_time, l.departure_time, l.stop_found, l.max_kph, l.nice,
    sum(l.term) OVER (PARTITION BY l.trip_id ORDER BY l.idx ROWS UNBOUNDED PRECEDING) AS cum,
    l.term AS step, l.pdep, l.prow
  FROM (
    SELECT c.tk, c.trip_id, c.idx, c.csv_row_number, c.arrival_time, c.departure_time, c.stop_found, c.max_kph, c.nice,
      c.pdep, c.prow,
      CASE WHEN c.idx > 0 AND c.lat IS NOT NULL
           THEN gtfs_validation_distance_m(c.plat, c.plon, c.lat, c.lon) / 1000 ELSE 0 END AS term
    FROM ls c
  ) l
),
-- A pair is fast when (e.cum - s.cum) * 3600 / seconds > max_kph, and seconds >= e.arrival - s.departure
-- (gtfs_vr_stoptimes_seconds_between), so only when e.cum - k * e.arrival > s.cum - k * s.departure,
-- k = max_kph / 3600.
-- Only the end stop times with such an earlier start (1 mm of slack for rounding) are paired with their starts; the
-- speed itself is then computed as before. Pairing every stop time of a trip with every earlier one took most of
-- this rule's time.
-- A pair (s, e) is fast only when g_e - f_s > k * b, f = cum - k * departure, g = cum - k * arrival, b = 60 when every
-- time of the trip is on the minute (seconds then has its extra minute), else 0. When every stop time has both times
-- and departs no earlier than it arrives, g_e - f_s is at most the sum, over the stop times after s up to e, of
-- x = step - k * (arrival - previous departure). So a trip cannot fail when every x < -1e-6, or when it is on the
-- minute and its positive x sum to less than k * 60 - 1e-6 (1e-6 km covers rounding). Only the other trips get the
-- window: like Java's early exit, the far-stop pass does no work on a group that cannot fail it.
risky AS (
  SELECT g.tk FROM (
    SELECT s.*, CASE WHEN s.idx > 0 THEN s.step - s.max_kph / 3600 * (s.arrival_time - s.pdep) END AS x
    FROM seg s
  ) g
  GROUP BY g.tk
  HAVING NOT (
    coalesce(bool_and(g.arrival_time IS NOT NULL AND g.departure_time IS NOT NULL
                      AND g.departure_time >= g.arrival_time), false)
    AND (coalesce(max(g.x) < -1e-6, true)
         OR (bool_and(g.arrival_time % 60 = 0 AND g.departure_time % 60 = 0)
             AND coalesce(sum(greatest(coalesce(g.x, 0.0), 0.0)), 0.0) < max(g.max_kph) / 3600 * 60 - 1e-6)))
),
fast_end AS (
  SELECT b.* FROM (
    SELECT g.tk, g.idx, g.arrival_time, g.max_kph, g.cum,
      min(CASE WHEN g.departure_time IS NOT NULL THEN g.cum - g.max_kph / 3600 * g.departure_time END) OVER (
        PARTITION BY g.tk ORDER BY g.idx ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS start_bound
    FROM seg g
    WHERE g.tk IN (SELECT r.tk FROM risky r)
  ) b
  WHERE b.arrival_time IS NOT NULL AND b.start_bound < b.cum - b.max_kph / 3600 * b.arrival_time + 1e-6
),
-- The scan stops at the first event in (end ascending, start descending) order: an end stop time with an arrival
-- whose stop is missing, a fast pair whose start stop is missing, or a fast pair more than 10 km apart (reported).
far_event AS (
  SELECT e.tk, e.idx AS end_idx, e.idx AS start_idx, false AS report, NULL::DOUBLE AS speed_kph,
    NULL::DOUBLE AS distance_km
  FROM seg e WHERE e.arrival_time IS NOT NULL AND NOT e.stop_found
  UNION ALL
  SELECT p.tk, p.end_idx, p.start_idx, p.start_found, p.speed_kph, p.distance_km
  FROM (
    SELECT e.tk, e.idx AS end_idx, s.idx AS start_idx, s.stop_found AS start_found, e.cum - s.cum AS distance_km,
      (e.cum - s.cum) * 3600 / gtfs_vr_stoptimes_seconds_between(e.arrival_time, s.departure_time) AS speed_kph,
      e.max_kph
    FROM fast_end e JOIN seg s
      ON s.tk = e.tk AND s.idx < e.idx AND (NOT s.stop_found OR e.cum - s.cum > 10.0)
    WHERE s.departure_time IS NOT NULL
  ) p
  WHERE p.speed_kph > p.max_kph
),
far AS MATERIALIZED (
  SELECT * FROM far_event
  QUALIFY row_number() OVER (PARTITION BY tk ORDER BY end_idx, start_idx DESC) = 1
),
-- The stop times of every trip of a group with a far-stop notice (the lead trip included), by position.
far_st AS MATERIALIZED (
  SELECT x.trip_id, x.csv_row_number, x.stop_sequence, x.stop_id, x.arrival_time, x.departure_time,
    (row_number() OVER (
      PARTITION BY x.trip_id ORDER BY coalesce(x.stop_sequence, 0), x.csv_row_number) - 1)::INTEGER AS idx
  FROM gtfs_v_stop_times x
  WHERE x.trip_id IN (SELECT m.trip_id FROM far f JOIN member m ON m.lead_tk = f.tk WHERE f.report)
),
-- The two stop times of each consecutive notice. On a nice trip, every stop time after the first ends a pair with the
-- one before, whose distance is step (the same expression on the same two locations). On the other trips,
-- validateConsecutiveStops' walk: start_ok, whether the first stop time has a location and a departure (it does
-- nothing otherwise); prev, the last earlier stop time it accepts as an end (a location and an arrival), else the
-- first one, and stuck_before, how many of those lack a departure (the start sticks to the first accepted end without
-- a departure, and the first stop time has one).
irr_ls AS (
  SELECT g.tk, g.idx, g.csv_row_number, g.arrival_time, g.departure_time, p.lat, p.lon,
    first_value(p.lat IS NOT NULL AND g.departure_time IS NOT NULL) OVER (PARTITION BY g.tk ORDER BY g.idx)
      AS start_ok,
    coalesce(sum((p.lat IS NOT NULL AND g.arrival_time IS NOT NULL AND g.departure_time IS NULL)::INTEGER) OVER (
      PARTITION BY g.tk ORDER BY g.idx ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS stuck_before,
    coalesce(last_value(CASE WHEN p.lat IS NOT NULL AND g.arrival_time IS NOT NULL
                             THEN {'r': g.csv_row_number, 'd': g.departure_time, 'lat': p.lat, 'lon': p.lon} END
                        IGNORE NULLS) OVER (
      PARTITION BY g.tk ORDER BY g.idx ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),
      first_value({'r': g.csv_row_number, 'd': g.departure_time, 'lat': p.lat, 'lon': p.lon}) OVER (
      PARTITION BY g.tk ORDER BY g.idx)) AS prev
  FROM seg g
  JOIN gtfs_v_stop_times x ON x.csv_row_number = g.csv_row_number
  LEFT JOIN gtfs_vr_stoptimes_stop_latlng() p ON p.stop_id = x.stop_id
  WHERE NOT g.nice
),
irr_consecutive AS (
  SELECT r.*, CASE WHEN r.is_end THEN r.distance_km * 3600 / gtfs_vr_stoptimes_seconds_between(r.arrival_time, r.prev.d)
              END AS speed_kph
  FROM (
    SELECT q.*, CASE WHEN q.is_end THEN gtfs_validation_distance_m(q.prev.lat, q.prev.lon, q.lat, q.lon) / 1000
                END AS distance_km
    FROM (
      SELECT a.*, a.start_ok AND a.idx > 0 AND a.lat IS NOT NULL AND a.arrival_time IS NOT NULL
        AND a.stuck_before = 0 AS is_end
      FROM irr_ls a
    ) q
  ) r
),
fast_pair AS MATERIALIZED (
  SELECT f.tk, f.c_speed, f.c_dist, f.c_dep1, f.c_row1, f.c_row2 FROM (
    SELECT g.tk, g.step * 3600 / gtfs_vr_stoptimes_seconds_between(g.arrival_time, g.pdep) AS c_speed,
      g.step AS c_dist, g.pdep AS c_dep1, g.prow AS c_row1, g.csv_row_number AS c_row2, g.max_kph
    FROM seg g
    WHERE g.nice AND g.idx > 0
  ) f
  WHERE f.c_speed > f.max_kph
  UNION ALL
  SELECT c.tk, c.speed_kph, c.distance_km, c.prev.d, c.prev.r, c.csv_row_number
  FROM irr_consecutive c JOIN lead_trip lt ON lt.tk = c.tk
  WHERE c.speed_kph > lt.max_kph
),
pair_st AS (
  SELECT x.csv_row_number, x.stop_sequence, x.stop_id, x.arrival_time, p.stop_name
  FROM gtfs_v_stop_times x
  LEFT JOIN gtfs_vr_stoptimes_stop_latlng() p ON p.stop_id = x.stop_id
  WHERE x.csv_row_number IN (SELECT c_row1 FROM fast_pair UNION ALL SELECT c_row2 FROM fast_pair)
)
SELECT 'fast_travel_between_consecutive_stops' AS code, gtfs_validation_notice(json_object(
  'tripCsvRowNumber', m.trip_row, 'tripId', m.trip_id, 'routeId', coalesce(m.route_id, ''),
  'speedKph', c.c_speed, 'distanceKm', c.c_dist,
  'csvRowNumber1', c.c_row1, 'stopSequence1', s1.stop_sequence, 'stopId1', s1.stop_id,
  'stopName1', coalesce(s1.stop_name, ''), 'departureTime1', gtfs_validation_time_text(c.c_dep1),
  'csvRowNumber2', c.c_row2, 'stopSequence2', s2.stop_sequence, 'stopId2', s2.stop_id,
  'stopName2', coalesce(s2.stop_name, ''), 'arrivalTime2', gtfs_validation_time_text(s2.arrival_time))) AS notice
FROM fast_pair c
JOIN member m ON m.lead_tk = c.tk
JOIN pair_st s1 ON s1.csv_row_number = c.c_row1
JOIN pair_st s2 ON s2.csv_row_number = c.c_row2
UNION ALL
SELECT 'fast_travel_between_far_stops', gtfs_validation_notice(json_object(
  'tripCsvRowNumber', m.trip_row, 'tripId', m.trip_id, 'routeId', coalesce(m.route_id, ''),
  'speedKph', f.speed_kph, 'distanceKm', f.distance_km,
  'csvRowNumber1', s1.csv_row_number, 'stopSequence1', s1.stop_sequence, 'stopId1', s1.stop_id,
  'stopName1', coalesce(n1.stop_name, ''), 'departureTime1', gtfs_validation_time_text(coalesce(s1.departure_time, 0)),
  'csvRowNumber2', s2.csv_row_number, 'stopSequence2', s2.stop_sequence, 'stopId2', s2.stop_id,
  'stopName2', coalesce(n2.stop_name, ''), 'arrivalTime2', gtfs_validation_time_text(coalesce(s2.arrival_time, 0))))
FROM far f
JOIN member m ON m.lead_tk = f.tk
JOIN far_st s1 ON s1.trip_id = m.trip_id AND s1.idx = f.start_idx
JOIN far_st s2 ON s2.trip_id = m.trip_id AND s2.idx = f.end_idx
JOIN far_st l1 ON l1.trip_id = m.lead_trip_id AND l1.idx = f.start_idx
JOIN far_st l2 ON l2.trip_id = m.lead_trip_id AND l2.idx = f.end_idx
LEFT JOIN gtfs_vr_stoptimes_stop_latlng() n1 ON n1.stop_id = l1.stop_id
LEFT JOIN gtfs_vr_stoptimes_stop_latlng() n2 ON n2.stop_id = l2.stop_id
WHERE f.report;

-- ------------------------------------------------------------------------------------------------------ entry point

CREATE OR REPLACE MACRO gtfs_validate_rules_stop_times() AS TABLE
SELECT code, notice FROM gtfs_vr_stoptimes_pickup_drop_off_window()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_pickup_drop_off_type()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_geography_id()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_shape_dist_presence()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_increasing_distance()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_record()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_timepoint()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_trip_edge()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_arrival_departure()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_same_time()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_block_order()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_trip_usage()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_duplicate_trips()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_continuous_pickup_drop_off()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_trip_shape_id()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_bikes_allowance()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_block_route_type()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_trip_headsign()
UNION ALL SELECT code, notice FROM gtfs_vr_stoptimes_travel_speed();
