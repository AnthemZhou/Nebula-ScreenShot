// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum AnnotationHandle: Equatable, Sendable {
    case point(Int)
    case box(SelectionHandle)
    case anchor(Int), incoming(Int), outgoing(Int)
}

public enum AnnotationGeometry {
    public static func cornerRadius(in rect: CGRect) -> CGFloat { min(10, min(rect.width, rect.height) / 4) }

    public static func handles(for item: Annotation) -> [(handle: AnnotationHandle, point: CGPoint)] {
        var result: [(AnnotationHandle, CGPoint)] = []
        forEachHandle(of: item) { result.append(($0, $1)) }
        return result
    }

    private static func forEachHandle(of item: Annotation, _ visit: (AnnotationHandle, CGPoint) -> Void) {
        if let path = item.bezier {
            for (index, node) in path.nodes.enumerated() {
                visit(.anchor(index), node.anchor)
                if let p = node.incoming { visit(.incoming(index), p) }
                if let p = node.outgoing { visit(.outgoing(index), p) }
            }
            return
        }
        guard let first = item.points.first, let last = item.points.last else { return }
        switch item.tool {
        case .line, .arrow:
            visit(.point(0), first)
            visit(.point(item.points.count - 1), last)
        case .rectangle, .ellipse:
            for (handle, point) in SelectionGeometry.handles(in: Geometry.rect(from: first, to: last)) {
                visit(.box(handle), point)
            }
        default: break
        }
    }

    public static func hitHandle(at point: CGPoint, item: Annotation, tolerance: CGFloat = 11) -> AnnotationHandle? {
        guard tolerance >= 0 else { return nil }
        var result: AnnotationHandle?
        var best = tolerance * tolerance
        forEachHandle(of: item) { handle, p in
            let dx = p.x - point.x, dy = p.y - point.y
            let squared = dx * dx + dy * dy
            // Preserve first-in-order precedence on ties, including collapsed tangents.
            if squared < best || (result == nil && squared == best) {
                best = squared
                result = handle
            }
        }
        return result
    }

    /// Retain existing controls while crossing a shape's interior or moving
    /// just off its stroke. Empty interiors remain available for new drawings.
    public static func retainsEditingHover(for item: Annotation, at point: CGPoint, selection: CGRect) -> Bool {
        guard selection.contains(point), let first = item.points.first, let last = item.points.last else { return false }
        if let path = item.bezier {
            return hit(item, at: point, selection: selection, tolerance: 12) || hitHandle(at: point, item: item, tolerance: 14) != nil || path.nodes.contains { node in
                [node.incoming, node.outgoing].compactMap { $0 }.contains { distance(point, to: node.anchor, $0) <= 12 }
            }
        }
        switch item.tool {
        case .rectangle, .ellipse:
            return Geometry.rect(from: first, to: last).insetBy(dx: -14, dy: -14).contains(point)
        case .line, .arrow, .pen:
            return hit(item, at: point, selection: selection, tolerance: 12) || hitHandle(at: point, item: item, tolerance: 14) != nil
        default: return false
        }
    }

    public static func badge(for item: Annotation, selection: CGRect, within bounds: CGRect? = nil) -> CGRect? {
        guard item.tool == .pin, let target = item.points.first, selection.contains(target) else { return nil }
        let pin = PinGeometry.layout(at: target, number: item.number ?? 1, selection: selection)
        let diameter = min(14, max(9, pin.body.width * 0.42))
        // Small pins need more clearance around the number. Controls can extend
        // beyond the crop; only the display bounds should constrain them.
        let distance = max(pin.body.width * 0.51, diameter / 2 + pin.fontSize * 0.45 + 1)
        let offset = max(distance / sqrt(2), diameter / 2 + 0.75)
        let candidates = [CGPoint(x: offset, y: -offset), CGPoint(x: -offset, y: -offset),
                          CGPoint(x: offset, y: offset), CGPoint(x: -offset, y: offset)].map {
            CGRect(x: pin.body.midX + $0.x - diameter / 2,
                   y: pin.body.midY + $0.y - diameter / 2, width: diameter, height: diameter)
        }
        guard let bounds else { return candidates[0] }
        if let fitting = candidates.first(where: { bounds.contains($0.insetBy(dx: -1, dy: -1)) }) { return fitting }
        let first = candidates[0]
        return CGRect(x: min(max(first.minX, bounds.minX), bounds.maxX - diameter),
                      y: min(max(first.minY, bounds.minY), bounds.maxY - diameter), width: diameter, height: diameter)
    }

    public static func hitBadge(at point: CGPoint, for item: Annotation, selection: CGRect,
                                within bounds: CGRect? = nil) -> Bool {
        guard let badge = badge(for: item, selection: selection, within: bounds), let target = item.points.first else { return false }
        if hypot(point.x - badge.midX, point.y - badge.midY) <= badge.width / 2 { return true }
        let body = PinGeometry.layout(at: target, number: item.number ?? 1, selection: selection).body
        // Make the compact control easier to click, without turning a pin-body
        // drag into a deletion. The margin is active only on the hovered pin.
        let padding = max(0, (20 - badge.width) / 2)
        return !body.contains(point) && badge.insetBy(dx: -padding, dy: -padding).contains(point)
    }

    /// One continuous retention region connects a pin with its delete badge.
    /// Enter on the pin itself; leave only after moving beyond this small margin.
    public static func pinHoverRegion(for item: Annotation, selection: CGRect, within bounds: CGRect? = nil) -> CGRect? {
        guard let badge = badge(for: item, selection: selection, within: bounds), let target = item.points.first else { return nil }
        let body = PinGeometry.layout(at: target, number: item.number ?? 1, selection: selection).body
        return body.union(CGRect(origin: target, size: .zero)).union(badge)
            .insetBy(dx: -6, dy: -6)
    }

