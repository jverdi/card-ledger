import Foundation

/// A small RGB copy of the current camera frame, in the detector's top-left coordinates.
struct LiveCardEdges {
    let bytes: [UInt8]
    let width: Int
    let height: Int
    let rowBytes: Int

    struct Fit {
        let rectangle: CardRectangle
        let support: CGFloat
    }

    /// Average each cell before comparing prints. Single-pixel samples of fine type
    /// can change dramatically with a one-pixel shift of an otherwise steady card.
    func appearance(of rectangle: CardRectangle?) -> [UInt8]? {
        guard let corners = rectangle?.points, corners.count == 4 else { return nil }
        let xs = corners.map { $0.x * CGFloat(width) }, ys = corners.map { $0.y * CGFloat(height) }
        let left = max(0, Int(xs.min()!)), top = max(0, Int(ys.min()!))
        let w = min(width, Int(xs.max()!)) - left, h = min(height, Int(ys.max()!)) - top
        guard w >= 16, h >= 16 else { return nil }
        var samples = [UInt8]()
        for row in 0..<16 {
            let rows = (top + row * h / 16)..<(top + (row + 1) * h / 16)
            for column in 0..<16 {
                let columns = (left + column * w / 16)..<(left + (column + 1) * w / 16)
                var sum = 0
                for y in rows {
                    for x in columns {
                        let offset = y * rowBytes + x * 4
                        sum += Int(bytes[offset]) + Int(bytes[offset + 1]) + Int(bytes[offset + 2])
                    }
                }
                samples.append(UInt8(sum / (3 * rows.count * columns.count)))
            }
        }
        return samples
    }

    /// Look in from the surrounding surface. This gives the edge fitter a starting
    /// point even when every rectangle returned by Vision is inside the card.
    func foregroundProposal() -> CardRectangle? {
        func edge(horizontal: Bool, reversed: Bool) -> CGFloat? {
            let length = horizontal ? width : height
            let across = horizontal ? height : width
            var crossings: [Int] = []
            for fraction in [0.32, 0.38, 0.44, 0.50, 0.56, 0.62, 0.68] {
                let line = Int(Double(across) * fraction)
                func pixel(_ step: Int) -> Int {
                    let pos = reversed ? length - 1 - step : step
                    return horizontal ? line * rowBytes + pos * 4 : pos * rowBytes + line * 4
                }
                let references = [6, 9, 12].map { pixel(length * $0 / 100) }
                var run = 0
                for step in (length / 10)..<(length * 13 / 20) {
                    let p = pixel(step)
                    let distinct = references.allSatisfy { q in
                        (0..<3).contains { abs(Int(bytes[p + $0]) - Int(bytes[q + $0])) > 36 }
                    }
                    run = distinct ? run + 1 : 0
                    if run == 4 {
                        crossings.append(reversed ? length - (step - 3) : step - 3)
                        break
                    }
                }
            }
            guard crossings.count >= 4 else { return nil }
            crossings.sort()
            return CGFloat(crossings[crossings.count / 2]) / CGFloat(length)
        }
        guard let left = edge(horizontal: true, reversed: false),
              let right = edge(horizontal: true, reversed: true),
              let top = edge(horizontal: false, reversed: false),
              let bottom = edge(horizontal: false, reversed: true),
              right > left, bottom > top else { return nil }
        return CardRectangle(points: [CGPoint(x: left, y: top), CGPoint(x: right, y: top),
                                      CGPoint(x: right, y: bottom), CGPoint(x: left, y: bottom)],
                             confidence: 0.8, pixelSize: CGSize(width: width, height: height))
    }

