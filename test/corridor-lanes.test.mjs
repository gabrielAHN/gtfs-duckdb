import assert from "node:assert/strict";
import test from "node:test";
import { fixture, runSQL } from "./corridor-fixture.mjs";

const line = (from, to, steps = 100) =>
  Array.from({ length: steps + 1 }, (_, i) => from.map((v, k) => v + ((to[k] - v) * i) / steps));
const path = (...stops) =>
  stops.slice(1).flatMap((to, i) => line(stops[i], to, 60).slice(i ? 1 : 0));
const arc = Array.from({ length: 41 }, (_, i) => [
  1000 * Math.sin(i / 50),
  1000 * (1 - Math.cos(i / 50)),
]);

/** The vertices of each laid out route, in meters. */
const lanesOf = (points, lat = 0, lon = 0) => {
  const routes = {};
  for (const row of fixture(
    points,
    `SELECT route_id, (lon - ${lon}) * 111320 * ${Math.cos((lat * Math.PI) / 180)} x, (lat - ${lat}) * 111320 y,
            slot_s slot, bundle, turn_radius room, band_count n
     FROM RouteShapeLanesTable ORDER BY route_id, shape_pt_sequence`,
    lat,
    lon,
  ))
    (routes[row.route_id] ??= []).push(row);
  return routes;
};
const between = (rows, low, high) => rows.filter((r) => r.y > low && r.y < high);
/** What a route that goes north or south has `y` meters north. */
const at = (rows, y) => {
  const i = rows.findIndex((r, k) => k && (r.y - y) * (rows[k - 1].y - y) <= 0 && r.y !== rows[k - 1].y);
  assert.ok(i > 0, `nothing at ${y}: ${JSON.stringify(rows)}`);
  const share = (y - rows[i - 1].y) / (rows[i].y - rows[i - 1].y);
  return Object.fromEntries(
    ["x", "y", "slot", "bundle", "n"].map((k) => [k, rows[i - 1][k] + (rows[i][k] - rows[i - 1][k]) * share]),
  );
};
const place = (r) => `${r.x.toFixed(2)},${r.y.toFixed(2)}`;
const turnsOf = (rows) => {
  const places = rows.filter((r, i) => !i || place(r) !== place(rows[i - 1]));
  return places.slice(1, -1).map((p, i) => {
    const [ax, ay] = [p.x - places[i].x, p.y - places[i].y];
    const [bx, by] = [places[i + 2].x - p.x, places[i + 2].y - p.y];
    return (Math.atan2(ax * by - ay * bx, ax * bx + ay * by) * 180) / Math.PI;
  });
};

for (const reversed of [false, true]) {
  test(`shared curved shapes keep their lanes (opposite representative=${reversed})`, () => {
    const rows = fixture(
      { A: arc, B: reversed ? [...arc].reverse() : arc },
      `SELECT route_id, min(slot_s) lo, max(slot_s) hi FROM RouteShapeLanesTable GROUP BY route_id ORDER BY route_id`,
    );
    for (const r of rows) assert.ok(Math.abs(r.hi - r.lo) < 1e-6, JSON.stringify(rows));
    assert.ok(Math.abs(rows[0].lo - (reversed ? -rows[1].lo : rows[1].lo)) > 0.99);
  });
}

for (const [lat, lon] of [
  [0, 0],
  [47.52, 19.15],
  [41.88, -87.63],
  [-33.8, 151.2],
  [60, 151],
]) {
  test(`parallel staggered samples share one line at ${lat},${lon}`, () => {
    const a = line([0, 0], [0, 2000]);
    const { A, B } = lanesOf({ A: a, B: a.map(([x, y]) => [x + 8, y + 9]) }, lat, lon);
    for (const y of [200, 1000, 1800]) {
      const [p, q] = [at(A, y), at(B, y)];
      assert.ok(p.n === 2 && q.n === 2, JSON.stringify([p, q]));
      assert.ok(Math.abs(p.x - q.x) < 0.01 && Math.abs(p.x - 4) < 1.5, JSON.stringify([p, q]));
      assert.ok(Math.abs(Math.abs(p.slot - q.slot) - 1) < 1e-6, JSON.stringify([p, q]));
    }
  });
}

test("a route joining a street keeps one side of it afterwards", () => {
  const { A, B } = lanesOf({
    A: line([0, 0], [0, 2000]),
    B: path([300, 0], [7, 500], [7, 2000]),
  });
  // It comes from the right, and stays there.
  for (let y = 600; y < 1950; y += 50)
    assert.ok(Math.abs(at(A, y).slot - at(B, y).slot - 1) < 0.05, JSON.stringify([y, at(A, y), at(B, y)]));
  // Farther on the two are around the middle of the street.
  assert.ok(Math.abs(at(A, 1500).slot - 0.5) < 0.05, JSON.stringify(at(A, 1500)));
});

/**
 * The lines of routes with several shapes: those of each route by shape_id. The shape with the most points is the main one.
 * Two routes can have shapes of the same name here, which are different ones.
 */
const linesOf = (routes) => {
  const lines = {};
  for (const row of fixture(
    Object.fromEntries(
      Object.entries(routes).map(([route, shapes]) => [
        route,
        Object.fromEntries(Object.entries(shapes).map(([shape, points]) => [`${route}/${shape}`, points])),
      ]),
    ),
    `SELECT route_id, shape_id, lon * 111320 x, lat * 111320 y, slot_s slot, band_count n
     FROM RouteShapeLanesTable ORDER BY route_id, shape_id, shape_pt_sequence`,
  ))
    ((lines[row.route_id] ??= {})[row.shape_id.slice(row.route_id.length + 1)] ??= []).push(row);
  return lines;
};
const off = (a, b) => Math.hypot(a.x - b.x, a.y - b.y);
const off2 = (a, b) => Math.hypot(a[0] - b[0], a[1] - b[1]);
/** A way with a point at least every `step` meters. */
const every = (stops, step) =>
  stops.slice(1).flatMap((to, i) => line(stops[i], to, Math.ceil(off2(stops[i], to) / step)).slice(i ? 1 : 0));
/** Places along a line, a meter apart, with the way it goes there and its lane. */
const everyMeter = (rows) =>
  rows.slice(1).flatMap((to, i) => {
    const from = rows[i];
    const length = off(from, to);
    const way = { x: (to.x - from.x) / length, y: (to.y - from.y) / length };
    return Array.from({ length: Math.floor(length) }, (_, k) => {
      const t = (k + 0.5) / length;
      return {
        p: { x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t },
        way,
        slot: from.slot + (to.slot - from.slot) * t,
      };
    });
  });

test("a branch has a line that starts on the main line, in the lane of its route", () => {
  const { R, S } = linesOf({
    R: {
      a: path([0, 0], [0, 6000], [0, 12000]),
      b: path([0, 0], [0, 6000], [3000, 9000]),
      // The way back.
      c: path([3000, 9000], [0, 6000], [0, 0]),
    },
    S: { d: path([0, 0], [0, 6000], [3000, 9000]) },
  });
  assert.deepEqual([Object.keys(R), Object.keys(S)], [["a", "b"], ["d"]]);
  const [first, last] = [R.b[0], R.b.at(-1)];
  assert.ok(first.y > 5700 && first.y < 5950 && Math.abs(first.x) < 1, JSON.stringify(first));
  assert.ok(off(last, { x: 3000, y: 9000 }) < 1, JSON.stringify(last));
  for (const y of [5850, 5900]) assert.ok(Math.abs(at(R.a, y).slot - at(R.b, y).slot) < 0.05, `${y}`);
  // The branch counts as the same route: two of them along the street, one farther on, and two on the branch.
  assert.deepEqual([at(R.a, 3000).n, at(R.a, 9000).n, at(R.b, 7500).n], [2, 1, 2]);
  assert.ok(Math.abs(Math.abs(at(R.b, 7500).slot - at(S.d, 7500).slot) - 1) < 0.01);
});

