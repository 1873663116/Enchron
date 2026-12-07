import AVFoundation
import CoreMedia
import Foundation
import Testing
import VideoToolbox

@Test("AVFoundation cannot decode a real ProRes file on this device either")
func proResFailsThroughAVFoundation() async throws {
    let inbox = URL.documentsDirectory.appending(path: "TestMediaInbox")
    let reportURL = URL.documentsDirectory.appending(path: "prores-decode.txt")
    guard let fixture = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil))?.first(where: { $0.lastPathComponent.hasPrefix("B001C001") }) else {
        try? "fixture absent".write(to: reportURL, atomically: true, encoding: .utf8)
        return
    }
    let asset = AVURLAsset(url: fixture)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let format = try #require(try await track.load(.formatDescriptions).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    reader.add(output)
    let started = reader.startReading()
    var decodedFrames = 0
    while decodedFrames < 5, let sample = output.copyNextSampleBuffer() {
        if CMSampleBufferGetImageBuffer(sample) != nil { decodedFrames += 1 }
    }
    let report = "subtype=\(CMFormatDescriptionGetMediaSubType(format)) dimensions=\(CMVideoFormatDescriptionGetDimensions(format))"
        + "\ndecodedFrames=\(decodedFrames)\nreaderStatus=\(reader.status.rawValue)\nreaderError=\(reader.error?.localizedDescription ?? "none")"
    try? report.write(to: reportURL, atomically: true, encoding: .utf8)
    #expect(started == false && decodedFrames == 0 && reader.status == .failed)
}
