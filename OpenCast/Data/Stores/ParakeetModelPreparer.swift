import Foundation
import Observation

@Observable
final class ParakeetModelPreparer {
    struct Marker: Codable, Equatable {
        var bundlePath: String
        var systemVersion: String
        var modelVersion: String

        static var current: Marker {
            Marker(
                bundlePath: Bundle.main.bundlePath,
                systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                modelVersion: DownloadableTranscriptionModel.parakeet.version
            )
        }
    }

    private static let toastDelay: Duration = .seconds(1)
    private static let toastDuration: Duration = .seconds(4)

    private(set) var isPrepared = false
    private(set) var isToastPresented = false
    /// Set only from the phone's root scene: a launch for Siri, an App Intent or CarPlay has none.
    @ObservationIgnored var isInFront = false
    @ObservationIgnored var onPrepared: (() -> Void)?
    @ObservationIgnored private var hasReadMarker = false
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    // Found when first needed: the owner is built at every launch, Accurate or not.
    @ObservationIgnored private lazy var marker = currentMarker()
    @ObservationIgnored private lazy var markerURL = markerLocation()
    @ObservationIgnored private let currentMarker: () -> Marker
    @ObservationIgnored private let markerLocation: () -> URL
    @ObservationIgnored private let prepare: () async throws -> Void

    init(
        marker: @autoclosure @escaping () -> Marker = .current,
        markerURL: @autoclosure @escaping () -> URL = URL.cachesDirectory.appending(path: "parakeet-prepared.json"),
        prepare: @escaping () async throws -> Void
    ) {
        currentMarker = marker
        markerLocation = markerURL
        self.prepare = prepare
    }

    func update(
        selectedChoice: TranscriptionModelChoice,
        modelState: TranscriptionModelState,
        hasActiveJob: Bool
    ) {
        guard isInFront, selectedChoice == .accurateParakeet, modelState.installedSummary != nil else {
            prepareTask?.cancel()
            prepareTask = nil
            dismissToast()
            return
        }
        guard !hasActiveJob, prepareTask == nil else {
            return
        }
        readMarkerIfNeeded()
        guard !isPrepared else {
            return
        }

        AdFreePassBackgroundRunLog.record("parakeet prepare starting")
        let startedAt = Date.now
        prepareTask = Task(priority: .userInitiated) { [self] in
            var failure: String?
            do {
                try await prepare()
            } catch {
                failure = error.localizedDescription
            }
            let outcome = Task.isCancelled ? "cancelled" : failure.map { "failed error=\($0)" } ?? "prepared"
            AdFreePassBackgroundRunLog.record(
                "parakeet prepare ended outcome=\(outcome) seconds=\(Date.now.timeIntervalSince(startedAt).backgroundLogSeconds)"
            )
            // A cancelled task was let go when it was cancelled, and a newer one may hold its place.
            guard !Task.isCancelled else {
                return
            }
            prepareTask = nil
            dismissToast()
            if failure == nil {
                markPrepared()
            }
        }
        toastTask = Task { [self] in
            try? await Task.sleep(for: Self.toastDelay)
            guard !Task.isCancelled else {
                return
            }
            isToastPresented = true
            try? await Task.sleep(for: Self.toastDuration)
            guard !Task.isCancelled else {
                return
            }
            isToastPresented = false
        }
    }

    func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        if isToastPresented {
            isToastPresented = false
        }
    }

    func readMarkerIfNeeded() {
        guard !hasReadMarker else {
            return
        }
        hasReadMarker = true
        let stored = try? JSONDecoder().decode(Marker.self, from: Data(contentsOf: markerURL))
        isPrepared = stored == marker
    }

    func markPrepared() {
        guard !isPrepared else {
            return
        }
        hasReadMarker = true
        isPrepared = true
        try? JSONEncoder().encode(marker).write(to: markerURL, options: .atomic)
        onPrepared?()
    }

    /// New copies of the model's files may not keep Core ML's compiled cache.
    func markUnprepared() {
        hasReadMarker = true
        isPrepared = false
        try? FileManager.default.removeItem(at: markerURL)
    }
}
