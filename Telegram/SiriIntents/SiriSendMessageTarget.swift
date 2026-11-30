import Foundation
import Intents
import Postbox
import SwiftSignalKit
import TelegramCore

func siriSendAllowed(conversationIdentifier: String?, isAppLocked: @autoclosure () -> Bool, carPlayRootPath: String?) -> Bool {
    guard let conversationIdentifier, conversationIdentifier.hasPrefix("carplay:") else {
        return !isAppLocked()
    }
    guard let id = CarPlayConversationIdentifier(conversationIdentifier), let carPlayRootPath else { return false }
    return CarPlayReplySession.isActive(id.sessionId, rootPath: carPlayRootPath)
}

func siriConversationPeerId(_ identifier: String, accountId: AccountRecordId?) -> PeerId? {
    if let carPlay = CarPlayConversationIdentifier(identifier) {
        guard carPlay.accountId == accountId, unreadMessagesIncludePeer(carPlay.peerId) else { return nil }
        return carPlay.peerId
    }
    return MessageHistoryQuery.peerId(identifier)
}

/// The chat a Siri `INSendMessageIntent` is addressed to.
///
/// A reply to a message Siri just read arrives with that message's `conversationIdentifier`
/// (the chat's peer id, as `INMessage` published it) and the message's sender as recipient.
/// For a group message those differ, and sending to the recipient would drop a group reply
/// into the author's private chat, so the conversation wins whenever it is present. Without
/// one, the recipient is a person this extension resolved earlier, whose `customIdentifier`
/// is `tg<peerId>`.
func siriSendMessageTarget(conversationIdentifier: String?, recipientCustomIdentifier: String?, accountId: AccountRecordId? = nil) -> PeerId? {
    if let conversationIdentifier {
        // An invalid explicit ID must never redirect a group reply to its author.
        return siriConversationPeerId(conversationIdentifier, accountId: accountId)
    }
    guard recipientCustomIdentifier?.hasPrefix("tg") == true else { return nil }
    return MessageHistoryQuery.peerId(recipientCustomIdentifier)
}

/// Read/name resolution may find a peer that cannot be messaged. Always apply
/// the same recipient policy after resolving app-only contacts or custom IDs.
func siriRecipientDecisions(postbox: Postbox, accountPeerId: PeerId, person: INPerson) -> Signal<[SiriRecipientDecision], NoError> {
    return matchingSiriHistoryPeople(postbox: postbox, person: person)
    |> mapToSignal { people in
        return postbox.transaction { transaction -> [SiriRecipientDecision] in
            return people.map { person in
                guard let peerId = MessageHistoryQuery.peerId(person.customIdentifier) else { return .unknown }
                return siriRecipientDecision(transaction: transaction, accountPeerId: accountPeerId, peerId: peerId)
            }
        }
    }
}

/// What recipient resolution says about a peer Siri named, by conversation or by a person
/// this extension handed it earlier.
enum SiriRecipientDecision {
    /// The peer is not in the store; Siri has to ask again.
    case unknown
    /// The peer exists but is not something the user may message (a channel, a forum, a chat
    /// they cannot write to). Siri says so, and no send is attempted.
    case refused
    /// The peer Siri should address, as the person it will hand back in the send.
    case person(INPerson)
}

/// Every recipient Siri resolves goes through this, so `peerAcceptsSiriMessages` is applied
/// before Siri ever confirms a message, not only when the send runs.
func siriRecipientDecision(for peer: Peer?, cachedData: CachedPeerData? = nil, accountIsPremium: Bool = false, isAccountPeer: Bool = false) -> SiriRecipientDecision {
    guard let peer else {
        return .unknown
    }
    if !peerAcceptsSiriMessages(peer, cachedData: cachedData, accountIsPremium: accountIsPremium, isAccountPeer: isAccountPeer) {
        return .refused
    }
    return .person(personWithPeer(stableId: "tg\(peer.id.toInt64())", peer: peer))
}

/// Everything the recipient decision reads from the store for one peer.
private struct SiriRecipientContext {
    var peer: Peer?
    var cachedData: CachedPeerData?
    var accountIsPremium: Bool
    var isAccountPeer: Bool

    init(transaction: Transaction, accountPeerId: PeerId, peerId: PeerId) {
        self.peer = transaction.getPeer(peerId)
        self.cachedData = transaction.getPeerCachedData(peerId: peerId)
        self.accountIsPremium = transaction.getPeer(accountPeerId)?.isPremium ?? false
        self.isAccountPeer = peerId == accountPeerId
    }
}

/// The same decision, read out of the store: the peer, its cached data and whether the account
/// itself is Premium. Recipient resolution goes through this; the send goes through
/// `siriRecipientAccepted`, which reads the same rows, so the send can never accept a peer
/// that resolution refused.
func siriRecipientDecision(transaction: Transaction, accountPeerId: PeerId, peerId: PeerId) -> SiriRecipientDecision {
    let context = SiriRecipientContext(transaction: transaction, accountPeerId: accountPeerId, peerId: peerId)
    return siriRecipientDecision(for: context.peer, cachedData: context.cachedData, accountIsPremium: context.accountIsPremium, isAccountPeer: context.isAccountPeer)
}

/// Whether the send may go ahead: the yes/no half of `siriRecipientDecision`, without building
/// the person Siri would be handed (the send has nobody to hand it to).
func siriRecipientAccepted(transaction: Transaction, accountPeerId: PeerId, peerId: PeerId) -> Bool {
    let context = SiriRecipientContext(transaction: transaction, accountPeerId: accountPeerId, peerId: peerId)
    guard let peer = context.peer else {
        return false
    }
    return peerAcceptsSiriMessages(peer, cachedData: context.cachedData, accountIsPremium: context.accountIsPremium, isAccountPeer: context.isAccountPeer)
}
