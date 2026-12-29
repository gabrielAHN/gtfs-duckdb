

-- ── Views (depend on stops/pathways + edit tables) ──────────────────────────

CREATE TABLE IF NOT EXISTS calendar (
  row_id INTEGER, service_id VARCHAR, monday INTEGER, tuesday INTEGER,
  wednesday INTEGER, thursday INTEGER, friday INTEGER, saturday INTEGER,
  sunday INTEGER, start_date VARCHAR, end_date VARCHAR
);
CREATE TABLE IF NOT EXISTS calendar_dates (
  row_id INTEGER, service_id VARCHAR, date VARCHAR, exception_type INTEGER
);
ALTER TABLE EditRouteTable ADD COLUMN IF NOT EXISTS shape_points_json TEXT;

CREATE OR REPLACE VIEW StopsView AS
SELECT row_id, stop_id, stop_name, stop_lat, stop_lon,
       location_type_name, parent_station, level_id, wheelchair_status, status
FROM (
  SELECT edt.row_id, edt.stop_id, edt.stop_name, edt.stop_lat, edt.stop_lon,
         edt.location_type_name, edt.parent_station, edt.level_id,
         edt.wheelchair_status, edt.status
  FROM EditStopTable edt WHERE edt.status IN ('new', 'edit', 'new edit')
  UNION ALL
  SELECT st.row_id, st.stop_id, st.stop_name, st.stop_lat, st.stop_lon,
         st.location_type_name, st.parent_station, st.level_id,
         st.wheelchair_status, '' AS status
  FROM stops st
  WHERE NOT EXISTS (SELECT 1 FROM EditStopTable edt WHERE edt.row_id = st.row_id AND edt.status = 'deleted')
    AND NOT EXISTS (SELECT 1 FROM EditStopTable edt WHERE edt.row_id = st.row_id AND edt.status = 'edit')
) combined;

CREATE OR REPLACE VIEW PathwaysView AS
SELECT row_id, pathway_id, from_stop_id, to_stop_id, pathway_mode, is_bidirectional,
       length, traversal_time, stair_count, max_slope, min_width,
       signposted_as, reversed_signposted_as, pathway_mode_name, direction_type, status
FROM (
  SELECT edt.row_id, edt.pathway_id, edt.from_stop_id, edt.to_stop_id,
         edt.pathway_mode, edt.is_bidirectional, edt.length, edt.traversal_time,
         edt.stair_count, edt.max_slope, edt.min_width,
         edt.signposted_as, edt.reversed_signposted_as,
         pathway_mode_to_name(edt.pathway_mode) AS pathway_mode_name,
         bidirectional_to_direction(edt.is_bidirectional) AS direction_type,
         edt.status
  FROM EditPathwayTable edt WHERE edt.status IN ('new', 'edit', 'new edit')
  UNION ALL
  SELECT pt.row_id, pt.pathway_id, pt.from_stop_id, pt.to_stop_id,
         pt.pathway_mode, pt.is_bidirectional, pt.length, pt.traversal_time,
         pt.stair_count, pt.max_slope, pt.min_width,
         pt.signposted_as, pt.reversed_signposted_as,
         pt.pathway_mode_name, pt.direction_type, '' AS status
  FROM pathways pt
  WHERE NOT EXISTS (SELECT 1 FROM EditPathwayTable edt WHERE edt.row_id = pt.row_id AND edt.status = 'deleted')
    AND NOT EXISTS (SELECT 1 FROM EditPathwayTable edt WHERE edt.row_id = pt.row_id AND edt.status = 'edit')
    AND NOT EXISTS (SELECT 1 FROM EditPathwayTable edt WHERE edt.pathway_id = pt.pathway_id AND edt.status = 'new edit')
) combined;

CREATE OR REPLACE VIEW RoutesView AS
SELECT row_id, route_id, agency_id, route_short_name, route_long_name,
       route_desc, route_type, route_url, route_color, route_text_color,
       route_sort_order, route_name, route_type_name, route_color_hex,
       route_text_color_hex, shape_points_json, status
FROM (
  SELECT edt.row_id, edt.route_id, edt.agency_id, edt.route_short_name,
         edt.route_long_name, edt.route_desc, COALESCE(edt.route_type, 3) AS route_type,
         edt.route_url, edt.route_color, edt.route_text_color,
         edt.route_sort_order,
         COALESCE(NULLIF(edt.route_short_name, ''), NULLIF(edt.route_long_name, ''), edt.route_id) AS route_name,
         route_type_to_name(COALESCE(edt.route_type, 3)) AS route_type_name,
         gtfs_color_to_hex(edt.route_color, '#4f46e5') AS route_color_hex,
         gtfs_color_to_hex(edt.route_text_color, '#ffffff') AS route_text_color_hex,
         edt.shape_points_json, edt.status
  FROM EditRouteTable edt WHERE edt.status IN ('new', 'edit', 'new edit')
  UNION ALL
  SELECT CAST(r.row_id AS TEXT) AS row_id, r.route_id, r.agency_id,
         r.route_short_name, r.route_long_name, r.route_desc, r.route_type,
         r.route_url, r.route_color, r.route_text_color, r.route_sort_order,
         r.route_name, r.route_type_name, r.route_color_hex, r.route_text_color_hex,
         NULL AS shape_points_json, '' AS status
  FROM routes r
  WHERE NOT EXISTS (SELECT 1 FROM EditRouteTable edt WHERE edt.route_id = r.route_id AND edt.status IN ('edit', 'deleted', 'new edit'))
) combined;

CREATE OR REPLACE VIEW CalendarView AS
SELECT row_id, service_id, monday, tuesday, wednesday, thursday, friday, saturday, sunday, start_date, end_date, status
FROM (
  SELECT edt.row_id, edt.service_id, edt.monday, edt.tuesday, edt.wednesday, edt.thursday,
         edt.friday, edt.saturday, edt.sunday, edt.start_date, edt.end_date, edt.status
  FROM EditCalendarTable edt WHERE edt.status IN ('new', 'edit', 'new edit')
  UNION ALL
  SELECT CAST(c.row_id AS TEXT) AS row_id, c.service_id, c.monday, c.tuesday, c.wednesday, c.thursday,
         c.friday, c.saturday, c.sunday, c.start_date, c.end_date, '' AS status
  FROM calendar c
  WHERE NOT EXISTS (SELECT 1 FROM EditCalendarTable edt WHERE edt.service_id = c.service_id AND edt.status = 'deleted')
    AND NOT EXISTS (SELECT 1 FROM EditCalendarTable edt WHERE edt.service_id = c.service_id AND edt.status IN ('edit', 'new edit'))
) combined;

CREATE OR REPLACE VIEW CalendarDatesView AS
SELECT row_id, service_id, date, exception_type, status
FROM (
  SELECT edt.row_id, edt.service_id, edt.date, edt.exception_type, edt.status
  FROM EditCalendarDatesTable edt WHERE edt.status IN ('new', 'edit', 'new edit')
  UNION ALL
  SELECT CAST(cd.row_id AS TEXT) AS row_id, cd.service_id, cd.date, cd.exception_type, '' AS status
  FROM calendar_dates cd
  WHERE NOT EXISTS (SELECT 1 FROM EditCalendarDatesTable edt WHERE edt.service_id = cd.service_id AND edt.date = cd.date AND edt.status = 'deleted')
    AND NOT EXISTS (SELECT 1 FROM EditCalendarDatesTable edt WHERE edt.service_id = cd.service_id AND edt.date = cd.date AND edt.status IN ('edit', 'new edit'))
) combined;

CREATE OR REPLACE VIEW TripsView AS
SELECT row_id, route_id, service_id, trip_id, trip_headsign, trip_short_name,
       direction_id, block_id, shape_id, wheelchair_accessible, bikes_allowed, status
FROM (
  SELECT edt.row_id, edt.route_id, edt.service_id, edt.trip_id, edt.trip_headsign,
         edt.trip_short_name, edt.direction_id, edt.block_id, edt.shape_id,
         edt.wheelchair_accessible, edt.bikes_allowed, edt.status
  FROM EditTripsTable edt WHERE edt.status IN ('new', 'edit', 'new edit')
  UNION ALL
  SELECT CAST(t.row_id AS TEXT) AS row_id, t.route_id, t.service_id, t.trip_id, t.trip_headsign,
         t.trip_short_name, t.direction_id, t.block_id, t.shape_id,
         t.wheelchair_accessible, t.bikes_allowed, '' AS status
  FROM trips t
  WHERE NOT EXISTS (SELECT 1 FROM EditRouteTable edt WHERE edt.route_id = t.route_id AND edt.status = 'deleted')
    AND NOT EXISTS (SELECT 1 FROM EditTripsTable edt WHERE edt.trip_id = t.trip_id AND edt.status = 'deleted')
    AND NOT EXISTS (SELECT 1 FROM EditTripsTable edt WHERE edt.trip_id = t.trip_id AND edt.status IN ('edit', 'new edit'))
) combined;

CREATE OR REPLACE VIEW StopTimesView AS
SELECT row_id, trip_id, stop_sequence, stop_id, arrival_time, departure_time,
       stop_headsign, pickup_type, drop_off_type, shape_dist_traveled, status
