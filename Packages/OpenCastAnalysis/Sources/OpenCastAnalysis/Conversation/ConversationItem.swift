public enum ConversationItem: Sendable, Hashable {
    case userText(String)
    case model(ConversationModelItem)
    case toolResult(ConversationToolResult)
}

public struct ConversationModelItem: Sendable, Hashable {
    public enum Content: Sendable, Hashable {
        case text(String)
        case toolCall(ConversationToolCall)
        /// Reasoning state or an item this build does not read.
        case opaque
    }

    public var content: Content
    package var verbatim: ConversationProviderItem

    package init(_ content: Content, verbatim: ConversationProviderItem) {
        self.content = content
        self.verbatim = verbatim
    }
}

public struct ConversationToolCall: Sendable, Hashable {
    /// The provider's id for the call; Gemini may give none.
    public var id: String?
    public var name: String
    /// An object, or `.null` when the provider's arguments were not one.
    public var arguments: JSONValue

    public init(id: String?, name: String, arguments: JSONValue) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

public struct ConversationToolResult: Sendable, Hashable {
    public var callID: String?
    public var name: String
    /// A JSON object.
    public var output: JSONValue

    public init(callID: String?, name: String, output: JSONValue) {
        self.callID = callID
        self.name = name
        self.output = output
    }
}

public struct ConversationToolDeclaration: Sendable, Hashable {
    public var name: String
    public var description: String
    /// A JSON Schema object. A property outside `required` is optional.
    public var parameters: JSONValue

    public init(name: String, description: String, parameters: JSONValue) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}
