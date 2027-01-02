#include "route_lanes.hpp"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <limits>
#include <map>
#include <set>
#include <unordered_map>
#include <utility>

namespace gtfs {

namespace {

constexpr double EARTH_RADIUS = 6378137.0;
constexpr double PI = 3.14159265358979323846;
constexpr double DEGREE = PI / 180;
constexpr double INF = std::numeric_limits<double>::infinity();
constexpr size_t NONE = static_cast<size_t>(-1);

// All lengths are meters.
constexpr double SAMPLE_STEP = 12;
// Two points of the feed this far apart are not on a street: the line between them is straight and has no samples.
constexpr double LONGEST_LEG = 50000;
// The two directions of a wide avenue are farther apart than two routes in the same direction, and still one street.
constexpr double OPPOSITE_REACH = 1.25;
// Cuts of a street this close are one junction.
constexpr double JUNCTION_REACH = 35;
constexpr double JUNCTION_LENGTH = 70;
// How far from the place where a route changes streets their lines may meet.
constexpr double MEETING_REACH = 60;
// A route that comes back to its own line joins it from OWN_LOOP meters on, or from WAY_BACK on if it comes back the
// same way, not farther beside it than WAY_BACK_SIDE.
constexpr double OWN_LOOP = 150;
constexpr double WAY_BACK = 40;
constexpr double WAY_BACK_SIDE = 12;
// A short part of a route is drawn on its street all the same if it goes this far from the rest of the route: DETOUR in
// between, LAST_STRETCH at an end.
constexpr double DETOUR = 15;
constexpr double LAST_STRETCH = 8;
// The shortest part of a street that counts, and the shortest stretch on it that has a say in where its line runs.
constexpr double SHORTEST_EDGE = 6;
constexpr double SHORTEST_SHARE = 60;
// From this angle on, a turn is a corner. Lanes turn there at one point, so no other vertex may be close to it: on the
// inner side it would lie beyond the lane's own corner.
constexpr double CORNER_ANGLE = 35 * DEGREE;
constexpr double BACK_ANGLE = 150 * DEGREE;
constexpr double CORNER_CLEARANCE = 45;
// Short legs that turn the same way are one corner if that moves the line by less than this.
constexpr double CORNER_LEG = 40;
constexpr double CORNER_SHIFT = 12;
// Over these lengths a lane moves aside for another one, a line moves onto the next street's line, a bundle returns to
// the middle of the street, and the size of a bundle changes.
constexpr double LANE_CHANGE = 60;
constexpr double LINE_CHANGE = 60;
constexpr double BUNDLE_RETURN = 150;
constexpr double SIZE_CHANGE = 75;
constexpr double ROW_STEP = 15;
constexpr double NO_FOLD = 5000;
// Rows closer than this are at the same place.
constexpr double SAME_PLACE = 0.3;
constexpr double SAME_VERTEX = 3;
constexpr double SAME_CORNER = 4;
// Another shape of a route has its own line where it is farther than BRANCH_REACH from the lines that the route has,
// for SHORTEST_BRANCH or more. It may come near them for up to BRANCH_BREAK in between, as where it crosses them. Its
// line starts BRANCH_START before the place where it leaves the others: at low zooms a lane turns off that far from a
// corner. That place is at most BRANCH_SEARCH away.
constexpr double BRANCH_REACH = 50;
constexpr double SHORTEST_BRANCH = 300;
constexpr double BRANCH_BREAK = 150;
constexpr double BRANCH_START = 200;
constexpr double BRANCH_SEARCH = 1000;
constexpr double BRANCH_GAP = 150;
// Lines of a route that are this close are on the same street.
constexpr double SAME_STREET = 10;
// From this many meters to go over on, two lines of a route are not in the same lane: a meter beside it takes 3, and a
// lane 15.
constexpr double SAME_LANE = 3;
// How long all shapes together may be to be looked at for branches, as a multiple of what all routes may be.
constexpr double MOST_SHAPES = 10;

struct Vec {
	Vec() : x(0), y(0) {
	}
	Vec(double x_p, double y_p) : x(x_p), y(y_p) {
	}
	double x;
	double y;
};

Vec operator+(Vec a, Vec b) {
	return Vec(a.x + b.x, a.y + b.y);
}
Vec operator-(Vec a, Vec b) {
	return Vec(a.x - b.x, a.y - b.y);
}
Vec operator*(Vec a, double k) {
	return Vec(a.x * k, a.y * k);
}
double Dot(Vec a, Vec b) {
	return a.x * b.x + a.y * b.y;
}
//! Above zero if b points to the left of a.
double Cross(Vec a, Vec b) {
	return a.x * b.y - a.y * b.x;
}
double Length(Vec a) {
	return std::sqrt(Dot(a, a));
}
double Distance(Vec a, Vec b) {
	return Length(b - a);
}
Vec Unit(Vec a) {
	const double length = Length(a);
	return length > 0 ? a * (1 / length) : Vec();
}
Vec Left(Vec a) {
	return Vec(-a.y, a.x);
}
//! The angle from a to b, above zero to the left.
double Turn(Vec a, Vec b) {
	return std::atan2(Cross(a, b), Dot(a, b));
}
Vec Mix(Vec a, Vec b, double t) {
	return a + (b - a) * t;
}
double Clamp(double value, double low, double high) {
	return std::min(high, std::max(low, value));
}
double SmoothStep(double t) {
	t = Clamp(t, 0, 1);
	return t * t * (3 - 2 * t);
}
double Log2(double value) {
	return std::log(value) / std::log(2.0);
}

struct PathPoint {
	PathPoint() : at(0) {
	}
	PathPoint(Vec p_p, double at_p) : p(p_p), at(at_p) {
	}
	Vec p;
	//! Meters along the path. For a street's centre line: along the line of the route that was first on it.
	double at;
};
using Path = std::vector<PathPoint>;

Vec PositionOf(const Vec &p) {
	return p;
}
Vec PositionOf(const PathPoint &point) {
	return point.p;
}

void Measure(Path &path) {
	double at = 0;
	for (size_t i = 0; i < path.size(); i++) {
		at += i ? Distance(path[i - 1].p, path[i].p) : 0;
		path[i].at = at;
	}
}

//! The segment of the path that holds `at`: a value from 0 to size - 2.
size_t SegmentAt(const Path &path, double at) {
	const auto next = std::upper_bound(path.begin(), path.end(), at,
	                                   [](double value, const PathPoint &point) { return value < point.at; });
	const auto index = static_cast<size_t>(next - path.begin());
	return std::min(path.size() - 2, index ? index - 1 : 0);
}

Vec PositionAt(const Path &path, double at) {
	const size_t i = SegmentAt(path, at);
	const double length = path[i + 1].at - path[i].at;
	return Mix(path[i].p, path[i + 1].p, length > 0 ? Clamp((at - path[i].at) / length, 0, 1) : 0);
}

double ClampTo(const Path &path, double at) {
	return Clamp(at, path.front().at, path.back().at);
}

double DistanceToSegment(Vec p, Vec a, Vec b) {
	const Vec leg = b - a;
	const double square = Dot(leg, leg);
	return Distance(p, a + leg * (square > 0 ? Clamp(Dot(p - a, leg) / square, 0, 1) : 0));
}

//! Douglas-Peucker: which of n elements in a row are needed. Those that are `fixed`, and those whose error is above 1:
//! `error(i, a, b)` is that of element i if everything between a and b is dropped. A long line is done in pieces, as
//! the worst line takes the square of its length.
template <class ERROR>
std::vector<char> FindNeeded(std::vector<char> fixed, const ERROR &error) {
	constexpr size_t PIECE = 4096;
	const size_t n = fixed.size();
	if (n < 3) {
		return std::vector<char>(n, 1);
	}
	fixed.front() = fixed.back() = 1;
	std::vector<char> keep = fixed;
	std::vector<std::pair<size_t, size_t>> parts;
	for (size_t i = 1, from = 0; i < n; i++) {
		if (fixed[i] || i % PIECE == 0) {
			keep[i] = 1;
			parts.push_back(std::make_pair(from, i));
			from = i;
		}
	}
	while (!parts.empty()) {
		const auto part = parts.back();
		parts.pop_back();
		double largest = 1;
		size_t split = 0;
		for (size_t i = part.first + 1; i < part.second; i++) {
			const double here = error(i, part.first, part.second);
			if (here > largest) {
				largest = here;
				split = i;
			}
		}
		if (split) {
			keep[split] = 1;
			parts.push_back(std::make_pair(part.first, split));
			parts.push_back(std::make_pair(split, part.second));
		}
	}
	// Without the ends of the pieces that the line does not need. Every second one first, so that each is between two
	// others that are still there.
	for (size_t step = PIECE; step < n; step *= 2) {
		for (size_t i = step; i < n; i += 2 * step) {
			if (fixed[i]) {
				continue;
			}
			size_t a = i - 1;
			while (!keep[a]) {
				a--;
			}
			size_t b = i + 1;
			while (!keep[b]) {
				b++;
			}
			keep[i] = 0;
			for (size_t k = a + 1; k < b && !keep[i]; k++) {
				keep[i] = error(k, a, b) > 1;
			}
		}
	}
	return keep;
}

template <class T>
std::vector<T> Kept(const std::vector<T> &line, const std::vector<char> &keep) {
	std::vector<T> out;
	for (size_t i = 0; i < line.size(); i++) {
		if (keep[i]) {
			out.push_back(line[i]);
		}
	}
	return out;
}

//! Without the points that are not needed. What was no leg longer than LONGEST_LEG does not become one: a long straight
//! street stays a street. Both ends of a leg that is that long, such as a ferry's, stay too, or it would take the
//! street before or after it along.
template <class T>
std::vector<T> Simplify(const std::vector<T> &line, double tolerance) {
	if (tolerance <= 0) {
		return line;
	}
	const auto length = [&](size_t a, size_t b) {
		return Distance(PositionOf(line[a]), PositionOf(line[b]));
	};
	std::vector<char> fixed(line.size(), 0);
	for (size_t i = 1; i < line.size(); i++) {
		if (length(i - 1, i) > LONGEST_LEG) {
			fixed[i - 1] = fixed[i] = 1;
		}
	}
	auto keep = FindNeeded(fixed, [&](size_t i, size_t a, size_t b) {
		return DistanceToSegment(PositionOf(line[i]), PositionOf(line[a]), PositionOf(line[b])) / tolerance;
	});
	for (size_t i = 1, last = 0; i < line.size(); i++) {
		if (!keep[i]) {
			continue;
		}
		if (i > last + 1 && length(last, i) > LONGEST_LEG) {
			for (size_t k = last + 1; k < i; k++) {
				if (length(last, k + 1) > LONGEST_LEG / 2) {
					keep[k] = 1;
					last = k;
				}
			}
		}
		last = i;
	}
	return Kept(line, keep);
}

//! The place a number of meters along a line before or after one of its elements. False if the line ends before that.
//! `step` is 1 or -1.
template <class T>
bool PlaceFrom(const std::vector<T> &line, size_t i, int step, double meters, Vec &place) {
	for (size_t j = i + static_cast<size_t>(step); j < line.size(); i = j, j += static_cast<size_t>(step)) {
		const double length = Distance(PositionOf(line[i]), PositionOf(line[j]));
		if (length >= meters) {
			place = Mix(PositionOf(line[i]), PositionOf(line[j]), length > 0 ? meters / length : 0);
			return true;
		}
		meters -= length;
	}
	return false;
}

//! Whether a line that comes from one place, through a point and on to another, has come back the way it went. The
//! places are `meters` along the line from the point.
bool IsWayBack(Vec before, Vec point, Vec after, double meters) {
	return std::min(Distance(before, point), Distance(after, point)) > 0.95 * meters &&
	       std::abs(Turn(point - before, after - point)) >= BACK_ANGLE;
}

//! Without repeated points, short spikes and the noise below the tolerance.
std::vector<Vec> Clean(const std::vector<Vec> &raw, double tolerance) {
	constexpr double LONGEST_SPIKE = 30;
	std::vector<Vec> line;
	for (size_t i = 0; i < raw.size(); i++) {
		const Vec p = raw[i];
		if (!line.empty() && Distance(line.back(), p) < 0.5) {
			continue;
		}
		while (line.size() >= 2) {
			const Vec tip = line.back();
			if (std::abs(Turn(tip - line[line.size() - 2], p - tip)) < BACK_ANGLE) {
				break;
			}
			// However close together the points are, a longer way back is a street the route goes into.
			const double first = Distance(tip, p);
			Vec before;
			Vec after = Mix(tip, p, first > LONGEST_SPIKE ? LONGEST_SPIKE / first : 1);
			if (PlaceFrom(line, line.size() - 1, -1, LONGEST_SPIKE, before) &&
			    (first > LONGEST_SPIKE || PlaceFrom(raw, i, 1, LONGEST_SPIKE - first, after)) &&
			    IsWayBack(before, tip, after, LONGEST_SPIKE)) {
				break;
			}
			line.pop_back();
		}
		if (line.empty() || Distance(line.back(), p) >= 0.5) {
			line.push_back(p);
		}
	}
	return Simplify(line, tolerance);
}

//! The same line with points at most a step apart, but for legs that are too long for a street.
Path Densify(const Path &line, double step) {
	Path path;
	for (size_t i = 0; i < line.size(); i++) {
		if (i) {
			const double length = Distance(line[i - 1].p, line[i].p);
			const auto steps = length > LONGEST_LEG ? 1 : static_cast<int>(std::ceil(length / step));
			for (int k = 1; k < steps; k++) {
				const double t = static_cast<double>(k) / steps;
				path.push_back(
				    PathPoint(Mix(line[i - 1].p, line[i].p, t), line[i - 1].at + (line[i].at - line[i - 1].at) * t));
			}
		}
		path.push_back(line[i]);
	}
	return path;
}

Vec DirectionOf(const Path &path, size_t i) {
	const Vec in = i ? Unit(path[i].p - path[i - 1].p) : Vec();
	const Vec out = i + 1 < path.size() ? Unit(path[i + 1].p - path[i].p) : Vec();
	const Vec both = in + out;
	return Length(both) > 1e-6 ? Unit(both) : in;
}

double TurnAt(const Path &path, size_t i) {
	return i && i + 1 < path.size() ? Turn(path[i].p - path[i - 1].p, path[i + 1].p - path[i].p) : 0;
}

//! The direction of travel on arriving at a place, over the last straight meters.
Vec HeadingInto(const Path &line, double at, int way) {
	at = ClampTo(line, at);
	const Vec end = PositionAt(line, at);
	const size_t n = line.size();
	const size_t segment = SegmentAt(line, at);
	Vec from = end;
	double length = 0;
	const auto step = [&](size_t i) {
		const double leg = Distance(from, line[i].p);
		if (length + leg >= 40) {
			from = Mix(from, line[i].p, (40 - length) / leg);
			length = 40;
			return false;
		}
		length += leg;
		from = line[i].p;
		return !(length >= 10 && std::abs(TurnAt(line, i)) >= 25 * DEGREE);
	};
	if (way > 0) {
		for (size_t i = segment + 1; i-- > 0 && step(i);) {
		}
	} else {
		for (size_t i = segment + 1; i < n && step(i); i++) {
		}
	}
	if (length >= 1) {
		return Unit(end - from);
	}
	// At the very end of the line: the way it goes on.
	return Unit(PositionAt(line, at + way * 25) - end);
}

Vec HeadingOut(const Path &line, double at, int way) {
	return HeadingInto(line, at, -way) * -1;
}

//! Mean of the values within `half` meters each way, twice: a point counts less the farther it is.
std::vector<double> SmoothAlong(const Path &path, std::vector<double> values, double half) {
	const size_t n = path.size();
	for (int pass = 0; pass < 2 && n > 1; pass++) {
		std::vector<double> sum(n, 0);
		for (size_t i = 1; i < n; i++) {
			sum[i] = sum[i - 1] + (values[i] + values[i - 1]) / 2 * (path[i].at - path[i - 1].at);
		}
		const auto sum_to = [&](double at) {
			if (at <= path[0].at) {
				return (at - path[0].at) * values[0];
			}
			if (at >= path[n - 1].at) {
				return sum[n - 1] + (at - path[n - 1].at) * values[n - 1];
			}
			const size_t i = SegmentAt(path, at);
			const double length = path[i + 1].at - path[i].at;
			const double t = length > 0 ? (at - path[i].at) / length : 0;
			return sum[i] + length * t * (values[i] + t * (values[i + 1] - values[i]) / 2);
		};
		std::vector<double> out(n);
		for (size_t i = 0; i < n; i++) {
			out[i] = (sum_to(path[i].at + half) - sum_to(path[i].at - half)) / (2 * half);
		}
		values = std::move(out);
	}
	return values;
}

//! Where a + s * along_a and b + t * along_b meet.
bool Intersect(Vec a, Vec along_a, Vec b, Vec along_b, double &s, double &t) {
	const double cross = Cross(along_a, along_b);
	if (std::abs(cross) < 1e-9) {
		return false;
	}
	s = Cross(b - a, along_b) / cross;
	t = Cross(b - a, along_a) / cross;
	return true;
}

//! Eases narrow steps to the side: two opposite bends close together, after which the line goes on as before. Lanes
//! beside the line cannot follow the bends, and a gentle slope shows the same. The same goes for a bump: a line that
//! steps to the side and right back is drawn straight.
Path EaseSteps(const Path &line) {
	constexpr double LONGEST = 40;
	constexpr double WIDEST = 15;
	constexpr double BUMP_ASIDE = 5;
	constexpr double REACH = 40;
	constexpr double BEND = 20 * DEGREE;
	const size_t n = line.size();
	const auto bends = [&](Vec before, Vec p, Vec after) {
		return std::abs(Turn(p - before, after - p)) >= BEND;
	};
	// `out` is the line up to the point before i, and the rest is still as it was.
	Path out(line.begin(), line.begin() + std::min<std::ptrdiff_t>(1, static_cast<std::ptrdiff_t>(n)));
	size_t i = 1;
	while (i + 2 < n) {
		const Vec in = Unit(line[i].p - out.back().p);
		const double first = Turn(in, line[i + 1].p - line[i].p);
		double turned = first;
		bool eased = false;
		for (size_t j = i + 1; std::abs(first) >= BEND && j + 1 < n && line[j].at - line[i].at <= LONGEST; j++) {
			const double last = Turn(line[j].p - line[j - 1].p, line[j + 1].p - line[j].p);
			turned += last;
			const Vec on = Unit(line[j + 1].p - line[j].p);
			const Vec along = Unit(in + on);
			const double aside = std::abs(Cross(along, line[j].p - line[i].p));
			double widest = aside;
			for (size_t k = i + 1; k < j; k++) {
				widest = std::max(widest, std::abs(Cross(along, line[k].p - line[i].p)));
			}
			const bool bump = j > i + 1 && aside <= BUMP_ASIDE;
			if ((first * last >= 0 && !bump) || std::abs(last) < BEND || std::abs(turned) >= CORNER_ANGLE ||
			    widest > WIDEST) {
				continue;
			}
			// Up to the next bend on either side.
			const double middle = (line[i].at + line[j].at) / 2;
			Path before(1, line[i]);
			before.push_back(out.back());
			for (size_t k = out.size() - 1;
			     k > 0 && out[k].at > middle - REACH && !bends(out[k - 1].p, out[k].p, before[before.size() - 2].p);
			     k--) {
				before.push_back(out[k - 1]);
			}
			std::reverse(before.begin(), before.end());
			size_t after = j + 1;
			while (after + 1 < n && line[after].at < middle + REACH &&
			       !bends(line[after - 1].p, line[after].p, line[after + 1].p)) {
				after++;
			}
			const Path behind(line.begin() + static_cast<std::ptrdiff_t>(j),
			                  line.begin() + static_cast<std::ptrdiff_t>(after + 1));
			const double from = std::max(before.front().at, middle - REACH);
			const double to = std::min(behind.back().at, middle + REACH);
			if (to - from < std::max(20.0, 4 * aside)) {
				continue;
			}
			std::vector<double> stops;
			for (int k = 0; k <= 8; k++) {
				stops.push_back(from + (to - from) * k / 8);
			}
			for (; !out.empty() && out.back().at >= from; out.pop_back()) {
				stops.push_back(out.back().at);
			}
			size_t next = j + 1;
			for (; next < n && line[next].at <= to; next++) {
				stops.push_back(line[next].at);
			}
			std::sort(stops.begin(), stops.end());
			stops.erase(std::unique(stops.begin(), stops.end()), stops.end());
			// With the points next to it, which stay.
			Path part;
			if (!out.empty()) {
				part.push_back(out.back());
				out.pop_back();
			}
			for (const auto at : stops) {
				const Vec old_line = at <= line[i].at ? PositionAt(before, at) : line[i].p + in * (at - line[i].at);
				const Vec new_line = at >= line[j].at ? PositionAt(behind, at) : line[j].p + on * (at - line[j].at);
				part.push_back(PathPoint(Mix(old_line, new_line, SmoothStep((at - from) / (to - from))), at));
			}
			if (next < n) {
				part.push_back(line[next]);
			}
			part = Simplify(part, 0.3);
			out.insert(out.end(), part.begin(), part.end() - (next < n ? 1 : 0));
			i = next;
			eased = true;
			break;
		}
		if (!eased) {
			out.push_back(line[i++]);
		}
	}
	out.insert(out.end(), line.begin() + static_cast<std::ptrdiff_t>(std::min(i, n)), line.end());
	return out;
}

//! Takes out the short steps that are left, which would make two corners on top of each other.
Path DropJogs(const Path &line) {
	constexpr double SHORT = 6;
	if (line.size() < 4) {
		return line;
	}
	Path out(line.begin(), line.begin() + 2);
	Path rest(line.rbegin(), line.rend() - 2);
	while (rest.size() > 1) {
		const PathPoint here = out.back();
		const PathPoint next = rest.back();
		const Vec leg = next.p - here.p;
		const double first = Turn(here.p - out[out.size() - 2].p, leg);
		const double second = Turn(leg, rest[rest.size() - 2].p - next.p);
		rest.pop_back();
		if (Length(leg) >= SHORT || first * second >= 0 || std::min(std::abs(first), std::abs(second)) < 20 * DEGREE) {
			out.push_back(next);
			continue;
		}
		out.back() = PathPoint(Mix(here.p, next.p, 0.5), (here.at + next.at) / 2);
		if (out.size() > 2) {
			rest.push_back(out.back());
			out.pop_back();
		}
	}
	out.insert(out.end(), rest.rbegin(), rest.rend());
	return out;
}

//! Makes one vertex of two that are so close that they would make a step to the side.
Path MergeClose(const Path &line) {
	if (line.size() < 4) {
		return line;
	}
	Path out(line.begin(), line.begin() + 2);
	for (size_t i = 2; i + 1 < line.size(); i++) {
		PathPoint &last = out.back();
		if (Distance(last.p, line[i].p) >= SAME_VERTEX) {
			out.push_back(line[i]);
		} else {
			last = PathPoint(Mix(last.p, line[i].p, 0.5), (last.at + line[i].at) / 2);
		}
	}
	out.push_back(line.back());
	return out;
}

//! Draws a turn made of several short legs as one corner, where the lines before and after it meet. Lanes beside the
//! line can then turn at one point each, however wide the bundle is. The shortest leg goes first.
Path Sharpen(Path line) {
	const size_t n = line.size();
	// The points that are left, as a list.
	std::vector<size_t> before(n);
	std::vector<size_t> after(n);
	for (size_t i = 0; i < n; i++) {
		before[i] = i ? i - 1 : NONE;
		after[i] = i + 1 < n ? i + 1 : NONE;
	}
	// Whether the leg from a point to the next one can become a corner, and where.
	const auto meet = [&](size_t i, Vec &corner) {
		const size_t j = after[i];
		if (before[i] == NONE || j == NONE || after[j] == NONE) {
			return false;
		}
		const Vec in = Unit(line[i].p - line[before[i]].p);
		const Vec leg = line[j].p - line[i].p;
		const Vec out = Unit(line[after[j]].p - line[j].p);
		const double first = Turn(in, leg);
		const double second = Turn(leg, out);
		const double total = std::abs(first + second);
		double s = 0;
		double t = 0;
		if (Length(leg) >= CORNER_LEG || first * second <= 0 || total < CORNER_ANGLE || total > BACK_ANGLE ||
		    !Intersect(line[i].p, in, line[j].p, out, s, t) || s < 0 || t > 0) {
			return false;
		}
		corner = line[i].p + in * s;
		return DistanceToSegment(corner, line[i].p, line[j].p) <= CORNER_SHIFT;
	};
	std::set<std::pair<double, size_t>> legs;
	std::vector<double> length(n, INF);
	const auto check = [&](size_t i) {
		if (i == NONE) {
			return;
		}
		if (length[i] < INF) {
			legs.erase(std::make_pair(length[i], i));
			length[i] = INF;
		}
		Vec corner;
		if (meet(i, corner)) {
			length[i] = Distance(line[i].p, line[after[i]].p);
			legs.insert(std::make_pair(length[i], i));
		}
	};
	for (size_t i = 0; i < n; i++) {
		check(i);
	}
	std::vector<char> gone(n, 0);
	while (!legs.empty()) {
		const size_t i = legs.begin()->second;
		const size_t j = after[i];
		legs.erase(legs.begin());
		length[i] = INF;
		Vec corner;
		meet(i, corner);
		line[j] = PathPoint(corner, (line[i].at + line[j].at) / 2);
		gone[i] = 1;
		before[j] = before[i];
		after[before[i]] = j;
		check(before[before[j]]);
		check(before[j]);
		check(j);
		check(after[j]);
	}
	Path out;
	for (size_t i = 0; i < n; i++) {
		if (!gone[i]) {
			out.push_back(line[i]);
		}
	}
	return out;
}

//! A value given at both ends of an edge that fades towards zero between them.
double Fade(double first, double last, double length, double reach, double x) {
	x = Clamp(x, 0, length);
	const double whole = 1 - std::exp(-2 * length / reach);
	const auto part = [&](double from_end) {
		return std::exp(-from_end / reach) * (1 - std::exp(-2 * (length - from_end) / reach)) / whole;
	};
	return first * part(x) + last * part(length - x);
}

//! Where a sample of a route is on its street.
struct Place {
	int32_t street = -1;
	int8_t way = 1;
	double at = 0;
	double side = 0;
};

//! A part of a route on one street, from sample `first` to `last`.
struct Leg {
	int32_t street;
	int8_t way;
	size_t first;
	size_t last;
	//! The cuts of the street it runs between. The same ones if it is too short to count.
	size_t from;
	size_t to;
};

//! A part of a route on one edge.
struct Hop {
	int32_t edge;
	int8_t way;
	size_t leg;
	//! Meters along the route, on its own points.
	double start;
	double end;
};

//! A line of a route: the first one follows a whole shape, the others follow parts of the other shapes. All lines of a
//! route are in one lane where they are on the same street.
struct Route {
	Path path;
	std::vector<Place> places;
	std::vector<Leg> legs;
	std::vector<Hop> hops;
	//! The first line of the same route.
	int32_t main;
	//! The shape it follows: its place among those of the route.
	size_t shape;
	//! Which samples are near an earlier line of the same route.
	std::vector<char> repeats;
	//! Whether it starts, or ends, on another line of the same route.
	bool leaves_first;
	bool leaves_last;
	//! The next BRANCH_GAP meters of its shape: before its first point, going back, and after its last one.
	std::vector<Vec> before;
	std::vector<Vec> after;
};

struct Street {
	//! The samples of the route that was first on it, and which part of that route it is.
	Path line;
	int32_t leader;
	size_t leader_leg;
	//! What is drawn.
	Path centre;
	//! Its corners, meters along it.
	std::vector<double> corners;
	//! Where its set of routes changes. An edge is what lies between two of them.
	std::vector<double> cuts;
	size_t first_edge;
};

struct Edge {
	int32_t street;
	size_t cut;
	//! One line of each route.
	std::vector<int32_t> routes;
	//! The other lines of these routes, each with the place of its route in `routes`.
	std::vector<std::pair<int32_t, size_t>> repeats;
	//! For each of `routes`, its place from the left along the street.
	std::vector<int32_t> lane;
	//! For each pair of `routes`, the shared stretch it belongs to. Empty if there are too many: then the lanes are in
	//! the order of the feed from left to right, seen along the street (1) or against it (-1).
	std::vector<int32_t> shared;
	int8_t feed_way = 1;

