#pragma once

#include <cstdint>
#include <vector>

namespace gtfs {

struct LanePoint {
	double lon;
	double lat;
};

//! One vertex of a drawn route. Between two vertices everything changes evenly. A corner is two vertices at the same
//! place: the first ends the street before it, the second starts the street after it.
struct LaneVertex {
	double lon;
	double lat;
	//! Lanes from the middle of the street, above zero to the left of the route's direction.
	double slot;
	//! How many lanes the routes here take up around the middle of the street, changing gradually along it. More than
	//! there are routes where the lanes are to one side. The same for all routes on the street.
	double bundle;
	//! Meters a lane can be from the middle before its line folds over itself.
	double turn_radius;
	int32_t band_index;
	int32_t band_count;
};

struct LaneOptions {
	//! How far from a street's line a route may run and still be on that street.
	double reach_meters = 26.0;
	//! How much detail of the feed's own lines to leave out, in meters.
	double simplify_meters = 4.0;
	//! How long a route may be, and all of them together. Longer routes are drawn without lanes, and of too many the
	//! longest ones. Stretches of more than 50 km without a point do not count.
	double longest_route_meters = 5e6;
	double longest_total_meters = 40e6;
};

//! A line of a route.
struct LaneLine {
	//! The shape it follows: its place among those of the route.
	size_t shape;
	std::vector<LaneVertex> vertices;
};

struct LaneStats {
	size_t streets = 0;
	size_t edges = 0;
	//! Pairs of routes that have to cross because they come and go on different sides, and the crossings made.
	size_t crossings_needed = 0;
	size_t crossings_made = 0;
};

//! Lays routes that share a street side by side: one centre line for all of them, and one lane for each. Lanes are
//! ordered by where the routes turn off, so they cross at junctions, and only where they must.
//!
//! Each route has one or more shapes. The first one is drawn in full, and has the first line of the result, which may
//! be empty. Of the others, in their order, only the stretches are drawn that no line of the route is near yet, such as
//! a branch or the street of the other direction. Where such a line leaves the others, it starts some way before that,
//! on top of them.
std::vector<std::vector<LaneLine>> LayOutLanes(const std::vector<std::vector<std::vector<LanePoint>>> &routes,
                                               const LaneOptions &options, LaneStats *stats = nullptr);

} // namespace gtfs
