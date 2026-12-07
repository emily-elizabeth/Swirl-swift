# Swirl Server

A Wired 1.1 server in Swift for modern macOS. It implements Zanka Software
RFC 2 ("Wired Protocol 1.1"), so classic Wired 1.x clients can connect to it.

- All 48 commands and every server message in the spec: public and private chat,
  private messages, broadcasts, topics, news, user info, kick/ban, file listings,
  search, stat, folder types (uploads / drop boxes), comments, accounts and groups
- Queued downloads and uploads on the transfer port (control port + 1), with
  resumable transfers using the "Wired checksum" (SHA-1 of the first megabyte),
  per-account speed limits and per-client transfer limits
- TLS via SwiftNIO + BoringSSL. A self-signed RSA certificate is generated on
  first run, and TLS 1.0 / AES-SHA suites stay enabled so 2004-era clients work
- Bonjour advertising as `_wired._tcp` on macOS
- Accounts use the same `users` / `groups` text format as the original `wired`
  server, so you can carry existing account files over. One thing is not
  carried over in effect: the folder that wired 1.3 can confine an account or
  a group to. Swirl keeps that field in the files but doesn't apply it, so
  such accounts see all files. The log names them at every start.

## Build and run

Requires Xcode 15 or newer (Swift 5.10+) and macOS 13 or newer.

```sh
cd Server
swift build -c release
.build/release/swirl
```

The first run creates the server root in
`~/Library/Application Support/Swirl` and prints a generated password for the
`admin` account. Log in from any Wired 1.x client to `localhost`, port 2000.

```
swirl [--root <dir>]                          run the server
swirl passwd <user> <password> [--root <dir>] set a password ("" for none)
```

## Server root

| File | Purpose |
| --- | --- |
| `swirl.json` | Settings (see below). Delete a key to get its default back. |
| `users`, `groups` | Accounts, in the original wired colon-separated format. Passwords are SHA-1 hex. |
| `news.json` | News posts. |
| `banner.png` | Optional. Sent in reply to `BANNER`. |
| `certificate.pem`, `private-key.pem` | TLS identity. Replace with your own if you like. |
| `files/` | The shared files. Folder types and comments live in hidden `.wired` folders, in the original server's format, so a files folder can be carried over with them. |

### `swirl.json`

| Key | Default | Meaning |
| --- | --- | --- |
| `name`, `description` | | Shown to clients in 200 Server Information |
| `address` | `"::"` | Listen address (falls back to `0.0.0.0` without IPv6) |
| `port` | `2000` | Control port. Transfers use `port + 1`. |
| `filesDirectory` | `"files"` | Relative to the root, or absolute |
| `minimumTLSVersion` | `"1.0"` | Raise to `"1.2"` if you only use modern clients |
| `allowLegacyCiphers` | `true` | Adds plain-RSA CBC suites for old OpenSSL clients |
| `idleTime` | `600` | Seconds before a user shows as idle |
| `banTime` | `900` | Seconds a ban lasts |
| `newsLimit` | `0` | Max news posts kept (0 = unlimited) |
| `totalDownloads`, `totalUploads` | `10` | Simultaneous transfers server-wide; the rest queue |
| `loginTimeout` | `30` | Seconds a new connection has to log in before it is closed (0 = no limit) |
| `transferTimeout` | `30` | Seconds a transfer may wait for its client: to connect to the transfer port after a 400, to send `TRANSFER`, and to send or take more data (0 = no limit). Stalled transfers are looked for every 10 seconds, and a download counts as moving when the client has taken a whole 64 KiB chunk, so a client slower than about 2 KiB/s is cut off at the default. |
| `showDotFiles` | `false` | List files starting with "." |
| `bonjour` | `true` | Advertise on the local network |

### Default accounts

- **admin**: every privilege and can't be kicked. Its random password is printed on first run.
- **guest**: no password. Can get user info, post news, download, and upload into
  Uploads/Drop Box folders.

