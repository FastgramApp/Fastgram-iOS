import Darwin
import Foundation
import Intents
import Postbox
import SwiftSignalKit
import TelegramCore
import XCTest
@testable import SiriMessageHistorySupport

final class MessageHistoryTests: XCTestCase {
    private var store: TestPostbox!
    private let me = IntentMessageFixtures.user(1000, firstName: "Me")
    private let alice = IntentMessageFixtures.user(1001, firstName: "Alice")
    private let bob = IntentMessageFixtures.user(1002, firstName: "Bob")

    override func setUpWithError() throws {
        self.store = try TestPostbox(name: "siri-history")
    }

    override func tearDownWithError() throws {
        self.store.close()
        self.store = nil
    }

    private func intent(attributes: INMessageAttributeOptions = [], peers: [PeerId]? = nil, senders: [INPerson]? = nil, terms: [String]? = nil, date: INDateComponentsRange? = nil, groups: [INSpeakableString]? = nil) -> INSearchForMessagesIntent {
        return INSearchForMessagesIntent(recipients: nil, senders: senders, searchTerms: terms, attributes: attributes, dateTime: date, identifiers: nil, notificationIdentifiers: nil, speakableGroupNames: groups, conversationIdentifiers: peers?.map { String($0.toInt64()) })
    }

    private func seed(_ peer: TelegramUser, readUpTo: Int32, messages: [(Int32, String, Bool)]) {
        self.store.transaction { transaction in
            transaction.updatePeersInternal([self.me, peer], update: { _, updated in updated })
            transaction.updatePeerChatListInclusion(peer.id, inclusion: .ifHasMessagesOrOneOf(groupId: .root, pinningIndex: nil, minTimestamp: nil))
            let stored = messages.map { id, text, incoming in
                StoreMessage(id: MessageId(peerId: peer.id, namespace: Namespaces.Message.Cloud, id: id), customStableId: nil, globallyUniqueId: nil, groupingKey: nil, threadId: nil, timestamp: 1_700_000_000 + id, flags: incoming ? [.Incoming] : [], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: incoming ? peer.id : self.me.id, text: text, attributes: [], media: [])
            }
            let _ = transaction.addMessages(stored, location: .UpperHistoryBlock)
            transaction.resetIncomingReadStates([peer.id: [Namespaces.Message.Cloud: .idBased(maxIncomingReadId: readUpTo, maxOutgoingReadId: 0, maxKnownId: messages.map { $0.0 }.max() ?? 0, count: Int32(messages.filter { $0.2 && $0.0 > readUpTo }.count), markedUnread: false)]])
        }
    }

    private func scan(_ intent: INSearchForMessagesIntent, peers: [PeerId]) throws -> [INMessage] {
        let query = try XCTUnwrap(MessageHistoryQuery(intent: intent, accountPeerId: self.me.id))
        return self.store.first(messageHistory(postbox: self.store.postbox, accountPeerId: self.me.id, peerIds: peers, query: query, history: { peerId, readState in
            return self.store.postbox.aroundMessageHistoryViewForLocation(.peer(peerId: peerId, threadId: nil), anchor: .upperBound, ignoreMessagesInTimestampRange: nil, ignoreMessageIds: Set(), count: 50, fixedCombinedReadStates: readState, topTaggedMessageIdNamespaces: Set(), tag: nil, appendMessagesFromTheSameGroup: false, namespaces: .not(Namespaces.Message.allNonRegular), orderStatistics: .combinedLocation)
            |> map { $0.0 }
        })) ?? []
    }

    func testBareRequestRemainsUnreadButScopedRequestCanReadHistory() throws {
        XCTAssertEqual(try XCTUnwrap(MessageHistoryQuery(intent: self.intent(), accountPeerId: self.me.id)).readFilter, .unread)
        XCTAssertEqual(try XCTUnwrap(MessageHistoryQuery(intent: self.intent(peers: [self.alice.id]), accountPeerId: self.me.id)).readFilter, .recent)
        XCTAssertEqual(try XCTUnwrap(MessageHistoryQuery(intent: self.intent(attributes: [.read, .unread]), accountPeerId: self.me.id)).readFilter, .recent)
    }

