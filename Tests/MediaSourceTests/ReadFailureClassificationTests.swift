#if DEBUG
import Foundation
import Testing
@testable import MediaSource

@Suite(.serialized)
struct ReadFailureClassificationTests {
    @Test("retryable and permanent HTTP statuses map to typed read failures", arguments: [
        (408, MediaSourceReadFailure?.some(.transportInterrupted)), (429, .transportInterrupted),
        (500, .transportInterrupted), (502, .transportInterrupted), (503, .transportInterrupted), (504, .transportInterrupted),
        (403, .accessDenied), (404, .resourceMissing), (416, .invalidData), (418, nil)
    ])
    func statusClassification(status: Int, expected: MediaSourceReadFailure?) {
        #expect(MediaSourceReadFailure(httpStatusCode: status) == expected)
    }
}
#endif