	size_t IndexOf(int32_t route) const {
		for (const auto &repeat : repeats) {
			if (repeat.first == route) {
				return repeat.second;
			}
		}
		return static_cast<size_t>(std::lower_bound(routes.begin(), routes.end(), route) - routes.begin());
	}
	//! Whether the lane of the route is decided for this line of it.
	bool Leads(int32_t route) const {
		return std::binary_search(routes.begin(), routes.end(), route);
	}
	double Size() const {
		return static_cast<double>(routes.size());
	}
	//! Lanes to the left of the middle.
	double Slot(int32_t route) const {
		return (Size() - 1) / 2 - lane[IndexOf(route)];
	}
};

//! A stretch that two routes run together. Sides are seen along the first route: above zero if it is on the left.
struct Shared {
	int32_t a;
	int32_t b;
	uint32_t a_first;
	uint32_t a_last;
	uint32_t b_first;
	uint32_t b_last;
	bool same_way;
	int8_t side_at_start;
	int8_t side_at_end;
	int8_t side_decided;
	//! What it costs if they cross there. More if neither of them turns: then they cross while side by side.
	int8_t start_weight;
	int8_t end_weight;
};

//! Stretches where two routes go on together, but one of them along another of its lines. The order is the same in all.
struct Group {
	size_t first;
	//! 1 if the sides of this stretch are those of the first one, -1 if they are the opposite.
	int side;
	//! For the first stretch, the sides that all of them want, and the one that was decided.
	int wanted;
	int decided;
};

//! How routes go from one street to the next.
struct Move {
	//! Where they leave the street before and enter the one after, meters along each.
	double leave;
	double enter;
	//! Whether the lines of the streets touch there, and whether the route turns there.
	bool touches;
	bool corner;
	Vec point;
};

//! A vertex of a route that is being drawn.
struct Row {
	Vec p;
	size_t hop;
	//! Meters along the street of the hop, and along the drawn line.
	double street_at;
	double at;
	double slot;
	double size;
	double room;
	//! A corner is two rows: 1 for the first, 2 for the second.
	int corner;
	//! Whether the line of the street has a vertex here.
	bool vertex;
};

Vec PositionOf(const Row &row) {
	return row.p;
}

Row Between(const Row &a, const Row &b, double at) {
	const double length = b.at - a.at;
	const double t = length > 0 ? (at - a.at) / length : 0;
	Row row = t < 0.5 ? a : b;
	row.p = Mix(a.p, b.p, t);
	row.at = at;
	row.slot = a.slot + (b.slot - a.slot) * t;
	row.size = a.size + (b.size - a.size) * t;
	row.corner = 0;
	row.vertex = false;
	return row;
}

class SegmentIndex {
public:
	//! Keeps only the first `most_p` segments of each place.
	explicit SegmentIndex(double reach, int32_t most_p = std::numeric_limits<int32_t>::max())
	    : cell(reach + SAMPLE_STEP), most(most_p) {
	}

	void Add(int32_t street, const Path &line) {
		for (size_t i = 0; i + 1 < line.size(); i++) {
			AddAt(line[i].p, street, i);
			if (Distance(line[i].p, line[i + 1].p) > cell) {
				AddAt(line[i + 1].p, street, i);
			}
		}
	}

	template <class VISIT>
	void Near(Vec p, const VISIT &visit) const {
		const int64_t cx = CellOf(p.x);
		const int64_t cy = CellOf(p.y);
		for (int64_t x = cx - 1; x <= cx + 1; x++) {
			for (int64_t y = cy - 1; y <= cy + 1; y++) {
				const auto found = heads.find(Key(x, y));
				int32_t i = found == heads.end() ? -1 : found->second;
				while (i >= 0) {
					const Entry &entry = entries[static_cast<size_t>(i)];
					visit(entry.street, static_cast<size_t>(entry.segment));
					i = entry.next;
				}
			}
		}
	}

private:
	struct Entry {
		int32_t street;
		int32_t segment;
		int32_t next;
		int32_t count;
	};
	void AddAt(Vec p, int32_t street, size_t segment) {
		int32_t &head = heads.insert(std::make_pair(Key(CellOf(p.x), CellOf(p.y)), -1)).first->second;
		const int32_t count = head < 0 ? 1 : entries[static_cast<size_t>(head)].count + 1;
		if (count <= most) {
			entries.push_back({street, static_cast<int32_t>(segment), head, count});
			head = static_cast<int32_t>(entries.size() - 1);
		}
	}
	int64_t CellOf(double value) const {
		return static_cast<int64_t>(std::floor(value / cell));
	}
	static int64_t Key(int64_t x, int64_t y) {
		return x * 4194304 + y;
	}
	double cell;
	int32_t most;
	std::vector<Entry> entries;
	std::unordered_map<int64_t, int32_t> heads;
};

// What a sample of a route can be on, besides a street that is known already.
constexpr int32_t OWN_LINE = -1;
constexpr int32_t EARLIER_SELF = -2;

using Shape = std::vector<LanePoint>;

class LaneLayout {
public:
	explicit LaneLayout(const LaneOptions &options_p)
	    : options(options_p), scale(1), index(options_p.reach_meters * OPPOSITE_REACH) {
	}

	std::vector<std::vector<LaneLine>> Run(const std::vector<std::vector<Shape>> &input) {
		Read(input);
		lines_of.resize(input.size());
		for (const auto r : order) {
			FollowStreets(static_cast<int32_t>(r));
		}
		DrawCentres();
		CutStreets();
		FindMoves();
		FindShared();
		TieBranches();
		OrderLanes();
		SettleBundles();
		std::vector<std::vector<LaneLine>> out(input.size());
		for (size_t r = 0; r < routes.size(); r++) {
			const Route &route = routes[r];
			LaneLine line = {route.shape, std::vector<LaneVertex>()};
			if (!route.hops.empty()) {
				line.vertices = Draw(static_cast<int32_t>(r));
			}
			if (line.vertices.size() < 2) {
				line.vertices = DrawAlone(route);
			}
			auto &lines = out[static_cast<size_t>(route.main)];
			for (const bool at_end : {false, true}) {
				if ((at_end ? route.leaves_last : route.leaves_first) && line.vertices.size() > 1) {
					JoinLane(line.vertices, at_end, lines);
				}
			}
			if (route.leaves_first || route.leaves_last) {
				DropFolds(line.vertices, route, input[static_cast<size_t>(route.main)][route.shape], lines);
			}
			lines.push_back(std::move(line));
		}
		for (size_t r = 0; r < out.size(); r++) {
			for (auto &line : out[r]) {
				if (!input[r].empty()) {
					KeepLongitude(input[r][line.shape], line.vertices);
				}
			}
		}
		return out;
	}

	LaneStats Stats() const {
		LaneStats stats;
		stats.streets = streets.size();
		stats.edges = edges.size();
		// For each group, how many of its ends want the first route on the left, and on the right.
		std::vector<std::pair<size_t, size_t>> ends(groups.size());
		for (size_t s = 0; s < stretches.size(); s++) {
			auto &sides = ends[groups[s].first];
			for (const int side : {stretches[s].side_at_start, stretches[s].side_at_end}) {
				(side * groups[s].side > 0 ? sides.first : sides.second) += side != 0;
			}
		}
		for (size_t s = 0; s < groups.size(); s++) {
			stats.crossings_needed += std::min(ends[s].first, ends[s].second);
			stats.crossings_made += groups[s].decided > 0 ? ends[s].second : ends[s].first;
		}
		return stats;
	}

private:
	void Read(const std::vector<std::vector<Shape>> &input) {
		std::vector<Shape> lines;
		double lat_sum = 0;
		double count = 0;
		double lon = INF;
		for (const auto &shapes : input) {
			lines.push_back(shapes.empty() ? Shape() : Usable(shapes[0], lon));
			for (const auto &point : lines.back()) {
				lat_sum += point.lat;
				count++;
			}
		}
		// Web Mercator, so that angles here are angles on the map, scaled to meters at the feed's latitude.
		scale = EARTH_RADIUS * std::cos((count > 0 ? lat_sum / count : 0) * DEGREE);
		routes.resize(input.size());
		for (size_t r = 0; r < input.size(); r++) {
			routes[r].path = PathOf(lines[r]);
			routes[r].main = static_cast<int32_t>(r);
			routes[r].shape = 0;
			if (routes[r].path.size() > 1) {
				order.push_back(r);
			}
		}
		const auto longer = [&](size_t a, size_t b) {
			return routes[a].path.back().at > routes[b].path.back().at;
		};
		// The longest route of a street leads it as far as possible.
		std::stable_sort(order.begin(), order.end(), longer);
		DropLongest(order);
		for (const auto r : order) {
			routes[r].path = Densify(routes[r].path, SAMPLE_STEP);
			routes[r].repeats.assign(routes[r].path.size(), 0);
		}
		// Branches come after all of them, so that they start on streets that are known.
		double looked_at = 0;
		for (size_t r = 0; r < input.size(); r++) {
			if (routes[r].path.size() < 2 || !routes[r].repeats.empty()) {
				FindBranches(r, input[r], lon, looked_at);
			}
		}
		std::vector<size_t> branches;
		for (size_t r = input.size(); r < routes.size(); r++) {
			branches.push_back(r);
		}
		std::stable_sort(branches.begin(), branches.end(), longer);
		DropLongest(branches);
		order.insert(order.end(), branches.begin(), branches.end());
	}

	//! Of lines in the order of their length, the longest ones do without lanes: by themselves, or if all are too long
	//! together.
	void DropLongest(std::vector<size_t> &lines) const {
		double total = 0;
		size_t first = lines.size();
		while (first > 0) {
			const double length = SampledLength(routes[lines[first - 1]].path);
			if (length > options.longest_route_meters || total + length > options.longest_total_meters) {
				break;
			}
			total += length;
			first--;
		}
		lines.erase(lines.begin(), lines.begin() + static_cast<std::ptrdiff_t>(first));
	}

	//! The points of a shape on the map, without needless ones.
	Path PathOf(const Shape &points) const {
		std::vector<Vec> line;
		for (const auto &point : points) {
			line.push_back(
			    Vec(scale * point.lon * DEGREE, scale * std::log(std::tan(PI / 4 + point.lat * DEGREE / 2))));
		}
		Path path;
		for (const auto &p : Clean(line, options.simplify_meters)) {
			path.push_back(PathPoint(p, 0));
		}
		Measure(path);
		return path;
	}

	//! Adds a line for each stretch of the other shapes of a route that none of its lines is near yet.
	void FindBranches(size_t r, const std::vector<Shape> &shapes, double &lon, double &looked_at) {
		std::vector<Path> lines;
		SegmentIndex near(BRANCH_REACH);
		const auto add = [&](const Path &line) {
			near.Add(static_cast<int32_t>(lines.size()), line);
			lines.push_back(line);
		};
		add(routes[r].path);
		for (size_t s = 1; s < shapes.size(); s++) {
			Path path = PathOf(Usable(shapes[s], lon));
			const double length = SampledLength(path);
			// Keeps the time in check. No city comes near this.
			if (path.size() < 2 || length > options.longest_route_meters ||
			    looked_at + length > MOST_SHAPES * options.longest_total_meters) {
				continue;
			}
			looked_at += length;
			path = Densify(path, SAMPLE_STEP);
			std::vector<double> away(path.size(), INF);
			for (size_t i = 0; i < path.size(); i++) {
				near.Near(path[i].p, [&](int32_t line, size_t segment) {
					const Path &other = lines[static_cast<size_t>(line)];
					away[i] = std::min(away[i], DistanceToSegment(path[i].p, other[segment].p, other[segment + 1].p));
				});
			}
			for (const auto &part : BranchesOf(path, away)) {
				const auto first = static_cast<std::ptrdiff_t>(part.first);
				const auto end = static_cast<std::ptrdiff_t>(part.second + 1);
				Route branch = Route();
				branch.path.assign(path.begin() + first, path.begin() + end);
				for (auto i = first; i < end; i++) {
					branch.repeats.push_back(away[static_cast<size_t>(i)] <= BRANCH_REACH);
				}
				branch.leaves_first = part.first > 0;
				branch.leaves_last = part.second + 1 < path.size();
				for (size_t i = part.first; i-- > 0 && path[part.first].at - path[i].at <= BRANCH_GAP;) {
					branch.before.push_back(path[i].p);
				}
				for (size_t i = part.second + 1; i < path.size() && path[i].at - path[part.second].at <= BRANCH_GAP;
				     i++) {
					branch.after.push_back(path[i].p);
				}
				// A shape that starts or ends on another line, or on the other side of its street, goes on along it, so
				// that it gets into its lane.
				if (!branch.leaves_first && away.front() <= BRANCH_REACH) {
					std::reverse(branch.path.begin(), branch.path.end());
					std::reverse(branch.repeats.begin(), branch.repeats.end());
					GoOnward(branch, near, lines);
					std::reverse(branch.path.begin(), branch.path.end());
					std::reverse(branch.repeats.begin(), branch.repeats.end());
					branch.leaves_first = true;
				}
				if (!branch.leaves_last && away.back() <= BRANCH_REACH) {
					GoOnward(branch, near, lines);
					branch.leaves_last = true;
				}
				Measure(branch.path);
				branch.main = static_cast<int32_t>(r);
				branch.shape = s;
				add(branch.path);
				routes.push_back(std::move(branch));
			}
		}
	}

	//! Adds the next BRANCH_START meters of the line that is nearest to the last point of a branch: in the way of the
	//! branch, but if the line ends there, in the other one. Nothing if that goes back over the branch, as where both
	//! start at one terminal: then the branch is on top of the line as it is.
	void GoOnward(Route &branch, const SegmentIndex &near, const std::vector<Path> &lines) const {
		constexpr double LEAST = 30;
		constexpr double AROUND = 50;
		constexpr double FAR = 25;
		// The last meters of the branch, the other way round.
		Path tail;
		for (size_t k = branch.path.size(); k-- > 0 && (tail.empty() || tail.back().at < 2 * AROUND);) {
			const Vec q = branch.path[k].p;
			tail.push_back(PathPoint(q, tail.empty() ? 0 : tail.back().at + Distance(tail.back().p, q)));
		}
		const Vec p = tail.front().p;
		Vec heading;
		for (size_t k = 1; k < tail.size() && Length(heading) < FAR; k++) {
			heading = p - tail[k].p;
		}
		const Path *line = nullptr;
		size_t segment = 0;
		double least = INF;
		near.Near(p, [&](int32_t l, size_t i) {
			const Path &other = lines[static_cast<size_t>(l)];
			const double distance = DistanceToSegment(p, other[i].p, other[i + 1].p);
			if (distance < least) {
				least = distance;
				line = &other;
				segment = i;
			}
		});
		if (!line) {
			return;
		}
		const Vec a = (*line)[segment].p;
		const Vec b = (*line)[segment + 1].p;
		const double length = Dot(b - a, b - a);
		const Vec start = Mix(a, b, length > 0 ? Clamp(Dot(p - a, b - a) / length, 0, 1) : 0);
		const bool forward = Dot(heading, b - a) >= 0;
		Path best;
		double best_length = 0;
		double shared = 0;
		for (const bool ahead : {forward, !forward}) {
			Path onward(1, PathPoint(start, 0));
			for (size_t i = ahead ? segment + 1 : segment; i < line->size(); ahead ? i++ : i--) {
				const Vec q = (*line)[i].p;
				const double at = onward.back().at + Distance(onward.back().p, q);
				if (at > BRANCH_START + AROUND) {
					break;
				}
				onward.push_back(PathPoint(q, at));
			}
			const size_t back = GoesBack(tail, onward, AROUND);
			const double over = onward[back].at;
			onward.erase(onward.begin(), onward.begin() + static_cast<std::ptrdiff_t>(back));
			onward.resize(BeforeTurn(onward, AROUND));
			const double more = onward.back().at - over;
			if (over <= AROUND && more > 0 && best_length < LEAST && more > best_length) {
				best = onward;
				best_length = more;
				shared = over;
			}
		}
		// Without the meters at a terminal that both have before they go different ways.
		for (size_t k = 1; k < tail.size() && tail[k].at <= shared && !best.empty(); k++) {
			branch.path.pop_back();
			branch.repeats.pop_back();
		}
		branch.path.insert(branch.path.end(), best.begin(), best.end());
		branch.repeats.insert(branch.repeats.end(), best.size(), 1);
	}

	//! The sample up to which the first meters of a line go back over another one, on the same street.
	size_t GoesBack(const Path &tail, const Path &onward, double meters) const {
		size_t back = 0;
		for (size_t i = 0; i + 1 < onward.size() && onward[i].at < meters; i++) {
			const Vec next = Unit(onward[i + 1].p - onward[i].p);
			const Vec middle = Mix(onward[i].p, onward[i + 1].p, 0.5);
			for (size_t k = 0; k + 1 < tail.size(); k++) {
				if (Dot(next, Unit(tail[k].p - tail[k + 1].p)) < std::cos(BACK_ANGLE) &&
				    DistanceToSegment(middle, tail[k].p, tail[k + 1].p) < options.reach_meters) {
					back = i + 1;
				}
			}
		}
		return back;
	}

	//! How many samples of a line there are in its first BRANCH_START meters before it turns back, as at a terminal.
	static size_t BeforeTurn(const Path &path, double around) {
		constexpr double BACK = -0.35;
		size_t before = 0;
		size_t after = 0;
		for (size_t i = 1; i < path.size(); i++) {
			if (path[i].at - path[0].at > BRANCH_START) {
				return i;
			}
			while (path[i].at - path[before].at > around) {
				before++;
			}
			while (after + 1 < path.size() && path[after].at - path[i].at < around) {
				after++;
			}
			if (Dot(Unit(path[i].p - path[before].p), Unit(path[after].p - path[i].p)) < BACK) {
				return i;
			}
		}
		return path.size();
	}

	//! The first and last samples of the parts of a shape that need a line, given how far each sample is from the lines
	//! that its route has.
	static std::vector<std::pair<size_t, size_t>> BranchesOf(const Path &path, const std::vector<double> &away) {
		std::vector<std::pair<size_t, size_t>> parts;
		const size_t n = path.size();
		for (size_t i = 0; i < n; i++) {
			if (away[i] <= BRANCH_REACH) {
				continue;
			}
			size_t last = i;
			double length = 0;
			for (size_t k = i + 1; k < n && (away[k] > BRANCH_REACH || path[k].at - path[last].at < BRANCH_BREAK);
			     k++) {
				if (away[k] > BRANCH_REACH) {
					length += last + 1 == k ? path[k].at - path[last].at : 0;
					last = k;
				}
			}
			if (length >= SHORTEST_BRANCH) {
				const size_t first = StartOf(path, away, i, true);
				const size_t end = StartOf(path, away, last, false);
				if (!parts.empty() && first <= parts.back().second) {
					parts.back().second = end;
				} else {
					parts.push_back(std::make_pair(first, end));
				}
			}
			i = last;
		}
		return parts;
	}

	//! Where the line of a branch starts, or ends, if its first or last sample that is away from the others is `i`.
	static size_t StartOf(const Path &path, const std::vector<double> &away, size_t i, bool before) {
		const auto next = [&](size_t k) {
			return before ? (k ? k - 1 : NONE) : (k + 1 < path.size() ? k + 1 : NONE);
		};
		size_t joint = i;
		for (size_t k = i; k != NONE && std::abs(path[k].at - path[i].at) <= BRANCH_SEARCH; k = next(k)) {
			joint = away[k] < away[joint] ? k : joint;
			if (away[k] <= SAME_STREET) {
				break;
			}
		}
		// It goes on along the other line, but not where the shape turns off that line again.
		size_t start = joint;
		for (size_t k = joint;
		     k != NONE && std::abs(path[k].at - path[joint].at) <= BRANCH_START && away[k] <= away[joint] + SAME_STREET;
		     k = next(k)) {
			start = k;
		}
		return start;
	}

	//! The points of a route that can be on the map, in one piece also where it crosses the 180th meridian: `around` is
	//! the longitude of the first point of all. Without wrong ones, such as 0, 0.
	static Shape Usable(const Shape &points, double &around) {
		Shape line;
		for (auto point : points) {
			if (!(std::abs(point.lat) < 85 && std::abs(point.lon) <= 360)) {
				continue;
			}
			around = around < INF ? around : point.lon;
			const double near = line.empty() ? around : line.back().lon;
			point.lon += 360 * std::round((near - point.lon) / 360);
			line.push_back(point);
		}
		return WithoutWrong(line);
	}

	//! Drops points that cannot be meant, if they are farther from the rest of a line than any street is long: those at
	//! 0, 0, and a single one that is too far away for a way there and back. Anything else can be an island or a stop
	//! of a night train, and is drawn as it is in the feed.
	static Shape WithoutWrong(const Shape &line) {
		constexpr double AT_ZERO = 1000;
		constexpr double TOO_FAR = 500000;
		struct Piece {
			size_t first;
			size_t end;
			double length;
			bool at_zero;
		};
		std::vector<Piece> pieces;
		for (size_t i = 0; i < line.size(); i++) {
			const double leg = i ? MetersBetween(line[i - 1], line[i]) : INF;
			const bool at_zero = MetersBetween(line[i], LanePoint()) < AT_ZERO;
			if (leg > LONGEST_LEG) {
				pieces.push_back({i, i + 1, 0, at_zero});
				continue;
			}
			pieces.back().end = i + 1;
			pieces.back().length += leg;
			pieces.back().at_zero = pieces.back().at_zero && at_zero;
		}
		if (pieces.size() < 2) {
			return line;
		}
		pieces.erase(std::remove_if(pieces.begin(), pieces.end(), [](const Piece &piece) { return piece.at_zero; }),
		             pieces.end());
		bool has_streets = false;
		for (const auto &piece : pieces) {
			has_streets = has_streets || piece.length > AT_ZERO;
		}
		Shape out;
		for (size_t k = 0; k < pieces.size(); k++) {
			const Piece &piece = pieces[k];
			if (has_streets && piece.length <= 0 && !out.empty() && k + 1 < pieces.size()) {
				const LanePoint &after = line[pieces[k + 1].first];
				if (MetersBetween(out.back(), after) <= LONGEST_LEG &&
				    std::min(MetersBetween(out.back(), line[piece.first]), MetersBetween(line[piece.first], after)) >
				        TOO_FAR) {
					continue;
				}
			}
			out.insert(out.end(), line.begin() + static_cast<std::ptrdiff_t>(piece.first),
			           line.begin() + static_cast<std::ptrdiff_t>(piece.end));
		}
		return out;
	}

	static double MetersBetween(const LanePoint &a, const LanePoint &b) {
		const double lon = std::remainder(b.lon - a.lon, 360) * std::cos((a.lat + b.lat) / 2 * DEGREE);
		return EARTH_RADIUS * DEGREE * Length(Vec(lon, b.lat - a.lat));
	}