    /// Slide each side a few pixels along its normal. A printable line can be sharp too,
    /// so require a sustained color change across each of the four sides.
    func fit(_ seed: CardRectangle, coarse: Bool = false) -> Fit? {
        guard seed.likelyCard else { return nil }
        let size = CGSize(width: width, height: height)
        let corners = seed.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
        let radius = max(2, min(width, height) / (coarse ? 14 : 35))
        var normals: [CGPoint] = []
        var distances: [CGFloat] = []
        var strengths: [CGFloat] = []
        for i in corners.indices {
            let a = corners[i], b = corners[(i + 1) % 4]
            let length = hypot(b.x - a.x, b.y - a.y)
            let normal = CGPoint(x: (a.y - b.y) / length, y: (b.x - a.x) / length)
            var bestScore: CGFloat = -1
            var bestOffset = 0
            var bestCoverage: CGFloat = 0
            for offset in -radius...radius {
                var total = 0, strong = 0
                for sample in 0..<20 {
                    let t = (CGFloat(sample) + 0.5) / 20
                    let x = a.x + (b.x - a.x) * t + normal.x * CGFloat(offset)
                    let y = a.y + (b.y - a.y) * t + normal.y * CGFloat(offset)
                    let inside = index(x: x + 2.5 * normal.x, y: y + 2.5 * normal.y)
                    let outside = index(x: x - 2.5 * normal.x, y: y - 2.5 * normal.y)
                    var contrast = 0
                    for channel in 0..<3 {
                        contrast = max(contrast, abs(Int(bytes[inside + channel]) - Int(bytes[outside + channel])))
                    }
                    if contrast >= 18 { strong += 1 }
                    total += min(contrast, 64)
                }
                let score = CGFloat(total) / 20 - 1.6 * CGFloat(abs(offset))
                if score > bestScore {
                    bestScore = score
                    bestCoverage = CGFloat(strong) / 20
                    bestOffset = offset
                }
            }
            guard bestCoverage >= 0.55 else { return nil }
            normals.append(normal)
            distances.append(a.x * normal.x + a.y * normal.y + CGFloat(bestOffset))
            strengths.append(bestCoverage)
        }

        // Intersect adjacent fitted lines to recover the current frame's crop corners.
        var fitted = seed
        fitted.points = []
        for i in corners.indices {
            let j = (i + 3) % 4
            let a = normals[j], b = normals[i]
            let determinant = a.x * b.y - a.y * b.x
            guard abs(determinant) > 0.3 else { return nil }
            fitted.points.append(CGPoint(
                x: (distances[j] * b.y - distances[i] * a.y) / determinant / size.width,
                y: (a.x * distances[i] - b.x * distances[j]) / determinant / size.height))
        }
        guard fitted.likelyCard else { return nil }
        return Fit(rectangle: fitted, support: strengths.reduce(0, +) / 4)
    }

    private func index(x: CGFloat, y: CGFloat) -> Int {
        let column = min(width - 1, max(0, Int(x.rounded())))
        let row = min(height - 1, max(0, Int(y.rounded())))
        return row * rowBytes + column * 4
    }
}

/// The outline may survive a short dropout for display. Only fresh edge measurements
/// from the current frame are returned to autofocus, appearance sampling and capture.
struct LiveCardBoundary {
    private(set) var outline: CardRectangle?
    private var confirmedAt = -Double.infinity
    private var challenger: CardRectangle?
    var hasChallenger: Bool { challenger != nil }
    private(set) var lastSearch = -Double.infinity

    func needsSearch(at time: TimeInterval) -> Bool {
        time - lastSearch >= (outline == nil ? 0.12 : 0.25)
    }

    mutating func observe(_ edges: LiveCardEdges, proposals: [CardRectangle]?, at time: TimeInterval) -> CardRectangle? {
        if time - confirmedAt > 0.35 {
            outline = nil
            challenger = nil
        }
        let tracked = outline.flatMap { edges.fit($0) }
        var selected = tracked
        if let proposals {
            lastSearch = time
            // A candidate that encloses the card but leaves the frame indicates clipping.
            // Do not promote an internal panel when the real perimeter is clipped.
            let clipped = proposals.filter { $0.cardProportions && !$0.likelyCard }
            func occluded(_ fit: LiveCardEdges.Fit) -> Bool {
                clipped.contains { $0.encloses(fit.rectangle) }
            }
            var candidates = proposals.compactMap { edges.fit($0) }
            if let foreground = edges.foregroundProposal(), let fit = edges.fit(foreground, coarse: true) {
                candidates.append(fit)
            }
            candidates.removeAll(where: occluded)
            if let tracked, occluded(tracked) {
                outline = nil
                selected = nil
                challenger = nil
            }
            if let best = candidates.max(by: { score($0) < score($1) }) {
                if let current = selected {
                    if best.rectangle.movement(from: current.rectangle) < 0.04 {
                        selected = best
                        challenger = nil
                    } else if score(best) > score(current) + 0.08 {
                        // Require two separate detections before switching a healthy lock.
                        if let challenger, best.rectangle.movement(from: challenger) < 0.05 {
                            selected = best
                            self.challenger = nil
                        } else {
                            challenger = best.rectangle
                        }
                    } else { challenger = nil }
                } else if outline.map({ best.rectangle.movement(from: $0) < 0.06 }) ?? true {
                    selected = best
                    challenger = nil
                }
            } else { challenger = nil }
        }
        guard let selected else { return nil }
        outline = selected.rectangle
        confirmedAt = time
        return selected.rectangle
    }

    private func score(_ fit: LiveCardEdges.Fit) -> CGFloat {
        let card = fit.rectangle
        // Both card orientations are valid. Within the guide, a complete standard card
        // typically fills more of the view and is better centered than a stats panel.
        let centerDistance = hypot(card.center.x - 0.5, card.center.y - 0.5)
        let shapeError = abs(card.aspectRatio - 2.5 / 3.5)
        return min(card.area, 0.5) * 1.6 - centerDistance * 0.85 - shapeError
            + fit.support * 0.27 + CGFloat(card.confidence) * 0.06
    }
}
