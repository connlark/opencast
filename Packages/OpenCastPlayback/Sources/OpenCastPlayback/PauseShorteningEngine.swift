@preconcurrency import AVFoundation
import Foundation
import OpenCastVoiceBoost
#if os(iOS)
import UIKit
#endif

@available(macOS 27, iOS 27, *)
final class PauseShorteningEngine {
    private struct Wake {
        let clockFrame: Int
        let observer: PlayerTimeObserver
    }

    private static let restartLimit = 5

    var asset: AVURLAsset
    private(set) var duration: TimeInterval?
    private(set) var isAudible = false

    private var onEvent: (@MainActor (PauseShorteningEvent) -> Void)?
    private let voiceBoost: PauseShorteningVoiceBoost
    private let queue = PauseShorteningQueue()
    private let progressiveDownload: ProgressiveMP3Download?
    // A resumed refill already has its own deadline, even with an empty queue.
    var needsStartupMonitoring: Bool { !awaitsMedia && !queue.status.isPrimed }
    private var synchronizer: AVSampleBufferRenderSynchronizer?
    private var feed: PauseShorteningFeed?
    private var isInvalidated = false

    private var isPlayRequested = false
    private var rate: Float = 1
    private var boundaries: [TimeInterval] = []
    /// Those not yet reported, a crossed one included.
    private var pendingBoundaries: [TimeInterval] = []
    private var pendingSeek: (@MainActor (Bool) -> Void)?

    // Output time only moves forward, across runs too: a synchronizer set back over time it has
    // played may ignore it. A clock reading left over from before a run is below the run's start.
    private var run = 0
    private var runTask: Task<Void, Never>?
    private var runStart: TimeInterval
    private var runOutputStart = 0
    private var heardOutputFrame = 0
    private var reportedSeconds = 0
    private var hasEnded = false
    private var restarts = 0
    private var readWaitsAtStart = 0
    private var primingSeconds = 1
    private var refillTimeout: Task<Void, Never>?
    private var awaitsMedia = false
    #if os(iOS)
    private var bufferingTask: UIBackgroundTaskIdentifier = .invalid
    #endif

    /// Setting a rate blocks its caller for tens of milliseconds, so one is set at a time, off
    /// the main actor, and the latest wins.
    private let clockQueue = DispatchQueue(label: "com.connor.opencast.pause-shortening-clock", qos: .userInitiated)
    private var isSettingClock = false
    private var isClockRunning = false
    private var clockRate: Float = 0
    /// The output frame the clock is set to when it next starts. Nil resumes where it stopped.
    private var clockOrigin: Int?
    /// The synchronizer's rate also reads 0 for a moment while it changes speed, so a 0 means the
    /// system stopped it only after the commanded rate has been seen.
    private var isClockRateSettled = false

    private var clockObserver: PlayerTimeObserver?
    private var boundaryWake: Wake?
    private var queueEndWake: Wake?
    private var notificationObservers: [any NSObjectProtocol] = []

    init(
        fileURL: URL,
        startPosition: TimeInterval,
        voiceBoostConfiguration: VoiceBoostConfiguration,
        voiceBoostContinuationState: VoiceBoostContinuationState? = nil,
        voiceBoostDiagnostics: VoiceBoostAudioTapDiagnostics? = nil,
        progressiveDownload: ProgressiveMP3Download? = nil,
        onEvent: @escaping @MainActor (PauseShorteningEvent) -> Void
    ) {
        self.onEvent = onEvent
        self.progressiveDownload = progressiveDownload
        asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        voiceBoost = PauseShorteningVoiceBoost(
            configuration: voiceBoostConfiguration,
            continuationState: voiceBoostContinuationState,
            diagnostics: voiceBoostDiagnostics
        )
        runStart = clampPlaybackPosition(startPosition, to: nil)

        let synchronizer = AVSampleBufferRenderSynchronizer()
        self.synchronizer = synchronizer
        feed = PauseShorteningFeed(
            asset: asset,
            synchronizer: synchronizer,
            voiceBoost: voiceBoost,
            queue: queue,
            progressiveDownload: progressiveDownload,
            notifyEngine: { [weak self] in
                Task { @MainActor in self?.update() }
            }
        )
        observe(synchronizer)
        beginRun(at: runStart, soundFrom: runStart)
    }