Privileges for a user in a group come from the group (RFC 2 §5). Without the
"elevate privileges" privilege, an account editor can't grant privileges they
don't hold: not in the account itself, not by putting it into a group that has
them, not by setting a looser speed or transfer limit than their own, and not by
deleting a group whose members' own accounts hold more. They also can't read
such an account, because the reply contains its password checksum.

## Run it at login (launchd)

Copy the `swirl` binary somewhere permanent, edit the path in
`Support/nf.free.emily-elizabeth.swirl.server.plist`, then:

```sh
cp Support/nf.free.emily-elizabeth.swirl.server.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/nf.free.emily-elizabeth.swirl.server.plist
```

If you set it up when the file was still called `com.swirl.server.plist`,
remove that one first, or launchd runs two servers:

```sh
launchctl unload ~/Library/LaunchAgents/com.swirl.server.plist
rm ~/Library/LaunchAgents/com.swirl.server.plist
```

Logs go to `/tmp/Swirl.log`; change both log paths in the plist to keep them
somewhere else (launchd needs full paths and doesn't expand `~`).

## Behaviour notes

- Partial uploads are kept as `name.WiredTransfer`. A resumed `PUT` continues
  from where it stopped if the partial file is at least 1 MB and its Wired
  checksum matches; otherwise 522 Checksum Mismatch (smaller partials just restart).
- `download-limit` / `upload-limit` cap how many transfers one client may have
  queued or running (523 beyond that); 0 means unlimited. Speeds are bytes/second.
- Drop box contents are invisible without "view drop boxes": listings come back
  empty, the box shows as holding 0 items, search skips them, the file totals
  in 200 Server Information leave them out, and `GET`, `STAT`, `MOVE`,
  `DELETE`, `COMMENT` and `TYPE` answer 520 for a path inside one, whether it
  exists or not. Someone who may upload into a drop box can still learn from
  the replies to `PUT` and `FOLDER` whether a name is taken there.
- `cipher-name` in 308 Client Information reports the TLS version, because
  NIOSSL doesn't expose the negotiated cipher; `cipher-bits` is 0.
- Files and folders can be linked into the files folder with symlinks and are
  then served like any other. Search doesn't look inside linked folders, and
  the file totals in 200 Server Information don't count what is linked. A
  folder type set on a linked folder is stored in the folder it points to. A
  link that leads nowhere shows up as a file that can't be downloaded.
- Folder downloads (`GET` on a folder) return 520. Wired clients walk folders
  themselves and request each file.
- `LISTRECURSIVE`, which the original server's clients send for folder
  transfers, is answered although RFC 2 doesn't have it: the reply is that of
  `LIST` with everything below the folder, down to 20 levels as on the
  original.
- A folder created in an uploads folder or a drop box gets that type too, as
  on the original server.

## Tests

`swift test` runs the unit tests, which need no server.

`Tests/integration_test.py` drives a running server over TLS through checks
covering every command. Run it against a fresh server root with
`"totalDownloads": 1` in `swirl.json`:

```sh
python3 Tests/integration_test.py 127.0.0.1 2000 <admin password>
```

The timeouts are only checked when the test is told what they are. Add
`"loginTimeout": 3, "transferTimeout": 3` to `swirl.json` and pass both numbers:

```sh
python3 Tests/integration_test.py 127.0.0.1 2000 <admin password> 3 3
```

## Code map

| File | Contents |
| --- | --- |
| `Protocol.swift` | Framing (EOT/FS), message codes, date format |
| `Server.swift` | Listeners, sessions, idle tracking, housekeeping |
| `Commands.swift` | One handler per command |
| `Transfers.swift` | Queue, transfer-port handler, streaming, resume |
| `Files.swift` | Path mapping, folder types, comments, listings, search, checksums |
| `Accounts.swift`, `Privileges.swift` | Accounts and the privilege mask |
| `Setup.swift` | First-run setup, certificate generation, TLS config |
| `Bonjour.swift` | `_wired._tcp` advertising (macOS) |
