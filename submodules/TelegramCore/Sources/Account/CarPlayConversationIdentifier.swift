import Foundation
import Darwin

/// Opaque Siri conversation ID for a reply from a live CarPlay scene.
public struct CarPlayConversationIdentifier {
    public let accountId: AccountRecordId
    public let peerId: EnginePeer.Id
    public let sessionId: UUID

    public init(accountId: AccountRecordId, peerId: EnginePeer.Id, sessionId: UUID) {
        self.accountId = accountId
        self.peerId = peerId
        self.sessionId = sessionId
    }

    public init?(_ value: String) {
        let components = value.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 4, components[0] == "carplay",
              let accountId = Int64(components[1]), let peerId = Int64(components[2]),
              (0 ..< (1 << 59)).contains(peerId), let sessionId = UUID(uuidString: String(components[3])) else {
            return nil
        }
        self.init(accountId: AccountRecordId(rawValue: accountId), peerId: EnginePeer.Id(peerId), sessionId: sessionId)
    }

    public var stringValue: String {
        return "carplay:\(self.accountId.int64):\(self.peerId.toInt64()):\(self.sessionId.uuidString)"
    }
}

/// The shared descriptor is held by the foreground CarPlay scene. The kernel
/// releases the lock on disconnect or process exit, so a persisted ID alone
/// cannot authorize a Siri reply while Fastgram is locked on the phone.
public final class CarPlayReplySession {
    public let id = UUID()
    private let descriptor: Int32

    private static func path(_ rootPath: String) -> String {
        return rootPath + "/carplay-reply-session"
    }

    public init?(rootPath: String) {
        let path = Self.path(rootPath)
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        #if os(iOS)
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        } catch {
            close(descriptor)
            return nil
        }
        #endif
        let bytes = Array(self.id.uuidString.utf8)
        guard ftruncate(descriptor, 0) == 0, bytes.withUnsafeBytes({ write(descriptor, $0.baseAddress, $0.count) }) == bytes.count else {
            close(descriptor)
            return nil
        }
        self.descriptor = descriptor
    }

    deinit {
        _ = ftruncate(self.descriptor, 0)
        close(self.descriptor)
    }

    public static func isActive(_ id: UUID, rootPath: String) -> Bool {
        let descriptor = open(Self.path(rootPath), O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        // Only the scene holds an exclusive lock. Readers must never block each other.
        guard flock(descriptor, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK else { return false }
        let expected = Array(id.uuidString.utf8)
        var value = [UInt8](repeating: 0, count: expected.count)
        let count = value.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        return count == expected.count && value == expected
    }
}