test("two routes keep their order where one of them goes on along its branch", () => {
  const branch = path([0, 0], [0, 6000], [3000, 9000]);
  const { R, S } = linesOf({ R: { a: path([0, 0], [0, 6000], [0, 12000]), b: branch }, S: { d: branch } });
  const before = at(R.a, 3000).slot - at(S.d, 3000).slot;
  const after = at(R.b, 7500).slot - at(S.d, 7500).slot;
  assert.ok(Math.abs(before - after) < 0.01, `${before} and ${after}`);
});

test("the start of a branch on its main line has no say in the order of the lanes", () => {
  // Both start at the same place and one line of R goes straight on, so R is on the left of S all the way.
  for (const side of [1, -1]) {
    const mirrored = (...points) => path(...points.map(([x, y]) => [x * side, y]));
    const { R, S } = linesOf({
      R: {
        a: mirrored([0, 0], [0, 2000], [0, 4000], [0, 6000], [0, 8000], [0, 10000], [0, 12000], [0, 14000]),
        // Around a block before it turns off, on the other side.
        b: mirrored([0, 0], [0, 5650], [60, 5650], [60, 5900], [0, 5900], [0, 6000], [3000, 6000]),
      },
      S: { c: mirrored([0, 0], [0, 6000], [3000, 6000]) },
    });
    assert.ok((at(R.a, 3000).slot - at(S.c, 3000).slot) * side > 0.9, `street ${side}`);
    const [r, s] = [R.b.at(-1), S.c.at(-1)];
    assert.ok((r.slot - s.slot) * side > 0.9, `branch ${side}: ${r.slot} ${s.slot}`);
  }
});

test("a shape that starts or ends right on the main line gets into its lane there", () => {
  const others = Object.fromEntries(
    [-1000, -600, -200, 200, 600].map((x, i) => [`O${i}`, { o: path([0, 0], [0, 12000], [x, 14000]) }]),
  );
  const cases = [
    ["goes on where the main line ends", 0, [[0, 6000], [0, 9000], [0, 12000]]],
    ["comes from where the main line ends", -1, [[0, 12000], [0, 9000], [0, 6000]]],
    ["turns off at once", 0, [[0, 3000], [3000, 3000]]],
    ["ends at a corner", -1, [[3000, 3000], [0, 3000]]],
    ["starts beside the main line", 0, [[12, 6000], [0, 6100], [0, 12000]]],
    ["turns back where the main line ends", 0, [[0, 6000], [3000, 5000]]],
    ["starts across the street from the main line", 0, [[40, 6000], [40, 9000], [40, 12000]]],
  ];
  for (const [name, onMain, points] of cases) {
    const { R } = linesOf({ R: { a: line([0, 0], [0, 6000], 600), b: path(...points) }, ...others });
    assert.deepEqual(Object.keys(R), ["a", "b"], name);
    const end = R.b.at(onMain);
    // The way it goes there, up or down the street.
    const next = onMain ? R.b.findLast((row) => off(row, end) > 1) : R.b.find((row) => off(row, end) > 1);
    const way = Math.sign(onMain ? end.y - next.y : next.y - end.y);
    assert.ok(Math.abs(end.x) < 1 && end.y < 6001 && Math.abs(next.x) < 1, `${name}: ${JSON.stringify([end, next])}`);
    const main = at(R.a, end.y).slot;
    assert.ok(Math.abs(main) > 0.4, `${name}: ${main}`);
    assert.ok(Math.abs(end.slot - way * main) < 0.05, `${name}: ${end.slot} and ${way * main}`);
  }
});

test("a branch does not go back and forth where it starts at a terminal of the main line", () => {
  const others = Object.fromEntries(
    [-1000, -600, -200, 200, 600].map((y, i) => [`O${i}`, { o: path([-6000, 10], [0, 10], [6000, 10 + y]) }]),
  );
  // The main line has the most points.
  const cases = [
    ["different ways from one terminal", [[0, -30], [0, 10], [-6000, 10]], [[0, -30], [0, 10], [3000, 10], [6000, 2000]]],
    ["the same way at first", [[0, 10], [-6000, 10]], [[0, 10], [-150, 10], [-150, 3000], [-150, 5000]]],
    ["where the main line turns back", [[-6000, 10], [100, 10], [100, 40], [40, 40]], [[0, 10], [0, -3000], [3000, -3000]]],
    [
      "where the main line comes round a block",
      [[-500, -60], [40, -60], [40, -10], [5, 15], [20, 80], [20, 3000]],
      [[-500, -66], [-60, -66], [0, 0], [50, 8], [3000, 180]],
    ],
  ];
  for (const [name, main, branch] of cases)
    for (const stops of [branch, branch.toReversed()]) {
      const a = main.slice(1).flatMap((to, i) => line(main[i], to, Math.ceil(off2(main[i], to) / 10)));
      const { R } = linesOf({ R: { a, b: path(...stops) }, ...others });
      assert.deepEqual(Object.keys(R), ["a", "b"], name);
      const rows = R.b.filter((row, i) => i === 0 || off(row, R.b[i - 1]) > 0.1);
      const legs = rows.slice(1).map((to, i) => [(to.x - rows[i].x) / off(to, rows[i]), (to.y - rows[i].y) / off(to, rows[i])]);
      for (let i = 1; i < legs.length; i++) {
        const same = legs[i][0] * legs[i - 1][0] + legs[i][1] * legs[i - 1][1];
        assert.ok(same > -0.8, `${name}: turns back at ${JSON.stringify(rows[i])}`);
      }
      // It still ends in the lane of the main line.
      const places = everyMeter(R.b);
      const { p, way, slot } = stops === branch ? places[0] : places.at(-1);
      const near = everyMeter(R.a).reduce((best, m) => (off(m.p, p) < off(best.p, p) ? m : best));
      assert.ok(off(near.p, p) < 2, `${name}: ${off(near.p, p)} m beside the main line`);
      const same = Math.sign(way.x * near.way.x + way.y * near.way.y);
      assert.ok(Math.abs(slot - same * near.slot) < 0.1, `${name}: ${slot} and ${same * near.slot}`);
    }
});