    public static func hit(_ item: Annotation, at point: CGPoint, selection: CGRect, tolerance: CGFloat = 5) -> Bool {
        guard selection.contains(point), let first = item.points.first, let last = item.points.last else { return false }
        let hitWidth = tolerance + item.lineWidth / 2
        switch item.tool {
        case .pin:
            guard selection.contains(first) else { return false }
            let pin = PinGeometry.layout(at: first, number: item.number ?? 1, selection: selection)
            let rect = pin.body.union(CGRect(x: first.x, y: first.y, width: 0, height: 0))
            let padding = min(2, max(0, tolerance))
            return rect.insetBy(dx: -padding, dy: -padding).contains(point)
        case .line: return distance(point, to: first, last) <= hitWidth
        case .arrow:
            return ArrowGeometry(start: first, end: last, lineWidth: item.lineWidth)?
                .contains(point, tolerance: tolerance) ?? false
        case .pen:
            guard !item.erasures.contains(where: { $0.contains(point) }) else { return false }
            return hypot(first.x - point.x, first.y - point.y) <= hitWidth ||
                zip(item.points, item.points.dropFirst()).contains { distance(point, to: $0.0, $0.1) <= hitWidth }
        case .rectangle:
            let rect = Geometry.rect(from: first, to: last)
            let radius = cornerRadius(in: rect)
            let dx = abs(point.x - rect.midX) - rect.width / 2 + radius
            let dy = abs(point.y - rect.midY) - rect.height / 2 + radius
            let signed = hypot(max(dx, 0), max(dy, 0)) + min(max(dx, dy), 0) - radius
            return abs(signed) <= hitWidth
        case .ellipse:
            let rect = Geometry.rect(from: first, to: last)
            guard rect.width > 0, rect.height > 0 else { return distance(point, to: first, last) <= hitWidth }
            let normalized = hypot((point.x - rect.midX) / (rect.width / 2), (point.y - rect.midY) / (rect.height / 2))
            return abs(normalized - 1) * min(rect.width, rect.height) / 2 <= hitWidth
        case .eraser: return false
        }
    }

    public static func edited(_ item: Annotation, handle: AnnotationHandle?, from start: CGPoint,
                              to end: CGPoint, within bounds: CGRect) -> Annotation {
        var item = item
        guard let first = item.points.first, let last = item.points.last else { return item }
        let delta = CGSize(width: end.x - start.x, height: end.y - start.y)
        switch handle {
        case .anchor(let index), .incoming(let index), .outgoing(let index):
            guard var path = item.bezier, path.nodes.indices.contains(index) else { return item }
            var node = path.nodes[index]
            switch handle {
            case .anchor:
                let target = Geometry.clamp(CGPoint(x: node.anchor.x + delta.width, y: node.anchor.y + delta.height), to: bounds)
                node = node.translated(by: CGSize(width: target.x - node.anchor.x, height: target.y - node.anchor.y))
            case .incoming, .outgoing:
                let isIncoming = handle == .incoming(index)
                let original = (isIncoming ? node.incoming : node.outgoing) ?? node.anchor
                let target = Geometry.clamp(CGPoint(x: original.x + delta.width, y: original.y + delta.height), to: bounds)
                let opposite = isIncoming ? node.outgoing : node.incoming
                let length = opposite.map { hypot($0.x - node.anchor.x, $0.y - node.anchor.y) } ?? 0
                let dx = target.x - node.anchor.x, dy = target.y - node.anchor.y, magnitude = hypot(dx, dy)
                let mirrored = magnitude > 0 ? CGPoint(x: node.anchor.x - dx * length / magnitude, y: node.anchor.y - dy * length / magnitude) : node.anchor
                if isIncoming { node.incoming = target; if opposite != nil { node.outgoing = mirrored } }
                else { node.outgoing = target; if opposite != nil { node.incoming = mirrored } }
            default: break
            }
            path.nodes[index] = node; item.setBezier(path)
        case .point(let index):
            guard item.points.indices.contains(index) else { return item }
            item.points[index] = Geometry.clamp(CGPoint(x: item.points[index].x + delta.width,
                                                        y: item.points[index].y + delta.height), to: bounds)
        case .box(let handle):
            let rect = Geometry.rect(from: first, to: last)
            guard let anchor = SelectionGeometry.handles(in: rect).first(where: { $0.handle == handle })?.point else { return item }
            let resized = SelectionGeometry.resize(rect, handle: handle,
                to: CGPoint(x: anchor.x + delta.width, y: anchor.y + delta.height), within: bounds, minimumSize: 2)
            item.points = [resized.origin, CGPoint(x: resized.maxX, y: resized.maxY)]
        case nil:
            let extent = Geometry.pointBounds(item.points)
            let dx = min(max(delta.width, bounds.minX - extent.minX), bounds.maxX - extent.maxX)
            let dy = min(max(delta.height, bounds.minY - extent.minY), bounds.maxY - extent.maxY)
            if let path = item.bezier { item.setBezier(path.translated(by: CGSize(width: dx, height: dy))) }
            else { item.points = item.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) } }
            item.erasures = item.erasures.map { $0.translated(by: CGSize(width: dx, height: dy)) }
        }
        return item
    }

    public static func distance(_ p: CGPoint, to a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        return hypot(p.x - a.x - t * dx, p.y - a.y - t * dy)
    }
}