FROM (
  SELECT edt.row_id, edt.trip_id, edt.stop_sequence, edt.stop_id,
         edt.arrival_time, edt.departure_time, edt.stop_headsign,
         edt.pickup_type, edt.drop_off_type, edt.shape_dist_traveled, edt.status
  FROM EditStopTimesTable edt WHERE edt.status IN ('new', 'edit', 'new edit')
  UNION ALL
  SELECT CAST(st.row_id AS TEXT) AS row_id, st.trip_id, st.stop_sequence, st.stop_id,
         st.arrival_time, st.departure_time, st.stop_headsign,
         st.pickup_type, st.drop_off_type, st.shape_dist_traveled, '' AS status
  FROM stop_times st
  WHERE NOT EXISTS (SELECT 1 FROM EditStopTimesTable edt WHERE TRY_CAST(edt.row_id AS BIGINT) = st.row_id AND edt.status = 'deleted')
    AND NOT EXISTS (SELECT 1 FROM EditStopTimesTable edt WHERE TRY_CAST(edt.row_id AS BIGINT) = st.row_id AND edt.status = 'edit')
    AND NOT EXISTS (SELECT 1 FROM EditStopTimesTable edt WHERE edt.trip_id = st.trip_id AND edt.status = 'new edit')
) combined;

CREATE OR REPLACE VIEW RouteStopsView AS
WITH route_stop_refs AS (
  SELECT t.route_id, st.stop_id, MIN(st.stop_sequence) AS stop_sequence
  FROM TripsView t
  JOIN StopTimesView st ON st.trip_id = t.trip_id
  WHERE t.route_id IS NOT NULL AND t.route_id != ''
    AND st.stop_id IS NOT NULL AND st.stop_id != ''
  GROUP BY t.route_id, st.stop_id
)
SELECT rs.route_id, r.route_name, r.route_short_name, r.route_long_name,
       r.route_type, r.route_type_name, r.route_color_hex, r.route_text_color_hex,
       rs.stop_id, sv.stop_name, sv.stop_lat, sv.stop_lon, sv.location_type_name,
       sv.parent_station,
       COALESCE(NULLIF(sv.parent_station, ''), sv.stop_id) AS station_id,
       station.stop_name AS station_name,
       rs.stop_sequence
FROM route_stop_refs rs
JOIN RoutesView r ON r.route_id = rs.route_id
LEFT JOIN StopsView sv ON sv.stop_id = rs.stop_id
LEFT JOIN StopsView station
  ON station.stop_id = COALESCE(NULLIF(sv.parent_station, ''), sv.stop_id)
 AND station.location_type_name = 'Station';

CREATE OR REPLACE VIEW RouteShapesView AS
WITH route_shapes AS (
  SELECT DISTINCT route_id, shape_id
  FROM TripsView
  WHERE route_id IS NOT NULL AND route_id != ''
    AND shape_id IS NOT NULL AND shape_id != ''
)
SELECT rs.route_id, r.route_name, r.route_short_name, r.route_long_name,
       r.route_type, r.route_type_name, r.route_color_hex, r.route_text_color_hex,
       rs.shape_id, s.shape_pt_lat, s.shape_pt_lon, s.shape_pt_sequence,
       s.shape_dist_traveled
FROM route_shapes rs
JOIN RoutesView r ON r.route_id = rs.route_id
JOIN shapes s ON s.shape_id = rs.shape_id
WHERE s.shape_pt_lat IS NOT NULL AND s.shape_pt_lon IS NOT NULL;

CREATE OR REPLACE TABLE RouteStopsTable AS SELECT * FROM RouteStopsView;

-- ── Station view macros (reference StopsView — must come after view creation) ─

CREATE OR REPLACE MACRO get_stops_view_data() AS TABLE (
  SELECT row_id, stop_id, stop_name, stop_lat, stop_lon,
         location_type_name, parent_station, level_id, wheelchair_status, status
  FROM StopsView
);

CREATE OR REPLACE MACRO get_stops_table_data() AS TABLE (
  WITH route_counts AS (
    SELECT stop_id,
           COUNT(DISTINCT route_id) AS route_count,
           STRING_AGG(DISTINCT route_id || '|||' || route_name || '|||' || route_color_hex || '|||' || route_text_color_hex, '\n') AS route_links
    FROM RouteStopsTable
    GROUP BY stop_id
  )
  SELECT s.row_id, s.stop_id, s.stop_name, s.stop_lat, s.stop_lon,
         s.status, s.location_type_name, s.parent_station, s.level_id, s.wheelchair_status,
         COALESCE(rc.route_count, 0) AS route_count,
         COALESCE(rc.route_links, '') AS route_links
  FROM StopsView s
  LEFT JOIN route_counts rc ON rc.stop_id = s.stop_id
  WHERE s.location_type_name != 'Station'
    AND (s.parent_station IS NULL OR s.parent_station = '')
);

CREATE OR REPLACE MACRO get_stations_table_data() AS TABLE (
  WITH exit_counts AS (
    SELECT parent_station, COUNT(*) AS exit_count
    FROM StopsView WHERE location_type_name = 'Exit/Entrance' GROUP BY parent_station
  ),
  all_pathways AS (
    SELECT s.stop_id AS station_id, p.pathway_id
    FROM StopsView s
    LEFT JOIN stops st ON st.parent_station = s.stop_id
    LEFT JOIN PathwaysView p ON p.from_stop_id IN (s.stop_id, st.stop_id) OR p.to_stop_id IN (s.stop_id, st.stop_id)
  ),
  pathway_counts AS (
    SELECT station_id, COUNT(DISTINCT pathway_id) AS pathway_count
    FROM all_pathways GROUP BY station_id
  ),
  route_counts AS (
    SELECT station_id,
           COUNT(DISTINCT route_id) AS route_count,
           STRING_AGG(DISTINCT route_id || '|||' || route_name || '|||' || route_color_hex || '|||' || route_text_color_hex, '\n') AS route_links
    FROM RouteStopsTable
    WHERE station_id IS NOT NULL
    GROUP BY station_id
  )
  SELECT s.row_id, s.stop_id, s.stop_name, s.stop_lat, s.stop_lon, s.status,
         COALESCE(e.exit_count, 0) AS exit_count, s.location_type_name,
         s.parent_station, s.wheelchair_status,
         COALESCE(rc.route_count, 0) AS route_count,
         COALESCE(rc.route_links, '') AS route_links,
         CASE
           WHEN COALESCE(pc.pathway_count, 0) = 0 THEN '❌'
           WHEN COALESCE(pc.pathway_count, 0) > 0 THEN '✅'
           ELSE '❌'
         END AS pathways_status
  FROM StopsView s
  LEFT JOIN exit_counts e ON e.parent_station = s.stop_id
  LEFT JOIN pathway_counts pc ON pc.station_id = s.stop_id
  LEFT JOIN route_counts rc ON rc.station_id = s.stop_id
  WHERE s.location_type_name = 'Station'
);

CREATE OR REPLACE MACRO get_routes_table_data() AS TABLE (
  WITH stop_counts AS (
    SELECT route_id, COUNT(DISTINCT stop_id) AS stop_count
    FROM RouteStopsTable GROUP BY route_id
  ),
  station_counts AS (
    SELECT route_id, COUNT(DISTINCT station_id) AS station_count
    FROM RouteStopsTable
    WHERE station_id IS NOT NULL
    GROUP BY route_id
  ),
  shape_counts AS (
    SELECT route_id, COUNT(DISTINCT shape_id) AS shape_count
    FROM RouteShapesView GROUP BY route_id
  ),
  trip_counts AS (
    SELECT route_id, COUNT(DISTINCT trip_id) AS trip_count
    FROM TripsView GROUP BY route_id
  )
  SELECT r.row_id, r.route_id, r.agency_id, r.route_short_name, r.route_long_name,
         r.route_name, r.route_desc, r.route_type, r.route_type_name, r.route_url,
         r.route_color, r.route_text_color, r.route_color_hex, r.route_text_color_hex,
         r.route_sort_order, COALESCE(sc.stop_count, 0) AS stop_count,
         COALESCE(stc.station_count, 0) AS station_count,
         COALESCE(shc.shape_count, 0) AS shape_count, COALESCE(tc.trip_count, 0) AS trip_count,
         r.shape_points_json, COALESCE(r.status, '') AS status
  FROM RoutesView r
  LEFT JOIN stop_counts sc ON sc.route_id = r.route_id
  LEFT JOIN station_counts stc ON stc.route_id = r.route_id
  LEFT JOIN shape_counts shc ON shc.route_id = r.route_id
  LEFT JOIN trip_counts tc ON tc.route_id = r.route_id
  ORDER BY COALESCE(r.route_sort_order, TRY_CAST(r.row_id AS INTEGER), 2147483647), r.route_name, r.route_id
);

