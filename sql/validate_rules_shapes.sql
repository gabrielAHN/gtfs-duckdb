-- Validation rules for shapes.txt (shapes workstream).
-- Macro section: only CREATE OR REPLACE MACRO statements. Helper macros are named gtfs_vr_<group>_*; the entry point
-- gtfs_validate_rules_shapes() returns (code VARCHAR, notice JSON), one row per notice. See docs/validation-internals.md.

-- MissingShapesFileValidator. Injects GtfsFeedContainer, so it runs only when every file is parsed. Fires when
-- shapes.txt is missing or has no entity, unless the feed has zone-based DRT (a stop time with trip_id and location_id
-- but no stop_id). Fixed-stops DRT needs location_groups.txt, which this port does not read (treated as absent).
CREATE OR REPLACE MACRO gtfs_vr_shapes_missing_file() AS TABLE
SELECT 'missing_recommended_file' AS code, gtfs_validation_notice(json_object('filename', 'shapes.txt')) AS notice
WHERE gtfs_validation_parsed(['stops.txt', 'pathways.txt', 'routes.txt', 'trips.txt', 'stop_times.txt', 'shapes.txt',
                              'calendar.txt', 'calendar_dates.txt'])
  AND NOT EXISTS (SELECT 1 FROM gtfs_v_shapes)
  AND NOT EXISTS (SELECT 1 FROM gtfs_v_stop_times st
                  WHERE st.trip_id IS NOT NULL AND st.location_id IS NOT NULL AND st.stop_id IS NULL);

-- Shape points as GtfsShapeTableContainer.byShapeId() returns them: sorted by shape_pt_sequence.
CREATE OR REPLACE MACRO gtfs_vr_shapes_points() AS TABLE
SELECT s.csv_row_number, s.shape_id, s.shape_pt_sequence, s.shape_dist_traveled,
       coalesce(s.shape_pt_lat, 0) AS lat, coalesce(s.shape_pt_lon, 0) AS lon,
       coalesce(s.shape_dist_traveled, 0) AS dist,
       row_number() OVER (PARTITION BY s.shape_id ORDER BY s.shape_pt_sequence, s.csv_row_number) AS pt_index
FROM gtfs_v_shapes s;

-- ShapeIncreasingDistanceValidator: consecutive points (by shape_pt_sequence) that both have shape_dist_traveled.
-- DecreasingShapeDistanceNotice is constructed as (current, previous) but called with (prev, curr): the notice's
-- csvRowNumber/shapeDistTraveled/shapePtSequence are the previous point's and its prev* fields the current point's.
-- One window sort, in gtfs_vr_shapes_points() order, over the shapes with a shape_dist_traveled only.
CREATE OR REPLACE MACRO gtfs_vr_shapes_increasing_distance() AS TABLE
WITH pairs AS (
  SELECT p.csv_row_number, p.shape_id, p.shape_pt_sequence, p.shape_dist_traveled,
         coalesce(p.shape_pt_lat, 0) AS lat, coalesce(p.shape_pt_lon, 0) AS lon,
         lag(p.csv_row_number) OVER w AS prev_row, lag(p.shape_dist_traveled) OVER w AS prev_dist,
         lag(p.shape_pt_sequence) OVER w AS prev_seq, lag(coalesce(p.shape_pt_lat, 0)) OVER w AS prev_lat,
         lag(coalesce(p.shape_pt_lon, 0)) OVER w AS prev_lon
  FROM gtfs_v_shapes p
  WHERE p.shape_id IN (SELECT shape_id FROM gtfs_v_shapes WHERE shape_dist_traveled IS NOT NULL)
  WINDOW w AS (PARTITION BY p.shape_id ORDER BY p.shape_pt_sequence, p.csv_row_number)
), checked AS (
  SELECT *, gtfs_validation_distance_m(lat, lon, prev_lat, prev_lon) AS gap_m
  FROM pairs
  WHERE prev_row IS NOT NULL AND prev_dist IS NOT NULL AND shape_dist_traveled IS NOT NULL
    AND prev_dist >= shape_dist_traveled
)
SELECT CASE
         WHEN prev_dist > shape_dist_traveled THEN 'decreasing_shape_distance'
         WHEN lon = prev_lon AND lat = prev_lat THEN 'equal_shape_distance_same_coordinates'
         WHEN gap_m >= 1.11 THEN 'equal_shape_distance_diff_coordinates'
         ELSE 'equal_shape_distance_diff_coordinates_distance_below_threshold' END AS code,
       CASE WHEN prev_dist > shape_dist_traveled THEN gtfs_validation_notice(json_object(
              'shapeId', shape_id, 'csvRowNumber', prev_row, 'shapeDistTraveled', prev_dist,
              'shapePtSequence', prev_seq, 'prevCsvRowNumber', csv_row_number,
              'prevShapeDistTraveled', shape_dist_traveled, 'prevShapePtSequence', shape_pt_sequence))
            ELSE gtfs_validation_notice(json_object(
              'shapeId', shape_id, 'csvRowNumber', csv_row_number, 'shapeDistTraveled', shape_dist_traveled,
              'shapePtSequence', shape_pt_sequence, 'prevCsvRowNumber', prev_row,
              'prevShapeDistTraveled', prev_dist, 'prevShapePtSequence', prev_seq,
              'actualDistanceBetweenShapePoints',
              CASE WHEN NOT (lon = prev_lon AND lat = prev_lat) THEN gap_m END)) END AS notice
FROM checked
WHERE gtfs_validation_parsed(['shapes.txt'])
  AND (prev_dist > shape_dist_traveled OR (lon = prev_lon AND lat = prev_lat) OR gap_m > 0);

-- SingleShapePointValidator
CREATE OR REPLACE MACRO gtfs_vr_shapes_single_point() AS TABLE
SELECT 'single_shape_point' AS code,
       gtfs_validation_notice(json_object('shapeId', shape_id, 'csvRowNumber', max(csv_row_number))) AS notice
FROM gtfs_v_shapes
WHERE gtfs_validation_parsed(['shapes.txt'])
GROUP BY shape_id
HAVING count(*) = 1;

-- ShapeUsageValidator: the first shapes.txt row of a shape_id no trip references.
CREATE OR REPLACE MACRO gtfs_vr_shapes_unused() AS TABLE
SELECT 'unused_shape' AS code,
       gtfs_validation_notice(json_object('shapeId', s.shape_id, 'csvRowNumber', min(s.csv_row_number))) AS notice
FROM gtfs_v_shapes s
WHERE gtfs_validation_parsed(['trips.txt', 'shapes.txt'])
  AND NOT EXISTS (SELECT 1 FROM gtfs_v_trips t WHERE coalesce(t.shape_id, '') = s.shape_id)
GROUP BY s.shape_id;

-- Stop times as GtfsStopTimeTableContainer.byTripId() returns them: sorted by stop_sequence.
CREATE OR REPLACE MACRO gtfs_vr_shapes_stop_times() AS TABLE
SELECT st.csv_row_number, st.trip_id, st.stop_id, st.stop_sequence, st.shape_dist_traveled,
       row_number() OVER (PARTITION BY st.trip_id ORDER BY st.stop_sequence, st.csv_row_number) AS st_index,
       count(*) OVER (PARTITION BY st.trip_id) AS st_count
FROM gtfs_v_stop_times st;