    isolated deinit {
        invalidate()
    }

    var currentTime: TimeInterval {
        if hasEnded, let duration {
            return duration
        }
        let outputFrame = updateHeardOutputFrame()
        guard outputFrame > runOutputStart else {
            return runStart
        }
        let heard = PauseShorteningFormat.seconds(queue.episodeFrame(atOutputFrame: outputFrame))
        return max(runStart, clampPlaybackPosition(heard, to: duration))
    }

    func play(rate: Float) {
        guard !isInvalidated else {
            return
        }
        isPlayRequested = true
        if awaitsMedia { armRefillTimeout() }
        if !isAudible {
            beginBufferingTask()
        }
        setRate(rate)
        // Not from inside this call: at the end of the file, the update delivers `ended`.
        Task { [weak self] in self?.update() }
    }

    func pause() {
        isPlayRequested = false
        stopClock()
    }

    func setRate(_ rate: Float) {
        self.rate = rate
        if isClockRunning, clockRate != rate {
            updateHeardOutputFrame()
            setClockRate(rate)
        }
    }

    func seek(to time: TimeInterval, completion: @escaping @MainActor (Bool) -> Void) {
        guard !isInvalidated else {
            completion(false)
            return
        }
        let overtaken = pendingSeek
        pendingSeek = completion
        let target = clampPlaybackPosition(time, to: duration)
        pendingBoundaries = boundaries.filter { $0 > target }
        restarts = 0
        beginRun(at: target, soundFrom: target)
        overtaken?(false)
    }

    func setBoundaries(_ times: Set<TimeInterval>) {
        let time = currentTime
        boundaries = times.filter(\.isFinite).sorted()
        pendingBoundaries = boundaries.filter { $0 > time || pendingBoundaries.contains($0) }
        queue.setBoundaries(boundaries.map { PauseShorteningFormat.frames($0, rounding: .up) })
        scheduleWake()
    }

    func updateVoiceBoost(_ configuration: VoiceBoostConfiguration) {
        voiceBoost.update(configuration: configuration)
    }

    func captureVoiceBoostContinuationState() -> VoiceBoostContinuationState? {
        voiceBoost.captureContinuationState()
    }

    func invalidate() {
        onEvent = nil
        let overtaken = pendingSeek
        tearDown()
        overtaken?(false)
    }

    private func tearDown() {
        guard !isInvalidated else {
            return
        }
        updateHeardOutputFrame()
        isInvalidated = true
        endBufferingTask()
        isPlayRequested = false
        isAudible = false
        isClockRunning = false
        pendingSeek = nil
        runTask?.cancel()
        endRefill()
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
        guard let synchronizer, let feed else {
            return
        }
        for observer in [clockObserver, boundaryWake?.observer, queueEndWake?.observer].compactMap(\.self) {
            synchronizer.removeTimeObserver(observer.token)
        }
        clockQueue.async { synchronizer.rate = 0 }
        Task { await feed.stop() }
        self.synchronizer = nil
        self.feed = nil
    }

    private func fail(_ error: any Error) {
        #if os(iOS)
        // Keep the assertion through the controller's synchronous fallback.
        let task = bufferingTask
        bufferingTask = .invalid
        defer {
            if task != .invalid {
                UIApplication.shared.endBackgroundTask(task)
            }
        }
        #endif
        let overtaken = pendingSeek
        tearDown()
        overtaken?(false)
        onEvent?(.failed(error))
    }