test("the end of a branch keeps its own streets and goes the way of its shape", () => {
  // Real places, cut down to a few corners. The way over to the main line went back and forth there.
  const towns = [
    [
      "round a loop",
      [[-160, 560], [-160, 680], [-200, 680]],
      [[-80, 920], [-80, 960], [-120, 960], [-120, 720], [-200, 720], [-200, 680]],
      [],
    ],
    [
      "past a street next to its own",
      [[-120, 0], [-160, 480]],
      [[-240, -40], [-200, 120], [-200, 200], [-240, 200], [-240, 160], [-120, 40]],
      [[-240, 160], [-240, 280]],
    ],
    [
      "twice round a block",
      [[0, 40], [-200, 40]],
      [[0, 280], [0, 360], [-40, 360], [-40, 320], [0, 320], [0, 360], [-40, 360], [-40, 40]],
      [[-80, 360], [0, 360]],
    ],
  ];
  const every = (stops, step) =>
    stops.slice(1).flatMap((to, i) => line(stops[i], to, Math.ceil(off2(stops[i], to) / step)).slice(i ? 1 : 0));
  for (const [name, main, branch, other] of towns)
    for (const stops of [branch, branch.toReversed()]) {
      const routes = { R: { a: every(main, 10), b: every(stops, 40) } };
      if (other.length) routes.O = { o: every(other, 10) };
      const { R } = linesOf(routes);
      assert.deepEqual(Object.keys(R), ["a", "b"], name);
      const drawn = [...everyMeter(R.a), ...everyMeter(R.b)];
      for (const [x, y] of every(stops, 5))
        assert.ok(drawn.some(({ p }) => off(p, { x, y }) < 16), `${name}: no line at ${x},${y}`);
      const ways = everyMeter(R.b).map(({ way }) => way);
      for (let i = 1; i < ways.length; i++)
        assert.ok(ways[i].x * ways[i - 1].x + ways[i].y * ways[i - 1].y > -0.7, `${name}: turns back`);
      const ends = [R.b[0], R.b.at(-1)].map((end) => Math.min(...everyMeter(R.a).map(({ p }) => off(p, end))));
      // everyMeter leaves out up to 1.5 m at the end of a leg.
      assert.ok(Math.min(...ends) < 2, `${name}: ends ${ends} m from the main line`);
    }
});

test("a branch that no longer turns back at its end is still drawn from the main line", () => {
  const main = [[-505, -55], [39, -59], [47, -11], [2, 15], [13, 80], [20, 3000]];
  const others = Object.fromEntries([
    ...[-1000, -600].map((y, i) => [`S${i}`, { o: path([-6000, 10], [0, 10], [6000, 10 + y]) }]),
    ...[300, 400, 500, 600, 700, 800].map((x, i) => [`T${i}`, { o: path(...main, [20 + x, 3900]) }]),
  ]);
  const branch = [[-500, -66], [-60, -66], [0, 0], [50, 8], [3000, 180]];
  // Where a line is drawn, with lanes of 4 m.
  const drawn = (rows) =>
    everyMeter(rows).map(({ p, way, slot }) => ({ x: p.x - way.y * slot * 4, y: p.y + way.x * slot * 4 }));
  for (const stops of [branch, branch.toReversed()]) {
    const a = main.slice(1).flatMap((to, i) => line(main[i], to, Math.ceil(off2(main[i], to) / 10)));
    const { R } = linesOf({ R: { a, b: path(...stops) }, ...others });
    const end = drawn(R.b).at(stops === branch ? 0 : -1);
    const away = Math.min(...drawn(R.a).map((p) => off(p, end)));
    assert.ok(away < 2, `${away} m from the main line`);
  }
});

test("a branch goes round a loop as often as its shape, and straight over to the main line", () => {
  // What the bus does is all there is to draw: no second lap on the way into the lane of the main line, and no way
  // over to another street and back.
  const towns = [
    ["a loop that the main line ends with", [[0, 0], [0, 40], [40, 40], [40, 0], [0, 0]], [[700, 0], [0, 0], [0, 40], [40, 40]]],
    ["a loop that is open at a corner", [[40, 40], [50, 0], [0, 0], [0, 40], [50, 50]], [[700, 0], [40, 0], [40, 40], [0, 50]]],
    ["a start at the end of the main line", [[0, -240], [280, 210]], [[280, 200], [240, 200], [40, 300], [-20, -40]]],
    ["a start beside a corner of the main line", [[600, 0], [0, 0], [40, 300]], [[20, -35], [420, -325]]],
  ];
  // Where the lines are, with lanes of 4 m.
  const drawn = (rows) =>
    everyMeter(rows).map(({ p, way, slot }) => ({ x: p.x - way.y * slot * 4, y: p.y + way.x * slot * 4 }));
  for (const [name, main, branch] of towns)
    for (const stops of [branch, branch.toReversed()]) {
      // The main line has the most points.
      const { R } = linesOf({ R: { a: every(main, 2), b: every(stops, 40) } });
      assert.deepEqual(Object.keys(R), ["a", "b"], name);
      const places = everyMeter(R.b);
      const twice = places.filter(({ p, way }, i) =>
        places.slice(i + 30, i + 300).some((q) => off(p, q.p) < 3 && way.x * q.way.x + way.y * q.way.y > 0.7),
      );
      assert.ok(twice.length < 5, `${name}: ${twice.length} m twice`);
      for (let i = 1; i < places.length; i++) {
        const [a, b] = [places[i - 1].way, places[i].way];
        assert.ok(a.x * b.x + a.y * b.y > -0.7, `${name}: turns back`);
      }
      const both = [...everyMeter(R.a), ...places];
      for (const [x, y] of every(stops, 5))
        assert.ok(both.some(({ p }) => off(p, { x, y }) < 16), `${name}: no line at ${x},${y}`);
      // One of its ends is in the lane of the main line.
      const [mainLine, branchLine] = [drawn(R.a), drawn(R.b)];
      const away = Math.min(...[0, -1].flatMap((i) => mainLine.map((p) => off(p, branchLine.at(i)))));
      assert.ok(away < 2, `${name}: ${away} m from the main line`);
    }
});

test("a wrong point in the shape of a branch, or the 180th meridian in it, does not change its line", () => {
  const around = 360 * 111320;
  // With the 180th meridian so many meters east of 0. Feeds have -179.99 beyond it, not 180.01.
  const across = (points, meridian) =>
    points.map(([x, y]) => [x - meridian + (x > meridian ? -around / 2 : around / 2), y]);
  const placesOf = (a, b, meridian) =>
    linesOf({ R: { a, b } }).R.b.map(({ x, y }) => {
      const east = meridian === undefined ? x : x + meridian - around / 2;
      return { x: east - around * Math.round(east / around), y };
    });
  const check = (name, places, expected) => {
    assert.equal(places.length, expected.length, name);
    places.forEach((p, i) => assert.ok(off(p, expected[i]) < 0.1, `${name}: ${JSON.stringify([p, expected[i]])}`));
  };
  {
    // The line would turn back at the start of the branch.
    const main = every([[0, -240], [280, 210]], 2);
    const branch = every([[280, 200], [240, 200], [40, 300], [-20, -40]], 40);
    const expected = placesOf(main, branch);
    const wrong = [0, 95 * 111320];
    check("a wrong first point", placesOf(main, [wrong, ...branch]), expected);
    check("a wrong point", placesOf(main, [...branch.slice(0, 5), wrong, ...branch.slice(5)]), expected);
    check("the 180th meridian", placesOf(across(main, 260), across(branch, 260), 260), expected);
  }
  {
    // The bus turns back in a side street, and so does the line.
    const main = every([[40, 0], [-40, 40]], 2);
    const branch = every([[40, 0], [200, 0], [200, -160], [200, -80], [160, -80], [200, -80]], 40);
    const places = placesOf(across(main, 10), [[0, 0], ...across(branch, 10)], 10);
    check("0, 0 and the 180th meridian", places, placesOf(main, branch));
  }
});

