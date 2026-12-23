import SwiftUI

struct MessageBubbleShape: InsettableShape {
    let group: MessageGrouping
    let tailOnRight: Bool
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> Self {
        var shape = self
        shape.insetAmount += amount
        return shape
    }

    func path(in rect: CGRect) -> Path {
        guard rect.width > 2 * insetAmount, rect.height > 2 * insetAmount else { return Path() }
        let bounds = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard bounds.width > 0, bounds.height > 0 else { return Path() }
        let tail = group.ends ? min(DesignMetrics.bubbleTailWidth, bounds.width / 5, bounds.height / 5) : 0
        let width = bounds.width - tail
        let height = bounds.height
        let outer = min(max(0, DesignMetrics.bubbleRadius - insetAmount), width / 2, height / 2)
        let inner = min(max(0, 16 - insetAmount), outer)
        let top = group.starts ? outer : inner
        let bottom = group.ends ? outer : inner
        // Cubic corners ease out at the joins with the horizontal and vertical edges.
        let join: CGFloat = 0.39
        var path = Path()
        path.move(to: CGPoint(x: outer, y: 0))
        path.addLine(to: CGPoint(x: width - top, y: 0))
        path.addCurve(to: CGPoint(x: width, y: top),
                      control1: CGPoint(x: width - top * join, y: 0),
                      control2: CGPoint(x: width, y: top * join))
        if group.ends {
            let neck = min(15, outer)
            let fold = min(tail, outer * 0.45)
            path.addLine(to: CGPoint(x: width, y: height - neck))
            path.addCurve(to: CGPoint(x: width + tail, y: height),
                          control1: CGPoint(x: width, y: height - neck * 0.4),
                          control2: CGPoint(x: width + tail * 0.35, y: height - neck * 0.12))
            path.addCurve(to: CGPoint(x: width - fold, y: height - fold * 0.6),
                          control1: CGPoint(x: width, y: height),
                          control2: CGPoint(x: width - fold * 0.5, y: height - fold * 0.2))
            path.addCurve(to: CGPoint(x: width - bottom, y: height),
                          control1: CGPoint(x: width - fold * 1.5, y: height - fold * 0.2),
                          control2: CGPoint(x: width - bottom * 0.7, y: height))
        } else {
            path.addLine(to: CGPoint(x: width, y: height - bottom))
            path.addCurve(to: CGPoint(x: width - bottom, y: height),
                          control1: CGPoint(x: width, y: height - bottom * join),
                          control2: CGPoint(x: width - bottom * join, y: height))
        }
        path.addLine(to: CGPoint(x: outer, y: height))
        path.addCurve(to: CGPoint(x: 0, y: height - outer),
                      control1: CGPoint(x: outer * join, y: height),
                      control2: CGPoint(x: 0, y: height - outer * join))
        path.addLine(to: CGPoint(x: 0, y: outer))
        path.addCurve(to: CGPoint(x: outer, y: 0),
                      control1: CGPoint(x: 0, y: outer * join),
                      control2: CGPoint(x: outer * join, y: 0))
        path.closeSubpath()
        return path.applying(CGAffineTransform(a: tailOnRight ? 1 : -1, b: 0, c: 0, d: 1,
                                             tx: tailOnRight ? bounds.minX : bounds.maxX, ty: bounds.minY))
    }
}
