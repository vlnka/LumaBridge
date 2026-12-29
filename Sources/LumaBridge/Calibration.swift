import Foundation

struct CurvePoint: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
}

struct BrightnessOutput: Equatable, Sendable {
    let hardware: Double
    let gammaScale: Double
}

final class CalibrationCurve: Codable, Equatable, Sendable {
    static let minGamma = 0.15
    private static let minY = -0.85

    static let defaultPerceptual = CalibrationCurve(points: [
        .init(x: 0, y: 0),
        .init(x: 0.25, y: pow(0.25, 1.8)),
        .init(x: 0.5, y: pow(0.5, 1.8)),
        .init(x: 0.75, y: pow(0.75, 1.8)),
        .init(x: 1, y: 1)
    ])

    let points: [CurvePoint]
    private let slopes: [Slopes]
    private let quarters: Bool

    convenience init(points: [CurvePoint]) {
        self.init(validatedPoints: Self.isValid(points) ? points : Self.normalized(points))
    }

    private init(validatedPoints: [CurvePoint]) {
        points = validatedPoints
        slopes = Self.computeSlopes(validatedPoints)
        quarters = points.count == 5 && points[1].x == 0.25 && points[2].x == 0.5 && points[3].x == 0.75
    }

    private enum CodingKeys: String, CodingKey { case points }

