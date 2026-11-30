import Foundation
import Intents
import TelegramCore

/// A bounded, read-only Siri search. Notification announcements retain their
/// separate exact-message path; they never fall back to this history search.
struct MessageHistoryQuery {
    enum ReadFilter: Equatable {
        case unread
        case read
        case recent
    }

    static let resultLimit = 10
    let readFilter: ReadFilter
    let senderIds: [EnginePeer.Id]
    let sendersOperator: INConditionalOperator
    let groupIds: [EnginePeer.Id]
    let groupsOperator: INConditionalOperator
    let terms: [String]
    let termsOperator: INConditionalOperator
    let startDate: Date?
    let endDate: Date?

    static func peerId(_ identifier: String?) -> EnginePeer.Id? {
        guard let identifier else { return nil }
        let value = identifier.hasPrefix("tg") ? String(identifier.dropFirst(2)) : identifier
        guard let number = Int64(value), (0 ..< (1 << 59)).contains(number) else { return nil }
        let id = EnginePeer.Id(number)
        return unreadMessagesIncludePeer(id) ? id : nil
    }

    init?(intent: INSearchForMessagesIntent, accountPeerId: EnginePeer.Id) {
        // An unresolved name must not turn "read Alice's messages" into a scan
        // of unrelated conversations. Siri's resolution phase supplies these IDs.
        let senders = intent.senders ?? []
        let senderIds = senders.compactMap { Self.peerId($0.customIdentifier) }
        guard senderIds.count == senders.count else { return nil }
        let groups = intent.speakableGroupNames ?? []
        let groupIds = groups.compactMap { Self.peerId($0.vocabularyIdentifier) }
        guard groupIds.count == groups.count else { return nil }
        // This surface reads received messages, not arbitrary outgoing history.
        if let recipients = intent.recipients, !recipients.isEmpty {
            guard intent.recipientsOperator != .none,
                  recipients.allSatisfy({ Self.peerId($0.customIdentifier) == accountPeerId }) else { return nil }
        }
        let supported: INMessageAttributeOptions = [.read, .unread]
        guard intent.attributes.subtracting(supported).isEmpty else { return nil }
        let hasScope = !(intent.conversationIdentifiers ?? []).isEmpty || !senders.isEmpty || !groups.isEmpty || !(intent.searchTerms ?? []).isEmpty || intent.dateTimeRange != nil
        switch intent.attributes.intersection(supported) {
        case .read:
            self.readFilter = .read
        case .unread:
            self.readFilter = .unread
        default:
            // Keep bare "read my messages" as the unread inbox. A targeted
            // search without a read-status restriction can include read messages.
            self.readFilter = intent.attributes.isEmpty && !hasScope ? .unread : .recent
        }
        self.senderIds = senderIds
        self.sendersOperator = intent.sendersOperator
        self.groupIds = groupIds
        self.groupsOperator = intent.speakableGroupNamesOperator
        self.terms = intent.searchTerms ?? []
        self.termsOperator = intent.searchTermsOperator
        func date(_ components: DateComponents?) -> Date? {
            guard let components else { return nil }
            return (components.calendar ?? Calendar.current).date(from: components)
        }
        self.startDate = date(intent.dateTimeRange?.startDateComponents)
        self.endDate = date(intent.dateTimeRange?.endDateComponents)
        if intent.dateTimeRange?.startDateComponents != nil && self.startDate == nil { return nil }
        if intent.dateTimeRange?.endDateComponents != nil && self.endDate == nil { return nil }
        if let startDate = self.startDate, let endDate = self.endDate, startDate > endDate { return nil }
    }

    var hasContentFilters: Bool {
        return !self.senderIds.isEmpty || !self.groupIds.isEmpty || !self.terms.isEmpty || self.startDate != nil || self.endDate != nil
    }

    /// The chats a positive group filter can match. `nil` leaves the chat window unbounded by the filter.
    var includedGroupIds: Set<EnginePeer.Id>? {
        guard !self.groupIds.isEmpty else { return nil }
        let ids = Set(self.groupIds)
        switch self.groupsOperator {
        case .any:
            return ids
        case .all:
            return ids.count == 1 ? ids : []
        case .none:
            return nil
        @unknown default:
            return []
        }
    }

    private func matches(_ values: [Bool], op: INConditionalOperator) -> Bool {
        guard !values.isEmpty else { return true }
        switch op {
        case .all: return values.allSatisfy { $0 }
        case .any: return values.contains(true)
        case .none: return !values.contains(true)
        @unknown default: return false
        }
    }

    func matches(_ message: EngineMessage, readCounters: EnginePeerReadCounters?, accountPeerId: EnginePeer.Id) -> Bool {
        guard unreadMessagesIncludePeer(message.id.peerId), intentMessageIsReadable(message._asMessage(), accountPeerId: accountPeerId) else { return false }
        switch self.readFilter {
        case .unread:
            guard let readCounters, !readCounters.isIncomingMessageIndexRead(message.index) else { return false }
        case .read:
            guard let readCounters, readCounters.isIncomingMessageIndexRead(message.index) else { return false }
        case .recent:
            break
        }
        guard self.matches(self.senderIds.map { message.author?.id == $0 }, op: self.sendersOperator),
              self.matches(self.groupIds.map { message.id.peerId == $0 }, op: self.groupsOperator),
              self.matches(self.terms.map { message.text.localizedCaseInsensitiveContains($0) }, op: self.termsOperator) else { return false }
        let date = Date(timeIntervalSince1970: TimeInterval(message.timestamp))
        return (self.startDate.map { date >= $0 } ?? true) && (self.endDate.map { date <= $0 } ?? true)
    }
}