-- TripAndShapeDistanceValidator: the trip's last stop time (by stop_sequence) has a shape_dist_traveled greater than
-- the shape's largest one (first point with the maximum, by shape_pt_sequence). The distance is from that shape point
-- to the last stop's own coordinates. Like the Java, one maximum per shape and one last stop time per trip (hash
-- aggregates, keyed in gtfs_vr_shapes_points() / gtfs_vr_shapes_stop_times() order), and only for the trips whose
-- shape has a nonzero maximum. csvRowNumber is the trip's row in trips.txt.
CREATE OR REPLACE MACRO gtfs_vr_shapes_trip_distance() AS TABLE
WITH shape_max AS (
  -- A shape without any shape_dist_traveled has a zero maximum: skipped before aggregating.
  SELECT shape_id, max(coalesce(shape_dist_traveled, 0)) AS dist
  FROM gtfs_v_shapes
  WHERE shape_id IN (SELECT shape_id FROM gtfs_v_shapes WHERE shape_dist_traveled IS NOT NULL)
  GROUP BY shape_id
), max_shape AS (
  SELECT p.shape_id, m.dist,
         arg_min({'lat': coalesce(p.shape_pt_lat, 0), 'lon': coalesce(p.shape_pt_lon, 0)},
                 {'n': p.shape_pt_sequence IS NULL, 'q': coalesce(p.shape_pt_sequence, 0), 'r': p.csv_row_number}) AS ll
  FROM gtfs_v_shapes p
  JOIN shape_max m ON m.shape_id = p.shape_id AND m.dist = coalesce(p.shape_dist_traveled, 0)
  WHERE m.dist <> 0
  GROUP BY p.shape_id, m.dist
), trip_shape AS (
  SELECT t.csv_row_number, t.trip_id, coalesce(t.shape_id, '') AS shape_id, ms.dist AS shape_dist, ms.ll
  FROM gtfs_v_trips t
  JOIN max_shape ms ON ms.shape_id = coalesce(t.shape_id, '')
), last_stop AS (
  SELECT trip_id,
         arg_max({'stop_id': stop_id, 'dist': coalesce(shape_dist_traveled, 0)},
                 {'n': stop_sequence IS NULL, 'q': coalesce(stop_sequence, 0), 'r': csv_row_number}) AS ls
  FROM gtfs_v_stop_times
  WHERE trip_id IN (SELECT coalesce(trip_id, '') FROM trip_shape)
  GROUP BY trip_id
), found AS (
  SELECT t.csv_row_number, t.trip_id, t.shape_id, ls.ls.dist AS trip_dist, t.shape_dist,
         gtfs_validation_distance_m(t.ll.lat, t.ll.lon, coalesce(s.stop_lat, 0), coalesce(s.stop_lon, 0)) AS gap_m
  FROM trip_shape t
  JOIN last_stop ls ON ls.trip_id = coalesce(t.trip_id, '')
  JOIN (SELECT DISTINCT ON (stop_id) * FROM gtfs_v_stops ORDER BY stop_id, csv_row_number) s
    ON s.stop_id = coalesce(ls.ls.stop_id, '')
  WHERE ls.ls.dist > t.shape_dist
)
SELECT CASE WHEN gap_m > 11.1 THEN 'trip_distance_exceeds_shape_distance'
            ELSE 'trip_distance_exceeds_shape_distance_below_threshold' END AS code,
       gtfs_validation_notice(json_object('tripId', trip_id, 'csvRowNumber', csv_row_number, 'shapeId', shape_id,
         'maxTripDistanceTraveled', trip_dist, 'maxShapeDistanceTraveled', shape_dist, 'geoDistanceToShape', gap_m))
         AS notice
FROM found
WHERE gtfs_validation_parsed(['trips.txt', 'stop_times.txt', 'stops.txt', 'shapes.txt']);

-- TripWithShapeDistTraveledButNoShapeDistancesValidator: per trip_id of stop_times.txt, the first stop time (by
-- stop_sequence) with shape_dist_traveled, the trip has a shape_id whose points do not all have shape_dist_traveled.
-- Only the stop times of trips whose shape misses distances are read (the Java checks the shape once per shape).
CREATE OR REPLACE MACRO gtfs_vr_shapes_trip_dist_no_shape_dist() AS TABLE
WITH shape_missing AS (
  SELECT shape_id FROM gtfs_v_shapes GROUP BY shape_id HAVING count(*) > count(shape_dist_traveled)
), trip AS (
  SELECT DISTINCT ON (trip_id) * FROM gtfs_v_trips ORDER BY trip_id, csv_row_number
), cand AS (
  SELECT t.* FROM trip t JOIN shape_missing m ON m.shape_id = t.shape_id WHERE t.shape_id <> ''
), first_dist AS (
  SELECT trip_id,
         arg_min(csv_row_number,
                 {'n': stop_sequence IS NULL, 'q': coalesce(stop_sequence, 0), 'r': csv_row_number}) AS st_row
  FROM gtfs_v_stop_times
  WHERE shape_dist_traveled IS NOT NULL
    AND trip_id IN (SELECT trip_id FROM gtfs_v_trips WHERE shape_id IN (SELECT shape_id FROM shape_missing))
  GROUP BY trip_id
)
SELECT 'trip_with_shape_dist_traveled_but_no_shape_distances' AS code,
       gtfs_validation_notice(json_object('tripCsvRowNumber', t.csv_row_number, 'tripId', t.trip_id,
         'shapeId', t.shape_id, 'stopTimeCsvRowNumber', f.st_row)) AS notice
FROM first_dist f
JOIN cand t ON t.trip_id = f.trip_id
WHERE gtfs_validation_parsed(['trips.txt', 'stop_times.txt', 'shapes.txt'])
  AND gtfs_validation_has_column('stop_times.txt', 'shape_dist_traveled');