    func testAlreadyReadConversationReturnsReceivedHistoryInOrder() throws {
        self.seed(self.alice, readUpTo: 12, messages: [(10, "first", true), (11, "my reply", false), (12, "last", true)])
        XCTAssertEqual(try self.scan(self.intent(peers: [self.alice.id]), peers: [self.alice.id]).map(\.content), ["first", "last"])
    }

    func testReadAndUnreadFiltersRemainDistinct() throws {
        self.seed(self.alice, readUpTo: 10, messages: [(10, "read", true), (11, "unread", true)])
        XCTAssertEqual(try self.scan(self.intent(attributes: .read, peers: [self.alice.id]), peers: [self.alice.id]).map(\.content), ["read"])
        XCTAssertEqual(try self.scan(self.intent(attributes: .unread, peers: [self.alice.id]), peers: [self.alice.id]).map(\.content), ["unread"])
    }

    func testHistorySearchDoesNotChangeReadMarkers() throws {
        self.seed(self.alice, readUpTo: 10, messages: [(10, "read", true), (11, "unread", true)])
        let before = try XCTUnwrap(self.store.transaction { $0.getCombinedPeerReadState(self.alice.id) } ?? nil)
        _ = try self.scan(self.intent(peers: [self.alice.id]), peers: [self.alice.id])
        let after = try XCTUnwrap(self.store.transaction { $0.getCombinedPeerReadState(self.alice.id) } ?? nil)
        XCTAssertEqual(before.count, after.count)
        XCTAssertEqual(before.count, 1)
    }

    func testMostRecentTenAreReturnedWithoutRepeatingDuplicatePeers() throws {
        self.seed(self.alice, readUpTo: 30, messages: (1 ... 20).map { (Int32($0), "message \($0)", true) })
        let result = try self.scan(self.intent(attributes: .read, peers: [self.alice.id]), peers: [self.alice.id, self.alice.id])
        XCTAssertEqual(result.map(\.content), (11 ... 20).map { "message \($0)" })
    }

    func testAnExplicitSenderNeverReadsAnotherPersonsMessages() throws {
        self.seed(self.alice, readUpTo: 20, messages: [(10, "Alice", true)])
        self.seed(self.bob, readUpTo: 20, messages: [(11, "Bob", true)])
        let sender = personWithUser(stableId: "alice", user: self.alice)
        XCTAssertEqual(try self.scan(self.intent(attributes: .read, senders: [sender]), peers: [self.alice.id, self.bob.id]).map(\.content), ["Alice"])
    }

    func testUnresolvedNamesAndUnsupportedAttributesFailClosed() {
        let unresolved = INPerson(personHandle: INPersonHandle(value: "Alice", type: .unknown), nameComponents: nil, displayName: "Alice", image: nil, contactIdentifier: nil, customIdentifier: nil)
        XCTAssertNil(MessageHistoryQuery(intent: self.intent(senders: [unresolved]), accountPeerId: self.me.id))
        XCTAssertNil(MessageHistoryQuery(intent: self.intent(attributes: .flagged), accountPeerId: self.me.id))
        let group = INSpeakableString(spokenPhrase: "Unknown Group")
        XCTAssertNil(MessageHistoryQuery(intent: self.intent(groups: [group]), accountPeerId: self.me.id))
    }

    func testSearchTermsAreAppliedToAlreadyReadMessages() throws {
        self.seed(self.alice, readUpTo: 20, messages: [(10, "Train at eight", true), (11, "Dinner", true)])
        XCTAssertEqual(try self.scan(self.intent(attributes: .read, terms: ["TRAIN"]), peers: [self.alice.id]).map(\.content), ["Train at eight"])
    }