    // While the clock is stopped the audio session alone may not keep the
    // app running long enough for the foreground download to refill the queue.
    private func beginBufferingTask() {
        #if os(iOS)
        guard isPlayRequested, !awaitsMedia, bufferingTask == .invalid,
              let progressiveDownload, progressiveDownload.completedIdentity == nil else { return }
        bufferingTask = UIApplication.shared.beginBackgroundTask(withName: "Refill Clever Speed audio") { [weak self] in
            guard let self, bufferingTask != .invalid else { return }
            if isPlayRequested, !isAudible, !isClockRunning {
                fail(URLError(.timedOut))
            } else {
                endBufferingTask()
            }
        }
        if bufferingTask == .invalid, UIApplication.shared.applicationState == .background {
            // A denial can arrive in the middle of beginRun. Finish installing the run first.
            Task { [weak self] in
                guard let self, bufferingTask == .invalid, isPlayRequested, !isAudible,
                      UIApplication.shared.applicationState == .background else { return }
                fail(URLError(.timedOut))
            }
        }
        #endif
    }

    private func endBufferingTask() {
        #if os(iOS)
        guard bufferingTask != .invalid else { return }
        let task = bufferingTask
        bufferingTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
        #endif
    }

    // MARK: - Runs

    private func beginRun(at time: TimeInterval, soundFrom soundTime: TimeInterval, bufferSeconds: Int = 1, refilling: Bool = false) {
        guard let feed, let synchronizer else {
            return
        }
        // During a network underrun keep the renderer's play request active. A stopped
        // renderer can lose audio interruption notifications and be suspended by iOS.
        let refill = refilling && isClockRunning && isPlayRequested
        endRefill()
        if refill {
            awaitsMedia = true
            armRefillTimeout()
        }
        beginBufferingTask()
        let previousRun = runTask
        previousRun?.cancel()
        let framesSpent = max(queue.status.outputEnd, synchronizer.currentFrame)
        let secondsSpent = framesSpent / PauseShorteningFormat.framesPerSecond
        run += 1
        runStart = time
        runOutputStart = (secondsSpent + 2) * PauseShorteningFormat.framesPerSecond
        heardOutputFrame = runOutputStart
        reportedSeconds = 0
        hasEnded = false
        clockOrigin = refill ? nil : runOutputStart
        let wasAudible = isAudible
        isAudible = false
        if isClockRunning, !refill {
            isClockRunning = false
            setClockRate(0)
        }
        readWaitsAtStart = progressiveDownload?.readWaitCount ?? 0
        primingSeconds = bufferSeconds
        let primingFrames = bufferSeconds * PauseShorteningFormat.framesPerSecond
        queue.begin(
            run: run,
            outputStart: runOutputStart,
            episodeStart: PauseShorteningFormat.frames(soundTime, rounding: .up),
            primingFrames: primingFrames
        )
        runTask = Task { [weak self, run, runOutputStart] in
            do {
                let interruption = try await feed.play(
                    run: run, from: soundTime, outputStart: runOutputStart,
                    primingFrames: primingFrames, after: previousRun, refilling: refill
                ) { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try rebaseRefill(run: run, at: soundTime, primingFrames: primingFrames)
                }
                self?.runWasInterrupted(run, by: interruption)
            } catch {
                self?.runDidFail(run, error: error)
            }
        }
        if wasAudible {
            onEvent?(.audibleChanged(isAudible: false))
        }
    }

    private func armRefillTimeout() {
        guard refillTimeout == nil else { return }
        // Individual reads can keep succeeding on a trickle that never fills the buffer.
        refillTimeout = Task { [weak self] in
            try? await Task.sleep(for: ProgressiveMP3Download.recoveryTimeout)
            guard !Task.isCancelled else { return }
            self?.fail(URLError(.timedOut))
        }
    }

    private func endRefill() {
        awaitsMedia = false
        cancelRefillTimeout()
    }

