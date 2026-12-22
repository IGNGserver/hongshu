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
        let bounds = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard bounds.width > 0, bounds.height > 0 else { return Path() }
        let tail = group.ends ? min(6, bounds.width / 5, bounds.height / 5) : 0
        let width = bounds.width - tail
        let height = bounds.height
        let outer = min(max(0, 19 - insetAmount), width / 2, height / 2)
        let inner = min(max(0, 6 - insetAmount), outer)
        let top = group.starts ? outer : inner
        let bottom = group.ends ? outer : inner
        var path = Path()
        path.move(to: CGPoint(x: outer, y: 0))
        path.addLine(to: CGPoint(x: width - top, y: 0))
        path.addQuadCurve(to: CGPoint(x: width, y: top), control: CGPoint(x: width, y: 0))
        if group.ends {
            let neck = min(15, outer)
            path.addLine(to: CGPoint(x: width, y: height - neck))
            path.addCurve(to: CGPoint(x: width + tail, y: height),
                          control1: CGPoint(x: width, y: height - neck * 0.4),
                          control2: CGPoint(x: width + tail * 0.35, y: height - neck * 0.12))
            path.addCurve(to: CGPoint(x: width - tail, y: height - tail * 0.65),
                          control1: CGPoint(x: width, y: height),
                          control2: CGPoint(x: width - tail * 0.6, y: height - tail * 0.2))
            path.addQuadCurve(to: CGPoint(x: width - bottom, y: height),
                              control: CGPoint(x: width - bottom * 0.6, y: height))
        } else {
            path.addLine(to: CGPoint(x: width, y: height - bottom))
            path.addQuadCurve(to: CGPoint(x: width - bottom, y: height), control: CGPoint(x: width, y: height))
        }
        path.addLine(to: CGPoint(x: outer, y: height))
        path.addQuadCurve(to: CGPoint(x: 0, y: height - outer), control: CGPoint(x: 0, y: height))
        path.addLine(to: CGPoint(x: 0, y: outer))
        path.addQuadCurve(to: CGPoint(x: outer, y: 0), control: .zero)
        path.closeSubpath()
        return path.applying(CGAffineTransform(a: tailOnRight ? 1 : -1, b: 0, c: 0, d: 1,
                                             tx: tailOnRight ? bounds.minX : bounds.maxX, ty: bounds.minY))
    }
}
