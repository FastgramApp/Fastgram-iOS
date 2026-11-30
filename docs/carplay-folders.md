# CarPlay chat folders

## Scope and implementation plan

1. Use the current account's existing Telegram folders. Reuse the phone's filtered
   chat-list source so folder rules, pinned order, archive membership and cold-cache
   loading behave consistently. Folder creation and editing stay on the phone.
2. Show folders in a native CarPlay tab bar above the conversation list. Respect
   CarPlay's runtime tab limit and provide a Folders picker for overflow. Keep
   All Chats accessible, and preserve selection by folder ID when folders change.
3. Observe folder edits and account eligibility. Keep the phone's folder order
   and account limits. Reuse the existing Siri conversation rows, unread indicators
   and mute indicators; exclude secret chats.
4. Subscribe only to the displayed chat list. Cancel old subscriptions and reject
   queued updates after switching accounts, backgrounding or disconnecting.
   Clear names from every retained CarPlay template at those boundaries.
5. Test folder layout and selection independently of account data, build the full
   app, then check navigation and privacy with an actual CarPlay connection.

Apple's [tab bar template documentation](https://developer.apple.com/documentation/carplay/cptabbartemplate)
describes native tab navigation; its
[maximum tab count](https://developer.apple.com/documentation/carplay/cptabbartemplate/maximumtabcount)
depends on the app's entitlements and must be checked at runtime.

On iOS 15–16, where CarPlay cannot restore a selected tab programmatically,
the selected chat list uses a Folders button in its navigation bar. iOS 17 and
later use tabs, preserving selection by ID across synchronized folder changes.

## Automated verification

The Foundation-only layout helper is compiled both into TelegramUI and into a
small macOS test target. Run it with:

```sh
./build-input/bazel-9.2.0-darwin-arm64 test \
  //submodules/TelegramUI:CarPlayFolderLayoutTests --test_output=errors
```

These tests cover tab capacity, overflow reachability and selection reconciliation.
Folder membership is supplied by `ChatListUI.chatListViewForLocation`, rather than
reimplemented in CarPlay.

Validation on 22 November 2026: all seven layout tests passed, and the full
device app built successfully through Xcode MCP with Xcode 27.1. Independent
review covered subscription cancellation, stale navigation callbacks, selection
restoration and privacy cleanup. The CarPlay visual checklist remains unverified:
the iPhone was connected over the local network, and Xcode's launch attempt was
blocked by the phone's passcode lock.

## CarPlay verification checklist

Use a development build with CarPlay Communication signing enabled and an
unlocked iPhone connected by USB to Device Hub's CarPlay Simulator. A successful
build or phone launch alone does not verify the car interface.

| Scenario | Expected result |
| --- | --- |
| No custom folders | The normal conversation list remains usable. |
| Several folders | Tabs appear above the list in account order; selecting one loads that folder. |
| More folders than available tabs | The Folders picker reaches every remaining folder. |
| Empty folder | An empty-folder state appears, with navigation still available. |
| Folder pins and archive rules | Results and ordering agree with the same folder on the phone. |
| Chat outside the first page of All Chats | It appears when its folder is selected. |
| Rename or reorder the selected folder | The new title/order appears; selection follows the folder ID. |
| Delete the selected folder | Selection returns to All Chats. |
| Change folder rules | The selected list updates without reopening CarPlay. |
| New message, read or mute change | The displayed list updates its unread/mute indicators. |
| Fastgram passcode locks on the phone | CarPlay chat browsing and playback continue. A reply started from the live CarPlay screen stays available. |
| CarPlay backgrounds, the account logs out, or the account switches | Old chat names and folder titles disappear, including from overflow screens. |
| Disconnect and reconnect | Subscriptions are recreated for the active account. |
| Select a conversation | Recent messages open with spoken playback and a separate Siri reply action. |

Do not send messages or place calls during verification without the user's
explicit instruction.