    private func cancelRefillTimeout() {
        refillTimeout?.cancel()
        refillTimeout = nil
    }

    // The renderer clock can advance over an empty queue. Anchor the buffered
    // samples after it, still starting at the first unheard episode frame.
    private func rebaseRefill(run: Int, at time: TimeInterval, primingFrames: Int) throws -> Int {
        guard run == self.run, !isInvalidated, let synchronizer else { throw CancellationError() }
        endRefill()
        let fps = PauseShorteningFormat.framesPerSecond
        let first = (max(runOutputStart, synchronizer.currentFrame) / fps + 2) * fps
        if isClockRunning {
            isClockRunning = false
            setClockRate(0)
        }
        runOutputStart = first
        heardOutputFrame = first
        clockOrigin = first
        queue.begin(
            run: run,
            outputStart: first,
            episodeStart: PauseShorteningFormat.frames(time, rounding: .up),
            primingFrames: primingFrames
        )
        return first
    }

    private func runWasInterrupted(_ run: Int, by interruption: PauseShorteningFeed.Interruption) {
        guard run == self.run, !isInvalidated else {
            return
        }
        // Reports what this run crossed while its timeline is there. A run that ran dry restarts
        // from here too, once its last frame has been heard.
        update()
        if interruption == .flushSuggested || !queue.status.isPrimed, run == self.run, !isInvalidated, !hasEnded {
            restart()
        }
    }

    /// Goes on from what was last heard. A position already given out stands until the sound has
    /// caught up with it.
    private func restart(ranDry: Bool = false) {
        let outputFrame = min(updateHeardOutputFrame(), queue.status.droppedAt ?? .max)
        let played = outputFrame - runOutputStart
        let bufferSeconds: Int
        var refilling = false
        if ranDry, played >= PauseShorteningFormat.framesPerSecond,
           let progressiveDownload, progressiveDownload.completedIdentity == nil,
           progressiveDownload.readWaitCount > readWaitsAtStart {
            refilling = true
            // Opening a second stream competes for exactly the capacity we are missing.
            // Grow the next buffer only for a source wait with real playback between waits.
            restarts = 0
            // The renderer consumes processed audio at the listener's rate.
            let stable = Double(played) >= 15 * Double(rate) * Double(PauseShorteningFormat.framesPerSecond)
            let minimum = rate > 2 ? 6 : (rate > 1 ? 4 : 2)
            bufferSeconds = stable ? max(1, primingSeconds / 2) : min(6, max(minimum, primingSeconds * 2))
        } else {
            if played >= PauseShorteningFormat.framesPerSecond {
                restarts = 0
            }
            restarts += 1
            guard restarts < Self.restartLimit else {
                fail(PauseShorteningError.restartedTooOften)
                return
            }
            bufferSeconds = 1
        }
        beginRun(
            at: currentTime,
            soundFrom: PauseShorteningFormat.seconds(queue.episodeFrame(atOutputFrame: outputFrame)),
            bufferSeconds: bufferSeconds, refilling: refilling
        )
    }

    private func runDidFail(_ run: Int, error: any Error) {
        if run == self.run, !isInvalidated {
            fail(error)
        }
    }

    // MARK: - Clock

    private func setClockRate(_ rate: Float) {
        clockRate = rate
        isClockRateSettled = false
        if !isSettingClock {
            sendClockRate()
        }
    }

    private func sendClockRate() {
        guard let synchronizer else {
            return
        }
        isSettingClock = true
        let rate = clockRate
        let origin = rate == 0 ? nil : clockOrigin
        if origin != nil {
            clockOrigin = nil
        }
        clockQueue.async { [weak self, queue] in
            if let origin {
                // A clock moved while it runs at this speed has no change of speed to report.
                queue.clockDidChange(rate: Double(rate), at: origin)
                synchronizer.setRate(rate, time: PauseShorteningFormat.time(origin))
            } else {
                synchronizer.rate = rate
            }
            queue.setOutputLatency(Self.currentOutputLatency())
            Task { @MainActor in self?.didSetClock(to: rate) }
        }
    }

