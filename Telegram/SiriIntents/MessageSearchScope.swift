import Foundation
import Intents
import TelegramCore

/// What an `INSearchForMessagesIntent` is asking for.
///
/// Siri sends the same intent in two very different situations. "Read my messages" carries
/// no filters and means every unread message. Announcing a notification (AirPods, CarPlay
/// tap-to-read) carries the delivered notification's request identifier in
/// `notificationIdentifiers` and means only the message behind that notification; answering
/// it with the unread backlog made Siri re-read every earlier message on each new one
/// (bugs.telegram.org/c/6940).
enum MessageSearchScope: Equatable {
    /// Only the messages the named delivered notifications stand for.
    case notifications([String])
    /// The messages Siri already knows by identifier (a "repeat", or a follow-up).
    case messages([EngineMessage.Id])
    /// A conversation selected in the CarPlay chat list, including a muted chat.
    case conversations([EnginePeer.Id])
    /// Every unread message, minus those behind the named notifications.
    case unread(excludingNotifications: [String])
}

func messageSearchConversationPeerIds(_ identifiers: [String]?, op: INConditionalOperator, accountId: AccountRecordId?) -> [EnginePeer.Id]? {
    guard let identifiers, !identifiers.isEmpty else { return nil }
    let parsedIds = identifiers.compactMap { siriConversationPeerId($0, accountId: accountId) }
    let peerIds = Array(Set(parsedIds)).sorted()
    switch op {
    case .any: return peerIds
    case .all: return parsedIds.count == identifiers.count && peerIds.count == 1 ? peerIds : []
    case .none: return []
    @unknown default: return []
    }
}

func messageSearchScope(notificationIdentifiers: [String]?, notificationIdentifiersOperator: INConditionalOperator, identifiers: [String]?, conversationIdentifiers: [String]? = nil, conversationIdentifiersOperator: INConditionalOperator = .any, accountId: AccountRecordId? = nil) -> MessageSearchScope {
    let conversationPeerIds = messageSearchConversationPeerIds(conversationIdentifiers, op: conversationIdentifiersOperator, accountId: accountId)
    // Message identifiers are the ones this extension handed to Siri, so they name the exact
    // messages and need no lookup; they win over a notification link that may be missing.
    if let identifiers {
        let messageIds = identifiers.compactMap(EngineMessage.Id.init(string:))
        if !messageIds.isEmpty {
            return .messages(messageIds.filter { conversationPeerIds?.contains($0.peerId) ?? true })
        }
    }
    if let notificationIdentifiers, !notificationIdentifiers.isEmpty {
        switch notificationIdentifiersOperator {
        case .none:
            break
        case .all, .any:
            return .notifications(notificationIdentifiers)
        @unknown default:
            return .notifications(notificationIdentifiers)
        }
    }
    if let identifiers, !identifiers.isEmpty {
        // Explicit identifiers this build cannot parse name nothing; do not widen to the backlog.
        return .messages([])
    }
    if let conversationPeerIds {
        return .conversations(conversationPeerIds)
    }
    return .unread(excludingNotifications: notificationIdentifiersOperator == .none ? notificationIdentifiers ?? [] : [])
}

func messageSearchScope(for intent: INSearchForMessagesIntent, accountId: AccountRecordId? = nil) -> MessageSearchScope {
    return messageSearchScope(
        notificationIdentifiers: intent.notificationIdentifiers,
        notificationIdentifiersOperator: intent.notificationIdentifiersOperator,
        identifiers: intent.identifiers,
        conversationIdentifiers: intent.conversationIdentifiers,
        conversationIdentifiersOperator: intent.conversationIdentifiersOperator,
        accountId: accountId
    )
}
