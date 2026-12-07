import AVFAudio
import EnvironmentSceneContract
import Foundation
import RealityKit
import simd

@MainActor
final class OceanEnvironmentAudio {
    static let audioDirectoryName = "Audio"
    static let ambientFileName = "ocean_ambient_quad_4min"
    static let fadeDuration: TimeInterval = 1.5
    static let ambientGainDecibels: Double = 0

    private weak var root: Entity?
    private var ambientEntity: Entity?
    private var ambientResource: AudioFileResource?
    private var ambientController: AudioPlaybackController?
    private var pauseTask: Task<Void, Never>?
    private var isVideoPlaying = false
    private var isStarted = false
    private var interruptionObserver: NSObjectProtocol?

    func prepare(in root: Entity, restPose: EnvironmentScreenRestPose, bundle: Bundle) async {
        stop()
        self.root = root
        let ambient = Self.firstAmbientEntity(in: root) ?? {
            let entity = Entity()
            entity.components.set(AmbientAudioComponent())
            root.addChild(entity)
            return entity
        }()
        ambient.setOrientation(simd_quatf(angle: restPose.yawRadians, axis: [0, 1, 0]), relativeTo: nil)
        ambientEntity = ambient
        installInterruptionObserver()
        guard let directory = bundle.url(forResource: Self.audioDirectoryName, withExtension: nil),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              let url = files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                  .first(where: { $0.deletingPathExtension().lastPathComponent == Self.ambientFileName }) else { return }
        var config = AudioFileResource.Configuration()
        config.shouldLoop = true
        config.loadingStrategy = .stream
        ambientResource = try? await AudioFileResource(contentsOf: url, withName: Self.ambientFileName, configuration: config)
    }

    func stop() {
        pauseTask?.cancel()
        pauseTask = nil
        ambientController?.stop()
        ambientController = nil
        isStarted = false
        isVideoPlaying = false
    }

    func startIfNeeded() {
        guard !isStarted, !isVideoPlaying else { return }
        fadeIn()
    }

    func setVideoPlaying(_ playing: Bool) {
        let changed = playing != isVideoPlaying
        isVideoPlaying = playing
        if playing {
            if changed { fadeOut() }
        } else if changed || !isStarted {
            fadeIn()
        }
    }

    private static func firstAmbientEntity(in entity: Entity) -> Entity? {
        if entity.components.has(AmbientAudioComponent.self) { return entity }
        for child in entity.children {
            if let found = firstAmbientEntity(in: child) { return found }
        }
        return nil
    }

    private func installInterruptionObserver() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: rawType) == .ended else { return }
            Task { @MainActor in self?.resumeAmbientAfterInterruption() }
        }
    }

    private func resumeAmbientAfterInterruption() {
        guard isStarted, !isVideoPlaying, let ambientController else { return }
        if !ambientController.isPlaying { ambientController.gain = -.infinity }
        ambientController.play()
        ambientController.fade(to: Self.ambientGainDecibels, duration: Self.fadeDuration)
    }

    private func fadeIn() {
        guard let root, root.scene != nil else { return }
        isStarted = true
        pauseTask?.cancel()
        pauseTask = nil
        guard let ambientEntity, let ambientResource else { return }
        let controller = ambientController ?? ambientEntity.prepareAudio(ambientResource)
        ambientController = controller
        if !controller.isPlaying {
            controller.gain = -.infinity
            controller.play()
        }
        controller.fade(to: Self.ambientGainDecibels, duration: Self.fadeDuration)
    }

    private func fadeOut() {
        ambientController?.fade(to: -.infinity, duration: Self.fadeDuration)
        pauseTask?.cancel()
        pauseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.fadeDuration))
            guard !Task.isCancelled, let self, self.isVideoPlaying else { return }
            self.ambientController?.pause()
        }
    }
}
