import CoreMedia
import Testing
import VideoToolbox

private func decoderStatus(for codecType: CMVideoCodecType, width: Int32 = 1920, height: Int32 = 1080) throws -> OSStatus {
    var format: CMVideoFormatDescription?
    #expect(CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: codecType, width: width, height: height, extensions: nil, formatDescriptionOut: &format) == noErr)
    var session: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
        allocator: kCFAllocatorDefault, formatDescription: try #require(format), decoderSpecification: nil,
        imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session
    )
    if let session { VTDecompressionSessionInvalidate(session) }
    return status
}

private func fourCC(_ codecType: CMVideoCodecType) -> String {
    String(bytes: (0..<4).map { UInt8((codecType >> (8 * (3 - $0))) & 0xff) }, encoding: .ascii) ?? "????"
}

@Test("this device has Dolby Vision and HEVC decoders, lacks ProRes decoders, and records the full decoder matrix")
func videoDecoderAvailabilityMatrix() throws {
    let hevc = try decoderStatus(for: kCMVideoCodecType_HEVC)
    let dolbyVision = try decoderStatus(for: kCMVideoCodecType_DolbyVisionHEVC)
    let dvReport = "hvc1=\(hevc)\ndvh1=\(dolbyVision)"
    try? dvReport.write(to: URL.documentsDirectory.appending(path: "dolby-vision-availability.txt"), atomically: true, encoding: .utf8)
    #expect(dolbyVision != kVTCouldNotFindVideoDecoderErr, Comment(rawValue: dvReport))
    #expect(hevc != kVTCouldNotFindVideoDecoderErr, Comment(rawValue: dvReport))

    let proRes: [CMVideoCodecType] = [
        kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes422LT, kCMVideoCodecType_AppleProRes422,
        kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ
    ]
    let proResReport = try (proRes + [kCMVideoCodecType_H264]).map { "\(fourCC($0))=\(try decoderStatus(for: $0))" }.joined(separator: "\n")
    try? proResReport.write(to: URL.documentsDirectory.appending(path: "decoder-availability.txt"), atomically: true, encoding: .utf8)
    #expect(try decoderStatus(for: kCMVideoCodecType_H264) == noErr)
    for codec in proRes { #expect(try decoderStatus(for: codec) == kVTCouldNotFindVideoDecoderErr, Comment(rawValue: proResReport)) }

    let codecs: [(String, CMVideoCodecType)] = [
        ("H.264", kCMVideoCodecType_H264), ("HEVC", kCMVideoCodecType_HEVC), ("Dolby Vision HEVC", kCMVideoCodecType_DolbyVisionHEVC), ("AV1", kCMVideoCodecType_AV1),
        ("ProRes 422 Proxy", kCMVideoCodecType_AppleProRes422Proxy), ("ProRes 422 LT", kCMVideoCodecType_AppleProRes422LT), ("ProRes 422", kCMVideoCodecType_AppleProRes422),
        ("ProRes 422 HQ", kCMVideoCodecType_AppleProRes422HQ), ("ProRes 4444", kCMVideoCodecType_AppleProRes4444), ("ProRes 4444 XQ", kCMVideoCodecType_AppleProRes4444XQ)
    ]
    let matrixReport = try codecs.map { name, codec in
        let status = try decoderStatus(for: codec)
        return "\(name)\t\(fourCC(codec))\t\(status)\t\(status == kVTCouldNotFindVideoDecoderErr ? "absent" : "present")"
    }.joined(separator: "\n")
    try? matrixReport.write(to: URL.documentsDirectory.appending(path: "video-decoder-matrix.tsv"), atomically: true, encoding: .utf8)
    #expect(try decoderStatus(for: kCMVideoCodecType_H264) == noErr, Comment(rawValue: matrixReport))
}
