import Foundation
import PasscodeCore
import Intents
import TelegramCore
import Postbox
import SwiftSignalKit
import BuildConfig
import OpenSSLEncryptionProvider
import AppLockState
import UIKit
import GeneratedSources
import WidgetItems

/// The account the extension opened for an earlier request. The process outlives a single
/// request, and opening an account costs time Siri does not give us, so it is kept - but only
/// while it is still the account the app has current (see `usableAccountRecordId`). Read and
/// written on the main queue only.
private var accountCache: Account?
/// The open of the current record's account, shared by the handlers that ask for it while it
/// runs (`SharedOpening`). Main queue only.
private let accountOpening = SharedOpening<AccountRecordId, Account>()

/// The account record the extension may answer from: the app's current record, unless that
/// record has been logged out. Logging out marks the record before the app moves its
/// selection, so a request in that window, or a cached account opened for that record, must
/// not read or send with the revoked session; `currentAccount` yields nothing for such a
/// record, and the cache must agree.
func usableAccountRecordId(_ record: AccountRecord<TelegramAccountManagerTypes.Attribute>?) -> AccountRecordId? {
    guard let record else {
        return nil
    }
    for attribute in record.attributes {
        if case .loggedOut = attribute {
            return nil
        }
    }
    return record.id
}

/// The first value of `signal`, or nil if it completes without one. The account signal does
/// exactly that for a logged-out or upgrading record, and every handler waits for its first
/// value; without this that wait never ended and the intent's completion never ran.
func firstValueOrNil<T>(_ signal: Signal<T?, NoError>) -> Signal<T?, NoError> {
    return (signal |> take(1) |> map { Optional<T?>.some($0) })
    |> then(.single(nil))
    |> take(1)
    |> map { $0 ?? nil }
}

private var installedSharedLogger = false

private func setupSharedLogger(rootPath: String, path: String) {
    if !installedSharedLogger {
        installedSharedLogger = true
        Logger.setSharedLogger(Logger(rootPath: rootPath, basePath: path))
    }
}

private let accountAuxiliaryMethods = AccountAuxiliaryMethods(fetchResource: { account, resource, ranges, _ in
    return nil
}, fetchResourceMediaReferenceHash: { resource in
    return .single(nil)
}, prepareSecretThumbnailData: { _ in
    return nil
}, backgroundUpload: { _, _, _ in
    return .single(nil)
})

private struct ApplicationSettings {
    let logging: LoggingSettings
}

private func applicationSettings(accountManager: AccountManager<TelegramAccountManagerTypes>) -> Signal<ApplicationSettings, NoError> {
    return accountManager.transaction { transaction -> ApplicationSettings in
        let loggingSettings: LoggingSettings
        if let value = transaction.getSharedData(SharedDataKeys.loggingSettings)?.get(LoggingSettings.self) {
            loggingSettings = value
        } else {
            loggingSettings = LoggingSettings.defaultSettings
        }
        return ApplicationSettings(logging: loggingSettings)
    }
}

enum IntentHandlingError {
    case generic
}

/// Runs a signal that produces no values and reports `value` once it completes.
/// A `Signal<Never, _>` cannot be chained into a differently typed one: `then` needs a
/// matching value type, and `map`/`mapToSignal` bodies would be unreachable, which this
/// project builds as an error.
private func completing<T, E>(_ signal: Signal<Never, E>, with value: T) -> Signal<T, E> {
    return Signal { subscriber in
        return signal.start(error: { error in
            subscriber.putError(error)
        }, completed: {
            subscriber.putNext(value)
            subscriber.putCompletion()
        })
    }
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
@objc(IntentHandler)
class IntentHandler: INExtension {
    override public func handler(for intent: INIntent) -> Any {
        if #available(iOSApplicationExtension 12.0, iOS 12.0, *) {
            if intent is SelectAvatarFriendsIntent {
                return AvatarsIntentHandler()
            } else if intent is SelectFriendsIntent {
                return FriendsIntentHandler()
            } else {
                return DefaultIntentHandler()
            }
        } else {
            return DefaultIntentHandler()
        }
    }
}

class DefaultIntentHandler: INExtension, INSendMessageIntentHandling, INSearchForMessagesIntentHandling, INSetMessageAttributeIntentHandling, INStartCallIntentHandling {
    private let accountPromise = Promise<Account?>()
    private let allAccounts = Promise<[(AccountRecordId, PeerId, Bool)]>()
    
    private let resolvePersonsDisposable = MetaDisposable()
    private let resolveCallContactsDisposable = MetaDisposable()
    private let resolveHistorySendersDisposable = MetaDisposable()
    private let resolveHistoryGroupsDisposable = MetaDisposable()
    private let actionDisposable = MetaDisposable()
    private let searchDisposable = MetaDisposable()
    
    private var rootPath: String?
    private var accountManager: AccountManager<TelegramAccountManagerTypes>?
    private var encryptionParameters: ValueBoxEncryptionParameters?
    private var appGroupUrl: URL?
    
    override init() {
        super.init()
        
        guard let appBundleIdentifier = Bundle.main.bundleIdentifier, let lastDotRange = appBundleIdentifier.range(of: ".", options: [.backwards]) else {
            return
        }
        
        let baseAppBundleId = String(appBundleIdentifier[..<lastDotRange.lowerBound])
        let buildConfig = BuildConfig(baseAppBundleId: baseAppBundleId)
        
        let apiId: Int32 = buildConfig.apiId
        let apiHash: String = buildConfig.apiHash
        let languagesCategory = "ios"
        
        let appGroupName = "group.\(baseAppBundleId)"
        try! PasscodeEnvironment.shared.configure(PasscodeConfiguration(appGroupIdentifier: appGroupName, processRole: .appExtension))
        let maybeAppGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName)
        
        guard let appGroupUrl = maybeAppGroupUrl else {
            return
        }
        
        self.appGroupUrl = appGroupUrl
        
        let rootPath = rootPathForBasePath(appGroupUrl.path)
        performAppGroupUpgrades(appGroupPath: appGroupUrl.path, rootPath: rootPath)
        
        self.rootPath = rootPath
        
        TempBox.initializeShared(basePath: rootPath, processType: "siri", launchSpecificId: Int64.random(in: Int64.min ... Int64.max))
        
        let logsPath = rootPath + "/logs/siri-logs"
        let _ = try? FileManager.default.createDirectory(atPath: logsPath, withIntermediateDirectories: true, attributes: nil)
        
        setupSharedLogger(rootPath: logsPath, path: logsPath)
        
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
        
        initializeAccountManagement()
        let accountManager: AccountManager<TelegramAccountManagerTypes> = setupAccountManager(basePath: rootPath + "/accounts-metadata", isTemporary: true, isReadOnly: false, useCaches: false, removeDatabaseOnError: false)
        self.accountManager = accountManager
        
        let deviceSpecificEncryptionParameters = BuildConfig.deviceSpecificEncryptionParameters(rootPath, baseAppBundleId: baseAppBundleId)
        let encryptionParameters = ValueBoxEncryptionParameters(forceEncryptionIfNoSet: false, key: ValueBoxEncryptionParameters.Key(data: deviceSpecificEncryptionParameters.key)!, salt: ValueBoxEncryptionParameters.Salt(data: deviceSpecificEncryptionParameters.salt)!)
        self.encryptionParameters = encryptionParameters
        
        // One read of the account records serves both the account list and the choice of the
        // account to answer from.
        let accountRecords = accountManager.accountRecords()
        |> take(1)
        
        self.allAccounts.set(accountRecords
        |> map { view -> [(AccountRecordId, PeerId, Bool)] in
            var result: [(AccountRecordId, Int, PeerId, Bool)] = []
            for record in view.records {
                let isLoggedOut = record.attributes.contains(where: { attribute in
                    if case .loggedOut = attribute {
                        return true
                    } else {
                        return false
                    }
                })
                if isLoggedOut {
                    continue
                }
                var backupData: AccountBackupData?
                var sortIndex: Int32 = 0
                for attribute in record.attributes {
                    if case let .sortOrder(sortOrder) = attribute {
                        sortIndex = sortOrder.order
                    } else if case let .backupData(backupDataValue) = attribute {
                        backupData = backupDataValue.data
                    }
                }
                if let backupData = backupData {
                    result.append((record.id, Int(sortIndex), PeerId(backupData.peerId), view.currentRecord?.id == record.id))
                }
            }
            result.sort(by: { lhs, rhs in
                if lhs.1 != rhs.1 {
                    return lhs.1 < rhs.1
                } else {
                    return lhs.0 < rhs.0
                }
            })
            return result.map { record -> (AccountRecordId, PeerId, Bool) in
                return (record.0, record.2, record.3)
            }
        })
        