test("a branch is in the lane of the main line for as long as it is on top of it", () => {
  // Small towns in which the two come to the fork from different streets, or with lanes that change just before it.
  const towns = [
    {
      R: { a: [[0, 0], [0, 100], [68, 288]], b: [[468, 88], [68, 88], [68, 288]] },
      A: { o: [[68, 388], [68, 288], [68, -112]] },
      B: { o: [[20, 220], [20, 20]] },
      C: { o: [[-92, 328], [1408, 328], [1408, 428], [1408, 1928]] },
      D: { o: [[68, 88], [68, 1588], [68, 2388], [268, 2388], [268, 2188]] },
      E: { o: [[200, 0], [0, 0], [0, 200]] },
    },
    {
      R: { a: [[0, 0], [0, 400], [-200, 400], [-388, 332]], b: [[0, 120], [0, 920]] },
      A: { o: [[-180, 620], [-180, -180], [-180, -380]] },
      B: { o: [[0, 120], [1500, 120], [1500, -80], [1432, -268], [1367, -345]] },
      C: { o: [[0, 120], [0, 320], [-1500, 320]] },
      D: { o: [[-488, 332], [1012, 332]] },
      E: { o: [[0, 600], [0, 500], [800, 500], [2300, 500]] },
      F: { o: [[0, 200], [0, -1300], [0, -1500], [-137, -1876], [239, -2013]] },
    },
  ];
  for (const town of towns) {
    const { R } = linesOf(
      Object.fromEntries(
        Object.entries(town).map(([route, shapes]) => [
          route,
          Object.fromEntries(
            Object.entries(shapes).map(([shape, stops]) => [
              shape,
              stops.slice(1).flatMap((to, i) => line(stops[i], to, Math.ceil(off2(stops[i], to) / (shape === "a" ? 10 : 100)))),
            ]),
          ),
        ]),
      ),
    );
    assert.deepEqual(Object.keys(R), ["a", "b"]);
    let onTop = 0;
    for (const { p, way, slot } of everyMeter(R.b))
      for (const main of everyMeter(R.a))
        if (off(p, main.p) < 1 && Math.abs(way.x * main.way.x + way.y * main.way.y) > 0.99) {
          onTop++;
          const same = Math.sign(way.x * main.way.x + way.y * main.way.y);
          assert.ok(Math.abs(slot - same * main.slot) < 0.5, JSON.stringify([p, slot, same * main.slot]));
        }
    assert.ok(onTop > 50, `${onTop}`);
  }
});

test("branches have lanes even if all routes together are close to the longest that has any", () => {
  // Nine routes of 4,420 km and one of 100 km, whose branch is 300 km long and shares its street with S.
  const far = (y, km, points) => Array.from({ length: points }, (_, i) => [(i * km * 1000) / (points - 1), y]);
  const { R } = linesOf({
    ...Object.fromEntries(Array.from({ length: 9 }, (_, i) => [`L${i}`, { o: far(-200000 - 50000 * i, 4420, 111) }])),
    R: { a: far(0, 100, 201), b: [[0, 0], [50000, 0], [50000, 40000], [50000, 80000], [50000, 120000], [50000, 160000], [50000, 200000], [50000, 240000], [50000, 280000]] },
    S: { c: [[50000, 0], [50000, 40000], [50000, 80000]] },
  });
  assert.equal(at(R.b, 60000).n, 2);
});

test("a shape that leaves the main line twice has two lines, each with an id of its own", () => {
  const { R } = linesOf({
    R: {
      a: line([0, 0], [0, 30000], 1500),
      b: path([0, 0], [0, 5000], [800, 5000], [800, 7000], [0, 7000], [0, 15000], [800, 15000], [800, 17000], [0, 17000], [0, 20000]),
    },
  });
  assert.deepEqual(Object.keys(R), ["a", "b", "b#2"]);
  const span = (rows) => [Math.min(...rows.map((r) => r.y)), Math.max(...rows.map((r) => r.y))];
  assert.ok(span(R.b)[1] < 7300 && span(R["b#2"])[0] > 14700, JSON.stringify([span(R.b), span(R["b#2"])]));
  for (const rows of [R.b, R["b#2"]])
    for (const end of [rows[0], rows.at(-1)]) assert.ok(Math.abs(end.x) < 1, JSON.stringify(end));
});

test("the street of the other direction has a line that ends in the lane of the main one", () => {
  // The way back is 30 or 45 m beside the main line, and more than that in the middle. 45 m is another street. S has a lane
  // on the main one's street.
  for (const beside of [30, 45]) {
    const { R } = linesOf({
      R: {
        a: line([0, 0], [0, 6000], 600),
        b: path([beside, 5900], [beside, 4000], [120, 3900], [120, 2100], [beside, 2000], [beside, 100]),
      },
      S: { c: line([0, 0], [0, 6000]) },
    });
    assert.deepEqual(Object.keys(R), ["a", "b"]);
    for (const end of [R.b[0], R.b.at(-1)]) {
      assert.ok(Math.abs(end.x) < 1, JSON.stringify(R.b));
      // It goes the other way, so its left is the other side.
      assert.ok(Math.abs(at(R.a, end.y).slot) > 0.4, `${at(R.a, end.y).slot}`);
      assert.ok(Math.abs(end.slot + at(R.a, end.y).slot) < 0.05, `${end.slot} and ${at(R.a, end.y).slot}`);
    }
  }
});

test("a shape beside the main one, or away from it for a block, adds no line", () => {
  const { R } = linesOf({
    R: {
      a: line([0, 0], [0, 6000], 600),
      beside: line([20, 5900], [20, 100], 50),
      block: path([0, 0], [0, 3000], [100, 3000], [100, 3100], [0, 3100], [0, 5000]),
      short: line([0, 1000], [0, 2000], 10),
    },
  });
  assert.deepEqual(Object.keys(R), ["a"]);
});

test("the shapes of a route may come in any order, but for the first one", () => {
  const { R } = linesOf({
    R: { a: path([0, 0], [0, 6000], [0, 12000]), b: path([-4000, 3000], [0, 3000], [0, 6000]), c: path([0, 0], [0, 6000], [5000, 6000]) },
  });
  assert.deepEqual(Object.keys(R), ["a", "b", "c"]);
  assert.ok(off(R.b[0], { x: -4000, y: 3000 }) < 1 && off(R.c.at(-1), { x: 5000, y: 6000 }) < 1);
});

test("a street wider than the reach becomes two, and no lane is used twice", () => {
  const offsets = [0, 8, 16, 24, 32, 40];
  const routes = lanesOf(
    Object.fromEntries(
      offsets.map((x) => [`R${x}`, line([x, 0], [x, 2000]).map(([a, b], i) => [a + (i % 2), b])]),
    ),
  );
  for (const y of [300, 1000, 1700]) {
    const places = Object.values(routes).map((rows) => at(rows, y));
    assert.equal(places.length, offsets.length);
    places.forEach((a, i) =>
      places.slice(i + 1).forEach((b) => {
        const apart = Math.abs(a.x - b.x);
        assert.ok(apart < 0.5 ? Math.abs(a.slot - b.slot) > 0.99 : apart > 10, JSON.stringify([a, b]));
      }),
    );
  }
});

test("both directions of a wide avenue are one street", () => {
  const north = line([0, 0], [0, 2000]);
  const { A, B } = lanesOf({ A: north, B: line([25, 2000], [25, 0]) });
  for (const p of [at(A, 1000), at(B, 1000)]) assert.ok(p.n === 2 && Math.abs(p.x - 12.5) < 0.1, JSON.stringify(p));
  // Seen along each route the other one is on the same side.
  assert.equal(at(A, 1000).slot, at(B, 1000).slot);
  const apart = lanesOf({ A: north, B: line([40, 2000], [40, 0]) });
  assert.ok(Object.values(apart).every((rows) => at(rows, 1000).n === 1));
});

