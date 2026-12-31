import Foundation
import CoreGraphics

// MARK: - What kind of photo

enum PhotoKind: String, Codable, CaseIterable, Identifiable {
    /// Straightened and fitted to the canvas size.
    case painting
    /// Only cropped and turned, for process shots, setups and other photos that shouldn't be straightened.
    case plain
    /// A color checker chart, used to work out a color fix.
    case checker

    var id: Self { self }

    var label: String {
        switch self {
        case .painting: return "Painting"
        case .plain: return "Plain Photo"
        case .checker: return "Color Checker"
        }
    }
}

// MARK: - Crop shapes

enum CropShape: String, Codable, CaseIterable, Identifiable {
    case free, original, square, fourFive, threeTwo, sixteenNine

    var id: Self { self }

    var label: String {
        switch self {
        case .free: return "Free"
        case .original: return "Original"
        case .square: return "1:1"
        case .fourFive: return "4:5"
        case .threeTwo: return "3:2"
        case .sixteenNine: return "16:9"
        }
    }

    /// Long side ÷ short side, or nil for Free.
    func longToShort(photoSize: CGSize) -> Double? {
        switch self {
        case .free: return nil
        case .original:
            let long = max(photoSize.width, photoSize.height), short = min(photoSize.width, photoSize.height)
            return short > 0 ? Double(long / short) : nil
        case .square: return 1
        case .fourFive: return 5.0 / 4.0
        case .threeTwo: return 3.0 / 2.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }

    /// Free and 1:1 look the same either way up.
    var hasOrientation: Bool { self != .free && self != .square }
}

// MARK: - The crop

/// How a plain photo is cropped: turned in quarter turns, straightened by a small angle, then cropped.
struct PlainCrop: Equatable, Codable {
    /// The part that's kept, as fractions (0...1, top-left origin) of the turned photo,
    /// measured level on screen (after straightening).
    var rect = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Quarter turns clockwise, 0...3.
    var quarterTurns = 0
    /// Straightening in degrees. Positive turns the photo clockwise.
    var angle: Double = 0
    var shape: CropShape = .free
    /// Which way the chosen shape is held. Ignored for Free and 1:1.
    var orientation: Orientation = .landscape

    static let wholePhoto = CGRect(x: 0, y: 0, width: 1, height: 1)

    var totalDegrees: Double { Double(quarterTurns) * 90 + angle }

    /// The photo's size once turned (sideways turns swap width and height).
    func turnedSize(_ photoSize: CGSize) -> CGSize {
        quarterTurns % 2 == 0 ? photoSize : CGSize(width: photoSize.height, height: photoSize.width)
    }

    /// Width ÷ height of the chosen shape, or nil for Free.
    func ratio(turnedSize: CGSize) -> Double? {
        guard let r = shape.longToShort(photoSize: turnedSize) else { return nil }
        if !shape.hasOrientation { return r }
        return orientation == .landscape ? r : 1 / r
    }

    func pixelRect(in size: CGSize) -> CGRect {
        CGRect(x: rect.minX * size.width, y: rect.minY * size.height,
               width: rect.width * size.width, height: rect.height * size.height)
    }

    mutating func setPixelRect(_ r: CGRect, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        rect = CGRect(x: r.minX / size.width, y: r.minY / size.height,
                      width: r.width / size.width, height: r.height / size.height)
    }

    /// The saved image's size in pixels.
    func outputSize(photoSize: CGSize) -> CGSize {
        let r = pixelRect(in: turnedSize(photoSize))
        return CGSize(width: r.width.rounded(), height: r.height.rounded())
    }
}

extension PlainCrop {
    /// Reads a saved crop. Anything missing gets its usual default.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PlainCrop()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        self.init()
        rect = value(.rect, defaults.rect)
        quarterTurns = value(.quarterTurns, defaults.quarterTurns)
        angle = value(.angle, defaults.angle)
        shape = value(.shape, defaults.shape)
        orientation = value(.orientation, defaults.orientation)
    }
}

/// The part of the crop box being dragged.
enum CropHandle: Equatable {
    case corner(Corner), top, bottom, left, right, move
}

// MARK: - Keeping the crop inside the photo

/// Crop math in pixels of the turned photo, with y going down.
/// The photo is straightened by `angle` around its center, and the crop box (level on screen)
/// must stay inside it, so no empty corners end up in the saved image.
struct CropGeometry {
    let size: CGSize
    let angle: Double