    convenience init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let points = try container.decode([CurvePoint].self, forKey: .points)
        guard Self.isValid(points) else {
            throw DecodingError.dataCorruptedError(
                forKey: .points, in: container,
                debugDescription: "Expected strictly increasing x from 0 to 1 and nondecreasing y in -0.85...1."
            )
        }
        self.init(validatedPoints: points)
    }

    static func == (lhs: CalibrationCurve, rhs: CalibrationCurve) -> Bool { lhs === rhs || lhs.points == rhs.points }

    func evaluate(at master: Double) -> Double {
        guard master > 0 else { return points[0].y }
        if master >= 1 { return points[points.count - 1].y }
        let start: Int
        if quarters {
            start = Int(master * 4)
        } else if slopes.isEmpty {
            let first = points[0].y, last = points[1].y
            return min(last, first.addingProduct(master, last - first))
        } else {
            let end = firstIndex { $0.x < master }
            if points[end].x == master { return points[end].y }
            start = end - 1
        }
        let lower = points[start], upper = points[start + 1]
        return slopes[start].value(at: master, from: lower, to: upper)
    }

    /// In an interior plateau, use its left edge. Endpoint targets still map to 0 or 1.
    func invert(targetY: Double) -> Double {
        let first = points[0].y
        if targetY.isNaN || targetY <= first { return 0 }
        if targetY >= points[points.count - 1].y { return 1 }
        if slopes.isEmpty { return (targetY - first) / (points[1].y - first) }
        let end = firstIndex { $0.y < targetY }
        let upper = points[end]
        if upper.y == targetY { return upper.x }
        return slopes[end - 1].inverse(targetY, from: points[end - 1], to: upper)
    }

    func output(for master: Double, supportsHardware: Bool) -> BrightnessOutput {
        Self.output(at: evaluate(at: master), supportsHardware: supportsHardware)
    }

    static func output(at y: Double, supportsHardware: Bool) -> BrightnessOutput {
        if supportsHardware {
            return y >= 0
                ? BrightnessOutput(hardware: min(1, y), gammaScale: 1)
                : BrightnessOutput(hardware: 0, gammaScale: max(Self.minGamma, 1 + y))
        }
        let gamma = Self.minGamma + (1 - Self.minGamma) * max(0, y)
        return BrightnessOutput(hardware: 0, gammaScale: min(1, gamma))
    }

    private func firstIndex(_ isBelow: (CurvePoint) -> Bool) -> Int {
        var lo = 1
        var hi = points.count - 1
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            if isBelow(points[mid]) { lo = mid &+ 1 } else { hi = mid }
        }
        return lo
    }

    private static func isValid(_ points: [CurvePoint]) -> Bool {
        guard points.count >= 2, points.first?.x == 0, points.last?.x == 1 else { return false }
        var previous = CurvePoint(x: -.infinity, y: minY)
        for point in points {
            guard point.x > previous.x, point.y >= previous.y, point.y <= 1 else { return false }
            previous = point
        }
        return true
    }

    private static func normalized(_ points: [CurvePoint]) -> [CurvePoint] {
        if points.isEmpty { return [.init(x: 0, y: 0), .init(x: 1, y: 1)] }
        var result: [CurvePoint] = []
        result.reserveCapacity(points.count + 2)
        for point in points {
            result.append(.init(x: point.x.isNaN ? 0 : min(1, max(0, point.x)),
                                y: point.y.isNaN ? minY : min(1, max(minY, point.y))))
        }
        result.sort { $0.x < $1.x }
        var count = 0
        var previousY = minY
        for i in result.indices {
            let point = result[i]
            // Sorting is stable: only the last value at this x participates in the running maximum.
            if i + 1 < result.count, result[i + 1].x == point.x { continue }
            previousY = max(previousY, point.y)
            result[count] = .init(x: point.x, y: previousY)
            count += 1
        }
        result.removeSubrange(count...)
        if result[0].x > 0 { result.insert(.init(x: 0, y: result[0].y), at: 0) }
        let last = result[result.count - 1]
        if last.x < 1 { result.append(.init(x: 1, y: last.y)) }
        return result
    }

    private struct Slopes: Sendable {
        let a, b, p, q, center: Double

        init(_ start: Double, _ end: Double, _ lower: Double, _ upper: Double) {
            // The input is a rate or the negative of its deficit from 3.
            a = start.sign == .minus ? 3 + start : start
            p = start.sign == .minus ? -start : 3 - start
            b = end.sign == .minus ? 3 + end : end
            q = end.sign == .minus ? -end : 3 - end
            center = lower.addingProduct(upper - lower, 0.5.addingProduct(a - b, 0.125))
        }

        @inline(__always) func value(at x: Double, from lower: CurvePoint, to upper: CurvePoint) -> Double {
            let left = x - lower.x, right = upper.x - x
            let forward = left <= right
            let part = Half(a: forward ? a : b, q: forward ? q : p, gap: p + q)
            let sign = forward ? 1.0 : -1.0
            let rise = upper.y - lower.y
            let from = forward ? lower.y : upper.y
            let y = from.addingProduct(sign * rise, part.fraction(min(left, right) / (upper.x - lower.x)))
            // Join the two monotone halves at a common rounded boundary.
            return sign * min(sign * y, sign * center)
        }

        @inline(never)
        func inverse(_ y: Double, from lower: CurvePoint, to upper: CurvePoint) -> Double {
            let rise = upper.y - lower.y
            let lead = y - lower.y
            let part = Half(a: a, q: q, gap: p + q)
            var middle = part.midpoint - lead / rise
            if part.gap < 3 {
                // Compensate before normalizing a possibly subnormal rise.
                let scale = 0x1p512 as Double
                let a = lower.y * (scale * 0.5), b = upper.y * (scale * 0.5)
                let mean = a + b, hi = mean - a
                let error = (a - (mean - hi)) + (b - hi)
                let difference = self.a > 1.5 && self.b > 1.5 ? q - p : self.a - self.b
                middle = ((mean - y * scale) + error.addingProduct(rise * scale, difference * 0.125)) / (rise * scale)
            }
            let width = upper.x - lower.x
            let halfway = (lower.x + upper.x) * 0.5
            if middle < 0 {
                let t = Half(a: b, q: p, gap: p + q).inverse(upper.y - y, rise: rise, toMidpoint: -middle)
                return max(halfway, upper.x.addingProduct(-width, t))
            }
            let t = part.inverse(lead, rise: rise, toMidpoint: middle)
            return min(halfway, lower.x.addingProduct(width, t))
        }
    }

    // On the left half, write the Hermite cubic as t³ + t(1-t)[a + (q-a)t] if q >= a.
    // Otherwise use a*t(1-2t) + q*t² + (4-gap)*t³ on a quarter, reflecting
    // around the midpoint for the inner quarter. Each term then increases.
    private struct Half {
        let a: Double
        let q: Double
        let gap: Double
        var c: Double { 4 - gap }
        var centered: Self { .init(a: gap * 0.25, q: q, gap: gap) }
        var midpoint: Double { 0.125.addingProduct(a + q, 0.125) }

        @inline(__always) func fraction(_ t: Double) -> Double {
            if t <= 0.25 || gap >= 3 { return value(t) }
            return value(0.25) + (centered.value(0.25) - centered.value(0.5 - t))
        }

        func value(_ t: Double, scale: Double = 1) -> Double {
            let u = t * scale, square = u * t, cube = square * t
            if gap < 3 {
                return (q * square).addingProduct(c, cube).addingProduct(a, u.addingProduct(-2 * u, t))
            }
            return cube.addingProduct(u.addingProduct(-u, t), a.addingProduct(max(0, q - a), t))
        }

        func inverse(_ distance: Double, rise: Double, toMidpoint middle: Double = .infinity) -> Double {
            // Near a flat inflection, solve for distance from the center, not from either end.
            if gap < 3 && middle <= centered.value(0.25) {
                return 0.5 - centered.inverse(middle, rise: 1)
            }
            if distance == 0 { return 0 }
            let scale = 0x1p512 as Double
            let target = (distance * scale) / rise
            let (a, b, c) = (a * scale, (q - 2 * a) * scale, c * scale)
            let limit = gap < 3 ? 0.25 : 0.5
            var t = min(limit, target / a)
            if t == 0 { return 0 }
            if b * t > target / t { t = target.squareRoot() / b.squareRoot() }
            if (c * t) * t > target / t { t = cbrt(target) / cbrt(c) }
            t = min(limit, t)
            for _ in 0..<8 {
                let error = (-target).addingProduct(t, a.addingProduct(t, b.addingProduct(t, c)))
                let step = error / a.addingProduct(t, (2 * b).addingProduct(t, 3 * c))
                let next = t - step
                if !(0 < next && next < limit) || abs(step) <= t * 0x1p-51 { break }
                t = next
            }

            // Certify the result against the monotone polynomial, even if Newton stalled.
            func below(_ bits: UInt64) -> Bool { value(Double(bitPattern: bits), scale: scale) < target }
            let end = limit.bitPattern
            var lo = t.bitPattern - min(t.bitPattern, 4), hi = min(end, t.bitPattern + 4)
            if !below(lo) { (lo, hi) = (0, lo) } else if below(hi) { (lo, hi) = (hi, end) }
            while hi - lo > 1 {
                let mid = lo + (hi - lo) / 2
                if below(mid) { lo = mid } else { hi = mid }
            }
            return Double(bitPattern: hi)
        }
    }

    private typealias Secant = (width: Double, rise: Double)

    private static func crossProducts(_ a: Secant, _ b: Secant) -> (Double, Double) {
        if a.rise == 0 || b.rise == 0 { return (a.rise, b.rise) }
        let left = a.rise * b.width
        let right = b.rise * a.width
        if left.isNormal, right.isNormal { return (left, right) }
        // Give the two products a common scale before either can underflow.
        let p = a.rise.exponent + b.width.exponent
        let q = b.rise.exponent + a.width.exponent
        let scale = 512 - max(p, q)
        return (Double(sign: .plus, exponent: p + scale, significand: a.rise.significand * b.width.significand),
                Double(sign: .plus, exponent: q + scale, significand: b.rise.significand * a.width.significand))
    }

    private static func endpoint(_ here: Double, _ neighbor: Double, _ fraction: Double) -> Double {
        here > 0 ? max(0, 1 + fraction - fraction * neighbor / here) : 0
    }

    private static func computeSlopes(_ points: [CurvePoint]) -> [Slopes] {
        guard points.count > 2 else { return [] }
        func delta(at i: Int) -> Secant {
            (points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
        }
        var previous = delta(at: 1)
        var start = 0.0
        var slopes: [Slopes] = []
        slopes.reserveCapacity(points.count - 1)
        for i in 2..<points.count {
            let current = delta(at: i)
            let (left, right) = crossProducts(previous, current)
            let span = previous.width + current.width
            let p = previous.width / span
            let q = current.width / span
            if i == 2 { start = endpoint(left, right, p) }
            var a = 0.0, b = 0.0
            if previous.rise > 0 && current.rise > 0 {
                let u = (1 + p) * left
                let v = (1 + q) * right
                let scale = 3 / (u + v)
                a = right * scale
                b = left * scale
                if a > 1.5 { a = -u.addingProduct(q, right) * scale }
                if b > 1.5 { b = -v.addingProduct(p, left) * scale }
            }
            slopes.append(.init(start, a, points[i - 2].y, points[i - 1].y))
            start = b
            if i + 1 == points.count { slopes.append(.init(start, endpoint(right, left, q), points[i - 1].y, points[i].y)) }
            previous = current
        }
        return slopes
    }
}