	//! The length of the parts of a line that get samples.
	static double SampledLength(const Path &path) {
		double length = 0;
		for (size_t i = 1; i < path.size(); i++) {
			const double leg = path[i].at - path[i - 1].at;
			length += leg > LONGEST_LEG ? 0 : leg;
		}
		return length;
	}

	Street &StreetOf(int32_t s) {
		return streets[static_cast<size_t>(s)];
	}
	const Street &StreetOf(int32_t s) const {
		return streets[static_cast<size_t>(s)];
	}
	const Edge &EdgeOf(int32_t e) const {
		return edges[static_cast<size_t>(e)];
	}
	const Route &RouteOf(int32_t r) const {
		return routes[static_cast<size_t>(r)];
	}

	// ---- Which street each part of a route is on ----

	struct Choice {
		Place place;
		size_t segment;
		double cost;
		int32_t before;
	};

	//! What it costs a sample to be on a segment. False if it is not near it.
	bool Match(Vec p, Vec heading, const Path &line, size_t segment, int32_t street, Choice &out) const {
		const Vec a = line[segment].p;
		const Vec leg = line[segment + 1].p - a;
		const double length = Length(leg);
		if (length <= 0) {
			return false;
		}
		const Vec along = leg * (1 / length);
		const double at = Clamp(Dot(p - a, along), 0, length);
		const double same = Dot(heading, along);
		const double near = Distance(p, a + along * at) / (options.reach_meters * (same >= 0 ? 1 : OPPOSITE_REACH));
		if (near > 1) {
			return false;
		}
		const double angle = std::acos(std::min(1.0, std::abs(same))) / DEGREE;
		out.place.street = street;
		out.place.way = same >= 0 ? 1 : -1;
		out.place.at = line[segment].at + at;
		out.place.side = Cross(along, p - a);
		out.segment = segment;
		// Above the cost of an own line from 0.88 of the reach on: a route may go that far for a while, but not follow
		// a street from there. Without this, routes on the edge of the reach would be on two streets by chance.
		out.cost = 1.3 * near * near + std::max(0.0, (angle - 10) / 50);
		return true;
	}

	//! Of all segments found, one choice for each time a street comes by: the first `most` times.
	static void KeepBest(std::vector<Choice> &found, std::vector<Choice> &out, size_t most) {
		const size_t full = out.size() + most;
		std::sort(found.begin(), found.end(), [](const Choice &a, const Choice &b) {
			return a.place.street != b.place.street ? a.place.street < b.place.street : a.segment < b.segment;
		});
		for (size_t i = 0; i < found.size() && out.size() < full;) {
			size_t best = i;
			size_t j = i + 1;
			for (; j < found.size() && found[j].place.street == found[i].place.street &&
			       found[j].segment <= found[j - 1].segment + 3;
			     j++) {
				best = found[j].cost < found[best].cost ? j : best;
			}
			out.push_back(found[best]);
			i = j;
		}
		found.clear();
	}

	//! Whether a segment is too long for a street.
	static bool IsFerry(const Path &path, size_t segment) {
		return path[segment + 1].at - path[segment].at > LONGEST_LEG;
	}

	//! Which samples are on a very short part of a route with a leg that is too long for a street before or after it.
	static std::vector<char> FindFerryStops(const Path &path) {
		constexpr double SHORTEST = 100;
		std::vector<char> stops;
		while (stops.size() < path.size()) {
			const size_t first = stops.size();
			size_t last = first;
			while (last + 1 < path.size() && !IsFerry(path, last)) {
				last++;
			}
			const bool has_ferry = first > 0 || last + 1 < path.size();
			stops.resize(last + 1, has_ferry && path[last].at - path[first].at < SHORTEST);
		}
		return stops;
	}

	//! Finds the cheapest way to cover a route with streets that are known already and a line of its own.
	void FollowStreets(int32_t r) {
		constexpr double CHANGE_COST = 1.5;
		// A route may go round the same way hundreds of times. All of them can follow one of the first ones.
		constexpr size_t MOST_STREETS = 16;
		constexpr size_t MOST_ROUNDS = 8;
		constexpr int32_t MOST_NEAR = 128;
		Route &route = routes[static_cast<size_t>(r)];
		const Path &path = route.path;
		const size_t n = path.size();
		SegmentIndex own(options.reach_meters * OPPOSITE_REACH, MOST_NEAR);
		own.Add(EARLIER_SELF, path);
		std::vector<Choice> choices;
		std::vector<size_t> starts(n + 1, 0);
		std::vector<Choice> found;
		std::vector<double> total;
		// The stop of a ferry on somebody else's street is no way along that street.
		const auto stops = FindFerryStops(path);
		// Where a branch is beside another line of its route, it is on the same street.
		std::set<int32_t> own_streets;
		if (route.main != r) {
			for (const auto line : lines_of[static_cast<size_t>(route.main)]) {
				for (const auto &leg : RouteOf(line).legs) {
					own_streets.insert(leg.street);
				}
			}
		}
		lines_of[static_cast<size_t>(route.main)].push_back(r);
		for (size_t i = 0; i < n; i++) {
			starts[i] = choices.size();
			const Vec heading = DirectionOf(path, i);
			const bool by_ferry = (i && IsFerry(path, i - 1)) || (i + 1 < n && IsFerry(path, i));
			Choice choice = Choice();
			choice.place.street = OWN_LINE;
			choice.cost = 1;
			choices.push_back(choice);
			index.Near(path[i].p, [&](int32_t street, size_t segment) {
				const Path &line = StreetOf(street).line;
				if ((IsFerry(line, segment) ? by_ferry : !stops[i]) &&
				    Match(path[i].p, heading, line, segment, street, choice)) {
					choice.cost *= route.repeats[i] && own_streets.count(street) ? 0.5 : 1;
					found.push_back(choice);
				}
			});
			KeepBest(found, choices, MOST_STREETS);
			own.Near(path[i].p, [&](int32_t street, size_t segment) {
				const double since = path[i].at - path[segment + 1].at;
				if (since > WAY_BACK && (IsFerry(path, segment) ? by_ferry : !stops[i]) &&
				    Match(path[i].p, heading, path, segment, street, choice) &&
				    (since > OWN_LOOP || (choice.place.way < 0 && std::abs(choice.place.side) <= WAY_BACK_SIDE))) {
					choice.cost += 0.15;
					found.push_back(choice);
				}
			});
			KeepBest(found, choices, MOST_ROUNDS);
			total.resize(choices.size());
			for (size_t c = starts[i]; c < choices.size(); c++) {
				choices[c].before = -1;
				total[c] = choices[c].cost;
				if (!i) {
					continue;
				}
				double best = INF;
				for (size_t b = starts[i - 1]; b < starts[i]; b++) {
					const Place &from = choices[b].place;
					const Place &to = choices[c].place;
					bool change = from.street != to.street;
					if (!change && to.street != OWN_LINE) {
						const double moved = (to.at - from.at) * to.way;
						const double step = path[i].at - path[i - 1].at;
						change = from.way != to.way || moved < -10 || moved > 1.5 * step + 2 * std::abs(to.side) + 10;
					}
					const double cost = total[b] + (change ? CHANGE_COST : 0);
					if (cost < best) {
						best = cost;
						choices[c].before = static_cast<int32_t>(b);
					}
				}
				total[c] += best;
			}
		}
		starts[n] = choices.size();
		size_t last = starts[n - 1];
		for (size_t c = last; c < starts[n]; c++) {
			last = total[c] < total[last] ? c : last;
		}
		std::vector<Choice> chosen(n);
		for (size_t i = n; i-- > 0;) {
			chosen[i] = choices[last];
			last = i ? static_cast<size_t>(choices[last].before) : 0;
		}
		LeaveEarly(chosen);
		Settle(r, chosen);
	}

	//! A route that leaves a street for its own line does so where it starts to turn away, not at the end of the reach.
	static void LeaveEarly(std::vector<Choice> &chosen) {
		const size_t n = chosen.size();
		for (size_t i = 0; i < n;) {
			size_t j = i + 1;
			while (j < n && chosen[j].place.street == chosen[i].place.street) {
				j++;
			}
			if (chosen[i].place.street != OWN_LINE && j - i >= 10) {
				size_t first = i;
				size_t last = j - 1;
				if (j < n && chosen[j].place.street == OWN_LINE) {
					const double steady = std::abs(chosen[last - 7].place.side);
					while (last > first + 5 && std::abs(chosen[last].place.side) > steady + 5) {
						chosen[last--].place.street = OWN_LINE;
					}
				}
				if (i && chosen[i - 1].place.street == OWN_LINE) {
					const double steady = std::abs(chosen[first + 7].place.side);
					while (first + 5 < last && std::abs(chosen[first].place.side) > steady + 5) {
						chosen[first++].place.street = OWN_LINE;
					}
				}
			}
			i = j;
		}
	}

	void Settle(int32_t r, const std::vector<Choice> &chosen) {
		Route &route = routes[static_cast<size_t>(r)];
		const Path &path = route.path;
		const size_t n = path.size();
		const size_t known = streets.size();
		route.places.resize(n);
		for (size_t i = 0; i < n; i++) {
			const Place &place = chosen[i].place;
			if (place.street >= 0) {
				route.places[i] = place;
			} else if (place.street == EARLIER_SELF) {
				const size_t before = SegmentAt(path, place.at);
				const size_t near = place.at - path[before].at < path[before + 1].at - place.at ? before : before + 1;
				Place earlier = route.places[near];
				earlier.way = static_cast<int8_t>(earlier.way * place.way);
				Attach(path[i].p, earlier);
				route.places[i] = earlier;
			} else {
				size_t j = i;
				while (j + 1 < n && chosen[j + 1].place.street == OWN_LINE) {
					j++;
				}
				// With the samples next to it, so that it reaches the streets it comes from and goes to.
				Street street = Street();
				street.leader = r;
				street.leader_leg = NONE;
				street.line.assign(path.begin() + static_cast<std::ptrdiff_t>(i ? i - 1 : 0),
				                   path.begin() + static_cast<std::ptrdiff_t>(std::min(n, j + 2)));
				const double start = street.line[0].at;
				for (auto &point : street.line) {
					point.at -= start;
				}
				for (size_t k = i; k <= j; k++) {
					route.places[k].street = static_cast<int32_t>(streets.size());
					route.places[k].way = 1;
					route.places[k].at = path[k].at - start;
					route.places[k].side = 0;
				}
				i = j;
				streets.push_back(std::move(street));
			}
		}
		for (size_t s = known; s < streets.size(); s++) {
			index.Add(static_cast<int32_t>(s), streets[s].line);
		}
		for (size_t i = 0; i < n; i++) {
			const Place &place = route.places[i];
			if (i) {
				Leg &leg = route.legs.back();
				const double moved = (place.at - route.places[i - 1].at) * place.way;
				const double step = path[i].at - path[i - 1].at;
				if (leg.street == place.street && leg.way == place.way && moved > -20 &&
				    (moved < 90 || (step > LONGEST_LEG && std::abs(moved - step) < 90))) {
					leg.last = i;
					continue;
				}
			}
			route.legs.push_back({place.street, place.way, i, i, 0, 0});
			const auto s = static_cast<size_t>(place.street);
			if (s >= known && streets[s].leader_leg == NONE) {
				streets[s].leader_leg = route.legs.size() - 1;
			}
		}
	}

	//! Moves a place to the point of its street nearest to p, close to where it is now.
	void Attach(Vec p, Place &place) const {
		const Path &line = StreetOf(place.street).line;
		const size_t middle = SegmentAt(line, place.at);
		double nearest = INF;
		for (size_t i = middle > 4 ? middle - 4 : 0; i + 1 < line.size() && i <= middle + 4; i++) {
			const Vec leg = line[i + 1].p - line[i].p;
			const double length = Length(leg);
			if (length <= 0) {
				continue;
			}
			const Vec along = leg * (1 / length);
			const double at = Clamp(Dot(p - line[i].p, along), 0, length);
			const double distance = Distance(p, line[i].p + along * at);
			if (distance < nearest) {
				nearest = distance;
				place.at = line[i].at + at;
				place.side = Cross(along, p - line[i].p);
			}
		}
	}

	// ---- The line of each street ----

	//! Puts the line of each street in the middle of the routes on it.
	void DrawCentres() {
		struct Mean {
			double sum = 0;
			double count = 0;
		};
		std::vector<std::vector<Mean>> sides[2];
		for (auto &side : sides) {
			side.resize(streets.size());
			for (size_t s = 0; s < streets.size(); s++) {
				side[s].resize(streets[s].line.size());
			}
		}
		for (size_t r = 0; r < routes.size(); r++) {
			const Route &route = routes[r];
			for (size_t l = 0; l < route.legs.size(); l++) {
				const Leg &leg = route.legs[l];
				const Street &street = StreetOf(leg.street);
				const Path &line = street.line;
				// One that only crosses a street does not move its line.
				if (std::abs(route.places[leg.last].at - route.places[leg.first].at) < SHORTEST_SHARE &&
				    !(street.leader == static_cast<int32_t>(r) && street.leader_leg == l)) {
					continue;
				}
				auto &means = sides[leg.way > 0][static_cast<size_t>(leg.street)];
				for (size_t i = leg.first; i < leg.last; i++) {
					// A route has one say, not one for each of its lines.
					if (route.repeats[i]) {
						continue;
					}
					const Place *low = &route.places[i];
					const Place *high = &route.places[i + 1];
					if (low->at > high->at) {
						std::swap(low, high);
					}
					const double length = high->at - low->at;
					for (size_t k = SegmentAt(line, low->at); k < line.size() && line[k].at <= high->at; k++) {
						if (line[k].at >= low->at) {
							const double t = length > 0 ? (line[k].at - low->at) / length : 0;
							means[k].sum += low->side + (high->side - low->side) * t;
							means[k].count++;
						}
					}
				}
			}
		}
		for (size_t s = 0; s < streets.size(); s++) {
			Street &street = streets[s];
			const size_t n = street.line.size();
			std::vector<double> shift_here(n, 0);
			bool any = false;
			for (size_t k = 0; k < n; k++) {
				const Mean &back = sides[0][s][k];
				const Mean &forth = sides[1][s][k];
				if (back.count + forth.count == 0) {
					shift_here[k] = k ? shift_here[k - 1] : 0;
					continue;
				}
				// The two directions count the same, however many routes each one has.
				shift_here[k] = back.count == 0    ? forth.sum / forth.count
				                : forth.count == 0 ? back.sum / back.count
				                                   : (forth.sum / forth.count + back.sum / back.count) / 2;
				if (!any) {
					std::fill(shift_here.begin(), shift_here.begin() + static_cast<std::ptrdiff_t>(k), shift_here[k]);
					any = true;
				}
			}
			shift_here = SmoothAlong(street.line, shift_here, 40);
			Path centre(n);
			for (size_t k = 0; k < n; k++) {
				const Vec direction = DirectionOf(street.line, k);
				const Vec in = k ? Unit(street.line[k].p - street.line[k - 1].p) : direction;
				const double miter = 1 / std::max(0.7, Dot(in, direction));
				centre[k] = PathPoint(street.line[k].p + Left(direction) * (shift_here[k] * miter), street.line[k].at);
			}
			street.centre = Sharpen(Simplify(centre, 0.8));
		}
		// Older streets are settled first: a street is only tied to those that were there before it.
		for (size_t s = 0; s < streets.size(); s++) {
			TieEnd(static_cast<int32_t>(s), true);
			TieEnd(static_cast<int32_t>(s), false);
			Street &street = streets[s];
			// Twice, as a step can be in the way of the one before it.
			street.centre = EaseSteps(EaseSteps(street.centre));
			street.centre = MergeClose(Sharpen(DropJogs(street.centre)));
			for (size_t i = 1; i + 1 < street.centre.size(); i++) {
				if (std::abs(TurnAt(street.centre, i)) >= CORNER_ANGLE) {
					street.corners.push_back(street.centre[i].at);
				}
			}
		}
	}

	//! Makes the end of a street start on the line of the street its first route came from or went to.
	void TieEnd(int32_t s, bool at_start) {
		Street &street = StreetOf(s);
		const Route &route = RouteOf(street.leader);
		const size_t l = street.leader_leg;
		if (at_start ? l == 0 : l + 1 >= route.legs.size()) {
			return;
		}
		const Leg &other = route.legs[at_start ? l - 1 : l + 1];
		if (other.street > s) {
			return;
		}
		// A copy if it is the line that changes: a loop ends on its own one.
		const Path own = other.street == s ? street.centre : Path();
		const Path &line = other.street == s ? own : StreetOf(other.street).centre;
		const double other_at = ClampTo(line, route.places[at_start ? other.last : other.first].at);
		if (other.street == s && std::abs(other_at - (at_start ? line.front().at : line.back().at)) < OWN_LOOP) {
			return;
		}
		const Vec touch = PositionAt(line, other_at);
		// Everything is seen going from the other street onto this one.
		const Vec into = HeadingInto(line, other_at, at_start ? other.way : -other.way);
		Path &centre = street.centre;
		if (!at_start) {
			std::reverse(centre.begin(), centre.end());
		}
		TieStart(centre, touch, into, at_start ? 1 : -1);
		if (!at_start) {
			std::reverse(centre.begin(), centre.end());
		}
	}

	//! `sign` is that of the steps of `at` along the line.
	void TieStart(Path &centre, Vec touch, Vec into, double sign) const {
		const double length = std::abs(centre.back().at - centre.front().at);
		if (length < 30) {
			return;
		}
		const double start = centre.front().at;
		const auto position = [&](double from_start) {
			for (size_t i = 1; i < centre.size(); i++) {
				const double left = (centre[i].at - start) * sign - from_start;
				if (left >= 0) {
					const double leg = std::abs(centre[i].at - centre[i - 1].at);
					return Mix(centre[i].p, centre[i - 1].p, leg > 0 ? Clamp(left / leg, 0, 1) : 0);
				}
			}
			return centre.back().p;
		};
		// Past the bend of the turn itself.
		const double skip = std::min(25.0, length / 3);
		const Vec from = position(skip);
		const Vec out = Unit(position(std::min(length, skip + 40)) - from);
		const double turn = std::abs(Turn(into, out));
		if (turn < CORNER_ANGLE) {
			const double aside = Cross(out, touch - centre.front().p);
			if (std::abs(aside) < 0.2 || std::abs(aside) > options.reach_meters) {
				return;
			}
			centre = Densify(centre, SAMPLE_STEP);
			double along = 0;
			Vec last = centre.front().p;
			for (auto &point : centre) {
				along += Distance(last, point.p);
				last = point.p;
				if (along >= LINE_CHANGE) {
					break;
				}
				point.p = point.p + Left(out) * (aside * (1 - SmoothStep(along / LINE_CHANGE)));
			}
			centre = Simplify(centre, 0.5);
			return;
		}
		double s_into = 0;
		double s_out = 0;
		if (turn > BACK_ANGLE || !Intersect(touch, into, from, out, s_into, s_out) ||
		    std::abs(s_into) > MEETING_REACH || s_out > 0 || s_out < -MEETING_REACH) {
			return;
		}
		Path tied;
		tied.push_back(PathPoint(touch + into * s_into, start));
		tied.push_back(PathPoint(from, start + sign * skip));
		for (const auto &point : centre) {
			if ((point.at - start) * sign > skip + 0.01) {
				tied.push_back(point);
			}
		}
		centre = Simplify(tied, 0.3);
	}

	// ---- The edges between junctions ----

	void CutStreets() {
		struct Span {
			int32_t route;
			size_t leg;
			double low;
			double high;
			//! Whether the line starts or ends there on top of another one of its route. That is no junction.
			bool low_open;
			bool high_open;
		};
		std::vector<std::vector<Span>> spans(streets.size());
		for (size_t r = 0; r < routes.size(); r++) {
			for (size_t l = 0; l < routes[r].legs.size(); l++) {
				const Leg &leg = routes[r].legs[l];
				double low = INF;
				double high = -INF;
				for (size_t i = leg.first; i <= leg.last; i++) {
					low = std::min(low, routes[r].places[i].at);
					high = std::max(high, routes[r].places[i].at);
				}
				auto &here = spans[static_cast<size_t>(leg.street)];
				const auto open = [&](bool at_end) {
					if (at_end ? l + 1 < routes[r].legs.size() : l > 0) {
						return false;
					}
					const double at = routes[r].places[at_end ? leg.last : leg.first].at;
					for (const auto &span : here) {
						if (span.route != static_cast<int32_t>(r) && span.low <= at && at <= span.high &&
						    routes[static_cast<size_t>(span.route)].main == routes[r].main) {
							return true;
						}
					}
					return false;
				};
				const bool start_open = routes[r].main != static_cast<int32_t>(r) && open(false);
				const bool end_open = routes[r].main != static_cast<int32_t>(r) && open(true);
				here.push_back({static_cast<int32_t>(r), l, low, high, leg.way > 0 ? start_open : end_open,
				                leg.way > 0 ? end_open : start_open});
			}
		}
		for (size_t s = 0; s < streets.size(); s++) {
			Street &street = streets[s];
			std::vector<double> marks;
			for (const auto &span : spans[s]) {
				if (!span.low_open) {
					marks.push_back(span.low);
				}
				if (!span.high_open) {
					marks.push_back(span.high);
				}
			}
			std::sort(marks.begin(), marks.end());
			std::vector<double> &cuts = street.cuts;
			for (size_t i = 0; i < marks.size();) {
				double sum = 0;
				size_t j = i;
				for (; j < marks.size() && marks[j] - marks[i] <= JUNCTION_LENGTH &&
				       (j == i || marks[j] - marks[j - 1] <= JUNCTION_REACH);
				     j++) {
					sum += marks[j];
				}
				cuts.push_back(sum / static_cast<double>(j - i));
				i = j;
			}
			if (cuts.size() == 1) {
				const double low = marks.front();
				cuts[0] = low;
				cuts.push_back(std::max(marks.back(), low + 1));
			}
			const auto nearest = [&](double at) {
				const auto next = static_cast<size_t>(std::lower_bound(cuts.begin(), cuts.end(), at) - cuts.begin());
				return next && (next == cuts.size() || at - cuts[next - 1] <= cuts[next] - at) ? next - 1 : next;
			};
			for (bool added = true; added;) {
				added = false;
				for (const auto &span : spans[s]) {
					if (span.low_open || span.high_open) {
						continue;
					}
					const double cut = cuts[nearest(span.low)];
					const double end = std::abs(cut - span.low) > std::abs(cut - span.high) ? span.low : span.high;
					if (cut == cuts[nearest(span.high)] && span.high - span.low >= SHORTEST_EDGE &&
					    std::abs(cut - end) >= SHORTEST_EDGE &&
					    IsMissed(routes[static_cast<size_t>(span.route)], span.leg)) {
						cuts.insert(std::upper_bound(cuts.begin(), cuts.end(), end), end);
						added = true;
					}
				}
			}
			street.first_edge = edges.size();
			for (size_t c = 0; c + 1 < cuts.size(); c++) {
				Edge edge;
				edge.street = static_cast<int32_t>(s);
				edge.cut = c;
				edges.push_back(edge);
			}
			for (const auto &span : spans[s]) {
				Leg &leg = routes[static_cast<size_t>(span.route)].legs[span.leg];
				leg.from = nearest(span.low);
				leg.to = nearest(span.high);
				if (span.low_open && leg.from && cuts[leg.from] > span.low) {
					leg.from--;
				}
				if (span.high_open && leg.to + 1 < cuts.size() && cuts[leg.to] < span.high) {
					leg.to++;
				}
				if (cuts.size() == 2 && leg.from == leg.to) {
					leg.from = 0;
					leg.to = 1;
				}
				for (size_t c = leg.from; c < leg.to; c++) {
					edges[street.first_edge + c].routes.push_back(span.route);
				}
			}
		}
		for (auto &edge : edges) {
			std::sort(edge.routes.begin(), edge.routes.end());
			edge.routes.erase(std::unique(edge.routes.begin(), edge.routes.end()), edge.routes.end());
			JoinLines(edge);
			edge.lane.assign(edge.routes.size(), 0);
		}
		for (auto &route : routes) {
			for (size_t l = 0; l < route.legs.size(); l++) {
				const Leg &leg = route.legs[l];
				const Street &street = StreetOf(leg.street);
				for (size_t k = 0; k < leg.to - leg.from; k++) {
					const size_t cut = leg.way > 0 ? leg.from + k : leg.to - 1 - k;
					const double enters = street.cuts[leg.way > 0 ? cut : cut + 1];
					const double leaves = street.cuts[leg.way > 0 ? cut + 1 : cut];
					route.hops.push_back({static_cast<int32_t>(street.first_edge + cut), leg.way, l,
					                      AlongRoute(route, leg, enters), AlongRoute(route, leg, leaves)});
				}
			}
		}
	}

	//! Leaves one line of each route in the routes of an edge: the first one.
	void JoinLines(Edge &edge) const {
		if (edge.routes.empty() || RouteOf(edge.routes.back()).main == edge.routes.back()) {
			return;
		}
		std::map<int32_t, size_t> places;
		std::vector<int32_t> leading;
		for (const auto r : edge.routes) {
			const auto place = places.insert(std::make_pair(RouteOf(r).main, leading.size()));
			if (place.second) {
				leading.push_back(r);
			} else {
				edge.repeats.push_back(std::make_pair(r, place.first->second));
			}
		}
		edge.routes = leading;
	}