    func testDateRangeIsAppliedToAlreadyReadMessages() throws {
        self.seed(self.alice, readUpTo: 20, messages: [(10, "inside", true), (11, "outside", true)])
        let calendar = Calendar(identifier: .gregorian)
        let start = calendar.dateComponents(in: TimeZone(secondsFromGMT: 0)!, from: Date(timeIntervalSince1970: 1_700_000_010))
        let end = calendar.dateComponents(in: TimeZone(secondsFromGMT: 0)!, from: Date(timeIntervalSince1970: 1_700_000_010))
        let range = INDateComponentsRange(start: start, end: end)
        XCTAssertEqual(try self.scan(self.intent(attributes: .read, date: range), peers: [self.alice.id]).map(\.content), ["inside"])
    }

    func testMalformedOrSecretConversationDoesNotWidenIntoOtherChats() throws {
        let secret = PeerId(namespace: Namespaces.Peer.SecretChat, id: PeerId.Id._internalFromInt64Value(7))
        for identifier in ["bad", String(secret.toInt64())] {
            let intent = INSearchForMessagesIntent(recipients: nil, senders: nil, searchTerms: nil, attributes: .read, dateTime: nil, identifiers: nil, notificationIdentifiers: nil, speakableGroupNames: nil, conversationIdentifiers: [identifier])
            XCTAssertEqual(messageSearchScope(for: intent), .conversations([]))
        }
        XCTAssertTrue(try self.scan(self.intent(attributes: .read), peers: [secret]).isEmpty)
    }

    func testDonatedAndCarPlayConversationIdentifiersResolveToTheSameChat() {
        let id = self.alice.id.toInt64()
        XCTAssertEqual(messageSearchScope(notificationIdentifiers: nil, notificationIdentifiersOperator: .any, identifiers: nil, conversationIdentifiers: ["tg\(id)"]), .conversations([self.alice.id]))
        XCTAssertEqual(MessageHistoryQuery.peerId("tg\(id)"), MessageHistoryQuery.peerId(String(id)))
    }

    func testOutOfRangePeerIdsAreRejectedBeforeDecoding() {
        for number in [Int64(-1), Int64.min, 1 << 59, Int64.max] {
            XCTAssertNil(MessageHistoryQuery.peerId(String(number)))
            XCTAssertNil(MessageHistoryQuery.peerId("tg\(number)"))
        }
    }

    func testNamedGroupRestrictsTheHistoryWindow() throws {
        let group = IntentMessageFixtures.group(2001, title: "Weekend Ride")
        let name = INSpeakableString(vocabularyIdentifier: "tg\(group.id.toInt64())", spokenPhrase: group.title, pronunciationHint: nil)
        let query = try XCTUnwrap(MessageHistoryQuery(intent: self.intent(groups: [name]), accountPeerId: self.me.id))
        XCTAssertEqual(query.includedGroupIds, Set([group.id]))
        XCTAssertNil(try XCTUnwrap(MessageHistoryQuery(intent: self.intent(), accountPeerId: self.me.id)).includedGroupIds)
    }

    func testNotificationsAndRepeatKeepTheirExactMessageScopes() {
        let id = "\(self.alice.id.toInt64())_0_10"
        XCTAssertEqual(messageSearchScope(notificationIdentifiers: ["notification"], notificationIdentifiersOperator: .any, identifiers: nil), .notifications(["notification"]))
        XCTAssertEqual(messageSearchScope(notificationIdentifiers: ["notification"], notificationIdentifiersOperator: .any, identifiers: [id]), .messages([MessageId(peerId: self.alice.id, namespace: 0, id: 10)]))
    }

    func testHistorySenderResolvesByAppIdWithoutAddressBookPermission() {
        self.seed(self.alice, readUpTo: 10, messages: [(10, "hello", true)])
        let sender = personWithUser(stableId: "tg\(self.alice.id.toInt64())", user: self.alice)
        let people = self.store.first(matchingSiriHistoryPeople(postbox: self.store.postbox, person: sender)) ?? []
        XCTAssertEqual(people.map(\.customIdentifier), ["tg\(self.alice.id.toInt64())"])
    }

