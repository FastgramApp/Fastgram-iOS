import AccountContext
import AvatarNode
import CarPlay
import ChatListUI
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import UIKit

/// The car owns templates only; it never attaches to or drives the phone's window.
@objc(CarPlaySceneDelegate) final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPTabBarTemplateDelegate, CPInterfaceControllerDelegate {
    private var interfaceController: CPInterfaceController?
    private var tabBarTemplate: CPTabBarTemplate?
    private var folderListTemplate: CPListTemplate?
    private var chatListTemplates: [Int32: CPListTemplate] = [:]
    private final class ChatRow {
        var peer: EnginePeer
        let item: CPListItem
        var avatarKey: String?
        var needsPhoto = false

        init(peer: EnginePeer, item: CPListItem) {
            self.peer = peer
            self.item = item
        }
    }
    private var chatRows: [Int32: [ChatRow]] = [:]
    private let chatAvatarCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 512
        return cache
    }()
    private var chatAvatarLoads: [String: MetaDisposable] = [:]
    private struct ConversationTemplate {
        let peer: EnginePeer
        weak var template: CPListTemplate?
    }
    private var conversationTemplates: [ObjectIdentifier: ConversationTemplate] = [:]
    private var activeConversationId: EnginePeer.Id?
    private weak var activeConversationTemplate: CPListTemplate?
    private var activeReplyRow: CPMessageListItem?
    private var carPlayContentStyle: UIUserInterfaceStyle = .unspecified
    private var conversationMessages: [EngineMessage] = []
    private var conversationReadCounters: EnginePeerReadCounters?
    private var conversationIsLoading = true
    private var conversationCanReply = false
    private var didMarkReadOnOpen = false
    private var conversationGeneration = 0
    private let conversationDisposable = MetaDisposable()
    private let messageSpeaker = CarPlayMessageSpeaker()
    private var folders: [ChatListFilter] = []
    private var overflowFolderIds = Set<Int32>()
    private var selectedFolderId: Int32?
    private var currentAccountContext: AccountContext?
    private var currentPresentationData: PresentationData?
    private var generation = 0
    private var templateGeneration = 0
    private var isInstallingRoot = false
    private let contextDisposable = MetaDisposable()
    private let foldersDisposable = MetaDisposable()
    private let chatListDisposable = MetaDisposable()
    private var subscribedFolderId: Int32?
    private let accountInUse = MetaDisposable()
    private var isInForeground = false
    private var replySession: CarPlayReplySession?
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }()
    private let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private var visibleTemplate: CPTemplate? {
        guard let top = self.interfaceController?.topTemplate else { return nil }
        // At a tab root, CarPlay reports the container as topTemplate. Its
        // selected child is the list whose items the user is actually tapping.
        if let tabBar = top as? CPTabBarTemplate { return tabBar.selectedTemplate }
        return top
    }

    private var appDelegate: AppDelegate? {
        return UIApplication.shared.delegate as? AppDelegate
    }

    deinit {
        self.contextDisposable.dispose()
        self.foldersDisposable.dispose()
        self.chatListDisposable.dispose()
        for load in self.chatAvatarLoads.values {
            load.dispose()
        }
        self.conversationDisposable.dispose()
        self.accountInUse.dispose()
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        interfaceController.delegate = self
        if #available(iOS 15.4, *) {
            self.carPlayContentStyle = templateApplicationScene.contentStyle
        }
        self.showStatus("Fastgram")
        self.setInForeground(true)
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        self.setInForeground(false)
        interfaceController.delegate = nil
        self.interfaceController = nil
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        self.setInForeground(true)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        self.setInForeground(false)
    }

    func sceneWillResignActive(_ scene: UIScene) {
        self.messageSpeaker.stop()
    }

    func contentStyleDidChange(_ contentStyle: UIUserInterfaceStyle) {
        self.carPlayContentStyle = contentStyle
        if #available(iOS 26.0, *), let button = self.activeConversationTemplate?.headerGridButtons?.first, let icon = self.replyIcon() {
            button.updateImage(icon)
        } else if let row = self.activeReplyRow {
            row.leadingConfiguration = CPMessageListItemLeadingConfiguration(leadingItem: .none, leadingImage: self.replyIcon(), unread: false)
        }
    }

    private func setInForeground(_ value: Bool) {
        guard self.isInForeground != value, self.interfaceController != nil else {
            return
        }
        self.isInForeground = value
        self.appDelegate?.setCarPlayInForeground(value)
        self.contextDisposable.set(nil)
        self.foldersDisposable.set(nil)
        self.stopChatList()
        self.accountInUse.set(nil)
        self.replySession = nil

        guard value, let appDelegate = self.appDelegate else {
            self.showStatus("Fastgram")
            return
        }

        self.contextDisposable.set((appDelegate.carPlaySharedContext
        |> mapToSignal { sharedContext in
            return combineLatest(sharedContext.activeAccountContexts, sharedContext.presentationData)
            |> map { accounts, presentationData in
                return (sharedContext, accounts.primary, presentationData)
            }
        }
        |> deliverOnMainQueue).start(next: { [weak self] sharedContext, accountContext, presentationData in
            guard let self, self.isInForeground else {
                return
            }
            if let accountContext, self.currentAccountContext === accountContext {
                let previous = self.currentPresentationData
                self.currentPresentationData = presentationData
                if previous?.strings !== presentationData.strings || previous?.nameDisplayOrder != presentationData.nameDisplayOrder {
                    self.refreshPresentation(presentationData)
                }
                return
            }
            self.foldersDisposable.set(nil)
            self.accountInUse.set(nil)
            let previousAccountId = self.currentAccountContext?.account.id
            let previousFolderId = self.selectedFolderId
            if previousAccountId != accountContext?.account.id {
                self.replySession = nil
            }
            guard let accountContext else {
                self.showStatus(presentationData.strings.Share_AuthTitle)
                return
            }
            self.showStatus(presentationData.strings.Channel_NotificationLoading)
            if self.replySession == nil {
                self.replySession = CarPlayReplySession(rootPath: sharedContext.basePath)
            }
            self.currentAccountContext = accountContext
            self.currentPresentationData = presentationData
            if previousAccountId == accountContext.account.id {
                self.selectedFolderId = previousFolderId
            }
            self.accountInUse.set(sharedContext.setAccountUserInterfaceInUse(accountContext.account.id))
            let generation = self.generation
            self.foldersDisposable.set((combineLatest(
                accountContext.engine.peers.updatedChatListFilters(),
                accountContext.engine.data.subscribe(
                    TelegramEngine.EngineData.Item.Peer.Peer(id: accountContext.account.peerId),
                    TelegramEngine.EngineData.Item.Configuration.UserLimits(isPremium: false)
                )
            )
            |> deliverOnMainQueue).start(next: { [weak self] filters, accountAndLimits in
                guard let self, self.isInForeground, self.generation == generation else {
                    return
                }
                let (accountPeer, limits) = accountAndLimits
                let isPremium = accountPeer?.isPremium ?? false
                var availableFilters: [ChatListFilter] = []
                var folderCount = 0
                for filter in filters {
                    switch filter {
                    case .allChats:
                        if isPremium {
                            availableFilters.append(filter)
                        }
                    case .filter:
                        if isPremium || folderCount < limits.maxFoldersCount {
                            availableFilters.append(filter)
                        }
                        folderCount += 1
                    }
                }
                if !availableFilters.contains(where: { $0.id == 0 }) {
                    availableFilters.insert(.allChats, at: 0)
                }
                self.updateFolders(availableFilters)
            }))
        }))
    }

    private func refreshPresentation(_ presentationData: PresentationData) {
        let strings = presentationData.strings
        self.chatListTemplates[0]?.tabTitle = strings.ChatList_FolderAllChats
        if let folderListTemplate = self.folderListTemplate {
            let folderList = self.makeFolderList(ids: self.folders.map(\.id).filter { self.overflowFolderIds.contains($0) }, presentationData: presentationData)
            folderListTemplate.updateSections(folderList.sections)
        }
        if let template = self.activeConversationTemplate,
           let conversation = self.conversationTemplates[ObjectIdentifier(template)], self.visibleTemplate === template {
            self.activeReplyRow?.text = strings.Conversation_ContextMenuReply
            if #available(iOS 26.0, *) {
                template.headerGridButtons?.first?.updateTitleVariants([strings.Conversation_ContextMenuReply])
            }
            self.configurePlaybackStop(template: template)
            self.updateConversation(peer: conversation.peer, template: template, isLoading: self.conversationIsLoading)
        } else if self.subscribedFolderId != nil {
            self.stopChatList()
            self.subscribeSelectedFolder()
        }
    }

    /// Clear every template, including an overflow folder pushed above the tab bar,
    /// before replacing the root. A background snapshot must never retain chat names.
    private func clearTemplates() {
        self.templateGeneration += 1
        self.isInstallingRoot = false
        self.stopChatList()
        for load in self.chatAvatarLoads.values {
            load.dispose()
        }
        self.chatAvatarLoads.removeAll()
        self.chatAvatarCache.removeAllObjects()
        self.chatRows.removeAll()
        self.stopConversation()
        for conversation in self.conversationTemplates.values {
            if let template = conversation.template {
                self.clearConversationTemplate(template, emptyTitle: "Fastgram")
            }
        }
        self.conversationTemplates.removeAll()
        for template in self.chatListTemplates.values {
            template.updateSections([])
            template.emptyViewTitleVariants = ["Fastgram"]
            template.tabTitle = "Fastgram"
            template.trailingNavigationBarButtons = []
        }
        self.folderListTemplate?.updateSections([])
        self.tabBarTemplate?.delegate = nil
        self.chatListTemplates.removeAll()
        self.folderListTemplate = nil
        self.tabBarTemplate = nil
        self.folders.removeAll()
        self.overflowFolderIds.removeAll()
    }

    private func showStatus(_ title: String) {
        self.generation += 1
        self.clearTemplates()
        self.currentAccountContext = nil
        self.currentPresentationData = nil
        self.selectedFolderId = nil
        let template = CPListTemplate(title: "Fastgram", sections: [])
        template.emptyViewTitleVariants = [title]
        self.interfaceController?.setRootTemplate(template, animated: false, completion: { _, _ in })
    }

    private func folderTitle(_ folder: ChatListFilter, presentationData: PresentationData) -> String {
        switch folder {
        case .allChats:
            return presentationData.strings.ChatList_FolderAllChats
        case let .filter(_, title, _, _):
            return title.text
        }
    }

    private func updateFolders(_ folders: [ChatListFilter]) {
        guard let interfaceController = self.interfaceController, let presentationData = self.currentPresentationData else {
            return
        }
        if folders == self.folders && !self.chatListTemplates.isEmpty {
            return
        }
        let selectedId = self.selectedFolderId
        let wasShowingFolderList = self.folderListTemplate.map { self.visibleTemplate === $0 } ?? false
        self.clearTemplates()
        self.isInstallingRoot = true
        self.folders = folders
        let maximumTabCount: Int
        if #available(iOS 17.0, *) {
            maximumTabCount = CPTabBarTemplate.maximumTabCount
        } else {
            // iOS 15/16 cannot restore the selected tab after a folder sync.
            // A top folder-picker button keeps the same selection on those systems.
            maximumTabCount = 1
        }
        let layout = CarPlayFolderLayout(orderedIds: folders.map(\.id), maximumTabCount: maximumTabCount, selectedId: selectedId)
        self.selectedFolderId = layout.selectedId
        self.overflowFolderIds = Set(layout.overflowIds)
        for folder in folders {
            let title = self.folderTitle(folder, presentationData: presentationData)
            let template = CPListTemplate(title: title, sections: [])
            template.tabTitle = title
            template.tabImage = UIImage(systemName: folder.id == 0 ? "bubble.left.and.bubble.right" : "folder")
            template.emptyViewTitleVariants = [presentationData.strings.Channel_NotificationLoading]
            self.chatListTemplates[folder.id] = template
        }
        var templates: [CPTemplate] = layout.directIds.compactMap { self.chatListTemplates[$0] }
        let folderList = self.makeFolderList(ids: layout.overflowIds, presentationData: presentationData)
        if !layout.overflowIds.isEmpty {
            self.folderListTemplate = folderList
            if maximumTabCount >= 2 {
                templates.append(folderList)
            } else if let template = templates.first as? CPListTemplate {
                template.trailingNavigationBarButtons = [CPBarButton(title: "…", handler: { [weak self] _ in
                    guard let self, self.isInForeground, !self.isInstallingRoot, self.folderListTemplate === folderList else {
                        return
                    }
                    self.interfaceController?.pushTemplate(folderList, animated: true, completion: { _, _ in })
                })]
            }
        }
        guard let firstTemplate = templates.first else {
            return
        }
        let root: CPTemplate
        if templates.count > 1 {
            let tabBar = CPTabBarTemplate(templates: templates)
            self.tabBarTemplate = tabBar
            root = tabBar
        } else {
            root = firstTemplate
        }
        let generation = self.generation
        let templateGeneration = self.templateGeneration
        interfaceController.setRootTemplate(root, animated: false, completion: { [weak self, weak root] success, _ in
            guard let self, let root, self.isInForeground, self.generation == generation, self.templateGeneration == templateGeneration else {
                return
            }
            guard success, self.interfaceController?.rootTemplate === root else {
                self.showFolderLoadError(folders)
                return
            }
            self.selectedFolderId = layout.selectedId
            if wasShowingFolderList, let folderList = self.folderListTemplate {
                if let tabBar = self.tabBarTemplate {
                    if #available(iOS 17.0, *) {
                        tabBar.select(folderList)
                    }
                    tabBar.delegate = self
                } else {
                    self.interfaceController?.pushTemplate(folderList, animated: false, completion: { _, _ in })
                }
                self.isInstallingRoot = false
                return
            }
            if let selectedId = self.selectedFolderId, let selectedTemplate = self.chatListTemplates[selectedId] {
                if let tabBar = self.tabBarTemplate {
                    if layout.directIds.contains(selectedId) {
                        if #available(iOS 17.0, *) {
                            tabBar.select(selectedTemplate)
                        }
                    } else if let folderList = self.folderListTemplate {
                        if #available(iOS 17.0, *) {
                            tabBar.select(folderList)
                            self.interfaceController?.pushTemplate(selectedTemplate, animated: false, completion: { _, _ in })
                        }
                    }
                    tabBar.delegate = self
                }
                self.isInstallingRoot = false
                self.subscribeSelectedFolder()
            } else {
                self.isInstallingRoot = false
            }
        })
    }

    private func showFolderLoadError(_ folders: [ChatListFilter]) {
        guard let presentationData = self.currentPresentationData else {
            return
        }
        self.clearTemplates()
        let generation = self.generation
        let templateGeneration = self.templateGeneration
        let retry = CPListItem(text: presentationData.strings.ChatImportActivity_Retry, detailText: presentationData.strings.ChatImportActivity_ErrorGeneric)
        retry.handler = { [weak self] _, completion in
            completion()
            guard let self, self.isInForeground, self.generation == generation, self.templateGeneration == templateGeneration, self.currentAccountContext != nil else {
                return
            }
            // clearTemplates removed the failed cache, so this retries the root
            // even when the synchronized folder definitions have not changed.
            self.updateFolders(folders)
        }
        let template = CPListTemplate(title: "Fastgram", sections: [CPListSection(items: [retry])])
        self.interfaceController?.setRootTemplate(template, animated: false, completion: { _, _ in })
    }

    private func makeFolderList(ids: [Int32], presentationData: PresentationData) -> CPListTemplate {
        let generation = self.generation
        let templateGeneration = self.templateGeneration
        let items: [CPListTemplateItem] = Array(ids.compactMap { id -> CPListTemplateItem? in
            guard let folder = self.folders.first(where: { $0.id == id }) else {
                return nil
            }
            let item = CPListItem(text: self.folderTitle(folder, presentationData: presentationData), detailText: nil, image: UIImage(systemName: id == 0 ? "bubble.left.and.bubble.right" : "folder"))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                guard let self, self.isInForeground, !self.isInstallingRoot, self.generation == generation, self.templateGeneration == templateGeneration, let interfaceController = self.interfaceController, let template = self.chatListTemplates[id] else {
                    completion()
                    return
                }
                self.selectedFolderId = id
                interfaceController.pushTemplate(template, animated: true, completion: { _, _ in completion() })
                self.subscribeSelectedFolder()
            }
            return item
        }.prefix(CPListTemplate.maximumItemCount))
        let title = presentationData.strings.ChatListFolderSettings_Title
        let template = CPListTemplate(title: title, sections: items.isEmpty ? [] : [CPListSection(items: items)])
        template.tabTitle = "…"
        template.tabImage = UIImage(systemName: "ellipsis")
        return template
    }

    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        guard self.isInForeground, !self.isInstallingRoot, self.tabBarTemplate === tabBarTemplate else {
            return
        }
        if let visible = self.visibleTemplate as? CPListTemplate, let conversation = self.conversationTemplates[ObjectIdentifier(visible)], conversation.template === visible {
            self.subscribeConversation(peer: conversation.peer, template: visible)
            return
        }
        self.stopConversation()
        if let id = self.chatListTemplates.first(where: { $0.value === selectedTemplate })?.key {
            self.selectedFolderId = id
            self.subscribeSelectedFolder()
        } else if selectedTemplate === self.folderListTemplate,
            let visibleTemplate = self.visibleTemplate,
            let id = self.chatListTemplates.first(where: { self.overflowFolderIds.contains($0.key) && $0.value === visibleTemplate })?.key {
            // Each tab retains its navigation stack. Returning to Folders can
            // reveal its previously pushed chat list instead of the picker.
            self.selectedFolderId = id
            self.subscribeSelectedFolder()
        } else {
            self.stopChatList()
        }
    }

    func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
        guard self.isInForeground, !self.isInstallingRoot, self.visibleTemplate === aTemplate else {
            return
        }
        if let template = aTemplate as? CPListTemplate, let conversation = self.conversationTemplates[ObjectIdentifier(template)], conversation.template === template {
            self.subscribeConversation(peer: conversation.peer, template: template)
            return
        }
        self.stopConversation()
        // Back from an overflow conversation may reveal its folder picker.
        if aTemplate === self.folderListTemplate {
            self.stopChatList()
        } else if let id = self.chatListTemplates.first(where: { $0.value === aTemplate })?.key {
            self.selectedFolderId = id
            self.subscribeSelectedFolder()
        }
    }

    func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        guard let template = aTemplate as? CPListTemplate,
              self.conversationTemplates[ObjectIdentifier(template)]?.template === template else { return }
        if self.activeConversationTemplate === template {
            self.stopConversation()
        }
        // A switched-away tab may keep its navigation stack. Drop the message
        // rows now and reload them if this particular screen appears again.
        self.clearConversationTemplate(template, emptyTitle: self.currentPresentationData?.strings.Channel_NotificationLoading ?? "Fastgram")
    }

    private func clearConversationTemplate(_ template: CPListTemplate, emptyTitle: String) {
        template.updateSections([])
        template.trailingNavigationBarButtons = []
        if #available(iOS 26.0, *) {
            template.headerGridButtons = nil
        }
        template.emptyViewTitleVariants = [emptyTitle]
    }

    private func stopChatList() {
        self.subscribedFolderId = nil
        self.chatListDisposable.set(nil)
    }

    private func subscribeSelectedFolder() {
        guard self.isInForeground, let accountContext = self.currentAccountContext, let id = self.selectedFolderId, let folder = self.folders.first(where: { $0.id == id }), let template = self.chatListTemplates[id] else {
            self.stopChatList()
            return
        }
        guard self.subscribedFolderId != id else { return }
        self.subscribedFolderId = id
        let generation = self.generation
        // Use the phone's filtered view, including folder pins and archive rules.
        // Filtering the first page of All Chats would miss older folder members.
        self.chatListDisposable.set((chatListViewForLocation(chatListLocation: .chatList(groupId: .root), location: .initial(count: 100, filter: folder.id == 0 ? nil : folder), account: accountContext.account, shouldLoadCanMessagePeer: false)
        |> deliverOnMainQueue).start(next: { [weak self, weak template] update in
            guard let self, let template, let presentationData = self.currentPresentationData, self.isInForeground, self.generation == generation, self.subscribedFolderId == id, self.chatListTemplates[id] === template else {
                return
            }
            self.updateChats(update.list, folderId: id, template: template, accountContext: accountContext, presentationData: presentationData)
        }))
    }

    private func updateChats(_ list: EngineChatList, folderId: Int32, template: CPListTemplate, accountContext: AccountContext, presentationData: PresentationData) {
        let strings = presentationData.strings
        let previousRows = self.chatRows[folderId] ?? []
        // A new subscription can emit a loading placeholder before the folder snapshot.
        guard !list.isLoading || !list.items.isEmpty || previousRows.isEmpty else { return }
        let previousByPeer = Dictionary(previousRows.map { ($0.peer.id, $0) }, uniquingKeysWith: { first, _ in first })
        let maximumSize = CPListItem.maximumImageSize
        let diameter = min(34.0, min(maximumSize.width, maximumSize.height))
        let avatarSize = CGSize(width: diameter, height: diameter)
        let displayScale = self.interfaceController?.carTraitCollection.displayScale ?? 0
        let calendar = Calendar.current
        let generation = self.generation
        let templateGeneration = self.templateGeneration
        var rows: [ChatRow] = []
        var photosToLoad: [(EnginePeer, TelegramMediaImageRepresentation, String)] = []
        for chat in list.items.sorted(by: { $0.index > $1.index }) {
            guard let peer = chat.renderedPeer.peer else {
                continue
            }
            // Secret-chat contents and identities stay off the extension-backed surface.
            if case .secretChat = peer {
                continue
            }
            let isSavedMessages = peer.id == accountContext.account.peerId
            let title = isSavedMessages
                ? presentationData.strings.DialogList_SavedMessages
                : peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
            var details: [String] = []
            if let timestamp = chat.messages.map(\.timestamp).max() {
                let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
                details.append(calendar.isDateInToday(date) ? self.timeFormatter.string(from: date) : self.dayFormatter.string(from: date))
            }
            if let count = chat.readCounters?.count, count > 0 {
                details.append(strings.VoiceOver_Chat_UnreadMessages(count))
            } else if chat.readCounters?.markedUnread == true {
                details.append(strings.DialogList_Unread)
            }
            if chat.isMuted { details.append(strings.VoiceOver_ChatList_Muted) }
            let detail = details.isEmpty ? nil : details.joined(separator: " · ")
            let representation = diameter > 0 && !isSavedMessages ? peer.profileImageRepresentations.first : nil
            let avatarKey = representation.map { "\($0.resource.id.stringRepresentation):\(diameter):\(displayScale)" }
            let previous = previousByPeer[peer.id]
            let row: ChatRow
            if let previous {
                row = previous
                if row.item.text != title { row.item.setText(title) }
                if row.item.detailText != detail { row.item.setDetailText(detail) }
            } else {
                let item = CPListItem(text: title, detailText: detail)
                item.accessoryType = .disclosureIndicator
                row = ChatRow(peer: peer, item: item)
                item.handler = { [weak self, weak template, weak row] _, completion in
                    guard let self, let template, let row, self.isInForeground, self.generation == generation, self.templateGeneration == templateGeneration, self.visibleTemplate === template else {
                        completion()
                        return
                    }
                    self.openConversation(peer: row.peer, completion: completion)
                }
            }
            if previous == nil || row.avatarKey != avatarKey || (avatarKey == nil && (row.peer.displayLetters != peer.displayLetters || row.peer.nameColor != peer.nameColor)) {
                row.avatarKey = avatarKey
                let cachedImage = avatarKey.flatMap { self.chatAvatarCache.object(forKey: $0 as NSString) }
                row.needsPhoto = avatarKey != nil && cachedImage == nil
                if let cachedImage {
                    row.item.setImage(cachedImage)
                } else if diameter > 0 {
                    let placeholder = isSavedMessages ? generateSavedMessagesAvatarImage(size: avatarSize) : nil
                    row.item.setImage(self.chatAvatarImage(peer: peer, image: placeholder, size: avatarSize, displayScale: displayScale))
                } else {
                    row.item.setImage(nil)
                }
            }
            row.peer = peer
            if row.needsPhoto, let representation, let avatarKey {
                photosToLoad.append((peer, representation, avatarKey))
            }
            rows.append(row)
            if rows.count >= CPListTemplate.maximumItemCount {
                break
            }
        }
        self.chatRows[folderId] = rows
        let emptyTitle = [list.isLoading ? strings.Channel_NotificationLoading : folderId == 0 ? strings.ChatList_EmptyChatList : strings.ChatList_EmptyChatListFilterTitle]
        if rows.isEmpty && template.emptyViewTitleVariants != emptyTitle {
            template.emptyViewTitleVariants = emptyTitle
        }
        // Replacing a section makes CarPlay redraw the visible rows. Keep it
        // in place when the feed changes only row details or the tab reopens.
        if !previousRows.elementsEqual(rows, by: { $0 === $1 }) {
            template.updateSections(rows.isEmpty ? [] : [CPListSection(items: rows.map(\.item))])
        }
        for (peer, representation, key) in photosToLoad {
            self.loadChatAvatar(peer: peer, representation: representation, key: key, account: accountContext.account, size: avatarSize, displayScale: displayScale)
        }
    }

    private func loadChatAvatar(peer: EnginePeer, representation: TelegramMediaImageRepresentation, key: String, account: Account, size: CGSize, displayScale: CGFloat) {
        guard self.chatAvatarLoads[key] == nil, let data = peerAvatarImageData(account: account, peer: peer, representation: representation) else { return }
        let load = MetaDisposable()
        self.chatAvatarLoads[key] = load
        let templateGeneration = self.templateGeneration
        load.set((data
        |> map { value -> UIImage? in
            guard case let (data, .complete)? = value else { return nil }
            return UIImage(data: data)
        }
        |> filter { $0 != nil }
        |> take(1)
        |> timeout(30.0, queue: Queue.mainQueue(), alternate: .complete())
        |> deliverOnMainQueue).start(next: { [weak self] photo in
            guard let self, let photo, self.templateGeneration == templateGeneration else { return }
            let image = self.chatAvatarImage(peer: peer, image: photo, size: size, displayScale: displayScale)
            self.chatAvatarCache.setObject(image, forKey: key as NSString)
            for rows in self.chatRows.values {
                for row in rows where row.needsPhoto && row.avatarKey == key {
                    row.needsPhoto = false
                    row.item.setImage(image)
                }
            }
        }, completed: { [weak self] in
            guard let self, self.templateGeneration == templateGeneration else { return }
            self.chatAvatarLoads.removeValue(forKey: key)?.dispose()
        }))
    }

    private func chatAvatarImage(peer: EnginePeer, image: UIImage?, size: CGSize, displayScale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        if displayScale > 0 { format.scale = displayScale }
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let bounds = CGRect(origin: .zero, size: size)
            if let image, image.size.width > 0.0, image.size.height > 0.0 {
                renderer.cgContext.saveGState()
                renderer.cgContext.addEllipse(in: bounds)
                renderer.cgContext.clip()
                let scale = max(size.width / image.size.width, size.height / image.size.height)
                let width = image.size.width * scale
                let height = image.size.height * scale
                image.draw(in: CGRect(x: (size.width - width) / 2.0, y: (size.height - height) / 2.0, width: width, height: height))
                renderer.cgContext.restoreGState()
            } else {
                renderer.cgContext.saveGState()
                drawPeerAvatarLetters(context: renderer.cgContext, size: size, font: avatarPlaceholderFont(size: size.width * 0.42), letters: peer.displayLetters, peerId: peer.id, nameColor: peer.nameColor)
                renderer.cgContext.restoreGState()
            }
        }.withRenderingMode(.alwaysOriginal)
    }

    private func stopConversation() {
        self.conversationGeneration += 1
        self.conversationDisposable.set(nil)
        self.activeConversationId = nil
        self.activeConversationTemplate?.trailingNavigationBarButtons = []
        self.activeConversationTemplate = nil
        self.activeReplyRow = nil
        self.conversationMessages = []
        self.conversationReadCounters = nil
        self.conversationIsLoading = true
        self.conversationCanReply = false
        self.didMarkReadOnOpen = false
        self.messageSpeaker.onPlaybackChanged = nil
        self.messageSpeaker.stop()
    }

    private func openConversation(peer: EnginePeer, completion: @escaping () -> Void) {
        guard let presentationData = self.currentPresentationData, let interfaceController = self.interfaceController else { completion(); return }
        let title = peer.id == self.currentAccountContext?.account.peerId ? presentationData.strings.DialogList_SavedMessages : peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
        let template = CPListTemplate(title: title, sections: [])
        template.emptyViewTitleVariants = [presentationData.strings.Channel_NotificationLoading]
        self.conversationTemplates = self.conversationTemplates.filter { $0.value.template != nil }
        let templateId = ObjectIdentifier(template)
        self.conversationTemplates[templateId] = ConversationTemplate(peer: peer, template: template)
        let generation = self.generation
        let templateGeneration = self.templateGeneration
        interfaceController.pushTemplate(template, animated: true, completion: { [weak self, weak template] success, _ in
            completion()
            guard let self, self.generation == generation, self.templateGeneration == templateGeneration else { return }
            guard success else {
                self.conversationTemplates.removeValue(forKey: templateId)
                return
            }
            guard let template, self.isInForeground, self.visibleTemplate === template else { return }
            self.subscribeConversation(peer: peer, template: template)
        })
    }

    private func subscribeConversation(peer: EnginePeer, template: CPListTemplate) {
        guard self.isInForeground, let context = self.currentAccountContext, self.visibleTemplate === template, self.conversationTemplates[ObjectIdentifier(template)]?.peer.id == peer.id else { return }
        if self.activeConversationId == peer.id && self.activeConversationTemplate === template { return }
        self.stopConversation()
        self.stopChatList()
        self.activeConversationId = peer.id
        self.activeConversationTemplate = template
        let generation = self.generation
        let conversationGeneration = self.conversationGeneration
        self.configurePlaybackStop(template: template)
        self.conversationDisposable.set((combineLatest(
            carPlayConversationHistory(context: context, peerId: peer.id),
            context.engine.data.subscribe(TelegramEngine.EngineData.Item.Messages.PeerReadCounters(id: peer.id)),
            context.engine.peers.canSendSiriMessage(to: peer.id)
        )
        |> deliverOnMainQueue).start(next: { [weak self, weak template] snapshot, readCounters, canReply in
            guard let self, let template, self.isInForeground, self.generation == generation, self.conversationGeneration == conversationGeneration, self.activeConversationId == peer.id, self.visibleTemplate === template else { return }
            self.conversationMessages = snapshot.messages
            self.conversationReadCounters = readCounters
            self.conversationIsLoading = snapshot.isLoading
            if self.conversationCanReply != canReply {
                self.conversationCanReply = canReply
                self.updateReply(peerId: peer.id, accountId: context.account.id, template: template)
            }
            self.updateConversation(peer: peer, template: template, isLoading: snapshot.isLoading)
            if !self.didMarkReadOnOpen, !snapshot.isLoading {
                self.didMarkReadOnOpen = true
                self.markConversationRead(through: snapshot.messages, peer: peer, context: context)
            }
        }))
    }

    private func updateReply(peerId: EnginePeer.Id, accountId: AccountRecordId, template: CPListTemplate) {
        guard self.conversationCanReply, let session = self.replySession, let strings = self.currentPresentationData?.strings else {
            self.activeReplyRow = nil
            if #available(iOS 26.0, *) {
                template.headerGridButtons = nil
            }
            return
        }
        let conversationId = CarPlayConversationIdentifier(accountId: accountId, peerId: peerId, sessionId: session.id).stringValue
        let title = strings.Conversation_ContextMenuReply
        let icon = self.replyIcon()
        if #available(iOS 26.0, *), let icon {
            let configuration = CPMessageGridItemConfiguration(conversationIdentifier: conversationId, unread: false)
            template.headerGridButtons = [CPGridButton(titleVariants: [title], image: icon, messageConfiguration: configuration, handler: nil)]
        } else {
            let leading = CPMessageListItemLeadingConfiguration(leadingItem: .none, leadingImage: icon, unread: false)
            self.activeReplyRow = CPMessageListItem(conversationIdentifier: conversationId, text: title, leadingConfiguration: leading, trailingConfiguration: nil, detailText: nil, trailingText: nil)
        }
    }

    private func markConversationRead(through messages: [EngineMessage], peer: EnginePeer, context: AccountContext) {
        guard peer.id != context.account.peerId, peer.id.namespace != Namespaces.Peer.SecretChat else { return }
        if case let .channel(channel) = peer, channel.isForumOrMonoForum {
            // The CarPlay preview has no topic selection. A peer-wide receipt
            // could mark messages from topics the user did not open.
            return
        }
        guard let message = messages.last(where: { $0.effectivelyIncoming(context.account.peerId) }),
              self.conversationReadCounters?.isIncomingMessageIndexRead(message.index) != true else { return }
        let _ = context.engine.messages.applyMaxReadIndexInteractively(index: message.index).startStandalone()
    }

    private func messageDescription(_ message: EngineMessage, strings: PresentationStrings) -> String {
        if !message.text.isEmpty { return message.text }
        for media in message.engineMedia {
            switch media {
            case .image: return strings.Message_Photo
            case let .file(file):
                if file.isVoice { return strings.Message_Audio }
                if file.isVideo { return strings.Message_Video }
                if file.isSticker { return strings.Message_Sticker }
                if file.isMusic { return strings.Attachment_Audio }
                return strings.Message_File
            default: break
            }
        }
        return strings.VoiceOver_Chat_Message
    }

    private func messageMediaIcon(_ message: EngineMessage) -> String? {
        for media in message.engineMedia {
            switch media {
            case .image:
                return "🖼️"
            case let .file(file) where !file.isSticker:
                if file.isVoice { return "🎙️" }
                if file.isVideo || file.mimeType.hasPrefix("video/") { return "🎬" }
                if file.mimeType.hasPrefix("image/") { return "🖼️" }
            default:
                break
            }
        }
        return nil
    }

    private func messageAuthor(_ message: EngineMessage, presentationData: PresentationData) -> String {
        if message.author?.id == self.currentAccountContext?.account.peerId { return presentationData.strings.DialogList_You }
        return message.author?.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder) ?? presentationData.strings.VoiceOver_Chat_Message
    }

    private func playMessage(_ message: EngineMessage, peer: EnginePeer) {
        guard self.isInForeground, let context = self.currentAccountContext, let strings = self.currentPresentationData?.strings, self.activeConversationId == message.id.peerId, let template = self.activeConversationTemplate, self.visibleTemplate === template else { return }
        self.markConversationRead(through: [message], peer: peer, context: context)
        let item: CarPlayPlaybackItem
        if !message.containsSecretMedia, let file = message.engineMedia.compactMap({ media -> TelegramMediaFile? in
            if case let .file(file) = media, file.isVoice { return file }
            return nil
        }).first {
            item = .voice(FileMediaReference.message(message: MessageReference(message._asMessage()), media: file))
        } else {
            let body = self.messageDescription(message, strings: strings)
            let nearby = self.conversationMessages.filter { $0.id != message.id && !$0.text.isEmpty }
                .sorted { abs(Int64($0.timestamp) - Int64(message.timestamp)) < abs(Int64($1.timestamp) - Int64(message.timestamp)) }
                .prefix(4).map(\.text)
            let language = message.text.isEmpty ? strings.baseLanguageCode : carPlaySpeechLanguage(for: body, nearby: nearby)
            item = .speech(body, language: language)
        }
        self.messageSpeaker.play([item], context: context)
    }

    private func configurePlaybackStop(template: CPListTemplate) {
        guard let strings = self.currentPresentationData?.strings else { return }
        let stop = CPBarButton(title: strings.VoiceOver_Chat_Stop) { [weak self] _ in
            self?.messageSpeaker.stop()
        }
        stop.buttonStyle = .rounded
        template.trailingNavigationBarButtons = self.messageSpeaker.isPlaying ? [stop] : []
        self.messageSpeaker.onPlaybackChanged = { [weak template] playing in
            template?.trailingNavigationBarButtons = playing ? [stop] : []
        }
    }

    private func replyIcon() -> UIImage? {
        let traits = self.interfaceController?.carTraitCollection
        let style = self.carPlayContentStyle == .unspecified ? traits?.userInterfaceStyle : self.carPlayContentStyle
        let configuration = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        return UIImage(systemName: "arrowshape.turn.up.left", withConfiguration: configuration).map { symbol in
            let color: UIColor = style == .dark ? .white : .black
            let tintedSymbol = symbol.withTintColor(color, renderingMode: .alwaysOriginal)
            let size = CGSize(width: 30, height: 30)
            let format = UIGraphicsImageRendererFormat.preferred()
            if let scale = traits?.displayScale, scale > 0 {
                format.scale = scale
            }
            // Keep the glyph compact when CarPlay scales the image.
            return UIGraphicsImageRenderer(size: size, format: format).image { _ in
                tintedSymbol.draw(at: CGPoint(x: (size.width - tintedSymbol.size.width) / 2, y: (size.height - tintedSymbol.size.height) / 2))
            }.withRenderingMode(.alwaysOriginal).imageFlippedForRightToLeftLayoutDirection()
        }
    }

    private func updateConversation(peer: EnginePeer, template: CPListTemplate, isLoading: Bool) {
        guard let presentationData = self.currentPresentationData, let account = self.currentAccountContext?.account else { return }
        let generation = self.generation
        let conversationGeneration = self.conversationGeneration
        let strings = presentationData.strings
        var items: [CPListTemplateItem] = []
        if let reply = self.activeReplyRow {
            items.append(reply)
        }
        let calendar = Calendar.current
        let maximumItemCount = CPListTemplate.maximumItemCount
        // Preview newest first.
        for message in self.conversationMessages.reversed() {
            if items.count >= maximumItemCount {
                break
            }
            // Apple forbids message bodies on CarPlay interfaces; show metadata
            // and explicit playback controls instead.
            let date = Date(timeIntervalSince1970: TimeInterval(message.timestamp))
            var metadata = [self.messageAuthor(message, presentationData: presentationData)]
            if !calendar.isDateInToday(date) {
                metadata.append(self.dayFormatter.string(from: date))
            }
            metadata.append(self.timeFormatter.string(from: date))
            if let counters = self.conversationReadCounters, peer.id != account.peerId {
                if message.effectivelyIncoming(account.peerId) {
                    if counters.count > 0 && !counters.isIncomingMessageIndexRead(message.index) { metadata.append(strings.DialogList_Unread) }
                } else if peer.id.namespace == Namespaces.Peer.CloudUser, counters.isOutgoingMessageIndexRead(message.index) {
                    metadata.append(strings.VoiceOver_ChatList_MessageRead)
                }
            }
            let detail = metadata.joined(separator: " · ")
            let title = message.text.isEmpty ? self.messageDescription(message, strings: strings) : strings.VoiceOver_Media_PlaybackPlay
            let text = self.messageMediaIcon(message).map { "\($0) \(title)" } ?? title
            let item = CPListItem(text: text, detailText: detail)
            item.handler = { [weak self, weak template] _, completion in
                completion()
                guard let self, let template, self.generation == generation, self.conversationGeneration == conversationGeneration, self.visibleTemplate === template else { return }
                self.playMessage(message, peer: peer)
            }
            items.append(item)
        }
        if self.conversationMessages.isEmpty {
            let empty = CPListItem(text: isLoading ? strings.Channel_NotificationLoading : strings.Conversation_EmptyPlaceholder, detailText: nil)
            empty.isEnabled = false
            items.append(empty)
        }
        template.updateSections([CPListSection(items: items)])
    }
}
