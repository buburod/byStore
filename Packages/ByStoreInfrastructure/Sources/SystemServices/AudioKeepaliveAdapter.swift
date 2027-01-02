import ByStoreDomain
import Foundation
#if os(iOS) && canImport(AVFAudio)
import AVFAudio
#endif

/// The application supplies this platform player to its M14 owner. It only plays
/// a bounded in-memory PCM buffer and never requests recording access.
@MainActor
public final class AudioKeepaliveAdapter {
    private let bundle: Bundle
    #if os(iOS) && canImport(AVFAudio)
    private struct SessionSettings {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
    }

    private var previous: SessionSettings?
    private var needsDeactivation = false
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var observers: [any NSObjectProtocol] = []
    #endif

    public init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    public var isPlaying: Bool {
        #if os(iOS) && canImport(AVFAudio)
        engine?.isRunning == true && player?.isPlaying == true
        #else
        false
        #endif
    }

    public func start(interrupted: @escaping @MainActor @Sendable () -> Void) throws {
        #if os(iOS) && canImport(AVFAudio)
        guard let modes = bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
              modes.contains("audio"), previous == nil, engine == nil else { throw Self.unavailable }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096),
              let samples = silence.floatChannelData?.pointee else { throw Self.unavailable }
        silence.frameLength = silence.frameCapacity
        samples.update(repeating: 0, count: Int(silence.frameLength))

        let session = AVAudioSession.sharedInstance()
        previous = SessionSettings(category: session.category, mode: session.mode, options: session.categoryOptions)
        do {
            try session.setCategory(.playback, options: .mixWithOthers)
            observeInterruptions(of: session, interrupted: interrupted)
            needsDeactivation = true
            try session.setActive(true)

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            self.engine = engine
            self.player = player
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            player.scheduleBuffer(silence, at: nil, options: .loops, completionHandler: nil)
            try engine.start()
            player.play()
        } catch {
            throw Failure.normalized(error, as: Self.unavailable.classification)
        }
        #else
        throw Self.unavailable
        #endif
    }

    public func stop() throws {
        #if os(iOS) && canImport(AVFAudio)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        player?.stop()
        engine?.stop()
        guard player?.isPlaying != true, engine?.isRunning != true else { throw Self.cleanupUnconfirmed }
        player = nil
        engine = nil
        guard let previous else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            if needsDeactivation {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
                needsDeactivation = false
            }
            try session.setCategory(previous.category, mode: previous.mode, options: previous.options)
            self.previous = nil
        } catch {
            throw Failure.normalized(error, as: Self.cleanupUnconfirmed.classification)
        }
        self.previous = nil
        #endif
    }

    #if os(iOS) && canImport(AVFAudio)
    private func observeInterruptions(of session: AVAudioSession, interrupted: @escaping @MainActor @Sendable () -> Void) {
        let center = NotificationCenter.default
        if #available(iOS 27, *) {
            observers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification,
                object: session, queue: .main) { _ in
                MainActor.assumeIsolated { interrupted() }
            })
        } else {
            observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                object: session, queue: .main) { notification in
                guard notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                    == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { interrupted() }
            })
        }
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session, queue: .main) { _ in
            MainActor.assumeIsolated { interrupted() }
        })
    }
    #endif

    private static let unavailable = Failure(classification: .init(domain: .system, code: .unavailable,
        phase: .acquiring, retry: .never, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability))
    private static let cleanupUnconfirmed = Failure(classification: .init(domain: .system, code: .unknownOutcome,
        phase: .cleaning, retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect))
}
