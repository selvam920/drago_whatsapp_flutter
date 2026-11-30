## 0.0.1

* initial release.

## 0.0.2

* Windows webview path changes.

## 0.0.3

* Windows webview path changes in inappview.

## 0.0.4

* Removed Windows webview path changes in this package.

## 0.0.6

* Added session directory path

## 0.0.7

* use wpp connect specific version

## 0.0.8

* added clear session method.

## 0.0.9

* fixed clear cache issue.

## 0.1.0

* improve the connectivity.

## 0.1.1

* **Performance**: Implemented "Fast Connect" logic with optimized script injection and module loading.
* **UX**: Complete revamp of the example app with a modern dashboard, live console, and state tracking.
* **Fixes**: Optimized initialization sequence and improved error handling for headless browsers.
* **Docs**: Comprehensive update to README.md and example documentation.

## 0.1.2

* Fix whatsapp connectivity issue

## 0.1.3

* Fix windows sesstion path

## 0.1.4

* skip Qr scan improvement

## 0.1.5

* return proper events. 

## 0.1.6

* improved whatsapp connectivity. 

## 0.1.7

* improved windows file send. 

## 0.1.8

* Ignore continously hit whatsapp when no login.

## 0.1.9

- Bug fix

## 0.2.0

- Migrated with material ui package

## 0.2.1

- Migrated Android AGP

## 0.3.0

- **Breaking:** no global `HttpOverrides` by default (`enableHttpOverrides` is deprecated and `false`); the headless WebView no longer accepts invalid certificates.
- **Breaking:** `WpClientInterface.off(event, [callback])` removes only this client's listener, and `restoreListeners()` was added. Several callbacks may share one event.
- `Message.ack` / `isSent` / `isFailed` and `MessageAck`; `chat.getMessageAck`.
- Groups and channels: `group.list()`, `newsletter.list()`, `WhatsappChatSummary`; send methods accept a full chat id (`@g.us`, `@newsletter`).
- `chat.sendCatalogMessage` for the WhatsApp Business catalog.
- JS arguments are JSON-encoded (quotes, backslashes and lists in messages no longer break the script); phone numbers lose spaces and dashes.
- wa-js pinned to `WppConnect.defaultWppVersion` with fallback to latest; `wppJsContent` to ship the script; `autoTakeover` option.
- `isValidContact` returns the real result; file sends are queued and match only their own message; no file-name caption on images; status images keep their real MIME type.
- Connection wait no longer overlaps checks, and re-injects WPP with the same version/config after its recovery reload.
- Headless and embedded clients share one base class; event streams close on disconnect.

## 0.3.1

- Fix "No LID for user": sends to a phone number resolve it first (`contact.queryWidExists`), which looks up and caches its LID; a number without WhatsApp now fails with "Not on WhatsApp: <number>". Groups and channels pass through.
- `chat.getChats` and `group.getAllGroups` return plain maps (`id`, `name`, `isGroup`, ...) instead of null.

## 0.3.2

- New login: the QR goes as soon as the phone scans it. The scan is detected on the page itself (WhatsApp Web reloads right after it), `ConnectionEvent.authenticated` is sent then, the QR loop stops, and the QR timeout no longer fires once scanned. The chats get their own wait (240 s for a new link).
- wa-js is injected again whenever the page reloaded (`WppConnect.ensureInjected`); "Authentication lost" only after the page is really back on the QR.
- The link watchdog reports `disconnected` when the WebView died or stops answering, and `connected` when it answers again; page checks have time limits.

## 0.3.3

- The QR shows as soon as WhatsApp Web draws it: it is read straight from the page while wa-js is still being injected and started (`EarlyQrWatcher`), never on a `skipQrScan` start. The scan wait then carries on with that code.
- Less fixed waiting before the QR: no 1 s pause after injecting wa-js, readiness checked every 250 ms, a 150 ms settle instead of 500 ms, the QR looked for every 400 ms until the first one, and `getQrCode` checks for the canvas every 250 ms instead of sleeping 5 s on Windows.

## 0.3.4

* Android: `DragoWhatsappFlutter.setProxy` sends WhatsApp Web through a proxy (with Basic proxy auth) -- for an app bound to a Wi-Fi without internet while mobile data has it.
* A linked computer starts faster: once wa-js reports the chat screen loaded, the start is done (no 10 s wait for the sync); chat-screen checks every 400 ms instead of every second; no 200 ms pause before them. A new login keeps its full wait.

## 0.3.5

* A page that stops answering can no longer hang every send: plain evaluations time out after 30 s (wa-js injection 90 s), and the shared re-injection carries its own time limit.
* One check before a send (wa-js ready and configured, linked, online) instead of two or three. A send while WhatsApp is offline is refused before it is queued (`clientNotConnected`), so the app retries once instead of WhatsApp sending it late and the app sending it again.
* A bridge error during a send (page reloading, renderer gone) is a `timeout` ("may still arrive"), not a failure to resend.
* File sends: success only once WhatsApp's server has the file (ack 1+) or the send itself says so -- no longer on the first sight of the uploading message; an unconfirmed file is a `timeout`. The answer comes straight back over the bridge (polls of 250 ms in the page, none fixed), and a page that reloaded mid-send fails within seconds instead of 130 s. The file is encoded chunk by chunk from the bytes (no whole-file base64 copy). Success without a found message keeps WhatsApp's id when it gave one.
* Contact cards, locations, polls, forwards and catalog sends re-inject wa-js first, answer in plain fields and time out instead of hanging.
* wa-js configuration runs in one evaluation ending with `__dragoConfigured`; the readiness check needs it. A resolve that failed for want of a connection says "offline", not "Not on WhatsApp".
* A repeated `logout` or `connected` event is dropped; listeners are registered once each even after a half-failed attempt; the link check backs off (up to ~5 min) on a page that keeps not answering.

## 0.3.6

* `sendFileMessage(videoAsGif: true)` sends a video as WhatsApp sends a GIF: it plays by itself in the chat, in a loop, with no sound. WhatsApp has no GIF message of its own (a `.gif` file goes as a still picture), so pass a short MP4 with `fileType: WhatsappFileType.video`. Ignored for anything that is not a video. Works for chats, groups and channels.
