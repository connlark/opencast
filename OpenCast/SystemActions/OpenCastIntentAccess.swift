import Foundation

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
}
