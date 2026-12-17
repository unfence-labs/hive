import Testing
@testable import HiveMobileStoresCore

struct TranscriptFollowTests {
    /// Applies geometry changes in order and returns, for each, whether the
    /// transcript should scroll to its bottom.
    private func scrollsToBottom(
        _ follow: inout TranscriptFollow,
        after changes: [(isNearBottom: Bool, sizeChanged: Bool, isScrolling: Bool)]
    ) -> [Bool] {
        changes.map {
            follow.geometryChanged(
                isNearBottom: $0.isNearBottom,
                sizeChanged: $0.sizeChanged,
                isScrolling: $0.isScrolling
            )
        }
    }

    @Test
    func growthBelowAFollowingTranscriptKeepsFollowing() {
        var follow = TranscriptFollow()

        // A large message lands far below, then its rows grow to their real height.
        let scrolls = scrollsToBottom(&follow, after: [
            (isNearBottom: false, sizeChanged: true, isScrolling: false),
            (isNearBottom: false, sizeChanged: true, isScrolling: false)
        ])

        #expect(scrolls == [true, true])
        #expect(follow.followsBottom)
    }

    @Test
    func scrollingAwayStopsFollowing() {
        var follow = TranscriptFollow()

        // The viewport leaves the bottom, then new content arrives below.
        let scrolls = scrollsToBottom(&follow, after: [
            (isNearBottom: false, sizeChanged: false, isScrolling: false),
            (isNearBottom: false, sizeChanged: true, isScrolling: false)
        ])

        #expect(scrolls == [false, false])
        #expect(!follow.followsBottom)
    }

    @Test
    func scrollingBackToTheBottomResumesFollowing() {
        var follow = TranscriptFollow()

        // Away, back to the bottom (no reason to scroll), then growth.
        let scrolls = scrollsToBottom(&follow, after: [
            (isNearBottom: false, sizeChanged: false, isScrolling: false),
            (isNearBottom: true, sizeChanged: false, isScrolling: false),
            (isNearBottom: false, sizeChanged: true, isScrolling: false)
        ])

        #expect(scrolls == [false, false, true])
        #expect(follow.followsBottom)
    }

    @Test
    func rowsResizedByAScrollNeverPullTheTranscriptDown() {
        var follow = TranscriptFollow()

        // Scrolling up from the bottom while a row resizes in the same pass.
        let scrolls = scrollsToBottom(&follow, after: [
            (isNearBottom: false, sizeChanged: true, isScrolling: true),
            (isNearBottom: false, sizeChanged: true, isScrolling: false)
        ])

        #expect(scrolls == [false, false])
        #expect(!follow.followsBottom)
    }

    @Test
    func detachedTranscriptStaysPutUntilTheBottomIsBackInReach() {
        var follow = TranscriptFollow()
        follow.detach()

        // The expanded row pushed the bottom away; collapsing it brings it back.
        let scrolls = scrollsToBottom(&follow, after: [
            (isNearBottom: false, sizeChanged: true, isScrolling: false),
            (isNearBottom: true, sizeChanged: true, isScrolling: false)
        ])

        #expect(scrolls == [false, true])
        #expect(follow.followsBottom)
    }

    @Test
    func sendingAMessageReturnsToTheBottom() {
        var follow = TranscriptFollow()
        follow.detach()
        follow.resume()

        // The sent message lands far below the rows being read.
        let scrolls = scrollsToBottom(&follow, after: [
            (isNearBottom: false, sizeChanged: true, isScrolling: false)
        ])

        #expect(scrolls == [true])
    }
}
