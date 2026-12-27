import AVFoundation
import OpenCastVoiceBoost

/// What the controller needs of `PauseShorteningEngine`, whose type it cannot store: the engine
/// needs macOS 27, and the package still builds for macOS 15.
protocol PauseShorteningPlaying: AnyObject {
    var asset: AVURLAsset { get set }
    var duration: TimeInterval? { get }
    var currentTime: TimeInterval { get }
    var isAudible: Bool { get }
    var needsStartupMonitoring: Bool { get }
    var hasReachedEnd: Bool { get }
    /// While nothing is heard: false once the system has stopped it, and then only `play` helps.
    var resumesByItself: Bool { get }
    /// In all the audio queued so far, heard or not.
    var edits: (count: Int, removedSeconds: TimeInterval) { get }

    func play(rate: Float)
    func pause()
    func setRate(_ rate: Float)
    func seek(to time: TimeInterval, completion: @escaping @MainActor (Bool) -> Void)
    func setBoundaries(_ times: Set<TimeInterval>)
    func updateVoiceBoost(_ configuration: VoiceBoostConfiguration)
    func captureVoiceBoostContinuationState() -> VoiceBoostContinuationState?
    func invalidate()
}