    func testUnknownAppIdDoesNotFallBackToAnotherPersonWithTheSameName() {
        self.seed(self.alice, readUpTo: 10, messages: [(10, "hello", true)])
        let unknownId = PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(9999))
        let sender = INPerson(personHandle: INPersonHandle(value: "Alice", type: .unknown), nameComponents: nil, displayName: "Alice", image: nil, contactIdentifier: nil, customIdentifier: "tg\(unknownId.toInt64())")
        XCTAssertTrue((self.store.first(matchingSiriHistoryPeople(postbox: self.store.postbox, person: sender)) ?? []).isEmpty)
    }

    func testFastgramOnlyContactResolvesWithoutAnyAddressBookId() {
        self.seed(self.alice, readUpTo: 10, messages: [(10, "hello", true)])
        let person = INPerson(personHandle: INPersonHandle(value: "Alice", type: .unknown), nameComponents: nil, displayName: "Alice", image: nil, contactIdentifier: nil, customIdentifier: nil)
        let people = self.store.first(matchingSiriHistoryPeople(postbox: self.store.postbox, person: person)) ?? []
        XCTAssertEqual(people.map(\.customIdentifier), ["tg\(self.alice.id.toInt64())"])
        let decisions = self.store.first(siriRecipientDecisions(postbox: self.store.postbox, accountPeerId: self.me.id, person: person)) ?? []
        XCTAssertEqual(decisions.count, 1)
        if case let .person(resolved)? = decisions.first { XCTAssertEqual(resolved.customIdentifier, "tg\(self.alice.id.toInt64())") }
        else { XCTFail("Fastgram-only private contact should be a valid recipient") }
    }

    func testUnavailableAddressBookDoesNotSubstituteSameNamedFastgramContact() {
        self.seed(self.alice, readUpTo: 10, messages: [(10, "hello", true)])
        let person = INPerson(personHandle: INPersonHandle(value: "Alice", type: .unknown), nameComponents: nil, displayName: "Alice", image: nil, contactIdentifier: "unavailable-system-contact", customIdentifier: nil)
        let people = self.store.first(matchingSiriHistoryPeople(postbox: self.store.postbox, person: person, deviceContacts: { _ in .fail(.generic) })) ?? []
        XCTAssertTrue(people.isEmpty)
        let unmapped = self.store.first(matchingSiriHistoryPeople(postbox: self.store.postbox, person: person, deviceContacts: { _ in .single([]) })) ?? []
        XCTAssertTrue(unmapped.isEmpty)
    }

    func testAmbiguousFastgramNamesRemainAmbiguous() {
        self.seed(self.alice, readUpTo: 10, messages: [(10, "first Alice", true)])
        let other = IntentMessageFixtures.user(1003, firstName: "Alice")
        self.seed(other, readUpTo: 10, messages: [(10, "other Alice", true)])
        let person = INPerson(personHandle: INPersonHandle(value: "Alice", type: .unknown), nameComponents: nil, displayName: "Alice", image: nil, contactIdentifier: nil, customIdentifier: nil)
        let people = self.store.first(matchingSiriHistoryPeople(postbox: self.store.postbox, person: person)) ?? []
        XCTAssertEqual(Set(people.compactMap(\.customIdentifier)), Set(["tg\(self.alice.id.toInt64())", "tg\(other.id.toInt64())"]))
    }

    func testCallResolutionOnlyOffersCallableUsers() {
        let group = IntentMessageFixtures.group(2001, title: "Alice")
        let supergroup = IntentMessageFixtures.supergroup(3001, title: "Alice")
        self.seed(self.alice, readUpTo: 1, messages: [(1, "hello", true)])
        self.store.transaction { transaction in
            transaction.updatePeersInternal([group, supergroup], update: { _, updated in updated })
        }
        for peer in [self.me as Peer, group, supergroup] {
            let person = personWithPeer(stableId: "tg\(peer.id.toInt64())", peer: peer)
            XCTAssertTrue((self.store.first(matchingSiriCallPeople(postbox: self.store.postbox, accountPeerId: self.me.id, person: person)) ?? []).isEmpty)
        }
        let alice = personWithUser(stableId: "tg\(self.alice.id.toInt64())", user: self.alice)
        let people = self.store.first(matchingSiriCallPeople(postbox: self.store.postbox, accountPeerId: self.me.id, person: alice)) ?? []
        XCTAssertEqual(people.map(\.customIdentifier), [alice.customIdentifier])
    }

    func testDonatedConversationIsAuthoritativeForReplies() {
        XCTAssertEqual(siriSendMessageTarget(conversationIdentifier: "tg\(self.alice.id.toInt64())", recipientCustomIdentifier: "tg\(self.bob.id.toInt64())"), self.alice.id)
        XCTAssertNil(siriSendMessageTarget(conversationIdentifier: "invalid", recipientCustomIdentifier: "tg\(self.bob.id.toInt64())"))
    }

    func testCarPlayReplyIsBoundToTheOriginatingAccount() {
        let original = AccountRecordId(rawValue: -7)
        let switched = AccountRecordId(rawValue: 9)
        let id = CarPlayConversationIdentifier(accountId: original, peerId: self.alice.id, sessionId: UUID()).stringValue
        let recipient = "tg\(self.alice.id.toInt64())"
        XCTAssertEqual(siriSendMessageTarget(conversationIdentifier: id, recipientCustomIdentifier: recipient, accountId: original), self.alice.id)
        XCTAssertNil(siriSendMessageTarget(conversationIdentifier: id, recipientCustomIdentifier: recipient, accountId: switched))
        XCTAssertNil(siriSendMessageTarget(conversationIdentifier: id, recipientCustomIdentifier: recipient))
    }

    func testOnlyLiveCarPlayReplyCanSendWhileAppIsLocked() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var session = CarPlayReplySession(rootPath: directory.path)
        let sessionId = try XCTUnwrap(session?.id)
        let account = AccountRecordId(rawValue: -7)
        let reply = CarPlayConversationIdentifier(accountId: account, peerId: self.alice.id, sessionId: sessionId).stringValue
        let unrelated = CarPlayConversationIdentifier(accountId: account, peerId: self.alice.id, sessionId: UUID()).stringValue
        XCTAssertTrue(siriSendAllowed(conversationIdentifier: reply, isAppLocked: true, carPlayRootPath: directory.path))
        XCTAssertFalse(siriSendAllowed(conversationIdentifier: unrelated, isAppLocked: true, carPlayRootPath: directory.path))
        XCTAssertFalse(siriSendAllowed(conversationIdentifier: "tg\(self.alice.id.toInt64())", isAppLocked: true, carPlayRootPath: directory.path))

        session = nil
        XCTAssertFalse(siriSendAllowed(conversationIdentifier: reply, isAppLocked: true, carPlayRootPath: directory.path))
        XCTAssertFalse(siriSendAllowed(conversationIdentifier: reply, isAppLocked: false, carPlayRootPath: directory.path))
    }

    func testSharedReaderDoesNotAuthorizeStaleCarPlaySession() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // A process exit can leave a UUID on disk even after its lock is gone.
        let id = UUID()
        let file = directory.appendingPathComponent("carplay-reply-session")
        try Data(id.uuidString.utf8).write(to: file)
        let reader = open(file.path, O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(reader, 0)
        guard reader >= 0 else { return }
        defer { close(reader) }
        XCTAssertEqual(flock(reader, LOCK_SH | LOCK_NB), 0)
        XCTAssertFalse(CarPlayReplySession.isActive(id, rootPath: directory.path))
    }

}
