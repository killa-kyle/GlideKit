import AppKit

/// A host-owned drawing surface. Coordinates are local points, using the
/// orientation of the supplied graphics context. No OS input is generated.
@MainActor public final class GlideAnnotationCanvas {
    public enum Failure:Error { case invalidGeometry, unsupported(GlideCommandKind) }
    public struct Mark:GlideIdentifiedCommand, Sendable {
        public let kind:GlideCommandKind
        public let points:[CGPoint]
        public let text:String
        public let width:CGFloat
        public let startDegrees:CGFloat
        public let sweepDegrees:CGFloat
        public var commandKind:GlideCommandKind? { kind }

        /// Two opposite corners for rectangles, center then a circumference
        /// point for circles and arcs. A label has one anchor.
        public init(_ kind:GlideCommandKind, points:[CGPoint] = [], text:String = "",
                    width:CGFloat = 2, startDegrees:CGFloat = 0, sweepDegrees:CGFloat = 90) throws {
            guard points.allSatisfy({$0.x.isFinite && $0.y.isFinite}),
                  width.isFinite, width > 0, startDegrees.isFinite,
                  sweepDegrees.isFinite, abs(sweepDegrees) <= 360 else {throw Failure.invalidGeometry}
            switch kind {
            case .box,.rect,.fill,.platter:
                guard points.count == 2, points[0].x != points[1].x, points[0].y != points[1].y,
                      (points[0].x-points[1].x).isFinite,(points[0].y-points[1].y).isFinite
                else {throw Failure.invalidGeometry}
            case .circle,.arc,.line:
                guard points.count == 2, points[0] != points[1],
                      hypot(points[0].x-points[1].x,points[0].y-points[1].y).isFinite,
                      kind != .arc || sweepDegrees != 0 else {throw Failure.invalidGeometry}
            case .polyline,.ink:
                guard points.count >= 2 else {throw Failure.invalidGeometry}
            case .label:
                guard points.count == 1, !text.isEmpty else {throw Failure.invalidGeometry}
            case .clearAnnotations:
                guard points.isEmpty else {throw Failure.invalidGeometry}
            default: throw Failure.unsupported(kind)
            }
            self.kind = kind
            self.points = points
            self.text = text
            self.width = width
            self.startDegrees = startDegrees.truncatingRemainder(dividingBy:360)
            self.sweepDegrees = sweepDegrees
        }
    }

    public private(set) var marks:[Mark] = []
    public init() {}

    /// Call from a session driver after validating the target. The host owns
    /// the view and redraws it on change. Clearing affects only this canvas.
    public func apply(_ mark:Mark) {
        if mark.kind == .clearAnnotations {marks.removeAll()}
        else {marks.append(mark)}
    }

    public func draw(color:NSColor = .systemMint) {
        NSGraphicsContext.saveGraphicsState()
        defer {NSGraphicsContext.restoreGraphicsState()}
        for mark in marks {
            let start = mark.points[0]
            color.set()
            let path = NSBezierPath()
            path.lineWidth = mark.width
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            switch mark.kind {
            case .label:
                (mark.text as NSString).draw(at:start,withAttributes:[
                    .font:NSFont.systemFont(ofSize:15,weight:.semibold),.foregroundColor:color])
                continue
            case .line,.polyline,.ink:
                path.move(to:start)
                for point in mark.points.dropFirst() {path.line(to:point)}
            case .box,.fill,.rect,.platter:
                let end = mark.points[1]
                let area = CGRect(x:min(start.x,end.x),y:min(start.y,end.y),
                                  width:abs(start.x-end.x),height:abs(start.y-end.y))
                let r = mark.kind == .rect || mark.kind == .fill ? 0 : min(10,min(area.width,area.height)/2)
                path.appendRoundedRect(area,xRadius:r,yRadius:r)
                if mark.kind == .fill {path.fill();continue}
                if mark.kind == .platter {
                    color.withAlphaComponent(0.18).setFill()
                    path.fill()
                }
            case .circle,.arc:
                let end = mark.points[1]
                let sweep = mark.kind == .circle ? 360 : mark.sweepDegrees
                path.appendArc(withCenter:start,radius:hypot(end.x-start.x,end.y-start.y),
                               startAngle:mark.startDegrees,endAngle:mark.startDegrees+sweep,clockwise:sweep < 0)
            default: continue
            }
            path.stroke()
        }
    }
}
