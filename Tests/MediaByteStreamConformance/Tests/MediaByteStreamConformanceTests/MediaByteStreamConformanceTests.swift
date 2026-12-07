import Foundation
import MediaSource
import Testing

@Suite(.serialized)
struct MediaByteStreamConformanceTests {
    @Test("request and source shapes satisfy the byte-range contract", arguments: RequestShape.allCases, SourceShape.allCases)
    func requestSourceMatrix(request: RequestShape, source: SourceShape) async throws {
        let response = try await observe(source: ConformanceByteRangeSource(shape: source), request: request, readChunkSize: 3)
        let expected = ExpectedHTTPResponse.for(request: request, source: source)
        #expect(response.statusCode == expected.statusCode)
        #expect(response.contentRange == expected.contentRange)
        #expect(response.contentLength == expected.contentLength)
        #expect(response.body == expected.body)
    }

    @Test("zero directory length cannot reject a nonzero range")
    func zeroLengthHintRemainsNonAuthoritative() async throws {
        let source = ConformanceByteRangeSource(shape: .zeroLengthHint)
        let response = try await observe(source: source, request: .openEnded, readChunkSize: 3)
        #expect(response.statusCode == 206 && response.contentRange == "bytes 4-9/10" && response.body == Data("456789".utf8))
        #expect(source.requestedRanges.first?.lowerBound == 4)
    }

    @Test("open range continues after the first bounded source response")
    func openRangeDoesNotStopAtFirstResponseBody() async throws {
        let source = ConformanceByteRangeSource(shape: .unknownLengthSeekable, behavior: .limitEveryRead(to: 2))
        let response = try await observe(source: source, request: .openEnded, readChunkSize: 4)
        #expect(response.statusCode == 206 && response.contentRange == "bytes 4-9/10" && response.body == Data("456789".utf8))
        #expect(source.requestedRanges.count >= 3 && source.requestedRanges.allSatisfy { $0.upperBound - $0.lowerBound <= 4 })
    }

    @Test("padded out-of-bounds bytes cannot make a range satisfiable")
    func paddedOutOfBoundsReadIsRejected() async throws {
        let source = ConformanceByteRangeSource(shape: .largeLengthHint, behavior: .padPastEnd(with: 0))
        let response = try await observe(source: source, request: .startsAtLength, readChunkSize: 4)
        #expect(source.requestedRanges == [10..<14] && response.statusCode == 416 && response.contentRange == "bytes */10" && response.body.isEmpty)
    }

    @Test("a source truncation cannot become a successful short response")
    func truncatedRangeFailsTheTransfer() async throws {
        let source = ConformanceByteRangeSource(shape: .unknownLengthSeekable, behavior: .truncateAndFail(at: 6))
        do {
            _ = try await observe(source: source, request: .closed, readChunkSize: 3)
            Issue.record("the server completed a response after the source truncated its range")
        } catch {
            #expect(source.requestedRanges == [2..<5, 5..<7, 6..<7])
        }
    }

    @Test("HEAD publishes only a length learned from a source response")
    func headUsesOnlyPreviouslyObservedSourceLength() async throws {
        let source = ConformanceByteRangeSource(shape: .largeLengthHint)
        let server = MediaByteStreamServer(readChunkSize: 3)
        let handle = try await server.register(source: source, filename: "contract.bin")
        defer { handle.release() }
        do {
            let firstHead = try await sendConformanceRequest(.head, to: handle.url)
            #expect(firstHead.statusCode == 200 && firstHead.contentLength == nil && source.requestedRanges.isEmpty)
            #expect(try await sendConformanceRequest(.range("bytes=2-5"), to: handle.url).contentRange == "bytes 2-5/10")
            let learnedHead = try await sendConformanceRequest(.head, to: handle.url)
            #expect(learnedHead.statusCode == 200 && learnedHead.contentLength == 10)
            await server.stopAndWait()
        } catch {
            await server.stopAndWait()
            throw error
        }
    }

    @Test("registration preserves every demux buffer declaration", arguments: [MediaByteBufferDepth.none, .automatic, .bytes(64 * 1_024)])
    func registrationPreservesBufferDepth(_ depth: MediaByteBufferDepth) async throws {
        let server = MediaByteStreamServer(readChunkSize: 4)
        let handle = try await server.register(source: ConformanceByteRangeSource(payload: "0"), filename: "policy.bin", preferredBufferDepth: depth)
        defer { handle.release() }
        #expect(handle.preferredBufferDepth == depth)
        await server.stopAndWait()
    }
}

enum RequestShape: String, CaseIterable, Sendable, CustomStringConvertible {
    case noRange, closed, openEnded, zeroBasedOpenEnded, suffix, lastByte, endPastLength, startsAtLength, beyondLength, multipleRanges
    var description: String { rawValue }
    var request: ConformanceHTTPRequest {
        switch self {
        case .noRange:
            .get
        case .closed:
            .range("bytes=2-6")
        case .openEnded:
            .range("bytes=4-")
        case .zeroBasedOpenEnded:
            .range("bytes=0-")
        case .suffix:
            .range("bytes=-3")
        case .lastByte:
            .range("bytes=9-9")
        case .endPastLength:
            .range("bytes=8-14")
        case .startsAtLength:
            .range("bytes=10-")
        case .beyondLength:
            .range("bytes=12-14")
        case .multipleRanges:
            .range("bytes=0-1,4-5")
        }
    }
}

