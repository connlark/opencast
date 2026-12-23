protocol NoticeRule {
    var id: String { get }

    func notice(from signals: NoticeSignals) async -> Notice?
}
