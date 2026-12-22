protocol NoticeRule {
    var id: String { get }
    var action: NoticeAction { get }

    func notice(from signals: NoticeSignals) async -> Notice?
}