enum SourceShape: String, CaseIterable, Sendable, CustomStringConvertible {
    case knownLength, unknownLengthSeekable, zeroLengthHint, smallLengthHint, largeLengthHint, sequential
    var description: String { rawValue }
    func attributes(actualLength: Int64) -> MediaByteStreamAttributes {
        let hinted: Int64? = switch self {
        case .knownLength:
            actualLength
        case .unknownLengthSeekable, .sequential:
            nil
        case .zeroLengthHint:
            0
        case .smallLengthHint:
            6
        case .largeLengthHint:
            14
        }
        return MediaByteStreamAttributes(contentLength: hinted, supportsSeeking: self != .sequential, isLive: self == .sequential)
    }
}

private struct ExpectedHTTPResponse: Sendable {
    let statusCode: Int
    let contentRange: String?
    let contentLength: Int?
    let body: Data

    static func `for`(request: RequestShape, source: SourceShape) -> Self {
        if source == .sequential {
            switch request {
            case .noRange, .zeroBasedOpenEnded:
                return Self(200, nil, nil, "0123456789")
            default:
                return Self(416, nil, 0, "")
            }
        }
        switch request {
        case .noRange:
            return Self(200, nil, 10, "0123456789")
        case .closed:
            return Self(206, "bytes 2-6/10", 5, "23456")
        case .openEnded:
            return Self(206, "bytes 4-9/10", 6, "456789")
        case .zeroBasedOpenEnded:
            return Self(206, "bytes 0-9/10", 10, "0123456789")
        case .suffix:
            return Self(206, "bytes 7-9/10", 3, "789")
        case .lastByte:
            return Self(206, "bytes 9-9/10", 1, "9")
        case .endPastLength:
            return Self(206, "bytes 8-9/10", 2, "89")
        case .startsAtLength, .beyondLength:
            return Self(416, "bytes */10", 0, "")
        case .multipleRanges:
            return Self(416, nil, 0, "")
        }
    }

    private init(_ statusCode: Int, _ contentRange: String?, _ contentLength: Int?, _ body: String) {
        self.statusCode = statusCode
        self.contentRange = contentRange
        self.contentLength = contentLength
        self.body = Data(body.utf8)
    }
}

enum ConformanceSourceBehavior: Sendable {
    case normal
    case limitEveryRead(to: Int)
    case padPastEnd(with: UInt8)
    case truncateAndFail(at: Int64)
}

final class ConformanceByteRangeSource: MediaByteRangeSource, @unchecked Sendable {
    private enum TruncationError: Error { case upstreamTruncated }

    let byteStreamAttributes: MediaByteStreamAttributes
    private let payload: Data
    private let shape: SourceShape
    private let behavior: ConformanceSourceBehavior
    private let customRead: (@Sendable (Range<Int64>) async throws -> MediaByteRangeRead)?
    private let lock = NSLock()
    private var ranges: [Range<Int64>] = []

    var requestedRanges: [Range<Int64>] { lock.withLock { ranges } }

    init(
        payload: String = "0123456789",
        shape: SourceShape = .knownLength,
        announcedLength: Int64? = nil,
        behavior: ConformanceSourceBehavior = .normal,
        customRead: (@Sendable (Range<Int64>) async throws -> MediaByteRangeRead)? = nil
    ) {
        self.payload = Data(payload.utf8)
        self.shape = shape
        self.behavior = behavior
        self.customRead = customRead
        byteStreamAttributes = shape.attributes(actualLength: announcedLength ?? Int64(self.payload.count))
    }

    func read(in range: Range<Int64>) async throws -> MediaByteRangeRead {
        lock.withLock { ranges.append(range) }
        if let customRead { return try await customRead(range) }
        if case .truncateAndFail(let breakpoint) = behavior, range.lowerBound >= breakpoint { throw TruncationError.upstreamTruncated }
        let actualUpper = Int64(payload.count)
        let readableUpper: Int64 = if case .truncateAndFail(let bp) = behavior { min(actualUpper, bp) } else { actualUpper }
        let lower = min(max(0, range.lowerBound), readableUpper)
        var upper = min(max(lower, range.upperBound), readableUpper)
        if case .limitEveryRead(let limit) = behavior { upper = min(upper, lower + Int64(limit)) }
        var data = Data(payload[Int(lower)..<Int(upper)])
        if case .padPastEnd(let byte) = behavior, data.count < range.count { data.append(Data(repeating: byte, count: range.count - data.count)) }
        return MediaByteRangeRead(data: data, contentLength: shape == .sequential ? nil : actualUpper, supportsSeeking: shape != .sequential)
    }
}

struct ConformanceHTTPObservation: Sendable {
    let statusCode: Int
    let contentRange: String?
    let contentLength: Int?
    let body: Data
}

enum ConformanceHTTPRequest: Sendable {
    case get
    case head
    case range(String)
}

private func observe(source: ConformanceByteRangeSource, request: RequestShape, readChunkSize: Int64) async throws -> ConformanceHTTPObservation {
    let server = MediaByteStreamServer(readChunkSize: readChunkSize)
    let handle = try await server.register(source: source, filename: "contract.bin")
    defer { handle.release() }
    do {
        let response = try await sendConformanceRequest(request.request, to: handle.url)
        await server.stopAndWait()
        return response
    } catch {
        await server.stopAndWait()
        throw error
    }
}

func sendConformanceRequest(_ shape: ConformanceHTTPRequest, to url: URL, timeout: TimeInterval = 3) async throws -> ConformanceHTTPObservation {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeout
    config.timeoutIntervalForResource = timeout
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    switch shape {
    case .get:
        break
    case .head:
        request.httpMethod = "HEAD"
    case .range(let value):
        request.setValue(value, forHTTPHeaderField: "Range")
    }
    let (body, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return ConformanceHTTPObservation(
        statusCode: http.statusCode,
        contentRange: http.value(forHTTPHeaderField: "Content-Range"),
        contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
        body: body
    )
}
