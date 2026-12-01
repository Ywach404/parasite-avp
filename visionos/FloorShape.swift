// The room's floor as the diorama shows it: the game's walkable floor with
// its holes filled. The holes are where something stands (a desk, a chair,
// a fallen rack); the walkable floor stops at them, but the room's floor
// runs on underneath, so the diorama fills each hole and lays its painting
// flat there. Nothing is added past the room's outer edge.
//
// One function, used by both the floor mesh (Diorama) and the floor bake
// (PictureLayers), so the two can never disagree about where floor is.
// Pure geometry on room points (+Y down); no RealityKit, no game state.

import simd

enum FloorShape {
    /// The walkable triangles plus a fill for every hole inside the outer
    /// edge, as a flat list of triangle corners.
    static func filled(_ corners: [SIMD3<Float>]) -> [SIMD3<Float>] {
        let loops = loops(corners)
        guard let outer = loops.first else { return corners }
        var out = corners
        for hole in loops.dropFirst() where contains(outer, centroid(hole)) {
            out += triangulate(hole)
        }
        // Notches: what stands against a wall (a dresser, a rack) cuts into
        // the outer edge instead of leaving a hole. Fill the pockets between
        // the outer edge and its convex hull.
        for pocket in pockets(outer) {
            out += triangulate(pocket)
        }
        return out
    }

    /// The regions between a loop and its convex hull in X and Z: for each
    /// hull edge that skips loop points, the skipped chain closed by it.
    static func pockets(_ loop: [SIMD3<Float>]) -> [[SIMD3<Float>]] {
        let n = loop.count
        guard n >= 4 else { return [] }
        let hull = Set(hullIndices(loop))
        let order = (0..<n).filter { hull.contains($0) }
        guard order.count >= 3 else { return [] }
        var pockets: [[SIMD3<Float>]] = []
        for (k, a) in order.enumerated() {
            let b = order[(k + 1) % order.count]
            let span = (b - a + n) % n
            guard span >= 2 else { continue }
            pockets.append((0...span).map { loop[(a + $0) % n] })
        }
        return pockets
    }