test("lanes are in the order in which the routes turn off", () => {
  // Named against that order, so that an order by name would cross.
  const routes = lanesOf({
    A: path([0, 0], [0, 1000], [1000, 1000]),
    B: path([0, 0], [0, 2000]),
    C: path([0, 0], [0, 1000], [-1000, 1000]),
    D: path([0, 0], [0, 1500], [1000, 1500]),
  });
  const slots = Object.fromEntries(
    Object.entries(routes).map(([id, rows]) => [id, between(rows, 100, 800)[0] ?? rows[0]]),
  );
  const order = Object.keys(slots).sort((a, b) => slots[a].slot - slots[b].slot);
  assert.deepEqual(order, ["A", "D", "B", "C"]);
});

test("routes that turn together turn at one place and keep their order", () => {
  const corner = path([0, 0], [0, 1000], [1000, 1000]);
  const { A, B, C } = lanesOf({ A: corner, B: [...corner].reverse(), C: corner });
  const pairs = [A, B, C].map((rows) => rows.filter((r, i) => i && place(r) === place(rows[i - 1])));
  for (const [i, rows] of [A, B, C].entries()) {
    assert.equal(pairs[i].length, 1, "one corner");
    assert.equal(place(pairs[i][0]), place(pairs[0][0]));
    assert.equal(new Set(rows.map((r) => r.slot.toFixed(6))).size, 1);
    // Nothing between the corner and the straight parts beside it.
    for (const r of rows) {
      const away = Math.hypot(r.x - pairs[i][0].x, r.y - pairs[i][0].y);
      assert.ok(away < 0.01 || away > 40, JSON.stringify(r));
    }
  }
  assert.deepEqual(new Set([A[0].slot, C[0].slot, -B[0].slot]), new Set([-1, 0, 1]));
});

test("all routes of a street have the same vertices, so their lanes stay parallel", () => {
  const winding = line([0, 0], [0, 3000], 200).map(([, y]) => [60 * Math.sin(y / 300), y]);
  const { A, B } = lanesOf({ A: winding, B: winding.map(([x, y], i) => [x + 5 * (i % 2), y + 3]) });
  const inside = (rows) => between(rows, 50, 2950).map(place);
  assert.ok(inside(A).length > 10);
  assert.deepEqual(inside(A), inside(B));
});

test("a bundle grows gradually and by as much for each route", () => {
  const { A, B, C } = lanesOf({
    A: line([0, 0], [0, 3000]),
    B: line([5, 0], [5, 3000]),
    C: path([800, 1500], [5, 1500], [5, 3000]),
  });
  assert.ok(Math.abs(A[0].bundle - 2) < 0.01 && Math.abs(A.at(-1).bundle - 3) < 0.01);
  for (const rows of [A, B, C])
    for (const [i, r] of rows.entries()) {
      const before = rows[i - 1];
      if (!before) continue;
      const meters = Math.hypot(r.x - before.x, r.y - before.y);
      if (meters === 0) {
        // Only where the route itself turns a corner may a lane end and another begin.
        const [from, to] = [rows[i - 2], rows[i + 1]];
        const [ax, ay, bx, by] = [r.x - from.x, r.y - from.y, to.x - r.x, to.y - r.y];
        assert.ok(ax * bx + ay * by < 0.5 * Math.hypot(ax, ay) * Math.hypot(bx, by), JSON.stringify([from, before, r, to]));
        continue;
      }
      assert.ok(Math.abs(r.slot - before.slot) <= 0.04 * meters + 1e-6, JSON.stringify([before, r]));
      assert.ok(Math.abs(r.bundle - before.bundle) <= 0.04 * meters + 1e-6, JSON.stringify([before, r]));
    }
});

test("a narrow step to the side becomes a gentle slope, and a wide one stays", () => {
  const stepped = (aside) => path([0, 0], [0, 1000], [aside, 1010], [aside, 2000]);
  assert.ok(turnsOf(lanesOf({ A: stepped(8) }).A).every((turn) => Math.abs(turn) < 20));
  assert.equal(turnsOf(lanesOf({ A: stepped(60) }).A).filter((turn) => Math.abs(turn) > 60).length, 2);
  // To the side and right back: a stray point of the feed.
  const { A } = lanesOf({ A: path([0, 0], [0, 1000], [12, 1007], [0, 1014], [0, 2000]) });
  assert.ok(A.every((r) => Math.abs(r.x) < 1), JSON.stringify(A));
});

test("a line stays close to the points of the feed", () => {
  const winding = line([0, 0], [0, 3000], 300).map(([, y]) => [60 * Math.sin(y / 300), y]);
  for (const r of lanesOf({ A: winding }).A)
    assert.ok(Math.abs(r.x - 60 * Math.sin(r.y / 300)) < 3, JSON.stringify(r));
});

/** The farthest that any part of a route in the feed is from the line it is drawn along, in meters. */
const farthest = (points, rows) =>
  Math.max(
    ...points.slice(1).flatMap((to, i) =>
      line(points[i], to, Math.ceil(Math.hypot(to[0] - points[i][0], to[1] - points[i][1]) / 5) || 1).map(([x, y]) =>
        Math.min(
          ...rows.slice(1).map((b, k) => {
            const [dx, dy] = [b.x - rows[k].x, b.y - rows[k].y];
            const along = ((x - rows[k].x) * dx + (y - rows[k].y) * dy) / (dx * dx + dy * dy || 1);
            const share = Math.max(0, Math.min(1, along));
            return Math.hypot(x - rows[k].x - dx * share, y - rows[k].y - dy * share);
          }),
        ),
      ),
    ),
  );

test("a route goes into a side street and comes back", () => {
  for (const depth of [45, 80, 120, 400]) {
    const A = path([0, 0], [0, 1000], [depth, 1000], [0, 1000], [0, 2000]);
    const lanes = lanesOf({ A, B: path([0, 0], [0, 2000]) });
    assert.ok(farthest(A, lanes.A) < 8, `${depth} m deep: ${farthest(A, lanes.A)}`);
    assert.ok(Math.max(...lanes.B.map((r) => Math.abs(r.x))) < 1);
  }
  // Too short for a bus to turn in: noise of the drawing, which would pull the whole street there.
  const spike = path([0, 0], [0, 1000], [20, 1000], [0, 1000], [0, 2500]);
  for (const rows of Object.values(lanesOf({ A: spike, B: path([0, 0], [0, 2000]) })))
    assert.ok(Math.max(...rows.map((r) => Math.abs(r.x))) < 1);
});

test("the last meters of a route are drawn, also in several short streets", () => {
  const end = [[0, 1500], [30, 1500], [30, 1475], [55, 1475]];
  const A = path([0, 0], ...end);
  const others = { B: path([0, 0], [0, 3000]), C: path([30, 1400], [30, 2400]) };
  for (const points of [A, [...A].reverse()]) {
    const { A: rows } = lanesOf({ A: points, ...others });
    assert.ok(farthest(points, rows) < 15, `${farthest(points, rows)}`);
  }
});

test("a route goes round a block and back along its own street", () => {
  const A = path([0, -1000], [0, 0], [0, 300], [250, 300], [250, 0], [0, 0], [0, -1000]);
  assert.ok(farthest(A, lanesOf({ A }).A) < 8);
});