CREATE OR REPLACE MACRO get_trips_table_data() AS TABLE (
  WITH parsed_stop_times AS (
    SELECT trip_id,
           CASE WHEN NULLIF(departure_time, '') IS NULL THEN NULL
             ELSE COALESCE(TRY_CAST(SPLIT_PART(departure_time, ':', 1) AS INTEGER), 0) * 3600
                + COALESCE(TRY_CAST(SPLIT_PART(departure_time, ':', 2) AS INTEGER), 0) * 60
                + COALESCE(TRY_CAST(SPLIT_PART(departure_time, ':', 3) AS INTEGER), 0)
           END AS departure_seconds,
           CASE WHEN NULLIF(arrival_time, '') IS NULL THEN NULL
             ELSE COALESCE(TRY_CAST(SPLIT_PART(arrival_time, ':', 1) AS INTEGER), 0) * 3600
                + COALESCE(TRY_CAST(SPLIT_PART(arrival_time, ':', 2) AS INTEGER), 0) * 60
                + COALESCE(TRY_CAST(SPLIT_PART(arrival_time, ':', 3) AS INTEGER), 0)
           END AS arrival_seconds
    FROM StopTimesView
    WHERE trip_id IS NOT NULL AND trip_id != ''
  ),
  trip_times AS (
    SELECT trip_id,
           MIN(departure_seconds) AS first_departure_seconds,
           MAX(arrival_seconds) AS last_arrival_seconds
    FROM parsed_stop_times
    GROUP BY trip_id
  )
  SELECT t.trip_id, t.route_id, t.service_id, t.trip_headsign,
         t.trip_short_name, t.direction_id, t.block_id, t.shape_id,
         r.route_name, r.route_type_name, r.route_color_hex,
         tt.first_departure_seconds, tt.last_arrival_seconds
  FROM TripsView t
  LEFT JOIN RoutesView r ON r.route_id = t.route_id
  LEFT JOIN trip_times tt ON tt.trip_id = t.trip_id
  ORDER BY COALESCE(tt.first_departure_seconds, 2147483647), t.trip_id
);

-- ── Calendar table data macro ────────────────────────────────────────────────
CREATE OR REPLACE MACRO get_calendar_table_data() AS TABLE (
  SELECT cv.service_id, cv.monday, cv.tuesday, cv.wednesday, cv.thursday,
         cv.friday, cv.saturday, cv.sunday, cv.start_date, cv.end_date, cv.status
  FROM CalendarView cv
  ORDER BY cv.service_id
);

-- ── Materialized tables ─────────────────────────────────────────────────────

CREATE OR REPLACE TABLE StopsTable AS SELECT * FROM get_stops_table_data();
CREATE OR REPLACE TABLE StationsTable AS SELECT * FROM get_stations_table_data();
CREATE OR REPLACE TABLE RoutesTable AS SELECT * FROM get_routes_table_data();
CREATE OR REPLACE TABLE TripsTable AS SELECT * FROM get_trips_table_data();
CREATE OR REPLACE TABLE CalendarTable AS SELECT * FROM get_calendar_table_data();

CREATE OR REPLACE MACRO get_trips_time_bounds() AS TABLE (
  SELECT
    GREATEST(0, CAST(FLOOR(MIN(first_departure_seconds) / 300.0) * 300 AS INTEGER)) AS min_time,
    CAST(CEIL(MAX(last_arrival_seconds) / 300.0) * 300 AS INTEGER) AS max_time
  FROM TripsTable
  WHERE first_departure_seconds IS NOT NULL OR last_arrival_seconds IS NOT NULL
);

CREATE OR REPLACE MACRO get_trip_map_bounds(p_trip_id) AS TABLE (
  WITH trip_stops AS (
    SELECT s.stop_lon, s.stop_lat
    FROM StopTimesView st
    JOIN StopsView s ON s.stop_id = st.stop_id
    WHERE st.trip_id = p_trip_id AND s.stop_lon IS NOT NULL AND s.stop_lat IS NOT NULL
  ),
  b AS (
    SELECT MIN(stop_lon) AS min_lon, MAX(stop_lon) AS max_lon,
           MIN(stop_lat) AS min_lat, MAX(stop_lat) AS max_lat
    FROM trip_stops
  )
  SELECT min_lon, max_lon, min_lat, max_lat,
         (min_lon + max_lon) / 2.0 AS center_lon,
         (min_lat + max_lat) / 2.0 AS center_lat,
         fit_zoom(min_lon, max_lon, min_lat, max_lat) AS zoom
  FROM b WHERE min_lon IS NOT NULL
);

CREATE OR REPLACE MACRO get_gtfs_data_availability() AS TABLE (
  WITH counts AS (
    SELECT
      (SELECT COUNT(*) FROM StationsTable) AS stations,
      (SELECT COUNT(*) FROM StopsTable) AS stops,
      (SELECT COUNT(*) FROM PathwaysView) AS pathways,
      (SELECT COUNT(*) FROM RoutesTable) AS routes,
      (SELECT COUNT(*) FROM TripsTable) AS trips
  )
  SELECT stations, stops, pathways, routes, trips,
         stations > 0 AS has_stations,
         stops > 0 AS has_stops,
         routes > 0 AS has_routes,
         trips > 0 AS has_trips
  FROM counts
);

-- ── Pathway network view ────────────────────────────────────────────────────

CREATE OR REPLACE VIEW pathway_network AS
SELECT p.row_id, p.pathway_id, p.from_stop_id, p.to_stop_id,
       p.pathway_mode, p.is_bidirectional, p.length, p.traversal_time,
       p.stair_count, p.max_slope, p.min_width,
       p.signposted_as, p.reversed_signposted_as,
       p.pathway_mode_name, p.direction_type,
       COALESCE(NULLIF(s1.parent_station, ''), s1.stop_id) AS from_parent_station,
       s1.stop_lat AS from_lat, s1.stop_lon AS from_lon,
       s1.location_type_name AS from_location_type_name,
       COALESCE(NULLIF(s2.parent_station, ''), s2.stop_id) AS to_parent_station,
       s2.stop_lat AS to_lat, s2.stop_lon AS to_lon,
       s2.location_type_name AS to_location_type_name,
       CASE
         WHEN s1.stop_lat IS NOT NULL AND s1.stop_lon IS NOT NULL
              AND s2.stop_lat IS NOT NULL AND s2.stop_lon IS NOT NULL
         THEN DEGREES(ATAN2(s2.stop_lon - s1.stop_lon, s2.stop_lat - s1.stop_lat))
         ELSE NULL
       END AS angle
FROM PathwaysView p
JOIN StopsView s1 ON p.from_stop_id = s1.stop_id
JOIN StopsView s2 ON p.to_stop_id = s2.stop_id;

-- ── Indexes ─────────────────────────────────────────────────────────────────

CREATE INDEX IF NOT EXISTS idx_pathways_from_stop ON pathways(from_stop_id);
CREATE INDEX IF NOT EXISTS idx_pathways_to_stop ON pathways(to_stop_id);
CREATE INDEX IF NOT EXISTS idx_pathways_bidirectional ON pathways(is_bidirectional);
CREATE INDEX IF NOT EXISTS idx_stops_parent_station ON stops(parent_station);
CREATE INDEX IF NOT EXISTS idx_stops_location_type ON stops(location_type);
CREATE INDEX IF NOT EXISTS idx_routes_route_id ON routes(route_id);
CREATE INDEX IF NOT EXISTS idx_edit_routes_route_id ON EditRouteTable(route_id);
CREATE INDEX IF NOT EXISTS idx_trips_route_id ON trips(route_id);
CREATE INDEX IF NOT EXISTS idx_trips_service_id ON trips(service_id);
CREATE INDEX IF NOT EXISTS idx_trips_trip_id ON trips(trip_id);
CREATE INDEX IF NOT EXISTS idx_trips_shape_id ON trips(shape_id);
CREATE INDEX IF NOT EXISTS idx_stop_times_trip_id ON stop_times(trip_id);
CREATE INDEX IF NOT EXISTS idx_stop_times_stop_id ON stop_times(stop_id);
CREATE INDEX IF NOT EXISTS idx_edit_stop_times_trip_id ON EditStopTimesTable(trip_id);
CREATE INDEX IF NOT EXISTS idx_edit_stop_times_row_id ON EditStopTimesTable(row_id);
CREATE INDEX IF NOT EXISTS idx_edit_calendar_service_id ON EditCalendarTable(service_id);
CREATE INDEX IF NOT EXISTS idx_edit_calendar_dates_service_id ON EditCalendarDatesTable(service_id);
CREATE INDEX IF NOT EXISTS idx_edit_trips_trip_id ON EditTripsTable(trip_id);
CREATE INDEX IF NOT EXISTS idx_edit_trips_route_id ON EditTripsTable(route_id);
CREATE INDEX IF NOT EXISTS idx_shapes_shape_id ON shapes(shape_id);
CREATE INDEX IF NOT EXISTS idx_calendar_service_id ON calendar(service_id);
CREATE INDEX IF NOT EXISTS idx_calendar_dates_service_id ON calendar_dates(service_id);
CREATE INDEX IF NOT EXISTS idx_route_stops_route_id ON RouteStopsTable(route_id);
CREATE INDEX IF NOT EXISTS idx_route_stops_stop_id ON RouteStopsTable(stop_id);
CREATE INDEX IF NOT EXISTS idx_route_stops_station_id ON RouteStopsTable(station_id);

-- ── Query macros (reference StopsView/PathwaysView) ─────────────────────────