    private func didSetClock(to rate: Float) {
        isSettingClock = false
        if clockRate != rate || (clockRate != 0 && clockOrigin != nil) {
            sendClockRate()
        } else {
            update()
        }
    }

    private func stopClock() {
        cancelRefillTimeout()
        endBufferingTask()
        guard isClockRunning else {
            return
        }
        updateHeardOutputFrame()
        isClockRunning = false
        setClockRate(0)
        setAudible(false)
    }

    private func setAudible(_ isAudible: Bool) {
        if self.isAudible != isAudible {
            self.isAudible = isAudible
            if isAudible {
                endBufferingTask()
            }
            onEvent?(.audibleChanged(isAudible: isAudible))
        }
    }

    @discardableResult
    private func updateHeardOutputFrame() -> Int {
        guard isAudible, let synchronizer else {
            return heardOutputFrame
        }
        heardOutputFrame = max(heardOutputFrame, queue.outputFrame(heardAtClockFrame: synchronizer.currentFrame))
        return heardOutputFrame
    }

    // MARK: - Update

    /// An event handler may call back into the engine, so every step reads the state afresh.
    private func update() {
        guard !isInvalidated else {
            return
        }
        reportReady()
        completeSeek()
        noticeClockChange()
        reportBoundaries()
        noticeQueueEnd()
        reportTick()
        startClock()
        scheduleWake()
    }

    private func reportReady() {
        let status = queue.status
        if duration == nil, status.isPrimed, let duration = status.duration {
            self.duration = duration
            runStart = min(runStart, duration)
            onEvent?(.ready(duration: duration))
        }
    }

    private func completeSeek() {
        if queue.status.isPrimed, let completion = pendingSeek {
            pendingSeek = nil
            completion(true)
        }
    }

    private func noticeClockChange() {
        guard isClockRunning, !isSettingClock, let synchronizer else {
            return
        }
        let currentRate = synchronizer.rate
        if currentRate == clockRate {
            isClockRateSettled = true
        } else if currentRate == 0, isClockRateSettled {
            let wasWaiting = awaitsMedia && !isAudible
            isPlayRequested = false
            stopClock()
            if wasWaiting {
                onEvent?(.audibleChanged(isAudible: false))
            }
            return
        }
        if !awaitsMedia, synchronizer.timebase.effectiveRate != 0 {
            setAudible(true)
        }
    }

    private func reportBoundaries() {
        // After the end `currentTime` is the duration, which the audio may have stopped short of.
        while !isInvalidated, !hasEnded {
            let time = currentTime
            guard let boundary = pendingBoundaries.first, boundary <= time else {
                return
            }
            pendingBoundaries.removeFirst()
            let reachedAt = outputFrame(reaching: boundary) ?? heardOutputFrame
            onEvent?(.boundary(
                time: boundary,
                lateness: PauseShorteningFormat.seconds(max(0, heardOutputFrame - reachedAt))
            ))
        }
    }

    private func outputFrame(reaching time: TimeInterval) -> Int? {
        queue.outputFrame(reachingEpisodeFrame: PauseShorteningFormat.frames(time, rounding: .up))
    }

    private func reportTick() {
        let seconds = (updateHeardOutputFrame() - runOutputStart) / PauseShorteningFormat.framesPerSecond
        if isAudible, seconds > reportedSeconds {
            reportedSeconds = seconds
            onEvent?(.tick(episodeTime: currentTime))
        }
    }

