// The room's walls, raised from the outer edge of its floor.
//
// One set per room, laid out once from the floor alone: a wall on every
// straight run of the floor's outline, with small notches (where the
// walkable floor steps round a chair, a dresser or a door's recess) closed
// by the straight line across them, since the room's wall runs behind
// what stands there. Each wall gets a rectangle of the walls plate, sized
// for the tallest a wall may stand.
//
// The views paint them. A view paints only the walls whose room side faces
// its camera (the far walls of the shot); each texel of the plate keeps the
// view that shows it in most detail, as the floor does, so a wall seen edge
// on from one camera is painted by the camera that faces it. A wall is
// shown once some view has painted it, as tall as the picture shows it:
// to its top where the picture goes black above it, to the picture's edge
// where it runs out of the frame under a camera that stands above it, and
// at a fixed height where neither holds (a ceiling in view, a wall seen
// edge-on, a wall the artist left out so the camera could see the room).
//
// Pure geometry on room points (+Y down).

import simd

struct WallRun {
    /// Room points: along the wall's foot from start to end, then along
    /// its top from start to end, the same number of each.
    var points: [SIMD3<Float>]
    /// Each point's place in the walls plate, 0...1, top-left origin.
    var plate: [SIMD2<Float>]
    /// Triangles over `points`, facing the room.
    var triangles: [UInt32]
    /// The tallest the wall stands.
    var height: Float
}

enum RoomWalls {
    /// What a view needs: the camera, the background's placement and a way
    /// to ask whether a background pixel is painted.
    struct View {
        var rotation: [Float] // 9, row-major: view = R p + t
        var translation: SIMD3<Float>
        var projection: Float
        var origin: SIMD2<Float> // background pixel of the view axis
        var size: SIMD2<Int>
        /// A background pixel: 0 not painted, 1 painted pure black, 2
        /// painted with colour.
        var sample: (Int, Int) -> Int
    }

    /// Columns a wall's painting is measured at, along its length.
    static let columns = 7

    /// One wall of the room's layout, at its full laid out height.
    struct Wall {
        var start: SIMD3<Float>, end: SIMD3<Float>
        /// Into the room, in X and Z.
        var normal: SIMD3<Float>
        var height: Float
        var plate: SIMD4<Float>

        /// The full-height quad: bottom start, bottom end, top end, top start.
        var corners: [SIMD3<Float>] {
            let up = SIMD3<Float>(0, -height, 0)
            return [start, end, end + up, start + up]
        }

        /// The wall cut to its shown top: `tops` is its height at each of
        /// its columns (`RoomWalls.tops`), and the wall's ends take their
        /// nearest column's. The plate's top edge is the full wall's top.
        func shown(tops: [Float]) -> WallRun {
            var stations: [(t: Float, h: Float)] = [(0, tops[0])]
            if Set(tops).count > 1 {
                for (k, h) in tops.enumerated() { stations.append((RoomWalls.station(k), h)) }
            }
            stations.append((1, tops[tops.count - 1]))
            var points: [SIMD3<Float>] = [], places: [SIMD2<Float>] = []
            for top in [false, true] {
                for s in stations {
                    let h = top ? min(max(s.h, 0), height) : 0
                    points.append(start + (end - start) * s.t - [0, h, 0])
                    places.append([plate.x + plate.z * s.t, plate.y + plate.w * (1 - h / height)])
                }
            }
            let n = UInt32(stations.count)
            var triangles: [UInt32] = []
            for i in 0..<n - 1 { triangles += [i, i + 1, n + i + 1, i, n + i + 1, n + i] }
            return WallRun(points: points, plate: places, triangles: triangles, height: tops.max() ?? 0)
        }
    }

    /// How tall a wall stands when its painting does not show where it
    /// ends, in the game's units: about one and a half times a person, who
    /// measures 530 in every room measured. A constant: where a view looks
    /// along a wall the painting runs on into the ceiling and cannot tell
    /// the two apart, and measuring the figures live did not hold (models
    /// parked above a room read 1689, and a figure crawling lowered the
    /// ceiling while it crawled).
    static let ceiling: Float = 800

    /// The tallest a wall is laid out, measured and painted. A view from
    /// above shows where a wall ends (the picture is black past its top),
    /// and the walls of a large hall end well above `ceiling`: the
    /// museum's at about 1700, with what hangs on them above 800.
    static let tallest: Float = 2400