    var center: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }

    /// The smallest crop side, in pixels.
    var minSide: CGFloat { max(min(size.width, size.height) * 0.02, 8) }

    func contains(_ p: CGPoint) -> Bool {
        let radians = angle * .pi / 180
        let x = Double(p.x - center.x), y = Double(p.y - center.y)
        // Undo the straightening to see where the point falls on the photo.
        let u = x * cos(radians) + y * sin(radians)
        let v = -x * sin(radians) + y * cos(radians)
        // When straightened, stay a couple of pixels in from the photo's slanted edges.
        let margin = angle == 0 ? -0.5 : 2
        return abs(u) <= Double(center.x) - margin && abs(v) <= Double(center.y) - margin
    }

    func fits(_ r: CGRect) -> Bool {
        r.width > 0 && r.height > 0
            && contains(CGPoint(x: r.minX, y: r.minY)) && contains(CGPoint(x: r.maxX, y: r.minY))
            && contains(CGPoint(x: r.maxX, y: r.maxY)) && contains(CGPoint(x: r.minX, y: r.maxY))
    }

    private func rect(center c: CGPoint, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: c.x - width / 2, y: c.y - height / 2, width: width, height: height)
    }

    /// The biggest box of this shape (width ÷ height) around `around` that fits.
    func largest(ratio: Double, around: CGPoint) -> CGRect {
        let c = contains(around) ? around : center
        var lo: CGFloat = 0, hi = (size.width * size.width + size.height * size.height).squareRoot()
        for _ in 0..<40 {
            let mid = (lo + hi) / 2
            if fits(rect(center: c, width: mid * CGFloat(ratio), height: mid)) { lo = mid } else { hi = mid }
        }
        return rect(center: c, width: lo * CGFloat(ratio), height: lo)
    }

    /// Shrinks the box around its middle (keeping its shape) until it fits.
    func fitted(_ r: CGRect) -> CGRect {
        if fits(r) { return r }
        let mid = CGPoint(x: r.midX, y: r.midY)
        let c = contains(mid) ? mid : center
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<30 {
            let s = (lo + hi) / 2
            if fits(rect(center: c, width: r.width * s, height: r.height * s)) { lo = s } else { hi = s }
        }
        return rect(center: c, width: r.width * lo, height: r.height * lo)
    }

    /// Goes as far from `start` toward `target` as fits. `start` must fit.
    func clamp(_ target: CGRect, from start: CGRect) -> CGRect {
        if fits(target) { return target }
        func lerp(_ t: CGFloat) -> CGRect {
            CGRect(x: start.minX + (target.minX - start.minX) * t,
                   y: start.minY + (target.minY - start.minY) * t,
                   width: start.width + (target.width - start.width) * t,
                   height: start.height + (target.height - start.height) * t)
        }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<24 {
            let t = (lo + hi) / 2
            if fits(lerp(t)) { lo = t } else { hi = t }
        }
        return lerp(lo)
    }

    /// The box after dragging `handle` by `d` pixels from where it was when the drag began.
    func dragged(_ startRect: CGRect, handle: CropHandle, by d: CGSize, ratio: Double?) -> CGRect {
        let start = fitted(startRect)
        let minSide = self.minSide

        switch handle {
        case .move:
            // One direction at a time, so the box slides along an edge instead of stopping.
            let across = clamp(start.offsetBy(dx: d.width, dy: 0), from: start)
            return clamp(across.offsetBy(dx: 0, dy: d.height), from: across)

        case .corner(let corner):
            let right = corner == .topRight || corner == .bottomRight
            let bottom = corner == .bottomRight || corner == .bottomLeft
            // The opposite corner stays put.
            let anchorX = right ? start.minX : start.maxX
            let anchorY = bottom ? start.minY : start.maxY
            var w = max(minSide, start.width + (right ? d.width : -d.width))
            var h = max(minSide, start.height + (bottom ? d.height : -d.height))
            func box(_ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: right ? anchorX : anchorX - w, y: bottom ? anchorY : anchorY - h, width: w, height: h)
            }
            if let ratio {
                let r = CGFloat(ratio)
                if w / h > r { h = w / r } else { w = h * r }
                return clamp(box(w, h), from: start)
            }
            let wider = clamp(box(w, start.height), from: start)
            return clamp(box(wider.width, h), from: wider)

        case .left, .right:
            let w = max(minSide, start.width + (handle == .right ? d.width : -d.width))
            let x = handle == .right ? start.minX : start.maxX - w
            if let ratio {
                let h = w / CGFloat(ratio)
                return clamp(CGRect(x: x, y: start.midY - h / 2, width: w, height: h), from: start)
            }
            return clamp(CGRect(x: x, y: start.minY, width: w, height: start.height), from: start)

        case .top, .bottom:
            let h = max(minSide, start.height + (handle == .bottom ? d.height : -d.height))
            let y = handle == .bottom ? start.minY : start.maxY - h
            if let ratio {
                let w = h * CGFloat(ratio)
                return clamp(CGRect(x: start.midX - w / 2, y: y, width: w, height: h), from: start)
            }
            return clamp(CGRect(x: start.minX, y: y, width: start.width, height: h), from: start)
        }
    }
}
