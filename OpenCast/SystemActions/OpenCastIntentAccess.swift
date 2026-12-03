import Foundation
import Observation
import OpenCastCore
import OpenCastPlayback

enum OpenCastIntentAccess {
    static func catalog() async throws -> OpenCastEntityCatalog {
        try refuseCheckLaunch()
        return OpenCastEntityCatalog(library: try await hydratedAppModel().library)
    }

    /// Built here so the show and episode catalog never evaluates a smart playlist.
    static func playlists() async throws -> [OpenCastPlaylistEntity] {
        try refuseCheckLaunch()
        let appModel = try await hydratedAppModel()
        return OpenCastPlaylistEntity.entities(for: appModel.playlists.playlists) {
            appModel.playlistEpisodeCount(for: $0)
        }
    }

    static func perform(_ action: OpenCastSystemAction) async throws {
        try refuseCheckLaunch()
        let runtime = OpenCastAppRuntime.shared
        try await runtime.appModel.systemActions.perform(action, modelContext: runtime.modelContainer.mainContext)
    }

    static func setWidgetPlayback(episodeID: String, isPlaying: Bool) async throws {
        try refuseCheckLaunch()
        // The system cancels an intent at about 30 s; the rest is left for the publication.
        let deadline = ContinuousClock.now + .seconds(25)
        let runtime = OpenCastAppRuntime.shared
        let appModel = runtime.appModel
        do {
            try await appModel.systemActions.perform(
                isPlaying ? .playEpisode(episodeID) : .pause,
                modelContext: runtime.modelContainer.mainContext
            )
            if isPlaying {
                try await waitForAudio(from: appModel.playback, until: deadline)
            }
        } catch {
            await appModel.publishResumeWidget()
            throw error
        }
        await appModel.publishResumeWidget()
    }

    /// A check launch answers no system request: one would hydrate the app model, and a reindex would
    /// rewrite the listener's Spotlight entities and their revision file.
    private static func refuseCheckLaunch() throws {
        #if DEBUG
        if PlaylistBuilderEvaluationRunner.isRequested {
            throw OpenCastSystemActionError.libraryUnavailable
        }
        #endif
    }

    private static func hydratedAppModel() async throws -> OpenCastAppModel {
        try Task.checkCancellation()
        let runtime = OpenCastAppRuntime.shared
        await runtime.appModel.ensurePlaybackSurfaceHydrated(modelContext: runtime.modelContainer.mainContext)
        try Task.checkCancellation()
        if case .failed = runtime.appModel.library.state, runtime.appModel.library.subscriptions.isEmpty {
            throw OpenCastSystemActionError.libraryUnavailable
        }
        return runtime.appModel
    }

    /// In a process launched for the intent, nothing but the intent keeps the process running
    /// between the play request and audible audio.
    private static func waitForAudio(
        from playback: AVFoundationPlaybackController,
        until deadline: ContinuousClock.Instant
    ) async throws {
        let boundaryID = playback.progressBoundaryID
        let episodeID = playback.currentEpisode?.id
        let ending = await withTaskGroup(of: PlayStartEnding?.self) { group in
            group.addTask {
                for await ending in Observations({ @MainActor in
                    playStartEnding(playback, boundaryID: boundaryID, episodeID: episodeID)
                }) {
                    if let ending {
                        return ending
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(until: deadline)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
        if ending == .failed {
            throw OpenCastSystemActionError.playbackFailed
        }
    }

    /// `paused` alone ends nothing: a play that arrives while an earlier audio-session activation
    /// is in flight stays paused until that activation completes. A moved boundary is a later
    /// request only once stopped: an automatic ad skip or a seek during the start moves it too.
    private static func playStartEnding(
        _ playback: AVFoundationPlaybackController,
        boundaryID: Int,
        episodeID: EpisodeID?
    ) -> PlayStartEnding? {
        guard playback.currentEpisode?.id == episodeID else {
            return .overtaken
        }
        switch playback.state {
        case .playing:
            return .audible
        case .failed:
            return .failed
        case .loading, .buffering:
            return nil
        case .idle, .paused:
            if playback.progressBoundaryID != boundaryID {
                return .overtaken
            }
            return playback.state == .idle ? .failed : nil
        }
    }
}

private nonisolated enum PlayStartEnding: Sendable {
    case audible
    case failed
    case overtaken
}