        let account: Signal<Account?, NoError> = accountRecords
        |> map { view in
            return usableAccountRecordId(view.currentRecord)
        }
        |> deliverOnMainQueue
        |> mapToSignal { currentRecordId -> Signal<Account?, NoError> in
            if let accountCache, accountCache.id == currentRecordId {
                return .single(accountCache)
            }
            if let previous = accountCache {
                // The app switched accounts (or logged this one out): the account opened for
                // the previous record must not stay connected from the extension while the
                // new one is opened beside it.
                previous.shouldBeServiceTaskMaster.set(.single(.never))
                accountCache = nil
                accountOpening.clear()
            }
            guard let currentRecordId else {
                return .single(nil)
            }
            return accountOpening.value(for: currentRecordId, open: { currentAccount(allocateIfNotExists: false, networkArguments: NetworkInitializationArguments(apiId: apiId, apiHash: apiHash, languagesCategory: languagesCategory, appVersion: appVersion, voipMaxLayer: 0, voipVersions: [], appData: .single(buildConfig.bundleData(withAppToken: nil, tokenType: nil, tokenEnvironment: nil, signatureDict: nil)), externalRequestVerificationStream: .never(), externalRecaptchaRequestVerification: { _, _ in return .never() }, autolockDeadine: .single(nil), encryptionProvider: OpenSSLEncryptionProvider(), deviceModelName: nil, useBetaFeatures: !buildConfig.isAppStoreBuild, isICloudEnabled: false), supplementary: true, manager: accountManager, rootPath: rootPath, auxiliaryMethods: accountAuxiliaryMethods, encryptionParameters: encryptionParameters)
            |> mapToSignal { account -> Signal<Account?, NoError> in
                if let account = account {
                    switch account {
                        case .upgrading:
                            return .single(nil)
                        case let .authorized(account):
                            return applicationSettings(accountManager: accountManager)
                            |> deliverOnMainQueue
                            |> map { settings -> Account in
                                accountCache = account
                                Logger.shared.logToFile = settings.logging.logToFile
                                Logger.shared.logToConsole = settings.logging.logToConsole
                                
                                Logger.shared.redactSensitiveData = settings.logging.redactSensitiveData
                                return account
                            }
                        case .unauthorized:
                            return .single(nil)
                    }
                } else {
                    return .single(nil)
                }
            }
            |> take(1) })
        }
        self.accountPromise.set(firstValueOrNil(account))
    }
    
    deinit {
        self.resolvePersonsDisposable.dispose()
        self.resolveCallContactsDisposable.dispose()
        self.resolveHistorySendersDisposable.dispose()
        self.resolveHistoryGroupsDisposable.dispose()
        self.actionDisposable.dispose()
        self.searchDisposable.dispose()
    }
    
    enum ResolveResult {
        case success(INPerson)
        case disambiguation([INPerson])
        case needsValue
        case noResult
        /// A peer that exists but may not be messaged (see `peerAcceptsSiriMessages`).
        case refused
        /// No account is logged in.
        case noAccount
        case skip
        
        @available(iOSApplicationExtension 11.0, iOS 11.0, *)
        var sendMessageRecipientResulutionResult: INSendMessageRecipientResolutionResult {
            switch self {
                case let .success(person):
                    return .success(with: person)
                case let .disambiguation(persons):
                    return .disambiguation(with: persons)
                case .needsValue:
                    return .needsValue()
                case .noResult:
                    return .unsupported()
                case .refused:
                    return .unsupported(forReason: .messagingServiceNotEnabledForRecipient)
                case .noAccount:
                    return .unsupported(forReason: .noAccount)
                case .skip:
                    return .notRequired()
            }
        }
        
        var personResolutionResult: INPersonResolutionResult {
            switch self {
            case let .success(person):
                return .success(with: person)
            case let .disambiguation(persons):
                return .disambiguation(with: persons)
            case .needsValue:
                return .needsValue()
            case .noResult, .refused, .noAccount:
                return .unsupported()
            case .skip:
                return .notRequired()
            }
        }
        
        var contactResolutionResult: INStartCallContactResolutionResult {
            switch self {
            case let .success(person):
                return .success(with: person)
            case let .disambiguation(persons):
                return .disambiguation(with: persons)
            case .needsValue:
                return .needsValue()
            case .noResult, .refused, .noAccount:
                return .unsupported()
            case .skip:
                return .notRequired()
            }
        }
    }
    
    private func resolve(persons: [INPerson]?, forCall: Bool = false, with completion: @escaping ([ResolveResult]) -> Void) {
        guard !self.isMessageSearchLocked else {
            completion([.skip])
            return
        }
        
        let account = self.accountPromise.get()
        guard let initialPersons = persons, !initialPersons.isEmpty else {
            completion([.needsValue])
            return
        }
        
        // A call or send targets one identity. App-specific IDs can resolve
        // without a device Contacts match.
        guard initialPersons.count == 1 else {
            completion([.noResult])
            return
        }
        let disposable = forCall ? self.resolveCallContactsDisposable : self.resolvePersonsDisposable
        disposable.set((account
        |> take(1)
        |> mapToSignal { account -> Signal<[SiriRecipientDecision]?, NoError> in
            guard let account else { return .single(nil) }
            if forCall {
                return matchingSiriCallPeople(postbox: account.postbox, accountPeerId: account.peerId, person: initialPersons[0])
                |> map { $0.map(SiriRecipientDecision.person) }
                |> map(Optional.some)
            }
            return siriRecipientDecisions(postbox: account.postbox, accountPeerId: account.peerId, person: initialPersons[0])
            |> map(Optional.some)
        }
        |> deliverOnMainQueue).start(next: { [weak self] decisions in
            guard self?.isMessageSearchLocked == false else { completion([.skip]); return }
            guard let decisions else { completion([.noAccount]); return }
            var people: [INPerson] = []
            var refused = false
            for decision in decisions {
                switch decision {
                case let .person(person): people.append(person)
                case .refused: refused = true
                case .unknown: break
                }
            }
            if people.count == 1 {
                completion([.success(people[0])])
            } else if !people.isEmpty {
                completion([.disambiguation(people)])
            } else {
                completion([refused ? .refused : .noResult])
            }
        }))
    }
    
    // MARK: - INSendMessageIntentHandling
    
    public func resolveRecipients(for intent: INSendMessageIntent, with completion: @escaping ([INPersonResolutionResult]) -> Void) {
        self.resolveSendRecipients(intent: intent) { results in
            completion(results.map { $0.personResolutionResult })
        }
    }

    @available(iOSApplicationExtension 11.0, iOS 11.0, *)
    public func resolveRecipients(for intent: INSendMessageIntent, with completion: @escaping ([INSendMessageRecipientResolutionResult]) -> Void) {
        self.resolveSendRecipients(intent: intent) { results in
            completion(results.map { $0.sendMessageRecipientResulutionResult })
        }
    }

    private func resolveSendRecipients(intent: INSendMessageIntent, completion: @escaping ([ResolveResult]) -> Void) {
        guard self.canResolveSend(intent) else {
            completion([.skip])
            return
        }
        guard let conversationIdentifier = intent.conversationIdentifier else {
            self.resolve(persons: intent.recipients, with: completion)
            return
        }
        self.resolvePersonsDisposable.set((self.accountPromise.get()
        |> take(1)
        |> mapToSignal { [weak self] account -> Signal<ResolveResult, NoError> in
            guard let account else { return .single(.noAccount) }
            guard self?.canUseSendAccount(for: intent, account: account) == true,
                  let peerId = siriSendMessageTarget(conversationIdentifier: conversationIdentifier, recipientCustomIdentifier: nil, accountId: account.id) else {
                return .single(.refused)
            }
            return account.postbox.transaction { transaction -> ResolveResult in
                switch siriRecipientDecision(transaction: transaction, accountPeerId: account.peerId, peerId: peerId) {
                case .unknown: return .noResult
                case .refused: return .refused
                case let .person(person): return .success(person)
                }
            }
        }
        |> deliverOnMainQueue).start(next: { [weak self] result in
            completion([self?.canResolveSend(intent) == true ? result : .skip])
        }))
    }

    public func resolveContent(for intent: INSendMessageIntent, with completion: @escaping (INStringResolutionResult) -> Void) {
        guard self.canResolveSend(intent) else {
            completion(.notRequired())
            return
        }
        if let text = intent.content, !text.isEmpty {
            completion(.success(with: text))
        } else {
            completion(.needsValue())
        }
    }

    private func sendMessageTarget(for intent: INSendMessageIntent, account: Account) -> PeerId? {
        guard intent.conversationIdentifier != nil || intent.recipients?.count == 1 else { return nil }
        return siriSendMessageTarget(conversationIdentifier: intent.conversationIdentifier, recipientCustomIdentifier: intent.recipients?.first?.customIdentifier, accountId: account.id)
    }

    private func canResolveSend(_ intent: INSendMessageIntent) -> Bool {
        return siriSendAllowed(conversationIdentifier: intent.conversationIdentifier, isAppLocked: self.isMessageSearchLocked, carPlayRootPath: self.rootPath)
    }

    private func sendFailureCode(for intent: INSendMessageIntent) -> INSendMessageIntentResponseCode {
        return intent.conversationIdentifier?.hasPrefix("carplay:") == true ? .failure : .failureRequiringAppLaunch
    }

    private func canUseSendAccount(for intent: INSendMessageIntent, account: Account) -> Bool {
        guard let identifier = intent.conversationIdentifier, let carPlay = CarPlayConversationIdentifier(identifier) else { return true }
        guard carPlay.accountId == account.id, let rootPath = self.rootPath else { return false }
        // The extension may outlive an account switch in the app. Read the
        // persisted primary account again before confirming or sending.
        let current = AccountManager<TelegramAccountManagerTypes>.persistedCurrentRecord(basePath: rootPath + "/accounts-metadata")
        return usableAccountRecordId(current) == carPlay.accountId
    }

    public func confirm(intent: INSendMessageIntent, completion: @escaping (INSendMessageIntentResponse) -> Void) {
        let userActivity = NSUserActivity(activityType: NSStringFromClass(INSendMessageIntent.self))
        let failureCode = self.sendFailureCode(for: intent)
        guard self.canResolveSend(intent) else {
            completion(INSendMessageIntentResponse(code: failureCode, userActivity: userActivity))
            return
        }
        self.actionDisposable.set((self.accountPromise.get()
        |> take(1)
        |> deliverOnMainQueue).start(next: { [weak self] account in
            guard let self, self.canResolveSend(intent), let account, self.sendMessageTarget(for: intent, account: account) != nil, self.canUseSendAccount(for: intent, account: account) else {
                completion(INSendMessageIntentResponse(code: failureCode, userActivity: userActivity))
                return
            }
            completion(INSendMessageIntentResponse(code: .ready, userActivity: userActivity))
        }))
    }

    public func handle(intent: INSendMessageIntent, completion: @escaping (INSendMessageIntentResponse) -> Void) {
        let failureCode = self.sendFailureCode(for: intent)
        guard self.canResolveSend(intent) else {
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSendMessageIntent.self))
            completion(INSendMessageIntentResponse(code: failureCode, userActivity: userActivity))
            return
        }

        self.actionDisposable.set((self.accountPromise.get()
        |> castError(IntentHandlingError.self)
        |> take(1)
        |> mapToSignal { [weak self] account -> Signal<Void, IntentHandlingError> in
            guard let self, let account, let peerId = self.sendMessageTarget(for: intent, account: account) else {
                return .fail(.generic)
            }

            account.shouldBeServiceTaskMaster.set(.single(.now))
            return account.postbox.transaction { transaction -> Bool in
                return siriRecipientAccepted(transaction: transaction, accountPeerId: account.peerId, peerId: peerId)
            }
            |> castError(IntentHandlingError.self)
            |> mapToSignal { [weak self] accepted -> Signal<Void, IntentHandlingError> in
                guard let self, accepted, self.canResolveSend(intent), self.canUseSendAccount(for: intent, account: account) else {
                    return .fail(.generic)
                }
                // A refused send fails here (StandaloneSendMessage no longer swallows the
                // server's answer), and Siri reports the failure instead of "sent".
                return standaloneSendMessage(account: account, peerId: peerId, text: intent.content ?? "", attributes: [], media: nil, replyToMessageId: nil)
                |> mapError { _ -> IntentHandlingError in
                    return .generic
                }
                |> mapToSignal { _ -> Signal<Void, IntentHandlingError> in
                    return .complete()
                }
            }
            |> afterDisposed {
                account.shouldBeServiceTaskMaster.set(.single(.never))
            }
        }
        |> deliverOnMainQueue).start(error: { _ in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSendMessageIntent.self))
            let response = INSendMessageIntentResponse(code: failureCode, userActivity: userActivity)
            completion(response)
        }, completed: {
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSendMessageIntent.self))
            let response = INSendMessageIntentResponse(code: .success, userActivity: userActivity)
            completion(response)
        }))
    }
    
    // MARK: - INSearchForMessagesIntentHandling

    private var isMessageSearchLocked: Bool {
        guard let appGroupUrl = self.appGroupUrl else { return true }
        let path = appLockStatePath(rootPath: rootPathForBasePath(appGroupUrl.path))
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let state = try? JSONDecoder().decode(LockState.self, from: data) else { return false }
        return isAppLocked(state: state)
    }
    
    public func resolveAttributes(for intent: INSearchForMessagesIntent, with completion: @escaping (INMessageAttributeOptionsResolutionResult) -> Void) {
        let supported: INMessageAttributeOptions = [.read, .unread]
        guard intent.attributes.subtracting(supported).isEmpty else {
            completion(.unsupported())
            return
        }
        // Do not rewrite an explicit read/recent request into an unread search.
        completion(intent.attributes.isEmpty ? .notRequired() : .success(with: intent.attributes))
    }

    private func resolveHistoryPeople(_ people: [INPerson], disposable: MetaDisposable, completion: @escaping ([[INPerson]]?) -> Void) {
        guard !self.isMessageSearchLocked else {
            completion(nil)
            return
        }
        disposable.set((self.accountPromise.get()
        |> take(1)
        |> mapToSignal { account -> Signal<[[INPerson]], NoError> in
            guard let account else { return .single(people.map { _ in [] }) }
            return combineLatest(people.map { matchingSiriHistoryPeople(postbox: account.postbox, person: $0) })
        }
        |> deliverOnMainQueue).start(next: { [weak self] matches in
            completion(self?.isMessageSearchLocked == false ? matches : nil)
        }))
    }

    public func resolveSenders(for intent: INSearchForMessagesIntent, with completion: @escaping ([INPersonResolutionResult]) -> Void) {
        guard let senders = intent.senders, !senders.isEmpty else {
            completion([.notRequired()])
            return
        }
        self.resolveHistoryPeople(senders, disposable: self.resolveHistorySendersDisposable, completion: { matches in
            guard let matches else { completion([.notRequired()]); return }
            completion(matches.map { people in
                if people.count == 1 { return .success(with: people[0]) }
                if people.isEmpty { return .unsupported() }
                return .disambiguation(with: people)
            })
        })
    }

    public func resolveSpeakableGroupNames(for intent: INSearchForMessagesIntent, with completion: @escaping ([INSpeakableStringResolutionResult]) -> Void) {
        guard let names = intent.speakableGroupNames, !names.isEmpty else {
            completion([.notRequired()])
            return
        }
        let people = names.map { INPerson(personHandle: INPersonHandle(value: $0.spokenPhrase, type: .unknown), nameComponents: nil, displayName: $0.spokenPhrase, image: nil, contactIdentifier: nil, customIdentifier: $0.vocabularyIdentifier) }
        self.resolveHistoryPeople(people, disposable: self.resolveHistoryGroupsDisposable, completion: { matches in
            guard let matches else { completion([.notRequired()]); return }
            completion(matches.map { people in
                let groups = people.compactMap { person -> INSpeakableString? in
                    guard let identifier = person.customIdentifier, let id = MessageHistoryQuery.peerId(identifier), id.namespace != Namespaces.Peer.CloudUser else { return nil }
                    return INSpeakableString(vocabularyIdentifier: identifier, spokenPhrase: person.displayName, pronunciationHint: nil)
                }
                if groups.count == 1 { return .success(with: groups[0]) }
                if groups.isEmpty { return .unsupported() }
                return .disambiguation(with: groups)
            })
        })
    }
    
    public func handle(intent: INSearchForMessagesIntent, completion: @escaping (INSearchForMessagesIntentResponse) -> Void) {
        if self.isMessageSearchLocked {
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSearchForMessagesIntent.self))
            completion(INSearchForMessagesIntentResponse(code: .failureRequiringAppLaunch, userActivity: userActivity))
            return
        }
        
        self.actionDisposable.set((self.accountPromise.get()
        |> take(1)
        |> castError(IntentHandlingError.self)
        |> mapToSignal { account -> Signal<[INMessage], IntentHandlingError> in
            guard let account = account else {
                return .fail(.generic)
            }
            
            account.shouldBeServiceTaskMaster.set(.single(.now))

            // The notification extension's poll, not the app's sync: it never resets the account
            // (`pollUntilDone`).
            let completion: Signal<Void, NoError> = pollUntilDone({
                return account.stateManager.standalonePollDifference()
            })
            
            return (completion |> timeout(4.0, queue: Queue.mainQueue(), alternate: .single(Void())))
            |> castError(IntentHandlingError.self)
            |> take(1)
            |> mapToSignal { _ -> Signal<[INMessage], IntentHandlingError> in
                let scope = messageSearchScope(for: intent, accountId: account.id)
                let query = MessageHistoryQuery(intent: intent, accountPeerId: account.peerId)
                Logger.shared.log("SiriIntents", "INSearchForMessagesIntent notificationIdentifiers: \(intent.notificationIdentifiers ?? []), operator: \(intent.notificationIdentifiersOperator.rawValue), identifiers: \(intent.identifiers ?? []), scope: \(scope)")

                let messages: Signal<[INMessage], NoError>
                switch scope {
                case let .notifications(requestIdentifiers):
                    let conversationPeerIds = messageSearchConversationPeerIds(intent.conversationIdentifiers, op: intent.conversationIdentifiersOperator, accountId: account.id)
                    // An announce: only what these notifications stand for. A notification
                    // this build never recorded yields nothing rather than the unread backlog.
                    // The link is looked up in the current account only, which is also the
                    // account a Siri reply would be sent from; a notification of another
                    // logged-in account therefore resolves to nothing here.
                    messages = account.postbox.transaction { transaction -> [MessageId] in
                        return requestIdentifiers.compactMap { requestIdentifier in
                            return _internal_getNotificationRequestMessageId(transaction: transaction, requestIdentifier: requestIdentifier)
                        }
                    }
                    |> mapToSignal { ids -> Signal<[INMessage], NoError> in
                        Logger.shared.log("SiriIntents", "INSearchForMessagesIntent resolved \(ids.count) of \(requestIdentifiers.count) notification identifiers: \(ids)")
                        return getMessages(account: account, ids: ids.filter { conversationPeerIds?.contains($0.peerId) ?? true })
                    }
                case let .messages(ids):
                    messages = getMessages(account: account, ids: ids)
                case let .conversations(peerIds):
                    guard let query else {
                        messages = .single([])
                        break
                    }
                    if query.readFilter == .unread && !query.hasContentFilters {
                        messages = unreadMessagesInConversations(postbox: account.postbox, peerIds: peerIds, history: { peerId, readState in
                            return firstSettledValue(account.viewTracker.aroundMessageHistoryViewForLocation(.peer(peerId: peerId, threadId: nil), index: .upperBound, anchorIndex: .upperBound, count: 20, fixedCombinedReadStates: readState, orderStatistics: .combinedLocation) |> map { $0.0 }, isSettled: { !$0.isLoading }, timeout: unreadMessagesSettleTimeout)
                        })
                    } else {
                        messages = messageHistory(account: account, peerIds: peerIds, query: query)
                    }
                case .unread:
                    guard let query else {
                        messages = .single([])
                        break
                    }
                    if query.readFilter == .unread && !query.hasContentFilters {
                        messages = unreadMessages(account: account)
                    } else {
                        messages = messageHistory(account: account, peerIds: nil, query: query)
                    }
                }
                let filteredMessages: Signal<[INMessage], NoError>
                if intent.notificationIdentifiersOperator == .none, let excludedNotifications = intent.notificationIdentifiers, !excludedNotifications.isEmpty {
                    filteredMessages = account.postbox.transaction { transaction -> Set<String> in
                        return Set(excludedNotifications.compactMap { requestIdentifier in
                            return _internal_getNotificationRequestMessageId(transaction: transaction, requestIdentifier: requestIdentifier)
                        }.map(intentMessageIdentifier))
                    }
                    |> mapToSignal { excludedIdentifiers in
                        return messages |> map { $0.filter { !excludedIdentifiers.contains($0.identifier) } }
                    }
                } else {
                    filteredMessages = messages
                }
                return filteredMessages
                |> castError(IntentHandlingError.self)
                |> afterDisposed {
                    account.shouldBeServiceTaskMaster.set(.single(.never))
                }
            }
        }
        |> deliverOnMainQueue).start(next: { [weak self] messages in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSearchForMessagesIntent.self))
            guard self?.isMessageSearchLocked == false else {
                completion(INSearchForMessagesIntentResponse(code: .failureRequiringAppLaunch, userActivity: userActivity))
                return
            }
            let response = INSearchForMessagesIntentResponse(code: .success, userActivity: userActivity)
            response.messages = messages
            completion(response)
        }, error: { _ in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSearchForMessagesIntent.self))
            let response = INSearchForMessagesIntentResponse(code: .failureRequiringAppLaunch, userActivity: userActivity)
            completion(response)
        }))
    }
    
    // MARK: - INSetMessageAttributeIntentHandling
    
    public func resolveAttribute(for intent: INSetMessageAttributeIntent, with completion: @escaping (INMessageAttributeResolutionResult) -> Void) {
        let supportedAttributes: [INMessageAttribute] = [.read, .unread]
        var attribute = intent.attribute
        if attribute == .flagged {
            attribute = .unread
        }
        if supportedAttributes.contains(attribute) {
            completion(.success(with: attribute))
        } else {
            completion(.confirmationRequired(with: intent.attribute))
        }
    }
    
    public func handle(intent: INSetMessageAttributeIntent, completion: @escaping (INSetMessageAttributeIntentResponse) -> Void) {
        if let appGroupUrl = self.appGroupUrl {
            let rootPath = rootPathForBasePath(appGroupUrl.path)
            if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: rootPath))), let state = try? JSONDecoder().decode(LockState.self, from: data), isAppLocked(state: state) {
                let userActivity = NSUserActivity(activityType: NSStringFromClass(INSetMessageAttributeIntent.self))
                let response = INSetMessageAttributeIntentResponse(code: .failure, userActivity: userActivity)
                completion(response)
                return
            }
        }
        
        self.actionDisposable.set((self.accountPromise.get()
        |> castError(IntentHandlingError.self)
        |> take(1)
        |> mapToSignal { account -> Signal<INSetMessageAttributeIntentResponseCode, IntentHandlingError> in
            guard let account = account else {
                return .fail(.generic)
            }
            
            // Message identifiers are "<peerId>_<namespace>_<id>" (IntentMessages.swift).
            // Anything else - an identifier donated by an older build, a truncated payload -
            // has to be skipped rather than indexed into.
            var maxMessageIdsToApply: [PeerId: MessageId] = [:]
            for identifier in intent.identifiers ?? [] {
                let components = identifier.components(separatedBy: "_")
                guard components.count == 3, let peerIdValue = Int64(components[0]), let namespace = Int32(components[1]), let id = Int32(components[2]) else {
                    continue
                }
                let peerId = PeerId(peerIdValue)
                let messageId = MessageId(peerId: peerId, namespace: namespace, id: id)
                if let currentMessageId = maxMessageIdsToApply[peerId], messageId < currentMessageId {
                    continue
                }
                maxMessageIdsToApply[peerId] = messageId
            }
            
            if maxMessageIdsToApply.isEmpty {
                return .single(.failureMessageNotFound)
            }
            
            // resolveAttribute accepts .read and .unread and folds .flagged into .unread;
            // acting on the attribute is what tells "mark as read" from "mark as unread".
            var attribute = intent.attribute
            if attribute == .flagged {
                attribute = .unread
            }
            
            let engine = TelegramEngine(account: account)
            let applied: Signal<Bool, NoError>
            switch attribute {
            case .read:
                applied = combineLatest(maxMessageIdsToApply.values.map { messageId in
                    return engine.messages.applyMaxReadMessageIdInteractively(messageId: messageId)
                })
                |> map { results -> Bool in
                    return results.contains(true)
                }
            case .unread:
                // Marking unread is idempotent and never refused, so it always applies.
                applied = completing(engine.messages.togglePeersUnreadMarkInteractively(peerIds: Array(maxMessageIdsToApply.keys), setToValue: true), with: true)
            default:
                return .single(.failureMessageAttributeNotSet)
            }
            
            account.shouldBeServiceTaskMaster.set(.single(.now))
            return applied
            |> castError(IntentHandlingError.self)
            |> map { applied -> INSetMessageAttributeIntentResponseCode in
                // Nothing was applied - every peer refused, which is what a secret chat does
                // for a read. Saying "success" would tell the user it was marked when it was not.
                return applied ? .success : .failureMessageAttributeNotSet
            }
            |> afterDisposed {
                account.shouldBeServiceTaskMaster.set(.single(.never))
            }
        }
        |> deliverOnMainQueue).start(next: { code in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSetMessageAttributeIntent.self))
            let response = INSetMessageAttributeIntentResponse(code: code, userActivity: userActivity)
            completion(response)
        }, error: { _ in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSetMessageAttributeIntent.self))
            let response = INSetMessageAttributeIntentResponse(code: .failure, userActivity: userActivity)
            completion(response)
        }))
    }
    
    // MARK: - INStartAudioCallIntentHandling
    public func resolveContacts(for intent: INStartCallIntent, with completion: @escaping ([INStartCallContactResolutionResult]) -> Void) {
        if let appGroupUrl = self.appGroupUrl {
            let rootPath = rootPathForBasePath(appGroupUrl.path)
            if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: rootPath))), let state = try? JSONDecoder().decode(LockState.self, from: data), isAppLocked(state: state) {
                completion([INStartCallContactResolutionResult.notRequired()])
                return
            }
        }
        
        self.resolve(persons: intent.contacts, forCall: true, with: { result in
            completion(result.map { $0.contactResolutionResult })
        })
    }
    
    public func resolveDestinationType(for intent: INStartCallIntent, with completion: @escaping (INCallDestinationTypeResolutionResult) -> Void) {
        completion(.success(with: .normal))
    }
    
    public func handle(intent: INStartCallIntent, completion: @escaping (INStartCallIntentResponse) -> Void) {
        if let appGroupUrl = self.appGroupUrl {
            let rootPath = rootPathForBasePath(appGroupUrl.path)
            if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: rootPath))), let state = try? JSONDecoder().decode(LockState.self, from: data), isAppLocked(state: state) {
                let userActivity = NSUserActivity(activityType: NSStringFromClass(INStartCallIntent.self))
                let response = INStartCallIntentResponse(code: .failureRequiringAppLaunch, userActivity: userActivity)
                completion(response)
                return
            }
        }
        
        self.actionDisposable.set((self.accountPromise.get()
        |> castError(IntentHandlingError.self)
        |> take(1)
        |> mapToSignal { account -> Signal<PeerId, IntentHandlingError> in
            guard let account, let contacts = intent.contacts, contacts.count == 1, let contact = contacts.first else {
                return .fail(.generic)
            }

            return account.postbox.transaction { transaction in
                return siriCallPeerId(transaction: transaction, accountPeerId: account.peerId, person: contact)
            }
            |> castError(IntentHandlingError.self)
            |> mapToSignal { peerId -> Signal<PeerId, IntentHandlingError> in
                guard let peerId else { return .fail(.generic) }
                return .single(peerId)
            }
        }
        |> deliverOnMainQueue).start(next: { peerId in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INStartCallIntent.self))
            userActivity.userInfo = ["handle": "TGCA\(peerId.toInt64())"]
            let response = INStartCallIntentResponse(code: .continueInApp, userActivity: userActivity)
            completion(response)
        }, error: { _ in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INStartCallIntent.self))
            let response = INStartCallIntentResponse(code: .failureRequiringAppLaunch, userActivity: userActivity)
            completion(response)
        }))
    }

    @available(iOSApplicationExtension 14.0, iOS 14.0, *)
    func provideFriendsOptionsCollection(for intent: SelectFriendsIntent, searchTerm: String?, with completion: @escaping (INObjectCollection<Friend>?, Error?) -> Void) {
        guard let rootPath = self.rootPath, let _ = self.accountManager, let encryptionParameters = self.encryptionParameters else {
            completion(nil, nil)
            return
        }
        
        if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: rootPath))), let state = try? JSONDecoder().decode(LockState.self, from: data), isAppLocked(state: state) {
            let presentationData = WidgetPresentationData.getForExtension()
            
            let error = NSError(domain: presentationData.generalLockedTitle, code: 1, userInfo: [
                NSLocalizedDescriptionKey: presentationData.generalLockedText
            ])
            
            completion(nil, error)
            return
        }
        
        self.searchDisposable.set((self.allAccounts.get()
        |> castError(Error.self)
        |> take(1)
        |> mapToSignal { accounts -> Signal<INObjectCollection<Friend>, Error> in
            var accountResults: [Signal<INObjectSection<Friend>, Error>] = []
            
            for (accountId, accountPeerId, _) in accounts {
                accountResults.append(accountTransaction(rootPath: rootPath, id: accountId, encryptionParameters: encryptionParameters, isReadOnly: true, useCopy: false, transaction: { postbox, transaction -> INObjectSection<Friend> in
                    var accountTitle: String = ""
                    if let peer = transaction.getPeer(accountPeerId) as? TelegramUser {
                        if let username = peer.addressName, !username.isEmpty {
                            accountTitle = "@\(username)"
                        } else {
                            accountTitle = peer.debugDisplayTitle
                        }
                    }
                    
                    var peers: [Peer] = []
                    
                    if let searchTerm = searchTerm {
                        if !searchTerm.isEmpty {
                            for renderedPeer in transaction.searchPeers(query: searchTerm, predicate: nil) {
                                if let peer = renderedPeer.peer, !(peer is TelegramSecretChat), !peer.isDeleted {
                                    peers.append(peer)
                                }
                            }
                            
                            if peers.count > 30 {
                                peers = Array(peers.dropLast(peers.count - 30))
                            }
                        }
                    } else {
                        for renderedPeer in transaction.getTopChatListEntries(groupId: .root, count: 50) {
                            if let peer = renderedPeer.peer, !(peer is TelegramSecretChat), !peer.isDeleted {
                                peers.append(peer)
                            }
                        }
                    }
                    
                    let items = mapPeersToFriends(accountId: accountId, accountPeerId: accountPeerId, mediaBox: postbox.mediaBox, peers: peers)
                    
                    return INObjectSection<Friend>(title: accountTitle, items: items)
                })
                |> `catch` { _ -> Signal<INObjectSection<Friend>, NoError> in
                    return .single(INObjectSection<Friend>(title: nil, items: []))
                }
                |> castError(Error.self))
            }
            
            return combineLatest(accountResults)
            |> map { accountResults -> INObjectCollection<Friend> in
                let filteredSections = accountResults.filter { section in
                    return !section.items.isEmpty
                }
                if filteredSections.count == 1 {
                    return INObjectCollection<Friend>(items: filteredSections[0].items)
                } else {
                    return INObjectCollection<Friend>(sections: filteredSections)
                }
            }
        }).start(next: { result in
            completion(result, nil)
        }, error: { error in
            completion(nil, error)
        }))
    }
}

