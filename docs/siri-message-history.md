# Siri access to recent and already-read messages

## Using it

Tap a CarPlay conversation to open its recent-message screen. It shows the ten
latest cloud messages, newest first, including read messages and your replies.
Once the preview loads, Fastgram marks the conversation read through the latest
incoming message in the preview. Playing a later message also marks it read.
CarPlay leaves topic-level read markers to the phone because this preview does
not select a topic.

Tap a message to play it. **Stop** appears during playback. Navigating away,
backgrounding or disconnecting the CarPlay scene also stops playback. Select
**Reply** above the messages to dictate a message to the open conversation. It
appears as a pinned button on iOS 26 and later and as a row on earlier systems.
The phone's Fastgram passcode lock does not interrupt the CarPlay scene.

Rows show metadata and playback controls rather than message bodies, because
Apple's [CarPlay guide](https://developer.apple.com/download/files/CarPlay-Developer-Guide.pdf)
prohibits displaying message bodies on the car screen. Playback chooses a voice
for each text message from its body and nearby messages, independent of sender
names. Tapping a voice note plays the recording.

The preview and app speech do not require Siri to recognize a contact name. To
use Siri's own message-search flow, activate Siri and try
“Read messages from Dad in Fastgram” or “Read my already-read messages in Fastgram”.
Siri chooses the intent and its parameters; these example phrases still need a
physical-device check. The app now honors read-status, resolved sender/group,
date and text filters instead of forcing every request to unread messages.

Bare “Read my messages” retains the unread-inbox behavior. The dedicated Reply
row uses Apple's native Siri conversation action. Read messages are never made
unread just to force a Siri read flow.

## Search boundaries

- A targeted request without a read-status restriction can include already-read
  received messages. An explicit read or unread restriction is honored.
- Results are limited to ten messages from the latest fifty entries per candidate
  conversation. This is recent-history access, not an unlimited archive search.
- Unscoped history considers the twenty recent main-list conversations. Explicit
  resolved senders/groups can include older or archived conversations too.
- Secret chats and ordinary outgoing messages are excluded. Scheduled reminders
  in Saved Messages retain their existing eligibility.
- Unknown identities or unsupported filters yield no history rather than exposing
  unrelated conversations. Ambiguous names are returned to Siri for disambiguation.
- Notification announcements and “repeat” requests keep their exact-message paths.
- Searching does not change read state. Siri reports playback through the existing
  message-attribute intent. The app lock is checked again before returning results.
- CarPlay replies carry the account, conversation and active scene ID. The scene
  ID allows the reply to work while Fastgram is locked on the phone. A disconnect
  or primary-account change invalidates the pending reply. Existing numeric and
  `tg<id>` conversation IDs remain supported for ordinary Siri requests.
- Notification exclusions apply within the requested conversation.

## Verification

`//Telegram:SiriMessageHistoryTests` compiles the production search helpers without
the unrelated extension entry-point classes. It uses a real Postbox store and
tests read/unread selection, ordering and limits, sender/date/text filtering,
read-marker preservation, invalid identities, secret chats and notification scope.
Its runner uses the installed iPhone Duo / iOS 27.1 simulator.

Validation on 24 November 2026: all eighteen history/contact regression tests and
all eighty-six extension tests passed with no failures. The duplicate Objective-C
runtime name on the default handler was removed; the extension entry point retains
its required `IntentHandler` name. The full device app builds through Xcode MCP.

The development build was installed and launched on a connected iPhone through Xcode
MCP. In the connected CarPlay Simulator, opening a private Cyrillic chat from a
custom folder displayed real Cyrillic message bodies, sender/time, Listen and
the separate Reply with Siri action. This verifies the visible preview; spoken
Siri routing and audible playback still require a direct listening check.

Recipient resolution accepts Fastgram-only names and custom identifiers without
Contacts access. An explicitly selected address-book contact must have a verified
Fastgram mapping. Siri offers disambiguation for multiple Fastgram name matches
when the request supplies a name without a contact identity.

```sh
python3 build-system/Make/Make.py --overrideXcodeVersion \
  --cacheDir ~/telegram-bazel-cache test \
  --configurationPath build-system/fastgram-local-configuration.json \
  --xcodeManagedCodesigning --target //Telegram:SiriMessageHistoryTests
```

Physical checks still need Siri to route the example phrases to Fastgram, resolve
the intended person/group, read only the requested messages, preserve normal
notification announcements and refuse results when the app locks during loading.

## Further Siri improvements

The app already donates outgoing interactions and incoming communication
notifications. Useful follow-up work includes:

1. Donate contact/group vocabulary with stable IDs and pronunciation hints, while
   honoring the existing Siri sharing settings. This helps names absent from the
   system address book.
2. Return attachment files and metadata, including playable voice-note recordings.
3. Return sent message identifiers and add edit/unsend handlers for follow-up
   corrections. Apple's [messaging integration guide](https://developer.apple.com/documentation/sirikit/improving-interactions-between-siri-and-your-messaging-app)
   describes these capabilities.
4. Model contacts, conversations and messages as App Entities with App Intents,
   and associate the visible conversation with on-screen context. Prefer a scoped
   query first; indexing message bodies would need an explicit product/privacy
   decision, account separation and deletion when content is removed or locked.
   Apple's [WWDC26 session](https://developer.apple.com/videos/play/wwdc2026/240/)
   covers entity resolution and context.

The expanded Siri AI developer preview starts with iOS 27.3 beta and requires a
compatible device and supported language. It is separate from the SiriKit change
here, and availability in CarPlay must be tested rather than assumed. See
[Apple's November 3 announcement](https://developer.apple.com/news/?id=gdk2umrf).
