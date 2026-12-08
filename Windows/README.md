# Swirl for Windows

A Windows client for Wired 1.1 servers (Zanka Software RFC 2), written in C#
with Windows Forms on .NET Framework 4.8. It connects to Swirl Server in
`../Server` and to classic Wired 1.x servers, and does everything the Mac
client in `../Client` does.

## What it does

- **Chat**: topic bar, `/me` actions, clickable links, and a user list with
  icons, status, idle users (grey) and admins (red)
- **Private chats**: each one gets its own tab. Start one from a user's
  right-click menu, invite more people, and accept or decline invitations.
- **Private messages**: a conversation per user, with unread counts on the tab.
  The taskbar button flashes when a message arrives while Swirl is in the background.
- **News**: read, post and (with permission) clear
- **Files**: browse with Windows' own file icons and type names, sort by
  column, search, download (folders included) and upload (button, or drag files
  and folders from Explorer). Also new folder, rename (F2), delete (Del), and
  Get Info with comments and folder types.
- **Transfers**: progress bars, queue position, speed and time left.
  Interrupted downloads resume automatically when you download the same file
  again.
- **Administration**: user info, kick and ban, broadcast, and an account
  editor for users, groups and every privilege
- **Bookmarks**: saved servers in a list on the connect screen (double-click to
  connect, right-click to rename, update, reorder or delete) and in a Bookmarks
  menu (Ctrl+1–Ctrl+9 for the first nine). Bookmarks > Add Bookmark for This
  Server (Ctrl+B) saves the server you're on.
- Several servers at once: File > New Connection (Ctrl+N) opens another window,
  and a bookmark picked while connected opens in a new window
- File > Settings for nick, status, icon picture and downloads folder; changes
  apply to open connections immediately
- **Chat font**: pick any installed font and size for chat, private messages
  and news in File > Settings, or use View > Bigger Text (Ctrl++), Smaller
  Text (Ctrl+-) and Actual Size (Ctrl+0)
- **Sounds**: File > Settings > Choose Sounds gives each of these its own
  sound, or none: connected, user joined, user left, chat, private message,
  news posted and transfers finished. Pick one of the sounds that come with
  Windows or a .wav file of your own.

## Building in Visual Studio 2019

1. In the Visual Studio Installer, make sure the **.NET desktop development**
   workload is installed.
2. Open `Swirl.sln`.
3. Press **F5**. `SwirlWin` is the startup project. The first build downloads
   two NuGet packages (the .NET Framework 4.8 reference assemblies and
   Microsoft Edge WebView2), so it needs an internet connection once.

The projects use the classic .NET Framework project format, which Visual
Studio 2019 builds with its own MSBuild. Any .NET SDKs installed on the PC
(even newer ones meant for later Visual Studio versions) don't affect it.

The app ends up in `SwirlWin\bin\Debug\Swirl.exe` (or `Release`). To run it
elsewhere, copy the whole folder: `Swirl.exe`, `Swirl.exe.config`,
`SwirlNet.dll`, the two `Microsoft.Web.WebView2.*.dll` files and the
`runtimes` folder (it holds `WebView2Loader.dll` for each kind of processor).
The `.pdb` and `.xml` files can stay behind. Any Windows 10 or 11 PC already
has .NET Framework 4.8 and the WebView2 runtime that comes with Microsoft Edge;
if one doesn't, the chat says so and links to Microsoft's download.

From a Developer Command Prompt, `msbuild Swirl.sln -restore` builds it too.

Everything is written in C# 7.3, the language version Visual Studio 2019 uses
for .NET Framework projects. The forms are built in code rather than with the
designer, so they open as plain code files.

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
Swirl.sln
SwirlNet/        protocol engine (.NET Framework 4.8 class library, no UI)
  Wire.cs          framing, checksums, paths
  Connection.cs    TLS control and transfer connections (SslStream)
  Session.cs       all session state, commands and events
  Models.cs        users, chats, files, transfers, privileges, accounts
SwirlWin/        the Windows Forms app (.NET Framework 4.8)
  MainForm.cs      window, menus, tabs, connect screen, notifications
  ChatPanel.cs     chat transcript, user list, private messages
  TranscriptView.cs  chat, message and news views (WebView2, for colour emoji)
  SpellTextBox.cs  spell-checking text box (WPF's, hosted)
  FilesPanel.cs    news, files, transfers
  AccountsPanel.cs account editor and the info/settings dialogs
  Sounds.cs        the sounds for events and the dialog to choose them
Tests/SwirlNet.Tests/  integration tests (not in the solution)
```

`WiredSession` raises its events on the UI thread (the window hands it
`BeginInvoke`), so the panels just subscribe and redraw.

## Tests

`Tests/SwirlNet.Tests` logs in to a real server with two clients and checks
chat, private chats, messages, news, info, kick, accounts, uploads and
downloads (folders and resumes too), and search. That's 77 checks. It targets
.NET 8 (it compiles SwirlNet's source directly), which Visual Studio 2019
can't open, so it isn't in the solution. Run it with the .NET 8 SDK or newer:

```
cd Tests\SwirlNet.Tests
dotnet run -- 127.0.0.1:2000 <admin password>
```

Add a proxy address and control folder to run the reconnect tests too. They use
the unreliable proxy from the Mac client's tests, `../Client/Tests/flaky_proxy.py`:

```
python3 ..\..\..\Client\Tests\flaky_proxy.py 3000 127.0.0.1 2000 C:\Temp\proxyctl
dotnet run -- 127.0.0.1:2000 <admin password> 127.0.0.1:3000 C:\Temp\proxyctl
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
- **Colour emoji**: WinForms' RichTextBox draws text with GDI, which can only
  draw emoji in black and white, so the chat, messages and news are shown with
  WebView2 (Edge). Text goes into the page only as text, never as HTML; the page
  loads nothing from the internet, and links open in the default browser (web
  and mail links only). The typing boxes are WPF's, which draws emoji in black
  and white too.
- Wired servers use self-signed certificates, so Swirl doesn't verify them.
  The connection is encrypted but the server's identity isn't checked. TLS
  versions are left to Windows, which covers TLS 1.2 and, where Windows still
  allows it, the TLS 1.0 that classic servers use.
- Bookmarks are kept in `%APPDATA%\Swirl\bookmarks.txt`. Their passwords are
  encrypted with Windows' data protection (DPAPI), so only your Windows account
  on that PC can read them. Copying the file elsewhere keeps the bookmarks but
  not the passwords.
- Wired 1.1 errors don't say which command they belong to, so Swirl matches
  each error to the last command it sent (for example "Upload /x: File or
  Directory Exists").