private final class WidgetIntentHandler {
    private let allAccounts = Promise<[(AccountRecordId, PeerId, Bool)]>()
    
    private let searchDisposable = MetaDisposable()
    
    private var rootPath: String?
    private var encryptionParameters: ValueBoxEncryptionParameters?
    private var appGroupUrl: URL?
    
    init() {
        guard let appBundleIdentifier = Bundle.main.bundleIdentifier, let lastDotRange = appBundleIdentifier.range(of: ".", options: [.backwards]) else {
            return
        }
        
        let baseAppBundleId = String(appBundleIdentifier[..<lastDotRange.lowerBound])
        
        let appGroupName = "group.\(baseAppBundleId)"
        let maybeAppGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName)
        
        guard let appGroupUrl = maybeAppGroupUrl else {
            return
        }
        
        self.appGroupUrl = appGroupUrl
        
        let rootPath = rootPathForBasePath(appGroupUrl.path)
        performAppGroupUpgrades(appGroupPath: appGroupUrl.path, rootPath: rootPath)
        
        self.rootPath = rootPath
        
        TempBox.initializeShared(basePath: rootPath, processType: "siri", launchSpecificId: Int64.random(in: Int64.min ... Int64.max))
        
        let logsPath = rootPath + "/logs/siri-logs"
        let _ = try? FileManager.default.createDirectory(atPath: logsPath, withIntermediateDirectories: true, attributes: nil)
        
