import CoreGraphics
@testable import DesignSystem
import Testing
import SwiftUI

@Suite("Anchored menu geometry")
struct AnchoredMenuPlacementTests {
    @MainActor
    @Test("A parent click closes the child without opening another until the next click", arguments: ["audio", "speed"])
    func parentClickClosesChild(key: String) throws {
        let menu = AnchoredMenuPresentation()
        menu.present(key: "more", source: .zero) { Text("Categories") }
        menu.presentSubmenu(key: "audio", source: .zero) { Text("Audio") }
        #expect(menu.selectedSubmenu == "audio")
        let closing = try #require(menu.child)
        menu.presentSubmenu(key: key, source: .zero) { Text("New options") }
        #expect(menu.isPresented && menu.selectedSubmenu == nil)
        menu.presentSubmenu(key: "episodes", source: .zero) { Text("Rapid click") }
        menu.finished(closing.id)
        #expect(menu.child == nil && menu.isPresented)
        menu.presentSubmenu(key: key, source: .zero) { Text("New options") }
        #expect(menu.selectedSubmenu == key)
    }

    @MainActor
    @Test("An outside click closes both menus regardless of animation completion order", arguments: [true, false])
    func outsideClickClosesBoth(rootFinishesFirst: Bool) throws {
        let menu = AnchoredMenuPresentation(); var dismissed = 0
        menu.present(key: "more", source: .zero, onDismiss: { dismissed += 1 }, content: { Text("Categories") })
        menu.presentSubmenu(key: "audio", source: .zero) { Text("Audio") }
        #expect(menu.selectedSubmenu == "audio")
        let root = try #require(menu.root); let child = try #require(menu.child)
        menu.dismiss()
        #expect(!menu.isPresented && menu.selectedSubmenu == nil)
        menu.presentSubmenu(key: "speed", source: .zero) { Text("Blocked opening") }
        for id in rootFinishesFirst ? [root.id, child.id] : [child.id, root.id] { menu.finished(id) }
        #expect(!menu.isActive && menu.child == nil && dismissed == 1)
    }

    @Test("menu sizing, hover regions, container corners, root trigger avoidance, and submenu placement")
    func sizingHoverCornersAndPlacementContracts() {
        #expect(AnchoredMenuSizing.content.width(idealContentWidth: 80, availableWidth: 800) == 196)
        #expect(AnchoredMenuSizing.content.width(idealContentWidth: 250, availableWidth: 800) == 266)
        #expect(AnchoredMenuSizing.content.width(idealContentWidth: 900, availableWidth: 800) == 376)
        #expect(AnchoredMenuSizing.content.width(idealContentWidth: 900, availableWidth: 150) == 150)
        #expect(AnchoredMenuSizing.content.height(contentHeight: 60, availableHeight: 800) == 76)
        #expect(AnchoredMenuSizing.content.height(contentHeight: 240, availableHeight: 800) == 256)
        #expect(AnchoredMenuSizing.content.height(contentHeight: 900, availableHeight: 800) == 420)
        #expect(AnchoredMenuSizing.content.height(contentHeight: 900, availableHeight: 200) == 200)
        #expect(AnchoredMenuSizing.grid(itemCount: 2).width(idealContentWidth: 0, availableWidth: 800) == 196)
        #expect(AnchoredMenuSizing.grid(itemCount: 4).width(idealContentWidth: 0, availableWidth: 800) == 256)
        #expect(AnchoredMenuSizing.grid(itemCount: 300).width(idealContentWidth: 0, availableWidth: 800) == 376)
        #expect(AnchoredMenuSizing.fixed(width: 520).width(idealContentWidth: 0, availableWidth: 800) == 520)
        #expect(AnchoredMenuSizing.fixed(width: 520).height(contentHeight: 500, availableHeight: 800) == 516)

        let numTarget = CGRect(x: 0, y: 0, width: 60, height: 60); let numVis = CGRect(x: 8, y: 8, width: 44, height: 44)
        let numHover = EnchronHoverRegion(DesignTokens.ShapeToken.menuNumber, insets: .init(top: DesignTokens.Spacing.xs, leading: DesignTokens.Spacing.xs, bottom: DesignTokens.Spacing.xs,
            trailing: DesignTokens.Spacing.xs)).path(in: numTarget)
        #expect(numHover == DesignTokens.ShapeToken.menuNumber.path(in: numVis) && numHover.boundingRect == numVis
            && DesignTokens.ShapeToken.menuNumberTarget.path(in: numTarget).boundingRect == numTarget)

