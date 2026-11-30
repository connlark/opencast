import SwiftUI

/// A nil proposed width lays everything out on one line. `Layout` is not main-actor
/// isolated, so neither is this type or anything its witnesses call.
nonisolated struct FlowLayout: Layout {
    var spacing: Double = 8
    var alignment: HorizontalAlignment = .center

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let arrangement = arrangement(of: subviews, maxWidth: proposal.width)
        var width: CGFloat = 0
        var height: CGFloat = 0
        for line in arrangement.lines {
            width = max(width, lineWidth(line, sizes: arrangement.sizes))
            height += lineHeight(line, sizes: arrangement.sizes)
        }
        height += CGFloat(spacing) * CGFloat(max(0, arrangement.lines.count - 1))
        return CGSize(width: width, height: height)
    }

    // Lines are rebuilt from the proposal, not the bounds, so placement
    // breaks exactly where `sizeThatFits` did; the bounds only align them.
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrangement(of: subviews, maxWidth: proposal.width)
        let gap = CGFloat(spacing)
        var y = bounds.minY
        for line in arrangement.lines {
            let height = lineHeight(line, sizes: arrangement.sizes)
            var x = lineStart(width: lineWidth(line, sizes: arrangement.sizes), in: bounds)
            for offset in line {
                let size = arrangement.sizes[offset]
                subviews[subviews.startIndex + offset].place(
                    at: CGPoint(x: x, y: y + (height - size.height) / 2),
                    proposal: ProposedViewSize(size)
                )
                x += size.width + gap
            }
            y += height + gap
        }
    }

    /// A line always takes at least one subview, so a zero width yields one subview per line.
    private func arrangement(
        of subviews: Subviews,
        maxWidth: CGFloat?
    ) -> (sizes: [CGSize], lines: [Range<Int>]) {
        let limit = maxWidth ?? .infinity
        let gap = CGFloat(spacing)
        var sizes: [CGSize] = []
        sizes.reserveCapacity(subviews.count)
        var lines: [Range<Int>] = []
        var lineStart = 0
        var currentWidth: CGFloat = 0

        for (offset, subview) in subviews.enumerated() {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > limit {
                size = subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
                size.width = min(size.width, limit)
            }
            sizes.append(size)

            if offset == lineStart {
                currentWidth = size.width
            } else if currentWidth + gap + size.width > limit {
                lines.append(lineStart..<offset)
                lineStart = offset
                currentWidth = size.width
            } else {
                currentWidth += gap + size.width
            }
        }
        if lineStart < sizes.count {
            lines.append(lineStart..<sizes.count)
        }
        return (sizes, lines)
    }

    private func lineStart(width: CGFloat, in bounds: CGRect) -> CGFloat {
        if alignment == .leading {
            return bounds.minX
        }
        if alignment == .trailing {
            return bounds.maxX - width
        }
        return bounds.minX + (bounds.width - width) / 2
    }

    private func lineWidth(_ line: Range<Int>, sizes: [CGSize]) -> CGFloat {
        var width = CGFloat(spacing) * CGFloat(max(0, line.count - 1))
        for offset in line {
            width += sizes[offset].width
        }
        return width
    }

    private func lineHeight(_ line: Range<Int>, sizes: [CGSize]) -> CGFloat {
        var height: CGFloat = 0
        for offset in line {
            height = max(height, sizes[offset].height)
        }
        return height
    }
}