        setupSharedLogger(rootPath: rootPath, path: logsPath)
        
        initializeAccountManagement()
        
        let deviceSpecificEncryptionParameters = BuildConfig.deviceSpecificEncryptionParameters(rootPath, baseAppBundleId: baseAppBundleId)
        let encryptionParameters = ValueBoxEncryptionParameters(forceEncryptionIfNoSet: false, key: ValueBoxEncryptionParameters.Key(data: deviceSpecificEncryptionParameters.key)!, salt: ValueBoxEncryptionParameters.Salt(data: deviceSpecificEncryptionParameters.salt)!)
        self.encryptionParameters = encryptionParameters
        
        let view = AccountManager<TelegramAccountManagerTypes>.getCurrentRecords(basePath: rootPath + "/accounts-metadata")
        
        var result: [(AccountRecordId, Int, PeerId, Bool)] = []
        for record in view.records {
            let isLoggedOut = record.attributes.contains(where: { attribute in
                if case .loggedOut = attribute {
                    return true
                } else {
                    return false
                }
            })
            if isLoggedOut {
                continue
            }
            var backupData: AccountBackupData?
            var sortIndex: Int32 = 0
            for attribute in record.attributes {
                if case let .sortOrder(sortOrder) = attribute {
                    sortIndex = sortOrder.order
                } else if case let .backupData(backupDataValue) = attribute {
                    backupData = backupDataValue.data
                }
            }
            if let backupData = backupData {
                result.append((record.id, Int(sortIndex), PeerId(backupData.peerId), view.currentId == record.id))
            }
        }
        result.sort(by: { lhs, rhs in
            if lhs.1 != rhs.1 {
                return lhs.1 < rhs.1
            } else {
                return lhs.0 < rhs.0
            }
        })
        self.allAccounts.set(.single(result.map { record -> (AccountRecordId, PeerId, Bool) in
            return (record.0, record.2, record.3)
        }))
    }
    
    deinit {
        self.searchDisposable.dispose()
    }
    
    @available(iOSApplicationExtension 14.0, iOS 14.0, *)
    func provideFriendsOptionsCollection(searchTerm: String?, with completion: @escaping (INObjectCollection<Friend>?, Error?) -> Void) {
        guard let rootPath = self.rootPath, let encryptionParameters = self.encryptionParameters else {
            completion(nil, nil)
            return
        }
        
        if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: rootPath))), let state = try? JSONDecoder().decode(LockState.self, from: data), isAppLocked(state: state) {
            
            //let presentationData = WidgetPresentationData.getForExtension()
            
            let error = NSError(domain: "Locked", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Open Fastgram and enter your passcode to edit the widget."
            ])
            
            completion(nil, error)
            return
        }
        
        self.searchDisposable.set((self.allAccounts.get()
        |> castError(Error.self)
        |> take(1)
        |> mapToSignal { accounts -> Signal<INObjectCollection<Friend>, Error> in
            var accountResults: [Signal<INObjectSection<Friend>, Error>] = []
            
            for (accountId, accountPeerId, _) in accounts {
                accountResults.append(accountTransaction(rootPath: rootPath, id: accountId, encryptionParameters: encryptionParameters, isReadOnly: true, useCopy: false, transaction: { postbox, transaction -> INObjectSection<Friend> in
                    var accountTitle: String = ""
                    if let peer = transaction.getPeer(accountPeerId) as? TelegramUser {
                        if let username = peer.addressName, !username.isEmpty {
                            accountTitle = "@\(username)"
                        } else {
                            accountTitle = peer.debugDisplayTitle
                        }
                    }
                    
                    var peers: [Peer] = []
                    
                    if let searchTerm = searchTerm {
                        if !searchTerm.isEmpty {
                            for renderedPeer in transaction.searchPeers(query: searchTerm, predicate: nil) {
                                if let peer = renderedPeer.peer, !(peer is TelegramSecretChat), !peer.isDeleted {
                                    peers.append(peer)
                                }
                            }
                            
                            if peers.count > 30 {
                                peers = Array(peers.dropLast(peers.count - 30))
                            }
                        }
                    } else {
                        for renderedPeer in transaction.getTopChatListEntries(groupId: .root, count: 50) {
                            if let peer = renderedPeer.peer, !(peer is TelegramSecretChat), !peer.isDeleted {
                                peers.append(peer)
                            }
                        }
                    }
                    
                    let items = mapPeersToFriends(accountId: accountId, accountPeerId: accountPeerId, mediaBox: postbox.mediaBox, peers: peers)
                    
                    return INObjectSection<Friend>(title: accountTitle, items: items)
                })
                |> `catch` { _ -> Signal<INObjectSection<Friend>, NoError> in
                    return .single(INObjectSection<Friend>(title: nil, items: []))
                }
                |> castError(Error.self))
            }
            
            return combineLatest(accountResults)
            |> map { accountResults -> INObjectCollection<Friend> in
                let filteredSections = accountResults.filter { section in
                    return !section.items.isEmpty
                }
                if filteredSections.count == 1 {
                    return INObjectCollection<Friend>(items: filteredSections[0].items)
                } else {
                    return INObjectCollection<Friend>(sections: filteredSections)
                }
            }
        }).start(next: { result in
            completion(result, nil)
        }, error: { error in
            completion(nil, error)
        }))
    }
    
    @available(iOSApplicationExtension 14.0, iOS 14.0, *)
    func defaultFriends() -> [Friend]? {
        guard let rootPath = self.rootPath, let encryptionParameters = self.encryptionParameters else {
            return []
        }
        
        if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: rootPath))), let state = try? JSONDecoder().decode(LockState.self, from: data), isAppLocked(state: state) {
            return []
        }
        
        var resultItems: [Friend] = []
        
        let semaphore: DispatchSemaphore = DispatchSemaphore(value: 0)
        let _ = ((self.allAccounts.get()
        |> castError(Error.self)
        |> take(1)
        |> mapToSignal { accounts -> Signal<[Friend], Error> in
            var accountResults: [Signal<[Friend], Error>] = []
            
            for (accountId, accountPeerId, isActive) in accounts {
                if !isActive {
                    continue
                }
                accountResults.append(accountTransaction(rootPath: rootPath, id: accountId, encryptionParameters: encryptionParameters, isReadOnly: true, useCopy: false, transaction: { postbox, transaction -> [Friend] in
                    var peers: [Peer] = []
                    
                    for id in _internal_getRecentPeers(transaction: transaction) {
                        if let peer = transaction.getPeer(id), !(peer is TelegramSecretChat), !peer.isDeleted {
                            peers.append(peer)
                        }
                        if peers.count >= 8 {
                            break
                        }
                    }
                    
                    let items = mapPeersToFriends(accountId: accountId, accountPeerId: accountPeerId, mediaBox: postbox.mediaBox, peers: peers)
                    
                    return items
                })
                |> `catch` { _ -> Signal<[Friend], NoError> in
                    return .single([])
                }
                |> castError(Error.self))
            }
            
            return combineLatest(accountResults)
            |> map { accountResults -> [Friend] in
                var combinedResult: [Friend] = []
                for result in accountResults {
                    combinedResult.append(contentsOf: result)
                }
                return combinedResult
            }
        }).start(next: { result in
            resultItems = result
            semaphore.signal()
        }, error: { error in
            semaphore.signal()
        }))
        
        semaphore.wait()
        
        if resultItems.count > 8 {
            resultItems = Array(resultItems.dropLast(resultItems.count - 8))
        }
        
        return resultItems
    }
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
@objc(FriendsIntentHandler)
class FriendsIntentHandler: NSObject, SelectFriendsIntentHandling {
    private let handler: WidgetIntentHandler
    
