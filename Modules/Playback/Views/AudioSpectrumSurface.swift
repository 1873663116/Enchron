import DesignSystem
import MetalKit
import PlaybackCore
import SwiftUI
import UIKit

public struct AudioSpectrumSurface: View {
    private let spectrumState: PlaybackSpectrumState?
    private let staticFrame: AudioSpectrumFrame

    public init(frame: AudioSpectrumFrame) {
        self.spectrumState = nil
        self.staticFrame = frame
    }

    public init(spectrumState: PlaybackSpectrumState) {
        self.spectrumState = spectrumState
        self.staticFrame = .silent
    }

    private var frame: AudioSpectrumFrame {
        spectrumState?.frame ?? staticFrame
    }

    public var body: some View {
        let currentFrame = frame
        AudioSpectrumMetalView(bands: currentFrame.bands)
            .padding(.horizontal, DesignTokens.AudioSpectrum.horizontalInset)
            .padding(.vertical, DesignTokens.AudioSpectrum.verticalInset)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("PlayerUI-audio-spectrum")
            .accessibilityLabel("Audio spectrum")
            .accessibilityValue(currentFrame.bands.contains(where: { $0 > 0.01 }) ? "Active" : "Quiet")
    }
}

private struct AudioSpectrumMetalView: UIViewRepresentable {
    let bands: [Float]

    func makeCoordinator() -> Renderer {
        Renderer()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.delegate = context.coordinator
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.isOpaque = false
        view.backgroundColor = .clear
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        context.coordinator.configure(view)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.update(bands: bands)
        view.setNeedsDisplay()
    }

    final class Renderer: NSObject, MTKViewDelegate {
        private var commandQueue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var bands = Array(repeating: Float.zero, count: 24)
        private var verticesBuffer: [SIMD2<Float>] = Array(repeating: .zero, count: 24 * 6)
        private var barRGBA = SIMD4<Float>(1, 1, 1, 1)
        private let lock = NSLock()

        func configure(_ view: MTKView) {
            guard let device = view.device else { return }
            commandQueue = device.makeCommandQueue()
            let color = UIColor(DesignTokens.AudioSpectrum.barColor)
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            barRGBA = SIMD4<Float>(Float(red), Float(green), Float(blue), Float(alpha))
            let pixelFormat = view.colorPixelFormat
            if let cached = AudioSpectrumPipelineCache.shared.cachedPipeline(for: device, pixelFormat: pixelFormat) {
                pipeline = cached
                return
            }
            Task.detached(priority: .utility) { [weak self, weak view] in
                let built = AudioSpectrumPipelineCache.shared.pipeline(
                    for: device,
                    pixelFormat: pixelFormat,
                    shaderSource: Self.shaderSource
                )
                await MainActor.run { [weak self, weak view] in
                    guard let self, let built else { return }
                    self.pipeline = built
                    view?.setNeedsDisplay()
                }
            }
        }

        func update(bands: [Float]) {
            lock.withLock {
                if bands.isEmpty {
                    if self.bands.count != 24 {
                        self.bands = Array(repeating: 0, count: 24)
                    } else {
                        for i in self.bands.indices { self.bands[i] = 0 }
                    }
                } else {
                    if self.bands.count != bands.count {
                        self.bands = Array(repeating: 0, count: bands.count)
                    }
                    for i in bands.indices {
                        self.bands[i] = min(1, max(0, bands[i]))
                    }
                }
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let pipeline,
                  let drawable = view.currentDrawable,
                  let pass = view.currentRenderPassDescriptor,
                  let commandBuffer = commandQueue?.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            let currentBands = lock.withLock { bands }
            let vertexCount = Self.fillVertices(into: &verticesBuffer, for: currentBands)
            var rgba = barRGBA

            encoder.setRenderPipelineState(pipeline)
            verticesBuffer.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                encoder.setVertexBytes(
                    baseAddress,
                    length: vertexCount * MemoryLayout<SIMD2<Float>>.stride,
                    index: 0
                )
            }
            encoder.setFragmentBytes(
                &rgba,
                length: MemoryLayout<SIMD4<Float>>.stride,
                index: 0
            )
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private static func fillVertices(
            into buffer: inout [SIMD2<Float>],
            for bands: [Float]
        ) -> Int {
            let count = max(1, bands.count)
            let needed = bands.count * 6
            if buffer.count < needed {
                buffer = Array(repeating: .zero, count: needed)
            }
            let slotWidth = 2 / Float(count)
            let gap = min(slotWidth * 0.45, Float(DesignTokens.AudioSpectrum.barSpacing) / 100)
            let bottom: Float = -0.92
            var writeIndex = 0
            for index in 0..<bands.count {
                let left = -1 + Float(index) * slotWidth + gap
                let right = -1 + Float(index + 1) * slotWidth - gap
                let top = bottom + max(0.025, bands[index]) * 1.84
                buffer[writeIndex] = SIMD2(left, bottom)
                buffer[writeIndex + 1] = SIMD2(right, bottom)
                buffer[writeIndex + 2] = SIMD2(left, top)
                buffer[writeIndex + 3] = SIMD2(right, bottom)
                buffer[writeIndex + 4] = SIMD2(right, top)
                buffer[writeIndex + 5] = SIMD2(left, top)
                writeIndex += 6
            }
            return writeIndex
        }

        private nonisolated static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        vertex float4 audioSpectrumVertex(
            const device float2 *positions [[buffer(0)]],
            uint vertexID [[vertex_id]]
        ) {
            return float4(positions[vertexID], 0, 1);
        }

        fragment float4 audioSpectrumFragment(
            constant float4 &color [[buffer(0)]]
        ) {
            return color;
        }
        """
    }
}

private nonisolated final class AudioSpectrumPipelineCache: @unchecked Sendable {
    static let shared = AudioSpectrumPipelineCache()
    private let lock = NSLock()
    private var entries: [CacheKey: MTLRenderPipelineState] = [:]

    private struct CacheKey: Hashable {
        let deviceID: UInt64
        let pixelFormat: UInt
    }

    func cachedPipeline(
        for device: MTLDevice,
        pixelFormat: MTLPixelFormat
    ) -> MTLRenderPipelineState? {
        let key = CacheKey(deviceID: device.registryID, pixelFormat: pixelFormat.rawValue)
        return lock.withLock { entries[key] }
    }

    func pipeline(
        for device: MTLDevice,
        pixelFormat: MTLPixelFormat,
        shaderSource: String
    ) -> MTLRenderPipelineState? {
        let key = CacheKey(deviceID: device.registryID, pixelFormat: pixelFormat.rawValue)
        if let existing = lock.withLock({ entries[key] }) {
            return existing
        }
        do {
            let library = try device.makeLibrary(source: shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "audioSpectrumVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "audioSpectrumFragment")
            descriptor.colorAttachments[0].pixelFormat = pixelFormat
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            let built = try device.makeRenderPipelineState(descriptor: descriptor)
            lock.withLock { entries[key] = built }
            return built
        } catch {
            return nil
        }
    }
}