	//! Whether a route would be drawn elsewhere without one of its legs.
	static bool IsMissed(const Route &route, size_t l) {
		const Leg &leg = route.legs[l];
		const bool starts = leg.first == 0;
		const bool ends = leg.last + 1 == route.path.size();
		if (starts && ends) {
			return true;
		}
		const Vec before = route.path[starts ? leg.last + 1 : leg.first - 1].p;
		const Vec after = route.path[ends ? leg.first - 1 : leg.last + 1].p;
		for (size_t i = leg.first; i <= leg.last; i++) {
			if (DistanceToSegment(route.path[i].p, before, after) > (starts || ends ? LAST_STRETCH : DETOUR)) {
				return true;
			}
		}
		return false;
	}

	//! Meters along a route where it passes a place of its street.
	static double AlongRoute(const Route &route, const Leg &leg, double at) {
		for (size_t i = leg.first; i < leg.last; i++) {
			const double a = (route.places[i].at - at) * leg.way;
			const double b = (route.places[i + 1].at - at) * leg.way;
			if (a <= 0 && b >= 0) {
				return route.path[i].at + (route.path[i + 1].at - route.path[i].at) * (b > a ? -a / (b - a) : 0);
			}
		}
		const bool before = (route.places[leg.first].at - at) * leg.way > 0;
		return route.path[before ? leg.first : leg.last].at;
	}

	// ---- How routes go from one edge to the next ----

	//! An edge in one direction.
	static int64_t KeyOf(const Hop &hop, bool back = false) {
		return static_cast<int64_t>(hop.edge) * 2 + ((hop.way > 0) != back ? 1 : 0);
	}

	//! The cut at the end of a hop, or at its start.
	size_t CutOf(const Hop &hop, bool at_end) const {
		return EdgeOf(hop.edge).cut + ((hop.way > 0) == at_end ? 1 : 0);
	}

	Move MoveOf(const Hop &from, const Hop &to) const {
		if (from.leg == to.leg) {
			return MoveAlong(from);
		}
		const auto found = moves.find(std::make_pair(KeyOf(from), KeyOf(to)));
		if (found != moves.end()) {
			return found->second;
		}
		Move move = moves.at(std::make_pair(KeyOf(to, true), KeyOf(from, true)));
		std::swap(move.leave, move.enter);
		return move;
	}

	//! From one edge of a street to the next one. In a corner of the street if there is one close by.
	Move MoveAlong(const Hop &hop) const {
		const Street &street = StreetOf(EdgeOf(hop.edge).street);
		const double cut = street.cuts[CutOf(hop, true)];
		Move move = {cut, cut, true, false, Vec()};
		double nearest = CORNER_CLEARANCE;
		const auto end = street.corners.end();
		for (auto corner = std::lower_bound(street.corners.begin(), end, cut - nearest);
		     corner != end && *corner <= cut + nearest; ++corner) {
			nearest = std::abs(*corner - cut);
			move = {*corner, *corner, true, true, PositionAt(street.centre, *corner)};
		}
		return move;
	}

	void FindMoves() {
		struct Sum {
			double at = 0;
			double count = 0;
		};
		std::vector<std::vector<Sum>> meetings(streets.size());
		for (size_t s = 0; s < streets.size(); s++) {
			meetings[s].resize(streets[s].cuts.size());
		}
		for (const auto &route : routes) {
			for (size_t h = 0; h + 1 < route.hops.size(); h++) {
				const Hop &a = route.hops[h];
				const Hop &b = route.hops[h + 1];
				if (a.leg == b.leg || moves.count(std::make_pair(KeyOf(a), KeyOf(b))) ||
				    moves.count(std::make_pair(KeyOf(b, true), KeyOf(a, true)))) {
					continue;
				}
				const Move move = Meet(route, a, b);
				moves[std::make_pair(KeyOf(a), KeyOf(b))] = move;
				if (!move.touches) {
					continue;
				}
				Sum &before = meetings[static_cast<size_t>(EdgeOf(a.edge).street)][CutOf(a, true)];
				before.at += move.leave;
				before.count++;
				Sum &after = meetings[static_cast<size_t>(EdgeOf(b.edge).street)][CutOf(b, false)];
				after.at += move.enter;
				after.count++;
			}
		}
		// A junction is where the lines of its streets meet.
		for (size_t s = 0; s < streets.size(); s++) {
			std::vector<double> &cuts = streets[s].cuts;
			const std::vector<double> old = cuts;
			for (size_t c = 0; c < cuts.size(); c++) {
				if (meetings[s][c].count > 0) {
					const double low = c ? (old[c - 1] + old[c]) / 2 : -INF;
					const double high = c + 1 < old.size() ? (old[c] + old[c + 1]) / 2 : INF;
					cuts[c] = Clamp(meetings[s][c].at / meetings[s][c].count, low, high);
				}
			}
		}
	}

	//! Adds the part of a line from one place to another.
	static void Walk(const Path &line, double from, double to, std::vector<Vec> &out) {
		from = ClampTo(line, from);
		to = ClampTo(line, to);
		out.push_back(PositionAt(line, from));
		if (to > from) {
			for (size_t i = SegmentAt(line, from) + 1; i < line.size() && line[i].at < to; i++) {
				if (line[i].at > from) {
					out.push_back(line[i].p);
				}
			}
		} else {
			for (size_t i = SegmentAt(line, from) + 1; i-- > 0 && line[i].at > to;) {
				if (line[i].at < from) {
					out.push_back(line[i].p);
				}
			}
		}
		out.push_back(PositionAt(line, to));
	}

	//! All turns of a line together, in degrees.
	static double TurnsOf(const std::vector<Vec> &line) {
		double total = 0;
		Vec last;
		Vec from = line[0];
		for (const auto &p : line) {
			const Vec leg = p - from;
			if (Length(leg) >= 1) {
				total += Length(last) > 0 ? std::abs(Turn(last, leg)) : 0;
				last = leg;
				from = p;
			}
		}
		return total / DEGREE;
	}

	//! How a route goes from one street to another. Of all places where it could, the one where its line turns least
	//! and makes the shortest way beside the streets.
	Move Meet(const Route &route, const Hop &a, const Hop &b) const {
		constexpr double AROUND = 80;
		const Path &from = StreetOf(EdgeOf(a.edge).street).centre;
		const Path &to = StreetOf(EdgeOf(b.edge).street).centre;
		const double from_at = ClampTo(from, route.places[route.legs[a.leg].last].at);
		const double to_at = ClampTo(to, route.places[route.legs[b.leg].first].at);
		Move best = {from_at, to_at, false, false, Vec()};
		double lowest = INF;
		const auto consider = [&](const Move &move, double cost) {
			cost += 0.2 * (std::abs(move.leave - from_at) + std::abs(move.enter - to_at));
			if (cost < lowest) {
				lowest = cost;
				best = move;
			}
		};
		const auto turning = [&](const Move &move) {
			return std::abs(Turn(HeadingInto(from, move.leave, a.way), HeadingOut(to, move.enter, b.way)));
		};
		const auto at_point = [&](Move move, double beside) {
			std::vector<Vec> line;
			Walk(from, move.leave - a.way * AROUND, move.leave, line);
			line.push_back(move.point);
			Walk(to, move.enter, move.enter + b.way * AROUND, line);
			move.corner = turning(move) >= CORNER_ANGLE;
			consider(move, TurnsOf(line) + beside);
		};
		if (EdgeOf(a.edge).street == EdgeOf(b.edge).street && a.way != b.way &&
		    std::abs(from_at - to_at) <= 2 * MEETING_REACH) {
			// Back the same way. Rather than along a street that itself comes back beside its own line.
			const double middle = (from_at + to_at) / 2;
			consider({middle, middle, true, true, PositionAt(from, middle)}, 160);
		}
		// Where the lines cross.
		for (size_t i = SegmentAt(from, from_at - MEETING_REACH);
		     i + 1 < from.size() && from[i].at <= from_at + MEETING_REACH; i++) {
			for (size_t j = SegmentAt(to, to_at - MEETING_REACH);
			     j + 1 < to.size() && to[j].at <= to_at + MEETING_REACH; j++) {
				const Vec leg_a = from[i + 1].p - from[i].p;
				const Vec leg_b = to[j + 1].p - to[j].p;
				double s = 0;
				double t = 0;
				// A little beyond the ends: a street that starts on the other one's line may miss it by a hair.
				const double slack_a = 0.5 / std::max(0.5, Length(leg_a));
				const double slack_b = 0.5 / std::max(0.5, Length(leg_b));
				if (!Intersect(from[i].p, leg_a, to[j].p, leg_b, s, t) || s < -slack_a || s > 1 + slack_a ||
				    t < -slack_b || t > 1 + slack_b) {
					continue;
				}
				Move move = {from[i].at + (from[i + 1].at - from[i].at) * Clamp(s, 0, 1),
				             to[j].at + (to[j + 1].at - to[j].at) * Clamp(t, 0, 1), true, false, from[i].p + leg_a * s};
				if (std::abs(move.leave - from_at) <= MEETING_REACH && std::abs(move.enter - to_at) <= MEETING_REACH) {
					at_point(move, 0);
				}
			}
		}
		// Straight on, from one line to the other one beside or behind it.
		const double most_from = LengthOf(EdgeOf(a.edge)) / 2;
		const double most_to = LengthOf(EdgeOf(b.edge)) / 2;
		for (const double before : {0.0, 10.0, 20.0, 30.0, 45.0, 60.0}) {
			for (const double after : {0.0, 10.0, 20.0, 30.0, 45.0, 60.0}) {
				if ((before > 0 && before > most_from) || (after > 0 && after > most_to)) {
					break;
				}
				Move move = {ClampTo(from, from_at - a.way * before), ClampTo(to, to_at + b.way * after), false, false,
				             Vec()};
				const Vec p = PositionAt(from, move.leave);
				const Vec in = HeadingInto(from, move.leave, a.way);
				double ahead = Dot(PositionAt(to, move.enter) - p, in);
				if (ahead < 0) {
					move.enter = ClampTo(to, move.enter - b.way * ahead);
					ahead = Dot(PositionAt(to, move.enter) - p, in);
				}
				const double aside = std::abs(Cross(in, PositionAt(to, move.enter) - p));
				const double turn = turning(move);
				if (turn >= CORNER_ANGLE || aside > options.reach_meters || ahead < -1) {
					continue;
				}
				std::vector<Vec> first;
				std::vector<Vec> second;
				Walk(from, move.leave - a.way * AROUND, move.leave, first);
				Walk(to, move.enter, move.enter + b.way * AROUND, second);
				consider(move, TurnsOf(first) + turn / DEGREE + TurnsOf(second) + std::abs(ahead) + 1.5 * aside);
			}
		}
		// Where they would cross if they went on.
		const Move ends = {from_at, to_at, false, false, Vec()};
		// Only as far as the street goes straight there.
		const auto straight_to = [](const Path &line, double at, int way, Vec heading, double meters) {
			for (int k = 8; k > 0; k--) {
				const double there = ClampTo(line, at + way * meters * k / 8);
				if (Distance(PositionAt(line, there), PositionAt(line, at) + heading * ((there - at) * way)) < 3) {
					return there;
				}
			}
			return at;
		};
		const Vec p = PositionAt(from, from_at);
		const Vec q = PositionAt(to, to_at);
		const Vec into = HeadingInto(from, from_at, a.way);
		const Vec out = HeadingOut(to, to_at, b.way);
		double s = 0;
		double t = 0;
		if (turning(ends) > BACK_ANGLE) {
			if (Distance(p, q) < options.reach_meters) {
				consider({from_at, to_at, true, true, Mix(p, q, 0.5)}, 180 + Distance(p, q));
			}
		} else if (turning(ends) >= CORNER_ANGLE && Intersect(p, into, q, out, s, t) && std::abs(s) <= MEETING_REACH &&
		           std::abs(t) <= MEETING_REACH) {
			const Move move = {straight_to(from, from_at, a.way, into, s), straight_to(to, to_at, b.way, out, t), true,
			                   true, p + into * s};
			at_point(move, (Distance(PositionAt(from, move.leave), move.point) +
			                Distance(PositionAt(to, move.enter), move.point)) /
			                   2);
		}
		return best;
	}

	// ---- The order of the lanes ----

	void FindShared() {
		// The busiest street of a large city has some 30 routes, and all streets together a third of a million pairs.
		// Beyond this number, those with the most routes have them in the order of the feed.
		constexpr size_t MOST_PAIRS = 4000000;
		std::vector<size_t> by_size;
		std::vector<std::vector<size_t>> hop_of(edges.size());
		for (size_t e = 0; e < edges.size(); e++) {
			hop_of[e].assign(edges[e].routes.size(), 0);
			by_size.push_back(e);
		}
		std::stable_sort(by_size.begin(), by_size.end(),
		                 [&](size_t a, size_t b) { return edges[a].routes.size() < edges[b].routes.size(); });
		size_t pairs = 0;
		for (const auto e : by_size) {
			const size_t n = edges[e].routes.size();
			if (n > MOST_PAIRS || pairs + n * n > MOST_PAIRS) {
				break;
			}
			pairs += n * n;
			edges[e].shared.assign(n * n, -1);
		}
		for (size_t r = 0; r < routes.size(); r++) {
			for (size_t h = routes[r].hops.size(); h-- > 0;) {
				const auto e = static_cast<size_t>(routes[r].hops[h].edge);
				if (edges[e].Leads(static_cast<int32_t>(r))) {
					hop_of[e][edges[e].IndexOf(static_cast<int32_t>(r))] = h;
				}
			}
		}
		FindFeedWays();
		std::vector<int32_t> open(routes.size(), -1);
		for (size_t r = 0; r < routes.size(); r++) {
			const Route &route = routes[r];
			std::vector<int32_t> touched;
			for (size_t h = 0; h < route.hops.size(); h++) {
				const auto e = static_cast<size_t>(route.hops[h].edge);
				Edge &edge = edges[e];
				if (!edge.Leads(static_cast<int32_t>(r))) {
					continue;
				}
				const size_t n = edge.routes.size();
				const size_t ia = edge.IndexOf(static_cast<int32_t>(r));
				for (size_t ib = ia + 1; ib < n && !edge.shared.empty(); ib++) {
					if (edge.shared[ia * n + ib] >= 0) {
						continue;
					}
					const int32_t b = edge.routes[ib];
					const size_t hb = hop_of[e][ib];
					const Route &other = RouteOf(b);
					const bool same_way = other.hops[hb].way == route.hops[h].way;
					int32_t run = open[static_cast<size_t>(b)];
					if (run >= 0) {
						const Shared &last = stretches[static_cast<size_t>(run)];
						const bool follows = last.same_way == same_way && Gap(route, last.a_last, h) < 80 &&
						                     (same_way ? hb > last.b_last && Gap(other, last.b_last, hb) < 80
						                               : hb < last.b_last && Gap(other, hb, last.b_last) < 80);
						run = follows ? run : -1;
					}
					if (run < 0) {
						run = static_cast<int32_t>(stretches.size());
						const auto here = static_cast<uint32_t>(h);
						const auto there = static_cast<uint32_t>(hb);
						stretches.push_back(
						    {static_cast<int32_t>(r), b, here, here, there, there, same_way, 0, 0, 0, 1, 1});
						touched.push_back(b);
						open[static_cast<size_t>(b)] = run;
					}
					Shared &stretch = stretches[static_cast<size_t>(run)];
					stretch.a_last = static_cast<uint32_t>(h);
					stretch.b_last = static_cast<uint32_t>(hb);
					edge.shared[ia * n + ib] = edge.shared[ib * n + ia] = run;
					// Next to a street that has them in the order of the feed, they are in the same order.
					for (const bool ahead : {false, true}) {
						const size_t next = ahead ? h + 1 : h - 1;
						const size_t next_b = ahead == same_way ? hb + 1 : hb - 1;
						if (stretch.side_decided || next >= route.hops.size() || next_b >= other.hops.size() ||
						    other.hops[next_b].edge != route.hops[next].edge) {
							continue;
						}
						const Edge &beside = EdgeOf(route.hops[next].edge);
						if (beside.shared.empty()) {
							stretch.side_decided = static_cast<int8_t>(route.hops[next].way * beside.feed_way);
						}
					}
				}
			}
			for (const auto b : touched) {
				open[static_cast<size_t>(b)] = -1;
			}
		}
		for (auto &stretch : stretches) {
			stretch.side_at_start = SideAt(stretch, false);
			stretch.side_at_end = SideAt(stretch, true);
			const auto weight = [&](bool at_end) -> int8_t {
				const bool turns = TurnsAt(stretch.a, at_end ? stretch.a_last : stretch.a_first, at_end) ||
				                   TurnsAt(stretch.b,
				                           at_end == stretch.same_way ? std::max(stretch.b_first, stretch.b_last)
				                                                      : std::min(stretch.b_first, stretch.b_last),
				                           at_end == stretch.same_way);
				return turns ? 1 : 3;
			};
			stretch.start_weight = weight(false);
			stretch.end_weight = weight(true);
		}
	}

	//! Where two routes go on together, but one of them along another of its lines, they stay in the same order.
	void TieBranches() {
		std::vector<std::vector<std::pair<int32_t, int>>> ties(stretches.size());
		for (size_t r = 0; r < routes.size(); r++) {
			const auto id = static_cast<int32_t>(r);
			const auto &hops = routes[r].hops;
			for (size_t h = 0; h < hops.size() && routes[r].main != id; h++) {
				const Edge &edge = EdgeOf(hops[h].edge);
				for (const bool ahead : {false, true}) {
					const size_t next = ahead ? h + 1 : h - 1;
					if (next >= hops.size() || !edge.Leads(id)) {
						continue;
					}
					const Edge &beside = EdgeOf(hops[next].edge);
					if (beside.Leads(id) || edge.shared.empty() || beside.shared.empty()) {
						continue;
					}
					const size_t i = edge.IndexOf(id);
					const size_t j = beside.IndexOf(id);
					for (size_t k = 0; k < edge.routes.size(); k++) {
						for (size_t m = 0; m < beside.routes.size() && k != i; m++) {
							if (m == j || RouteOf(edge.routes[k]).main != RouteOf(beside.routes[m]).main) {
								continue;
							}
							const auto a = edge.shared[i * edge.routes.size() + k];
							const auto b = beside.shared[j * beside.routes.size() + m];
							const int side = SideAlong(a, id, hops[h]) * SideAlong(b, beside.routes[j], hops[next]);
							ties[static_cast<size_t>(a)].push_back(std::make_pair(b, side));
							ties[static_cast<size_t>(b)].push_back(std::make_pair(a, side));
						}
					}
				}
			}
		}
		GroupStretches(ties);
	}

	//! 1 if a side of a stretch above zero means that the route `r` is on the left of the other one, seen along `hop`.
	//! -1 if it is on the right then.
	int SideAlong(int32_t s, int32_t r, const Hop &hop) const {
		const Shared &stretch = stretches[static_cast<size_t>(s)];
		int way = 0;
		for (const auto &other : RouteOf(stretch.a).hops) {
			if (other.edge == hop.edge) {
				way = other.way;
				break;
			}
		}
		return (stretch.a == r ? 1 : -1) * (way == hop.way ? 1 : -1);
	}

	//! Puts stretches that are tied to each other into one group. Its sides are as seen on its first stretch.
	void GroupStretches(const std::vector<std::vector<std::pair<int32_t, int>>> &ties) {
		groups.assign(stretches.size(), Group());
		for (size_t first = 0; first < stretches.size(); first++) {
			if (groups[first].side) {
				continue;
			}
			groups[first].side = 1;
			std::vector<size_t> open(1, first);
			while (!open.empty()) {
				const size_t s = open.back();
				open.pop_back();
				const Shared &stretch = stretches[s];
				Group &group = groups[first];
				groups[s].first = first;
				const int side = groups[s].side;
				group.wanted +=
				    side * (stretch.side_at_start * stretch.start_weight + stretch.side_at_end * stretch.end_weight);
				group.decided = group.decided ? group.decided : side * stretch.side_decided;
				for (const auto &tie : ties[s]) {
					auto &next = groups[static_cast<size_t>(tie.first)];
					if (!next.side) {
						next.side = side * tie.second;
						open.push_back(static_cast<size_t>(tie.first));
					}
				}
			}
		}
	}

	//! From which side the edges with too many routes have them in the order of the feed. It is the same side wherever
	//! routes go from one of them to another, or all lanes would change places there. Where that cannot be, as on a
	//! street that comes back to itself, the most routes decide.
	void FindFeedWays() {
		// For each two edges, how many more times a route goes from one to the other along both or against both than
		// along one and against the other. There may be edges with fewer routes in between.
		std::map<std::pair<size_t, size_t>, int64_t> votes;
		for (const auto &route : routes) {
			const Hop *last = nullptr;
			for (const auto &hop : route.hops) {
				if (!EdgeOf(hop.edge).shared.empty()) {
					continue;
				}
				if (last && last->edge != hop.edge) {
					const auto a = static_cast<size_t>(last->edge);
					const auto b = static_cast<size_t>(hop.edge);
					votes[std::make_pair(std::min(a, b), std::max(a, b))] += last->way * hop.way;
				}
				last = &hop;
			}
		}
		using Link = std::pair<std::pair<size_t, size_t>, int64_t>;
		std::vector<Link> links(votes.begin(), votes.end());
		std::stable_sort(links.begin(), links.end(),
		                 [](const Link &a, const Link &b) { return std::abs(a.second) > std::abs(b.second); });
		// Edges that are linked are in one group: each points to the next one, and the last to itself. Until the end,
		// the way of an edge is whether it has the same side as the one it points to (1) or the other one (-1).
		std::vector<size_t> next(edges.size());
		for (size_t e = 0; e < edges.size(); e++) {
			next[e] = e;
		}
		const auto group = [&](size_t e) {
			int way = 1;
			while (next[e] != e) {
				way *= edges[e].feed_way;
				e = next[e];
			}
			return std::make_pair(e, way);
		};
		std::vector<size_t> members(edges.size(), 1);
		for (const auto &link : links) {
			auto a = group(link.first.first);
			auto b = group(link.first.second);
			if (a.first == b.first || link.second == 0) {
				continue;
			}
			if (members[a.first] > members[b.first]) {
				std::swap(a, b);
			}
			next[a.first] = b.first;
			members[b.first] += members[a.first];
			edges[a.first].feed_way = static_cast<int8_t>(a.second * b.second * (link.second > 0 ? 1 : -1));
		}
		// The first route of a group sees them in the order of the feed.
		std::vector<int> first(edges.size(), 0);
		for (const auto &route : routes) {
			for (const auto &hop : route.hops) {
				const auto found = group(static_cast<size_t>(hop.edge));
				if (!first[found.first]) {
					first[found.first] = found.second * hop.way;
				}
			}
		}
		std::vector<int8_t> ways;
		for (size_t e = 0; e < edges.size(); e++) {
			const auto found = group(e);
			ways.push_back(static_cast<int8_t>(first[found.first] < 0 ? -found.second : found.second));
		}
		for (size_t e = 0; e < edges.size(); e++) {
			edges[e].feed_way = ways[e];
		}
	}

	//! Whether a route turns a corner after a hop, or before it.
	bool TurnsAt(int32_t r, size_t h, bool after) const {
		const auto &hops = RouteOf(r).hops;
		if (after ? h + 1 >= hops.size() : h == 0) {
			return false;
		}
		return after ? MoveOf(hops[h], hops[h + 1]).corner : MoveOf(hops[h - 1], hops[h]).corner;
	}

	//! Meters of a route between two of its hops.
	static double Gap(const Route &route, size_t before, size_t after) {
		return after > before ? route.hops[after].start - route.hops[before].end : 0;
	}

	//! Whether a place is beyond an end of a branch that is on top of another line of its route.
	static bool IsOnOther(const Route &route, double at) {
		return (at < 0 && route.leaves_first) || (at > route.path.back().at && route.leaves_last);
	}

	//! On which side of the second route the first one is where they part, seen along the first route: above zero for
	//! the left. Zero if they never part.
	int8_t SideAt(const Shared &stretch, bool at_end) const {
		const Route &a = RouteOf(stretch.a);
		const Route &b = RouteOf(stretch.b);
		const Hop &hop = a.hops[at_end ? stretch.a_last : stretch.a_first];
		const Hop &other = b.hops[at_end ? stretch.b_last : stretch.b_first];
		const bool forward_b = at_end == stretch.same_way;
		const double from_a = at_end ? hop.end : hop.start;
		const double from_b = forward_b ? other.end : other.start;
		const double sign_a = at_end ? 1 : -1;
		const double sign_b = forward_b ? 1 : -1;
		const Vec start = PositionAt(a.path, from_a);
		const Vec outward = Unit(start - PositionAt(a.path, from_a - sign_a * 25));
		const Vec offset = PositionAt(b.path, from_b) - start;
		for (const double length : {20.0, 35.0, 50.0, 70.0, 90.0, 120.0, 160.0, 200.0, 250.0}) {
			const double at_a = from_a + sign_a * length;
			const double at_b = from_b + sign_b * length;
			// From there, one of them goes along another line of its route.
			if (IsOnOther(a, at_a) || IsOnOther(b, at_b)) {
				return 0;
			}
			const Vec pa = PositionAt(a.path, at_a);
			const Vec pb = PositionAt(b.path, at_b);
			if (Distance(pa, pb) < 30) {
				if (at_a < 0 || at_a > a.path.back().at || at_b < 0 || at_b > b.path.back().at) {
					return 0;
				}
				continue;
			}
			double side = Turn(outward, pa - start) - Turn(outward, pb - start - offset * 0.5);
			if (std::abs(side) < 0.05) {
				side = Cross(outward, pa - pb);
			}
			return (side > 0) == at_end ? 1 : -1;
		}
		return 0;
	}

