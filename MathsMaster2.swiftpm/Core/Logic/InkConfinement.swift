import Foundation

/// Keeping ink on the page (notebook fixes): the editor draws all pages on one canvas, so
/// nothing but this logic stops a stroke from leaving a page. The pure parts live here so they can
/// be unit-tested: which page a touch lands on, and how a polyline is cut at a page edge.

extension Rect {
    func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px <= maxX && py >= y && py <= maxY
    }

    func intersects(_ other: Rect) -> Bool {
        other.x <= maxX && other.maxX >= x && other.y <= maxY && other.maxY >= y
    }

    func contains(_ other: Rect) -> Bool {
        other.x >= x && other.maxX <= maxX && other.y >= y && other.maxY <= maxY
    }
}

extension PageStackLayout {
    /// The page whose rectangle contains the point (stack coordinates), nil in a gap, a margin
    /// or past the ends. Pencil strokes may only start where this isn't nil.
    func pageIndex(containingX x: Double, y: Double) -> Int? {
        guard let i = pageIndex(forY: y), frames[i].contains(x: x, y: y) else { return nil }
        return i
    }
}

/// Cuts a polyline at the edges of a rectangle.
enum PolylineClipper {
    /// A point on the input polyline: between `index` and `index + 1`, `t` of the way (0 = the
    /// input point `index` itself). Callers interpolate pressure, size and so on with it.
    struct Sample: Equatable {
        var index: Int
        var t: Double
        var x: Double
        var y: Double
    }

    /// The parts of the polyline inside `rect` (edges included). Each run is connected; where the
    /// line leaves the rectangle the run ends exactly on the edge, and a line that comes back in
    /// starts a new run on the edge. A polyline with one point gives one run if it's inside.
    static func clip(_ points: [(x: Double, y: Double)], to rect: Rect) -> [[Sample]] {
        guard !points.isEmpty else { return [] }
        if points.count == 1 {
            let p = points[0]
            return rect.contains(x: p.x, y: p.y) ? [[Sample(index: 0, t: 0, x: p.x, y: p.y)]] : []
        }
        var runs: [[Sample]] = []
        var run: [Sample] = []
        /// True when the last sample of `run` is the input point at the start of the next segment.
        var continuing = false

        func finish() {
            if run.count > 1 { runs.append(run) }
            run = []
            continuing = false
        }

        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            guard let (t0, t1) = clipSegment(a, b, to: rect) else {
                finish()
                continue
            }
            func sample(_ t: Double) -> Sample {
                if t >= 1 { return Sample(index: i + 1, t: 0, x: b.x, y: b.y) }
                if t <= 0 { return Sample(index: i, t: 0, x: a.x, y: a.y) }
                return Sample(index: i, t: t, x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            if !(continuing && t0 <= 0) {
                finish()
                run.append(sample(t0))
            }
            run.append(sample(t1))
            continuing = t1 >= 1
            if !continuing { finish() }
        }
        finish()
        // A line that only grazes an edge or a corner has no length: drop it.
        return runs.filter { run in
            guard let first = run.first else { return false }
            return run.contains { $0.x != first.x || $0.y != first.y }
        }
    }

    /// Liang–Barsky: the part of segment a→b inside the rectangle, as parameters 0…1.
    private static func clipSegment(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double), to rect: Rect) -> (Double, Double)? {
        var t0 = 0.0
        var t1 = 1.0
        let dx = b.x - a.x
        let dy = b.y - a.y
        let checks: [(p: Double, q: Double)] = [
            (-dx, a.x - rect.x), (dx, rect.maxX - a.x),
            (-dy, a.y - rect.y), (dy, rect.maxY - a.y),
        ]
        for (p, q) in checks {
            if p == 0 {
                if q < 0 { return nil }
            } else {
                let r = q / p
                if p < 0 {
                    if r > t1 { return nil }
                    t0 = max(t0, r)
                } else {
                    if r < t0 { return nil }
                    t1 = min(t1, r)
                }
            }
        }
        return t0 <= t1 ? (t0, t1) : nil
    }

    static func length(of points: [(x: Double, y: Double)]) -> Double {
        guard points.count > 1 else { return 0 }
        var total = 0.0
        for i in 1..<points.count {
            let dx = points[i].x - points[i - 1].x
            let dy = points[i].y - points[i - 1].y
            total += (dx * dx + dy * dy).squareRoot()
        }
        return total
    }
}