    private func noticeQueueEnd() {
        let status = queue.status
        // `ready` and a seek's completion come before `ended`. `heardOutputFrame` is what
        // `reportBoundaries` compared: a fresh reading could cross a boundary and lose it.
        guard isPlayRequested, !hasEnded, pendingSeek == nil,
              !status.isFinished || duration != nil,
              status.isPrimed, heardOutputFrame >= status.outputEnd
        else {
            return
        }
        if status.isFinished {
            hasEnded = true
            isPlayRequested = false
            stopClock()
            if hasEnded {
                onEvent?(.ended)
            }
        } else {
            restart(ranDry: true)
        }
    }

    private func startClock() {
        guard isPlayRequested, !isClockRunning, !hasEnded, awaitsMedia || queue.status.isPrimed else {
            return
        }
        isClockRunning = true
        setClockRate(rate)
    }

    private func scheduleWake() {
        let boundaryFrame = pendingBoundaries.first.flatMap(outputFrame(reaching:))
        // The lateness of a crossed boundary is still to be measured in the timeline.
        queue.discard(beforeOutputFrame: min(heardOutputFrame, boundaryFrame ?? heardOutputFrame))
        boundaryWake = replace(boundaryWake, whenHearing: boundaryFrame)
        queueEndWake = replace(queueEndWake, whenHearing: queue.status.outputEnd)
    }

    private func replace(_ wake: Wake?, whenHearing outputFrame: Int?) -> Wake? {
        let clockFrame = outputFrame.map(queue.clockFrame(hearingOutputFrame:))
        guard let synchronizer, clockFrame != wake?.clockFrame else {
            return wake
        }
        if let wake {
            synchronizer.removeTimeObserver(wake.observer.token)
        }
        guard let clockFrame else {
            return nil
        }
        let observer = PlayerTimeObserver(token: synchronizer.addBoundaryTimeObserver(
            forTimes: [NSValue(time: PauseShorteningFormat.time(clockFrame))],
            queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated { self?.update() }
        })
        // A frame the clock passed before it was observed is never called for.
        if synchronizer.currentFrame >= clockFrame {
            Task { [weak self] in self?.update() }
        }
        return Wake(clockFrame: clockFrame, observer: observer)
    }

    private func observe(_ synchronizer: AVSampleBufferRenderSynchronizer) {
        // The synchronizer also calls this whenever rendering starts or stops.
        clockObserver = PlayerTimeObserver(token: synchronizer.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 1),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        })
        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: AVSampleBufferRenderSynchronizer.rateDidChangeNotification,
            object: synchronizer,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        })
        // The clock takes a new speed some time after it is set, and not always where it stopped.
        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name(kCMTimebaseNotification_EffectiveRateChanged as String),
            object: synchronizer.timebase,
            queue: nil
        ) { [queue] notification in
            let changedAt = CMTimeMakeFromDictionary(
                notification.userInfo?[kCMTimebaseNotificationKey_EventTime as String] as? NSDictionary
            )
            queue.clockDidChange(
                rate: synchronizer.timebase.effectiveRate,
                at: changedAt.isNumeric
                    ? PauseShorteningFormat.frames(changedAt, rounding: .roundTowardZero)
                    : synchronizer.currentFrame
            )
        })
        #if os(iOS)
        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self, queue, clockQueue] _ in
            clockQueue.async {
                queue.setOutputLatency(Self.currentOutputLatency())
                Task { @MainActor in self?.update() }
            }
        })
        #endif
    }

    /// May block on the audio session.
    private nonisolated static func currentOutputLatency() -> TimeInterval {
        #if os(iOS)
        AVAudioSession.sharedInstance().outputLatency
        #else
        0
        #endif
    }
}

@available(macOS 27, iOS 27, *)
extension PauseShorteningEngine: PauseShorteningPlaying {
    var hasReachedEnd: Bool { hasEnded }

    var resumesByItself: Bool { isPlayRequested }

    var edits: (count: Int, removedSeconds: TimeInterval) {
        let edits = queue.edits
        return (edits.count, PauseShorteningFormat.seconds(edits.removedFrames))
    }
}