test("a route that only crosses a street does not move its line", () => {
  const { A } = lanesOf({
    A: line([0, 0], [0, 2000]),
    B: path([500, 900], [12, 1020], [-12, 980], [-500, 1100]),
  });
  for (const r of A) assert.ok(Math.abs(r.x) < 0.5, JSON.stringify(r));
});

test("a route that turns into a street where that starts with a bend does not follow the bend", () => {
  const { B } = lanesOf({
    A: path([-17, 8], [0, 0], [0, -2000]),
    B: path([800, 21], [0, 21], [0, -700]),
  });
  assert.ok(Math.min(...B.map((r) => r.x)) > -3, JSON.stringify(B.filter((r) => r.x < 0)));
});

test("no part of a route is lost, wherever it turns", () => {
  let seed = 7;
  const random = () => (seed = (seed * 48271) % 2147483647) / 2147483647;
  const DIRECTIONS = [[1, 0], [0, 1], [-1, 0], [0, -1]];
  const routes = {};
  for (let route = 0; route < 24; route++) {
    let direction = Math.floor(random() * 4);
    let [x, y] = [Math.floor(random() * 8), Math.floor(random() * 8)];
    const corners = [[x, y]];
    for (let block = 0; block < 25; block++) {
      const turn = random();
      direction = (direction + (turn < 0.06 ? 2 : turn < 0.2 ? 1 : turn < 0.34 ? 3 : 0)) % 4;
      const next = [x + DIRECTIONS[direction][0], y + DIRECTIONS[direction][1]];
      if (next.some((v) => v < 0 || v > 8)) {
        direction = (direction + 1) % 4;
        continue;
      }
      corners.push(([x, y] = next));
    }
    // Every route is up to 4 m off the street in its own way.
    const [dx, dy] = [random() * 8 - 4, random() * 8 - 4];
    routes[`R${route}`] = path(...corners.map((c) => [c[0] * 130 + dx, c[1] * 130 + dy]));
  }
  const lanes = lanesOf(routes);
  const lost = Object.entries(routes)
    .map(([id, points]) => [id, Math.round(farthest(points, lanes[id]))])
    .filter(([, meters]) => meters > 20);
  assert.deepEqual(lost, []);
});

test("gtfs_lay_out_lanes takes any list, and says what is wrong with an argument", () => {
  const points = `(SELECT list({'route': r::INTEGER, 'shape': 1, 'lon': r * 0.00001::DOUBLE, 'lat': n * 0.0002::DOUBLE} ORDER BY r, n) FROM range(3) a(r), range(50) b(n))`;
  const lanes = (list, more = "26.0, 4.0") => `gtfs_lay_out_lanes(${list}, ${more})`;
  const [row] = runSQL(`
    CREATE TABLE lists AS SELECT 1 id, ${points} points UNION ALL SELECT 2, NULL UNION ALL SELECT 3, [] UNION ALL SELECT 4, ${points};
    SELECT ${lanes(`list_reverse(list_reverse(${points}))`)} = ${lanes(points)} sliced,
           (SELECT count(*) FROM lists WHERE ${lanes("points")} = ${lanes(points)}) in_table,
           (SELECT ${lanes("points")} IS NULL FROM lists WHERE id = 2) of_null,
           (SELECT len(${lanes("points")}) FROM lists WHERE id = 3) empty,
           len(${lanes(`[{'route': 1, 'shape': 1, 'lon': 0.0::DOUBLE, 'lat': 0.0::DOUBLE}]`)}) one_point,
           len(${lanes(`[{'route': 1, 'shape': 1, 'lon': NULL::DOUBLE, 'lat': 0.0::DOUBLE}, NULL]`)}) no_points`);
  assert.deepEqual(row, { sliced: true, in_table: 2, of_null: true, empty: 0, one_point: 0, no_points: 0 });
  assert.throws(() => runSQL(`SELECT ${lanes(points, "0.0, 4.0")}`), /reach_meters must be above 0/);
  assert.throws(() => runSQL(`SELECT ${lanes(points, "26.0, -1.0")}`), /simplify_meters 0 or more/);
  // The points of a route may come in several pieces.
  const [{ mixed }] = runSQL(`
    WITH p AS (SELECT r, n, {'route': r::INTEGER, 'shape': 1, 'lon': r * 0.00001::DOUBLE, 'lat': n * 0.0002::DOUBLE} point FROM range(3) a(r), range(50) b(n))
    SELECT ${lanes("(SELECT list(point ORDER BY r, n) FROM p)")} = ${lanes("(SELECT list(point ORDER BY n, r) FROM p)")} mixed`);
  assert.equal(mixed, true);
});

test("a wrong argument is an error of the query, not of the database", () => {
  const points = `[{'route': 1, 'shape': 1, 'lon': 0.0::DOUBLE, 'lat': 0.0::DOUBLE}, {'route': 1, 'shape': 1, 'lon': 0.0::DOUBLE, 'lat': 0.01::DOUBLE}]`;
  assert.throws(
    () => runSQL(`SELECT gtfs_lay_out_lanes(${points}, reach, 4.0) FROM (VALUES (26.0::DOUBLE), (-1.0)) t(reach)`),
    (error) => /Invalid Input Error/.test(error.message) && !/INTERNAL|invalidated/.test(error.message),
  );
  // TRY takes the errors a function is known to have. DuckDB closes the database after any other.
  const rows = runSQL(`
    CREATE TABLE args AS SELECT * FROM (VALUES (1, 26.0::DOUBLE), (2, -1.0), (3, 0.0), (4, 1000.0)) t(id, reach);
    SELECT id, TRY(gtfs_lay_out_lanes(${points}, reach, 4.0)) IS NULL failed FROM args ORDER BY id`);
  assert.deepEqual(rows.map((r) => r.failed), [false, true, true, false]);
});

test("points that are far away cost no memory and leave the other lanes alone", () => {
  const [west, street] = [-87.62, line([0, 0], [0, 2000], 40)];
  const meters = 111320 * Math.cos((41.88 * Math.PI) / 180);
  const lost = [(0 - west) * meters, -41.88 * 111320];
  const alone = lanesOf({ A: street, B: street.map(([x, y]) => [x + 5, y]) }, 41.88, west);
  const { A, B } = lanesOf(
    { A: [...street.slice(0, 20), lost, lost, ...street.slice(20)], B: street.map(([x, y]) => [x + 5, y]) },
    41.88,
    west,
  );
  assert.deepEqual([A, B].map((rows) => rows.map(place)), [alone.A, alone.B].map((rows) => rows.map(place)));
  // A long way on purpose, such as a night train without stops, is a straight line.
  const night = [...street, [900000, 2000], [900000, 4000]];
  const { N } = lanesOf({ N: night, B: street }, 41.88, west);
  assert.ok(N.length < 40, `${N.length} vertices`);
  assert.ok(Math.abs(N.at(-1).x - 900000) < 5 && Math.abs(N.at(-1).y - 4000) < 5, JSON.stringify(N.at(-1)));
});

test("stray points close to each other are left out too, also at the ends of a line", () => {
  const west = -87.62;
  const meters = 111320 * Math.cos((41.88 * Math.PI) / 180);
  const street = line([0, 0], [0, 2000], 40);
  const lost = [[-west * meters, -41.88 * 111320], [-west * meters + 100, -41.88 * 111320]];
  const alone = lanesOf({ A: street }, 41.88, west).A.map(place);
  for (const points of [
    [...lost, ...street],
    [...street, ...lost],
    [...street.slice(0, 20), ...lost, ...street.slice(20)],
  ])
    assert.deepEqual(lanesOf({ A: points }, 41.88, west).A.map(place), alone);
});

