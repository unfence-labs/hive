import Foundation

/// Whether the chat transcript stays on its last row while it grows.
///
/// Following is the user's intent, not a measure of where the viewport sits:
/// a large message landing below, or rows growing from their estimated to
/// their real height, moves the bottom away without the user having left it.
/// Only a scroll ends the follow, and returning to the bottom resumes it.
struct TranscriptFollow: Equatable {
    private(set) var followsBottom = true

    /// The transcript's geometry changed. `sizeChanged` tells a resize (of the
    /// content or the viewport) from a plain scroll; `userIsScrolling` covers
    /// the scroll that resizes rows on its way. Returns whether the transcript
    /// should be scrolled to its bottom now.
    mutating func geometryChanged(isNearBottom: Bool, sizeChanged: Bool, userIsScrolling: Bool) -> Bool {
        if userIsScrolling || !sizeChanged {
            // The viewport moved: follow only if it ended up on the bottom.
            followsBottom = isNearBottom
            return false
        }
        if isNearBottom { followsBottom = true }
        return followsBottom
    }

    /// The user resized a row (a disclosure): the viewport stays on it until
    /// the bottom is back in reach.
    mutating func detach() {
        followsBottom = false
    }

    /// The user sent a message: it shows wherever they were reading.
    mutating func resume() {
        followsBottom = true
    }
}
