import Foundation
import Observation
import OpenCastAnalysis
import OpenCastAnalysisProviders
import OpenCastTranscription

@Observable
final class AnalysisPolicySnapshotStore {
    private(set) var snapshot: AnalysisPolicySnapshot
    /// One per app session, so a rate limit one run meets paces every later run on the same key.
    @ObservationIgnored let pacing: AnalysisKeyPacing
    @ObservationIgnored private let loader: AnalysisPolicyLoader?
    /// `.some(nil)` remembers that the snapshot has no builder this build accepts.
    @ObservationIgnored private var builtPlaylistBuilder: PlaylistBuilderActivePolicy??

    init(
        loader: AnalysisPolicyLoader?,
        pacing: AnalysisKeyPacing = AnalysisKeyPacing(),
        initial: AnalysisPolicySnapshot = .baked
    ) {
        self.loader = loader
        self.pacing = pacing
        snapshot = initial
    }

    /// Until the gateway's policy route serves a bundle, every refresh fails and the baked copy
    /// stands with `fallbackReason` set; that is expected.
    static func live() -> AnalysisPolicySnapshotStore {
        AnalysisPolicySnapshotStore(loader: AnalysisPolicyLoader(
            appBuild: OpenCastAppVersion.buildNumber ?? 0,
            endpoint: AnalysisPolicyEndpoint(baseURL: OpenCastRemoteModelGatewayConfiguration.defaultBaseURL)
        ))
    }

    static func fixed(_ snapshot: AnalysisPolicySnapshot) -> AnalysisPolicySnapshotStore {
        AnalysisPolicySnapshotStore(loader: nil, initial: snapshot)
    }

    func refreshIfDue() async {
        guard let loader else {
            return
        }
        // The cache first, without the network, so a downloaded bundle is
        // active before a slow or failing fetch returns.
        let cached = await loader.snapshot()
        adopt(cached)
        let refreshed = await loader.refreshIfDue()
        adopt(refreshed)
    }

    /// Built on the first call for a snapshot and kept until the snapshot changes, so a refused
    /// block is logged once. `nil` when the snapshot has no block or this build refuses it.
    func playlistBuilder() -> PlaylistBuilderActivePolicy? {
        if let built = builtPlaylistBuilder {
            return built
        }
        let built = Self.playlistBuilder(in: snapshot)
        builtPlaylistBuilder = .some(built)
        return built
    }

    private func adopt(_ snapshot: AnalysisPolicySnapshot) {
        guard snapshot != self.snapshot else {
            return
        }
        self.snapshot = snapshot
        builtPlaylistBuilder = nil
    }

    private static func playlistBuilder(in snapshot: AnalysisPolicySnapshot) -> PlaylistBuilderActivePolicy? {
        let version = snapshot.bundle.bundleVersion
        guard let block = snapshot.playlistBuilder else {
            if let refusal = snapshot.bundle.features.playlistBuilderRefusal {
                log(refusal, bundleVersion: version)
            }
            return nil
        }
        do throws(PlaylistBuilderPolicyRefusal) {
            let policy = try block.builtPolicy()
            return PlaylistBuilderActivePolicy(block: block, policy: policy, bundleVersion: version)
        } catch {
            log(error, bundleVersion: version)
            return nil
        }
    }

    private static func log(_ refusal: PlaylistBuilderPolicyRefusal, bundleVersion: Int) {
        RedactingLogger(category: "AnalysisPolicy")
            .log("playlist_builder refused=\(refusal.rawValue) bundle_version=\(bundleVersion)")
    }
}
