import CoreGraphics
import Foundation

/// Accessibility bounds in window points, from the upper left. Coordinates
/// describe the observation and never authorize an event.
public struct GlideControlMap: Codable, Sendable, Equatable {
    public struct Control: Codable, Sendable, Equatable {
        public let number: Int
        public let action: String
        public let label: String
        public let bounds: CGRect

        public init?(number: Int, action: String, label: String, screenBounds: CGRect, window: CGRect) {
            let box = screenBounds.intersection(window)
            guard number > 0, !box.isEmpty, !box.isInfinite, !window.isInfinite else { return nil }
            self.number = number
            self.action = action
            self.label = label
            bounds = box.offsetBy(dx: -window.minX, dy: -window.minY)
        }
    }

    public let size: CGSize
    public let controls: [Control]

    public init(size: CGSize, controls: [Control]) {
        self.size = size
        self.controls = controls
    }

    /// Project using the actual encoded dimensions, including Retina downsampling.
    public func pixels(for control: Control, imageSize: CGSize) -> CGRect? {
        guard controls.contains(control), size.width > 0, size.height > 0,
              imageSize.width > 0, imageSize.height > 0 else { return nil }
        return control.bounds.applying(CGAffineTransform(scaleX:imageSize.width / size.width,
                                                        y:imageSize.height / size.height))
    }
}
