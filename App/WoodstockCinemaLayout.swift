import SwiftUI

/// Edge-to-edge asymmetric Woodstock split-screen layout filling 100% of the viewport with zero
/// scrolling:
/// - 1 camera: 100%
/// - 2 cameras: 60% / 40%
/// - 3 cameras: 60% hero + 2 stacked right panes (55% / 45%)
/// - 4 cameras (Woodstock cinema split): Row 1 = 62% / 38%, Row 2 = 38% / 62%
/// - 5+ cameras: alternating 62%/38% and 38%/62% rows filling viewport height evenly.
struct WoodstockCinemaLayout: Layout {
    var gutter: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let count = subviews.count
        guard count > 0 else { return }

        let w = bounds.width
        let h = bounds.height
        let g = gutter

        func place(_ subview: LayoutSubview, rect: CGRect) {
            let safeW = max(0, rect.width)
            let safeH = max(0, rect.height)
            subview.place(
                at: CGPoint(x: rect.minX, y: rect.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: safeW, height: safeH)
            )
        }

        switch count {
        case 1:
            place(subviews[0], rect: bounds)

        case 2:
            if w >= h {
                let leftW = (w - g) * 0.60
                let rightW = w - g - leftW
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: leftW, height: h))
                place(subviews[1], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY, width: rightW, height: h))
            } else {
                let topH = (h - g) * 0.58
                let botH = h - g - topH
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: w, height: topH))
                place(subviews[1], rect: CGRect(x: bounds.minX, y: bounds.minY + topH + g, width: w, height: botH))
            }

        case 3:
            if w >= h {
                let leftW = (w - g) * 0.60
                let rightW = w - g - leftW
                let topRightH = (h - g) * 0.55
                let botRightH = h - g - topRightH
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: leftW, height: h))
                place(subviews[1], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY, width: rightW, height: topRightH))
                place(subviews[2], rect: CGRect(x: bounds.minX + leftW + g, y: bounds.minY + topRightH + g, width: rightW, height: botRightH))
            } else {
                let topH = (h - g) * 0.54
                let botH = h - g - topH
                let botLeftW = (w - g) * 0.42
                let botRightW = w - g - botLeftW
                place(subviews[0], rect: CGRect(x: bounds.minX, y: bounds.minY, width: w, height: topH))
                place(subviews[1], rect: CGRect(x: bounds.minX, y: bounds.minY + topH + g, width: botLeftW, height: botH))
                place(subviews[2], rect: CGRect(x: bounds.minX + botLeftW + g, y: bounds.minY + topH + g, width: botRightW, height: botH))
            }

        default:
            // 4+ cameras: exact Woodstock alternating 62%/38% and 38%/62% rows filling 100% height.
            let rows = (count + 1) / 2
            let totalGutterH = g * CGFloat(max(0, rows - 1))
            let rowH = (h - totalGutterH) / CGFloat(rows)
            var index = 0
            for row in 0..<rows {
                let y = bounds.minY + CGFloat(row) * (rowH + g)
                let remaining = count - index
                if remaining == 1 {
                    place(subviews[index], rect: CGRect(x: bounds.minX, y: y, width: w, height: rowH))
                    index += 1
                } else {
                    let leftRatio: CGFloat = row.isMultiple(of: 2) ? 0.62 : 0.38
                    let leftW = (w - g) * leftRatio
                    let rightW = w - g - leftW
                    place(subviews[index], rect: CGRect(x: bounds.minX, y: y, width: leftW, height: rowH))
                    place(subviews[index + 1], rect: CGRect(x: bounds.minX + leftW + g, y: y, width: rightW, height: rowH))
                    index += 2
                }
            }
        }
    }
}