    override init() {
        self.handler = WidgetIntentHandler()
        
        super.init()
    }
    
    @available(iOSApplicationExtension 14.0, iOS 14.0, *)
    func provideFriendsOptionsCollection(for intent: SelectFriendsIntent, searchTerm: String?, with completion: @escaping (INObjectCollection<Friend>?, Error?) -> Void) {
        self.handler.provideFriendsOptionsCollection(searchTerm: searchTerm, with: completion)
    }
}

@available(iOSApplicationExtension 10.0, iOS 10.0, *)
@objc(AvatarsIntentHandler)
class AvatarsIntentHandler: NSObject, SelectAvatarFriendsIntentHandling {
    private let handler: WidgetIntentHandler
    
    override init() {
        self.handler = WidgetIntentHandler()
        
        super.init()
    }
    
    @available(iOSApplicationExtension 14.0, iOS 14.0, *)
    func provideFriendsOptionsCollection(for intent: SelectAvatarFriendsIntent, searchTerm: String?, with completion: @escaping (INObjectCollection<Friend>?, Error?) -> Void) {
        self.handler.provideFriendsOptionsCollection(searchTerm: searchTerm, with: completion)
    }
    
    @available(iOSApplicationExtension 14.0, iOS 14.0, *)
    func defaultFriends(for intent: SelectAvatarFriendsIntent) -> [Friend]? {
        return self.handler.defaultFriends()
    }
}

