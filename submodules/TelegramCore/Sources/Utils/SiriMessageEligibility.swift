import Postbox

/// Whether a chat accepts a Siri message without a topic or a payment confirmation.
public func peerAcceptsSiriMessages(_ peer: Peer, cachedData: CachedPeerData? = nil, accountIsPremium: Bool = false, isAccountPeer: Bool = false) -> Bool {
    switch peer {
    case let user as TelegramUser:
        if user.isDeleted || isServicePeer(user) {
            return false
        }
        if isAccountPeer {
            return true
        }
        if let cachedData = cachedData as? CachedUserData, cachedData.isBlocked {
            return false
        }
        switch localRequirementToContact(peer: user, cachedData: cachedData) {
        case .stars:
            return false
        case .premium:
            return accountIsPremium
        case nil:
            return true
        }
    case let group as TelegramGroup:
        if group.membership != .Member || group.flags.contains(.deactivated) || group.migrationReference != nil {
            return false
        }
        return !group.hasBannedPermission(.banSendText)
    case let channel as TelegramChannel:
        if case .broadcast = channel.info {
            return false
        }
        // Siri conversation identifiers do not identify a topic.
        if channel.participationStatus != .member || channel.isForumOrMonoForum || channel.sendPaidMessageStars != nil {
            return false
        }
        return channel.hasBannedPermission(.banSendText) == nil
    default:
        return false
    }
}
