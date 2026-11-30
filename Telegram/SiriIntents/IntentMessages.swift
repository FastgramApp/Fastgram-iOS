import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import Contacts
import Intents

extension MessageId {
    init?(string: String) {
        let components = string.components(separatedBy: "_")
        if components.count == 3, let peerIdValue = Int64(components[0]), let namespaceValue = Int32(components[1]), let idValue = Int32(components[2]) {
            self.init(peerId: PeerId(peerIdValue), namespace: namespaceValue, id: idValue)
        } else {
            return nil
        }
    }
}

/// The `INMessage.identifier` handed to Siri for a message; `MessageId.init(string:)` parses it back.
func intentMessageIdentifier(_ id: MessageId) -> String {
    return "\(id.peerId.toInt64())_\(id.namespace)_\(id.id)"
}

func intentMessageIsReadable(_ message: Message, accountPeerId: PeerId) -> Bool {
    if message.flags.contains(.Incoming) {
        return true
    }
    return message.id.peerId == accountPeerId && message.flags.contains(.WasScheduled)
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func getMessages(account: Account, ids: [MessageId]) -> Signal<[INMessage], NoError> {
    return account.postbox.transaction { transaction -> [INMessage] in
        var messages: [INMessage] = []
        for id in ids {
            guard let telegramMessage = transaction.getMessage(id) else {
                continue
            }
            if !intentMessageIsReadable(telegramMessage, accountPeerId: account.peerId) {
                continue
            }
            if let message = messageWithTelegramMessage(telegramMessage) {
                messages.append(message)
            }
        }
        return messages.sorted { $0.dateSent!.compare($1.dateSent!) == .orderedDescending }
    }
}

/// Which chats "read my messages" looks at: private chats, groups and channels. Secret chats
/// stay out (their messages cannot be read or replied to from the extension).
func unreadMessagesIncludePeer(_ peerId: PeerId) -> Bool {
    switch peerId.namespace {
    case Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel:
        return true
    default:
        return false
    }
}

/// The first emission of `signal` that `isSettled` accepts, or, if none arrives within
/// `timeout` seconds, the latest emission so far. A hole-filling view emits an empty
/// loading state first and the filled one once the network has answered; the scan wants
/// the filled one but must not come back empty-handed if the fill never completes.
func firstSettledValue<T>(_ signal: Signal<T, NoError>, isSettled: @escaping (T) -> Bool, timeout: Double) -> Signal<T, NoError> {
    return Signal { subscriber in
        let latest = Atomic<T?>(value: nil)
        let disposable = MetaDisposable()
        let timer = Timer(timeout: timeout, repeat: false, completion: {
            disposable.dispose()
            if let value = latest.with({ $0 }) {
                subscriber.putNext(value)
            }
            subscriber.putCompletion()
        }, queue: Queue.concurrentDefaultQueue())
        disposable.set(signal.start(next: { value in
            if isSettled(value) {
                timer.invalidate()
                subscriber.putNext(value)
                subscriber.putCompletion()
            } else {
                let _ = latest.swap(value)
            }
        }, completed: {
            timer.invalidate()
            if let value = latest.with({ $0 }) {
                subscriber.putNext(value)
            }
            subscriber.putCompletion()
        }))
        timer.start()
        return ActionDisposable {
            timer.invalidate()
            disposable.dispose()
        }
    }
}

/// The views the unread scan reads: the main chat list, and one chat's newest messages.
struct UnreadMessagesViews {
    var accountPeerId: PeerId
    var chatList: Signal<ChatListView, NoError>
    var history: (PeerId, MessageHistoryViewReadState?) -> Signal<MessageHistoryView, NoError>
}

/// How long the scan waits for a view to settle. Each chat list or history fill is one
/// network round trip; Siri gives the extension about ten seconds in total.
let unreadMessagesSettleTimeout: Double = 3.0

/// "Read my messages" on a live account: the account's hole-filling views, settled. The
/// raw store views emit nothing beneath a hole and never fill it, so a chat list or a chat
/// whose top is not loaded would otherwise read as "no new messages".
@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func unreadMessages(account: Account) -> Signal<[INMessage], NoError> {
    return unreadMessages(views: UnreadMessagesViews(
        accountPeerId: account.peerId,
        chatList: firstSettledValue(account.viewTracker.tailChatListView(groupId: .root, count: 20) |> map { $0.0 }, isSettled: { view in
            return !view.entries.contains(where: { entry in
                if case .HoleEntry = entry {
                    return true
                }
                return false
            })
        }, timeout: unreadMessagesSettleTimeout),
        history: { peerId, fixedCombinedReadStates in
            return firstSettledValue(account.viewTracker.aroundMessageHistoryViewForLocation(.peer(peerId: peerId, threadId: nil), index: .upperBound, anchorIndex: .upperBound, count: 10, fixedCombinedReadStates: fixedCombinedReadStates, orderStatistics: .combinedLocation) |> map { $0.0 }, isSettled: { !$0.isLoading }, timeout: unreadMessagesSettleTimeout)
        }
    ))
}

/// Explicit CarPlay selection bypasses the recent-chat window and mute filter,
/// but only reads unread incoming messages in the selected cloud conversations.
func unreadMessagesInConversations(postbox: Postbox, peerIds: [PeerId], history: @escaping (PeerId, MessageHistoryViewReadState?) -> Signal<MessageHistoryView, NoError>) -> Signal<[INMessage], NoError> {
    let peerIds = Array(Set(peerIds.filter(unreadMessagesIncludePeer)))
    guard !peerIds.isEmpty else {
        return .single([])
    }
    return postbox.transaction { transaction -> [(PeerId, CombinedPeerReadState)] in
        return peerIds.compactMap { peerId in
            guard let readState = transaction.getCombinedPeerReadState(peerId), readState.count > 0 else {
                return nil
            }
            return (peerId, readState)
        }
    }
    |> mapToSignal { peers -> Signal<[INMessage], NoError> in
        guard !peers.isEmpty else {
            return .single([])
        }
        return combineLatest(peers.map { peerId, readState in
            return history(peerId, .peer([peerId: readState]))
            |> take(1)
            |> map { view -> [INMessage] in
                return view.entries.compactMap { entry in
                    guard entry.message.id.peerId == peerId,
                          entry.message.flags.contains(.Incoming),
                          !readState.isIncomingMessageIndexRead(entry.message.index) else {
                        return nil
                    }
                    return messageWithTelegramMessage(entry.message)
                }
            }
        })
        |> map { messages in
            return messages.flatMap { $0 }.sorted { ($0.dateSent ?? .distantPast) < ($1.dateSent ?? .distantPast) }
        }
    }
}

/// Recent received messages, including already-read ones when Siri asks for
/// them. Loading history does not advance any read marker; Siri's existing
/// INSetMessageAttributeIntent is responsible for that after playback.
func messageHistory(account: Account, peerIds: [PeerId]?, query: MessageHistoryQuery) -> Signal<[INMessage], NoError> {
    let chats: Signal<[PeerId], NoError>
    let includedGroups = query.includedGroupIds
    if let peerIds {
        chats = .single(includedGroups.map { groups in peerIds.filter(groups.contains) } ?? peerIds)
    } else if let includedGroups {
        chats = .single(Array(includedGroups))
    } else {
        chats = firstSettledValue(account.viewTracker.tailChatListView(groupId: .root, count: 20) |> map { $0.0 }, isSettled: { view in
            return !view.entries.contains(where: { if case .HoleEntry = $0 { return true }; return false })
        }, timeout: unreadMessagesSettleTimeout)
        |> map { view in
            var ids = view.entries.compactMap { entry -> PeerId? in
                if case let .MessageEntry(data) = entry { return data.index.messageIndex.id.peerId }
                return nil
            }
            // Explicit names must also work for archived or less-recent private
            // chats outside the main list's initial window.
            if query.sendersOperator != .none { ids.append(contentsOf: query.senderIds) }
            return ids
        }
    }
    return chats
    |> mapToSignal { ids in
        return messageHistory(postbox: account.postbox, accountPeerId: account.peerId, peerIds: ids, query: query, history: { peerId, readState in
            return firstSettledValue(account.viewTracker.aroundMessageHistoryViewForLocation(.peer(peerId: peerId, threadId: nil), index: .upperBound, anchorIndex: .upperBound, count: 50, fixedCombinedReadStates: readState, orderStatistics: .combinedLocation) |> map { $0.0 }, isSettled: { !$0.isLoading }, timeout: unreadMessagesSettleTimeout)
        })
    }
}

/// The store-backed seam is also used by regression tests with real read states.
func messageHistory(postbox: Postbox, accountPeerId: PeerId, peerIds: [PeerId], query: MessageHistoryQuery, history: @escaping (PeerId, MessageHistoryViewReadState?) -> Signal<MessageHistoryView, NoError>) -> Signal<[INMessage], NoError> {
    let peerIds = Array(Set(peerIds.filter(unreadMessagesIncludePeer))).sorted()
    guard !peerIds.isEmpty else { return .single([]) }
    return postbox.transaction { transaction -> [(PeerId, CombinedPeerReadState?)] in
        return peerIds.compactMap { peerId in
            guard transaction.getPeer(peerId) != nil else { return nil }
            return (peerId, transaction.getCombinedPeerReadState(peerId))
        }
    }
    |> mapToSignal { peers -> Signal<[INMessage], NoError> in
        guard !peers.isEmpty else { return .single([]) }
        return combineLatest(peers.map { peerId, readState in
            return history(peerId, readState.map { .peer([peerId: $0]) })
            |> take(1)
            |> map { view -> [Message] in
                return view.entries.compactMap { entry in
                    guard entry.message.id.peerId == peerId, query.matches(EngineMessage(entry.message), readCounters: readState.map { EnginePeerReadCounters(state: $0, isMuted: false) }, accountPeerId: accountPeerId) else { return nil }
                    return entry.message
                }
            }
        })
        |> map { results in
            var seen = Set<MessageId>()
            let newest = results.flatMap { $0 }.sorted { $0.index > $1.index }
                .filter { seen.insert($0.id).inserted }
                .compactMap(messageWithTelegramMessage)
            let bounded = Array(newest.prefix(MessageHistoryQuery.resultLimit))
            // A single conversation is read in conversational order. Across
            // conversations, start with the most recent message as before.
            return peerIds.count == 1 ? Array(bounded.reversed()) : bounded
        }
    }
}

/// The same scan over the raw store, for tests; a store without holes reads the same.
@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func unreadMessages(postbox: Postbox, accountPeerId: PeerId) -> Signal<[INMessage], NoError> {
    return unreadMessages(views: UnreadMessagesViews(
        accountPeerId: accountPeerId,
        chatList: postbox.tailChatListView(groupId: .root, count: 20, summaryComponents: ChatListEntrySummaryComponents()) |> take(1) |> map { $0.0 },
        history: { peerId, fixedCombinedReadStates in
            return postbox.aroundMessageHistoryViewForLocation(.peer(peerId: peerId, threadId: nil), anchor: .upperBound, ignoreMessagesInTimestampRange: nil, ignoreMessageIds: Set(), count: 10, fixedCombinedReadStates: fixedCombinedReadStates, topTaggedMessageIdNamespaces: Set(), tag: nil, appendMessagesFromTheSameGroup: false, namespaces: .not(Namespaces.Message.allNonRegular), orderStatistics: .combinedLocation) |> take(1) |> map { $0.0 }
        }
    ))
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func unreadMessages(views: UnreadMessagesViews) -> Signal<[INMessage], NoError> {
    return views.chatList
    |> take(1)
    |> mapToSignal { view -> Signal<[INMessage], NoError> in
        var signals: [Signal<[INMessage], NoError>] = []
        // What the scan decided about each chat, for the extension's log: this is the only
        // way to see why "read my messages" came back empty on a device.
        var considered: [String] = []
        var holes = 0
        for entry in view.entries {
            guard case let .MessageEntry(entryData) = entry else {
                holes += 1
                continue
            }
            let index = entryData.index
            let peerId = index.messageIndex.id.peerId
            let readState = entryData.readState
            let isMuted = entryData.isRemovedFromTotalUnreadCount
            
            if !unreadMessagesIncludePeer(peerId) {
                considered.append("\(peerId): excluded namespace")
                continue
            }
            
            var hasUnread = false
            var fixedCombinedReadStates: MessageHistoryViewReadState?
            if let readState = readState {
                hasUnread = readState.state.count != 0
                fixedCombinedReadStates = .peer([peerId: readState.state])
            }
            
            guard !isMuted, hasUnread else {
                considered.append("\(peerId): \(isMuted ? "muted" : "no unread") (readState: \(readState.map { "\($0.state)" } ?? "nil"))")
                continue
            }
            considered.append("\(peerId): scanning")
            
            signals.append(views.history(peerId, fixedCombinedReadStates)
            |> take(1)
            |> map { view -> [INMessage] in
                var messages: [INMessage] = []
                var unreadEntries = 0
                var unconvertible = 0
                for entry in view.entries {
                    if !intentMessageIsReadable(entry.message, accountPeerId: views.accountPeerId) {
                        continue
                    }
                    var isRead = true
                    if let readState = readState {
                        isRead = readState.state.isIncomingMessageIndexRead(entry.message.index)
                    }
                    
                    if !isRead {
                        unreadEntries += 1
                        if let message = messageWithTelegramMessage(entry.message) {
                            messages.append(message)
                        } else {
                            unconvertible += 1
                        }
                    }
                }
                Logger.shared.log("SiriIntents", "unreadMessages \(peerId): history entries: \(view.entries.count), isLoading: \(view.isLoading), holeLater: \(view.holeLater), unread: \(unreadEntries), unconvertible: \(unconvertible), read state: \(readState.map { "\($0.state)" } ?? "nil")")
                return messages
            })
        }
        Logger.shared.log("SiriIntents", "unreadMessages chat list: \(view.entries.count) entries, \(holes) holes; \(considered.joined(separator: "; "))")
        
        if signals.isEmpty {
            return .single([])
        } else {
            return combineLatest(signals)
            |> map { results -> [INMessage] in
                let messages = results.flatMap { $0 }.sorted { $0.dateSent!.compare($1.dateSent!) == .orderedDescending }
                Logger.shared.log("SiriIntents", "unreadMessages result: \(messages.count) messages")
                return messages
            }
        }
    }
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
struct CallRecord {
    let identifier: String
    let date: Date
    let caller: INPerson
    let duration: Int32?
    let unseen: Bool
    
    @available(iOSApplicationExtension 11.0, iOS 11.0, *)
    var intentCall: INCallRecord {
        return INCallRecord(identifier: self.identifier, dateCreated: self.date, caller: self.caller, callRecordType: .missed, callCapability: .audioCall, callDuration: self.duration.flatMap(Double.init), unseen: self.unseen)
    }
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func missedCalls(account: Account) -> Signal<[CallRecord], NoError> {
    return account.viewTracker.callListView(type: .missed, index: MessageIndex.absoluteUpperBound(), count: 30)
    |> take(1)
    |> map { view -> [CallRecord] in
        var calls: [CallRecord] = []
        for entry in view.entries {
            switch entry {
                case let .message(_, messages):
                    for message in messages {
                        if let call = callWithTelegramMessage(message, account: account) {
                            calls.append(call)
                        }
                    }
                default:
                    break
            }
        }
        return calls.sorted { $0.date.compare($1.date) == .orderedDescending }
    }
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
private func callWithTelegramMessage(_ telegramMessage: Message, account: Account) -> CallRecord? {
    guard let author = telegramMessage.author, let user = telegramMessage.peers[author.id] as? TelegramUser else {
        return nil
    }
    
    let identifier = intentMessageIdentifier(telegramMessage.id)
    let personHandle: INPersonHandle
    if #available(iOSApplicationExtension 10.2, iOS 10.2, *) {
        var type: INPersonHandleType
        var label: INPersonHandleLabel?
        if let username = user.addressName {
            label = INPersonHandleLabel(rawValue: "@\(username)")
            type = .unknown
        } else if let phone = user.phone {
            label = INPersonHandleLabel(rawValue: formatPhoneNumber(phone))
            type = .phoneNumber
        } else {
            label = nil
            type = .unknown
        }
        personHandle = INPersonHandle(value: user.phone ?? "", type: type, label: label)
    } else {
        personHandle = INPersonHandle(value: user.phone ?? "", type: .phoneNumber)
    }
    
    let caller = INPerson(personHandle: personHandle, nameComponents: nil, displayName: user.nameOrPhone, image: nil, contactIdentifier: nil, customIdentifier: "tg\(user.id.toInt64())")
    let date = Date(timeIntervalSince1970: TimeInterval(telegramMessage.timestamp))
    
    var duration: Int32?
    for media in telegramMessage.media {
        if let action = media as? TelegramMediaAction, case let .phoneCall(_, _, callDuration, _) = action.action {
            duration = callDuration
        }
    }
    
    return CallRecord(identifier: identifier, date: date, caller: caller, duration: duration, unseen: true)
}

/// The Siri-facing sender of a message: its author when that is a user (the Telegram service
/// account excepted), or the channel itself for a channel post. Anything else has no sender
/// Siri could name, and such a message is not read out.
@available(iOSApplicationExtension 10.0, iOS 10.0, *)
private func intentSender(for author: Peer) -> INPerson? {
    let personIdentifier = "tg\(author.id.toInt64())"
    if let user = author as? TelegramUser {
        if user.id.id._internalGetInt64Value() == 777000 {
            return nil
        }
        // The same builder recipient resolution uses: Siri matches the sender it read from
        // against the recipient of a reply by handle.
        return personWithUser(stableId: personIdentifier, user: user)
    } else if author is TelegramChannel {
        return personWithPeer(stableId: personIdentifier, peer: author)
    } else {
        return nil
    }
}

/// The name Siri prefixes a message with when it was posted in a group ("Alice in Weekend
/// Ride"). Private chats and channels have none: there the sender is the conversation. Nor
/// does a message the group itself wrote (an anonymous admin), whose sender already is the
/// group.
private func intentGroupName(for chatPeer: Peer?, author: Peer) -> String? {
    if let chatPeer, chatPeer.id == author.id {
        return nil
    }
    switch chatPeer {
    case let group as TelegramGroup:
        return group.title
    case let channel as TelegramChannel:
        if case .group = channel.info {
            return channel.title
        }
        return nil
    default:
        return nil
    }
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
func messageWithTelegramMessage(_ telegramMessage: Message) -> INMessage? {
    guard let author = telegramMessage.author, let sender = intentSender(for: author) else {
        return nil
    }
    let groupName = intentGroupName(for: telegramMessage.peers[telegramMessage.id.peerId], author: author)
    
    let identifier = intentMessageIdentifier(telegramMessage.id)
    let date = Date(timeIntervalSince1970: TimeInterval(telegramMessage.timestamp))
    
    let message: INMessage
    if #available(iOSApplicationExtension 11.0, iOS 11.0, *) {
        var messageType: INMessageType = .text
        loop: for media in telegramMessage.media {
            if media is TelegramMediaImage {
                messageType = .mediaImage
                break loop
            }
            else if let file = media as? TelegramMediaFile {
                if file.isVideo {
                    messageType = .mediaVideo
                    break loop
                } else if file.isMusic {
                    messageType = .mediaAudio
                    break loop
                } else if file.isVoice {
                    messageType = .mediaAudio
                    break loop
                } else if file.isSticker || file.isAnimatedSticker {
                    messageType = .sticker
                    break loop
                } else if file.isAnimated {
                    messageType = .mediaVideo
                    break loop
                } else if #available(iOSApplicationExtension 12.0, iOS 12.0, *) {
                    messageType = .file
                    break loop
                }
            } else if media is TelegramMediaMap {
                messageType = .mediaLocation
                break loop
            } else if media is TelegramMediaContact {
                messageType = .mediaAddressCard
                break loop
            }
        }
        
        if telegramMessage.text.isEmpty && messageType == .text {
            return nil
        }
    
        message = INMessage(identifier: identifier, conversationIdentifier: "\(telegramMessage.id.peerId.toInt64())", content: telegramMessage.text, dateSent: date, sender: sender, recipients: [], groupName: groupName.flatMap { INSpeakableString(spokenPhrase: $0) }, messageType: messageType)
    } else {
        if telegramMessage.text.isEmpty {
            return nil
        }
        message = INMessage(identifier: identifier, content: telegramMessage.text, dateSent: date, sender: sender, recipients: [])
    }
    
    return message
}