test("an island or a port that is far away is not a stray point", () => {
  const west = -87.62;
  const harbour = line([0, 0], [500, 0], 10);
  const reach = (points) => Math.max(...lanesOf({ F: points }, 41.88, west).F.map((r) => r.x));
  for (const [points, east] of [
    [[...harbour, ...line([60000, 0], [60300, 0], 6), ...[...harbour].reverse()], 60300],
    [[...line([0, 0], [3000, 0], 60), ...line([900000, 0], [900400, 0], 8)], 900400],
    [[[0, 0], [60000, 0], [0, 0]], 60000],
  ])
    assert.ok(Math.abs(reach(points) - east) < 10, `${reach(points)}, not ${east}`);
});

test("a street before or after a crossing of more than 50 km is drawn", () => {
  const west = -87.62;
  const [from, to] = [line([-3000, 0], [0, 0], 60), line([80000, 0], [81000, 0], 20)];
  for (const [points, stops] of [
    // Straight on, to a street and to a port in the middle of another route's street.
    [[...from, ...to], [-3000, 0, 80000, 81000]],
    [[...from, [80000, 0]], [-3000, 0, 80000]],
    [[...from, [70000, 10000], [150000, 0], [230000, 0]], [-3000, 0, 70000, 150000, 230000]],
  ]) {
    const { F } = lanesOf({ F: points, S: line([80000, -2000], [80000, 2000], 40) }, 41.88, west);
    for (const stop of stops)
      assert.ok(F.some((r) => Math.abs(r.x - stop) < 60), `${stop} is not in ${F.map((r) => Math.round(r.x))}`);
  }
});

/** The vertices of routes given as meters east and north, laid out with the detail that buses have. */
const laidOut = (routes, where = "true") =>
  runSQL(`
    CREATE TABLE points AS SELECT list({'route': r, 'shape': 1, 'lon': x / 111320, 'lat': 0.01 + y / 111320} ORDER BY r, n) points
    FROM (VALUES ${Object.entries(routes).flatMap(([r, points]) => points.map(([x, y], n) => `(${r}, ${n}, ${x}, ${y})`))}) t(r, n, x, y);
    SELECT l.route r, l.lon * 111320 x, l.slot, l.band_count n FROM (SELECT unnest(gtfs_lay_out_lanes(points, 26.0, 4.0)) l FROM points) WHERE ${where}`);

test("a ferry is not on the street it starts from or passes over", () => {
  const ferry = [[0, 0], [60000, 0]];
  for (const bus of [line([-3000, 0], [3000, 0], 300), line([-2000, 0], [62000, 0], 3200)])
    assert.deepEqual(laidOut({ 1: bus, 2: ferry }).filter((v) => v.n !== 1), []);
});

test("a ferry that goes back and forth in a straight line gets to its last port each time", () => {
  const there = [0, 40, 60000, 60040, 120000, 120040].map((x) => [x, 0]);
  const rows = laidOut({ 1: [...there, ...[...there].reverse(), ...there] });
  // There, and from there back again, and at the end.
  assert.equal(rows.filter((v) => Math.abs(v.x - 120040) < 1).length, 3, JSON.stringify(rows));
});

test("a long straight street has no vertices between its ends", () => {
  assert.deepEqual(laidOut({ 1: line([0, 0], [49900, 0], 9980) }).map((v) => Math.round(v.x)), [0, 49900]);
});

test("a straight street of 200 km is one street, however many points it has", () => {
  // One of the routes is shorter, and the points of the others are at different places.
  const rows = runSQL(`
    CREATE TABLE points AS SELECT list({'route': r, 'shape': 1, 'lon': n * m / 111320, 'lat': 0.01} ORDER BY r, n) points
    FROM (VALUES (1, 25), (2, 40), (3, 25)) t(r, m), LATERAL (SELECT unnest(range(if(r = 3, 2000, 200000 // m + 1))) n);
    SELECT l.route r, l.lon * 111320 x, l.slot, l.band_count FROM (SELECT unnest(gtfs_lay_out_lanes(points, 26.0, 4.0)) l FROM points)`);
  for (const [route, end] of [[1, 200000], [2, 200000], [3, 49975]]) {
    const xs = rows.filter((v) => v.r === route).map((v) => v.x);
    assert.ok(Math.abs(Math.min(...xs)) < 5 && Math.abs(Math.max(...xs) - end) < 5, `${route}: ${xs.map(Math.round)}`);
  }
  assert.deepEqual([...new Set(rows.filter((v) => v.x > 60000).map((v) => v.band_count))], [2]);
});

test("a long straight route is drawn from end to end where another one comes and goes", () => {
  // Two straight streets of 105 km, 60 m apart, and a route that changes between them every 150 m.
  const rows = runSQL(`
    CREATE TABLE points AS SELECT list({'route': r::INTEGER, 'shape': 1, 'lon': x / 111320, 'lat': 0.01 + y / 111320} ORDER BY r, n) points FROM (
      SELECT r, n, n * 25 x, (r - 1) * 60 y FROM range(1, 3) t(r), range(4201) s(n)
      UNION ALL SELECT 3, n, n // 2 * 150 + n % 2 * 100, n // 2 % 2 * 60 FROM range(1400) s(n));
    SELECT l.route r, min(l.lon) * 111320 low, max(l.lon) * 111320 high, max(l.band_count) most
    FROM (SELECT unnest(gtfs_lay_out_lanes(points, 26.0, 4.0)) l FROM points) GROUP BY ALL ORDER BY r`);
  const ends = rows.map((v) => [v.r, Math.round(v.low), Math.round(v.high), v.most]);
  assert.deepEqual(ends, [[1, 0, 105000, 2], [2, 0, 105000, 2], [3, 0, 104950, 2]]);
});

test("a route that only goes back and forth over a meter is a line or nothing", () => {
  const [{ n }] = runSQL(`
    SELECT len(gtfs_lay_out_lanes(list({'route': 1, 'shape': 1, 'lon': n % 2 / 111320, 'lat': 0.01} ORDER BY n), 26.0, 4.0)) n FROM range(1000) t(n)`);
  assert.notEqual(n, 1);
});

for (const [name, x, y, count, off] of [
  // 600 laps of 1 km. Each lap could follow each of the ones before it.
  ["goes round the same way hundreds of times", "159 * cos(n * pi() / 20)", "159 * sin(n * pi() / 20)", 24000, "abs(sqrt(x ** 2 + y ** 2) - 159)"],
  ["steps to the side thousands of times", "(n // 2 + n % 2) * 100", "n // 2 % 2 * 10", 8000, "abs(y - 5)"],
  ["winds all the way", "n * 20", "30 * sin(n * 0.62)", 100000, "abs(y)"],
])
  test(`a route that ${name} takes no longer than others`, () => {
    const start = performance.now();
    const [row] = runSQL(`
      CREATE TABLE points AS SELECT list({'route': 1, 'shape': 1, 'lon': (${x}) / 111320, 'lat': (${y}) / 111320} ORDER BY n) points FROM range(${count}) t(n);
      SELECT count(*) n, max(${off}) meters_off
      FROM (SELECT l.lon * 111320 x, l.lat * 111320 y FROM (SELECT unnest(gtfs_lay_out_lanes(points, 26.0, 4.0)) l FROM points))`);
    assert.ok(row.n > 600 && row.meters_off < 45, JSON.stringify(row));
    // Less than a second. It is 12 or more if each step or lap looks at all the others.
    const seconds = (performance.now() - start) / 1000;
    assert.ok(seconds < 8, `${seconds.toFixed(1)} s`);
  });

