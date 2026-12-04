import Foundation
import OpenCastTranscription

struct EpisodeTranscriptionPlanResolver {
    static let fallbackLanguageCode = "en-US"
    static let whisperRunLanguageCode = "en"

    let transcriptionModels: TranscriptionModelStore
    let appleSpeechAssets: AppleSpeechAssetStore
    /// Whisper tiny's window checkpoints survive the system revoking a continued-processing task;
    /// Apple Speech restarts from zero.
    var prefersRevocationDurableEngine = false
    var resumableCheckpointEngine: EpisodeTranscriptionEngine?
    /// An operation on a model can replace or remove it before the run opens it.
    var treatsModelsUnderOperationAsAbsent = false

    static func forGenerate(
        episodeID: String,
        transcriptionModels: TranscriptionModelStore,
        appleSpeechAssets: AppleSpeechAssetStore,
        transcriptionEngineSettings: TranscriptionEngineSettingsStore,
        transcriptions: EpisodeTranscriptionStore
    ) -> EpisodeTranscriptionPlanResolver {
        let resumableCheckpointEngine = transcriptions.resumableCheckpointEngine(for: episodeID)
        return EpisodeTranscriptionPlanResolver(
            transcriptionModels: transcriptionModels,
            appleSpeechAssets: appleSpeechAssets,
            prefersRevocationDurableEngine: !transcriptionEngineSettings.prefersAppleSpeech
                || resumableCheckpointEngine == .whisper,
            resumableCheckpointEngine: resumableCheckpointEngine,
            treatsModelsUnderOperationAsAbsent: true
        )
    }

    static func accurateTranscribes(podcastLanguageCode: String?) -> Bool {
        OpenCastParakeetModel.v2.transcribes(languageCode: podcastLanguageCode ?? fallbackLanguageCode)
    }

    func skipsAppleSpeech(podcastLanguageCode: String?) -> Bool {
        resumableCheckpointEngine == .whisper
            || accuratePlan(languageCode: podcastLanguageCode ?? Self.fallbackLanguageCode) != nil
    }

    func resolve(
        requestedEngine: AdFreePassTranscriptionEngine,
        podcastLanguageCode: String?
    ) async throws -> EpisodeTranscriptionPlan {
        switch requestedEngine {
        case .productDefault:
            if let accuratePlan = resolveAccurate(podcastLanguageCode: podcastLanguageCode) {
                return accuratePlan
            }
            return try await resolveWithoutAccurate(podcastLanguageCode: podcastLanguageCode)
        case .whisperTiny:
            let modelSummary = try transcriptionModels.installedSummary(for: .whisperTiny)
            return whisperPlan(
                summary: modelSummary,
                languageCode: Self.whisperRunLanguageCode,
                isEngineStrict: true
            )
        case .appleSpeech:
            return try await strictApplePlan(podcastLanguageCode: podcastLanguageCode)
        }
    }

    /// A Parakeet checkpoint's model, then Accurate. It never waits.
    func resolveAccurate(podcastLanguageCode: String?) -> EpisodeTranscriptionPlan? {
        let languageCode = podcastLanguageCode ?? Self.fallbackLanguageCode
        guard let accuratePlan = accuratePlan(languageCode: languageCode) else {
            return nil
        }
        AdFreePassBackgroundRunLog.record(
            "engine resolution accurate parakeet language=\(languageCode)"
        )
        return accuratePlan
    }

    func resolveWithoutAccurate(
        podcastLanguageCode: String?
    ) async throws -> EpisodeTranscriptionPlan {
        let languageCode = podcastLanguageCode ?? Self.fallbackLanguageCode

        if prefersRevocationDurableEngine {
            guard let tinySummary = installedSummary(for: .whisperTiny) else {
                throw EpisodeTranscriptionError.missingSpeechModel
            }
            AdFreePassBackgroundRunLog.record(
                "engine resolution durable whisperTiny language=\(languageCode)"
            )
            return whisperPlan(
                summary: tinySummary,
                languageCode: languageCode,
                isEngineStrict: false
            )
        }

        if appleSpeechAssets.isTranscriberAvailable {
            do {
                let localeIdentifier = try await appleSpeechAssets.ensureInstalledAssets(
                    forLanguageCode: languageCode
                )
                return applePlan(
                    localeIdentifier: localeIdentifier,
                    languageCode: languageCode,
                    isEngineStrict: false
                )
            } catch {
                AdFreePassBackgroundRunLog.record(
                    "engine resolution apple failed language=\(languageCode) fallback=whisperTiny error=\(error.localizedDescription)"
                )
            }
        } else {
            AdFreePassBackgroundRunLog.record(
                "engine resolution apple transcriber unavailable fallback=whisperTiny"
            )
        }

        guard let tinySummary = installedSummary(for: .whisperTiny) else {
            throw EpisodeTranscriptionError.missingSpeechModel
        }

        return whisperPlan(
            summary: tinySummary,
            languageCode: languageCode,
            isEngineStrict: false
        )
    }

