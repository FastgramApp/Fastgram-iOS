import AccountContext
import Foundation
import NaturalLanguage
import Speak
import SwiftSignalKit
import TelegramAudio
import TelegramCore
import UniversalMediaPlayer

struct CarPlayConversationSnapshot {
    let messages: [EngineMessage]
    let isLoading: Bool
}

/// Load the same recent history as the phone. The scene applies read receipts
/// only after this history has settled and its conversation is visible.
func carPlayConversationHistory(context: AccountContext, peerId: EnginePeer.Id) -> Signal<CarPlayConversationSnapshot, NoError> {
    guard peerId.namespace != Namespaces.Peer.SecretChat else {
        return .single(CarPlayConversationSnapshot(messages: [], isLoading: false))
    }
    return context.account.viewTracker.aroundMessageHistoryViewForLocation(.peer(peerId: peerId, threadId: nil), index: .upperBound, anchorIndex: .upperBound, count: 50, fixedCombinedReadStates: nil, orderStatistics: .combinedLocation)
    |> map { view, _, _ in
        let messages = view.entries.compactMap { entry -> EngineMessage? in
            let message = EngineMessage(entry.message)
            guard message.id.peerId == peerId, message.id.namespace == Namespaces.Message.Cloud else { return nil }
            // Service events aren't conversation text; media messages still get
            // a readable type label in the conversation screen.
            if message.text.isEmpty && message.engineMedia.allSatisfy({ if case .action = $0 { return true }; return false }) { return nil }
            return message
        }.sorted { $0.index > $1.index }
        return CarPlayConversationSnapshot(messages: Array(messages.prefix(10).reversed()), isLoading: view.isLoading)
    }
}

func carPlaySpeechLanguage(for body: String, nearby: [String]) -> String? {
    func cyrillic(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        let count = letters.filter { (0x0400 ... 0x052F).contains($0.value) }.count
        return count > letters.count / 2
    }
    func recognizedLanguage(_ text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let best = recognizer.languageHypotheses(withMaximum: 1).first
        if let best, best.value >= 0.55, best.key != .undetermined {
            return best.key.rawValue
        }
        return nil
    }
    if body.unicodeScalars.filter({ CharacterSet.letters.contains($0) }).count >= 12, let language = recognizedLanguage(body) {
        return language
    }
    let isCyrillic = cyrillic(body)
    let context = nearby.filter { cyrillic($0) == isCyrillic }.joined(separator: " ")
    if context.unicodeScalars.filter({ CharacterSet.letters.contains($0) }).count >= 12, let language = recognizedLanguage(context) {
        return language
    }
    if isCyrillic {
        let lowercased = body.lowercased()
        if lowercased.contains(where: { "іїєґ".contains($0) }) { return "uk" }
        if lowercased.contains("ў") { return "be" }
        return "ru"
    }
    return recognizedLanguage(body)
}

enum CarPlayPlaybackItem {
    case speech(String, language: String?)
    case voice(FileMediaReference)
}

/// Each selection takes a snapshot of the queue. An old completion or audio
/// activation can't start a message after Stop or after another selection.
final class CarPlayMessageSpeaker {
    private let audioSession = MetaDisposable()
    private var speech: SpeechSynthesizerHolder?
    private var voicePlayer: MediaPlayer?
    private var items: [CarPlayPlaybackItem] = []
    private var nextIndex = 0
    private var generation = 0
    private(set) var isPlaying = false
    var onPlaybackChanged: ((Bool) -> Void)?

    deinit {
        self.speech?.stop()
        self.voicePlayer?.pause()
        self.audioSession.dispose()
    }

    func stop() {
        let wasPlaying = self.isPlaying
        self.isPlaying = false
        self.items = []
        self.nextIndex = 0
        self.clearCurrentItem()
        if wasPlaying {
            self.onPlaybackChanged?(false)
        }
    }

    private func clearCurrentItem() {
        self.generation += 1
        self.speech?.stop()
        self.speech = nil
        self.voicePlayer?.pause()
        self.voicePlayer = nil
        self.audioSession.set(nil)
    }

    func play(_ items: [CarPlayPlaybackItem], context: AccountContext) {
        self.stop()
        guard !items.isEmpty else { return }
        self.items = items
        self.isPlaying = true
        self.onPlaybackChanged?(true)
        self.playNext(context: context)
    }

    private func playNext(context: AccountContext) {
        guard self.nextIndex < self.items.count else {
            self.stop()
            return
        }
        self.clearCurrentItem()
        let generation = self.generation
        let item = self.items[self.nextIndex]
        self.nextIndex += 1
        let finished: () -> Void = { [weak self] in
            Queue.mainQueue().async {
                guard let self, self.isPlaying, self.generation == generation else { return }
                self.playNext(context: context)
            }
        }
        let interrupted: () -> Void = { [weak self] in
            Queue.mainQueue().async {
                guard let self, self.generation == generation else { return }
                self.stop()
            }
        }
        let audioSession = context.sharedContext.mediaManager.audioSession
        switch item {
        case let .speech(text, language):
            self.audioSession.set(audioSession.push(audioSessionType: .play(mixWithOthers: false), once: true, activate: { [weak self] _ in
                Queue.mainQueue().async {
                    guard let self, self.isPlaying, self.generation == generation, self.speech == nil else { return }
                    self.speech = speakText(text: text, language: language, cancellation: interrupted, completion: finished)
                    if self.speech == nil { finished() }
                }
            }, deactivate: { _ in
                interrupted()
                return .single(())
            }))
        case let .voice(fileReference):
            let player = makeMessageAudioPlayer(audioSession: audioSession, engine: context.engine, fileReference: fileReference, isVoice: true)
            self.voicePlayer = player
            player.actionAtEnd = .action(finished)
            player.audioSessionLost = interrupted
            player.play()
        }
    }
}
