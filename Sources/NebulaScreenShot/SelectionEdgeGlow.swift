// SPDX-License-Identifier: GPL-3.0-only
// roundedDistance is an altered Swift adaptation of NanoVG's sdroundrect.
// NanoVG copyright (c) 2009-2013 Mikko Mononen memon@inside.org.
// The original zlib notice is retained in THIRD_PARTY_NOTICES.md.
import AppKit
import NebulaCore

/// A tiny cached distance-field mask, stretched only through the uniform middle.
/// No screenshot sampling, GPU setup or full-screen blur is needed on hover.
@MainActor final class SelectionEdgeGlow {
    private struct Key: Equatable {
        let radius: CGFloat
        let sigma: CGFloat
        let cap: CGFloat
        let scale: CGFloat
    }
    private struct Tiles {
        let key: Key
        let corner: CGImage
        let middle: CGImage
        let depth: CGFloat
    }
    private var cache: [Tiles] = []

    func draw(in rect: CGRect, handle: SelectionHandle, color: NSColor, scale: CGFloat,
              context: CGContext) {
        let horizontal = handle == .top || handle == .bottom
        let length = horizontal ? rect.width : rect.height
        let radius = SelectionGeometry.cornerRadius(in: rect)
        let sigma = min(8, min(rect.width, rect.height) / 6)
        let key = Key(radius: radius, sigma: sigma, cap: min(length / 2, radius + sigma * 4),
                      scale: min(4, max(1, scale)))
        guard let tiles = tiles(for: key) else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let outline = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.addPath(outline); context.clip()
        // Rotate a single top-edge mask into place, keeping every side identical.
        switch handle {
        case .top: context.translateBy(x: rect.minX, y: rect.minY)
        case .bottom:
            context.translateBy(x: rect.maxX, y: rect.maxY); context.rotate(by: .pi)
        case .left:
            context.translateBy(x: rect.minX, y: rect.maxY); context.rotate(by: -.pi / 2)
        case .right:
            context.translateBy(x: rect.maxX, y: rect.minY); context.rotate(by: .pi / 2)
        default: return
        }
        context.setFillColor(color.withAlphaComponent(0.52).cgColor)
        // Internal joins share a device-pixel boundary. Fractional crop origins
        // otherwise make both mask edges partially transparent at the same pixel.
        let transform = context.ctm
        let alongX = abs(transform.a) > abs(transform.b)
        let origin = alongX ? transform.tx : transform.ty
        let unit = alongX ? transform.a : transform.b
        func snap(_ value: CGFloat) -> CGFloat {
            (round(origin + value * unit) - origin) / unit
        }
        let leftEnd = min(length, max(0, snap(key.cap)))
        let rightStart = min(length, max(leftEnd, snap(length - key.cap)))
        paint(tiles.corner, in: CGRect(x: 0, y: 0, width: leftEnd, height: tiles.depth), context: context)
        if rightStart > leftEnd {
            paint(tiles.middle, in: CGRect(x: leftEnd, y: 0, width: rightStart - leftEnd,
                                          height: tiles.depth), context: context)
        }
        context.translateBy(x: length, y: 0); context.scaleBy(x: -1, y: 1)
        paint(tiles.corner, in: CGRect(x: 0, y: 0, width: length - rightStart, height: tiles.depth), context: context)
    }

    private func paint(_ mask: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        // Image rows start at the top; the capture canvas uses flipped coordinates.
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        let local = CGRect(origin: .zero, size: rect.size)
        context.clip(to: local, mask: mask)
        context.fill(local)
    }

    private func tiles(for key: Key) -> Tiles? {
        if let index = cache.firstIndex(where: { $0.key == key }) {
            let value = cache.remove(at: index); cache.append(value)
            return value
        }
        // Each cap is at most 42 × 32 points. Keep memory bounded while resizing.
        let depth = key.sigma * 4
        let widthPixels = max(1, Int(ceil(key.cap * key.scale)))
        let heightPixels = max(1, Int(ceil(depth * key.scale)))
        let softness = min(1.2, key.radius * 0.15)
        var corner = [UInt8](repeating: 0, count: widthPixels * heightPixels)
        var middle = [UInt8](repeating: 0, count: heightPixels)
        for row in 0..<heightPixels {
            let y = (CGFloat(row) + 0.5) * depth / CGFloat(heightPixels)
            middle[row] = byte(exp(-0.5 * pow(y / key.sigma, 2)))
            for column in 0..<widthPixels {
                let x = (CGFloat(column) + 0.5) * key.cap / CGFloat(widthPixels)
                let q = CGPoint(x: key.radius - x, y: key.radius - y)
                let distance = Self.roundedDistance(q: q, radius: key.radius)
                // Smooth the positive-part normal near the inner medial axis.
                // Unlike a diagonal clip, this follows the bend without a wedge.
                let nx = (q.x + sqrt(q.x * q.x + softness * softness)) * 0.5
                let ny = (q.y + sqrt(q.y * q.y + softness * softness)) * 0.5
                let facing = ny * ny / max(nx * nx + ny * ny, 0.000001)
                let glow = exp(-0.5 * pow(max(0, -distance) / key.sigma, 2))
                // The vector crop clip supplies exact antialiasing at the outline.
                corner[row * widthPixels + column] = byte(glow * facing)
            }
        }
        guard let cornerImage = mask(corner, width: widthPixels, height: heightPixels),
              let middleImage = mask(middle, width: 1, height: heightPixels) else { return nil }
        let tiles = Tiles(key: key, corner: cornerImage, middle: middleImage, depth: depth)
        if cache.count == 6 { cache.removeFirst() }
        cache.append(tiles)
        return tiles
    }

    /// NanoVG's rounded-box signed distance, evaluated in a top-left quadrant.
    /// The remaining rendering, normal smoothing, Gaussian profile and caching
    /// are Nebula-specific; no NanoVG renderer is linked or initialized.
    private static func roundedDistance(q: CGPoint, radius: CGFloat) -> CGFloat {
        min(max(q.x, q.y), 0) + hypot(max(q.x, 0), max(q.y, 0)) - radius
    }

    private func byte(_ value: CGFloat) -> UInt8 {
        UInt8((min(1, max(0, value)) * 255).rounded())
    }

    private func mask(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