-- ShapeToStopMatchingValidator (util/shape/*). S2 points are unit vectors (S2LatLng.toPoint), S2Point.angle(a, b) is
-- atan2(|a x b|, a . b) and S2Earth.getDistanceMeters(S2Point, S2Point) is that angle times 6,371,010 m.
CREATE OR REPLACE MACRO gtfs_vr_shapes_angle(p_ax, p_ay, p_az, p_bx, p_by, p_bz) AS (
  atan2(sqrt((p_ay * p_bz - p_az * p_by) * (p_ay * p_bz - p_az * p_by)
           + (p_az * p_bx - p_ax * p_bz) * (p_az * p_bx - p_ax * p_bz)
           + (p_ax * p_by - p_ay * p_bx) * (p_ax * p_by - p_ay * p_bx)),
        p_ax * p_bx + p_ay * p_by + p_az * p_bz)
);

-- ShapePoints.fromGtfsShape: idx is the 0-based point index (gtfs_vr_shapes_points().pt_index - 1), ud the user
-- distance (running maximum of shape_dist_traveled, from 0), geo the geo distance (sum of the S2LatLng distances
-- between consecutive points), (x, y, z) the S2Point and (b_x, b_y, b_z) the next point's (NULL for the last one).
-- Two window sorts: the point order, then the running sums.
CREATE OR REPLACE MACRO gtfs_vr_shapes_match_points() AS TABLE
WITH p0 AS (
  SELECT shape_id, shape_pt_sequence, csv_row_number, coalesce(shape_pt_lat, 0) AS lat,
         coalesce(shape_pt_lon, 0) AS lon, coalesce(shape_dist_traveled, 0) AS dist
  FROM gtfs_v_shapes
), p1 AS (
  SELECT *, cos(lon * 0.017453292519943295) * cos(lat * 0.017453292519943295) AS x,
         sin(lon * 0.017453292519943295) * cos(lat * 0.017453292519943295) AS y, sin(lat * 0.017453292519943295) AS z
  FROM p0
), p AS (
  SELECT shape_id, row_number() OVER w - 1 AS idx, lat, lon, dist, x, y, z,
         lag(lat) OVER w AS prev_lat, lag(lon) OVER w AS prev_lon,
         lead(x) OVER w AS b_x, lead(y) OVER w AS b_y, lead(z) OVER w AS b_z
  FROM p1
  WINDOW w AS (PARTITION BY shape_id ORDER BY shape_pt_sequence, csv_row_number)
), q AS (
  SELECT *, CASE WHEN prev_lat IS NULL THEN 0.0
                 ELSE greatest(0.0, gtfs_validation_distance_m(prev_lat, prev_lon, lat, lon)) END AS step
  FROM p
)
SELECT shape_id, idx, greatest(0.0, max(dist) OVER w) AS ud, sum(step) OVER w AS geo, x, y, z, b_x, b_y, b_z
FROM q
WINDOW w AS (PARTITION BY shape_id ORDER BY idx ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW);

-- The side, on the unit sphere, of the cubic cells that gtfs_vr_shapes_stop_matching uses to find the segments of a
-- shape near a stop: 500 m.
CREATE OR REPLACE MACRO gtfs_vr_shapes_cell() AS (500.0 / 6371010.0);

-- One assignment step of StopToShapeMatcher.findBestMatches for list_reduce. Each element is
-- {k, cands, assigns, fail, fm, pm}: the stop's index and potential matches. The accumulator carries the best
-- feasible assignment ending at each match of the previous stop (constructBestIncrementalAssignments), each as
-- {score, maxg, last, far}: last is the match chosen for the previous stop and far the matches chosen so far that are
-- more than 100 m from their stop, with the stop's index (all isValidStopsToShapeMatchFromUserDistance reads of the
-- path; copying the whole path at every step made the step quadratic in the stops of a trip). When no match of stop k
-- is feasible, fail = k, fm is the stop's closest match and pm the previous stop's match in the best-scoring
-- assignment (constructOutOfOrderError), and the accumulator is carried unchanged.
CREATE OR REPLACE MACRO gtfs_vr_shapes_assign_step(acc, el) AS (
  CASE WHEN acc.fail IS NOT NULL THEN acc
  -- One assignment and one potential match (most steps): the general branch below, without its lambdas.
  WHEN len(acc.assigns) = 1 AND len(el.cands) = 1 AND el.cands[1].g IS NOT NULL AND el.cands[1].d IS NOT NULL
       AND acc.assigns[1].score IS NOT NULL AND acc.assigns[1].maxg IS NOT NULL THEN
    CASE WHEN NOT (acc.assigns[1].maxg > el.cands[1].g)
      THEN {'k': el.k, 'cands': []::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)[],
            'assigns': [{'score': acc.assigns[1].score + el.cands[1].d, 'maxg': el.cands[1].g, 'last': el.cands[1],
                         'far': CASE WHEN el.cands[1].d > 100.0
                                     THEN list_append(acc.assigns[1].far, {'k': el.k, 'm': el.cands[1]})
                                     ELSE acc.assigns[1].far END}],
            'fail': NULL::BIGINT, 'fm': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE), 'pm': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)}
      ELSE {'k': el.k, 'cands': []::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)[], 'assigns': acc.assigns, 'fail': el.k, 'fm': el.cands[1],
            'pm': acc.assigns[1].last} END
  ELSE list_transform(
    [list_filter(list_transform(el.cands, lambda cc: list_transform(
        [list_filter(acc.assigns, lambda pp: NOT (pp.maxg > cc.g))],
        lambda ff: CASE WHEN len(ff) = 0 THEN NULL ELSE list_transform(
          [list_filter(ff, lambda p2: p2.score = list_min(list_transform(ff, lambda q2: q2.score)))[1]],
          lambda bb: {'score': bb.score + cc.d, 'maxg': cc.g, 'last': cc,
                      'far': CASE WHEN cc.d > 100.0 THEN list_append(bb.far, {'k': el.k, 'm': cc}) ELSE bb.far END})[1]
        END)[1]),
      lambda xx: xx IS NOT NULL)],
    lambda nx: CASE WHEN len(nx) > 0
      THEN {'k': el.k, 'cands': []::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)[], 'assigns': nx, 'fail': NULL::BIGINT, 'fm': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE), 'pm': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)}
      ELSE {'k': el.k, 'cands': []::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)[], 'assigns': acc.assigns, 'fail': el.k,
            'fm': list_filter(el.cands, lambda c3: c3.d = list_min(list_transform(el.cands, lambda q3: q3.d)))[1],
            'pm': list_filter(acc.assigns,
                    lambda p4: p4.score = list_min(list_transform(acc.assigns, lambda q4: q4.score)))[1].last}
      END)[1]
  END
);

-- ShapeToStopMatchingValidator.validate: per shape, the trips using it (trips.txt order), skipping a trip whose stop
-- times (stop_id, shape_dist_traveled) equal an earlier trip's (tripHash, checked before the route) and a trip whose
-- route is missing. Returns one row per reported problem.
CREATE OR REPLACE MACRO gtfs_vr_shapes_stop_matching() AS TABLE
WITH pts AS MATERIALIZED (
  SELECT * FROM gtfs_vr_shapes_match_points()
), shapes AS (
  SELECT shape_id, count(*) AS n_pts, arg_max(ud, idx) AS last_ud FROM pts GROUP BY shape_id
), stop_first AS (
  SELECT DISTINCT ON (stop_id) stop_id, coalesce(stop_name, '') AS stop_name, stop_lat, stop_lon, parent_station
  FROM gtfs_v_stops WHERE stop_id IS NOT NULL ORDER BY stop_id, csv_row_number
), stop_loc AS (
  -- StopUtil.getStopOrParentLatLng: the stop's coordinates, else its parent's, else its grandparent's, else (0, 0).
  SELECT s0.stop_id, s0.stop_name,
         CASE WHEN s0.stop_lat IS NOT NULL AND s0.stop_lon IS NOT NULL THEN s0.stop_lat
              WHEN s1.stop_lat IS NOT NULL AND s1.stop_lon IS NOT NULL THEN s1.stop_lat
              WHEN s2.stop_lat IS NOT NULL AND s2.stop_lon IS NOT NULL THEN s2.stop_lat ELSE 0.0 END AS s_lat,
         CASE WHEN s0.stop_lat IS NOT NULL AND s0.stop_lon IS NOT NULL THEN s0.stop_lon
              WHEN s1.stop_lat IS NOT NULL AND s1.stop_lon IS NOT NULL THEN s1.stop_lon
              WHEN s2.stop_lat IS NOT NULL AND s2.stop_lon IS NOT NULL THEN s2.stop_lon ELSE 0.0 END AS s_lon
  FROM stop_first s0
  LEFT JOIN stop_first s1 ON s1.stop_id = s0.parent_station
  LEFT JOIN stop_first s2 ON s2.stop_id = s1.parent_station
), stop_hash AS MATERIALIZED (
  -- Whether hash(stop_id) tells every stop_id of stop_times.txt apart (it almost always does).
  SELECT count(*) = count(DISTINCT hash(s)) AS exact
  FROM (SELECT DISTINCT coalesce(stop_id, '') AS s FROM gtfs_v_stop_times)
), pat_h AS (
  -- Each trip's (stop_id, shape_dist_traveled) list in stop_sequence order. list_sort over the unordered list: a
  -- list(... ORDER BY ...) aggregate keeps a sort state per trip and ran out of memory on large feeds. The stop_id
  -- is carried as its hash, which is exact when stop_hash says so: fixed-width elements are faster to collect and
  -- group (Paris, 1 thread: 1.3 s instead of 2.2 s for first_trips).
  SELECT x.trip_id,
         list_transform(list_sort(list({'q': x.stop_sequence, 'r': x.csv_row_number, 'h': hash(coalesce(x.stop_id, '')),
                                        'd': coalesce(x.shape_dist_traveled, 0.0)}), 'ASC', 'NULLS LAST'),
                        lambda e: {'h': e.h, 'd': e.d}) AS pattern
  FROM gtfs_v_stop_times x GROUP BY x.trip_id
), pat_s AS (
  -- The same with the stop_id itself, only read when two stop_ids share a hash.
  SELECT x.trip_id,
         list_transform(list_sort(list({'q': x.stop_sequence, 'r': x.csv_row_number, 's': coalesce(x.stop_id, ''),
                                        'd': coalesce(x.shape_dist_traveled, 0.0)}), 'ASC', 'NULLS LAST'),
                        lambda e: {'s': e.s, 'd': e.d}) AS pattern
  FROM gtfs_v_stop_times x WHERE NOT (SELECT exact FROM stop_hash) GROUP BY x.trip_id
), first_trips AS (
  -- tripHash: the first trip (trips.txt order) of each shape and stop pattern.
  SELECT min(t.csv_row_number) AS trip_row
  FROM gtfs_v_trips t
  JOIN shapes s ON s.shape_id = coalesce(t.shape_id, '')
  JOIN pat_h p ON p.trip_id = coalesce(t.trip_id, '')
  WHERE (SELECT exact FROM stop_hash)
  GROUP BY coalesce(t.shape_id, ''), p.pattern
  UNION ALL
  SELECT min(t.csv_row_number) AS trip_row
  FROM gtfs_v_trips t
  JOIN shapes s ON s.shape_id = coalesce(t.shape_id, '')
  JOIN pat_s p ON p.trip_id = coalesce(t.trip_id, '')
  GROUP BY coalesce(t.shape_id, ''), p.pattern
), jobs AS MATERIALIZED (
  SELECT t.csv_row_number AS trip_row, coalesce(t.trip_id, '') AS trip_id, coalesce(t.shape_id, '') AS shape_id,
         r.route_type
  FROM first_trips f
  JOIN gtfs_v_trips t ON t.csv_row_number = f.trip_row
  JOIN (SELECT DISTINCT ON (route_id) route_id, route_type FROM gtfs_v_routes WHERE route_id IS NOT NULL
        ORDER BY route_id, csv_row_number) r ON r.route_id = coalesce(t.route_id, '')
), st AS MATERIALIZED (
  -- gtfs_vr_shapes_stop_times(), only for the trips matched.
  SELECT x.csv_row_number, x.trip_id, x.stop_id, x.stop_sequence, x.shape_dist_traveled,
         row_number() OVER (PARTITION BY x.trip_id ORDER BY x.stop_sequence, x.csv_row_number) AS st_index,
         count(*) OVER (PARTITION BY x.trip_id) AS st_count
  FROM gtfs_v_stop_times x
  WHERE x.trip_id IN (SELECT j.trip_id FROM jobs j)
), job_stops AS MATERIALIZED (
  -- StopPoints.fromStopTimes: rail (route_type 2) first and last stops are large stations (threshold x 4).
  SELECT j.trip_row, j.trip_id, j.shape_id, st.st_index - 1 AS k, st.st_count AS n_st, st.csv_row_number AS st_row,
         coalesce(st.stop_id, '') AS stop_id, coalesce(l.stop_name, '') AS stop_name,
         coalesce(st.shape_dist_traveled, 0.0) AS sud, coalesce(l.s_lat, 0.0) AS s_lat, coalesce(l.s_lon, 0.0) AS s_lon,
         CASE WHEN j.route_type = 2 AND (st.st_index = 1 OR st.st_index = st.st_count) THEN 100.0 * 4.0
              ELSE 100.0 END AS maxd
  FROM jobs j
  JOIN st ON st.trip_id = j.trip_id
  LEFT JOIN stop_loc l ON l.stop_id = st.stop_id
), pairs AS MATERIALIZED (
  -- Potential matches only depend on the shape, the stop's location and the distance threshold.
  SELECT row_number() OVER () AS pair_id, shape_id, s_lat, s_lon, maxd,
         cos(s_lon * 0.017453292519943295) * cos(s_lat * 0.017453292519943295) AS s_x,
         sin(s_lon * 0.017453292519943295) * cos(s_lat * 0.017453292519943295) AS s_y,
         sin(s_lat * 0.017453292519943295) AS s_z
  FROM (SELECT DISTINCT shape_id, s_lat, s_lon, maxd FROM job_stops)
), seg_ab AS (
  -- The segments (i, i + 1) of the matched shapes.
  SELECT shape_id, idx AS i, geo, x AS a_x, y AS a_y, z AS a_z, b_x, b_y, b_z
  FROM pts WHERE shape_id IN (SELECT DISTINCT shape_id FROM pairs)
), seg_u AS (
  SELECT *, b_x + a_x AS u_x, b_y + a_y AS u_y, b_z + a_z AS u_z, b_x - a_x AS v_x, b_y - a_y AS v_y, b_z - a_z AS v_z
  FROM seg_ab WHERE b_x IS NOT NULL
), seg_n AS (
  -- The edge normal S2.robustCrossProd(a, b) = (b + a) x (b - a) that S2EdgeUtil.getClosestPoint(x, a, b) projects on,
  -- and the chord |b - a|.
  SELECT shape_id, i, geo, a_x, a_y, a_z, b_x, b_y, b_z, v_x, v_y, v_z,
         u_y * v_z - u_z * v_y AS n_x, u_z * v_x - u_x * v_z AS n_y, u_x * v_y - u_y * v_x AS n_z,
         sqrt(v_x * v_x + v_y * v_y + v_z * v_z) AS chord
  FROM seg_u
), segs AS NOT MATERIALIZED (
  -- Not materialized: recomputing from pts is cheaper than holding 22 columns per segment (peak memory).
  -- (m_x, m_y, m_z) and rho: a ball holding the arc, the chord's midpoint and half the chord plus the arc's distance
  -- from its chord, 1 - cos(angle / 2) <= chord^2 / 4 (plus 1e-9 for rounding). k: cell-long pieces of the chord.
  SELECT shape_id, i, geo, a_x, a_y, a_z, b_x, b_y, b_z, v_x, v_y, v_z, n_x, n_y, n_z, chord,
         n_x * n_x + n_y * n_y + n_z * n_z AS n2, (a_x + b_x) / 2.0 AS m_x, (a_y + b_y) / 2.0 AS m_y,
         (a_z + b_z) / 2.0 AS m_z, chord / 2.0 + chord * chord / 4.0 + 1e-9 AS rho,
         greatest(1, ceil(chord / gtfs_vr_shapes_cell()))::BIGINT AS k
  FROM seg_n
), pair_cells AS (
  -- Every point within maxd of the stop is within maxd / R of it on each axis (a chord is shorter than its arc): the
  -- cells of that cube, with 1 m of slack.
  SELECT pair_id, shape_id, maxd, s_x, s_y, s_z, xlo, ylo, zlo, cx, cy, unnest(range(zlo, zhi + 1)) AS cz
  FROM (SELECT *, unnest(range(ylo, yhi + 1)) AS cy
        FROM (SELECT *, unnest(range(xlo, xhi + 1)) AS cx
              FROM (SELECT pair_id, shape_id, maxd, s_x, s_y, s_z,
                           floor((s_x - (maxd + 1.0) / 6371010.0) / gtfs_vr_shapes_cell())::BIGINT AS xlo,
                           floor((s_x + (maxd + 1.0) / 6371010.0) / gtfs_vr_shapes_cell())::BIGINT AS xhi,
                           floor((s_y - (maxd + 1.0) / 6371010.0) / gtfs_vr_shapes_cell())::BIGINT AS ylo,
                           floor((s_y + (maxd + 1.0) / 6371010.0) / gtfs_vr_shapes_cell())::BIGINT AS yhi,
                           floor((s_z - (maxd + 1.0) / 6371010.0) / gtfs_vr_shapes_cell())::BIGINT AS zlo,
                           floor((s_z + (maxd + 1.0) / 6371010.0) / gtfs_vr_shapes_cell())::BIGINT AS zhi
                    FROM pairs)))
), seg_pieces AS (
  -- Each segment up to 50 cells long, cut into k pieces at most a cell long: the points a + (b - a) j / k on its
  -- chord, normalized, lie on its arc in order, so the arc is the union of the arcs between consecutive ones. Longer
  -- segments are compared with every stop of their shape. Only the keys and the ball go through the grid (memory).
  SELECT shape_id, i, k, m_x, m_y, m_z, rho, a_x + v_x * (j::DOUBLE / k) AS p_x, a_y + v_y * (j::DOUBLE / k) AS p_y,
         a_z + v_z * (j::DOUBLE / k) AS p_z, a_x + v_x * ((j + 1)::DOUBLE / k) AS q_x,
         a_y + v_y * ((j + 1)::DOUBLE / k) AS q_y, a_z + v_z * ((j + 1)::DOUBLE / k) AS q_z
  FROM (SELECT shape_id, i, k, m_x, m_y, m_z, rho, a_x, a_y, a_z, v_x, v_y, v_z, unnest(range(k)) AS j
        FROM segs WHERE chord <= 50 * gtfs_vr_shapes_cell())
), piece_ends AS (
  SELECT shape_id, i, k, m_x, m_y, m_z, rho, p_x / pn AS p_x, p_y / pn AS p_y, p_z / pn AS p_z,
         q_x / qn AS q_x, q_y / qn AS q_y, q_z / qn AS q_z
  FROM (SELECT *, sqrt(p_x * p_x + p_y * p_y + p_z * p_z) AS pn, sqrt(q_x * q_x + q_y * q_y + q_z * q_z) AS qn
        FROM seg_pieces)
), piece_box AS (
  -- The arc between unit vectors p and q is within 1 - cos(angle / 2) <= |q - p|^2 / 4 of their chord, so inside
  -- the box of p and q grown by that (plus 1e-9 for rounding).
  SELECT shape_id, i, k, m_x, m_y, m_z, rho,
         floor((least(p_x, q_x) - mg) / gtfs_vr_shapes_cell())::BIGINT AS xlo, floor((greatest(p_x, q_x) + mg) / gtfs_vr_shapes_cell())::BIGINT AS xhi,
         floor((least(p_y, q_y) - mg) / gtfs_vr_shapes_cell())::BIGINT AS ylo, floor((greatest(p_y, q_y) + mg) / gtfs_vr_shapes_cell())::BIGINT AS yhi,
         floor((least(p_z, q_z) - mg) / gtfs_vr_shapes_cell())::BIGINT AS zlo, floor((greatest(p_z, q_z) + mg) / gtfs_vr_shapes_cell())::BIGINT AS zhi
  FROM (SELECT *, ((q_x - p_x) * (q_x - p_x) + (q_y - p_y) * (q_y - p_y) + (q_z - p_z) * (q_z - p_z)) / 4.0 + 1e-9 AS mg
        FROM piece_ends)
), seg_cells AS (
  SELECT shape_id, i, k, xlo, ylo, zlo, cx, cy, cz, m_x, m_y, m_z, rho
  FROM (SELECT *, unnest(range(zlo, zhi + 1)) AS cz
        FROM (SELECT *, unnest(range(ylo, yhi + 1)) AS cy
              FROM (SELECT *, unnest(range(xlo, xhi + 1)) AS cx FROM piece_box)))
), cell_hits AS MATERIALIZED (
  -- The segments whose ball is within maxd of the stop (with 1 m of slack): every segment within maxd. A one-piece
  -- segment and a stop share a box of cells, met once at its lowest corner.
  SELECT pc.pair_id, pc.shape_id, sc.i, sc.k
  FROM pair_cells pc
  JOIN seg_cells sc ON sc.shape_id = pc.shape_id AND sc.cx = pc.cx AND sc.cy = pc.cy AND sc.cz = pc.cz
  WHERE (pc.s_x - sc.m_x) * (pc.s_x - sc.m_x) + (pc.s_y - sc.m_y) * (pc.s_y - sc.m_y)
          + (pc.s_z - sc.m_z) * (pc.s_z - sc.m_z)
        <= (sc.rho + (pc.maxd + 1.0) / 6371010.0) * (sc.rho + (pc.maxd + 1.0) / 6371010.0)
    AND (sc.k > 1 OR (sc.cx = greatest(pc.xlo, sc.xlo) AND sc.cy = greatest(pc.ylo, sc.ylo)
                      AND sc.cz = greatest(pc.zlo, sc.zlo)))
), near_ids AS (
  SELECT pair_id, shape_id, i FROM cell_hits WHERE k = 1
  UNION ALL
  SELECT DISTINCT pair_id, shape_id, i FROM cell_hits WHERE k > 1
  UNION ALL
  SELECT pr.pair_id, pr.shape_id, sg.i
  FROM pairs pr JOIN segs sg ON sg.shape_id = pr.shape_id
  WHERE sg.chord > 50 * gtfs_vr_shapes_cell()
    AND (pr.s_x - sg.m_x) * (pr.s_x - sg.m_x) + (pr.s_y - sg.m_y) * (pr.s_y - sg.m_y)
          + (pr.s_z - sg.m_z) * (pr.s_z - sg.m_z)
        <= (sg.rho + (pr.maxd + 1.0) / 6371010.0) * (sg.rho + (pr.maxd + 1.0) / 6371010.0)
), near AS (
  SELECT pr.pair_id, pr.maxd, pr.s_x, pr.s_y, pr.s_z, sg.i, sg.geo, sg.a_x, sg.a_y, sg.a_z, sg.b_x, sg.b_y, sg.b_z,
         sg.n_x, sg.n_y, sg.n_z, sg.n2
  FROM near_ids ni
  JOIN segs sg ON sg.shape_id = ni.shape_id AND sg.i = ni.i
  JOIN pairs pr ON pr.pair_id = ni.pair_id
), proj AS (
  SELECT *, CASE WHEN n2 = 0 THEN 0.0 ELSE (s_x * n_x + s_y * n_y + s_z * n_z) / n2 END AS t
  FROM near
), proj2 AS (
  SELECT *, s_x - n_x * t AS p_x, s_y - n_y * t AS p_y, s_z - n_z * t AS p_z FROM proj
), proj3 AS (
  -- S2EdgeUtil.getClosestPoint: the projection when it falls inside the edge, else the closer endpoint.
  SELECT *,
         n2 <> 0
           AND a_x * (p_y * n_z - p_z * n_y) + a_y * (p_z * n_x - p_x * n_z) + a_z * (p_x * n_y - p_y * n_x) > 0
           AND b_x * (n_y * p_z - n_z * p_y) + b_y * (n_z * p_x - n_x * p_z) + b_z * (n_x * p_y - n_y * p_x) > 0
           AS inside,
         (s_x - a_x) * (s_x - a_x) + (s_y - a_y) * (s_y - a_y) + (s_z - a_z) * (s_z - a_z)
           <= (s_x - b_x) * (s_x - b_x) + (s_y - b_y) * (s_y - b_y) + (s_z - b_z) * (s_z - b_z) AS a_closer,
         1.0 / sqrt(p_x * p_x + p_y * p_y + p_z * p_z) AS p_inv
  FROM proj2
), proj4 AS (
  SELECT pair_id, maxd, s_x, s_y, s_z, i, geo, a_x, a_y, a_z, b_x, b_y, b_z,
         CASE WHEN inside THEN p_x * p_inv WHEN a_closer THEN a_x ELSE b_x END AS c_x,
         CASE WHEN inside THEN p_y * p_inv WHEN a_closer THEN a_y ELSE b_y END AS c_y,
         CASE WHEN inside THEN p_z * p_inv WHEN a_closer THEN a_z ELSE b_z END AS c_z
  FROM proj3
), seg_d AS (
  SELECT pair_id, maxd, i,
         gtfs_vr_shapes_angle(s_x, s_y, s_z, c_x, c_y, c_z) * 6371010.0 AS d,
         gtfs_vr_shapes_angle(s_x, s_y, s_z, b_x, b_y, b_z) * 6371010.0 AS e,
         {'g': geo + gtfs_vr_shapes_angle(c_x, c_y, c_z, a_x, a_y, a_z) * 6371010.0,
          'd': gtfs_vr_shapes_angle(s_x, s_y, s_z, c_x, c_y, c_z) * 6371010.0,
          'i': i::BIGINT, 't': 0::INTEGER, 'f': 0.0::DOUBLE} AS m
  FROM proj4
), seg_w AS (
  -- ShapePoints.matchesFromLocation: one local match per run of segments within maxd, a new run starting where the
  -- previous segment is not within maxd, or was getting further away and this one comes back closer than its end.
  SELECT *, lag(i) OVER w AS prev_i, lag(d) OVER w AS prev_d, lag(e) OVER w AS prev_e
  FROM seg_d WHERE d <= maxd
  WINDOW w AS (PARTITION BY pair_id ORDER BY i)
), seg_g AS (
  SELECT *, sum(CASE WHEN prev_i IS NULL OR prev_i <> i - 1 OR (prev_e > prev_d AND d < prev_e) THEN 1 ELSE 0 END)
              OVER (PARTITION BY pair_id ORDER BY i ROWS UNBOUNDED PRECEDING) AS grp
  FROM seg_w
), local_matches AS (
  SELECT pair_id, grp, min(i) AS i, arg_min(m, {'d': d, 'i': i}) AS m FROM seg_g GROUP BY pair_id, grp
), pair_matches AS MATERIALIZED (
  -- list_sort over {i, m} rather than list(m ORDER BY i): the same list, but an ordered aggregate
  -- buffers and sorts every group's rows, and in DuckDB-WASM (no spilling) that ran CTA out of 3.5 GB.
  SELECT pair_id, list_transform(list_sort(list({'i': i, 'm': m})), lambda e: e.m) AS cands, count(*) AS cnt,
         arg_min(m, {'d': m.d, 'i': i}) AS best
  FROM local_matches GROUP BY pair_id
), far_proj AS (
  -- A stop with no segment within maxd: the closest point of the whole shape, as above (the same expressions).
  SELECT pr.pair_id, pr.s_x, pr.s_y, pr.s_z, sg.i, sg.geo, sg.a_x, sg.a_y, sg.a_z, sg.b_x, sg.b_y, sg.b_z,
         sg.n_x, sg.n_y, sg.n_z, sg.n2,
         CASE WHEN sg.n2 = 0 THEN 0.0 ELSE (pr.s_x * sg.n_x + pr.s_y * sg.n_y + pr.s_z * sg.n_z) / sg.n2 END AS t
  FROM (SELECT * FROM pairs WHERE pair_id NOT IN (SELECT pair_id FROM pair_matches)) pr
  JOIN segs sg ON sg.shape_id = pr.shape_id
), far_proj2 AS (
  SELECT *, s_x - n_x * t AS p_x, s_y - n_y * t AS p_y, s_z - n_z * t AS p_z FROM far_proj
), far_proj3 AS (
  SELECT *,
         n2 <> 0
           AND a_x * (p_y * n_z - p_z * n_y) + a_y * (p_z * n_x - p_x * n_z) + a_z * (p_x * n_y - p_y * n_x) > 0
           AND b_x * (n_y * p_z - n_z * p_y) + b_y * (n_z * p_x - n_x * p_z) + b_z * (n_x * p_y - n_y * p_x) > 0
           AS inside,
         (s_x - a_x) * (s_x - a_x) + (s_y - a_y) * (s_y - a_y) + (s_z - a_z) * (s_z - a_z)
           <= (s_x - b_x) * (s_x - b_x) + (s_y - b_y) * (s_y - b_y) + (s_z - b_z) * (s_z - b_z) AS a_closer,
         1.0 / sqrt(p_x * p_x + p_y * p_y + p_z * p_z) AS p_inv
  FROM far_proj2
), far_proj4 AS (
  SELECT pair_id, s_x, s_y, s_z, i, geo, a_x, a_y, a_z,
         CASE WHEN inside THEN p_x * p_inv WHEN a_closer THEN a_x ELSE b_x END AS c_x,
         CASE WHEN inside THEN p_y * p_inv WHEN a_closer THEN a_y ELSE b_y END AS c_y,
         CASE WHEN inside THEN p_z * p_inv WHEN a_closer THEN a_z ELSE b_z END AS c_z
  FROM far_proj3
), far_d AS (
  SELECT pair_id, i, gtfs_vr_shapes_angle(s_x, s_y, s_z, c_x, c_y, c_z) * 6371010.0 AS d,
         {'g': geo + gtfs_vr_shapes_angle(c_x, c_y, c_z, a_x, a_y, a_z) * 6371010.0,
          'd': gtfs_vr_shapes_angle(s_x, s_y, s_z, c_x, c_y, c_z) * 6371010.0,
          'i': i::BIGINT, 't': 0::INTEGER, 'f': 0.0::DOUBLE} AS m
  FROM far_proj4
), pair_closest AS (
  -- ShapePoints.matchFromLocation: the closest point of the shape (first segment on ties), or its only point. Only
  -- read for a stop without potential matches.
  SELECT pair_id, arg_min(m, {'d': d, 'i': i}) AS closest FROM far_d GROUP BY pair_id
  UNION ALL
  SELECT pr.pair_id, {'g': 0.0::DOUBLE, 'd': gtfs_vr_shapes_angle(pr.s_x, pr.s_y, pr.s_z, p.x, p.y, p.z) * 6371010.0,
                      'i': 0::BIGINT, 't': 1::INTEGER, 'f': 0.0::DOUBLE}
  FROM pairs pr JOIN pts p ON p.shape_id = pr.shape_id
  WHERE pr.shape_id IN (SELECT shape_id FROM shapes WHERE n_pts = 1)
), stops_geo AS MATERIALIZED (
  SELECT js.*, coalesce(pm.cands, []) AS cands, coalesce(pm.cnt, 0) AS cnt, pm.best, pc.closest
  FROM job_stops js
  JOIN pairs pr ON pr.shape_id = js.shape_id AND pr.s_lat = js.s_lat AND pr.s_lon = js.s_lon AND pr.maxd = js.maxd
  LEFT JOIN pair_matches pm ON pm.pair_id = pr.pair_id
  LEFT JOIN pair_closest pc ON pc.pair_id = pr.pair_id
), user_jobs AS (
  -- stopPoints.hasUserDistance() && shapePoints.hasUserDistance(): the last stop and the last shape point.
  SELECT js.trip_row FROM job_stops js JOIN shapes s ON s.shape_id = js.shape_id
  WHERE js.k = js.n_st - 1 AND js.sud > 0 AND s.last_ud > 0
), user_stops AS (
  SELECT js.trip_row, js.k, js.shape_id, js.sud, js.s_lat, js.s_lon, s.n_pts
  FROM job_stops js
  JOIN user_jobs uj ON uj.trip_row = js.trip_row
  JOIN shapes s ON s.shape_id = js.shape_id
  WHERE js.sud > 0
), ud_steps AS (
  SELECT shape_id, ud, max(idx) AS last_idx
  FROM pts WHERE shape_id IN (SELECT shape_id FROM user_stops)
  GROUP BY shape_id, ud
), user_idx AS (
  -- ShapePoints.getVertexDistFromUserDist: the search starts at the previous user-distance stop's vertex, so the
  -- vertex is the running maximum of the last point whose user distance is <= the stop's. ud never decreases along a
  -- shape, so that point is the running maximum of last_idx over the steps and stops sorted by distance (steps first
  -- on ties). A window rather than an ASOF join: DuckDB 1.4.3 plans the ASOF join as a nested loop when it
  -- underestimates the stops (2.9 s on san-diego).
  SELECT us.trip_row, us.k, us.shape_id, us.sud, us.s_lat, us.s_lon, us.n_pts, coalesce(w.cm, -1) AS cm1
  FROM (SELECT trip_row, k, cm
        FROM (SELECT trip_row, k, kind, max(last_idx) OVER (PARTITION BY shape_id ORDER BY v, kind
                                                          ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS cm
              FROM (SELECT shape_id, ud AS v, 0 AS kind, last_idx, NULL::BIGINT AS trip_row, NULL::BIGINT AS k
                    FROM ud_steps
                    UNION ALL
                    SELECT shape_id, sud, 1, NULL::BIGINT, trip_row, k FROM user_stops))
        WHERE kind = 1) w
  JOIN user_stops us ON us.trip_row = w.trip_row AND us.k = w.k
), user_idx2 AS (
  SELECT *, greatest(0, coalesce(max(cm1) OVER (PARTITION BY trip_row ORDER BY k
                                                ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)) AS start_idx
  FROM user_idx
), user_vertex AS (
  SELECT ui.*, greatest(ui.start_idx, ui.cm1) AS prev_idx,
         CASE WHEN greatest(ui.start_idx, ui.cm1) + 1 = ui.n_pts THEN greatest(ui.start_idx, ui.cm1)
              ELSE greatest(ui.start_idx, ui.cm1) + 1 END AS next_idx,
         ui.cm1 >= ui.start_idx AND ui.cm1 + 1 < ui.n_pts AS interpolated
  FROM user_idx2 ui
), user_ends AS (
  -- The vertices before (b = false) and after (b = true) each stop, in one join with pts. Two joins with pts on the
  -- same shape_id let the optimizer join the two lookups first, every pair of points of a shape, when it has no
  -- statistics: DuckDB v2.0 runs all of PRAGMA gtfs_validate in one transaction, where written tables have none.
  SELECT uv.trip_row, uv.k, uv.s_lat, uv.s_lon, uv.sud, uv.interpolated, uv.prev_idx, uv.e.b AS b,
         p.geo, p.ud, p.x, p.y, p.z
  FROM (SELECT *, unnest([{'b': false, 'idx': prev_idx}, {'b': true, 'idx': next_idx}]) AS e FROM user_vertex) uv
  JOIN pts p ON p.shape_id = uv.shape_id AND p.idx = uv.e.idx
), user_ab AS (
  SELECT trip_row, k, s_lat, s_lon, sud, interpolated, prev_idx,
         any_value(geo) FILTER (WHERE NOT b) AS a_geo, any_value(geo) FILTER (WHERE b) AS b_geo,
         any_value(ud) FILTER (WHERE NOT b) AS a_ud, any_value(ud) FILTER (WHERE b) AS b_ud,
         any_value(x) FILTER (WHERE NOT b) AS a_x, any_value(y) FILTER (WHERE NOT b) AS a_y,
         any_value(z) FILTER (WHERE NOT b) AS a_z, any_value(x) FILTER (WHERE b) AS b_x,
         any_value(y) FILTER (WHERE b) AS b_y, any_value(z) FILTER (WHERE b) AS b_z
  FROM user_ends
  GROUP BY trip_row, k, s_lat, s_lon, sud, interpolated, prev_idx
  HAVING count(*) = 2
), user_frac AS (
  SELECT trip_row, k, s_lat, s_lon, a_geo, b_geo, a_x, a_y, a_z, b_x, b_y, b_z,
         CASE WHEN NOT interpolated THEN 0.0
              WHEN abs(a_ud - b_ud) <= greatest(1e-9 * 32, 1e-9 * 32 * greatest(abs(a_ud), abs(b_ud))) THEN 0.0
              ELSE (sud - a_ud) / (b_ud - a_ud) END AS f,
         gtfs_vr_shapes_angle(a_x, a_y, a_z, b_x, b_y, b_z) AS ab, prev_idx
  FROM user_ab
), user_loc AS (
  -- ShapePoints.interpolate: S2EdgeUtil.interpolate(f, a, b) unless the vertices are S2.approxEquals (1e-15 rad).
  -- Native trig here: only the distance to the stop is used, the notice location is recomputed exactly later.
  SELECT *,
         CASE WHEN ab <= 1e-15 OR f = 0 THEN 0.0 WHEN f = 1 THEN 1.0 ELSE sin(f * ab) / sin(ab) END AS wb,
         CASE WHEN ab <= 1e-15 OR f = 0 THEN 1.0 WHEN f = 1 THEN 0.0
              ELSE cos(f * ab) - sin(f * ab) / sin(ab) * cos(ab) END AS wa
  FROM user_frac
), user_loc2 AS (
  SELECT *, a_x * wa + b_x * wb AS q_x, a_y * wa + b_y * wb AS q_y, a_z * wa + b_z * wb AS q_z FROM user_loc
), user_loc3 AS (
  SELECT *,
         CASE WHEN wa = 1.0 AND wb = 0.0 THEN 1.0 WHEN wa = 0.0 AND wb = 1.0 THEN 1.0
              ELSE 1.0 / sqrt(q_x * q_x + q_y * q_y + q_z * q_z) END AS q_inv
  FROM user_loc2
), user_match AS (
  SELECT trip_row, k, {'g': a_geo + f * (b_geo - a_geo),
                       'd': gtfs_vr_shapes_angle(cos(s_lon * 0.017453292519943295) * cos(s_lat * 0.017453292519943295),
                                                 sin(s_lon * 0.017453292519943295) * cos(s_lat * 0.017453292519943295),
                                                 sin(s_lat * 0.017453292519943295),
                                                 q_x * q_inv, q_y * q_inv, q_z * q_inv) * 6371010.0,
                       'i': prev_idx::BIGINT, 't': 2::INTEGER, 'f': f::DOUBLE} AS m
  FROM user_loc3
), stops_both AS (
  -- mode 0 = GEO (matchUsingGeoDistance), 1 = USER (matchUsingUserDistance).
  SELECT 0 AS mode, sg.*, sg.cands AS mcands, false AS is_user FROM stops_geo sg
  UNION ALL
  SELECT 1 AS mode, sg.*, CASE WHEN sg.sud > 0 THEN [um.m] ELSE sg.cands END AS mcands, sg.sud > 0 AS is_user
  FROM stops_geo sg
  JOIN user_jobs uj ON uj.trip_row = sg.trip_row
  LEFT JOIN user_match um ON um.trip_row = sg.trip_row AND um.k = sg.k
), stops_scope AS (
  -- GEO evaluates every stop, USER returns at the first stop without user distance and without a potential match.
  SELECT *, min(CASE WHEN NOT is_user AND cnt = 0 THEN k END) OVER (PARTITION BY trip_row, mode) AS k_stop
  FROM stops_both
), cand_problems AS (
  SELECT trip_row, mode, 0 AS phase, k, CASE WHEN cnt = 0 THEN 'far' ELSE 'many' END AS kind,
         CASE WHEN cnt = 0 THEN closest ELSE best END AS m, cnt
  FROM stops_scope
  WHERE NOT is_user AND (mode = 0 OR k_stop IS NULL OR k <= k_stop)
    AND ((cnt = 0 AND closest.d > maxd) OR cnt > 20)
), dp_groups AS MATERIALIZED (
  -- The (trip, mode) whose matching runs: every stop has a potential match. When each stop has exactly one, the only
  -- assignment is those matches, feasible up to the first stop whose match is before the previous one's (prev_g > g;
  -- the empty assignment starts at 0): single_steps finds it with a window, the others run findBestMatches.
  SELECT trip_row, mode, bool_and(len(mcands) = 1 AND mcands[1].g IS NOT NULL AND mcands[1].d IS NOT NULL) AS single
  FROM stops_scope
  GROUP BY trip_row, mode
  HAVING bool_and(len(mcands) > 0)
), single_steps AS (
  SELECT s.trip_row, s.mode, s.k, s.mcands[1] AS m, lag(s.mcands[1]) OVER w AS pm,
         coalesce(lag(s.mcands[1].g) OVER w, 0.0) AS prev_g
  FROM stops_scope s
  JOIN dp_groups dg ON dg.trip_row = s.trip_row AND dg.mode = s.mode AND dg.single
  WINDOW w AS (PARTITION BY s.trip_row, s.mode ORDER BY s.k)
), single_fail AS (
  SELECT trip_row, mode, min(k) FILTER (WHERE prev_g > m.g) AS fail_k FROM single_steps GROUP BY trip_row, mode
), dp_lists AS (
  -- Each (trip, mode)'s steps for findBestMatches, sorted by k for speed: list_reduce over the lists as the
  -- aggregate returns them was ten times slower (CTA: 3.5 s instead of 0.35 s, DuckDB 1.4.3 and 2.0). Sorted
  -- with list_sort (k first in the struct, and unique), not an ordered aggregate, for memory (see pair_matches).
  SELECT s.trip_row, s.mode,
         list_prepend(
           {'k': -1::BIGINT, 'cands': []::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)[],
            'assigns': [{'score': 0.0::DOUBLE, 'maxg': 0.0::DOUBLE, 'last': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE),
                         'far': []::STRUCT(k BIGINT, m STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE))[]}],
            'fail': NULL::BIGINT, 'fm': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE), 'pm': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)},
           list_sort(list({'k': s.k::BIGINT, 'cands': s.mcands,
                 'assigns': []::STRUCT(score DOUBLE, maxg DOUBLE, last STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE),
                                       far STRUCT(k BIGINT, m STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE))[])[],
                 'fail': NULL::BIGINT, 'fm': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE), 'pm': NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE)}))) AS steps
  FROM stops_scope s
  JOIN dp_groups dg ON dg.trip_row = s.trip_row AND dg.mode = s.mode AND NOT dg.single
  GROUP BY s.trip_row, s.mode
  ORDER BY s.trip_row, s.mode
), dp AS MATERIALIZED (
  SELECT trip_row, mode, list_reduce(steps, lambda acc, el: gtfs_vr_shapes_assign_step(acc, el)) AS r FROM dp_lists
), order_problems AS (
  SELECT trip_row, mode, 1 AS phase, r.fail AS k, 'order' AS kind, r.fm AS m, 0 AS cnt, r.pm AS pm
  FROM dp WHERE r.fail IS NOT NULL
  UNION ALL
  SELECT ss.trip_row, ss.mode, 1, ss.k, 'order', ss.m, 0, ss.pm
  FROM single_steps ss
  JOIN single_fail sf ON sf.trip_row = ss.trip_row AND sf.mode = ss.mode AND sf.fail_k = ss.k
), user_checks AS (
  -- isValidStopsToShapeMatchFromUserDistance: every match of the best assignment within 100 m (no large stations).
  SELECT trip_row, mode,
         unnest(list_filter(r.assigns,
                            lambda p5: p5.score = list_min(list_transform(r.assigns, lambda q5: q5.score)))[1].far) AS km
  FROM dp WHERE mode = 1 AND r.fail IS NULL
  UNION ALL
  SELECT ss.trip_row, ss.mode, {'k': ss.k::BIGINT, 'm': ss.m}
  FROM single_steps ss
  JOIN single_fail sf ON sf.trip_row = ss.trip_row AND sf.mode = ss.mode AND sf.fail_k IS NULL
  WHERE ss.mode = 1 AND ss.m.d > 100.0
), problems AS (
  SELECT trip_row, mode, phase, k, kind, m, cnt, NULL::STRUCT(g DOUBLE, d DOUBLE, i BIGINT, t INTEGER, f DOUBLE) AS pm
  FROM cand_problems
  UNION ALL SELECT trip_row, mode, phase, k, kind, m, cnt, pm FROM order_problems
  UNION ALL SELECT trip_row, mode, 2, km.k, 'far', km.m, 0, NULL FROM user_checks WHERE km.m.d > 100.0
)
SELECT p.*, js.trip_id, js.shape_id, js.st_row, js.stop_id, js.stop_name, js.s_lat, js.s_lon,
       pv.st_row AS prev_st_row, pv.stop_id AS prev_stop_id, pv.stop_name AS prev_stop_name,
       pv.s_lat AS prev_s_lat, pv.s_lon AS prev_s_lon
FROM problems p
JOIN job_stops js ON js.trip_row = p.trip_row AND js.k = p.k
LEFT JOIN job_stops pv ON p.kind = 'order' AND pv.trip_row = p.trip_row AND pv.k = p.k - 1
WHERE js.stop_id <> '';

-- The notices. A notice's match location (an S2LatLng) is recomputed here, only for the reported matches: the stop and
-- shape S2Points, then S2EdgeUtil.getClosestPoint (t = 0), the shape's only point (t = 1) or S2EdgeUtil.interpolate
-- (t = 2), then new S2LatLng(point). DuckDB's sin, cos and atan2 can differ from Java's Math in the last bit, so the
-- coordinates can differ from the official validator's in the last digit.
CREATE OR REPLACE MACRO gtfs_vr_shapes_stop_matching_notices() AS TABLE
WITH p AS MATERIALIZED (
  SELECT row_number() OVER () AS nid, * FROM (
    SELECT *, row_number() OVER (PARTITION BY shape_id, stop_id, kind = 'far' ORDER BY trip_row, mode, phase, k) AS nth
    FROM gtfs_vr_shapes_stop_matching()
    WHERE gtfs_validation_parsed(['stops.txt', 'trips.txt', 'routes.txt', 'stop_times.txt', 'shapes.txt'])
      AND EXISTS (SELECT 1 FROM gtfs_v_stops) AND EXISTS (SELECT 1 FROM gtfs_v_trips)
      AND EXISTS (SELECT 1 FROM gtfs_v_stop_times) AND EXISTS (SELECT 1 FROM gtfs_v_shapes))
  WHERE kind <> 'far' OR nth = 1
), loc AS (
  SELECT nid, 1 AS w, shape_id, m, s_lat, s_lon FROM p
  UNION ALL SELECT nid, 2 AS w, shape_id, pm, prev_s_lat, prev_s_lon FROM p WHERE kind = 'order'
), loc_pts AS (
  -- gtfs_vr_shapes_points() of the reported shapes only, with the next point's coordinates.
  SELECT shape_id, lat, lon, lead(lat) OVER w AS next_lat, lead(lon) OVER w AS next_lon,
         row_number() OVER w AS pt_index
  FROM (SELECT shape_id, shape_pt_sequence, csv_row_number, coalesce(shape_pt_lat, 0) AS lat,
               coalesce(shape_pt_lon, 0) AS lon
        FROM gtfs_v_shapes WHERE shape_id IN (SELECT shape_id FROM loc))
  WINDOW w AS (PARTITION BY shape_id ORDER BY shape_pt_sequence, csv_row_number)
), loc2 AS MATERIALIZED (
  -- Vertex a = point m.i, b = the next point (a itself at the end of the shape).
  SELECT l.nid, l.w, l.m,
         [l.s_lat, l.s_lon, a.lat, a.lon, coalesce(a.next_lat, a.lat), coalesce(a.next_lon, a.lon)] AS degs
  FROM loc l
  JOIN loc_pts a ON a.shape_id = l.shape_id AND a.pt_index = l.m.i + 1
), pts AS (
  -- S1Angle.degrees: radians = degrees * (Math.PI / 180).
  SELECT nid, w, m,
         list_transform(degs, lambda d: sin(d * '0.017453292519943295'::DOUBLE)) AS sn,
         list_transform(degs, lambda d: cos(d * '0.017453292519943295'::DOUBLE)) AS cs
  FROM loc2
), xyz AS (
  -- S2LatLng.toPoint: (cos(lng) cos(lat), sin(lng) cos(lat), sin(lat)).
  SELECT nid, w, m,
         cs[2] * cs[1] AS s_x, sn[2] * cs[1] AS s_y, sn[1] AS s_z,
         cs[4] * cs[3] AS a_x, sn[4] * cs[3] AS a_y, sn[3] AS a_z,
         cs[6] * cs[5] AS b_x, sn[6] * cs[5] AS b_y, sn[5] AS b_z
  FROM pts
), proj AS (
  -- S2EdgeUtil.getClosestPoint(x, a, b): project on the edge normal S2.robustCrossProd(a, b) = (b + a) x (b - a).
  SELECT *,
         (b_y + a_y) * (b_z - a_z) - (b_z + a_z) * (b_y - a_y) AS n_x,
         (b_z + a_z) * (b_x - a_x) - (b_x + a_x) * (b_z - a_z) AS n_y,
         (b_x + a_x) * (b_y - a_y) - (b_y + a_y) * (b_x - a_x) AS n_z
  FROM xyz
), proj2 AS (
  SELECT *, n_x * n_x + n_y * n_y + n_z * n_z AS n2 FROM proj
), proj3 AS (
  SELECT *, CASE WHEN n2 = 0 THEN 0.0 ELSE (s_x * n_x + s_y * n_y + s_z * n_z) / n2 END AS tt FROM proj2
), proj4 AS (
  SELECT *, s_x - n_x * tt AS p_x, s_y - n_y * tt AS p_y, s_z - n_z * tt AS p_z FROM proj3
), proj5 AS (
  SELECT *,
         n2 <> 0
           AND a_x * (p_y * n_z - p_z * n_y) + a_y * (p_z * n_x - p_x * n_z) + a_z * (p_x * n_y - p_y * n_x) > 0
           AND b_x * (n_y * p_z - n_z * p_y) + b_y * (n_z * p_x - n_x * p_z) + b_z * (n_x * p_y - n_y * p_x) > 0
           AS inside,
         (s_x - a_x) * (s_x - a_x) + (s_y - a_y) * (s_y - a_y) + (s_z - a_z) * (s_z - a_z)
           <= (s_x - b_x) * (s_x - b_x) + (s_y - b_y) * (s_y - b_y) + (s_z - b_z) * (s_z - b_z) AS a_closer,
         1.0 / sqrt(p_x * p_x + p_y * p_y + p_z * p_z) AS p_inv
  FROM proj4
), proj6 AS (
  -- S2.approxEquals(a, b) and the angle S2EdgeUtil.interpolate uses, both a.angle(b) = atan2(|a x b|, a . b).
  SELECT *, gtfs_vr_shapes_angle(a_x, a_y, a_z, b_x, b_y, b_z) AS ab FROM proj5
), interp AS (
  -- ShapePoints.interpolate: wb = sin(f ab) / sin(ab), wa = cos(f ab) - wb cos(ab).
  SELECT *,
         CASE WHEN m.t <> 2 OR ab <= 1e-15 OR m.f = 0 THEN 0.0 WHEN m.f = 1 THEN 1.0 ELSE sin(m.f * ab) / sin(ab) END AS wb,
         CASE WHEN m.t <> 2 OR ab <= 1e-15 OR m.f = 0 THEN 1.0 WHEN m.f = 1 THEN 0.0
              ELSE cos(m.f * ab) - sin(m.f * ab) / sin(ab) * cos(ab) END AS wa
  FROM proj6
), interp2 AS (
  SELECT *, a_x * wa + b_x * wb AS q_x, a_y * wa + b_y * wb AS q_y, a_z * wa + b_z * wb AS q_z FROM interp
), located AS (
  SELECT nid, w,
         CASE WHEN m.t = 1 THEN [a_x, a_y, a_z]
              WHEN m.t = 2 AND ((wa = 1.0 AND wb = 0.0) OR (wa = 0.0 AND wb = 1.0)) THEN [q_x, q_y, q_z]
              WHEN m.t = 2 THEN list_transform([q_x, q_y, q_z], lambda qv: qv * (1.0 / sqrt(q_x * q_x + q_y * q_y + q_z * q_z)))
              WHEN inside THEN [p_x * p_inv, p_y * p_inv, p_z * p_inv]
              WHEN a_closer THEN [a_x, a_y, a_z] ELSE [b_x, b_y, b_z] END AS c
  FROM interp2
), ll AS (
  -- new S2LatLng(point) in degrees: [atan2(z + 0.0, sqrt(x^2 + y^2)), atan2(y + 0.0, x + 0.0)]. S2's + 0.0 turns -0.0
  -- into 0.0, so a zero coordinate prints as 0.0 and atan2(0.0, x < 0) gives +180, never -180.
  SELECT nid, w, slot, atan2(yx[1], yx[2]) * '57.29577951308232'::DOUBLE AS deg
  FROM (SELECT nid, w, unnest([[c[3] + 0.0, sqrt(c[1] * c[1] + c[2] * c[2])], [c[2] + 0.0, c[1] + 0.0]]) AS yx,
               unnest([1, 2]) AS slot
        FROM located)
), latlng AS (
  SELECT nid, list(deg ORDER BY slot) FILTER (WHERE w = 1) AS m1, list(deg ORDER BY slot) FILTER (WHERE w = 2) AS m2
  FROM ll GROUP BY nid
)
SELECT CASE WHEN kind = 'far' AND mode = 0 THEN 'stop_too_far_from_shape'
            WHEN kind = 'far' THEN 'stop_too_far_from_shape_using_user_distance'
            WHEN kind = 'many' THEN 'stop_has_too_many_matches_for_shape'
            ELSE 'stops_match_shape_out_of_order' END AS code,
       CASE WHEN kind = 'order' THEN gtfs_validation_notice(json_object(
              'tripCsvRowNumber', trip_row, 'shapeId', shape_id, 'tripId', trip_id,
              'stopTimeCsvRowNumber1', st_row, 'stopId1', stop_id, 'stopName1', stop_name, 'match1', l.m1,
              'stopTimeCsvRowNumber2', prev_st_row, 'stopId2', prev_stop_id, 'stopName2', prev_stop_name,
              'match2', l.m2))
            ELSE gtfs_validation_notice(json_object(
              'tripCsvRowNumber', trip_row, 'shapeId', shape_id, 'tripId', trip_id, 'stopTimeCsvRowNumber', st_row,
              'stopId', stop_id, 'stopName', stop_name, 'match', l.m1,
              'geoDistanceToShape', CASE WHEN kind = 'far' THEN m.d END,
              'matchCount', CASE WHEN kind = 'many' THEN cnt END)) END AS notice
FROM p
JOIN latlng l ON l.nid = p.nid;

CREATE OR REPLACE MACRO gtfs_validate_rules_shapes() AS TABLE
SELECT code, notice FROM gtfs_vr_shapes_missing_file()
UNION ALL SELECT code, notice FROM gtfs_vr_shapes_stop_matching_notices()
UNION ALL SELECT code, notice FROM gtfs_vr_shapes_increasing_distance()
UNION ALL SELECT code, notice FROM gtfs_vr_shapes_single_point()
UNION ALL SELECT code, notice FROM gtfs_vr_shapes_unused()
UNION ALL SELECT code, notice FROM gtfs_vr_shapes_trip_distance()
UNION ALL SELECT code, notice FROM gtfs_vr_shapes_trip_dist_no_shape_dist();