CREATE OR REPLACE MACRO get_station_info(station_id) AS TABLE (
  WITH station_base AS (
    SELECT row_id, stop_id, stop_name, stop_lat, stop_lon,
           '🔵' AS status, location_type_name, parent_station, wheelchair_status
    FROM StopsView WHERE location_type_name = 'Station' AND stop_id = station_id
  ),
  exit_counts AS (
    SELECT COUNT(*) AS exit_count FROM StopsView
    WHERE location_type_name = 'Exit/Entrance' AND parent_station = station_id
  ),
  pathway_counts AS (
    SELECT COUNT(DISTINCT p.pathway_id) AS pathway_count
    FROM PathwaysView p
    JOIN StopsView s1 ON p.from_stop_id = s1.stop_id
    JOIN StopsView s2 ON p.to_stop_id = s2.stop_id
    WHERE COALESCE(NULLIF(s1.parent_station, ''), s1.stop_id) = station_id
      AND COALESCE(NULLIF(s2.parent_station, ''), s2.stop_id) = station_id
  ),
  route_counts AS (
    SELECT COUNT(DISTINCT rsv.route_id) AS route_count,
           STRING_AGG(DISTINCT rsv.route_id || '|||' || rsv.route_name || '|||' || rsv.route_color_hex || '|||' || rsv.route_text_color_hex, '\n') AS route_links
    FROM RouteStopsTable rsv
    WHERE rsv.station_id = station_id
  )
  SELECT s.row_id, s.stop_id, s.stop_name, s.stop_lat, s.stop_lon, s.status,
         COALESCE(e.exit_count, 0) AS exit_count, s.location_type_name,
         s.parent_station, s.wheelchair_status,
         COALESCE(pc.pathway_count, 0) AS pathway_count,
         COALESCE(rc.route_count, 0) AS route_count,
         COALESCE(rc.route_links, '') AS route_links,
         CASE
           WHEN COALESCE(pc.pathway_count, 0) = 0 THEN '❌'
           WHEN COALESCE(pc.pathway_count, 0) > 0 THEN '✅'
           ELSE '❌'
         END AS pathways_status
  FROM station_base s CROSS JOIN exit_counts e CROSS JOIN pathway_counts pc CROSS JOIN route_counts rc
);

CREATE OR REPLACE MACRO get_station_stops(station_id) AS TABLE (
  WITH station_stops AS (
    SELECT s.row_id, s.stop_id, s.stop_name, s.stop_lat, s.stop_lon,
           s.location_type_name, s.parent_station, s.level_id, s.wheelchair_status, s.status
    FROM StopsView s
    UNION ALL
    SELECT edt.row_id, edt.stop_id, edt.stop_name, edt.stop_lat, edt.stop_lon,
           edt.location_type_name, edt.parent_station, edt.level_id, edt.wheelchair_status, edt.status
    FROM EditStopTable edt
    WHERE edt.status = 'deleted'
      AND NOT EXISTS (SELECT 1 FROM StopsView s WHERE s.stop_id = edt.stop_id)
  )
  SELECT DISTINCT s.row_id, s.stop_id, s.stop_name, s.stop_lat, s.stop_lon,
         s.location_type_name, s.parent_station, s.level_id, s.wheelchair_status, s.status
  FROM station_stops s
  WHERE COALESCE(NULLIF(s.parent_station, ''), s.stop_id) = station_id
  ORDER BY s.stop_id
);

CREATE OR REPLACE MACRO get_route_info(p_route_id) AS TABLE (
  SELECT * FROM RoutesTable WHERE route_id = p_route_id
);

CREATE OR REPLACE MACRO get_route_stops(p_route_id) AS TABLE (
  SELECT route_id, route_name, route_color_hex, route_text_color_hex,
         stop_id, stop_name, stop_lat, stop_lon, location_type_name,
         parent_station, station_id, station_name, stop_sequence
  FROM RouteStopsTable
  WHERE route_id = p_route_id
  ORDER BY stop_sequence, stop_name, stop_id
);

CREATE OR REPLACE MACRO get_route_stations(p_route_id) AS TABLE (
  SELECT DISTINCT rsv.route_id, rsv.route_name, rsv.route_color_hex,
         rsv.route_text_color_hex, rsv.station_id, station.stop_name AS station_name,
         station.stop_lat, station.stop_lon
  FROM RouteStopsTable rsv
  JOIN StopsView station ON station.stop_id = rsv.station_id
  WHERE rsv.route_id = p_route_id
    AND station.location_type_name = 'Station'
  ORDER BY station.stop_name, rsv.station_id
);

CREATE OR REPLACE MACRO get_route_shapes(p_route_id) AS TABLE (
  SELECT route_id, route_name, route_color_hex, route_text_color_hex,
         shape_id, shape_pt_lat, shape_pt_lon, shape_pt_sequence,
         shape_dist_traveled
  FROM RouteShapesView
  WHERE route_id = p_route_id
  ORDER BY shape_id, shape_pt_sequence
);

CREATE OR REPLACE MACRO get_route_stops_for_routes(p_route_ids) AS TABLE (
  SELECT route_id, route_name, route_color_hex, route_text_color_hex,
         stop_id, stop_name, stop_lat, stop_lon, location_type_name,
         parent_station, station_id, station_name, stop_sequence
  FROM RouteStopsTable
  WHERE route_id IN (SELECT unnest(p_route_ids))
  ORDER BY route_id, stop_sequence, stop_name, stop_id
);

CREATE OR REPLACE MACRO get_route_shapes_for_routes(p_route_ids) AS TABLE (
  SELECT route_id, route_name, route_color_hex, route_text_color_hex,
         shape_id, shape_pt_lat, shape_pt_lon, shape_pt_sequence,
         shape_dist_traveled
  FROM RouteShapesView
  WHERE route_id IN (SELECT unnest(p_route_ids))
  ORDER BY route_id, shape_id, shape_pt_sequence
);

CREATE OR REPLACE MACRO get_stations_map_bounds() AS TABLE (
  WITH b AS (
    SELECT MIN(stop_lon) AS min_lon, MAX(stop_lon) AS max_lon,
           MIN(stop_lat) AS min_lat, MAX(stop_lat) AS max_lat
    FROM StationsTable WHERE stop_lon IS NOT NULL AND stop_lat IS NOT NULL
  )
  SELECT min_lon, max_lon, min_lat, max_lat,
         (min_lon + max_lon) / 2.0 AS center_lon,
         (min_lat + max_lat) / 2.0 AS center_lat,
         fit_zoom(min_lon, max_lon, min_lat, max_lat) AS zoom
  FROM b WHERE min_lon IS NOT NULL
);

CREATE OR REPLACE MACRO get_stops_map_bounds() AS TABLE (
  WITH b AS (
    SELECT MIN(stop_lon) AS min_lon, MAX(stop_lon) AS max_lon,
           MIN(stop_lat) AS min_lat, MAX(stop_lat) AS max_lat
    FROM StopsTable WHERE stop_lon IS NOT NULL AND stop_lat IS NOT NULL
  )
  SELECT min_lon, max_lon, min_lat, max_lat,
         (min_lon + max_lon) / 2.0 AS center_lon,
         (min_lat + max_lat) / 2.0 AS center_lat,
         fit_zoom(min_lon, max_lon, min_lat, max_lat) AS zoom
  FROM b WHERE min_lon IS NOT NULL
);

CREATE OR REPLACE MACRO get_route_map_bounds(p_route_ids) AS TABLE (
  WITH shape_b AS (
    SELECT MIN(s.shape_pt_lon) AS min_lon, MAX(s.shape_pt_lon) AS max_lon,
           MIN(s.shape_pt_lat) AS min_lat, MAX(s.shape_pt_lat) AS max_lat
    FROM shapes s
    WHERE s.shape_pt_lat IS NOT NULL AND s.shape_pt_lon IS NOT NULL
      AND s.shape_id IN (SELECT DISTINCT shape_id FROM TripsView
                         WHERE route_id IN (SELECT unnest(p_route_ids)))
  ),
  stop_b AS (
    SELECT MIN(sv.stop_lon) AS min_lon, MAX(sv.stop_lon) AS max_lon,
           MIN(sv.stop_lat) AS min_lat, MAX(sv.stop_lat) AS max_lat
    FROM RouteStopsTable rsv
    JOIN StopsView sv ON sv.stop_id = rsv.stop_id
    WHERE sv.stop_lon IS NOT NULL AND sv.stop_lat IS NOT NULL
      AND rsv.route_id IN (SELECT unnest(p_route_ids))
  ),
  combined AS (
    SELECT COALESCE(NULLIF(sb.min_lon, NULL), stb.min_lon) AS min_lon,
           COALESCE(NULLIF(sb.max_lon, NULL), stb.max_lon) AS max_lon,
           COALESCE(NULLIF(sb.min_lat, NULL), stb.min_lat) AS min_lat,
           COALESCE(NULLIF(sb.max_lat, NULL), stb.max_lat) AS max_lat
    FROM shape_b sb, stop_b stb
  )
  SELECT min_lon, max_lon, min_lat, max_lat,
         (min_lon + max_lon) / 2.0 AS center_lon,
         (min_lat + max_lat) / 2.0 AS center_lat,
         fit_zoom(min_lon, max_lon, min_lat, max_lat) AS zoom
  FROM combined WHERE min_lon IS NOT NULL
);

