import CoreGraphics
@testable import DesignSystem
import Testing

struct FlowGridLayoutTests {
    private let card = CGSize(width: 100, height: 50)

    @Test("cards wrap to the next row only when the next card no longer fits")
    func cardsWrapAtTheWidth() {
        let arrangement = FlowGridLayout.arrange(sizes: Array(repeating: card, count: 5), width: 320, spacing: 10)
        #expect(arrangement.origins == [CGPoint(x: 0, y: 0), CGPoint(x: 110, y: 0), CGPoint(x: 220, y: 0), CGPoint(x: 0, y: 60), CGPoint(x: 110, y: 60)])
        #expect(arrangement.totalHeight == 110)
    }

    @Test("a narrower width moves cards without changing their order")
    func narrowerWidthKeepsOrder() {
        let wide = FlowGridLayout.arrange(sizes: Array(repeating: card, count: 4), width: 450, spacing: 10)
        let narrow = FlowGridLayout.arrange(sizes: Array(repeating: card, count: 4), width: 230, spacing: 10)
        #expect(wide.origins.count == narrow.origins.count)
        #expect(wide.totalHeight == 50)
        #expect(narrow.totalHeight == 110)
        #expect(narrow.origins[2] == CGPoint(x: 0, y: 60))
    }

    @Test("a full row is justified: the remainder widens the gaps and the last card ends at the width")
    func fullRowsAreJustified() {
        let arrangement = FlowGridLayout.arrange(sizes: Array(repeating: card, count: 5), width: 370, spacing: 10)
        #expect(arrangement.origins[2].x == 270)
        #expect(arrangement.origins[3] == CGPoint(x: 0, y: 60))
        #expect(arrangement.origins[4].x == 135)
    }

    @Test("gaps never shrink below the base spacing and a single column stays at the leading edge")
    func gapsKeepTheBaseSpacing() {
        #expect(FlowGridLayout.arrange(sizes: Array(repeating: card, count: 2), width: 210, spacing: 10).origins[1].x == 110)
        #expect(FlowGridLayout.arrange(sizes: Array(repeating: card, count: 2), width: 150, spacing: 10).origins[1] == CGPoint(x: 0, y: 60))
    }

    @Test("cached height and arrangement match direct arrangement for uniform and mixed card heights")
    func cachedLayoutParity() {
        let uniformSizes = Array(repeating: CGSize(width: 180, height: 310), count: 23)
        var uniformCache = FlowGridLayout.Cache(sizes: uniformSizes)
        #expect(uniformCache.uniformHeight == 310)
        for width in [CGFloat(200), 400, 780, 1120, 1440] {
            let expected = FlowGridLayout.arrange(sizes: uniformSizes, width: width, spacing: 16)
            #expect(uniformCache.totalHeight(for: width, spacing: 16) == expected.totalHeight)
            #expect(uniformCache.totalHeight(for: width, spacing: 16) == expected.totalHeight)
            #expect(uniformCache.arrangement(for: width, spacing: 16) == expected)
        }

        let mixedSizes = [
            CGSize(width: 180, height: 220),
            CGSize(width: 180, height: 280),
            CGSize(width: 180, height: 200),
            CGSize(width: 180, height: 310),
            CGSize(width: 180, height: 240)
        ]
        var mixedCache = FlowGridLayout.Cache(sizes: mixedSizes)
        #expect(mixedCache.uniformHeight == nil)
        for width in [CGFloat(220), 500, 900] {
            let expected = FlowGridLayout.arrange(sizes: mixedSizes, width: width, spacing: 16)
            #expect(mixedCache.totalHeight(for: width, spacing: 16) == expected.totalHeight)
            #expect(mixedCache.arrangement(for: width, spacing: 16) == expected)
        }
    }

    @Test("500-card cached layout stays fast across width changes")
    func fiveHundredCardLayoutBenchmark() {
        let sizes = Array(repeating: CGSize(width: 180, height: 320), count: 500)
        var cache = FlowGridLayout.Cache(sizes: sizes)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for step in 0..<30 {
                let width = CGFloat(900 + step * 10)
                let height = cache.totalHeight(for: width, spacing: 16)
                #expect(height > 0)
            }
            let arrangement = cache.arrangement(for: 1200, spacing: 16)
            #expect(arrangement.origins.count == 500)
        }
        #expect(elapsed < .milliseconds(50))
    }
}
