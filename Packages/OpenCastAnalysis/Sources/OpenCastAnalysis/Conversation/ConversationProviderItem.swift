/// One item of a provider's reply, kept as received so it goes back unchanged. It can hold
/// reasoning state the provider signs or encrypts: no textual or reflected form shows it.
public struct ConversationProviderItem: Sendable, Hashable {
    package let json: JSONValue

    package init(_ json: JSONValue) {
        self.json = json
    }
}

extension ConversationProviderItem: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "ConversationProviderItem(<opaque>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