	//! The busiest edges choose first. What they choose holds for the whole stretch that two routes share.
	void OrderLanes() {
		std::vector<size_t> by_size;
		for (size_t e = 0; e < edges.size(); e++) {
			if (edges[e].routes.size() > 1) {
				by_size.push_back(e);
			}
		}
		std::stable_sort(by_size.begin(), by_size.end(), [&](size_t a, size_t b) {
			const size_t size_a = edges[a].routes.size();
			const size_t size_b = edges[b].routes.size();
			return size_a != size_b ? size_a > size_b : LengthOf(edges[a]) > LengthOf(edges[b]);
		});
		for (const auto e : by_size) {
			OrderEdge(e);
		}
	}

	void OrderEdge(size_t e) {
		Edge &edge = edges[e];
		const size_t n = edge.routes.size();
		if (edge.shared.empty()) {
			for (size_t i = 0; i < n; i++) {
				edge.lane[i] = static_cast<int32_t>(edge.feed_way > 0 ? i : n - 1 - i);
			}
			return;
		}
		std::vector<int> way(n, 1);
		for (size_t i = 0; i < n; i++) {
			for (const auto &hop : RouteOf(edge.routes[i]).hops) {
				if (hop.edge == static_cast<int32_t>(e)) {
					way[i] = hop.way;
					break;
				}
			}
		}
		// For each pair, how much it is wanted that the first is left of the second along the street.
		std::vector<double> wanted(n * n, 0);
		for (size_t i = 0; i < n; i++) {
			for (size_t j = i + 1; j < n; j++) {
				const Group &own = groups[static_cast<size_t>(edge.shared[i * n + j])];
				const Group &group = groups[own.first];
				const double side = way[i] * own.side * (group.wanted + 50.0 * group.decided);
				wanted[i * n + j] = side;
				wanted[j * n + i] = -side;
			}
		}
		std::vector<size_t> row(n);
		std::vector<double> score(n, 0);
		for (size_t i = 0; i < n; i++) {
			row[i] = i;
			for (size_t j = 0; j < n; j++) {
				score[i] += wanted[i * n + j];
			}
		}
		std::stable_sort(row.begin(), row.end(), [&](size_t a, size_t b) { return score[a] > score[b]; });
		// Moves one route at a time to its best place, as long as that helps.
		bool moved = true;
		for (int pass = 0; pass < 50 && moved; pass++) {
			moved = false;
			for (size_t from = 0; from < n; from++) {
				const size_t route = row[from];
				double best = 1e-9;
				size_t to = from;
				double gain = 0;
				for (size_t k = from; k-- > 0;) {
					gain += wanted[route * n + row[k]];
					if (gain > best) {
						best = gain;
						to = k;
					}
				}
				gain = 0;
				for (size_t k = from + 1; k < n; k++) {
					gain += wanted[row[k] * n + route];
					if (gain > best) {
						best = gain;
						to = k;
					}
				}
				if (to != from) {
					row.erase(row.begin() + static_cast<std::ptrdiff_t>(from));
					row.insert(row.begin() + static_cast<std::ptrdiff_t>(to), route);
					moved = true;
				}
			}
		}
		for (size_t place = 0; place < n; place++) {
			edge.lane[row[place]] = static_cast<int32_t>(place);
		}
		for (size_t i = 0; i < n; i++) {
			for (size_t j = i + 1; j < n; j++) {
				const Group &own = groups[static_cast<size_t>(edge.shared[i * n + j])];
				Group &group = groups[own.first];
				if (!group.decided) {
					group.decided = (edge.lane[i] < edge.lane[j] ? 1 : -1) * way[i] * own.side;
				}
			}
		}
	}

	// ---- Where bundles are, and how large ----

	//! A relation between the values at two ends of edges: second = sign * first + jump.
	struct Link {
		size_t first;
		size_t second;
		double sign;
		std::vector<double> jumps;
		double size_jump;
	};

	//! The end of an edge that a hop starts or stops at.
	static size_t EndOf(const Hop &hop, bool at_end) {
		return static_cast<size_t>(hop.edge) * 2 + ((hop.way > 0) == at_end ? 1 : 0);
	}

	//! Lanes keep their place when others come or go beside them, and only then move to the middle of the street,
	//! slowly and all together. The size of a bundle changes in the same way.
	void SettleBundles() {
		std::map<std::pair<size_t, size_t>, Link> found;
		for (size_t r = 0; r < routes.size(); r++) {
			const auto id = static_cast<int32_t>(r);
			for (size_t h = 0; h + 1 < routes[r].hops.size(); h++) {
				const Hop &a = routes[r].hops[h];
				const Hop &b = routes[r].hops[h + 1];
				size_t first = EndOf(a, true);
				size_t second = EndOf(b, false);
				if (first == second || MoveOf(a, b).corner) {
					continue;
				}
				const double sign = a.way * b.way;
				double jump = sign * EdgeOf(a.edge).Slot(id) - EdgeOf(b.edge).Slot(id);
				double size_jump = Log2(EdgeOf(a.edge).Size()) - Log2(EdgeOf(b.edge).Size());
				if (first > second) {
					std::swap(first, second);
					jump *= -sign;
					size_jump = -size_jump;
				}
				Link &link = found[std::make_pair(first, second)];
				link.first = first;
				link.second = second;
				link.sign = sign;
				link.size_jump = size_jump;
				link.jumps.push_back(jump);
			}
		}
		std::vector<Link> links;
		for (auto &entry : found) {
			std::sort(entry.second.jumps.begin(), entry.second.jumps.end());
			links.push_back(std::move(entry.second));
		}
		std::stable_sort(links.begin(), links.end(),
		                 [](const Link &a, const Link &b) { return a.jumps.size() > b.jumps.size(); });
		shift = Relax(links, BUNDLE_RETURN, true, [](const Link &link) { return link.jumps[link.jumps.size() / 2]; });
		size_shift = Relax(links, SIZE_CHANGE, false, [](const Link &link) { return link.size_jump; });
	}

	//! Finds a value for both ends of every edge. The values fade towards zero along the edge, as slowly as `reach`
	//! says, and keep the jumps where edges are linked.
	template <class JUMP>
	std::vector<double> Relax(const std::vector<Link> &links, double reach, bool signs, const JUMP &jump) const {
		const size_t n = edges.size() * 2;
		// Linked ends hang together: each one is sign * (value of its group) + offset.
		std::vector<size_t> group(n);
		std::vector<double> sign(n, 1);
		std::vector<double> offset(n, 0);
		std::vector<std::vector<size_t>> members(n);
		for (size_t i = 0; i < n; i++) {
			group[i] = i;
			members[i].push_back(i);
		}
		for (const auto &link : links) {
			size_t keep = group[link.first];
			size_t join = group[link.second];
			if (keep == join) {
				continue;
			}
			const double link_sign = signs ? link.sign : 1;
			// join = s * keep + o, from the relation of the two ends.
			const double s = sign[link.second] * link_sign * sign[link.first];
			double o = sign[link.second] * (link_sign * offset[link.first] + jump(link) - offset[link.second]);
			if (members[keep].size() < members[join].size()) {
				std::swap(keep, join);
				o *= -s;
			}
			for (const auto i : members[join]) {
				offset[i] += sign[i] * o;
				sign[i] *= s;
				group[i] = keep;
				members[keep].push_back(i);
			}
			members[join].clear();
		}
		// Every value c along an edge costs the integral of (reach * c')^2 + c^2. With the best c between them, that
		// leaves a function of the two ends only.
		std::vector<double> hold(edges.size());
		std::vector<double> pull(edges.size());
		for (size_t e = 0; e < edges.size(); e++) {
			const double fade = std::exp(-LengthOf(edges[e]) / reach);
			hold[e] = (1 + fade * fade) / (1 - fade * fade);
			pull[e] = 2 * fade / (1 - fade * fade);
		}
		std::vector<double> value(n, 0);
		std::vector<double> ends = offset;
		double largest = 1;
		// The largest cities need some 200 passes.
		const size_t most = std::min<size_t>(2000, 50 + 50000000 / std::max<size_t>(1, n));
		for (size_t pass = 0; pass < most && largest > 1e-4; pass++) {
			largest = 0;
			for (size_t g = 0; g < n; g++) {
				if (members[g].empty()) {
					continue;
				}
				double push = 0;
				double weight = 0;
				for (const auto i : members[g]) {
					const size_t other = i ^ 1;
					push += sign[i] * (hold[i / 2] * ends[i] - pull[i / 2] * ends[other]);
					weight += hold[i / 2] - (group[other] == g ? pull[i / 2] * sign[i] * sign[other] : 0);
				}
				const double change = -1.4 * push / weight;
				largest = std::max(largest, std::abs(change));
				value[g] += change;
				for (const auto i : members[g]) {
					ends[i] = sign[i] * value[g] + offset[i];
				}
			}
		}
		return ends;
	}

	double LengthOf(const Edge &edge) const {
		const auto &cuts = StreetOf(edge.street).cuts;
		return std::max(5.0, cuts[edge.cut + 1] - cuts[edge.cut]);
	}

	double FadeAt(const std::vector<double> &ends, double reach, const Hop &hop, double at) const {
		const Edge &edge = EdgeOf(hop.edge);
		const auto e = static_cast<size_t>(hop.edge);
		return Fade(ends[e * 2], ends[e * 2 + 1], LengthOf(edge), reach, at - StreetOf(edge.street).cuts[edge.cut]);
	}

	//! The slot of a route at a place of its street, seen along the route.
	double SlotAt(int32_t r, const Hop &hop, double at) const {
		return hop.way * (EdgeOf(hop.edge).Slot(r) + FadeAt(shift, BUNDLE_RETURN, hop, at));
	}

	//! The size of the bundle, as a power of two. One that is aside of the middle counts as if it were around it.
	double SizeAt(const Hop &hop, double at) const {
		const double size = EdgeOf(hop.edge).Size();
		const double gradual = Log2(size) + FadeAt(size_shift, SIZE_CHANGE, hop, at);
		return std::max(gradual, Log2(size + 2 * std::abs(FadeAt(shift, BUNDLE_RETURN, hop, at))));
	}

	// ---- The drawn routes ----

	//! Whether one edge has routes that the other has not.
	bool HasOthers(int32_t edge, int32_t than) const {
		const auto known = others.find(std::make_pair(edge, than));
		if (known != others.end()) {
			return known->second;
		}
		const auto a = MainLines(EdgeOf(edge));
		const auto b = MainLines(EdgeOf(than));
		return others[std::make_pair(edge, than)] = !std::includes(b.begin(), b.end(), a.begin(), a.end());
	}

	std::vector<int32_t> MainLines(const Edge &edge) const {
		std::vector<int32_t> mains;
		for (const auto r : edge.routes) {
			mains.push_back(RouteOf(r).main);
		}
		std::sort(mains.begin(), mains.end());
		return mains;
	}

	//! The part of a change that is made before the junction; the rest comes after it. Room for a route that joins has
	//! to be there when it arrives, and that of a route that leaves is closed once it is gone.
	double PartBefore(const Hop &before, const Hop &after) const {
		const bool leaving = HasOthers(before.edge, after.edge);
		const bool joining = HasOthers(after.edge, before.edge);
		return leaving == joining ? 0.5 : leaving ? 0 : 1;
	}

	//! The part of a step to the side that the first of two edges takes: a line only moves where no other route has to
	//! stay beside it.
	double PartOfFirst(const Hop &before, const Hop &after) const {
		const bool leaving = HasOthers(before.edge, after.edge);
		const bool joining = HasOthers(after.edge, before.edge);
		const double first = EdgeOf(before.edge).Size();
		const double second = EdgeOf(after.edge).Size();
		if (leaving != joining) {
			return leaving ? 0 : 1;
		}
		return !leaving || first == second ? 0.5 : first > second ? 0 : 1;
	}

	void AddHop(std::vector<Row> &rows, const Hop &hop, size_t h, double enter, double leave) const {
		const Path &centre = StreetOf(EdgeOf(hop.edge).street).centre;
		std::vector<std::pair<double, bool>> stops;
		const auto add_steps = [&](double from, double to) {
			const auto steps = std::max(1, static_cast<int>(std::ceil(std::abs(to - from) / ROW_STEP)));
			for (int k = 0; k <= steps; k++) {
				stops.push_back(std::make_pair(from + (to - from) * k / steps, false));
			}
		};
		double from = std::min(enter, leave);
		const double to = std::max(enter, leave);
		double last = from;
		for (size_t i = SegmentAt(centre, from); i < centre.size() && centre[i].at < to - 0.01; i++) {
			const double at = centre[i].at;
			if (at > from + 0.01 && at > last) {
				stops.push_back(std::make_pair(at, true));
				if (at - last > LONGEST_LEG) {
					add_steps(from, last);
					from = at;
				}
				last = at;
			}
		}
		if (to - last > LONGEST_LEG) {
			add_steps(from, last);
			from = to;
		}
		add_steps(from, to);
		std::sort(stops.begin(), stops.end(), [&](const std::pair<double, bool> &a, const std::pair<double, bool> &b) {
			return (b.first - a.first) * hop.way > 0;
		});
		for (const auto &stop : stops) {
			rows.push_back({PositionAt(centre, stop.first), h, stop.first, 0, 0, 0, NO_FOLD, 0, stop.second});
		}
	}

	//! Moves the end of a line sideways, less and less the farther from it. `step` is 1 or -1.
	static void Bend(std::vector<Row> &rows, size_t end, int step, Vec aside) {
		double along = 0;
		Vec last = rows[end].p;
		for (size_t i = end; i < rows.size(); i += static_cast<size_t>(step)) {
			along += Distance(last, rows[i].p);
			last = rows[i].p;
			if (along >= LINE_CHANGE || (rows[i].corner && i != end)) {
				break;
			}
			rows[i].p = rows[i].p + aside * (1 - SmoothStep(along / LINE_CHANGE));
		}
	}

	std::vector<LaneVertex> Draw(int32_t r) const {
		const Route &route = RouteOf(r);
		const size_t n = route.hops.size();
		std::vector<LaneVertex> out;
		if (!n) {
			return out;
		}
		std::vector<Row> rows;
		// The rows after each place where the line changes streets without a corner.
		std::vector<size_t> seams;
		Move before = Move();
		for (size_t h = 0; h < n; h++) {
			const Hop &hop = route.hops[h];
			const Leg &leg = route.legs[hop.leg];
			const Path &centre = StreetOf(leg.street).centre;
			const Move after = h + 1 < n ? MoveOf(hop, route.hops[h + 1]) : Move();
			double enter = ClampTo(centre, h ? before.enter : route.places[leg.first].at);
			double leave = ClampTo(centre, h + 1 < n ? after.leave : route.places[leg.last].at);
			if ((leave - enter) * hop.way < 0) {
				// Shorter than the junctions at its ends.
				enter = leave = (enter + leave) / 2;
			}
			const size_t first = rows.size();
			AddHop(rows, hop, h, enter, leave);
			if (h && before.corner) {
				rows[first - 1].p = rows[first].p = TurningPoint(route, route.hops[h - 1], hop, before.point);
				rows[first - 1].corner = 1;
				rows[first].corner = 2;
			} else if (h) {
				seams.push_back(first);
			}
			before = after;
		}
		for (const auto seam : seams) {
			const Row &end = rows[seam - 1];
			const Row &start = rows[seam];
			const Hop &hop = route.hops[end.hop];
			const Hop &next = route.hops[start.hop];
			const Vec into = HeadingInto(StreetOf(EdgeOf(hop.edge).street).centre, end.street_at, hop.way);
			const Vec out_of = HeadingOut(StreetOf(EdgeOf(next.edge).street).centre, start.street_at, next.way);
			// The same in both directions, so that routes that go the other way are moved by as much.
			const Vec along = Unit(into + out_of);
			const double aside = Cross(along, start.p - end.p);
			// Streets that are farther apart, or at an angle, are joined by a straight line.
			if (std::abs(aside) > 0.1 && std::abs(aside) <= 1.5 * options.reach_meters &&
			    std::abs(Turn(into, out_of)) < CORNER_ANGLE) {
				const double part = PartOfFirst(hop, next);
				Bend(rows, seam - 1, -1, Left(along) * (aside * part));
				Bend(rows, seam, 1, Left(along) * (aside * (part - 1)));
			}
		}
		AddLastMeters(route.path, rows);
		std::reverse(rows.begin(), rows.end());
		AddLastMeters(Path(route.path.rbegin(), route.path.rend()), rows);
		std::reverse(rows.begin(), rows.end());
		rows = FindCorners(Tidy(FindWaysBack(rows)));
		if (rows.size() < 2) {
			return out;
		}
		for (auto &row : rows) {
			row.slot = SlotAt(r, route.hops[row.hop], row.street_at);
			row.size = SizeAt(route.hops[row.hop], row.street_at);
		}
		rows = DropClose(Reduce(ClearCorners(ChangeLanes(route, rows))));
		FindRoom(rows);
		for (const auto &row : rows) {
			const double count = EdgeOf(route.hops[row.hop].edge).Size();
			LaneVertex vertex = VertexAt(row.p);
			vertex.slot = row.slot;
			vertex.bundle = std::exp(row.size * std::log(2.0));
			vertex.turn_radius = row.room;
			vertex.band_count = static_cast<int32_t>(count);
			vertex.band_index = static_cast<int32_t>(Clamp(std::floor(count / 2 + row.slot), 0, count - 1));
			out.push_back(vertex);
		}
		return out;
	}

	//! Where the start or the end of a branch becomes a copy of another line of its route.
	struct Joint {
		//! The last vertex of the branch that stays, and the place from which it is a copy.
		size_t before;
		LaneVertex from;
		//! How far it is from there to the end of the branch, and how many meters the branch needs to go over.
		double rest;
		double ramp;
		//! The place on the other line, and whether both go the same way.
		const std::vector<LaneVertex> *line;
		size_t segment;
		double part;
		int way;
	};

	//! Puts the start or the end of a branch, which is on top of another line of its route, into the lane of that line:
	//! from the last place on where both are in the same lane, it is a copy of the other line. The street alone does
	//! not see to that, as the other line can come from another street there, or be about to change lanes. Where they
	//! are in the same lane nowhere, the branch goes over from the place where they are closest.
	void JoinLane(std::vector<LaneVertex> &branch, bool at_end, const std::vector<LaneLine> &lines) const {
		constexpr double LEAST = 30;
		constexpr double MOST = 150;
		constexpr double BACK = -0.35;
		if (!at_end) {
			std::reverse(branch.begin(), branch.end());
		}
		// Slots are to the left of the way of a line.
		const double turned = at_end ? 1 : -1;
		Joint joint = Joint();
		joint.ramp = INF;
		for (const auto &other : lines) {
			FindJoint(branch, turned, other.vertices, joint);
		}
		const bool same_lane = joint.ramp <= SAME_LANE;
		if (same_lane && joint.rest <= 0) {
			// Without the second vertex of a corner.
			branch.resize(joint.before + 1);
		} else if (joint.line) {
			const double ramp = same_lane ? 0 : Clamp(joint.ramp, LEAST, MOST);
			const LaneVertex last = joint.from;
			auto copy = Along(joint, std::max(joint.rest, ramp), ramp);
			// It only goes on farther than the branch did up to where the other line turns back.
			const Vec heading = Unit(PlaceOf(branch[joint.before + (joint.rest > 0 ? 1 : 0)]) -
			                         PlaceOf(branch[joint.before - (joint.rest > 0 ? 0 : 1)]));
			for (size_t i = 1; i < copy.size(); i++) {
				const Vec leg = PlaceOf(copy[i].second) - PlaceOf(copy[i - 1].second);
				if (copy[i - 1].first >= std::max(joint.rest, 1.0) && Dot(heading, Unit(leg)) < BACK) {
					// A corner has two vertices: the second one is for the way on from there.
					copy.resize(i > 1 && copy[i - 1].first <= copy[i - 2].first ? i - 1 : i);
				}
			}
			const Vec p = PlaceOf(last);
			const Vec start =
			    Mix(PlaceOf((*joint.line)[joint.segment]), PlaceOf((*joint.line)[joint.segment + 1]), joint.part);
			const double length = copy.empty() ? 0 : std::min(ramp, copy.back().first);
			if (!copy.empty() && copy.back().first > 0) {
				// No vertex where both are straight on: it could be too close to a corner.
				const bool needed = !same_lane || std::abs(last.slot - branch[joint.before].slot) > 0.05 ||
				                    std::abs(turned * joint.way * copy.front().second.slot - last.slot) > 0.05;
				branch.resize(joint.before + 1);
				if (needed && Distance(PlaceOf(branch.back()), p) > 0) {
					branch.push_back(last);
				}
				for (const auto &step : copy) {
					LaneVertex vertex = step.second;
					const double t = length > 0 ? std::min(1.0, step.first / length) : 1;
					const LaneVertex place = VertexAt(PlaceOf(vertex) + (p - start) * (1 - t));
					vertex.lon = place.lon;
					vertex.lat = place.lat;
					vertex.slot = last.slot + (turned * joint.way * vertex.slot - last.slot) * t;
					vertex.bundle = last.bundle + (vertex.bundle - last.bundle) * t;
					if (t < 1) {
						vertex.turn_radius = std::min(last.turn_radius, vertex.turn_radius);
					}
					branch.push_back(vertex);
				}
			}
		}
		if (!at_end) {
			std::reverse(branch.begin(), branch.end());
		}
	}

	//! Looks for a better place to go over to another line, from the end of a branch back for as long as it is on it.
	void FindJoint(const std::vector<LaneVertex> &branch, double turned, const std::vector<LaneVertex> &other,
	               Joint &joint) const {
		constexpr double STEP = 10;
		constexpr double FARTHEST = 400;
		constexpr double PARALLEL = 0.9;
		struct Segment {
			size_t i;
			Vec a;
			Vec b;
		};
		const Vec end = PlaceOf(branch.back());
		std::vector<Segment> segments;
		for (size_t i = 0; i + 1 < other.size(); i++) {
			const Segment segment = {i, PlaceOf(other[i]), PlaceOf(other[i + 1])};
			if (Distance(segment.a, segment.b) > 0 && DistanceToSegment(end, segment.a, segment.b) < FARTHEST) {
				segments.push_back(segment);
			}
		}
		double rest = 0;
		for (size_t i = branch.size() - 1; i > 0; i--) {
			const Vec a = PlaceOf(branch[i - 1]);
			const Vec b = PlaceOf(branch[i]);
			const double length = Distance(a, b);
			const Vec heading = Unit(b - a);
			const int steps = static_cast<int>(std::ceil(std::min(length, FARTHEST) / STEP));
			for (int k = 0; k < steps; k++) {
				const double back = std::min(length, k * STEP);
				const double t = 1 - back / length;
				const Vec p = Mix(a, b, t);
				const double slot = branch[i - 1].slot + (branch[i].slot - branch[i - 1].slot) * t;
				const bool at_end = rest + back <= 0;
				double nearest = INF;
				for (const auto &segment : segments) {
					const double same = Dot(heading, Unit(segment.b - segment.a));
					const double distance = DistanceToSegment(p, segment.a, segment.b);
					if (at_end ? distance >= 2 * BRANCH_REACH : std::abs(same) < PARALLEL || distance > BRANCH_REACH) {
						continue;
					}
					nearest = std::min(nearest, distance);
					const Vec leg = segment.b - segment.a;
					const double part = Clamp(Dot(p - segment.a, leg) / Dot(leg, leg), 0, 1);
					const double lane =
					    other[segment.i].slot + (other[segment.i + 1].slot - other[segment.i].slot) * part;
					const int way = same < 0 ? -1 : 1;
					const double ramp = std::max(3 * distance, 15 * std::abs(turned * way * lane - slot));
					// The one closest to the end, of those that are in the same lane.
					if (ramp <= SAME_LANE ? joint.ramp > SAME_LANE || rest + back < joint.rest
					                      : ramp < joint.ramp - 1) {
						joint.before = k ? i - 1 : i;
						joint.from = branch[i];
						joint.from.lon = k ? VertexAt(p).lon : branch[i].lon;
						joint.from.lat = k ? VertexAt(p).lat : branch[i].lat;
						joint.from.slot = slot;
						joint.from.bundle = branch[i - 1].bundle + (branch[i].bundle - branch[i - 1].bundle) * t;
						joint.from.turn_radius = std::min(branch[i - 1].turn_radius, branch[i].turn_radius);
						joint.rest = rest + back;
						joint.ramp = ramp;
						joint.line = &other;
						joint.segment = segment.i;
						joint.part = part;
						joint.way = way;
					}
				}
				if (!(nearest < INF) || rest + back > FARTHEST || (joint.line == &other && joint.ramp <= SAME_LANE)) {
					return;
				}
			}
			rest += length;
		}
	}