CREATE OR REPLACE MACRO get_all_shapes_map_bounds() AS TABLE (
  WITH b AS (
    SELECT MIN(s.shape_pt_lon) AS min_lon, MAX(s.shape_pt_lon) AS max_lon,
           MIN(s.shape_pt_lat) AS min_lat, MAX(s.shape_pt_lat) AS max_lat
    FROM shapes s
    WHERE s.shape_pt_lat IS NOT NULL AND s.shape_pt_lon IS NOT NULL
  )
  SELECT min_lon, max_lon, min_lat, max_lat,
         (min_lon + max_lon) / 2.0 AS center_lon,
         (min_lat + max_lat) / 2.0 AS center_lat,
         fit_zoom(min_lon, max_lon, min_lat, max_lat) AS zoom
  FROM b WHERE min_lon IS NOT NULL
);

CREATE OR REPLACE MACRO get_station_service_routes(p_station_id) AS TABLE (
  SELECT DISTINCT rt.*
  FROM RoutesTable rt
  JOIN RouteStopsTable rsv ON rsv.route_id = rt.route_id
  WHERE rsv.station_id = p_station_id
  ORDER BY rt.route_name, rt.route_id
);

CREATE OR REPLACE MACRO get_stop_service_routes(p_stop_id) AS TABLE (
  SELECT DISTINCT rt.*
  FROM RoutesTable rt
  JOIN RouteStopsTable rsv ON rsv.route_id = rt.route_id
  WHERE rsv.stop_id = p_stop_id
  ORDER BY rt.route_name, rt.route_id
);

CREATE OR REPLACE MACRO get_station_pathways(station_id) AS TABLE (
  WITH stop_lookup AS (
    SELECT s.stop_id, s.stop_name, s.stop_lat, s.stop_lon,
           s.location_type_name, s.parent_station, s.status
    FROM StopsView s
    UNION ALL
    SELECT edt.stop_id, edt.stop_name, edt.stop_lat, edt.stop_lon,
           edt.location_type_name, edt.parent_station, edt.status
    FROM EditStopTable edt
    WHERE edt.status = 'deleted'
      AND NOT EXISTS (SELECT 1 FROM StopsView s WHERE s.stop_id = edt.stop_id)
  )
  SELECT p.row_id, p.pathway_id, p.from_stop_id, p.to_stop_id,
         s1.stop_lat as from_lat, s1.stop_lon as from_lon,
         s2.stop_lat as to_lat, s2.stop_lon as to_lon,
         p.traversal_time, p.length, p.stair_count, p.max_slope, p.min_width,
         p.signposted_as, p.reversed_signposted_as,
         COALESCE(p.pathway_mode_name, pathway_mode_to_name(p.pathway_mode)) as pathway_mode_name,
         p.pathway_mode,
         COALESCE(p.direction_type, bidirectional_to_direction(p.is_bidirectional)) as direction_type,
         p.is_bidirectional, p.status,
         s1.location_type_name AS from_location_type_name,
         s2.location_type_name AS to_location_type_name,
         COALESCE(NULLIF(s1.parent_station, ''), s1.stop_id) AS from_parent_station,
         COALESCE(NULLIF(s2.parent_station, ''), s2.stop_id) AS to_parent_station,
         CASE
           WHEN s1.stop_lat IS NOT NULL AND s1.stop_lon IS NOT NULL
                AND s2.stop_lat IS NOT NULL AND s2.stop_lon IS NOT NULL
           THEN DEGREES(ATAN2(s2.stop_lon - s1.stop_lon, s2.stop_lat - s1.stop_lat))
           ELSE NULL
         END as angle
  FROM PathwaysView p
  LEFT JOIN stop_lookup s1 ON p.from_stop_id = s1.stop_id
  LEFT JOIN stop_lookup s2 ON p.to_stop_id = s2.stop_id
  WHERE COALESCE(NULLIF(s1.parent_station, ''), s1.stop_id) = station_id
     OR COALESCE(NULLIF(s2.parent_station, ''), s2.stop_id) = station_id
  ORDER BY p.pathway_id
);

CREATE OR REPLACE MACRO get_station_stops_for_pathways(station_id) AS TABLE (
  SELECT * FROM stops WHERE parent_station = station_id
);


-- ── Pathway aggregate macros (reference pathway_network) ────────────────────

CREATE OR REPLACE MACRO get_from_stops_available(station_id) AS TABLE (
  SELECT DISTINCT from_stop_id FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
  ORDER BY from_stop_id
);

CREATE OR REPLACE MACRO get_to_stops_available(station_id) AS TABLE (
  SELECT DISTINCT to_stop_id FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
  ORDER BY to_stop_id
);

CREATE OR REPLACE MACRO get_station_connections(station_id) AS TABLE (
  WITH directed_connections AS (
    SELECT pathway_id, from_stop_id, to_stop_id, traversal_time, length,
           pathway_mode_name, direction_type, is_bidirectional, angle,
           'forward' AS edge_direction
    FROM pathway_network
    WHERE from_parent_station = station_id AND to_parent_station = station_id
      AND to_stop_id != from_stop_id
    UNION ALL
    SELECT pathway_id, to_stop_id AS from_stop_id, from_stop_id AS to_stop_id,
           traversal_time, length, pathway_mode_name, direction_type, is_bidirectional,
           angle, 'reverse' AS edge_direction
    FROM pathway_network
    WHERE from_parent_station = station_id AND to_parent_station = station_id
      AND is_bidirectional = 1 AND to_stop_id != from_stop_id
  )
  SELECT dc.pathway_id, dc.from_stop_id,
         from_stop.stop_name AS from_stop_name,
         from_stop.location_type_name AS from_location_type_name,
         dc.to_stop_id,
         to_stop.stop_name AS to_stop_name,
         to_stop.location_type_name AS to_location_type_name,
         dc.traversal_time AS traversal_time_seconds,
         CASE WHEN dc.traversal_time IS NULL THEN 'unknown'
              ELSE CAST(dc.traversal_time AS VARCHAR) || ' seconds'
         END AS time_period,
         dc.length, dc.pathway_mode_name, dc.direction_type,
         dc.is_bidirectional, dc.edge_direction, dc.angle
  FROM directed_connections dc
  LEFT JOIN StopsView from_stop ON from_stop.stop_id = dc.from_stop_id
  LEFT JOIN StopsView to_stop ON to_stop.stop_id = dc.to_stop_id
  ORDER BY dc.from_stop_id, dc.to_stop_id, dc.pathway_id, dc.edge_direction
);

CREATE OR REPLACE MACRO get_pathway_modes_available(station_id) AS TABLE (
  SELECT DISTINCT pathway_mode_name FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
  ORDER BY pathway_mode_name
);

CREATE OR REPLACE MACRO get_direction_types_available(station_id) AS TABLE (
  SELECT DISTINCT direction_type FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
  ORDER BY direction_type
);

CREATE OR REPLACE MACRO get_time_range(station_id) AS TABLE (
  SELECT MIN(traversal_time) AS min_time, MAX(traversal_time) AS max_time
  FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
    AND traversal_time IS NOT NULL
);

CREATE OR REPLACE MACRO get_all_pathway_aggregates(station_id) AS TABLE (
  WITH aggregates AS (
    SELECT
      LIST(DISTINCT from_stop_id ORDER BY from_stop_id) AS from_stops,
      LIST(DISTINCT to_stop_id ORDER BY to_stop_id) AS to_stops,
      LIST(DISTINCT pathway_mode_name ORDER BY pathway_mode_name) AS modes,
      LIST(DISTINCT direction_type ORDER BY direction_type) AS directions,
      MIN(traversal_time) AS min_time,
      MAX(traversal_time) AS max_time
    FROM pathway_network
    WHERE from_parent_station = station_id AND to_parent_station = station_id
  )
  SELECT * FROM aggregates
);

CREATE OR REPLACE MACRO get_pathways_filtered(
  station_id, to_stop, from_stop, min_time, max_time,
  include_null_time, direction_filter, pathway_types
) AS TABLE (
  SELECT pathway_id, from_lat, from_lon, to_lat, to_lon,
         from_stop_id, to_stop_id, traversal_time,
         pathway_mode_name, direction_type, angle
  FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
    AND (to_stop IS NULL OR to_stop_id = to_stop)
    AND (from_stop IS NULL OR from_stop_id = from_stop)
    AND (min_time IS NULL OR (
      (traversal_time >= min_time AND traversal_time <= max_time)
      OR (include_null_time = FALSE AND traversal_time IS NULL)
    ))
    AND (direction_filter IS NULL OR direction_type = direction_filter)
    AND (pathway_types IS NULL OR pathway_mode_name IN (SELECT unnest(pathway_types)))
);

CREATE OR REPLACE MACRO get_to_stops(station_id, from_stop, min_time, max_time) AS TABLE (
  SELECT DISTINCT to_stop_id FROM pathway_network
  WHERE to_parent_station = station_id AND from_parent_station = station_id
    AND to_stop_id != from_stop_id
    AND (from_stop IS NULL OR from_stop_id = from_stop)
    AND (min_time IS NULL OR (traversal_time >= min_time AND traversal_time <= max_time))
);

