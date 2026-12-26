import AppKit
import CoreGraphics

/// Converts between the two coordinate systems this app has to live in.
///
/// Accessibility and `CGWindowListCopyWindowInfo` report a **top-left** origin with y
/// growing downward. AppKit's `NSScreen`, `NSWindow.setFrameOrigin` and
/// `NSEvent.mouseLocation` use a **bottom-left** origin with y growing upward.
///
/// Both systems are anchored to the *primary* display — CoreGraphics to its top-left
/// corner, AppKit to its bottom-left — so the flip mirrors around the primary display's
/// height and nothing else.
///
/// It is tempting to mirror around the top of the whole desktop instead, and that is
/// wrong as soon as a secondary display sits higher than the primary one. Verified here
/// with a 2560×1440 primary and a 1728×1117 secondary placed at y = 360: the union's
/// top is 1477, but the pointer reported AppKit y = 980.7 against CoreGraphics y = 459.3,
/// and 980.7 + 459.3 = 1440.0 exactly — the primary display's height. Using 1477 offset
/// every conversion by 37 pt, which is enough to make Dock hit-testing miss entirely.
///
/// Bound to the main actor because `NSScreen` is. The choices that need no live screen are
/// in `DisplayLayout`.
@MainActor
enum ScreenGeometry {

    /// The y coordinate every conversion mirrors around: the height of the display that
    /// sits at AppKit's origin.
    static var primaryHeight: CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 0
    }

    /// Top-left origin point to AppKit's bottom-left origin.
    static func appKitPoint(fromAccessibility point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// AppKit point back to top-left origin.
    static func accessibilityPoint(fromAppKit point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// Top-left origin rect to an AppKit rect, mirroring the whole box so the returned
    /// origin is the *bottom* left corner AppKit expects.
    static func appKitRect(fromAccessibility rect: CGRect) -> CGRect {
        CGRect(x: rect.minX,
               y: primaryHeight - rect.maxY,
               width: rect.width,
               height: rect.height)
    }

    /// AppKit rect back to top-left origin, for handing a frame to Accessibility.
    static func accessibilityRect(fromAppKit rect: CGRect) -> CGRect {
        CGRect(x: rect.minX,
               y: primaryHeight - rect.maxY,
               width: rect.width,
               height: rect.height)
    }

    /// The screen a point in AppKit coordinates belongs to, or the nearest one when it lies
    /// off every screen. Nil only with no screens at all.
    ///
    /// Never `NSScreen.main`: that is the screen with keyboard focus, which says nothing
    /// about where a point is. An auto-hidden Dock's tiles sit just off their screen, and
    /// answering with the focused one put the hover strip on the wrong display.
    static func screen(containing point: CGPoint) -> NSScreen? {
        let screens = NSScreen.screens
        return DisplayLayout.index(for: point, in: screens.map(\.frame)).map { screens[$0] }
    }

    /// The display adjacent to a screen in a direction, or nil at the desktop's edge.
    static func screen(_ direction: SnapZone.Direction, of screen: NSScreen) -> NSScreen? {
        let screens = NSScreen.screens
        return DisplayLayout.neighbour(direction, of: screen.frame, in: screens.map(\.frame))
            .map { screens[$0] }
    }

    /// Which edge of its screen the Dock occupies, inferred from the Dock's own
    /// geometry.
    ///
    /// `defaults read com.apple.dock orientation` cannot be used: when the Dock is at
    /// the bottom the key is simply absent. And with auto-hide on, `visibleFrame`
    /// reserves no space for the Dock, so it is not a detector either.
    static func dockEdge(forDockFrame frame: CGRect) -> DockEdge {
        guard frame.width > 0, frame.height > 0 else { return .bottom }
        if frame.width > frame.height { return .bottom }

        let midX = frame.midX
        let screenMidX = screen(containing: appKitPoint(
            fromAccessibility: CGPoint(x: midX, y: frame.midY)))?.frame.midX ?? midX
        return midX < screenMidX ? .left : .right
    }
}

/// Which display a point or a direction leads to, over plain AppKit-space frames.
nonisolated enum DisplayLayout {

    static func index(for point: CGPoint, in frames: [CGRect]) -> Int? {
        frames.firstIndex { contains(point, in: $0) }
            ?? frames.indices.min {
                squaredDistance(from: point, to: frames[$0])
                    < squaredDistance(from: point, to: frames[$1])
            }
    }

    /// The display next to `base` in a direction.
    ///
    /// Displays that line up with `base` come before diagonal ones, then the nearest, then
    /// the one sharing the longest edge. Overlap alone cannot decide: in a row of equal
    /// displays the far one overlaps exactly as much as the one in between.
    ///
    /// The 1 pt slack absorbs the rounding in user-arranged layouts, which rarely share
    /// edges to the point.
    static func neighbour(_ direction: SnapZone.Direction, of base: CGRect,
                          in frames: [CGRect]) -> Int? {
        frames.indices.compactMap { index -> (index: Int, isAligned: Bool,
                                              distance: CGFloat, overlap: CGFloat)? in
            let frame = frames[index]
            guard frame != base else { return nil }
            let distance: CGFloat
            let overlap: CGFloat
            switch direction {
            case .right, .left:
                distance = direction == .right ? frame.minX - base.maxX : base.minX - frame.maxX
                overlap = min(frame.maxY, base.maxY) - max(frame.minY, base.minY)
            case .up, .down:
                distance = direction == .up ? frame.minY - base.maxY : base.minY - frame.maxY
                overlap = min(frame.maxX, base.maxX) - max(frame.minX, base.minX)
            }
            guard distance >= -1 else { return nil }
            return (index, overlap > 0, distance, overlap)
        }
        .min {
            if $0.isAligned != $1.isAligned { return $0.isAligned }
            if abs($0.distance - $1.distance) > 1 { return $0.distance < $1.distance }
            return $0.overlap > $1.overlap
        }?.index
    }

    /// Open at the bottom, closed at the top — the reverse of `CGRect.contains`.
    ///
    /// The pointer's range is half-open in CoreGraphics' top-left space, and flipping it
    /// moves the closed end to the top: the topmost row of pixels arrives as `y == maxY`.
    private static func contains(_ point: CGPoint, in frame: CGRect) -> Bool {
        point.x >= frame.minX && point.x < frame.maxX
            && point.y > frame.minY && point.y <= frame.maxY
    }

    private static func squaredDistance(from point: CGPoint, to frame: CGRect) -> CGFloat {
        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return dx * dx + dy * dy
    }
}