        let rowTarget = CGRect(x: 0, y: 0, width: 180, height: 60)
        let rowHover = EnchronHoverRegion(DesignTokens.ShapeToken.menuRow, insets: .init(top: DesignTokens.Menu.rowVerticalInset, leading: DesignTokens.Menu.rowVisualInset,
            bottom: DesignTokens.Menu.rowVerticalInset, trailing: DesignTokens.Menu.rowVisualInset)).path(in: rowTarget)
        #expect(DesignTokens.Menu.rowVisualHeight == 44 && rowHover.boundingRect == CGRect(x: 2, y: 8, width: 176, height: 44) && !rowHover.contains(CGPoint(x: 90,
            y: 1)) && DesignTokens.ShapeToken.menuRow.path(in: rowTarget).contains(CGPoint(x: 90, y: 1)))

        let vmTarget = CGRect(x: 0, y: 0, width: 44, height: 60)
        let vmHover = EnchronHoverRegion(Circle(), insets: .init(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0)).path(in: vmTarget)
        #expect(vmHover.boundingRect == CGRect(x: 0, y: 8, width: 44, height: 44) && !vmHover.contains(CGPoint(x: 22, y: 1)) && Rectangle().path(in: vmTarget).contains(CGPoint(x: 22, y: 1)))

        #expect(DesignTokens.ShapeToken.menu().radius == 38 && DesignTokens.ShapeToken.menu(containerRadii: .init(topLeading: 46, bottomLeading: 30, bottomTrailing: 30,
            topTrailing: 40)).radius == 46)
        let menuRect = CGRect(x: 0, y: 0, width: 196, height: 76)
        #expect(DesignTokens.ShapeToken.menu().inset(by: 8).path(in: menuRect) == RoundedRectangle(cornerRadius: 30, style: .continuous).path(in: menuRect.insetBy(dx: 8, dy: 8)))
        let rowPath = DesignTokens.ShapeToken.menuRow.path(in: rowTarget)
        #expect(rowPath.contains(CGPoint(x: 1, y: 30)) && !rowPath.contains(CGPoint(x: 1, y: 1)))

        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 900)
        for src in [CGRect(x: 1080, y: 20, width: 60, height: 60), CGRect(x: 20, y: 800, width: 60, height: 60), CGRect(x: 550, y: 400, width: 60, height: 60)] {
            for edge in AnchoredMenuPlacement.Edge.allCases {
                let p = AnchoredMenuPlacement.root(source: src, size: CGSize(width: 200, height: 256), bounds: bounds, preferredEdge: edge)
                #expect(bounds.contains(p.frame) && p.frame(at: 0).width == 20 && p.frame(at: 1) == p.frame)
                for step in 0...120 { #expect(!p.frame(at: CGFloat(step) / 100).intersects(src)) }
            }
        }

        let parent = CGRect(x: 900, y: 150, width: 200, height: 256)
        let rightSub = AnchoredMenuPlacement.submenu(source: CGRect(x: 908, y: 218, width: 184, height: 60), parent: parent, size: CGSize(width: 200, height: 300), bounds: CGRect(x: 0, y: 0,
            width: 1120, height: 800))
        #expect(rightSub.edge == .leading && rightSub.frame == CGRect(x: 708, y: 98, width: 200, height: 300))
        for step in 0...120 { let ov = parent.intersection(rightSub.frame(at: CGFloat(step) / 100)); #expect(ov.isNull || ov.width <= 8.000001) }

        let leftSub = AnchoredMenuPlacement.submenu(source: CGRect(x: 28, y: 28, width: 184, height: 60), parent: CGRect(x: 20, y: 20, width: 200, height: 256), size: CGSize(width: 200,
            height: 300), bounds: CGRect(x: 0, y: 0, width: 1120, height: 800))
        #expect(leftSub.edge == .trailing && leftSub.frame == CGRect(x: 212, y: 0, width: 200, height: 300))

        let tallSub = AnchoredMenuPlacement.submenu(source: CGRect(x: 860, y: 544, width: 180, height: 60), parent: CGRect(x: 852, y: 356, width: 196, height: 256), size: CGSize(width: 376,
            height: 420), bounds: CGRect(x: 0, y: 0, width: 1496, height: 1064))
        #expect(tallSub.frame == CGRect(x: 1040, y: 192, width: 376, height: 420) && tallSub.frame.maxY == 612)
    }
}