	//! The next `length` meters of the other line, with how far each vertex is from the joint. One of them is at
	//! `stop`.
	std::vector<std::pair<double, LaneVertex>> Along(const Joint &joint, double length, double stop) const {
		constexpr double CLOSE = 1;
		const double longest = length + 2 * CORNER_CLEARANCE;
		std::vector<std::pair<double, LaneVertex>> out;
		const std::vector<LaneVertex> &line = *joint.line;
		LaneVertex before = line[joint.segment + (joint.way > 0 ? 0 : 1)];
		Vec from = Mix(PlaceOf(line[joint.segment]), PlaceOf(line[joint.segment + 1]), joint.part);
		double at = 0;
		const bool onwards = joint.way > 0;
		size_t i = onwards ? joint.segment + 1 : joint.segment;
		for (; i < line.size() && at < length - CLOSE; onwards ? i++ : i--) {
			const Vec to = PlaceOf(line[i]);
			const double leg = Distance(from, to);
			const double whole = Distance(PlaceOf(before), to);
			for (const double cut : {stop, length}) {
				if (at < cut && cut < at + leg) {
					const Vec place = Mix(from, to, (cut - at) / leg);
					const double t = whole > 0 ? Distance(PlaceOf(before), place) / whole : 1;
					LaneVertex vertex = line[i];
					vertex.lon = VertexAt(place).lon;
					vertex.lat = VertexAt(place).lat;
					vertex.slot = before.slot + (vertex.slot - before.slot) * t;
					vertex.bundle = before.bundle + (vertex.bundle - before.bundle) * t;
					vertex.turn_radius = std::min(before.turn_radius, vertex.turn_radius);
					if (out.empty() || out.back().first < cut) {
						out.push_back(std::make_pair(cut, vertex));
					}
				}
			}
			at += leg;
			if (at <= length && (at > 0 || i == (onwards ? line.size() - 1 : 0))) {
				// Not only just round a corner: a lane on the inner side of it would end behind that corner.
				if (!out.empty() && out.back().first >= at) {
					length = std::max(length, std::min(at + CORNER_CLEARANCE, longest));
				}
				out.push_back(std::make_pair(at, line[i]));
			}
			from = to;
			before = line[i];
		}
		return out;
	}

	//! A place on a drawn line, with the first and the last of the vertices there: a corner has two.
	struct Spot {
		Vec p;
		double at;
		size_t first;
		size_t last;
	};

	std::vector<Spot> SpotsOf(const std::vector<LaneVertex> &line) const {
		std::vector<Spot> places;
		for (size_t i = 0; i < line.size(); i++) {
			const Vec p = PlaceOf(line[i]);
			const double leg = places.empty() ? 0 : Distance(places.back().p, p);
			if (!places.empty() && leg < SAME_PLACE) {
				places.back().last = i;
			} else {
				places.push_back({p, places.empty() ? 0 : places.back().at + leg, i, i});
			}
		}
		return places;
	}

	//! How straight a line goes on at b: from 1, straight on, to -1, back. At an end of the line, 1.
	static double StraightAt(const Vec *a, Vec b, const Vec *c) {
		return a && c ? Dot(Unit(b - *a), Unit(*c - b)) : 1;
	}

	static bool IsFold(const std::vector<Spot> &line, size_t i) {
		constexpr double BACK = -0.7;
		return i > 0 && i + 1 < line.size() && StraightAt(&line[i - 1].p, line[i].p, &line[i + 1].p) < BACK;
	}

	//! A place where a line turns back, and how many lanes its two ways are beside the street on average.
	struct Fold {
		Vec p;
		Vec in;
		Vec out;
	};

	static Vec Beside(Vec from, Vec to, double slot) {
		const Vec way = Unit(to - from);
		return Vec(-way.y, way.x) * slot;
	}

	static Fold FoldAt(const std::vector<LaneVertex> &vertices, const std::vector<Spot> &line, size_t i) {
		const double in = (vertices[line[i - 1].last].slot + vertices[line[i].first].slot) / 2;
		const double out = (vertices[line[i].last].slot + vertices[line[i + 1].first].slot) / 2;
		return {line[i].p, Beside(line[i - 1].p, line[i].p, in), Beside(line[i].p, line[i + 1].p, out)};
	}

	static void FindFolds(const std::vector<LaneVertex> &vertices, const std::vector<Spot> &line,
	                      std::vector<Fold> &folds) {
		for (size_t k = 1; k + 1 < line.size(); k++) {
			if (IsFold(line, k)) {
				folds.push_back(FoldAt(vertices, line, k));
			}
		}
	}

	//! Whether two lines turn back at the same place and in the same lanes, in either way.
	static bool IsSame(const Fold &a, const Fold &b) {
		constexpr double NEAR = 5;
		constexpr double LANE = 0.75;
		return Distance(a.p, b.p) < NEAR && std::min(std::max(Distance(a.in, b.in), Distance(a.out, b.out)),
		                                             std::max(Distance(a.in, b.out), Distance(a.out, b.in))) < LANE;
	}

	//! The path of a branch, with the next meters of its shape before and after it.
	static Path WithEnds(const Route &route) {
		Path path;
		for (size_t i = route.before.size(); i-- > 0;) {
			path.push_back(PathPoint(route.before[i], 0));
		}
		path.insert(path.end(), route.path.begin(), route.path.end());
		for (const auto &p : route.after) {
			path.push_back(PathPoint(p, 0));
		}
		Measure(path);
		return path;
	}

	//! Whether a path turns back near a place.
	static bool TurnsBack(const Path &path, Vec place) {
		constexpr double NEAR = 40;
		constexpr double AROUND = 25;
		constexpr double LEAST = 5;
		constexpr double BACK = -0.17;
		return std::any_of(path.begin(), path.end(), [&](const PathPoint &point) {
			if (Distance(point.p, place) > NEAR) {
				return false;
			}
			const Vec before = PositionAt(path, point.at - AROUND);
			const Vec after = PositionAt(path, point.at + AROUND);
			return std::min(Distance(before, point.p), Distance(point.p, after)) > LEAST &&
			       StraightAt(&before, point.p, &after) < BACK;
		});
	}

	//! What is around a place where a branch turns back: its line there, its path and the shape of the bus, and the
	//! parts of its path that have no other line of the route.
	struct Around {
		const std::vector<Spot> &line;
		const std::vector<std::vector<Spot>> &beside;
		const Path &path;
		const Path &shape;
		size_t fold;
		std::vector<Vec> alone;
	};

	static double DistanceTo(Vec p, const std::vector<Spot> &line, size_t first, size_t last) {
		double least = INF;
		for (size_t i = first; i < last; i++) {
			least = std::min(least, DistanceToSegment(p, line[i].p, line[i + 1].p));
		}
		return least;
	}

	static double DistanceToOthers(Vec p, const std::vector<std::vector<Spot>> &beside) {
		double least = INF;
		for (const auto &other : beside) {
			least = std::min(least, DistanceTo(p, other, 0, other.empty() ? 0 : other.size() - 1));
		}
		return least;
	}

	static double DistanceToPath(Vec p, const Path &path) {
		double least = INF;
		for (size_t i = 0; i + 1 < path.size(); i++) {
			least = std::min(least, DistanceToSegment(p, path[i].p, path[i + 1].p));
		}
		return least;
	}

	//! How many meters before and after the place a to b of a branch are in the lane of another line of the route, so
	//! that both are drawn as one.
	double MetersInLane(const std::vector<LaneVertex> &branch, const std::vector<Spot> &line, size_t a, size_t b,
	                    const std::vector<LaneLine> &lines) const {
		constexpr double STEP = 5;
		constexpr double NEAR = 1.5;
		constexpr double LANE = 0.5;
		constexpr double PARALLEL = 0.9;
		double meters = 0;
		for (size_t i = a; i < b; i++) {
			const double length = line[i + 1].at - line[i].at;
			const Vec heading = Unit(line[i + 1].p - line[i].p);
			const double from = branch[line[i].last].slot;
			const double to = branch[line[i + 1].first].slot;
			const int steps = static_cast<int>(std::ceil(std::min(length, LONGEST_LEG) / STEP));
			for (int k = 0; k < steps; k++) {
				const double t = (k + 0.5) / steps;
				const Vec p = Mix(line[i].p, line[i + 1].p, t);
				const double slot = from + (to - from) * t;
				const bool in_lane = std::any_of(lines.begin(), lines.end(), [&](const LaneLine &other) {
					for (size_t v = 0; v + 1 < other.vertices.size(); v++) {
						const Vec c = PlaceOf(other.vertices[v]);
						const Vec leg = PlaceOf(other.vertices[v + 1]) - c;
						const double square = Dot(leg, leg);
						const double part = square > 0 ? Clamp(Dot(p - c, leg) / square, 0, 1) : 0;
						if (!(square > 0) || Distance(p, c + leg * part) > NEAR) {
							continue;
						}
						const double same = Dot(heading, Unit(leg));
						const double lane =
						    other.vertices[v].slot + (other.vertices[v + 1].slot - other.vertices[v].slot) * part;
						if (std::abs(same) >= PARALLEL && std::abs((same < 0 ? -lane : lane) - slot) < LANE) {
							return true;
						}
					}
					return false;
				});
				meters += in_lane ? length / steps : 0;
			}
		}
		return meters;
	}

	//! Whether a part of a line, from one place to another, is also where other lines of the route are or where one of
	//! two other parts of it is.
	bool IsDrawn(const std::vector<Spot> &line, size_t from, size_t to, size_t first, size_t last, size_t next,
	             size_t end, const std::vector<std::vector<Spot>> &beside) const {
		constexpr double STEP = 5;
		for (size_t i = from; i < to; i++) {
			const int steps = static_cast<int>(std::ceil((line[i + 1].at - line[i].at) / STEP));
			for (int k = 0; k <= steps; k++) {
				const Vec p = Mix(line[i].p, line[i + 1].p, steps ? static_cast<double>(k) / steps : 0);
				if (std::min(DistanceTo(p, line, first, last), DistanceTo(p, line, next, end)) > SAME_STREET &&
				    DistanceToOthers(p, beside) > SAME_STREET) {
					return false;
				}
			}
		}
		return true;
	}

	//! Ends a branch at a place, a to b, near its start or its end if what comes after is drawn by other lines of the
	//! route, or by the rest of the branch. The rest goes on into the lane of one of those lines, or ends at the start
	//! or the end of the bus's own way, if these are given. False, and nothing changes, if it can not, or only by
	//! changing over more than `most` lanes.
	bool CutEnd(std::vector<LaneVertex> &branch, const std::vector<Spot> &line, size_t a, size_t b, bool first,
	            const std::vector<LaneLine> &lines, const std::vector<std::vector<Spot>> &beside,
	            const std::vector<Vec> &ends, double most = INF) const {
		constexpr double FARTHEST = 400;
		// What goes, and what stays.
		const size_t n = line.size() - 1;
		const size_t from = first ? 0 : a;
		const size_t to = first ? b : n;
		const size_t start = first ? b : 0;
		const size_t stop = first ? n : a;
		const double length = line[to].at - line[from].at;
		if (length > FARTHEST || length > line[stop].at - line[start].at) {
			return false;
		}
		if (!IsDrawn(line, from, to, start, stop, start, stop, beside)) {
			return false;
		}
		std::vector<LaneVertex> rest(branch);
		if (first) {
			rest.erase(rest.begin(), rest.begin() + static_cast<std::ptrdiff_t>(line[b].last));
			std::reverse(rest.begin(), rest.end());
		} else {
			rest.resize(line[a].first + 1);
		}
		const Vec end = PlaceOf(rest.back());
		if (!EndOnLine(rest, first ? -1 : 1, WayOn(line, first ? b : a, first), lines, most) &&
		    (ends.empty() || Distance(end, first ? ends.front() : ends.back()) > SAME_STREET ||
		     DistanceToOthers(end, beside) <= SAME_STREET)) {
			return false;
		}
		if (first) {
			std::reverse(rest.begin(), rest.end());
		}
		branch.swap(rest);
		return true;
	}

	//! The same for the end that is closer, or else the other one.
	bool CutNearer(std::vector<LaneVertex> &branch, const std::vector<Spot> &line, size_t a, size_t b,
	               const std::vector<LaneLine> &lines, const std::vector<std::vector<Spot>> &beside,
	               const std::vector<Vec> &ends) const {
		const bool first = line[a].at <= line.back().at - line[b].at;
		return CutEnd(branch, line, a, b, first, lines, beside, ends) ||
		       CutEnd(branch, line, a, b, !first, lines, beside, ends);
	}

	//! On its way into the lane of another line, a branch can go round a loop with that line once more than the bus
	//! does. Cuts that off, so that the branch gets there after it, or else takes out the lap. Whether it did.
	bool DropLaps(std::vector<LaneVertex> &branch, const Path &shape, const std::vector<LaneLine> &lines,
	              std::vector<std::vector<Spot>> &beside) const {
		constexpr double FARTHEST = 400;
		constexpr double LONGEST = 300;
		constexpr double SHORTEST = 30;
		constexpr double STEP = 5;
		constexpr double NEAR = 5;
		constexpr double PARALLEL = 0.7;
		constexpr double LEAST = 25;
		bool changed = false;
		for (const bool first : {true, false}) {
			const std::vector<Spot> line = SpotsOf(branch);
			double meters = 0;
			// The legs of the lap that stays.
			size_t from = NONE;
			size_t to = 0;
			bool same = false;
			// The two legs on top of each other whose lanes are closest.
			double apart = INF;
			size_t once = 0;
			size_t again = 0;
			for (size_t i = 0; i + 1 < line.size(); i++) {
				if (first && line[i].at > FARTHEST) {
					break;
				}
				const double length = line[i + 1].at - line[i].at;
				const Vec heading = Unit(line[i + 1].p - line[i].p);
				const int steps = static_cast<int>(std::ceil(std::min(length, FARTHEST + LONGEST) / STEP));
				for (size_t m = i + 1; m + 1 < line.size() && line[m].at - line[i + 1].at < LONGEST; m++) {
					if (!first && line.back().at - line[m + 1].at > FARTHEST) {
						continue;
					}
					const Vec leg = line[m + 1].p - line[m].p;
					if (Dot(heading, Unit(leg)) <= PARALLEL) {
						continue;
					}
					for (int k = 0; k < steps; k++) {
						const double t = (k + 0.5) / steps;
						const Vec p = Mix(line[i].p, line[i + 1].p, t);
						const double part = Dot(p - line[m].p, leg) / Dot(leg, leg);
						const double round =
						    line[m].at + part * (line[m + 1].at - line[m].at) - line[i].at - length * t;
						if (part < 0 || part > 1 || round < SHORTEST || round > LONGEST ||
						    Distance(p, line[m].p + leg * part) > NEAR) {
							continue;
						}
						meters += length / steps;
						from = std::min(from, first ? m : i);
						to = std::max(to, first ? m + 1 : i + 1);
						same = same || PassesTwice(shape, p, heading);
						const double change = std::abs(branch[line[i].last].slot - branch[line[m + 1].first].slot);
						if (change < apart && Dot(heading, Unit(line[m + 1].p - line[i].p)) > PARALLEL) {
							apart = change;
							once = i;
							again = m + 1;
						}
					}
				}
			}
			if (meters < LEAST || same) {
				continue;
			}
			for (size_t l = beside.size(); l < lines.size(); l++) {
				beside.push_back(SpotsOf(lines[l].vertices));
			}
			bool cut = false;
			// First where the branch is in the lane of the other line already.
			for (const double most : {1.0, INF}) {
				for (size_t k = 0; k <= to - from && !cut; k++) {
					const size_t at = first ? from + k : to - k;
					cut = CutEnd(branch, line, at, at, first, lines, beside, std::vector<Vec>(), most);
				}
			}
			if (!cut && apart < INF && IsDrawn(line, once, again, 0, once, again, line.size() - 1, beside)) {
				// No other line is there: straight from the one time round to the other.
				DropBetween(branch, line, once, again);
				cut = true;
			}
			changed = changed || cut;
		}
		return changed;
	}

	//! Whether a path passes a place twice on a loop, in the same direction.
	static bool PassesTwice(const Path &path, Vec p, Vec heading) {
		constexpr double NEAR = 15;
		constexpr double SHORTEST = 30;
		constexpr double LONGEST = 400;
		constexpr double PARALLEL = 0.5;
		double last = -INF;
		for (size_t i = 0; i + 1 < path.size(); i++) {
			const Vec leg = path[i + 1].p - path[i].p;
			const double square = Dot(leg, leg);
			if (!(square > 0) || Dot(heading, Unit(leg)) < PARALLEL) {
				continue;
			}
			const double t = Clamp(Dot(p - path[i].p, leg) / square, 0, 1);
			if (Distance(p, path[i].p + leg * t) > NEAR) {
				continue;
			}
			const double at = path[i].at + (path[i + 1].at - path[i].at) * t;
			if (at - last > SHORTEST && at - last < LONGEST) {
				return true;
			}
			last = at;
		}
		return false;
	}

	//! Where a line goes from a place on, or where it came from there.
	static Vec WayOn(const std::vector<Spot> &line, size_t at, bool back) {
		constexpr double AHEAD = 20;
		size_t i = at;
		while ((back ? i > 0 : i + 1 < line.size()) && std::abs(line[i].at - line[at].at) < AHEAD) {
			i = back ? i - 1 : i + 1;
		}
		const double length = std::abs(line[i].at - line[at].at);
		if (length <= AHEAD) {
			return Unit(line[i].p - line[at].p);
		}
		const size_t before = back ? i + 1 : i - 1;
		const double t = (AHEAD - std::abs(line[before].at - line[at].at)) / std::abs(line[i].at - line[before].at);
		return Unit(Mix(line[before].p, line[i].p, t) - line[at].p);
	}

	//! A line of the route from a place on it on, for 20 m or more, or until it turns back: what a branch has to end
	//! with to be drawn on that line. Near a corner a line is drawn round, so it ends where there is none. `way` is 1
	//! to go as the line does, and -1 for the opposite way. The first vertices are at the place itself: one, or two if
	//! the line has a corner there. `heading` is the way to the place.
	std::vector<LaneVertex> FirstMeters(const std::vector<LaneVertex> &line, size_t leg, double part, int way,
	                                    Vec heading) const {
		constexpr double BACK = -0.35;
		constexpr double CLOSE = 5;
		constexpr double LEAST = 20;
		constexpr double LONGEST = 80;
		const auto place = [&](size_t i) {
			return PlaceOf(line[i]);
		};
		const auto between = [&](size_t i, double t) {
			LaneVertex vertex = line[t < 0.5 ? i : i + 1];
			const LaneVertex at = VertexAt(Mix(place(i), place(i + 1), t));
			vertex.lon = at.lon;
			vertex.lat = at.lat;
			vertex.slot = line[i].slot + (line[i + 1].slot - line[i].slot) * t;
			vertex.bundle = line[i].bundle + (line[i + 1].bundle - line[i].bundle) * t;
			vertex.turn_radius = std::min(line[i].turn_radius, line[i + 1].turn_radius);
			return vertex;
		};
		std::vector<LaneVertex> on;
		const double length = Distance(place(leg), place(leg + 1));
		// The place of the vertex the walk is at.
		size_t at = way > 0 ? leg : leg + 1;
		Vec last = Mix(place(leg), place(leg + 1), part);
		if (std::min(part, 1 - part) * length < CLOSE) {
			at = part < 0.5 ? leg : leg + 1;
			last = place(at);
			while (way > 0 ? at > 0 && Distance(place(at - 1), last) < SAME_PLACE
			               : at + 1 < line.size() && Distance(place(at + 1), last) < SAME_PLACE) {
				at = way > 0 ? at - 1 : at + 1;
			}
			on.push_back(line[at]);
		} else {
			on.push_back(between(leg, part));
		}
		double meters = 0;
		bool turns = false;
		while (way > 0 ? at + 1 < line.size() : at > 0) {
			const size_t next = way > 0 ? at + 1 : at - 1;
			const double step = Distance(last, place(next));
			if (step >= SAME_PLACE) {
				const Vec to = Unit(place(next) - last);
				if (Dot(heading, to) < BACK) {
					turns = true;
					break;
				}
				if (meters + step > LONGEST) {
					const double whole = Distance(place(at), place(next));
					const double rest = Distance(last, place(next)) - (LONGEST - meters);
					on.push_back(between(std::min(at, next), way > 0 ? 1 - rest / whole : rest / whole));
					break;
				}
				heading = to;
				meters += step;
				last = place(next);
			}
			on.push_back(line[next]);
			at = next;
		}
		if (turns) {
			// Without the second vertex of that corner.
			while (on.size() > 1 && Distance(PlaceOf(on[on.size() - 2]), last) < SAME_PLACE) {
				on.pop_back();
			}
			if (meters < 2 * LEAST) {
				// Too short to get away from there.
				on.resize(1);
			}
		}
		EndStraight(on);
		for (auto &vertex : on) {
			vertex.slot *= way;
		}
		return on;
	}

	//! Ends the first meters of a line at the first place, 20 m on or more, that is far enough from its corners.
	void EndStraight(std::vector<LaneVertex> &on) const {
		constexpr double LEAST = 20;
		constexpr double CLEAR = 15;
		constexpr double STEP = 5;
		const std::vector<Spot> line = SpotsOf(on);
		const double straight = std::cos(CORNER_ANGLE);
		double best = -1;
		double end = line.back().at;
		for (double at = LEAST; at <= line.back().at && best < CLEAR; at += STEP) {
			double clear = at;
			for (size_t i = 1; i + 1 < line.size(); i++) {
				if (line[i].last > line[i].first || StraightAt(&line[i - 1].p, line[i].p, &line[i + 1].p) < straight) {
					clear = std::min(clear, std::abs(line[i].at - at));
				}
			}
			if (clear > best) {
				best = clear;
				end = at;
			}
		}
		for (size_t i = 0; i + 1 < line.size(); i++) {
			if (line[i].at < end && end < line[i + 1].at) {
				const double t = (end - line[i].at) / (line[i + 1].at - line[i].at);
				const LaneVertex before = on[line[i].last];
				LaneVertex last = on[line[i + 1].first];
				const LaneVertex place = VertexAt(Mix(line[i].p, line[i + 1].p, t));
				last.lon = place.lon;
				last.lat = place.lat;
				last.slot = before.slot + (last.slot - before.slot) * t;
				last.bundle = before.bundle + (last.bundle - before.bundle) * t;
				last.turn_radius = std::min(before.turn_radius, last.turn_radius);
				on.resize(line[i].last + 1);
				on.push_back(last);
				return;
			}
		}
	}

	//! Lets a branch end on another line of the route that is there already, and go on along it for a few meters.
	//! `turned` is -1 if the branch is given the other way round, and `gone` is where it went from here. False if there
	//! is none.
	bool EndOnLine(std::vector<LaneVertex> &branch, double turned, Vec gone, const std::vector<LaneLine> &lines,
	               double most) const {
		constexpr double NEAR = 1.5;
		constexpr double PARALLEL = 0.7;
		constexpr double STRAIGHT = 0.9;
		constexpr double ALIKE = 0.98;
		constexpr double BACK = -0.35;
		constexpr double MILD = 8;
		constexpr double LEAST = 30;
		constexpr double MOST = 150;
		constexpr double CLEAR = 20;
		constexpr double SHORTEST = 5;
		const std::vector<Spot> line = SpotsOf(branch);
		if (line.size() < 2) {
			return false;
		}
		const size_t n = line.size() - 1;
		const Vec p = line[n].p;
		const Vec heading = Unit(p - line[n - 1].p);
		double apart = INF;
		double distance = SAME_STREET;
		// How far the other line goes straight up to here.
		double before = 0;
		std::vector<LaneVertex> on;
		for (const auto &other : lines) {
			for (size_t v = 0; v + 1 < other.vertices.size(); v++) {
				const Vec c = PlaceOf(other.vertices[v]);
				const Vec leg = PlaceOf(other.vertices[v + 1]) - c;
				const double square = Dot(leg, leg);
				if (!(square > 0)) {
					continue;
				}
				const double part = Clamp(Dot(p - c, leg) / square, 0, 1);
				const Vec q = c + leg * part;
				const double same = Dot(heading, Unit(leg));
				if (Distance(p, q) <= NEAR && std::abs(same) >= PARALLEL) {
					const double slot =
					    other.vertices[v].slot + (other.vertices[v + 1].slot - other.vertices[v].slot) * part;
					const double change = std::abs(turned * (same < 0 ? -slot : slot) - branch.back().slot);
					if (change < apart) {
						apart = change;
						on = FirstMeters(other.vertices, v, part, same < 0 ? -1 : 1, heading);
						before = std::abs(same) < ALIKE ? 0 : std::sqrt(square) * (same < 0 ? 1 - part : part);
					}
				} else if (!(apart < INF) && Distance(p, q) < distance && std::abs(same) < PARALLEL) {
					// The way the branch went, or else the other one if that is not back.
					const double with = Dot(gone, Unit(leg));
					const int way = (std::abs(with) > 0.3 ? with : same) < 0 ? -1 : 1;
					for (const int either : {way, -way}) {
						const auto there = FirstMeters(other.vertices, v, part, either, heading);
						const Vec place = PlaceOf(there.front());
						size_t next = 1;
						while (next < there.size() && Distance(PlaceOf(there[next]), place) < SAME_PLACE) {
							next++;
						}
						if (next < there.size() && Dot(heading, Unit(place - line[n - 1].p)) > STRAIGHT &&
						    Dot(heading, Unit(PlaceOf(there[next]) - place)) > BACK) {
							distance = Distance(p, q);
							on = there;
							if (Dot(heading, Unit(PlaceOf(there[next]) - place)) > PARALLEL) {
								// The other line comes round a corner here, and then goes on with the branch.
								on.erase(on.begin(), on.begin() + static_cast<std::ptrdiff_t>(next) - 1);
								apart = std::abs(turned * on.front().slot - branch.back().slot);
								before = 0;
							}
							break;
						}
					}
				}
			}
		}
		if (on.empty() || Dot(heading, Unit(PlaceOf(on.front()) - line[n - 1].p)) <= STRAIGHT) {
			return false;
		}
		for (auto &vertex : on) {
			vertex.slot *= turned;
		}
		size_t next = 1;
		if (apart < INF) {
			const double change = on.front().slot - branch.back().slot;
			const double ramp = std::abs(change) < 0.1 ? 0 : std::max(LEAST, MILD * std::abs(change));
			if (std::abs(change) > most || ramp > std::min(MOST, line[n].at)) {
				return false;
			}
			for (size_t i = n; i-- > 0 && line[n].at - line[i].at < ramp;) {
				for (size_t v = line[i].first; v <= line[i].last; v++) {
					branch[v].slot += change * (1 - (line[n].at - line[i].at) / ramp);
				}
			}
			branch.resize(line[n].first + 1);
			branch.back() = on.front();
			const double back = std::min(CLEAR, std::min(before, line[n].at - line[n - 1].at) / 2);
			if (on.size() == 1 && back > SHORTEST) {
				// The other line turns back here, and is drawn round. It is there before that too.
				const double t = 1 - back / (line[n].at - line[n - 1].at);
				const LaneVertex place = VertexAt(Mix(line[n - 1].p, line[n].p, t));
				const LaneVertex &start = branch[line[n - 1].last];
				branch.back().lon = place.lon;
				branch.back().lat = place.lat;
				branch.back().slot = start.slot + (branch.back().slot - start.slot) * t;
				branch.back().bundle = start.bundle + (branch.back().bundle - start.bundle) * t;
			}
		} else {
			// It turns into the other street. Where the other line has a corner, only its lane after that counts.
			while (next < on.size() && Distance(PlaceOf(on[next]), PlaceOf(on.front())) < SAME_PLACE) {
				next++;
			}
			next--;
			branch.resize(line[n].first + 1);
			branch.back().lon = on.front().lon;
			branch.back().lat = on.front().lat;
		}
		branch.insert(branch.end(), on.begin() + static_cast<std::ptrdiff_t>(next), on.end());
		return true;
	}