CREATE OR REPLACE MACRO get_from_stops(station_id, to_stop, min_time, max_time) AS TABLE (
  SELECT DISTINCT from_stop_id FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
    AND to_stop_id != from_stop_id
    AND (to_stop IS NULL OR to_stop_id = to_stop)
    AND (min_time IS NULL OR (traversal_time >= min_time AND traversal_time <= max_time))
);

CREATE OR REPLACE MACRO get_direction_types(
  station_id, to_stop, from_stop, min_time, max_time, include_null_time
) AS TABLE (
  SELECT DISTINCT direction_type FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
    AND to_stop_id != from_stop_id
    AND (to_stop IS NULL OR to_stop_id = to_stop)
    AND (from_stop IS NULL OR from_stop_id = from_stop)
    AND (min_time IS NULL OR (
      (traversal_time >= min_time AND traversal_time <= max_time)
      OR (include_null_time = FALSE AND traversal_time IS NULL)
    ))
);

CREATE OR REPLACE MACRO get_pathway_types(station_id, to_stop, from_stop) AS TABLE (
  SELECT DISTINCT pathway_mode_name FROM pathway_network
  WHERE from_parent_station = station_id AND to_parent_station = station_id
    AND to_stop_id != from_stop_id
    AND (to_stop IS NULL OR to_stop_id = to_stop)
    AND (from_stop IS NULL OR from_stop_id = from_stop)
);

CREATE OR REPLACE MACRO get_time_interval_ranges(station_id, to_stop, from_stop) AS TABLE (
  WITH valid_traversals AS (
    SELECT traversal_time FROM pathway_network
    WHERE from_parent_station = station_id AND to_parent_station = station_id
      AND (to_stop IS NULL OR to_stop_id = to_stop)
      AND (from_stop IS NULL OR from_stop_id = from_stop)
      AND traversal_time IS NOT NULL AND traversal_time > 0
  ),
  time_stats AS (
    SELECT MIN(traversal_time) AS min_time, MAX(traversal_time) AS max_time
    FROM valid_traversals
  ),
  bins AS (
    SELECT ts.min_time, ts.max_time,
           LN(ts.min_time) AS log_min_time, LN(ts.max_time) AS log_max_time,
           CASE WHEN LN(ts.max_time) = LN(ts.min_time) THEN NULL
                ELSE (LN(ts.max_time) - LN(ts.min_time)) / 5.0
           END AS interval_size
    FROM time_stats ts
  ),
  ranges AS (
    SELECT b.log_min_time + b.interval_size * generate_series AS range_start_log,
           b.log_min_time + b.interval_size * (generate_series + 1) AS range_end_log
    FROM bins b, generate_series(0, 4)
    WHERE b.interval_size IS NOT NULL
  ),
  final_ranges AS (
    SELECT EXP(r.range_start_log) AS min_value, EXP(r.range_end_log) AS max_value
    FROM ranges r
  )
  SELECT DISTINCT
    CASE WHEN min_value % 1 = 0 THEN CAST(min_value AS INT) ELSE ROUND(min_value, 2) END AS min_value,
    CASE WHEN max_value % 1 = 0 THEN CAST(max_value AS INT) ELSE ROUND(max_value, 2) END AS max_value
  FROM final_ranges ORDER BY min_value
);

-- ── Pathfinding macros (reference pathway_network) ──────────────────────────

CREATE OR REPLACE MACRO find_shortest_path(p_station_id, start_stop, end_stop, max_hops := 10) AS TABLE (
  WITH RECURSIVE path_search AS (
    SELECT from_stop_id AS current_stop, to_stop_id AS next_stop,
           pathway_id, pathway_mode_name,
           COALESCE(traversal_time, 0) AS segment_time,
           COALESCE(traversal_time, 0) AS total_time,
           1 AS hop_count,
           ARRAY[from_stop_id] AS visited_stops,
           ARRAY[pathway_id] AS path_ids,
           from_stop_id || ' -> ' || to_stop_id AS path_description
    FROM pathway_network
    WHERE from_parent_station = p_station_id AND to_parent_station = p_station_id
      AND from_stop_id = start_stop AND to_stop_id != from_stop_id
    UNION ALL
    SELECT ps.next_stop AS current_stop, pr.to_stop_id AS next_stop,
           pr.pathway_id, pr.pathway_mode_name,
           COALESCE(pr.traversal_time, 0) AS segment_time,
           ps.total_time + COALESCE(pr.traversal_time, 0) AS total_time,
           ps.hop_count + 1 AS hop_count,
           array_append(ps.visited_stops, pr.from_stop_id) AS visited_stops,
           array_append(ps.path_ids, pr.pathway_id) AS path_ids,
           ps.path_description || ' -> ' || pr.to_stop_id AS path_description
    FROM path_search ps
    JOIN pathway_network pr
      ON ps.next_stop = pr.from_stop_id
      AND pr.from_parent_station = p_station_id AND pr.to_parent_station = p_station_id
      AND pr.to_stop_id != pr.from_stop_id
    WHERE ps.hop_count < max_hops
      AND NOT list_contains(ps.visited_stops, pr.to_stop_id)
  )
  SELECT current_stop, next_stop AS destination, total_time, hop_count,
         path_ids, visited_stops, path_description
  FROM path_search WHERE next_stop = end_stop
  ORDER BY total_time ASC, hop_count ASC LIMIT 1
);

CREATE OR REPLACE MACRO find_reachable_stops(p_station_id, start_stop, max_time := NULL, max_hops := 5) AS TABLE (
  WITH RECURSIVE reachability AS (
    SELECT to_stop_id AS reachable_stop,
           COALESCE(traversal_time, 0) AS total_time,
           1 AS hop_count,
           ARRAY[from_stop_id, to_stop_id] AS path
    FROM pathway_network
    WHERE from_parent_station = p_station_id AND to_parent_station = p_station_id
      AND from_stop_id = start_stop AND to_stop_id != from_stop_id
    UNION
    SELECT pr.to_stop_id AS reachable_stop,
           r.total_time + COALESCE(pr.traversal_time, 0) AS total_time,
           r.hop_count + 1 AS hop_count,
           array_append(r.path, pr.to_stop_id) AS path
    FROM reachability r
    JOIN pathway_network pr
      ON r.reachable_stop = pr.from_stop_id
      AND pr.from_parent_station = p_station_id AND pr.to_parent_station = p_station_id
      AND pr.to_stop_id != pr.from_stop_id
    WHERE r.hop_count < max_hops
      AND NOT list_contains(r.path, pr.to_stop_id)
      AND (max_time IS NULL OR r.total_time + COALESCE(pr.traversal_time, 0) <= max_time)
  )
  SELECT DISTINCT reachable_stop, MIN(total_time) AS min_time, MIN(hop_count) AS min_hops
  FROM reachability GROUP BY reachable_stop
  ORDER BY min_time, min_hops
);

CREATE OR REPLACE MACRO find_all_paths(p_station_id, start_stop, end_stop, max_hops := 5) AS TABLE (
  WITH RECURSIVE all_paths AS (
    SELECT from_stop_id, to_stop_id,
           COALESCE(traversal_time, 0) AS total_time,
           1 AS hop_count,
           ARRAY[from_stop_id] AS visited_stops,
           ARRAY[pathway_id] AS path_ids,
           from_stop_id || ' -> ' || to_stop_id AS route
    FROM pathway_network
    WHERE from_parent_station = p_station_id AND to_parent_station = p_station_id
      AND from_stop_id = start_stop AND to_stop_id != from_stop_id
    UNION ALL
    SELECT ap.from_stop_id, pr.to_stop_id,
           ap.total_time + COALESCE(pr.traversal_time, 0) AS total_time,
           ap.hop_count + 1 AS hop_count,
           array_append(ap.visited_stops, pr.from_stop_id) AS visited_stops,
           array_append(ap.path_ids, pr.pathway_id) AS path_ids,
           ap.route || ' -> ' || pr.to_stop_id AS route
    FROM all_paths ap
    JOIN pathway_network pr
      ON ap.to_stop_id = pr.from_stop_id
      AND pr.from_parent_station = p_station_id AND pr.to_parent_station = p_station_id
      AND pr.to_stop_id != pr.from_stop_id
    WHERE ap.hop_count < max_hops
      AND NOT list_contains(ap.visited_stops, pr.to_stop_id)
  )
  SELECT total_time, hop_count, path_ids, route
  FROM all_paths WHERE to_stop_id = end_stop
  ORDER BY total_time, hop_count
);

CREATE OR REPLACE MACRO get_direct_pathways(p_station_id, from_stop := NULL, to_stop := NULL, direction_filter := NULL, pathway_types := NULL) AS TABLE (
  SELECT pathway_id, from_stop_id, to_stop_id, from_lat, from_lon, to_lat, to_lon,
         traversal_time, pathway_mode_name, pathway_mode, direction_type, is_bidirectional
  FROM pathway_network
  WHERE from_parent_station = p_station_id AND to_parent_station = p_station_id
    AND (from_stop IS NULL OR from_stop_id = from_stop)
    AND (to_stop IS NULL OR to_stop_id = to_stop)
    AND (direction_filter IS NULL OR direction_type = direction_filter)
    AND (pathway_types IS NULL OR list_contains(pathway_types, pathway_mode_name))
);