    /// A resumable Whisper checkpoint stays on tiny; a Parakeet one keeps Parakeet while its model
    /// is installed, whatever is selected.
    private func accuratePlan(languageCode: String) -> EpisodeTranscriptionPlan? {
        switch resumableCheckpointEngine {
        case .whisper:
            return nil
        case .parakeet:
            if let summary = installedSummary(for: .parakeet) {
                return parakeetPlan(summary: summary, languageCode: languageCode)
            }
        case .appleSpeech, nil:
            break
        }

        guard transcriptionModels.selectedChoice == .accurateParakeet,
              Self.accurateTranscribes(podcastLanguageCode: languageCode),
              let summary = installedSummary(for: .parakeet)
        else {
            return nil
        }
        return parakeetPlan(summary: summary, languageCode: languageCode)
    }

    private func installedSummary(for model: DownloadableTranscriptionModel) -> OpenCastWhisperModelInstalledSummary? {
        if treatsModelsUnderOperationAsAbsent, transcriptionModels.isOperationRunning(for: model) {
            return nil
        }
        return try? transcriptionModels.installedSummary(for: model)
    }

    private func strictApplePlan(podcastLanguageCode: String?) async throws -> EpisodeTranscriptionPlan {
        let languageCode = podcastLanguageCode ?? Self.fallbackLanguageCode
        guard appleSpeechAssets.isTranscriberAvailable else {
            throw AppleSpeechTranscriptionError.transcriberUnavailable
        }
        let (localeIdentifier, status) = await appleSpeechAssets.status(forLanguageCode: languageCode)
        guard let localeIdentifier else {
            throw AppleSpeechTranscriptionError.unsupportedLocale(languageCode)
        }
        guard status == .installed else {
            throw AppleSpeechTranscriptionError.assetsNotInstalled(
                localeIdentifier: localeIdentifier,
                status: status?.rawValue ?? "unknown"
            )
        }
        appleSpeechAssets.recordLocaleUsed(localeIdentifier)
        return applePlan(
            localeIdentifier: localeIdentifier,
            languageCode: languageCode,
            isEngineStrict: true
        )
    }

    private func applePlan(
        localeIdentifier: String,
        languageCode: String,
        isEngineStrict: Bool
    ) -> EpisodeTranscriptionPlan {
        EpisodeTranscriptionPlan(
            runEngine: .appleSpeech,
            modelIdentity: Self.appleModelIdentity(localeIdentifier: localeIdentifier),
            languageCode: languageCode,
            runLanguageCode: languageCode,
            isEngineStrict: isEngineStrict
        )
    }

    private func whisperPlan(
        summary: OpenCastWhisperModelInstalledSummary,
        languageCode: String,
        isEngineStrict: Bool
    ) -> EpisodeTranscriptionPlan {
        EpisodeTranscriptionPlan(
            runEngine: .whisper,
            modelIdentity: EpisodeTranscriptionModelIdentity(summary: summary),
            languageCode: languageCode,
            runLanguageCode: Self.whisperRunLanguageCode,
            isEngineStrict: isEngineStrict
        )
    }

    private func parakeetPlan(
        summary: OpenCastWhisperModelInstalledSummary,
        languageCode: String
    ) -> EpisodeTranscriptionPlan {
        EpisodeTranscriptionPlan(
            runEngine: .parakeet,
            modelIdentity: EpisodeTranscriptionModelIdentity(summary: summary),
            languageCode: languageCode,
            runLanguageCode: languageCode,
            isEngineStrict: false
        )
    }

    static func appleModelIdentity(localeIdentifier: String) -> EpisodeTranscriptionModelIdentity {
        EpisodeTranscriptionModelIdentity(
            modelIdentifier: AppleSpeechTranscriptionService.modelIdentifier(
                localeIdentifier: localeIdentifier
            ),
            version: ProcessInfo.processInfo.operatingSystemVersionString,
            treeSHA256: "asset-status-installed-\(localeIdentifier)"
        )
    }
}