	//! Near the ends of a branch, the way over to another line can be so short that the line jumps to its new lane.
	//! Ends it before such a place if nothing is lost by that, and else changes lanes over a longer stretch. Whether it
	//! did.
	bool EaseJumps(std::vector<LaneVertex> &branch, const std::vector<LaneLine> &lines,
	               std::vector<std::vector<Spot>> &beside) const {
		bool changed = false;
		constexpr double FARTHEST = 400;
		constexpr double LEAST = 2;
		constexpr double STEEP = 4;
		constexpr double MILD = 8;
		constexpr double LONGEST = 150;
		constexpr int MOST = 10;
		std::vector<Spot> line = SpotsOf(branch);
		const double straight = std::cos(CORNER_ANGLE);
		int eased = 0;
		// Twice for each place: what is at it, and the leg after it.
		for (size_t step = 0; step + 1 < 2 * line.size() && eased < MOST; step++) {
			const size_t i = step / 2;
			const size_t next = i + step % 2;
			const double length = line[next].at - line[i].at;
			const double jump = std::abs(branch[line[next].first].slot - branch[line[i].last].slot);
			if (jump <= LEAST || jump * STEEP <= length ||
			    std::min(line[i].at, line.back().at - line[next].at) > FARTHEST) {
				continue;
			}
			// The two lanes of a corner are on two streets.
			if (i == next &&
			    (i == 0 || i + 1 == line.size() || StraightAt(&line[i - 1].p, line[i].p, &line[i + 1].p) < straight)) {
				continue;
			}
			for (size_t l = beside.size(); l < lines.size(); l++) {
				beside.push_back(SpotsOf(lines[l].vertices));
			}
			// Another line of the route changes lanes here too: they stay together.
			const size_t before = i == next ? i - 1 : i;
			const size_t after = i == next ? i + 1 : next;
			if (MetersInLane(branch, line, before, after, lines) > (line[after].at - line[before].at) / 2) {
				continue;
			}
			if (CutNearer(branch, line, i, next, lines, beside, std::vector<Vec>())) {
				line = SpotsOf(branch);
				step = static_cast<size_t>(-1);
				eased++;
				changed = true;
				continue;
			}
			double least = INF;
			size_t from = before;
			size_t to = after;
			for (size_t a = before + 1; a-- > 0 && line[i].at - line[a].at <= LONGEST;) {
				for (size_t b = after; b < line.size() && line[b].at - line[next].at <= LONGEST; b++) {
					const double meters = line[b].at - line[a].at;
					const double change = MILD * std::abs(branch[line[b].first].slot - branch[line[a].last].slot);
					if (change > meters || change + meters / 4 >= least) {
						continue;
					}
					const double cost = change + meters / 4 + MetersInLane(branch, line, a, b, lines);
					if (cost < least) {
						least = cost;
						from = a;
						to = b;
					}
				}
			}
			if (!(least < INF)) {
				continue;
			}
			eased++;
			const LaneVertex start = branch[line[from].last];
			const LaneVertex end = branch[line[to].first];
			for (size_t k = from + 1; k < to; k++) {
				const double t = (line[k].at - line[from].at) / (line[to].at - line[from].at);
				for (size_t v = line[k].first; v <= line[k].last; v++) {
					branch[v].slot = start.slot + (end.slot - start.slot) * t;
					branch[v].bundle = start.bundle + (end.bundle - start.bundle) * t;
				}
			}
			changed = true;
		}
		return changed;
	}

	//! Takes out the places near the ends of a branch where its line goes back and forth, but the bus does not: the way
	//! over to another line, or to the next street, can go too far. The line goes straight on past such a place where
	//! that leaves out no street, and else along its own path. Or it ends there, if other lines draw the rest.
	void DropFolds(std::vector<LaneVertex> &branch, const Route &route, const Shape &shape,
	               const std::vector<LaneLine> &lines) const {
		constexpr double FARTHEST = 400;
		constexpr double SHORT = 15;
		constexpr int MOST_ADDED = 10;
		const Path path = WithEnds(route);
		if (path.size() < 2) {
			return;
		}
		// The path can go on along another line, and turn back for that. The shape itself has only what the bus does.
		// Its points are read as those of the line: without the wrong ones, and on its side of the 180th meridian.
		Path own_shape;
		double first = INF;
		const Shape usable = Usable(shape, first);
		const double turns_off =
		    branch.empty() || usable.empty() ? 0 : std::round((branch.front().lon - usable.front().lon) / 360);
		for (const auto &point : usable) {
			LaneVertex vertex;
			vertex.lon = point.lon + 360 * turns_off;
			vertex.lat = point.lat;
			own_shape.push_back(PathPoint(PlaceOf(vertex), 0));
		}
		Measure(own_shape);
		std::vector<std::vector<Spot>> beside;
		std::vector<Fold> shared;
		// How often places were added: these could turn back again, and that without end.
		int added = 0;
		std::vector<Vec> ends;
		if (!own_shape.empty()) {
			ends = {own_shape.front().p, own_shape.back().p};
		}
		bool changed = DropLaps(branch, own_shape, lines, beside);
		for (size_t l = 0; l < beside.size(); l++) {
			FindFolds(lines[l].vertices, beside[l], shared);
		}
		std::vector<Spot> line = SpotsOf(branch);
		for (size_t i = 1; i + 1 < line.size(); i++) {
			const Spot fold = line[i];
			if (!IsFold(line, i) || std::min(fold.at, line.back().at - fold.at) > FARTHEST) {
				continue;
			}
			const bool turns = TurnsBack(path, fold.p);
			if (turns && TurnsBack(own_shape, fold.p)) {
				continue;
			}
			const bool shortest = std::min(fold.at - line[i - 1].at, line[i + 1].at - fold.at) < SHORT;
			for (size_t l = beside.size(); l < lines.size(); l++) {
				beside.push_back(SpotsOf(lines[l].vertices));
				FindFolds(lines[l].vertices, beside[l], shared);
			}
			const Fold own = FoldAt(branch, line, i);
			const bool copied =
			    std::any_of(shared.begin(), shared.end(), [&](const Fold &other) { return IsSame(own, other); });
			Around around = {line, beside, path, own_shape, i, std::vector<Vec>()};
			FindAlone(around);
			size_t from = 0;
			size_t to = 0;
			Path way;
			if (copied || (turns && !(shortest && WayPast(around, true, from, to)))) {
				if (added >= MOST_ADDED || !CutNearer(branch, line, i, i, lines, beside, ends)) {
					continue;
				}
				added++;
			} else if (turns || WayPast(around, true, from, to)) {
				DropBetween(branch, line, from, to);
				KeepEnds(branch, line);
			} else if (added < MOST_ADDED && (OwnWay(around, 4, from, to, way) || OwnWay(around, 12, from, to, way) ||
			                                  OwnWay(around, 25, from, to, way))) {
				added++;
				PutBetween(branch, line, from, to, way);
				KeepEnds(branch, line);
			} else if (added < MOST_ADDED &&
			           (EndAt(branch, around, true, lines) || EndAt(branch, around, false, lines))) {
				added++;
			} else if (WayPast(around, false, from, to)) {
				DropBetween(branch, line, from, to);
				KeepEnds(branch, line);
			} else if (added < MOST_ADDED && CutNearer(branch, line, i, i, lines, beside, ends)) {
				added++;
			} else {
				continue;
			}
			line = SpotsOf(branch);
			changed = true;
			// Another one can be next to it.
			i = 0;
		}
		changed = EaseJumps(branch, lines, beside) || changed;
		if (changed) {
			FitRoom(branch);
		}
	}

	//! What FindRoom does, for a branch that has other corners now.
	void FitRoom(std::vector<LaneVertex> &branch) const {
		const std::vector<Spot> line = SpotsOf(branch);
		std::vector<double> room(line.size(), NO_FOLD);
		size_t before = NONE;
		double bend_before = 0;
		for (size_t i = 1; i + 1 < line.size(); i++) {
			const double turn = Turn(line[i].p - line[i - 1].p, line[i + 1].p - line[i].p);
			if (std::abs(turn) < 0.01) {
				continue;
			}
			const double bend = std::tan(Clamp(turn, -BACK_ANGLE, BACK_ANGLE) / 2);
			const double length = before == NONE ? INF : line[i].at - line[before].at;
			const double both = std::abs(bend + bend_before);
			if (both * NO_FOLD > length) {
				for (size_t k = before; k <= i; k++) {
					room[k] = std::min(room[k], length / both);
				}
			}
			before = i;
			bend_before = bend;
		}
		for (size_t i = 1; i < line.size(); i++) {
			room[i] = std::min(room[i], room[i - 1] + (line[i].at - line[i - 1].at) / 2);
		}
		for (size_t i = line.size(); i-- > 0;) {
			if (i + 1 < line.size()) {
				room[i] = std::min(room[i], room[i + 1] + (line[i + 1].at - line[i].at) / 2);
			}
			for (size_t v = line[i].first; v <= line[i].last; v++) {
				branch[v].turn_radius = std::min(branch[v].turn_radius, room[i]);
			}
		}
	}

	static constexpr double LongestPast() {
		return 120;
	}

	//! Samples of the path that have the line of the branch next to them, and no other one.
	static void FindAlone(Around &around) {
		constexpr double STEP = 5;
		const auto &line = around.line;
		size_t first = around.fold;
		size_t last = around.fold;
		while (first > 0 && line[around.fold].at - line[first].at <= LongestPast()) {
			first--;
		}
		while (last + 1 < line.size() && line[last].at - line[around.fold].at <= LongestPast()) {
			last++;
		}
		for (size_t i = 0; i + 1 < around.path.size(); i++) {
			const Vec a = around.path[i].p;
			const Vec b = around.path[i + 1].p;
			const double length = Distance(a, b);
			if (length > LONGEST_LEG || DistanceToSegment(line[around.fold].p, a, b) > 2 * LongestPast()) {
				continue;
			}
			const int steps = static_cast<int>(std::ceil(length / STEP));
			for (int k = 0; k < steps; k++) {
				const Vec p = Mix(a, b, (k + 0.5) / steps);
				if (DistanceTo(p, line, first, last) <= BesideLine() &&
				    DistanceToOthers(p, around.beside) > BesideLine()) {
					around.alone.push_back(p);
				}
			}
		}
	}

	static constexpr double BesideLine() {
		return 15;
	}

	//! Whether a line that goes from a to b by these places, and not by what is between them, still has the path, but
	//! for 5 m at most.
	static bool KeepsPath(const Around &around, size_t a, size_t b, const Path &way) {
		constexpr size_t MOST = 1;
		const auto &line = around.line;
		size_t lost = 0;
		for (const auto &p : around.alone) {
			double least = std::min(DistanceTo(p, line, 0, a), DistanceTo(p, line, b, line.size() - 1));
			Vec from = line[a].p;
			for (const auto &point : way) {
				least = std::min(least, DistanceToSegment(p, from, point.p));
				from = point.p;
			}
			lost += std::min(least, DistanceToSegment(p, from, line[b].p)) > BesideLine();
			if (lost > MOST) {
				return false;
			}
		}
		return true;
	}

	//! The places before and after a fold between which a line can go straight. If `close`, it stays next to the path
	//! or another line of the route.
	static bool WayPast(const Around &around, bool close, size_t &from, size_t &to) {
		constexpr double ASIDE = 40;
		constexpr double CLOSE = 10;
		const double BACK = close ? -0.2 : -0.35;
		const auto &line = around.line;
		const size_t fold = around.fold;
		const auto is_near = [&](size_t a, size_t b) {
			if (!close) {
				const Vec p = Mix(line[a].p, line[b].p, 0.5);
				return DistanceTo(p, line, a, b) < ASIDE || DistanceToPath(p, around.path) < ASIDE;
			}
			for (const double t : {0.2, 0.35, 0.5, 0.65, 0.8}) {
				const Vec p = Mix(line[a].p, line[b].p, t);
				if (DistanceToPath(p, around.path) > CLOSE && DistanceToOthers(p, around.beside) > CLOSE) {
					return false;
				}
			}
			return true;
		};
		// It can turn back where the path does.
		const auto goes_on = [&](const Vec *before, Vec p, const Vec *after) {
			return StraightAt(before, p, after) >= BACK || TurnsBack(around.path, p);
		};
		double least = INF;
		for (size_t a = fold; a-- > 0;) {
			const Vec *before = a ? &line[a - 1].p : nullptr;
			for (size_t b = fold + 1; b < line.size(); b++) {
				const Vec *after = b + 1 < line.size() ? &line[b + 1].p : nullptr;
				const Vec p = line[a].p;
				const Vec q = line[b].p;
				const bool same = Distance(p, q) < SAME_PLACE;
				if (line[b].at - line[a].at < least && (before || after) && goes_on(before, p, same ? after : &q) &&
				    (same || goes_on(&p, q, after)) && is_near(a, b) && KeepsPath(around, a, b, Path())) {
					least = line[b].at - line[a].at;
					from = a;
					to = b;
				}
				if (line[b].at - line[fold].at > LongestPast()) {
					break;
				}
			}
			if (line[fold].at - line[a].at > LongestPast()) {
				break;
			}
		}
		return least < INF;
	}

	//! Ends a branch where it turns back, if it can go on from there to another line of the route along its own shape
	//! and that leaves out at most 5 m of street. False, and nothing changes, if it can not.
	bool EndAt(std::vector<LaneVertex> &branch, const Around &around, bool first,
	           const std::vector<LaneLine> &lines) const {
		constexpr double BACK = -0.35;
		constexpr double LONGEST = 250;
		const auto &line = around.line;
		const Spot &fold = line[around.fold];
		if ((first ? fold.at : line.back().at - fold.at) > LongestPast()) {
			return false;
		}
		std::vector<LaneVertex> rest(branch);
		Path path(around.path);
		if (first) {
			rest.erase(rest.begin(), rest.begin() + static_cast<std::ptrdiff_t>(fold.last));
			std::reverse(rest.begin(), rest.end());
			std::reverse(path.begin(), path.end());
		} else {
			rest.resize(fold.first + 1);
		}
		size_t nearest = path.size() - 1;
		for (size_t i = path.size(); i-- > 0 && std::abs(path[i].at - path.back().at) <= LONGEST;) {
			nearest = Distance(path[i].p, fold.p) < Distance(path[nearest].p, fold.p) ? i : nearest;
		}
		std::vector<Vec> shape;
		for (size_t i = nearest + 1; i < path.size(); i++) {
			if (Distance(path[i].p, fold.p) > SAMPLE_STEP) {
				shape.push_back(path[i].p);
			}
		}
		if (!GoToLine(rest, first ? -1 : 1, shape, lines)) {
			return false;
		}
		if (first) {
			std::reverse(rest.begin(), rest.end());
		}
		const std::vector<Spot> now = SpotsOf(rest);
		if (now.size() < 2) {
			return false;
		}
		size_t lost = 0;
		for (const auto &p : around.alone) {
			lost += DistanceTo(p, now, 0, now.size() - 1) > BesideLine();
		}
		for (size_t i = 1; i + 1 < now.size(); i++) {
			if (Distance(now[i].p, fold.p) < SAME_PLACE && StraightAt(&now[i - 1].p, now[i].p, &now[i + 1].p) < BACK) {
				return false;
			}
		}
		const size_t kept = first ? line.size() - around.fold : around.fold + 1;
		const size_t from = first ? 0 : std::min(kept, now.size()) - 1;
		const size_t to = first ? now.size() - std::min(kept, now.size()) : now.size() - 1;
		Path way;
		for (size_t i = from; i <= to; i++) {
			way.push_back(PathPoint(now[i].p, 0));
		}
		if (lost > 1 || IsLap(now, from, to, way, around.shape)) {
			return false;
		}
		branch.swap(rest);
		return true;
	}

	//! Lets a branch go on along its own shape up to another line of the route, and into the lane of that line if both
	//! go the same way there or opposite ways. `turned` is -1 if the branch is given the other way round. False if it
	//! gets to none.
	bool GoToLine(std::vector<LaneVertex> &branch, double turned, const std::vector<Vec> &shape,
	              const std::vector<LaneLine> &lines) const {
		constexpr double PARALLEL = 0.7;
		constexpr double BEYOND = 10;
		const LaneVertex last = branch.back();
		std::vector<Vec> places(1, PlaceOf(last));
		std::vector<Vec> found;
		LaneVertex end = last;
		// A little farther along the other line, so that the last leg goes just as that line does.
		LaneVertex beyond = last;
		bool parallel = false;
		for (size_t i = 0; i < shape.size() && !parallel; i++) {
			const Vec heading = Unit(shape[i] - places.back());
			double least = SAME_STREET;
			bool meets = false;
			places.push_back(shape[i]);
			for (const auto &other : lines) {
				for (size_t k = 0; k + 1 < other.vertices.size(); k++) {
					const Vec a = PlaceOf(other.vertices[k]);
					const Vec leg = PlaceOf(other.vertices[k + 1]) - a;
					const double square = Dot(leg, leg);
					const double t = square > 0 ? Clamp(Dot(shape[i] - a, leg) / square, 0, 1) : 0;
					const double distance = Distance(shape[i], a + leg * t);
					const double same = Dot(heading, Unit(leg));
					const bool along = square > 0 && std::abs(same) >= PARALLEL;
					// The first place where they meet, if they go the same way nowhere.
					if (!(square > 0) || distance > least || (!along && (parallel || !found.empty()))) {
						continue;
					}
					least = distance;
					parallel = along;
					meets = true;
					end = other.vertices[k];
					end.slot += (other.vertices[k + 1].slot - end.slot) * t;
					end.slot = along ? turned * (same < 0 ? -1 : 1) * end.slot : last.slot;
					const LaneVertex place = VertexAt(a + leg * t);
					end.lon = place.lon;
					end.lat = place.lat;
					beyond = end;
					if (along) {
						const double u = Clamp(t + (same < 0 ? -1 : 1) * BEYOND / std::sqrt(square), 0, 1);
						const LaneVertex next = VertexAt(a + leg * u);
						beyond.lon = next.lon;
						beyond.lat = next.lat;
						beyond.slot =
						    other.vertices[k].slot + (other.vertices[k + 1].slot - other.vertices[k].slot) * u;
						beyond.slot *= turned * (same < 0 ? -1 : 1);
					}
				}
			}
			if (meets) {
				found = places;
			}
		}
		if (found.empty()) {
			return false;
		}
		places = found;
		places.back() = PlaceOf(end);
		places = Simplify(places, options.simplify_meters);
		double length = 0;
		for (size_t i = 1; i < places.size(); i++) {
			length += Distance(places[i - 1], places[i]);
		}
		double at = 0;
		for (size_t i = 1; i < places.size(); i++) {
			at += Distance(places[i - 1], places[i]);
			const double t = length > 0 ? at / length : 1;
			LaneVertex vertex = i + 1 < places.size() ? last : end;
			vertex.lon = VertexAt(places[i]).lon;
			vertex.lat = VertexAt(places[i]).lat;
			vertex.slot = last.slot + (end.slot - last.slot) * t;
			vertex.bundle = last.bundle + (end.bundle - last.bundle) * t;
			vertex.turn_radius = std::min(last.turn_radius, end.turn_radius);
			branch.push_back(vertex);
		}
		if (Distance(PlaceOf(beyond), PlaceOf(end)) > SAME_PLACE) {
			branch.push_back(beyond);
		}
		return true;
	}

	//! Whether a way between two places of a line goes round where the line also goes, just before or after them, and
	//! the bus does not.
	static bool IsLap(const std::vector<Spot> &line, size_t from, size_t to, const Path &way, const Path &shape) {
		constexpr double NEAR = 5;
		constexpr double STEP = 5;
		constexpr double PARALLEL = 0.7;
		constexpr double FARTHEST = 150;
		constexpr double MOST = 25;
		double meters = 0;
		for (size_t i = 0; i + 1 < way.size(); i++) {
			const double length = Distance(way[i].p, way[i + 1].p);
			const Vec heading = Unit(way[i + 1].p - way[i].p);
			const int steps = static_cast<int>(std::ceil(length / STEP));
			for (int k = 0; k < steps; k++) {
				const Vec p = Mix(way[i].p, way[i + 1].p, (k + 0.5) / steps);
				for (size_t v = 0; v + 1 < line.size(); v++) {
					if ((v >= from && v < to) || line[v].at > line[to].at + FARTHEST ||
					    line[v + 1].at < line[from].at - FARTHEST) {
						continue;
					}
					if (Dot(heading, Unit(line[v + 1].p - line[v].p)) > PARALLEL &&
					    DistanceTo(p, line, v, v + 1) <= NEAR) {
						meters += PassesTwice(shape, p, heading) ? 0 : length / steps;
						break;
					}
				}
			}
		}
		return meters > MOST;
	}

	//! The places before and after a fold between which a line can follow its own path, and that part of the path.
	bool OwnWay(const Around &around, double reach, size_t &from, size_t &to, Path &way) const {
		constexpr double BACK = -0.35;
		constexpr double LONGEST = 250;
		const auto &line = around.line;
		const size_t fold = around.fold;
		const auto &path = around.path;
		// Where the path passes a place: once for each time that it does.
		const auto passes = [&](Vec p) {
			std::vector<double> at;
			double least = INF;
			for (size_t i = 0; i + 1 < path.size(); i++) {
				const Vec leg = path[i + 1].p - path[i].p;
				const double square = Dot(leg, leg);
				const double t = square > 0 ? Clamp(Dot(p - path[i].p, leg) / square, 0, 1) : 0;
				const double distance = Distance(p, path[i].p + leg * t);
				const double here = path[i].at + (path[i + 1].at - path[i].at) * t;
				if (distance > reach) {
					least = INF;
				} else if (!(least < INF)) {
					at.push_back(here);
					least = distance;
				} else if (distance < least) {
					at.back() = here;
					least = distance;
				}
			}
			return at;
		};
		double least = INF;
		for (size_t a = fold; a-- > 0 && line[fold].at - line[a].at <= LongestPast();) {
			const auto starts = passes(line[a].p);
			for (size_t b = fold + 1; b < line.size() && line[b].at - line[fold].at <= LongestPast(); b++) {
				if (starts.empty() || line[b].at - line[a].at >= least) {
					continue;
				}
				for (const double end : passes(line[b].p)) {
					for (const double start : starts) {
						if (end - start < 1 || end - start > LONGEST) {
							continue;
						}
						Path part = PartOf(path, start, end);
						std::vector<Vec> all;
						if (a) {
							all.push_back(line[a - 1].p);
						}
						all.push_back(line[a].p);
						for (const auto &point : part) {
							all.push_back(point.p);
						}
						all.push_back(line[b].p);
						if (b + 1 < line.size()) {
							all.push_back(line[b + 1].p);
						}
						bool straight = true;
						for (size_t k = 1; k + 1 < all.size(); k++) {
							straight = straight && StraightAt(&all[k - 1], all[k], &all[k + 1]) >= BACK;
						}
						if (straight && !IsLap(line, a, b, part, around.shape) && KeepsPath(around, a, b, part)) {
							least = line[b].at - line[a].at;
							from = a;
							to = b;
							way = part;
						}
					}
				}
			}
		}
		return least < INF;
	}

	//! The points of a path between two places on it, without those too close to these to have a direction of their
	//! own.
	Path PartOf(const Path &path, double start, double end) const {
		constexpr double CLOSE = 4;
		Path part;
		for (const auto &point : path) {
			if (point.at > start + CLOSE && point.at < end - CLOSE && (part.empty() || point.at - part.back().at > 1)) {
				part.push_back(point);
			}
		}
		return part.size() > 2 ? Simplify(part, std::max(0.5, options.simplify_meters / 4)) : part;
	}