CREATE OR REPLACE MACRO get_station_routes(p_station_id) AS TABLE (
  WITH RECURSIVE shortest_paths AS (
    SELECT p.from_stop_id AS start_stop, p.to_stop_id AS end_stop,
           p.traversal_time AS total_time, 1 AS hop_count,
           ARRAY[p.from_stop_id] AS path_stops
    FROM pathway_network p
    WHERE p.from_parent_station = p_station_id AND p.to_parent_station = p_station_id
      AND p.from_stop_id != p.to_stop_id AND p.traversal_time IS NOT NULL
    UNION
    SELECT sp.start_stop, p.to_stop_id AS end_stop,
           sp.total_time + p.traversal_time AS total_time,
           sp.hop_count + 1 AS hop_count,
           array_append(sp.path_stops, p.to_stop_id) AS path_stops
    FROM shortest_paths sp
    JOIN pathway_network p
      ON sp.end_stop = p.from_stop_id
      AND p.from_parent_station = p_station_id AND p.to_parent_station = p_station_id
      AND p.traversal_time IS NOT NULL
    WHERE sp.hop_count < 8 AND p.to_stop_id != sp.start_stop
      AND NOT list_contains(sp.path_stops, p.to_stop_id)
      AND NOT EXISTS (
        SELECT 1 FROM shortest_paths sp2
        WHERE sp2.start_stop = sp.start_stop AND sp2.end_stop = p.to_stop_id
          AND sp2.total_time <= sp.total_time + p.traversal_time
      )
  ),
  min_paths AS (
    SELECT start_stop, end_stop, MIN(total_time) AS shortest_time
    FROM shortest_paths GROUP BY start_stop, end_stop
  ),
  null_connections AS (
    SELECT DISTINCT p.from_stop_id AS start_stop, p.to_stop_id AS end_stop,
           NULL::DOUBLE AS shortest_time
    FROM pathway_network p
    WHERE p.from_parent_station = p_station_id AND p.to_parent_station = p_station_id
      AND p.from_stop_id != p.to_stop_id AND p.traversal_time IS NULL
  ),
  all_routes AS (
    SELECT * FROM min_paths
    UNION ALL
    SELECT * FROM null_connections
    WHERE NOT EXISTS (
      SELECT 1 FROM min_paths mp
      WHERE mp.start_stop = null_connections.start_stop
        AND mp.end_stop = null_connections.end_stop
    )
  )
  SELECT ar.start_stop, ar.end_stop, ar.shortest_time,
         s1.location_type_name AS from_location_type_name,
         s2.location_type_name AS to_location_type_name
  FROM all_routes ar
  LEFT JOIN stops s1 ON s1.stop_id = ar.start_stop
  LEFT JOIN stops s2 ON s2.stop_id = ar.end_stop
  ORDER BY ar.start_stop, ar.end_stop
);

CREATE OR REPLACE MACRO route_band_offset_deg(band_index, band_count, spacing_meters) AS (
  CASE
    WHEN band_count <= 1 THEN 0.0
    ELSE (spacing_meters * (band_index - (band_count - 1) / 2.0)) / 111320.0
  END
);

CREATE OR REPLACE MACRO get_route_corridors(p_route_ids, snap_precision := 4) AS TABLE (
  WITH pts AS (
    SELECT route_id, route_type, shape_id, shape_pt_sequence, shape_pt_lat, shape_pt_lon
    FROM RouteShapesView
    WHERE route_id IN (SELECT unnest(p_route_ids))
  ),
  segs AS (
    SELECT route_id, route_type, shape_id,
           shape_pt_lat AS lat1, shape_pt_lon AS lon1,
           LEAD(shape_pt_lat) OVER w AS lat2,
           LEAD(shape_pt_lon) OVER w AS lon2
    FROM pts
    WINDOW w AS (PARTITION BY route_id, shape_id ORDER BY shape_pt_sequence)
  ),
  corridor AS (
    SELECT route_id, route_type,
           ROUND(lat1, snap_precision) AS a_lat, ROUND(lon1, snap_precision) AS a_lon,
           ROUND(lat2, snap_precision) AS b_lat, ROUND(lon2, snap_precision) AS b_lon,
           CASE WHEN ROUND(lat1, snap_precision) < ROUND(lat2, snap_precision)
                  OR (ROUND(lat1, snap_precision) = ROUND(lat2, snap_precision)
                      AND ROUND(lon1, snap_precision) <= ROUND(lon2, snap_precision))
             THEN CAST(ROUND(lat1, snap_precision) AS VARCHAR) || ',' || CAST(ROUND(lon1, snap_precision) AS VARCHAR) || '|' ||
                  CAST(ROUND(lat2, snap_precision) AS VARCHAR) || ',' || CAST(ROUND(lon2, snap_precision) AS VARCHAR)
             ELSE CAST(ROUND(lat2, snap_precision) AS VARCHAR) || ',' || CAST(ROUND(lon2, snap_precision) AS VARCHAR) || '|' ||
                  CAST(ROUND(lat1, snap_precision) AS VARCHAR) || ',' || CAST(ROUND(lon1, snap_precision) AS VARCHAR)
           END AS corridor_key
    FROM segs
    WHERE lat2 IS NOT NULL AND lon2 IS NOT NULL
  ),
  corridor_routes AS (
    SELECT DISTINCT corridor_key, route_id, route_type FROM corridor
  ),
  banded AS (
    SELECT corridor_key, route_id,
           CAST(ROW_NUMBER() OVER (PARTITION BY corridor_key ORDER BY route_type, route_id) - 1 AS INTEGER) AS band_index,
           CAST(COUNT(*) OVER (PARTITION BY corridor_key) AS INTEGER) AS band_count
    FROM corridor_routes
  )
  SELECT b.corridor_key, b.route_id, b.band_index, b.band_count
  FROM banded b
  WHERE b.band_count > 1
  ORDER BY b.corridor_key, b.band_index
);

CREATE TABLE IF NOT EXISTS RouteShapeLanesTable (
  route_id VARCHAR,
  shape_id VARCHAR,
  shape_pt_sequence DOUBLE,
  lat DOUBLE,
  lon DOUBLE,
  band_index BIGINT,
  band_count BIGINT,
  slot_s DOUBLE,
  bundle DOUBLE,
  turn_radius DOUBLE
);

-- The lines of each route or trip, and one lane for each route where several share a street: its main shape, which is the
-- one with the most points, and what other shapes add to it, such as a branch. gtfs_lay_out_lanes (src/route_lanes.cpp)
-- does the work; it has to see all routes that are drawn side by side at once. spacing_meters and snap_precision have no
-- effect any more and are here for existing calls.
CREATE OR REPLACE MACRO prepare_route_shape_lanes(
  p_route_ids, spacing_meters := 16.0, snap_precision := 4, simplify_meters := 0.5,
  reach_meters := 26.0, p_kind := 'route'
) AS TABLE (
  WITH cand AS (
    SELECT CASE WHEN p_kind = 'trip' THEN t.trip_id ELSE t.route_id END AS route_id,
           t.shape_id, COUNT(*) AS tn, MIN(r.route_type) AS route_type
    FROM TripsView t
    LEFT JOIN RoutesView r ON r.route_id = t.route_id
    WHERE t.shape_id IS NOT NULL AND t.shape_id != ''
      AND (CASE WHEN p_kind = 'trip' THEN t.trip_id ELSE t.route_id END)
            IN (SELECT unnest(p_route_ids))
    GROUP BY 1, 2
  ),
  shape_len AS (
    SELECT shape_id, COUNT(*) AS n
    FROM shapes
    WHERE shape_pt_lat IS NOT NULL AND shape_pt_lon IS NOT NULL
      AND shape_id IN (SELECT shape_id FROM cand)
    GROUP BY shape_id
  ),
  ranked AS (
    SELECT c.route_id, c.shape_id, c.tn, c.route_type,
           ROW_NUMBER() OVER (PARTITION BY c.route_id ORDER BY sl.n DESC, c.tn DESC, c.shape_id) AS by_size
    FROM cand c JOIN shape_len sl USING (shape_id)
  ),
  numbered AS MATERIALIZED (
    SELECT route_id, shape_id,
           CAST(DENSE_RANK() OVER (ORDER BY route_type, route_id) AS INTEGER) AS route,
           CAST(ROW_NUMBER() OVER (PARTITION BY route_id ORDER BY by_size > 1, tn DESC, shape_id) AS INTEGER) AS shape
    FROM ranked
  ),
  laid_out AS (
    SELECT UNNEST(gtfs_lay_out_lanes(
             list({'route': r.route, 'shape': r.shape, 'lon': CAST(s.shape_pt_lon AS DOUBLE),
                   'lat': CAST(s.shape_pt_lat AS DOUBLE)}
                  ORDER BY r.route, r.shape, s.shape_pt_sequence),
             CAST(reach_meters AS DOUBLE), CAST(simplify_meters AS DOUBLE))) AS v
    FROM numbered r
    JOIN shapes s ON s.shape_id = r.shape_id
    WHERE s.shape_pt_lat IS NOT NULL AND s.shape_pt_lon IS NOT NULL
  )
  SELECT r.route_id, r.shape_id || CASE WHEN l.v.part > 1 THEN '#' || l.v.part ELSE '' END AS shape_id,
         CAST(l.v.vertex AS DOUBLE) AS shape_pt_sequence,
         l.v.lat AS lat, l.v.lon AS lon,
         CAST(l.v.band_index AS BIGINT) AS band_index, CAST(l.v.band_count AS BIGINT) AS band_count,
         l.v.slot AS slot_s, l.v.bundle AS bundle, l.v.turn_radius AS turn_radius
  FROM laid_out l
  JOIN numbered r ON r.route = l.v.route AND r.shape = l.v.shape
);