enum AvatarClipStyle {
    case round
    case roundedRect
}
private func avatarRoundImage(size: CGSize, source: UIImage, style: AvatarClipStyle) -> UIImage? {
    UIGraphicsBeginImageContextWithOptions(size, false, 0.0)
    let context = UIGraphicsGetCurrentContext()
    
    context?.beginPath()
    switch style {
    case .round:
        context?.addEllipse(in: CGRect(origin: .zero, size: size))
    case .roundedRect:
        context?.addPath(UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.width * 0.25).cgPath)
    }
    context?.clip()
    
    source.draw(in: CGRect(origin: CGPoint(), size: size))
    
    let image = UIGraphicsGetImageFromCurrentImageContext()
    UIGraphicsEndImageContext()
    return image
}

private let deviceColorSpace: CGColorSpace = {
    if #available(iOSApplicationExtension 9.3, iOS 9.3, *) {
        if let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) {
            return colorSpace
        } else {
            return CGColorSpaceCreateDeviceRGB()
        }
    } else {
        return CGColorSpaceCreateDeviceRGB()
    }
}()

private extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xff) / 255.0, green: CGFloat((rgb >> 8) & 0xff) / 255.0, blue: CGFloat(rgb & 0xff) / 255.0, alpha: 1.0)
    }
}