	//! Puts a part of the path of a branch between two places of its line. The lane changes along it.
	void PutBetween(std::vector<LaneVertex> &branch, const std::vector<Spot> &line, size_t from, size_t to,
	                const Path &way) const {
		const LaneVertex start = branch[line[from].last];
		const LaneVertex end = branch[line[to].first];
		std::vector<LaneVertex> part;
		std::vector<Vec> places(1, line[from].p);
		for (const auto &point : way) {
			places.push_back(point.p);
		}
		places.push_back(line[to].p);
		double length = 0;
		for (size_t i = 1; i < places.size(); i++) {
			length += Distance(places[i - 1], places[i]);
		}
		double at = 0;
		for (size_t i = 1; i + 1 < places.size(); i++) {
			const Vec into = places[i] - places[i - 1];
			const Vec out_of = places[i + 1] - places[i];
			at += Length(into);
			const double t = at / length;
			const LaneVertex place = VertexAt(places[i]);
			LaneVertex vertex = t < 0.5 ? start : end;
			vertex.lon = place.lon;
			vertex.lat = place.lat;
			vertex.slot = start.slot + (end.slot - start.slot) * t;
			vertex.bundle = start.bundle + (end.bundle - start.bundle) * t;
			const double bend = std::tan(std::abs(Turn(into, out_of)) / 2);
			const double room = bend > 0.01 ? std::min(Length(into), Length(out_of)) / 2 / bend : NO_FOLD;
			vertex.turn_radius = std::min(std::min(start.turn_radius, end.turn_radius), room);
			part.push_back(vertex);
		}
		const auto first = branch.begin() + static_cast<std::ptrdiff_t>(line[from].last) + 1;
		branch.insert(branch.erase(first, branch.begin() + static_cast<std::ptrdiff_t>(line[to].first)), part.begin(),
		              part.end());
	}

	//! Lanes are to the left of the way of a line. If its first or last leg goes the opposite way now, the line still
	//! ends where it did. If that leg turned less, the end is nearer to the middle of the street.
	void KeepEnds(std::vector<LaneVertex> &branch, const std::vector<Spot> &line) const {
		const std::vector<Spot> now = SpotsOf(branch);
		if (now.size() < 2) {
			return;
		}
		const size_t n = line.size();
		const size_t m = now.size();
		const double first = Dot(Unit(line[1].p - line[0].p), Unit(now[1].p - now[0].p));
		const double last = Dot(Unit(line[n - 1].p - line[n - 2].p), Unit(now[m - 1].p - now[m - 2].p));
		for (size_t i = now[0].first; i <= now[0].last; i++) {
			branch[i].slot *= first;
		}
		for (size_t i = now[m - 1].first; i <= now[m - 1].last; i++) {
			branch[i].slot *= last;
		}
	}

	//! Takes out what is between two places of a line. Where it is not at a corner any more it has one vertex, so that
	//! the lane changes along the way and not at once.
	static void DropBetween(std::vector<LaneVertex> &branch, const std::vector<Spot> &line, size_t from, size_t to) {
		const Vec p = line[from].p;
		const Vec q = line[to].p;
		const Vec *before = from ? &line[from - 1].p : nullptr;
		const Vec *after = to + 1 < line.size() ? &line[to + 1].p : nullptr;
		const bool same = Distance(p, q) < SAME_PLACE;
		const double corner = std::cos(CORNER_ANGLE);
		const bool turns_first = StraightAt(before, p, same ? after : &q) < corner;
		const bool turns_last = !same && StraightAt(&p, q, after) < corner;
		// The vertices from here to there, which is not one of them.
		size_t first = (turns_first ? line[from].last : line[from].first) + 1;
		size_t next = turns_last ? line[to].first : line[to].last;
		if (same) {
			// The way in is that of the one, and the way out that of the other. An end keeps its lane.
			first = line[from].first + (turns_first || after ? 1 : 0);
			next = line[to].last + (turns_first || !after ? 0 : 1);
		}
		branch.erase(branch.begin() + static_cast<std::ptrdiff_t>(first),
		             branch.begin() + static_cast<std::ptrdiff_t>(next));
	}

	Vec PlaceOf(const LaneVertex &vertex) const {
		return Vec(scale * vertex.lon * DEGREE, scale * std::log(std::tan(PI / 4 + vertex.lat * DEGREE / 2)));
	}

	LaneVertex VertexAt(Vec p) const {
		LaneVertex vertex;
		vertex.lon = p.x / scale / DEGREE;
		vertex.lat = (2 * std::atan(std::exp(p.y / scale)) - PI / 2) / DEGREE;
		return vertex;
	}

	//! A route that has no lanes: its own line.
	std::vector<LaneVertex> DrawAlone(const Route &route) const {
		std::vector<LaneVertex> out;
		const Path path = Simplify(route.path, options.simplify_meters);
		for (size_t i = 0; path.size() > 1 && i < path.size(); i++) {
			out.push_back(VertexAt(path[i].p));
			out.back().slot = 0;
			out.back().bundle = 1;
			out.back().turn_radius = NO_FOLD;
			out.back().band_index = 0;
			out.back().band_count = 1;
		}
		return out;
	}

	//! Where the first point of a route is at 179 or -181 is up to the feed.
	static void KeepLongitude(const Shape &points, std::vector<LaneVertex> &line) {
		double around = INF;
		const auto usable = Usable(points, around);
		const double turns = line.empty() || usable.empty() ? 0 : std::round((usable[0].lon - line[0].lon) / 360);
		for (auto &vertex : line) {
			vertex.lon += 360 * turns;
		}
	}

	//! The place of a corner. A route that comes back the same way goes as far as it really does, also if the last
	//! meters are in the junction with another street.
	Vec TurningPoint(const Route &route, const Hop &from, const Hop &to, Vec corner) const {
		if (EdgeOf(from.edge).street != EdgeOf(to.edge).street || from.way == to.way) {
			return corner;
		}
		constexpr double LEAST = 8;
		const Vec ahead = HeadingInto(StreetOf(EdgeOf(from.edge).street).centre, from.way > 0 ? INF : -INF, from.way);
		Vec farthest = corner;
		const double until = route.path[route.legs[to.leg].first].at + MEETING_REACH;
		size_t i = SegmentAt(route.path, route.path[route.legs[from.leg].last].at - MEETING_REACH);
		for (; i < route.path.size() && route.path[i].at <= until; i++) {
			const Vec p = route.path[i].p;
			farthest = Dot(p - corner, ahead) > Dot(farthest - corner, ahead) ? p : farthest;
		}
		const double meters = Distance(farthest, corner);
		// Not where it goes round a turning circle.
		const bool straight = meters >= LEAST && std::abs(Turn(ahead, farthest - corner)) < CORNER_ANGLE;
		return straight && meters <= MEETING_REACH ? farthest : corner;
	}

	//! Follows the route itself where its last meters are on streets that are too short to count.
	void AddLastMeters(const Path &path, std::vector<Row> &rows) const {
		constexpr double LEAST = 15;
		constexpr double MOST = 200;
		size_t nearest = path.size() - 1;
		for (size_t i = path.size(); i-- > 0 && std::abs(path.back().at - path[i].at) < MOST;) {
			nearest = Distance(path[i].p, rows.back().p) < Distance(path[nearest].p, rows.back().p) ? i : nearest;
		}
		if (std::abs(path.back().at - path[nearest].at) < LEAST) {
			return;
		}
		// Not past the place where it turns off.
		const Vec next = path[nearest + 1].p;
		for (double dropped = 0; rows.size() > 2 && dropped < 30;) {
			const Row before = rows[rows.size() - 2];
			Row &last = rows.back();
			const Vec leg = last.p - before.p;
			const double t = Length(leg) < SAME_PLACE ? 0 : Dot(next - before.p, leg) / Dot(leg, leg);
			if (t >= 1) {
				break;
			}
			if (t > 0) {
				last.p = before.p + leg * t;
				last.street_at = last.hop == before.hop ? before.street_at + (last.street_at - before.street_at) * t
				                                        : last.street_at;
				break;
			}
			dropped += Length(leg);
			rows.pop_back();
		}
		rows.back().corner = 0;
		std::vector<Vec> line(1, rows.back().p);
		for (size_t i = nearest + 1; i < path.size(); i++) {
			line.push_back(path[i].p);
		}
		line = Simplify(line, options.simplify_meters);
		Row row = rows.back();
		row.corner = 0;
		row.vertex = true;
		for (size_t i = 1; i < line.size(); i++) {
			row.p = line[i];
			rows.push_back(row);
		}
	}

	//! Makes a corner of two rows where a route goes into a street and comes back, so that Tidy does not take that for
	//! one of the short ways back that it drops.
	static std::vector<Row> FindWaysBack(const std::vector<Row> &rows) {
		constexpr double LEAST = 20;
		std::vector<Row> out;
		for (size_t i = 0; i < rows.size(); i++) {
			out.push_back(rows[i]);
			Vec before;
			Vec after;
			if (rows[i].corner || !PlaceFrom(rows, i, -1, LEAST, before) || !PlaceFrom(rows, i, 1, LEAST, after) ||
			    !IsWayBack(before, rows[i].p, after, LEAST)) {
				continue;
			}
			out.back().corner = 1;
			out.push_back(rows[i]);
			out.back().corner = 2;
			// The rows right at the turn belong to it.
			while (i + 1 < rows.size() && !rows[i + 1].corner && Distance(rows[i + 1].p, out.back().p) < SAME_PLACE) {
				i++;
				out.back() = rows[i];
				out.back().corner = 2;
				out.back().p = out[out.size() - 2].p;
			}
		}
		return out;
	}

	//! Drops repeated rows and short ways back, and measures the line. The last row of a hop and the first of the next
	//! one stay, also at the same place.
	static std::vector<Row> Tidy(const std::vector<Row> &rows) {
		std::vector<Row> line;
		for (const auto &row : rows) {
			while (line.size() >= 2 && !line.back().corner && !row.corner) {
				const Vec in = line.back().p - line[line.size() - 2].p;
				const Vec out = row.p - line.back().p;
				if (std::min(Length(in), Length(out)) < SAME_PLACE || std::abs(Turn(in, out)) < BACK_ANGLE ||
				    std::min(Length(in), Length(out)) > 20) {
					break;
				}
				line.pop_back();
			}
			if (!line.empty() && line.back().corner == 1) {
				line.push_back(row);
				line.back().p = line[line.size() - 2].p;
				continue;
			}
			if (!line.empty() && Distance(line.back().p, row.p) < (row.corner ? SAME_CORNER : SAME_PLACE)) {
				if (line.back().corner == 2) {
					// Two corners at one place are one, and a row on top of a corner is none.
					if (row.corner) {
						line.pop_back();
					}
					continue;
				}
				if (row.corner || line.back().hop == row.hop) {
					const bool vertex = line.back().vertex || row.vertex;
					if (row.corner || row.vertex || !line.back().vertex) {
						line.back() = row;
					}
					line.back().vertex = vertex;
					continue;
				}
			}
			line.push_back(row);
			// Two vertices this close would make a step to the side. As one they do not. One of the street itself stays
			// where it is for all routes.
			if (line.size() > 1 && !row.corner && !line[line.size() - 2].corner) {
				Row &last = line[line.size() - 2];
				if (Distance(last.p, row.p) < SAME_VERTEX) {
					last.p = line.back().p = last.vertex == row.vertex ? Mix(last.p, row.p, 0.5)
					                         : last.vertex             ? last.p
					                                                   : row.p;
				}
			}
		}
		double at = 0;
		for (size_t i = 0; i < line.size(); i++) {
			at += i ? Distance(line[i - 1].p, line[i].p) : 0;
			line[i].at = at;
		}
		return line;
	}

	//! Makes two rows of every corner that is not one yet.
	static std::vector<Row> FindCorners(std::vector<Row> rows) {
		constexpr double STRAIGHT = 15 * DEGREE;
		for (size_t i = 1; i + 2 < rows.size(); i++) {
			// The street has a corner here, and this route goes straight on.
			if (rows[i].corner == 1 && rows[i + 1].corner == 2 &&
			    std::abs(Turn(rows[i].p - rows[i - 1].p, rows[i + 2].p - rows[i + 1].p)) < STRAIGHT) {
				rows[i].corner = rows[i + 1].corner = 0;
				rows[i].vertex = rows[i + 1].vertex = true;
			}
		}
		std::vector<Row> out;
		for (size_t i = 0; i < rows.size();) {
			size_t j = i;
			while (!rows[i].corner && j + 1 < rows.size() && !rows[j + 1].corner &&
			       Distance(rows[i].p, rows[j + 1].p) < SAME_PLACE) {
				j++;
			}
			const bool corner = !rows[i].corner && i && j + 1 < rows.size() &&
			                    std::abs(Turn(rows[i].p - rows[i - 1].p, rows[j + 1].p - rows[j].p)) >= CORNER_ANGLE;
			if (corner) {
				out.push_back(rows[i]);
				out.back().corner = 1;
				out.push_back(rows[j]);
				out.back().corner = 2;
				out.back().p = rows[i].p;
			} else {
				out.insert(out.end(), rows.begin() + static_cast<std::ptrdiff_t>(i),
				           rows.begin() + static_cast<std::ptrdiff_t>(j + 1));
			}
			i = j + 1;
		}
		return out;
	}

	//! Where a route's own place in the bundle changes from one edge to the next, moves it there gradually. Close to a
	//! corner the change is made at the corner itself.
	std::vector<Row> ChangeLanes(const Route &route, const std::vector<Row> &rows) const {
		struct Change {
			//! It is made on the way from this hop to the next one.
			size_t hop;
			double slot;
			double size;
			double from;
			double to;
		};
		std::vector<Change> changes;
		std::vector<double> corners;
		for (const auto &row : rows) {
			if (row.corner == 1) {
				corners.push_back(row.at);
			}
		}
		for (size_t i = 1; i < rows.size(); i++) {
			const Row &a = rows[i - 1];
			const Row &b = rows[i];
			const Change jump = {a.hop, b.slot - a.slot, b.size - a.size, 0, 0};
			if (a.hop == b.hop || b.corner == 2 || (std::abs(jump.slot) < 0.01 && std::abs(jump.size) < 0.01)) {
				continue;
			}
			const double at = (a.at + b.at) / 2;
			const auto next = std::upper_bound(corners.begin(), corners.end(), at);
			const double low = next == corners.begin() ? -INF : *(next - 1);
			const double high = next == corners.end() ? INF : *next;
			const auto fits = [&](Change &change, double from, double to) {
				change.from = std::max(from, low + CORNER_CLEARANCE);
				change.to = std::min(to, high - CORNER_CLEARANCE);
				return change.to - change.from >= 20;
			};
			const double part = PartBefore(route.hops[a.hop], route.hops[b.hop]);
			Change change = jump;
			if (std::min(at - low, high - at) <= CORNER_CLEARANCE ||
			    (!fits(change, at - LANE_CHANGE * part, at + LANE_CHANGE * (1 - part)) &&
			     !fits(change, at - LANE_CHANGE, at + LANE_CHANGE))) {
				change.from = change.to = at - low < high - at ? low : high;
			}
			changes.push_back(change);
		}
		if (changes.empty()) {
			return rows;
		}
		std::vector<double> stops;
		for (const auto &change : changes) {
			for (int step = 0; step <= 6 && change.to > change.from; step++) {
				stops.push_back(change.from + (change.to - change.from) * step / 6);
			}
		}
		std::sort(stops.begin(), stops.end());
		std::vector<Row> out;
		size_t stop = 0;
		for (size_t k = 0; k < rows.size(); k++) {
			for (; k && stop < stops.size() && stops[stop] < rows[k].at - SAME_VERTEX; stop++) {
				if (stops[stop] <= rows[k - 1].at + SAME_VERTEX) {
					continue;
				}
				Row row = Between(rows[k - 1], rows[k], stops[stop]);
				if (rows[k - 1].hop != rows[k].hop) {
					// The jump itself is added below.
					const Row &near = row.hop == rows[k].hop ? rows[k] : rows[k - 1];
					row.slot = near.slot;
					row.size = near.size;
				}
				out.push_back(row);
			}
			out.push_back(rows[k]);
		}
		for (const auto &change : changes) {
			// It is done before the first and not begun after the last of these rows.
			const auto first_at = std::lower_bound(out.begin(), out.end(), change.from - 0.02,
			                                       [](const Row &row, double at) { return row.at < at; });
			const auto last_at = std::upper_bound(first_at, out.end(), change.to + 0.02,
			                                      [](double at, const Row &row) { return at < row.at; });
			const auto next_hop = std::upper_bound(out.begin(), out.end(), change.hop,
			                                       [](size_t hop, const Row &row) { return hop < row.hop; });
			for (auto row = std::min(first_at, next_hop); row != std::max(last_at, next_hop); ++row) {
				double done = 0;
				if (change.to > change.from) {
					done = SmoothStep((row->at - change.from) / (change.to - change.from));
				} else {
					done = row->at > change.from + 0.01 || (row->at > change.from - 0.01 && row->corner == 2) ? 1 : 0;
				}
				done -= row->hop > change.hop ? 1 : 0;
				row->slot += change.slot * done;
				row->size += change.size * done;
			}
		}
		return out;
	}

	//! Makes the line straight for some meters before and after each corner, if that hardly moves it.
	static std::vector<Row> ClearCorners(const std::vector<Row> &rows) {
		std::vector<Row> out;
		for (size_t first = 0; first < rows.size();) {
			size_t last = first;
			while (last + 1 < rows.size() && rows[last].corner != 1) {
				last++;
			}
			const double start = rows[first].at;
			const double end = rows[last].at;
			const bool corner_first = rows[first].corner == 2;
			const bool corner_last = rows[last].corner == 1;
			const auto row_at = [&](double at) {
				size_t i = first;
				while (i + 1 < last && rows[i + 1].at < at) {
					i++;
				}
				return Between(rows[i], rows[std::min(last, i + 1)], at);
			};
			const auto straight = [&](double from, double to) {
				const Vec a = row_at(from).p;
				const Vec b = row_at(to).p;
				for (size_t i = first; i <= last; i++) {
					if (rows[i].at > from && rows[i].at < to && DistanceToSegment(rows[i].p, a, b) > 2) {
						return false;
					}
				}
				return true;
			};
			// What lies before `low` or after `high` is dropped.
			double low = start;
			double high = end;
			if (corner_first && corner_last && end - start < 2.5 * CORNER_CLEARANCE && straight(start, end)) {
				low = high = end;
			} else {
				const double most = corner_first && corner_last ? (end - start) / 2 : end - start;
				for (double reach = CORNER_CLEARANCE; corner_first && low == start && reach >= 15; reach -= 10) {
					if (reach < most && straight(start, start + reach)) {
						low = start + reach;
					}
				}
				for (double reach = CORNER_CLEARANCE; corner_last && high == end && reach >= 15; reach -= 10) {
					if (reach < most && straight(end - reach, end)) {
						high = end - reach;
					}
				}
			}
			out.push_back(rows[first]);
			if (low > start && low < end) {
				out.push_back(row_at(low));
				out.back().vertex = true;
			}
			for (size_t i = first + 1; i < last; i++) {
				if (rows[i].at >= low && rows[i].at <= high && low < end) {
					out.push_back(rows[i]);
				}
			}
			if (high < end && high > low) {
				out.push_back(row_at(high));
				out.back().vertex = true;
			}
			if (last > first) {
				out.push_back(rows[last]);
			}
			first = last + 1;
		}
		return out;
	}

	//! Keeps the vertices of the streets, and of the rows between them those that are needed. All routes of a street
	//! have the same vertices, so their lanes stay parallel.
	static std::vector<Row> Reduce(const std::vector<Row> &rows) {
		std::vector<Row> out;
		for (size_t first = 0; first < rows.size();) {
			size_t last = first + 1;
			while (last < rows.size() && !rows[last].vertex && !rows[last].corner && last + 1 < rows.size()) {
				last++;
			}
			last = std::min(last, rows.size() - 1);
			const std::vector<Row> part(rows.begin() + static_cast<std::ptrdiff_t>(first),
			                            rows.begin() + static_cast<std::ptrdiff_t>(last + 1));
			const auto keep = FindNeeded(std::vector<char>(part.size(), 0), [&](size_t i, size_t a, size_t b) {
				const Row line = Between(part[a], part[b], part[i].at);
				const double aside = Distance(part[i].p, line.p) / 0.5;
				return std::max(aside, std::max(std::abs(part[i].slot - line.slot) / 0.04,
				                                std::abs(part[i].size - line.size) / 0.06));
			});
			for (const auto &row : Kept(part, keep)) {
				if (!out.empty() && row.at - out.back().at < 0.05) {
					if (row.corner == 2 && out.back().corner == 1) {
						out.push_back(row);
					} else if (row.corner && !out.back().corner) {
						out.back() = row;
					}
					continue;
				}
				out.push_back(row);
			}
			if (last == first || last + 1 >= rows.size()) {
				break;
			}
			first = last;
		}
		return out;
	}

	//! Of two rows that are very close, keeps the one where the line turns more, and makes one corner of two. On so
	//! short a leg there would be no room for a lane inside the turn. The ends of the line stay where they are.
	static std::vector<Row> DropClose(const std::vector<Row> &rows) {
		const auto turn_at = [&](size_t i) {
			return std::abs(Turn(rows[i].p - rows[i - 1].p, rows[i + 1].p - rows[i].p));
		};
		std::vector<Row> out;
		// Which of `rows` each one was.
		std::vector<size_t> from;
		for (size_t i = 0; i < rows.size(); i++) {
			Row row = rows[i];
			const bool corner = row.corner == 1 && i + 1 < rows.size();
			const bool fixed = row.corner || i + 1 == rows.size();
			bool keep = true;
			while (keep && !out.empty() && Distance(out.back().p, row.p) < SAME_VERTEX) {
				Row &last = out.back();
				if (out.size() > 1 && !last.corner) {
					keep = fixed || turn_at(from.back()) < turn_at(i);
					if (keep) {
						out.pop_back();
						from.pop_back();
					}
				} else if (!fixed) {
					keep = false;
				} else if (corner) {
					// The line before stays, and the one after goes to its place. At its start there is only the
					// latter.
					const Vec p = last.p;
					const int kind = out.size() > 1 ? 2 : 0;
					last = rows[i + 1];
					last.p = p;
					last.corner = kind;
					keep = false;
				} else if (out.size() > 2) {
					// The line ends in the lane that it has before the corner.
					const Row before = out[out.size() - 2];
					out.resize(out.size() - 2);
					from.resize(out.size());
					row.hop = before.hop;
					row.slot = before.slot;
					row.size = before.size;
				} else {
					break;
				}
			}
			if (keep) {
				out.push_back(row);
				from.push_back(i);
			}
			if (corner) {
				i++;
				if (keep) {
					out.push_back(rows[i]);
					from.push_back(i);
				}
			}
		}
		return out;
	}

	//! How far a lane can be from the line at each row before it folds: on a leg between two turns of the same kind,
	//! the lane inside them is shorter than the leg.
	static void FindRoom(std::vector<Row> &rows) {
		size_t before = NONE;
		double bend_before = 0;
		for (size_t i = 1; i + 1 < rows.size(); i++) {
			const size_t next = rows[i].corner == 1 ? i + 2 : i + 1;
			if (rows[i].corner == 2 || next >= rows.size()) {
				continue;
			}
			const double turn = Turn(rows[i].p - rows[i - 1].p, rows[next].p - rows[i].p);
			if (std::abs(turn) < 0.01) {
				continue;
			}
			const double bend = std::tan(Clamp(turn, -BACK_ANGLE, BACK_ANGLE) / 2);
			if (before != NONE) {
				const double length = rows[i].at - rows[before].at;
				const double both = std::abs(bend + bend_before);
				const double room = both * NO_FOLD > length ? length / both : NO_FOLD;
				for (size_t k = before; k <= i; k++) {
					rows[k].room = std::min(rows[k].room, room);
				}
			}
			before = i;
			bend_before = bend;
		}
		// It gets narrower and wider gradually. Both rows of a corner have the same room.
		for (size_t i = 1; i < rows.size(); i++) {
			rows[i].room = std::min(rows[i].room, rows[i - 1].room + (rows[i].at - rows[i - 1].at) / 2);
		}
		for (size_t i = rows.size() - 1; i-- > 0;) {
			rows[i].room = std::min(rows[i].room, rows[i + 1].room + (rows[i + 1].at - rows[i].at) / 2);
		}
	}

	const LaneOptions options;
	double scale;
	std::vector<size_t> order;
	SegmentIndex index;
	std::vector<Route> routes;
	//! For the first line of each route, all of its lines that are on streets.
	std::vector<std::vector<int32_t>> lines_of;
	std::vector<Street> streets;
	std::vector<Edge> edges;
	std::vector<Shared> stretches;
	//! For each of them, the group it is in. The totals of a group are at its first stretch.
	std::vector<Group> groups;
	std::map<std::pair<int64_t, int64_t>, Move> moves;
	//! For both ends of each edge: lanes that its bundle is to the left of the middle, and what is added to its size.
	std::vector<double> shift;
	std::vector<double> size_shift;
	//! What HasOthers found, as every route on two edges asks the same.
	mutable std::map<std::pair<int32_t, int32_t>, bool> others;
};

} // namespace

std::vector<std::vector<LaneLine>> LayOutLanes(const std::vector<std::vector<std::vector<LanePoint>>> &routes,
                                               const LaneOptions &options, LaneStats *stats) {
	LaneLayout layout(options);
	auto lanes = layout.Run(routes);
	if (stats) {
		*stats = layout.Stats();
	}
	return lanes;
}

} // namespace gtfs
