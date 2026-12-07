import Testing
@testable import DesignSystem

struct GridCardPosterStateTests {
    @Test("progress is clamped to the normalized range and rejects non-finite values")
    func progressNormalization() {
        #expect(GridCard.PosterState(artworkURL: nil, watchedProgress: -0.25, unplayedCount: nil).watchedProgress == 0)
        #expect(GridCard.PosterState(artworkURL: nil, watchedProgress: 0.4, unplayedCount: nil).watchedProgress == 0.4)
        #expect(GridCard.PosterState(artworkURL: nil, watchedProgress: 1.25, unplayedCount: nil).watchedProgress == 1)
        #expect(GridCard.PosterState(artworkURL: nil, watchedProgress: .nan, unplayedCount: nil).watchedProgress == nil)
        #expect(GridCard.PosterState(artworkURL: nil, watchedProgress: .infinity, unplayedCount: nil).watchedProgress == nil)
    }

    @Test("unplayed count is present only when positive")
    func unplayedCountNormalization() {
        #expect(GridCard.PosterState(artworkURL: nil, watchedProgress: nil, unplayedCount: -1).unplayedCount == nil)
        #expect(GridCard.PosterState(artworkURL: nil, watchedProgress: nil, unplayedCount: 0).unplayedCount == nil)
        #expect(GridCard.PosterState(artworkURL: nil, watchedProgress: nil, unplayedCount: 3).unplayedCount == 3)
    }
}
