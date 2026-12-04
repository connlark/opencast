import Observation

/// Each surface that offers Generate Transcript owns one gate; a descendant outside that view's
/// body, such as a toolbar menu, reads it from the environment.
@Observable final class GenerateTranscriptGate {
    enum Answer {
        case downloadModel
        case transcribeWithoutIt
        case cancel
    }

    struct Pending {
        let episode: EpisodeListItemSnapshot
        let question: GenerateTranscriptQuestion
        let tap: (EpisodeListItemSnapshot) -> Void
    }

    /// The held tap, kept past the answer so the dialog's title holds while it dismisses.
    private(set) var pending: Pending?
    var isAsking = false

    /// The tap acts on the episode it was made for: playback can move on while the dialog is up.
    func run(
        episode: EpisodeListItemSnapshot,
        appModel: OpenCastAppModel,
        _ tap: @escaping (EpisodeListItemSnapshot) -> Void
    ) {
        guard !isAsking else {
            return
        }
        guard let question = appModel.generateTranscriptQuestion(for: episode) else {
            tap(episode)
            return
        }
        pending = Pending(episode: episode, question: question, tap: tap)
        isAsking = true
    }

    func answer(_ answer: Answer, to pending: Pending, appModel: OpenCastAppModel) {
        isAsking = false
        switch answer {
        case .downloadModel:
            appModel.installTranscriptionModel(.parakeet)
        case .transcribeWithoutIt:
            pending.tap(pending.episode)
        case .cancel:
            break
        }
    }
}
