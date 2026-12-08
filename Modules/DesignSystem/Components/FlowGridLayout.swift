import SwiftUI

struct FlowGridItemSizeKey: LayoutValueKey {
    static let defaultValue: CGSize? = nil
}

public struct FlowGridLayout: Layout {
    public struct Cache {
        public var sizes: [CGSize] = []
        var maxCardWidth: CGFloat = 0
        var uniformHeight: CGFloat?
        var cachedWidth: CGFloat?
        var cachedSpacing: CGFloat?
        var cachedTotalHeight: CGFloat = 0
        var cachedArrangement: Arrangement?

        public init(sizes: [CGSize] = []) {
            update(sizes: sizes)
        }

        mutating func update(from subviews: Subviews) {
            let count = subviews.count
            var changed = sizes.count != count
            if sizes.capacity < count { sizes.reserveCapacity(count) }
            if changed {
                sizes.removeAll(keepingCapacity: true)
            }
            var maxWidth: CGFloat = 0
            var firstHeight: CGFloat?
            var heightsUniform = true
            for index in 0..<count {
                let subview = subviews[index]
                let measured = subview[FlowGridItemSizeKey.self] ?? subview.sizeThatFits(.unspecified)
                if changed {
                    sizes.append(measured)
                } else if sizes[index] != measured {
                    sizes[index] = measured
                    changed = true
                }
                if measured.width > maxWidth { maxWidth = measured.width }
                if let expectedHeight = firstHeight {
                    if measured.height != expectedHeight { heightsUniform = false }
                } else {
                    firstHeight = measured.height
                }
            }
            maxCardWidth = maxWidth
            uniformHeight = heightsUniform ? firstHeight : nil
            if changed {
                cachedWidth = nil
                cachedSpacing = nil
                cachedTotalHeight = 0
                cachedArrangement = nil
            }
        }

        public mutating func update(sizes newSizes: [CGSize]) {
            let changed = sizes != newSizes
            sizes = newSizes
            var maxWidth: CGFloat = 0
            var firstHeight: CGFloat?
            var heightsUniform = true
            for size in newSizes {
                if size.width > maxWidth { maxWidth = size.width }
                if let expectedHeight = firstHeight {
                    if size.height != expectedHeight { heightsUniform = false }
                } else {
                    firstHeight = size.height
                }
            }
            maxCardWidth = maxWidth
            uniformHeight = heightsUniform ? firstHeight : nil
            if changed {
                cachedWidth = nil
                cachedSpacing = nil
                cachedTotalHeight = 0
                cachedArrangement = nil
            }
        }

        mutating func totalHeight(for width: CGFloat, spacing: CGFloat) -> CGFloat {
            if cachedWidth == width && cachedSpacing == spacing {
                return cachedTotalHeight
            }
            if sizes.isEmpty {
                cachedWidth = width
                cachedSpacing = spacing
                cachedTotalHeight = 0
                cachedArrangement = nil
                return 0
            }
            if let height = uniformHeight {
                let columns = FlowGridLayout.columns(fitting: width, cardWidth: maxCardWidth, spacing: spacing)
                let rows = (sizes.count + columns - 1) / columns
                let total = CGFloat(rows) * height + CGFloat(rows - 1) * spacing
                cachedWidth = width
                cachedSpacing = spacing
                cachedTotalHeight = total
                cachedArrangement = nil
                return total
            }
            let arrangement = FlowGridLayout.arrange(sizes: sizes, width: width, spacing: spacing, maxCardWidth: maxCardWidth)
            cachedWidth = width
            cachedSpacing = spacing
            cachedTotalHeight = arrangement.totalHeight
            cachedArrangement = arrangement
            return arrangement.totalHeight
        }

        mutating func arrangement(for width: CGFloat, spacing: CGFloat) -> Arrangement {
            if cachedWidth == width, cachedSpacing == spacing, let cachedArrangement {
                return cachedArrangement
            }
            let arrangement = FlowGridLayout.arrange(sizes: sizes, width: width, spacing: spacing, maxCardWidth: maxCardWidth)
            cachedWidth = width
            cachedSpacing = spacing
            cachedTotalHeight = arrangement.totalHeight
            cachedArrangement = arrangement
            return arrangement
        }
    }

    public struct Arrangement: Equatable {
        public var origins: [CGPoint]
        public var totalHeight: CGFloat
    }

    private let spacing: CGFloat
    public init(spacing: CGFloat) { self.spacing = spacing }

    public func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache()
        cache.update(from: subviews)
        return cache
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.update(from: subviews)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? cache.maxCardWidth
        return CGSize(width: width, height: cache.totalHeight(for: width, spacing: spacing))
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let count = min(subviews.count, cache.sizes.count)
        guard count > 0 else { return }
        if let height = cache.uniformHeight {
            let columns = Self.columns(fitting: bounds.width, cardWidth: cache.maxCardWidth, spacing: spacing)
            let pitch = cache.maxCardWidth + Self.justifiedSpacing(width: bounds.width, cardWidth: cache.maxCardWidth, columns: columns, spacing: spacing)
            let rowStep = height + spacing
            var column = 0
            var y = bounds.minY
            for index in 0..<count {
                if column == columns {
                    column = 0
                    y += rowStep
                }
                subviews[index].place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * pitch, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(cache.sizes[index])
                )
                column += 1
            }
            return
        }
        let arrangement = cache.arrangement(for: bounds.width, spacing: spacing)
        for index in 0..<min(count, arrangement.origins.count) {
            let origin = arrangement.origins[index]
            subviews[index].place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(cache.sizes[index])
            )
        }
    }

    public static func arrange(sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> Arrangement {
        var maxCardWidth: CGFloat = 0
        for size in sizes where size.width > maxCardWidth {
            maxCardWidth = size.width
        }
        return arrange(sizes: sizes, width: width, spacing: spacing, maxCardWidth: maxCardWidth)
    }

    static func arrange(sizes: [CGSize], width: CGFloat, spacing: CGFloat, maxCardWidth: CGFloat) -> Arrangement {
        var origins: [CGPoint] = []
        origins.reserveCapacity(sizes.count)
        let columns = Self.columns(fitting: width, cardWidth: maxCardWidth, spacing: spacing)
        let pitch = maxCardWidth + Self.justifiedSpacing(width: width, cardWidth: maxCardWidth, columns: columns, spacing: spacing)
        var column = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for size in sizes {
            if column == columns { column = 0; y += rowHeight + spacing; rowHeight = 0 }
            origins.append(CGPoint(x: CGFloat(column) * pitch, y: y))
            column += 1
            if size.height > rowHeight { rowHeight = size.height }
        }
        return Arrangement(origins: origins, totalHeight: sizes.isEmpty ? 0 : y + rowHeight)
    }

    static func columns(fitting width: CGFloat, cardWidth: CGFloat, spacing: CGFloat) -> Int {
        cardWidth > 0 ? max(Int(((width + spacing) / (cardWidth + spacing)).rounded(.down)), 1) : 1
    }

    static func justifiedSpacing(width: CGFloat, cardWidth: CGFloat, columns: Int, spacing: CGFloat) -> CGFloat {
        columns > 1 ? max((width - CGFloat(columns) * cardWidth) / CGFloat(columns - 1), spacing) : spacing
    }
}