private let gradientColors: [NSArray] = [
    [UIColor(rgb: 0xff516a).cgColor, UIColor(rgb: 0xff885e).cgColor],
    [UIColor(rgb: 0xffa85c).cgColor, UIColor(rgb: 0xffcd6a).cgColor],
    [UIColor(rgb: 0x665fff).cgColor, UIColor(rgb: 0x82b1ff).cgColor],
    [UIColor(rgb: 0x54cb68).cgColor, UIColor(rgb: 0xa0de7e).cgColor],
    [UIColor(rgb: 0x4acccd).cgColor, UIColor(rgb: 0x00fcfd).cgColor],
    [UIColor(rgb: 0x2a9ef1).cgColor, UIColor(rgb: 0x72d5fd).cgColor],
    [UIColor(rgb: 0xd669ed).cgColor, UIColor(rgb: 0xe0a2f3).cgColor],
]

private func avatarViewLettersImage(size: CGSize, peerId: Int64, accountPeerId: Int64, letters: [String]) -> UIImage? {
    UIGraphicsBeginImageContextWithOptions(size, false, 2.0)
    let context = UIGraphicsGetCurrentContext()
    
    context?.beginPath()
    context?.addEllipse(in: CGRect(x: 0.0, y: 0.0, width: size.width, height: size.height))
    context?.clip()
    
    let colorIndex = abs(Int(accountPeerId + peerId))
    
    let colorsArray = gradientColors[colorIndex % gradientColors.count]
    var locations: [CGFloat] = [1.0, 0.0]
    let gradient = CGGradient(colorsSpace: deviceColorSpace, colors: colorsArray, locations: &locations)!
    
    context?.drawLinearGradient(gradient, start: CGPoint(), end: CGPoint(x: 0.0, y: size.height), options: CGGradientDrawingOptions())
    
    context?.setBlendMode(.normal)
    
    let string = letters.count == 0 ? "" : (letters[0] + (letters.count == 1 ? "" : letters[1]))
    let attributedString = NSAttributedString(string: string, attributes: [NSAttributedString.Key.font: UIFont.systemFont(ofSize: 20.0), NSAttributedString.Key.foregroundColor: UIColor.white])
    
    let line = CTLineCreateWithAttributedString(attributedString)
    let lineBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    
    let lineOffset = CGPoint(x: string == "B" ? 1.0 : 0.0, y: 0.0)
    let lineOrigin = CGPoint(x: floor(-lineBounds.origin.x + (size.width - lineBounds.size.width) / 2.0) + lineOffset.x, y: floor(-lineBounds.origin.y + (size.height - lineBounds.size.height) / 2.0))
    
    context?.translateBy(x: size.width / 2.0, y: size.height / 2.0)
    context?.scaleBy(x: 1.0, y: -1.0)
    context?.translateBy(x: -size.width / 2.0, y: -size.height / 2.0)
    
    context?.translateBy(x: lineOrigin.x, y: lineOrigin.y)
    if let context = context {
        CTLineDraw(line, context)
    }
    context?.translateBy(x: -lineOrigin.x, y: -lineOrigin.y)
    
    let image = UIGraphicsGetImageFromCurrentImageContext()
    UIGraphicsEndImageContext()
    return image
}

private func avatarImage(path: String?, peerId: Int64, accountPeerId: Int64, letters: [String], size: CGSize, style: AvatarClipStyle) -> UIImage {
    if let path = path, let image = UIImage(contentsOfFile: path), let roundImage = avatarRoundImage(size: size, source: image, style: style) {
        return roundImage
    } else {
        return avatarViewLettersImage(size: size, peerId: peerId, accountPeerId: accountPeerId, letters: letters)!
    }
}

private func generateTintedImage(image: UIImage?, color: UIColor, backgroundColor: UIColor? = nil) -> UIImage? {
    guard let image = image else {
        return nil
    }
    
    let imageSize = image.size

    UIGraphicsBeginImageContextWithOptions(imageSize, backgroundColor != nil, image.scale)
    if let context = UIGraphicsGetCurrentContext() {
        if let backgroundColor = backgroundColor {
            context.setFillColor(backgroundColor.cgColor)
            context.fill(CGRect(origin: CGPoint(), size: imageSize))
        }
        
        let imageRect = CGRect(origin: CGPoint(), size: imageSize)
        context.saveGState()
        context.translateBy(x: imageRect.midX, y: imageRect.midY)
        context.scaleBy(x: 1.0, y: -1.0)
        context.translateBy(x: -imageRect.midX, y: -imageRect.midY)
        context.clip(to: imageRect, mask: image.cgImage!)
        context.setFillColor(color.cgColor)
        context.fill(imageRect)
        context.restoreGState()
    }
    
    let tintedImage = UIGraphicsGetImageFromCurrentImageContext()!
    UIGraphicsEndImageContext()
    
    return tintedImage
}

private let savedMessagesColors: NSArray = [
    UIColor(rgb: 0x2a9ef1).cgColor, UIColor(rgb: 0x72d5fd).cgColor
]