    /// Indices of the convex hull's corners (monotone chain in X and Z).
    static func hullIndices(_ loop: [SIMD3<Float>]) -> [Int] {
        let idx = loop.indices.sorted { (loop[$0].x, loop[$0].z) < (loop[$1].x, loop[$1].z) }
        func turn(_ o: Int, _ a: Int, _ b: Int) -> Float { cross(loop[o], loop[a], loop[b]) }
        var lower: [Int] = [], upper: [Int] = []
        for i in idx {
            while lower.count >= 2 && turn(lower[lower.count - 2], lower[lower.count - 1], i) <= 0 { lower.removeLast() }
            lower.append(i)
        }
        for i in idx.reversed() {
            while upper.count >= 2 && turn(upper[upper.count - 2], upper[upper.count - 1], i) <= 0 { upper.removeLast() }
            upper.append(i)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// The walkable floor's boundary loops (edges only one triangle uses),
    /// each a ring of room points, largest area in X and Z first: the outer
    /// edge of the room, then any holes in it (where furniture stands).
    /// Edges are matched by X and Z only (floor regions at different
    /// heights still share their edges) and without direction (the game's
    /// winding is not consistent); chains that do not close are dropped.
    static func loops(_ corners: [SIMD3<Float>]) -> [[SIMD3<Float>]] {
        func key(_ p: SIMD3<Float>) -> SIMD2<Int32> { SIMD2(Int32(p.x.rounded()), Int32(p.z.rounded())) }
        struct Edge: Hashable { var a: SIMD2<Int32>, b: SIMD2<Int32> }
        func undirected(_ a: SIMD2<Int32>, _ b: SIMD2<Int32>) -> Edge {
            (a.x, a.y) < (b.x, b.y) ? Edge(a: a, b: b) : Edge(a: b, b: a)
        }
        var point: [SIMD2<Int32>: SIMD3<Float>] = [:]
        var uses: [Edge: Int] = [:]
        for i in stride(from: 0, to: corners.count - 2, by: 3) {
            let k = (0..<3).map { key(corners[i + $0]) }
            for j in 0..<3 where point[k[j]] == nil { point[k[j]] = corners[i + j] }
            for j in 0..<3 where k[j] != k[(j + 1) % 3] {
                uses[undirected(k[j], k[(j + 1) % 3]), default: 0] += 1
            }
        }
        var neighbours: [SIMD2<Int32>: [SIMD2<Int32>]] = [:]
        var open = Set<Edge>()
        for (edge, count) in uses where count == 1 {
            neighbours[edge.a, default: []].append(edge.b)
            neighbours[edge.b, default: []].append(edge.a)
            open.insert(edge)
        }
        var loops: [[SIMD3<Float>]] = []
        while let first = open.first {
            open.remove(first)
            let start = first.a
            var chain = [start]
            var at = first.b
            var closed = false
            while true {
                if at == start { closed = true; break }
                chain.append(at)
                guard let next = neighbours[at]?.first(where: { open.contains(undirected(at, $0)) }) else { break }
                open.remove(undirected(at, next))
                at = next
            }
            if closed && chain.count >= 3 { loops.append(chain.compactMap { point[$0] }) }
        }
        return loops.sorted { abs(area($0)) > abs(area($1)) }
    }

    /// Signed area of a loop in X and Z.
    static func area(_ loop: [SIMD3<Float>]) -> Float {
        var a: Float = 0
        for i in loop.indices {
            let p = loop[i], q = loop[(i + 1) % loop.count]
            a += p.x * q.z - q.x * p.z
        }
        return a / 2
    }

    static func centroid(_ loop: [SIMD3<Float>]) -> SIMD3<Float> {
        loop.reduce(SIMD3<Float>(), +) / Float(max(loop.count, 1))
    }

    /// Whether a point lies inside a loop, in X and Z (even-odd rule).
    static func contains(_ loop: [SIMD3<Float>], _ p: SIMD3<Float>) -> Bool {
        var inside = false
        var j = loop.count - 1
        for i in loop.indices {
            let a = loop[i], b = loop[j]
            if (a.z > p.z) != (b.z > p.z),
               p.x < (b.x - a.x) * (p.z - a.z) / (b.z - a.z) + a.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// Ear clipping in X and Z; each corner keeps its own height.
    static func triangulate(_ loop: [SIMD3<Float>]) -> [SIMD3<Float>] {
        var ring = loop
        // Drop repeated points.
        ring = ring.enumerated().filter { i, p in simd_distance(p, ring[(i + 1) % ring.count]) > 1e-3 }.map(\.1)
        guard ring.count >= 3 else { return [] }
        if area(ring) < 0 { ring.reverse() } // counter-clockwise in X, Z
        var out: [SIMD3<Float>] = []
        var guardCount = ring.count * ring.count
        while ring.count > 3 && guardCount > 0 {
            guardCount -= 1
            var clipped = false
            for i in ring.indices {
                let a = ring[(i + ring.count - 1) % ring.count], b = ring[i], c = ring[(i + 1) % ring.count]
                guard cross(a, b, c) > 1e-6 else { continue } // reflex or flat
                let blocked = ring.indices.contains { k in
                    let p = ring[k]
                    return p != a && p != b && p != c && strictlyInside(p, a, b, c)
                }
                guard !blocked else { continue }
                out += [a, b, c]
                ring.remove(at: i)
                clipped = true
                break
            }
            if !clipped { break } // a malformed loop: fill what was clipped
        }
        if ring.count == 3 { out += ring }
        return out
    }

    /// Twice the signed area of a, b, c in X and Z.
    private static func cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Float {
        (b.x - a.x) * (c.z - a.z) - (b.z - a.z) * (c.x - a.x)
    }

    /// Inside, not on an edge: a point on a diagonal does not block an ear.
    private static func strictlyInside(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Bool {
        cross(a, b, p) > 1e-6 && cross(b, c, p) > 1e-6 && cross(c, a, p) > 1e-6
    }
}
