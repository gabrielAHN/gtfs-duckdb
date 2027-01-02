CREATE TABLE IF NOT EXISTS RouteShapeBandsTable (
  route_id VARCHAR, route_name VARCHAR, route_color_hex VARCHAR, route_text_color_hex VARCHAR,
  shape_id VARCHAR, shape_pt_sequence DOUBLE, shape_pt_lat DOUBLE, shape_pt_lon DOUBLE,
  band_index SMALLINT, band_count SMALLINT, slot FLOAT, turn_radius FLOAT, bundle FLOAT);
CREATE TABLE IF NOT EXISTS RouteShapeLanesTable (
  route_id VARCHAR, shape_id VARCHAR, shape_pt_sequence DOUBLE, lat DOUBLE, lon DOUBLE,
  band_index BIGINT, band_count BIGINT, slot_s DOUBLE, bundle DOUBLE, turn_radius DOUBLE);
CREATE TABLE IF NOT EXISTS RouteShapeMacroVersion (version VARCHAR);
-- Tables from before 1.3 have other columns.
ALTER TABLE RouteShapeBandsTable ADD COLUMN IF NOT EXISTS bundle FLOAT;
ALTER TABLE RouteShapeLanesTable DROP COLUMN IF EXISTS coslat;
ALTER TABLE RouteShapeLanesTable DROP COLUMN IF EXISTS ux;
ALTER TABLE RouteShapeLanesTable DROP COLUMN IF EXISTS uy;
ALTER TABLE RouteShapeLanesTable DROP COLUMN IF EXISTS shift_s;
ALTER TABLE RouteShapeLanesTable DROP COLUMN IF EXISTS plat;
ALTER TABLE RouteShapeLanesTable DROP COLUMN IF EXISTS plon;
ALTER TABLE RouteShapeLanesTable DROP COLUMN IF EXISTS nlat;
ALTER TABLE RouteShapeLanesTable DROP COLUMN IF EXISTS nlon;
ALTER TABLE RouteShapeLanesTable ADD COLUMN IF NOT EXISTS bundle DOUBLE;
ALTER TABLE RouteShapeLanesTable ADD COLUMN IF NOT EXISTS turn_radius DOUBLE;