CREATE OR REPLACE MACRO finish_route_shape_bands(p_route_ids) AS TABLE (
  SELECT l.route_id, rv.route_name, rv.route_color_hex, rv.route_text_color_hex, l.shape_id,
         l.shape_pt_sequence, l.lat AS shape_pt_lat, l.lon AS shape_pt_lon,
         CAST(l.band_index AS SMALLINT) AS band_index, CAST(l.band_count AS SMALLINT) AS band_count,
         CAST(l.slot_s AS FLOAT) AS slot, CAST(l.turn_radius AS FLOAT) AS turn_radius,
         CAST(l.bundle AS FLOAT) AS bundle
  FROM RouteShapeLanesTable l
  LEFT JOIN RoutesView rv ON rv.route_id = l.route_id
  WHERE l.route_id IN (SELECT unnest(p_route_ids))
);

CREATE OR REPLACE MACRO prepare_route_shape_lanes_rail() AS TABLE (
  SELECT * FROM prepare_route_shape_lanes(
    (SELECT COALESCE(list(route_id), []) FROM RoutesView
     WHERE route_type IN (0, 1, 2, 5, 7, 12)
        OR route_type BETWEEN 100 AND 199
        OR route_type BETWEEN 400 AND 405
        OR route_type BETWEEN 900 AND 906),
    simplify_meters := 0.5, reach_meters := 26.0)
);
CREATE OR REPLACE MACRO prepare_route_shape_lanes_bus() AS TABLE (
  SELECT * FROM prepare_route_shape_lanes(
    (SELECT COALESCE(list(route_id), []) FROM RoutesView
     WHERE route_type IN (3, 11)
        OR route_type BETWEEN 200 AND 299
        OR route_type BETWEEN 700 AND 799
        OR route_type = 800),
    simplify_meters := 4.0, reach_meters := 26.0)
);
CREATE OR REPLACE MACRO prepare_route_shape_lanes_other() AS TABLE (
  SELECT * FROM prepare_route_shape_lanes(
    (SELECT COALESCE(list(route_id), []) FROM RoutesView
     WHERE route_type IS NULL OR NOT (route_type IN (0, 1, 2, 3, 5, 7, 11, 12)
        OR route_type BETWEEN 100 AND 199
        OR route_type BETWEEN 200 AND 299
        OR route_type BETWEEN 400 AND 405
        OR route_type BETWEEN 700 AND 799
        OR route_type = 800
        OR route_type BETWEEN 900 AND 906)),
    simplify_meters := 2.0, reach_meters := 26.0)
);

CREATE TABLE IF NOT EXISTS RouteShapeBandsTable (
  route_id VARCHAR,
  route_name VARCHAR,
  route_color_hex VARCHAR,
  route_text_color_hex VARCHAR,
  shape_id VARCHAR,
  shape_pt_sequence DOUBLE,
  shape_pt_lat DOUBLE,
  shape_pt_lon DOUBLE,
  band_index SMALLINT,
  band_count SMALLINT,
  slot FLOAT,
  turn_radius FLOAT,
  bundle FLOAT
);

CREATE OR REPLACE MACRO refresh_route_shape_bands() AS TABLE (
  SELECT * FROM finish_route_shape_bands(
    (SELECT COALESCE(list(DISTINCT route_id), []) FROM RouteShapeLanesTable))
);

CREATE OR REPLACE MACRO get_station_line_bands(
  p_ids, p_kind := 'route', spacing_meters := 30.0
) AS TABLE (
  WITH base AS (
    SELECT 'route' AS entity_kind, rs.route_id AS entity_id, rs.route_id AS route_id,
           rs.route_type, rs.station_id AS node_id, rs.stop_sequence AS seq
    FROM RouteStopsView rs
    WHERE p_kind = 'route' AND rs.route_id IN (SELECT unnest(p_ids))
    UNION ALL
    SELECT 'trip' AS entity_kind, stt.trip_id AS entity_id, t.route_id,
           r.route_type,
           COALESCE(NULLIF(sv.parent_station, ''), stt.stop_id) AS node_id,
           stt.stop_sequence AS seq
    FROM StopTimesView stt
    JOIN TripsView t ON t.trip_id = stt.trip_id
    LEFT JOIN RoutesView r ON r.route_id = t.route_id
    LEFT JOIN StopsView sv ON sv.stop_id = stt.stop_id
    WHERE p_kind = 'trip' AND stt.trip_id IN (SELECT unnest(p_ids))
  ),
  nodes AS (
    SELECT b.entity_kind, b.entity_id, b.route_id, b.route_type, b.node_id,
           MIN(b.seq) AS seq,
           ANY_VALUE(st.stop_lat) AS lat, ANY_VALUE(st.stop_lon) AS lon
    FROM base b
    JOIN StopsView st ON st.stop_id = b.node_id
    WHERE st.stop_lat IS NOT NULL AND st.stop_lon IS NOT NULL
    GROUP BY b.entity_kind, b.entity_id, b.route_id, b.route_type, b.node_id
  ),
  ordered AS (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY entity_id ORDER BY seq, node_id) AS ord
    FROM nodes
  ),
  segs AS (
    SELECT entity_kind, entity_id, route_id, route_type, ord,
           node_id AS from_node, lat AS lat1, lon AS lon1,
           LEAD(node_id) OVER w AS to_node,
           LEAD(lat) OVER w AS lat2, LEAD(lon) OVER w AS lon2
    FROM ordered
    WINDOW w AS (PARTITION BY entity_id ORDER BY ord)
  ),
  corridor AS (
    SELECT *,
           CASE WHEN from_node <= to_node
             THEN from_node || '||' || to_node
             ELSE to_node || '||' || from_node
           END AS corridor_key
    FROM segs
    WHERE to_node IS NOT NULL
  ),
  corridor_entities AS (
    SELECT DISTINCT corridor_key, entity_id, route_type FROM corridor
  ),
  band_order AS (
    SELECT corridor_key, entity_id,
           CAST(ROW_NUMBER() OVER (PARTITION BY corridor_key ORDER BY route_type, entity_id) - 1 AS INTEGER) AS band_index,
           CAST(COUNT(*) OVER (PARTITION BY corridor_key) AS INTEGER) AS band_count
    FROM corridor_entities
  ),
  offset_calc AS (
    SELECT c.entity_kind, c.entity_id, c.route_id, c.ord,
           c.lat1, c.lon1, c.lat2, c.lon2, b.band_index, b.band_count,
           route_band_offset_deg(b.band_index, b.band_count, spacing_meters) AS off_deg,
           COS(RADIANS((c.lat1 + c.lat2) / 2.0)) AS mx,
           SQRT(POWER((c.lon2 - c.lon1) * COS(RADIANS((c.lat1 + c.lat2) / 2.0)), 2)
                + POWER(c.lat2 - c.lat1, 2)) AS seg_len,
           ((c.lon2 - c.lon1) * COS(RADIANS((c.lat1 + c.lat2) / 2.0))) AS dx,
           (c.lat2 - c.lat1) AS dy
    FROM corridor c
    JOIN band_order b USING (corridor_key, entity_id)
  ),
  offset_delta AS (
    SELECT *,
           CASE WHEN seg_len = 0 THEN 0.0 ELSE (dx / seg_len) * off_deg END AS dlat,
           CASE WHEN seg_len = 0 OR mx = 0 THEN 0.0 ELSE ((-dy / seg_len) * off_deg) / mx END AS dlon
    FROM offset_calc
  ),
  out_pts AS (
    SELECT entity_kind, entity_id, route_id, ord AS seq,
           lat1 + dlat AS lat, lon1 + dlon AS lon, band_index, band_count
    FROM offset_delta
    UNION ALL
    SELECT entity_kind, entity_id, route_id, ord + 1 AS seq,
           lat2 + dlat AS lat, lon2 + dlon AS lon, band_index, band_count
    FROM offset_delta od
    WHERE od.ord = (SELECT MAX(o2.ord) FROM offset_delta o2 WHERE o2.entity_id = od.entity_id)
  )
  SELECT o.entity_kind, o.entity_id, o.route_id,
         r.route_name, r.route_color_hex, r.route_text_color_hex, r.route_type_name,
         o.entity_id AS shape_id,
         o.lat AS shape_pt_lat, o.lon AS shape_pt_lon,
         CAST(o.seq AS DOUBLE) AS shape_pt_sequence,
         NULL::DOUBLE AS shape_dist_traveled,
         o.band_index, o.band_count
  FROM out_pts o
  LEFT JOIN RoutesView r ON r.route_id = o.route_id
  ORDER BY o.entity_id, o.seq
);
