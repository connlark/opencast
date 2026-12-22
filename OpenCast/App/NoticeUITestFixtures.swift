enum NoticeUITestFixtures {
    static func notice(ruleID: String) -> Notice? {
        switch ruleID {
        case "accurate-model-tip":
            Notice(
                id: ruleID,
                kind: .tip,
                symbol: "waveform",
                title: "Sharper transcripts",
                summary: "Try the Accurate transcript model",
                body: "Accurate gets names and numbers right, for shows in English. You have Fast selected now. The model is about 465 MB.",
                primaryTitle: "Switch to Accurate",
                action: .openSettings(.transcription, highlight: .accurateModel)
            )
        default:
            nil
        }
    }
}