private func savedMessagesImage(size: CGSize) -> UIImage? {
    guard let icon = generateTintedImage(image: UIImage(named: "Intents/SavedMessages"), color: .white) else {
        return nil
    }
    UIGraphicsBeginImageContextWithOptions(size, false, 0.0)
    let context = UIGraphicsGetCurrentContext()
    
    context?.beginPath()
    context?.addEllipse(in: CGRect(x: 0.0, y: 0.0, width: size.width, height: size.height))
    context?.clip()
    
    let colorsArray = savedMessagesColors
    var locations: [CGFloat] = [1.0, 0.0]
    let gradient = CGGradient(colorsSpace: deviceColorSpace, colors: colorsArray, locations: &locations)!
    
    context?.drawLinearGradient(gradient, start: CGPoint(), end: CGPoint(x: 0.0, y: size.height), options: CGGradientDrawingOptions())
    
    context?.setBlendMode(.normal)
    
    let factor = size.width / 60.0
    context?.translateBy(x: size.width / 2.0, y: size.height / 2.0)
    context?.scaleBy(x: factor, y: -factor)
    context?.translateBy(x: -size.width / 2.0, y: -size.height / 2.0)
    
    if let context = context {
        context.draw(icon.cgImage!, in: CGRect(origin: CGPoint(x: floor((size.width - icon.size.width) / 2.0), y: floor((size.height - icon.size.height) / 2.0)), size: icon.size))
    }
    
    let image = UIGraphicsGetImageFromCurrentImageContext()
    UIGraphicsEndImageContext()
    return image
}

@available(iOSApplicationExtension 14.0, iOS 14.0, *)
private func mapPeersToFriends(accountId: AccountRecordId, accountPeerId: PeerId, mediaBox: MediaBox, peers: [Peer]) -> [Friend] {
    var items: [Friend] = []
    for peer in peers {
        autoreleasepool {
            var profileImage: INImage?
            
            var isForum = false
            if let peer = peer as? TelegramChannel, peer.isForumOrMonoForum {
                isForum = true
            }
            
            if peer.id == accountPeerId {
                let cachedPath = mediaBox.cachedRepresentationPathForId("savedMessagesAvatar50x50", representationId: "intents.png", keepDuration: .shortLived)
                if let _ = fileSize(cachedPath) {
                    do {
                        let data = try Data(contentsOf: URL(fileURLWithPath: cachedPath), options: .alwaysMapped)
                        profileImage = INImage(imageData: data)
                    } catch {
                    }
                } else {
                    let image = savedMessagesImage(size: CGSize(width: 50.0, height: 50.0))
                    if let data = image?.pngData() {
                        let _ = try? data.write(to: URL(fileURLWithPath: cachedPath), options: .atomic)
                    }
                    do {
                        let data = try Data(contentsOf: URL(fileURLWithPath: cachedPath), options: .alwaysMapped)
                        profileImage = INImage(imageData: data)
                    } catch {
                    }
                }
            } else if let resource = smallestImageRepresentation(peer.profileImageRepresentations)?.resource, let path = mediaBox.completedResourcePath(resource) {
                let cachedPath = mediaBox.cachedRepresentationPathForId(resource.id.stringRepresentation, representationId: "intents.png", keepDuration: .shortLived)
                if let _ = fileSize(cachedPath) {
                    do {
                        let data = try Data(contentsOf: URL(fileURLWithPath: cachedPath), options: .alwaysMapped)
                        profileImage = INImage(imageData: data)
                    } catch {
                    }
                } else {
                    let image = avatarImage(path: path, peerId: peer.id.toInt64(), accountPeerId: accountPeerId.toInt64(), letters: peer.displayLetters, size: CGSize(width: 50.0, height: 50.0), style: isForum ? .roundedRect : .round)
                    if let data = image.pngData() {
                        let _ = try? data.write(to: URL(fileURLWithPath: cachedPath), options: .atomic)
                    }
                    do {
                        let data = try Data(contentsOf: URL(fileURLWithPath: cachedPath), options: .alwaysMapped)
                        profileImage = INImage(imageData: data)
                    } catch {
                    }
                }
            }
            if profileImage == nil {
                let cachedPath = mediaBox.cachedRepresentationPathForId("lettersAvatar-\(peer.displayLetters.joined(separator: ","))", representationId: "intents.png", keepDuration: .shortLived)
                if let _ = fileSize(cachedPath) {
                    do {
                        let data = try Data(contentsOf: URL(fileURLWithPath: cachedPath), options: .alwaysMapped)
                        profileImage = INImage(imageData: data)
                    } catch {
                    }
                } else {
                    let image = avatarImage(path: nil, peerId: peer.id.toInt64(), accountPeerId: accountPeerId.toInt64(), letters: peer.displayLetters, size: CGSize(width: 50.0, height: 50.0), style: isForum ? .roundedRect : .round)
                    if let data = image.pngData() {
                        let _ = try? data.write(to: URL(fileURLWithPath: cachedPath), options: .atomic)
                    }
                    do {
                        let data = try Data(contentsOf: URL(fileURLWithPath: cachedPath), options: .alwaysMapped)
                        profileImage = INImage(imageData: data)
                    } catch {
                    }
                }
            }
            
            var displayTitle = peer.debugDisplayTitle
            if peer.id == accountPeerId {
                displayTitle = WidgetPresentationData.getForExtension().chatSavedMessages
            }
            
            items.append(Friend(identifier: "\(accountId.int64):\(peer.id.toInt64())", display: displayTitle, subtitle: nil, image: profileImage))
        }
    }
    return items
}

/// `INSearchCallHistoryIntent` and friends were deprecated in iOS 15 with no replacement, but the
/// system still dispatches them, so the handler is retained. Keeping the conformance in a deprecated
/// extension is what lets the deprecated types appear in these signatures without tripping
/// `-warnings-as-errors`.
@available(iOS, deprecated: 15.0, message: "INSearchCallHistoryIntent has no replacement; retained while the system still dispatches it.")
extension DefaultIntentHandler: INSearchCallHistoryIntentHandling {
    @available(iOSApplicationExtension 11.0, iOS 11.0, *)
    public func resolveCallTypes(for intent: INSearchCallHistoryIntent, with completion: @escaping (INCallRecordTypeOptionsResolutionResult) -> Void) {
        completion(.success(with: .missed))
    }
    
    /*public func resolveCallType(for intent: INSearchCallHistoryIntent, with completion: @escaping (INCallRecordTypeResolutionResult) -> Void) {
        completion(.success(with: .missed))
    }*/
    
    public func handle(intent: INSearchCallHistoryIntent, completion: @escaping (INSearchCallHistoryIntentResponse) -> Void) {
        if let appGroupUrl = self.appGroupUrl {
            let rootPath = rootPathForBasePath(appGroupUrl.path)
            if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: rootPath))), let state = try? JSONDecoder().decode(LockState.self, from: data), isAppLocked(state: state) {
                let userActivity = NSUserActivity(activityType: NSStringFromClass(INSearchCallHistoryIntent.self))
                let response = INSearchCallHistoryIntentResponse(code: .failureRequiringAppLaunch, userActivity: userActivity)
                completion(response)
                return
            }
        }
        
        self.actionDisposable.set((self.accountPromise.get()
        |> take(1)
        |> castError(IntentHandlingError.self)
        |> mapToSignal { account -> Signal<[CallRecord], IntentHandlingError> in
            guard let account = account else {
                return .fail(.generic)
            }
            
            account.shouldBeServiceTaskMaster.set(.single(.now))
            return missedCalls(account: account)
            |> castError(IntentHandlingError.self)
            |> afterDisposed {
                account.shouldBeServiceTaskMaster.set(.single(.never))
            }
        }
        |> deliverOnMainQueue).start(next: { calls in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSearchCallHistoryIntent.self))
            let response: INSearchCallHistoryIntentResponse
            if #available(iOSApplicationExtension 11.0, iOS 11.0, *) {
                response = INSearchCallHistoryIntentResponse(code: .success, userActivity: userActivity)
                response.callRecords = calls.map { $0.intentCall }
            } else {
                response = INSearchCallHistoryIntentResponse(code: .continueInApp, userActivity: userActivity)
            }
            completion(response)
        }, error: { _ in
            let userActivity = NSUserActivity(activityType: NSStringFromClass(INSearchCallHistoryIntent.self))
            let response = INSearchCallHistoryIntentResponse(code: .failureRequiringAppLaunch, userActivity: userActivity)
            completion(response)
        }))
    }
}