    /// One column of a wall in one view: how tall its painting runs,
    /// whether the picture shows that it ends there, and how far up the
    /// column stays inside the picture at all.
    struct Column {
        var height: Float
        var topped: Bool
        var frame: Float
    }

    /// Where column `k` stands along its wall, 0 at the start to 1 at the
    /// end. Just inside the ends: a corner sample often lands on the
    /// neighbouring wall's painting.
    static func station(_ k: Int) -> Float {
        0.05 + 0.9 * Float(k) / Float(columns - 1)
    }

    /// The room's walls, from its walkable floor, `tallest` tall.
    ///
    /// `whole` is the room's floor with the parts the game has closed off
    /// (a hidden room behind a wall not yet broken); `walkable` is what is
    /// shown. The outline and its notches are worked out on the whole
    /// floor, and the points only the hidden floor has are then taken out
    /// of it, which leaves a straight wall across the closed passage.
    /// Worked out on the shown floor alone, the room's hull changes with
    /// what is hidden and other walls move with it (the prop room's
    /// cabinet corner became one diagonal).
    static func layout(walkable: [SIMD3<Float>], whole: [SIMD3<Float>] = []) -> [Wall] {
        let all = whole.count > walkable.count ? whole : walkable
        guard var outer = FloorShape.loops(all).first, outer.count >= 3 else { return [] }
        var lo = all[0], hi = all[0]
        for p in all { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let extent = max(hi.x - lo.x, hi.z - lo.z, 1)
        outer = closingNotches(outer, extent: extent)
        if all.count != walkable.count {
            let shown = Set(walkable.map { SIMD2(Int32($0.x), Int32($0.z)) })
            let cut = outer.filter { shown.contains(SIMD2(Int32($0.x), Int32($0.z))) }
            if cut.count >= 3 { outer = cut }
        }
        // Counter-clockwise in X and Z, so the room lies left of each edge.
        if FloorShape.area(outer) < 0 { outer.reverse() }
        var walls: [Wall] = []
        for (a, b) in straightRuns(outer) {
            let d = b - a
            guard simd_length(SIMD2(d.x, d.z)) > extent * 0.02 else { continue }
            // Inward from the winding, not by probing (a probe can land
            // outside a narrow or L-shaped room and flip the wall).
            walls.append(Wall(start: a, end: b, normal: simd_normalize(SIMD3(-d.z, 0, d.x)),
                              height: tallest, plate: .zero))
        }
        // Plate rectangles: shelf packing at one scale for every wall, so
        // their texel density matches.
        let sizes = walls.map { SIMD2(simd_length(SIMD2($0.end.x - $0.start.x, $0.end.z - $0.start.z)), $0.height) }
        var scale: Float = 1 / max(sizes.map(\.x).max() ?? 1, tallest)
        var rects: [SIMD4<Float>] = []
        for _ in 0..<16 {
            rects = pack(sizes.map { $0 * scale })
            if !rects.isEmpty { break }
            scale *= 0.8
        }
        guard rects.count == walls.count else { return [] }
        for i in walls.indices { walls[i].plate = rects[i] }
        return walls
    }

    /// The outline with each small notch replaced by the straight edge
    /// across it: a pocket between the outline and its convex hull (ended
    /// by any outline point on the hull, corner or not) whose
    /// depth is under a fifth of the room and which is narrower than the
    /// outline on either side of it (the floor dented round a chair, with
    /// the wall running on past it). The stretch of wall between two door
    /// recesses is also such a pocket, but wider than the recesses either
    /// side, so it keeps its walls and the doors their recesses. Large
    /// pockets (an L-shaped room) keep their walls too.
    static func closingNotches(_ loop: [SIMD3<Float>], extent: Float) -> [SIMD3<Float>] {
        let n = loop.count
        guard n >= 4 else { return loop }
        let corners = Set(FloorShape.hullIndices(loop))
        let hullOrder = (0..<n).filter { corners.contains($0) }
        guard hullOrder.count >= 3 else { return loop }
        // Outline points that lie on a hull edge without being a corner of
        // it (the wall line either side of a dent) end a pocket too. Left
        // out, a dent in the middle of a long straight wall is measured
        // with the whole wall as its width, looks wide and shallow, and
        // keeps the walls round what stands in it (the parrot room's
        // chairs: a dent 668 wide and 310 deep on a wall 1579 long).
        var hull = corners
        let near = max(extent * 0.005, 4)
        for (k, a) in hullOrder.enumerated() {
            let b = hullOrder[(k + 1) % hullOrder.count]
            let span = (b - a + n) % n
            guard span >= 2 else { continue }
            let pa = SIMD2(loop[a].x, loop[a].z), pb = SIMD2(loop[b].x, loop[b].z)
            let d = pb - pa, length = simd_length(d)
            guard length > 1e-3 else { continue }
            for s in 1..<span {
                let q = loop[(a + s) % n]
                let r: SIMD2<Float> = SIMD2(q.x, q.z) - pa
                let cross: Float = r.x * d.y - r.y * d.x
                if abs(cross) / length < near { hull.insert((a + s) % n) }
            }
        }
        let order = (0..<n).filter { hull.contains($0) }
        var dropped = Set<Int>()
        for (k, a) in order.enumerated() {
            let b = order[(k + 1) % order.count]
            let span = (b - a + n) % n
            guard span >= 2 else { continue }
            let pa = SIMD2(loop[a].x, loop[a].z), pb = SIMD2(loop[b].x, loop[b].z)
            let d = pb - pa, length = simd_length(d)
            guard length > 1e-3 else { continue }
            var depth: Float = 0
            for s in 1..<span {
                let q = loop[(a + s) % n]
                let r: SIMD2<Float> = SIMD2(q.x, q.z) - pa
                let cross: Float = r.x * d.y - r.y * d.x
                depth = max(depth, abs(cross) / length)
            }
            let before = simd_distance(SIMD2(loop[(a + n - 1) % n].x, loop[(a + n - 1) % n].z), pa)
            let after = simd_distance(pb, SIMD2(loop[(b + 1) % n].x, loop[(b + 1) % n].z))
            // Narrower than the outline either side, or as deep as about a
            // third of its width (a chair's dent); the wall between two
            // door recesses is wide and shallow, and keeps its walls.
            let small = depth < extent * 0.2 && (length < min(before, after) || depth > length * 0.3)
            // A larger dent is the room's own shape (an L, a stepped
            // wall) unless it is a pocket about as deep as it is wide:
            // something standing out from a corner. The apartment's
            // rocking chair and bookcase made one 517 wide and 497 deep
            // in a room 1761 across, and its walls stood in front of the
            // bookcase and the door. Of the 14 dents past a fifth of
            // their room in 33 rooms, the others under three tenths were
            // all under 0.7 as deep as wide.
            let pocket = depth < extent * 0.3 && depth > length * 0.8
            if small || pocket {
                for s in 1..<span { dropped.insert((a + s) % n) }
            }
        }
        let closed = (0..<n).filter { !dropped.contains($0) }.map { loop[$0] }
        return closed.count >= 3 ? closed : loop
    }

    /// Whether this view paints the wall (its camera stands on the room's
    /// side of it), and how tall its painting runs at each of the wall's
    /// columns; nil when the view does not face it. `floor` is the room's
    /// shown floor, as triangles.
    ///
    /// Pure black at the top of a column is not wall: a picture is tiled
    /// edge to edge, and outside the room its tiles are opaque black, so a
    /// wall whose place in the picture is that surround would stand as a
    /// black slab. That black is also what says where the wall ends: a
    /// column with a fair run of it above its painting is `topped`, and
    /// stands as tall as it is painted.
    ///
    /// A column that runs out of the picture in colour has no top to
    /// show. It still stands as tall as it is painted when four things
    /// hold, and is held to `ceiling` when any does not:
    ///
    /// - The camera stands above that height. A ceiling is only ever seen
    ///   from below, so nothing the picture shows under the camera's own
    ///   height can be one (the security office's camera stands at 550
    ///   and its columns read 1500 of ceiling tiles; the museum's stand
    ///   at 2000 to 4000 and theirs are wall to the frame).
    /// - The line of sight past the column does not come down on the
    ///   room's own floor. A wall that would hide floor from the camera
    ///   is one the artist left out, as every near wall is, and what the
    ///   picture shows in its place is the room beyond it (the doorway
    ///   walls at the foot of the museum's pit room read 2200 of pit and
    ///   far wall). The column stands only as tall as stays clear.
    /// - It leaves the picture before `tallest`. Colour all the way up
    ///   with no top and no frame is scenery behind the room (the fire
    ///   escape's rails read 2400 of the building's bricks).
    /// - The view sees it at better than about 1 in 7. Under that its
    ///   painting is the picture dragged up the wall: harmless at
    ///   `ceiling`, a tall smear at 2000 (the three tallest walls seen
    ///   between 1 in 12 and 1 in 7 were a lobby wall of streaks at 1980,
    ///   a pillar's side at 1908 and a bench blurred up a wall at 1320).
    ///
    /// A column the view sees nearly edge-on (under about 1 in 12) is held
    /// to `ceiling` whatever it reads: its painting is the picture dragged
    /// along the wall, and black in that says nothing about the wall's top
    /// (the museum's long wall beside the camera read 2148, all streaks;
    /// at 0.04 against 0.10 and up for every wall whose painting was a
    /// wall's).
    static func paintedColumns(_ wall: Wall, view: View, floor: [SIMD3<Float>]) -> [Column]? {
        let camera = cameraPosition(view)
        let middle = (wall.start + wall.end) / 2
        let toCamera = SIMD3(camera.x - middle.x, 0, camera.z - middle.z)
        guard simd_dot(toCamera, wall.normal) > 0 else { return nil }
        let step = max(wall.height / 200, 1)
        let cameraHeight = -camera.y
        return (0..<columns).map { k in
            let base = wall.start + (wall.end - wall.start) * station(k)
            var h: Float = 0
            while h < wall.height, sample(base - [0, h + step, 0], view) != 0 { h += step }
            let reached = h
            while h > 0, sample(base - [0, h, 0], view) == 1 { h -= step }
            h = min(max(h, 0), wall.height)
            // One dark pixel where the column leaves the picture is not a
            // top: the black must run a fifth of a figure's height.
            let ray = camera - base
            let facing = simd_dot(ray, wall.normal) / max(simd_length(ray), 1)
            if reached - h >= 100, facing > 0.08 { return Column(height: h, topped: true, frame: reached) }
            var height = min(h, ceiling)
            if h > ceiling, facing > 0.15, reached < wall.height - step, cameraHeight > ceiling {
                let clear = clearHeight(base: base, normal: wall.normal, camera: camera, floor: floor)
                height = max(height, min(h, cameraHeight, clear))
            }
            return Column(height: height, topped: false, frame: reached)
        }
    }

    /// How far up a wall standing at `base` a camera above it sees without
    /// its line of sight coming down on the room's floor past the wall.
    ///
    /// Seen from above, that line runs on from the wall's foot straight
    /// away from the camera, and a point `y` up the wall hides the floor
    /// `d` along it, where y = cameraHeight * d / (distance + d). So the
    /// first floor the line crosses gives the height. Floor within 100
    /// units behind the wall does not count: a wall drawn across a closed
    /// notch has that much floor behind it by construction.
    static func clearHeight(base: SIMD3<Float>, normal: SIMD3<Float>, camera: SIMD3<Float>,
                            floor: [SIMD3<Float>]) -> Float {
        let away = SIMD2(base.x - camera.x, base.z - camera.z)
        let distance = simd_length(away)
        guard distance > 1 else { return 0 }
        let u = away / distance
        let through = -(u.x * normal.x + u.y * normal.z)
        guard through > 1e-3 else { return .infinity }
        let nearest = 100 / through
        let o = SIMD2(base.x, base.z)
        var first = Float.infinity
        var i = 0
        while i + 2 < floor.count {
            // The stretch of the line inside this triangle, clipped edge by edge.
            let p = [SIMD2(floor[i].x, floor[i].z), SIMD2(floor[i + 1].x, floor[i + 1].z),
                     SIMD2(floor[i + 2].x, floor[i + 2].z)]
            i += 3
            let turn = (p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x)
            guard abs(turn) > 1e-3 else { continue }
            var from = nearest, to = first
            for e in 0..<3 {
                let a = p[e], b = p[(e + 1) % 3]
                // Inside is where side >= 0 (for either winding, by `turn`'s sign).
                let sign: Float = turn > 0 ? 1 : -1
                let edge = b - a
                let at = sign * (edge.x * (o.y - a.y) - edge.y * (o.x - a.x))
                let along = sign * (edge.x * u.y - edge.y * u.x)
                if abs(along) < 1e-6 {
                    if at < 0 { from = .infinity }
                } else if along > 0 {
                    from = max(from, -at / along)
                } else {
                    to = min(to, -at / along)
                }
            }
            if from < to { first = from }
        }
        guard first.isFinite else { return .infinity }
        return -camera.y * first / (distance + first)
    }

    /// A wall's top at each of its columns: its shown height, cut where
    /// the picture ends (`frames`, the furthest up any view kept the
    /// column inside its picture), but never below `ceiling`. Past the
    /// frame there is no painting, and a wall standing there shows dark.
    static func tops(height: Float, frames: [Float]) -> [Float] {
        frames.map { max(min(height, $0), min(height, ceiling)) }
    }

    /// A column's height over every view: the tallest painting that showed
    /// its own end, or failing that the tallest that did not.
    static func columnHeight(topped: Float, open: Float) -> Float {
        topped > 0 ? topped : open
    }

    /// The height a wall is shown at, from its columns' tallest paintings
    /// over every view: the third tallest column, so a wall stands as tall
    /// as a fair part of it is painted, not as tall as one stray column.
    static func shownHeight(_ columns: [Float]) -> Float {
        columns.sorted(by: >)[min(2, columns.count - 1)]
    }

    /// Consecutive edges that keep one direction (within about 3 degrees)
    /// merge into one straight run.
    static func straightRuns(_ loop: [SIMD3<Float>]) -> [(SIMD3<Float>, SIMD3<Float>)] {
        var corners: [SIMD3<Float>] = []
        let n = loop.count
        for i in 0..<n {
            let prev = loop[(i + n - 1) % n], p = loop[i], next = loop[(i + 1) % n]
            let d0 = SIMD2(p.x - prev.x, p.z - prev.z), d1 = SIMD2(next.x - p.x, next.z - p.z)
            guard simd_length(d0) > 1e-3, simd_length(d1) > 1e-3 else { continue }
            if simd_dot(simd_normalize(d0), simd_normalize(d1)) < 0.9986 { corners.append(p) }
        }
        guard corners.count >= 2 else { return [] }
        return corners.indices.map { (corners[$0], corners[($0 + 1) % corners.count]) }
    }

    static func cameraPosition(_ v: View) -> SIMD3<Float> {
        let r = v.rotation, t = v.translation
        // p = R^T (0 - t)
        return SIMD3(-(r[0] * t.x + r[3] * t.y + r[6] * t.z),
                     -(r[1] * t.x + r[4] * t.y + r[7] * t.z),
                     -(r[2] * t.x + r[5] * t.y + r[8] * t.z))
    }

    static func sample(_ p: SIMD3<Float>, _ v: View) -> Int {
        let r = v.rotation
        let q = SIMD3(r[0] * p.x + r[1] * p.y + r[2] * p.z,
                      r[3] * p.x + r[4] * p.y + r[5] * p.z,
                      r[6] * p.x + r[7] * p.y + r[8] * p.z) + v.translation
        guard q.z > 1 else { return 0 }
        let x = Int((v.origin.x + q.x * v.projection / q.z).rounded(.down))
        let y = Int((v.origin.y + q.y * v.projection / q.z).rounded(.down))
        guard x >= 0, y >= 0, x < v.size.x, y < v.size.y else { return 0 }
        return v.sample(x, y)
    }

    /// Rows of rectangles in the unit square, with a small gap; empty when
    /// they do not fit.
    static func pack(_ sizes: [SIMD2<Float>]) -> [SIMD4<Float>] {
        let gap: Float = 4.0 / 2048
        var rects = [SIMD4<Float>](repeating: .zero, count: sizes.count)
        var x: Float = gap, y: Float = gap, row: Float = 0
        for i in sizes.indices.sorted(by: { sizes[$0].y > sizes[$1].y }) {
            let s = sizes[i]
            if x + s.x + gap > 1 { x = gap; y += row + gap; row = 0 }
            guard x + s.x + gap <= 1, y + s.y + gap <= 1 else { return [] }
            rects[i] = SIMD4(x, y, s.x, s.y)
            x += s.x + gap
            row = max(row, s.y)
        }
        return rects
    }
}
