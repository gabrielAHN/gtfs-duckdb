# GTFS DuckDB — function reference

The [docs site](https://gtfs-viz-production-f1a4.up.railway.app/docs/gtfs-duckdb/functions/) groups the functions into Import, Table functions, GTFS functions and Helpers, with examples run on the MBTA subway feed ([markdown](https://gtfs-viz-production-f1a4.up.railway.app/docs/gtfs-duckdb/functions.md)).

## Import

### gtfs_import(directory)

Imports a GTFS feed from a directory in one call: creates the edit tables, drops the previous dataset, reads each GTFS file that exists, creates empty tables for missing optional files and builds the dataset. Pending edits are kept. `stops.txt` is required. Pass `''` for files in the working directory or, in DuckDB-WASM, files registered by name.

```sql
PRAGMA gtfs_import('feed');
```

## Validation

### gtfs_validate(directory[, date])

Checks the GTFS files `gtfs_import` reads (stops, pathways, routes, trips, stop_times, shapes, calendar and calendar_dates) with the rules of the [MobilityData GTFS validator](https://github.com/MobilityData/gtfs-validator), ported to SQL. It returns one row per notice code (`severity`, `code`, `total_notices`), errors first, and keeps every notice in the `gtfs_validation_notices` table. `date` (`YYYY-MM-DD`, default today) is the date that rules about expired or future service check against. It does not import the feed or change the dataset. See [validation.md](validation.md).

```sql
PRAGMA gtfs_validate('feed');
PRAGMA gtfs_validate('feed', '2026-11-24');
SELECT code, filename, csv_row_number, notice FROM gtfs_validation_notices WHERE severity = 'ERROR';
```

### gtfs_validate_sql(directory[, date])

Returns the statements `PRAGMA gtfs_validate(directory, date)` runs, one row each, without running them: `step` (BIGINT, the order to run them in), `section` (`schema`, `begin`, `load`, `missing` or `finish`), `file` (the file a `load` or `missing` statement reads or records, NULL otherwise) and `sql` (one statement, ending with `;`). It checks its arguments as the PRAGMA does, with the same errors. Run the statements in `step` order in one connection, each as its own query: the last one returns the PRAGMA's summary and `gtfs_validation_notices` holds the same notices. On DuckDB v2.0 this frees the working tables between statements, which the PRAGMA cannot; see [validation.md](validation.md#running-the-statements-one-by-one).

```sql
SELECT step, section, file, sql FROM gtfs_validate_sql('feed', '2026-11-24') ORDER BY step;
```

### gtfs_validation_rules()

Lists every rule `gtfs_validate` checks: `code`, `severity`, `notice_fields` and `notice_field_types`, `reachable` (false for the rules that cannot fire on these 8 files) and a `summary`.

```sql
SELECT code, severity, summary FROM gtfs_validation_rules() ORDER BY code;
```

The other `gtfs_validation_*` macros and the `gtfs_validate_rules_*`, `gtfs_vc_*` and `gtfs_vr_*` macros are internal parts of `gtfs_validate`. They can change in any release.

## Scalar Macros

Utility macros for data conversion, available in any SQL query.

### gtfs_time_to_seconds(time_str)

Convert GTFS time string (HH:MM:SS, supports >24h for overnight trips) to total seconds.

```sql
SELECT gtfs_time_to_seconds('08:30:00');  -- Returns 30600
SELECT gtfs_time_to_seconds('25:15:00');  -- Returns 90900 (next day)
```

### location_type_to_name(location_type, parent_station)

Convert GTFS location_type integer to name: Stop, Station, Platform, Exit/Entrance, Pathway Node, Boarding Area.

### pathway_mode_to_name(mode)

Convert pathway_mode integer to name: Walkway(1), Stairs(2), Moving sidewalk(3), Escalator(4), Elevator(5), Fare gate(6), Exit gate(7).

### wheelchair_to_emoji(wheelchair_boarding)

Convert wheelchair_boarding integer to emoji: 🔵(0), 🟢(1), 🔴(2), 🟡(other).

### bidirectional_to_direction(is_bidirectional)

Convert is_bidirectional to text: directional(0), bidirectional(1).

## Query Macros

These macros are available after the GTFS extension is installed. Call them with `SELECT * FROM macro_name(args)`.

### get_station_info(station_id)

Station summary with exit count and pathway connectivity status.

```sql
SELECT * FROM get_station_info('place-pktrm');
```

Returns: `row_id`, `stop_id`, `stop_name`, `stop_lat`, `stop_lon`, `status`, `exit_count`, `location_type_name`, `parent_station`, `wheelchair_status`, `pathway_count`, `pathways_status`

### get_station_stops(station_id)

All stops/nodes belonging to a station (platforms, exits, nodes).

```sql
SELECT * FROM get_station_stops('place-pktrm');
```

Returns: `row_id`, `stop_id`, `stop_name`, `stop_lat`, `stop_lon`, `location_type_name`, `parent_station`, `level_id`, `wheelchair_status`, `status`

### get_station_pathways(station_id)

All pathway connections within a station, with coordinates and angles.

```sql
SELECT * FROM get_station_pathways('place-pktrm');
```

Returns: `row_id`, `pathway_id`, `from_stop_id`, `to_stop_id`, `from_lat`, `from_lon`, `to_lat`, `to_lon`, `traversal_time`, `length`, `stair_count`, `max_slope`, `min_width`, `signposted_as`, `reversed_signposted_as`, `pathway_mode_name`, `pathway_mode`, `direction_type`, `is_bidirectional`, `status`, `from_location_type_name`, `to_location_type_name`, `from_parent_station`, `to_parent_station`, `angle`

### get_station_connections(station_id)

Directed connection graph with time periods. Used by the radial flow dashboard.

```sql
SELECT * FROM get_station_connections('place-pktrm');
```

Returns: `pathway_id`, `from_stop_id`, `from_stop_name`, `from_location_type_name`, `to_stop_id`, `to_stop_name`, `to_location_type_name`, `traversal_time_seconds`, `time_period`, `length`, `pathway_mode_name`, `direction_type`, `is_bidirectional`, `edge_direction`, `angle`

### get_station_routes(station_id)

Shortest-path routes between all node pairs using Dijkstra traversal.

```sql
SELECT * FROM get_station_routes('place-sstat');
```

Returns: `start_stop`, `end_stop`, `shortest_time`, `from_location_type_name`, `to_location_type_name`

### get_pathway_aggregates(station_id)

Pathway data for map visualization.

```sql
SELECT * FROM get_pathway_aggregates('place-pktrm');
```

Returns: `pathway_id`, `from_lat`, `from_lon`, `to_lat`, `to_lon`, `from_stop_id`, `to_stop_id`, `traversal_time`, `pathway_mode_name`, `direction_type`, `angle`

### get_pathways_filtered(station_id, to_stop, from_stop, min_time, max_time, include_null_time, direction_type, pathway_types)

Filtered pathways with multiple optional filters.

```sql
SELECT * FROM get_pathways_filtered('place-pktrm', NULL, NULL, 0, 120, TRUE, NULL, NULL);
```

### get_time_interval_ranges(station_id, to_stop, from_stop)

Logarithmic time bins for slider UI.

```sql
SELECT * FROM get_time_interval_ranges('place-pktrm', NULL, NULL);
```

Returns: `min_value`, `max_value`

### get_route_map_bounds(route_ids)

Bounding box, center, and zoom for a set of routes (uses spatial extension).

```sql
SELECT * FROM get_route_map_bounds(['ROUTE_1', 'ROUTE_2']);
```

Returns: `min_lon`, `max_lon`, `min_lat`, `max_lat`, `center_lon`, `center_lat`, `zoom`

### get_stations_map_bounds()

Bounding box for all stations (uses spatial `ST_Extent` on `geom` column).

```sql
SELECT * FROM get_stations_map_bounds();
```

Returns: `min_lon`, `max_lon`, `min_lat`, `max_lat`, `center_lon`, `center_lat`, `zoom`

### get_stops_map_bounds()

Bounding box for all stops (uses spatial `ST_Extent` on `geom` column).

```sql
SELECT * FROM get_stops_map_bounds();
```

Returns: `min_lon`, `max_lon`, `min_lat`, `max_lat`, `center_lon`, `center_lat`, `zoom`

### get_station_service_routes(station_id)

Routes serving a station.

```sql
SELECT * FROM get_station_service_routes('place-pktrm');
```

Returns: all `RoutesTable` columns for routes serving the station.

### get_stop_service_routes(stop_id)

Routes serving a stop.

```sql
SELECT * FROM get_stop_service_routes('10011');
```

Returns: all `RoutesTable` columns for routes serving the stop.

### fit_zoom(min_lon, max_lon, min_lat, max_lat)

Scalar macro that computes web mercator zoom level from bounding box.

```sql
SELECT fit_zoom(-74.0, -73.9, 40.7, 40.8);
```

Returns: zoom level (INTEGER, 4-17)

### get_trip_reroute_routes(trip_id)

Routes with an alternate stop section between at least two ordered stations shared with the selected
trip. Donor clock time and cross-route `direction_id` are not eligibility conditions.

```sql
SELECT * FROM get_trip_reroute_routes('AFFECTED_TRIP');
```

Returns: `route_id`, `route_name`, `route_short_name`, `route_type_name`, `route_color_hex`,
`donor_trip_id`, `shared_station_count`

### get_trip_reroute_boundary_pairs(trip_id, donor_trip_id)

Ordered shared station pairs whose intermediate stop sequences differ.

```sql
SELECT * FROM get_trip_reroute_boundary_pairs('AFFECTED_TRIP', 'DONOR_TRIP');
```

Returns: `from_station`, `to_station`, `affected_from_sequence`, `affected_to_sequence`,
`donor_from_sequence`, `donor_to_sequence`

### get_reroute_stop_times(trip_id, donor_trip_id, from_station, to_station)

The selected trip with its bounded section replaced by donor stops. Donor timing is scaled into the
selected trip's boundary window.

```sql
SELECT *
FROM get_reroute_stop_times('AFFECTED_TRIP', 'DONOR_TRIP', 'FROM STATION', 'TO STATION');
```

Returns: `stop_sequence`, `stop_id`, `arrival_time`, `departure_time`

## Route Line Macros

Draw routes that share a street or a track side by side, from the GTFS `shapes`
alone (no OSM). Routes that run close together share one line, both directions of
a wide avenue included, and each gets a lane beside the others. Lanes are ordered
by where the routes turn off, so lines cross only where they have to. These macros
write to tables, so run them with `gtfs-tools route-bands` or in a writable DuckDB
session.

A route has a line along its main shape, which is the one with the most points.
Where another of its shapes is more than 50 m from the lines the route has so far,
for 300 m or more, it has another line there, for a branch or for the street of the
other direction. That line starts a few hundred meters before the place where it
leaves the others, on top of them and in the same lane, so that there is no gap. A
shape that itself starts or ends within 50 m of one of them goes on along it for
that, or back along it if it ends there, as long as that does not turn back over the
way it came. Where both leave one terminal along the same street, up to 50 m of that
street are only in the other line. Near its ends the line does not go back and forth,
or round a loop again, where the shape does not, but for a few places. Just before the two part, they can be
in different lanes for a short stretch, as each changes to the lane it goes on in. The
shapes with the most trips come first.

The two-phase pipeline stages into `RouteShapeLanesTable` (the lines and their
lanes) and finishes into `RouteShapeBandsTable` (the same with the name and colors
of each route, which the dashboard reads). `PRAGMA gtfs_prepare_route_cache`
creates both tables.

### prepare_route_shape_lanes_rail() / prepare_route_shape_lanes_bus() / prepare_route_shape_lanes_other()

Phase one: lay out the lines of all routes of one mode group. Insert the results
into `RouteShapeLanesTable`. `prepare_route_shape_lanes(ids)` does the same for a
list of route ids, or of trip ids with `p_kind := 'trip'`. Routes laid out in one
call get lanes beside each other; those of separate calls do not know of each other.

```sql
INSERT INTO RouteShapeLanesTable SELECT * FROM prepare_route_shape_lanes_rail();
INSERT INTO RouteShapeLanesTable SELECT * FROM prepare_route_shape_lanes_bus();
INSERT INTO RouteShapeLanesTable SELECT * FROM prepare_route_shape_lanes_other();
```

Returns the vertices of each line in order:

| Column | Meaning |
| --- | --- |
| `route_id`, `shape_id`, `shape_pt_sequence` | The route (or trip), the shape the line is drawn from and the number of the vertex. If a shape has more than one line, the others have `#2`, `#3` and so on after its id. |
| `lat`, `lon` | A point on the line the routes share, in the middle of the street. |
| `band_index`, `band_count` | The number of the lane, from 0 on the right of the route, and how many routes run here. |
| `slot_s` | Lanes from the middle of the street, above 0 on the left of the route. It changes gradually where routes join or leave. |
| `bundle` | How many lanes the routes here take up around the middle of the street, changing gradually along it: as many as there are routes, or more where the lanes are to one side of the middle. |
| `turn_radius` | How many meters a lane can be from the middle before its line folds over itself in a bend. |

Two vertices of a route at the same place are a corner: the lane before it and the
lane after it.

### finish_route_shape_bands(route_ids)

Phase two: the lines of a set of routes with their names and colors.

```sql
SELECT * FROM finish_route_shape_bands(['R1', 'R2']);
```

Returns: `RouteShapeBandsTable` columns. `slot` is `slot_s`.

### refresh_route_shape_bands()

Finish every route currently staged in `RouteShapeLanesTable`.

```sql
INSERT INTO RouteShapeBandsTable SELECT * FROM refresh_route_shape_bands();
```

Returns: `RouteShapeBandsTable` columns.

### gtfs_lay_out_lanes(points, reach_meters, simplify_meters)

The function behind `prepare_route_shape_lanes`, for points that are not in a GTFS
dataset. `points` is a list of
`{'route': INTEGER, 'shape': INTEGER, 'lon': DOUBLE, 'lat': DOUBLE}` with the points
of each shape in order. The first shape of a route is its main one.
`reach_meters` is how far apart two lines can be and still be one street
(26 above), and `simplify_meters` how much detail to leave out. `reach_meters`
must be above 0, `simplify_meters` 0 or more, and both at most 1000.

```sql
SELECT unnest(
  gtfs_lay_out_lanes(
    [{'route': 1, 'shape': 1, 'lon': 0.0, 'lat': 0.0},
     {'route': 1, 'shape': 1, 'lon': 0.0, 'lat': 0.01}],
    26.0, 4.0),
  recursive := true);
```

Returns a list of `route`, `shape`, `part`, `vertex`, `lon`, `lat`, `slot`,
`bundle`, `turn_radius`, `band_index` and `band_count`. `part` is 1 for the first
line of a shape, 2 for its second one, and `vertex` starts at 0 for each line. A
route has no rows if all of its points are at one place. These points are left out:

- those without a longitude or latitude, or with a longitude beyond 360 degrees
- those at 85 degrees north or south and beyond, which are not on a web map
- those within 1 km of 0, 0, if the line has points elsewhere that are more than
  50 km from its other points
- a single one more than 500 km off a line that goes on where it was

A route longer than 5,000 km gets no lanes and is drawn along its own points. If
all routes together are longer than 40,000 km, so are the longest ones. The same goes
for the lines of branches, which are added up by themselves. Other shapes of these
routes are left out once they add up to 400,000 km. Stretches of more than
50 km without a point, such as a ferry's, do not count.

Lanes are ordered by where the routes turn off, unless there are too many: the
squares of the number of routes on each stretch of street may add up to 4 million
(324,000 for all buses of Paris). Beyond that, the busiest stretches have their
lanes in the order of the list, from one side of the street to the other.

### get_station_line_bands(route_ids, p_kind := 'route', spacing_meters := 30.0)

Schematic banded lines built from station nodes rather than shape geometry: for
the given route ids (or trip ids with `p_kind := 'trip'`) it draws straight
segments between the stations each entity visits, and where several entities
share a station-to-station corridor it fans them into parallel bands. `p_ids` is
a list, so pass an array. This is independent of the `route-bands` pipeline and
does not read `RouteShapeBandsTable`.

```sql
SELECT * FROM get_station_line_bands(['1', '2', '3']);
SELECT * FROM get_station_line_bands(['TRIP_A', 'TRIP_B'], p_kind := 'trip');
```

Returns: `entity_kind`, `entity_id`, `route_id`, `route_name`, `route_color_hex`,
`route_text_color_hex`, `route_type_name`, `shape_id`, `shape_pt_lat`,
`shape_pt_lon`, `shape_pt_sequence`, `shape_dist_traveled`, `band_index`,
`band_count`

## Pathfinding Macros

### find_shortest_path(p_station_id, start_stop, end_stop, max_hops)

Shortest path between two station nodes.

```sql
SELECT * FROM find_shortest_path('place-pktrm', 'door-pktrm-1', 'node-pktrm-platform', 10);
```

Returns: `current_stop`, `destination`, `total_time`, `hop_count`, `path_ids`, `visited_stops`, `path_description`

### find_reachable_stops(p_station_id, start_stop, max_time, max_hops)

All stops reachable from a starting point within time/hop limits.

```sql
SELECT * FROM find_reachable_stops('place-pktrm', 'door-pktrm-1', 120, 5);
```

Returns: `reachable_stop`, `min_time`, `min_hops`

### find_all_paths(p_station_id, start_stop, end_stop, max_hops)

All possible paths between two nodes (not just shortest).

```sql
SELECT * FROM find_all_paths('place-pktrm', 'door-pktrm-1', 'node-pktrm-platform', 5);
```

Returns: `total_time`, `hop_count`, `path_ids`, `route`

### get_direct_pathways(p_station_id, from_stop, to_stop, direction_filter, pathway_types)

Direct (single-hop) pathways with optional filters.

```sql
SELECT * FROM get_direct_pathways('place-pktrm', NULL, NULL, NULL, NULL);
```

Returns: `pathway_id`, `from_stop_id`, `to_stop_id`, `from_lat`, `from_lon`, `to_lat`, `to_lon`, `traversal_time`, `pathway_mode_name`, `pathway_mode`, `direction_type`, `is_bidirectional`

## Network Analysis Macros (Onager)

### get_station_network_stats(p_station_id)

Network statistics for a station.

```sql
SELECT * FROM get_station_network_stats('place-pktrm');
```

Returns: `station_id`, `total_nodes`, `total_edges`, `avg_traversal_time`, `min_traversal_time`, `max_traversal_time`, `most_important_stop`, `max_importance`

### find_station_hubs_direct(p_station_id, top_n)

Most important nodes by connectivity.

```sql
SELECT * FROM find_station_hubs_direct('place-pktrm', 10);
```

Returns: `stop_id`, `importance_score`, `stop_name`, `location_type_name`

## Missing Station-Part Connections

Use only station-part and network macros for internal station connectivity audits:

1. `get_station_stops(station_id)` identifies the station parts to audit.
2. `get_station_pathways(station_id)` identifies direct pathway edges between those parts.
3. `get_station_routes(station_id)` identifies reachable station-part pairs.
4. `find_shortest_path(station_id, start_stop, end_stop, max_hops)` inspects one suspected gap.
5. `find_reachable_stops(station_id, start_stop, max_time, max_hops)` checks the reachable subgraph from a station part.

Do not use `StopsTable` for this task. It contains standalone stops, not the station parts that make up a station's internal pathway graph.

Find station parts with no direct pathway edge:

```sql
WITH parts AS (
  SELECT stop_id, stop_name, location_type_name
  FROM get_station_stops('place-pktrm')
  WHERE location_type_name IN ('Platform', 'Exit/Entrance', 'Pathway Node', 'Boarding Area')
),
edges AS (
  SELECT from_stop_id AS stop_id FROM get_station_pathways('place-pktrm')
  UNION
  SELECT to_stop_id AS stop_id FROM get_station_pathways('place-pktrm')
)
SELECT p.stop_id, p.stop_name, p.location_type_name
FROM parts p
LEFT JOIN edges e USING (stop_id)
WHERE e.stop_id IS NULL
ORDER BY p.location_type_name, p.stop_name, p.stop_id;
```

Find platforms or boarding areas that cannot reach an entrance:

```sql
WITH routes AS (
  SELECT *
  FROM get_station_routes('place-pktrm')
  WHERE shortest_time IS NOT NULL
),
targets AS (
  SELECT stop_id, stop_name, location_type_name
  FROM get_station_stops('place-pktrm')
  WHERE location_type_name IN ('Platform', 'Boarding Area')
),
reachable_exits AS (
  SELECT start_stop AS stop_id
  FROM routes
  WHERE from_location_type_name IN ('Platform', 'Boarding Area')
    AND to_location_type_name = 'Exit/Entrance'
  UNION
  SELECT end_stop AS stop_id
  FROM routes
  WHERE to_location_type_name IN ('Platform', 'Boarding Area')
    AND from_location_type_name = 'Exit/Entrance'
)
SELECT t.stop_id, t.stop_name, t.location_type_name
FROM targets t
LEFT JOIN reachable_exits r USING (stop_id)
WHERE r.stop_id IS NULL
ORDER BY t.location_type_name, t.stop_name, t.stop_id;
```

## Sonification Macros

Turn a feed's schedule into notes an audio engine can play. The macros only compute the notes; the sound stays in the app that plays them.

### gtfs_sonify_stops(p_date, p_route_ids, low_midi, octaves, scale, p_pitch_axis)

A note for every stop served on `p_date`, from its place in the network.

- **Pitch** follows latitude by default. `p_pitch_axis := 'lon'` uses longitude, and `'auto'` uses the longer axis. It is quantized to `scale` (semitone offsets) over `octaves`, starting from `low_midi`.
- **Pan** follows longitude, from -1 to 1.
- **Service day:** `p_date` (`YYYY-MM-DD` or `YYYYMMDD`) keeps the services that run that day, from the `calendar` weekdays and date range plus `calendar_dates` additions and removals. Pending calendar edits apply. With `p_date` NULL, every service counts.
- Pitch and pan are measured over every stop of the day, so a stop keeps its note whatever `p_route_ids` selects.

```sql
SELECT stop_name, route_ids, midi, freq_hz, pan
FROM gtfs_sonify_stops(p_date := '2026-04-22', p_route_ids := ['Red']);
```

Returns: `stop_id`, `stop_name`, `lat`, `lon`, `route_ids`, `pitch_pos`, `pan`, `midi`, `freq_hz`

### gtfs_sonify_events(p_date, p_from, p_to, p_route_ids, low_midi, octaves, scale, p_pitch_axis)

A note for every departure from `p_from` up to `p_to`, in time order. The trip leaving a stop plays that stop's note from `gtfs_sonify_stops`, and `p_date` picks the service day the same way.

- `density`: departures per minute over 15 minutes, relative to the busiest minute.
- `velocity`: rises with `density` and with `accent`, which marks a trip's first and last stop.
- `hue`: the route colour's hue, for a sound per line. `voice` numbers the routes in `route_sort_order`.
- **Route filter:** everything is computed over every route first, so `p_route_ids` returns exactly those routes' rows of the unfiltered result. A line on its own plays its part of the whole.

Every argument is named and optional.

```sql
SELECT t, route_name, stop_name, midi, freq_hz, pan, velocity
FROM gtfs_sonify_events(p_date := '2026-04-22', p_from := '08:00:00', p_to := '09:00:00',
                        p_route_ids := ['Red'], p_pitch_axis := 'lon');
```

Returns: `trip_id`, `route_id`, `route_name`, `route_color_hex`, `hue`, `voice`, `stop_id`, `stop_name`, `stop_sequence`, `lat`, `lon`, `t_sec`, `t`, `midi`, `freq_hz`, `pan`, `density`, `accent`, `velocity`

To draw routes under the notes, use `get_route_shapes_for_routes`, which gives every route's shape points.

### gtfs_note_midi(value, low_midi, octaves, scale) / gtfs_midi_to_hz(midi) / gtfs_hex_to_hue(hex)

Scalar helpers the macros above use:

- `gtfs_note_midi` quantizes a value from 0 to 1 to a MIDI note.
- `gtfs_midi_to_hz` converts a MIDI note to Hz.
- `gtfs_hex_to_hue` reads the hue (0 to 1) of a `#RRGGBB` or `RRGGBB` colour.

```sql
SELECT gtfs_note_midi(0.5), gtfs_midi_to_hz(69), gtfs_hex_to_hue('#DA291C');  -- 61, 440.0, 0.0114
```

## Named Queries

Use with `gtfs-viz query --name <name>`. Add `--data` to print rows.

| Name                  | SQL                                               | Args           |
| --------------------- | ------------------------------------------------- | -------------- |
| `stations`            | `SELECT * FROM StationsTable`                     | none           |
| `stops`               | `SELECT * FROM StopsTable`                        | none           |
| `station-info`        | `SELECT * FROM get_station_info(stationId)`       | `stationId`    |
| `station-stops`       | `SELECT * FROM get_station_stops(stationId)`      | `stationId`    |
| `station-pathways`    | `SELECT * FROM get_station_pathways(stationId)`   | `stationId`    |
| `station-connections` | `SELECT * FROM get_station_connections(stationId)` | `stationId`   |
| `pathway-aggregates`  | `SELECT * FROM get_pathway_aggregates(stationId)` | `stationId`    |
| `station-routes`      | `SELECT * FROM get_station_routes(stationId)`     | `stationId`    |
| `edit-pathways`       | `SELECT * FROM EditPathwayTable`                  | none           |
| `edit-stops`          | `SELECT * FROM EditStopTable`                     | none           |

```bash
gtfs-viz query --name station-info --args-json '{"stationId":"place-pktrm"}' --data
gtfs-viz query --name stations --data
```
