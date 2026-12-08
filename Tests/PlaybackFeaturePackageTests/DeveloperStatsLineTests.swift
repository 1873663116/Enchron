import Foundation
import PlaybackCore
import Testing

@testable import Playback

@MainActor
struct DeveloperStatsLineTests {
    private static let mib: UInt64 = 1_048_576

    @Test("developer stats overlay renders memory decomposition, omits absent/zero tags, computes residual, walks host regions, and builds basic groups")
    func developerStatsLineContracts() {
        let fullText = DeveloperStatsLine.text(
            metrics: DeveloperProcessMetrics(
                footprintBytes: 300 * Self.mib, graphicsFootprintBytes: 7 * Int64(Self.mib),
                internalBytes: 120 * Self.mib, untaggedResidualBytes: 160 * Int64(Self.mib),
                ioSurfaceResidentBytes: 150 * Self.mib, coreMediaResidentBytes: 30 * Self.mib
            ),
            sceneUpdatesPerSecond: nil, enqueuedSamplesPerSecond: nil, playback: nil, sessionIsActive: false, showsDetails: true
        )
        let tokens = ["Memory 300MB", "Internal 120MB", "Graphics 7MB", "IOSurface 150MB", "CoreMedia 30MB"]
        for token in tokens { #expect(fullText.contains(token)) }
        let positions = tokens.compactMap { fullText.range(of: $0)?.lowerBound }
        #expect(positions.count == 5 && positions == positions.sorted())

        let missingText = DeveloperStatsLine.text(
            metrics: DeveloperProcessMetrics(footprintBytes: 300 * Self.mib, internalBytes: 120 * Self.mib, untaggedResidualBytes: 160 * Int64(Self.mib)),
            sceneUpdatesPerSecond: nil, enqueuedSamplesPerSecond: nil, playback: nil, sessionIsActive: false, showsDetails: true
        )
        let zeroText = DeveloperStatsLine.text(
            metrics: DeveloperProcessMetrics(
                footprintBytes: 300 * Self.mib, graphicsFootprintBytes: 61 * Int64(Self.mib), internalBytes: 120 * Self.mib,
                ioSurfaceResidentBytes: 0, ioAcceleratorResidentBytes: 0, coreMediaResidentBytes: 0, videoBitstreamResidentBytes: 0
            ),
            sceneUpdatesPerSecond: nil, enqueuedSamplesPerSecond: nil, playback: nil, sessionIsActive: false, showsDetails: true
        )
        for tag in ["IOSurface", "GPU buffers", "CoreMedia", "Bitstream"] {
            #expect(!missingText.contains(tag) && !zeroText.contains(tag))
        }
        #expect(zeroText.contains("Graphics 61MB"))

        var playback = PlaybackDiagnostics()
        playback.videoPixelWidth = 3840; playback.videoPixelHeight = 2160; playback.decodedBytesPerPixel = 3; playback.videoReorderDepth = 3
        let activeText = DeveloperStatsLine.text(
            metrics: DeveloperProcessMetrics(footprintBytes: 300 * Self.mib, graphicsFootprintBytes: 219 * Int64(Self.mib), internalBytes: 80 * Self.mib,
                untaggedResidualBytes: -5 * Int64(Self.mib)),
            sceneUpdatesPerSecond: nil, enqueuedSamplesPerSecond: nil, playback: playback, sessionIsActive: true, showsDetails: true
        )
        #expect(!activeText.contains("VID") && !activeText.contains("RES"))

        let reading = ProcessMemoryFootprint.Reading(
            footprintBytes: 500 * Self.mib, availableBytes: 0, mediaFootprintBytes: 40 * Int64(Self.mib), mediaUnchargedBytes: nil,
            graphicsFootprintBytes: 10 * Int64(Self.mib), graphicsUnchargedBytes: nil, compressedBytes: 30 * Self.mib, swapInBytes: nil,
            internalBytes: 100 * Self.mib, externalBytes: 0, purgeableNonvolatileBytes: 20 * Int64(Self.mib)
        )
        #expect(reading.untaggedResidualBytes == 300 * Int64(Self.mib))

        let summary = ProcessMemoryRegions.read()
        #expect(summary != nil && (summary?.regionCount ?? 0) > 0 && (summary?.resident(ProcessMemoryRegions.mallocTags) ?? 0) > 0)

        var cadence = PlaybackDiagnostics(); cadence.nominalFrameRate = 25.00073007621996
        let basicMetrics = DeveloperProcessMetrics(footprintBytes: 300 * Self.mib, internalBytes: 120 * Self.mib)
        let groups = DeveloperStatsLine.groups(metrics: basicMetrics, sceneUpdatesPerSecond: 90, enqueuedSamplesPerSecond: 25, playback: cadence, sessionIsActive: true, requestedRefreshHz: 100)
        #expect(groups.map(\.id) == ["cadence", "session", "application"] && groups[0].fields.map(\.key) == ["Video", "Requested", "DisplayLink"])
        #expect(!groups.flatMap(\.fields).contains { $0.key == "Internal" })
        let disabled = DeveloperStatsLine.text(metrics: basicMetrics, sceneUpdatesPerSecond: nil, enqueuedSamplesPerSecond: nil, playback: nil, sessionIsActive: false, requestStatus: "Off")
        #expect(disabled.contains("Requested Off") && !disabled.contains("OffHz"))
    }
}