test("a street with thousands of routes has a lane for each, in the order they come", () => {
  // All of them come along one street, and every second one turns off to the other side.
  const lanes = (routes) =>
    runSQL(`
      CREATE TABLE points AS SELECT list({'route': r::INTEGER, 'shape': 1, 'lon': p[1] / 111320, 'lat': p[2] / 111320} ORDER BY r, n) points
      FROM range(${routes}) t(r), range(3) s(n), LATERAL (SELECT [[0, 0], [1000, 0], [1000, if(r % 2 = 0, 300, -300)]][n + 1] p);
      SELECT l.route r, l.slot, l.bundle FROM (SELECT unnest(gtfs_lay_out_lanes(points, 26.0, 4.0)) l FROM points)
      WHERE l.vertex = 1 ORDER BY l.slot DESC`);
  const few = lanes(20);
  assert.ok(few.slice(0, 10).every(({ r }) => r % 2 === 0), JSON.stringify(few));
  const many = lanes(2100);
  assert.equal(many.length, 2100);
  many.forEach(({ r, slot, bundle }, i) => {
    assert.deepEqual([r, bundle], [i, 2100]);
    assert.ok(Math.abs(slot - (1049.5 - i)) < 1e-6, `${slot} for ${i}`);
  });
});

for (const [name, count, points] of [
  // At the start there are too many to order them by where they turn off.
  ["leave it one by one, to both sides", 600, "[[0, 0], [20 + r * 10, 0], [20 + r * 10, if(r % 2 = 0, -300, 300)]]"],
  // There are too many all along. The first one, which goes east, turns off, and the next one goes west.
  ["go both ways", 2100, "if(r = 0, [[0, 0], [1000, 0], [1000, 300]], if(r % 2 = 0, [[0, 0], [3000, 0]], [[3000, 0], [0, 0]]))"],
  ["go one way, but for the first one", 2100, "if(r = 0, [[1000, 300], [1000, 0], [0, 0]], if(r < 50, [[0, 0], [1000, 0], [1000, 300]], [[0, 0], [3000, 0]]))"],
])
  test(`routes do not change places on a street with too many of them that ${name}`, () => {
    const rows = runSQL(`
      CREATE TABLE points AS SELECT list({'route': r::INTEGER, 'shape': 1, 'lon': p[1] / 111320, 'lat': p[2] / 111320} ORDER BY r, n) points
      FROM (SELECT r, unnest(${points}) p, generate_subscripts(${points}, 1) n FROM range(${count}) t(r));
      SELECT l.route r, l.lon * 111320 x, l.lat * 111320 y, l.slot, l.band_count FROM (SELECT unnest(gtfs_lay_out_lanes(points, 26.0, 4.0)) l FROM points)`);
    assert.equal(new Set(rows.map((v) => v.r)).size, count);
    // The first one is on the left of all others.
    assert.ok(Math.max(...rows.filter((v) => !v.r).map((v) => v.slot)) > count / 2 - 1, JSON.stringify(rows[0]));
    rows.slice(1).forEach((v, i) => {
      const before = rows[i];
      const meters = Math.hypot(v.x - before.x, v.y - before.y);
      if (v.r === before.r && meters > 0.01 && meters < 100)
        assert.ok(Math.abs(v.slot - before.slot) < 10, JSON.stringify([before, v]));
    });
  });

test("too many routes keep their order round corners, whichever way the streets there were first seen", () => {
  const stairs = [[0, 0], [1000, 0], [1000, 1000], [2000, 1000], [2000, 2000]];
  // Each street is that of a longer route, which goes the same way as the others on two of them.
  const across = [[[-4000, 0], [6000, 0]], [[1000, 6000], [1000, -4000]], [[-4000, 1000], [6000, 1000]], [[2000, 6000], [2000, -4000]]];
  const rows = laidOut({ ...across, ...Object.fromEntries(Array.from({ length: 2096 }, (_, i) => [i + 4, stairs])) }, "l.route IN (9, 2000)");
  const [left, right] = [9, 2000].map((r) => rows.filter((v) => v.r === r));
  assert.ok(left.length > 8 && left.length === right.length, `${left.length} and ${right.length}`);
  const sides = new Set(left.map((v, i) => Math.sign(v.slot - right[i].slot)));
  assert.equal(sides.size, 1);
});

test("too many routes keep their order beyond a stretch with fewer of them", () => {
  // 200 of them go all the way. The first one on the street before the stretch goes east, and the first after it west.
  const [before, after, all] = [[[0, 0], [1000, 0]], [[1800, 0], [3000, 0]], [[0, 0], [3000, 0]]];
  const route = (i) => (i === 1 ? [...after].reverse() : i < 1900 ? before : i < 3800 ? after : all);
  const rows = laidOut(Object.fromEntries(Array.from({ length: 4000 }, (_, i) => [i, route(i)])), "l.route IN (3800, 3999)");
  const [left, right] = [3800, 3999].map((r) => rows.filter((v) => v.r === r));
  const [from, to] = [0, -1].map((i) => left.at(i).slot - right.at(i).slot);
  assert.ok(Math.abs(from) > 50 && Math.sign(from) === Math.sign(to), `${from} and ${to}`);
});

test("no two vertices of a route are too close for a lane inside a turn", () => {
  // Slight bends about where the straight piece before a corner starts, 45 m from it. Each pair of routes has its
  // own street.
  const routes = {};
  for (const bend of [44, 45, 46, 47])
    for (const side of [4, 8, 12]) {
      const east = 3000 * Object.keys(routes).length;
      const A = path([east, 0], [east, 1000 - bend], [east + side, 1000], [east + 800, 1000]);
      routes[`${bend} ${side} A`] = A;
      routes[`${bend} ${side} B`] = [...A].reverse();
    }
  for (const [id, rows] of Object.entries(lanesOf(routes)))
    rows.slice(1).forEach((r, i) => {
      const leg = Math.hypot(r.x - rows[i].x, r.y - rows[i].y);
      assert.ok(leg < 0.01 || leg > 2.9, `${id}: ${leg.toFixed(2)} m, ${JSON.stringify([rows[i], r])}`);
    });
});

test("a street that crosses the 180th meridian is one street", () => {
  const list = (route, shift) =>
    Array.from({ length: 41 }, (_, i) => {
      const lon = 179.99 + i * 0.0005;
      return `{'route': ${route}, 'shape': 1, 'lon': ${lon > 180 && route === 1 ? lon - 360 : lon}::DOUBLE, 'lat': ${shift}::DOUBLE}`;
    });
  const rows = runSQL(`
    SELECT unnest(gtfs_lay_out_lanes([${[...list(1, 0), ...list(2, 0.00004)].join(",")}], 26.0, 4.0), recursive := true)`);
  assert.ok(rows.length < 10, `${rows.length} vertices`);
  assert.ok(rows.every((r) => r.band_count === 2 && Math.abs(r.lon - 180) < 0.011), JSON.stringify(rows));
});
