# Swirl

A native Mac client for Wired 1.1 servers (Zanka Software RFC 2), written in
Swift and SwiftUI. It works with Swirl Server in `../Server` and with classic
Wired 1.x servers.

## What it does

- **Chat**: public chat with topic, `/me` actions, clickable links, and a user
  list showing icons, status, idle and admin users
- **Private chats**: start one from a user's context menu, invite more people,
  and accept or decline invitations
- **Private messages**: a conversation per user, with unread badges
- **News**: read, post and (with permission) clear
- **Files**: browse, sort, search, download (folders included), upload by
  button or drag and drop, new folder, rename, delete, and Get Info with
  comments and folder types
- **Transfers**: queue position, progress, speed and time left. Interrupted
  downloads resume automatically when you download the same file again.
- **Administration**: user info, kick and ban, broadcast, and a full account
  editor for users, groups and every privilege
- **Bookmarks**: saved servers in a list on the connect screen (double-click to
  connect, right-click to rename, update or delete) and in a Bookmarks menu
  (⌘1–⌘9 for the first nine). ⌘D or the ☆ toolbar button bookmarks the server
  you're on. Passwords go in your Keychain.
- Multiple servers at once: each window is its own connection (⌘N); a bookmark
  picked while connected opens in a new window
- Settings (⌘,) for nick, status, icon image, downloads folder and the chat
  font; changes apply to open connections immediately
- **Chat font**: pick the font and size for chat, private messages and news in
  Settings, or use View > Bigger Text (⌘=), Smaller Text (⌘-) and Actual Size (⌘0)
- **Sounds**: Settings > Sounds gives each of these its own sound, or none:
  connected, user joined, user left, chat, private message, news posted and
  transfers finished. The list has the sounds in the system's Sounds folders
  and any you put in `~/Library/Sounds`.

## Build and run

Needs macOS 13 or newer and Xcode 15 or newer.

```sh
cd Client
swift run Swirl                # quick run from the terminal
Scripts/make-app.sh            # or build a proper Swirl.app
open Swirl.app
```

Or open `Package.swift` in Xcode, pick the **Swirl** scheme, and press ⌘R.

To try it against your own server: start `swirl` in `../Server`, then connect
to `localhost` as `admin` with the password it printed (or as `guest` with no
password).

## Chat commands

| Command | Does |
| --- | --- |
| `/me waves` | action message |
| `/topic text` | set the chat topic |
| `/nick name`, `/status text` | change nick or status (saved to Settings) |
| `/broadcast text` | message everyone (needs the privilege) |
| `/clear` | clear the transcript |
| `//text` | send text starting with "/" |

## Layout

```
Sources/SwirlKit/   protocol engine, no UI: builds and tests on any platform
  Wire.swift          framing, checksums, paths
  Connection.swift    TLS control and transfer connections (SwiftNIO + NIOSSL)
  Session.swift       all session state and commands
  Models.swift        users, chats, files, transfers, privileges, accounts
Sources/Swirl/      the SwiftUI app
Tests/SwirlKitTests/ tests, most of them against a live server
```

`WiredSession` holds the whole client state as plain structs and calls
`onChange` on the main queue. The app's `SessionModel` forwards that to SwiftUI,
so views just read `model.session`.

## Tests

The SwirlKit tests log in to a real server, two clients at a time, and check
chat, private chats, messages, news, info, kick, accounts, uploads, recursive
folder downloads, search and resumed downloads:

```sh
SWIRL_TEST_ADDRESS=127.0.0.1:2000 SWIRL_TEST_ADMIN_PASSWORD=<password> swift test
```

Without those variables only the tests that need no server run; the rest are
skipped.

The reconnect tests also need a deliberately unreliable proxy in front of the
server, which they tell to cut or freeze connections:

```sh
python3 Tests/flaky_proxy.py 3000 127.0.0.1 2000 /tmp/proxyctl &
SWIRL_TEST_ADDRESS=127.0.0.1:2000 SWIRL_TEST_ADMIN_PASSWORD=<password> \
SWIRL_TEST_PROXY_ADDRESS=127.0.0.1:3000 SWIRL_TEST_PROXY_CONTROL=/tmp/proxyctl swift test
```

## Notes

- **Staying connected**: routers and firewalls quietly forget idle connections,
  so Swirl sends a `PING` a minute after each `PONG` (PING doesn't reset your
  idle time). If a PING gets no answer within a minute, the connection is
  treated as dead.
- **Reconnecting**: if the connection drops (Wi-Fi blip, sleep, router), the
  window stays on the server with a "reconnecting" banner and retries after 2,
  5, 10, 30 and 60 seconds, then every 2 minutes. **Reconnect Now** and
  **Disconnect** are in the banner. Chat history and private messages are kept;
  private chats end (the server closes them) and running transfers stop (start
  them again to resume). A kick, ban or refused login is never retried.
- Wired servers use self-signed certificates, so Swirl doesn't verify them.
  The connection is encrypted but the server's identity isn't checked.
- Bookmark passwords are stored in the login keychain as "Swirl Wired
  bookmarks" items. A build made with `swift run` isn't signed, so after each
  rebuild macOS may ask once to let Swirl read them; choose Always Allow.
- Wired 1.1 errors don't say which command they belong to. Swirl keeps the
  commands it is still waiting on and reports an error for the oldest of them
  that can cause it (for example "Upload /x: File or Directory Exists"). After
  a command that has no reply of its own it sends a `PING`; the answer to that
  tells it the command went through. This relies on the server answering in
  order, which the original server does.
