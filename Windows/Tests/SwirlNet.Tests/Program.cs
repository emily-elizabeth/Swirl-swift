using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using Swirl.Core;

namespace Swirl.Tests
{
    /// <summary>A single-threaded queue standing in for the WinForms UI thread.</summary>
    sealed class SerialQueue
    {
        private readonly BlockingCollection<Action> work = new BlockingCollection<Action>();
        public SerialQueue()
        {
            new Thread(() => { foreach (var a in work.GetConsumingEnumerable()) a(); }) { IsBackground = true }.Start();
        }
        public void Post(Action a) => work.Add(a);
        public T Sync<T>(Func<T> f)
        {
            T result = default(T);
            using (var done = new ManualResetEventSlim())
            {
                work.Add(() => { result = f(); done.Set(); });
                done.Wait();
            }
            return result;
        }
        public void Sync(Action a) => Sync(() => { a(); return 0; });
    }

    sealed class Client
    {
        public readonly SerialQueue Queue = new SerialQueue();
        public readonly WiredSession Session;
        public readonly List<SessionNotification> Notifications = new List<SessionNotification>();

        public Client(string nick, string downloads)
        {
            Session = new WiredSession(nick, "testing", null, downloads, Queue.Post);
            Session.Notification += n => Notifications.Add(n);
        }

        public T Get<T>(Func<WiredSession, T> f) => Queue.Sync(() => f(Session));
        public void Do(Action<WiredSession> f) => Queue.Sync(() => f(Session));

        public bool Eventually(Func<WiredSession, bool> condition, int timeoutMs = 8000)
        {
            var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (DateTime.UtcNow < deadline)
            {
                if (Get(condition)) return true;
                Thread.Sleep(50);
            }
            return false;
        }

        public Tuple<bool, string> Login(string address, string login, string password)
        {
            Tuple<bool, string> result = null;
            using (var done = new ManualResetEventSlim())
            {
                Queue.Post(() => Session.Connect(address, login, password, (ok, error) => { result = Tuple.Create(ok, error); done.Set(); }));
                if (!done.Wait(20000)) return Tuple.Create(false, "timed out");
            }
            return result;
        }
    }

    static class Program
    {
        static int failures;
        static string address, adminPassword, temp, proxy, control;
        static readonly List<Client> clients = new List<Client>();

        static void Check(bool condition, string label)
        {
            Console.WriteLine((condition ? "  ok   " : "  FAIL ") + label);
            if (!condition) failures++;
        }

        static Client Make(string nick)
        {
            var c = new Client(nick, Path.Combine(temp, "downloads-" + nick));
            clients.Add(c);
            return c;
        }

        static Client Connected(string nick, bool admin)
        {
            var c = Make(nick);
            var r = c.Login(address, admin ? "admin" : "guest", admin ? adminPassword : "");
            Check(r.Item1, nick + " logs in" + (r.Item1 ? "" : ": " + r.Item2));
            c.Eventually(s => s.Users.Count > 0);
            return c;
        }

        static void DisconnectAll()
        {
            foreach (var c in clients) c.Do(s => s.Disconnect());
            clients.Clear();
        }

        static byte[] RandomBytes(int n)
        {
            var b = new byte[n];
            new Random(n).NextBytes(b);
            return b;
        }

        static int Main(string[] args)
        {
            if (args.Length < 2)
            {
                Console.WriteLine("Usage: SwirlNet.Tests <host:port> <admin password> [<proxy host:port> <proxy control dir>]");
                return 2;
            }
            address = args[0];
            adminPassword = args[1];
            temp = Path.Combine(Path.GetTempPath(), "swirlnet-tests-" + Guid.NewGuid().ToString("N").Substring(0, 8));
            Directory.CreateDirectory(temp);

            try
            {
                Run("Address parsing", AddressParsing);
                Run("News order", NewsOrder);
                Run("Item paths", ItemPaths);
                Run("Login", Login);
                Run("Chat", Chat);
                Run("Private chat", PrivateChat);
                Run("News", News);
                Run("Files and transfers", Files);
                Run("Resumed download", ResumeDownload);
                Run("Accounts", Accounts);
                Run("Kick", Kick);
                if (args.Length >= 4)
                {
                    proxy = args[2];
                    control = args[3];
                    Run("Keepalive", Keepalive);
                    Run("Reconnect after drop", ReconnectAfterDrop);
                    Run("Silent connection", SilentConnection);
                    Run("Disconnect / Reconnect Now", DisconnectAndReconnectNow);
                    Run("No reconnect after kick", NoReconnectAfterKick);
                    Run("Refused login stops reconnecting", RefusedLoginStops);
                }
                else Console.WriteLine("(Reconnect tests skipped: pass <proxy host:port> <proxy control dir> too.)");
            }
            finally
            {
                try { Directory.Delete(temp, true); } catch { }
            }
            Console.WriteLine();
            Console.WriteLine(failures == 0 ? "All checks passed" : failures + " check(s) FAILED");
            return failures == 0 ? 0 : 1;
        }

        static void Run(string name, Action test)
        {
            Console.WriteLine(name);
            try { test(); }
            catch (Exception e) { Check(false, "threw " + e); }
            finally { DisconnectAll(); }
        }

        static void AddressParsing()
        {
            Check(WiredSession.ParseAddress("example.com").Equals(Tuple.Create("example.com", 2000)), "bare host gets port 2000");
            Check(WiredSession.ParseAddress("example.com:2010").Equals(Tuple.Create("example.com", 2010)), "host:port");
            Check(WiredSession.ParseAddress("wired://example.com:2010/").Equals(Tuple.Create("example.com", 2010)), "wired:// URL");
            Check(WiredSession.ParseAddress("[::1]:2001").Equals(Tuple.Create("::1", 2001)), "bracketed IPv6");
        }

        static void NewsOrder()
        {
            Func<int?, string, NewsPost> post = (second, text) => new NewsPost
            {
                Nick = "n",
                Date = second == null ? (DateTime?)null : new DateTime(2004, 8, 1, 12, 0, second.Value),
                Text = text
            };
            Func<List<NewsPost>, string> order = posts => string.Join("", WiredSession.Chronological(posts).Select(p => p.Text));
            Check(order(new List<NewsPost> { post(1, "a"), post(2, "b"), post(3, "c") }) == "abc", "an oldest-first reply is kept");
            Check(order(new List<NewsPost> { post(3, "c"), post(2, "b"), post(1, "a") }) == "abc", "a newest-first reply is reversed");
            Check(order(new List<NewsPost> { post(5, "c"), post(5, "b"), post(5, "a") }) == "abc", "posts in one second are taken as newest first");
            Check(order(new List<NewsPost> { post(null, "b"), post(1, "a") }) == "ab", "a reply with a missing date is taken as newest first");
            Check(order(new List<NewsPost>()) == "", "an empty reply stays empty");
        }

        static void ItemPaths()
        {
            Check(WiredPath.IsItemPath("/a/b.txt"), "an ordinary path is an item path");
            Check(!WiredPath.IsItemPath("/"), "the root is not an item path");
            Check(!WiredPath.IsItemPath("/a/../b"), "a path with .. is refused");
            Check(!WiredPath.IsItemPath("/a/."), "a path with . is refused");
            Check(!WiredPath.IsItemPath("/a/.. "), "a name of dots and spaces is refused");
            Check(!WiredPath.IsItemPath("/a/b\0c"), "a path with a NUL is refused");
            Check(WiredPath.IsItemPath("/a/..b"), "a name that only starts with dots is fine");
            Check(WiredPath.IsItemPath("/a/b."), "and so is one that ends with a dot");
            Check(!WiredPath.IsItemPath(""), "an empty path is refused");
            Check(!WiredPath.IsItemPath("//"), "a path of slashes only is refused");
            Check(!WiredPath.IsItemPath("/a/..."), "a name of three dots is refused");
            Check(!WiredPath.IsItemPath("/a/ "), "a name of one space is refused");
        }

        static void Login()
        {
            var bad = Make("Bad");
            var r = bad.Login(address, "admin", "definitely wrong");
            Check(!r.Item1 && r.Item2.Contains("Login failed"), "wrong password fails with a clear message");
            Check(bad.Get(s => s.Status) == ConnectionStatus.Failed, "status is Failed");

            var refused = Make("Nobody");
            r = refused.Login("127.0.0.1:1", "", "");
            Check(!r.Item1 && r.Item2.StartsWith("Couldn't connect"), "refused connection fails cleanly");

            var admin = Connected("Admin", true);
            Check(admin.Get(s => s.ServerInfo?.ProtocolVersion) == "1.1", "server info received");
            Check(admin.Get(s => s.Me?.Nick) == "Admin" && admin.Get(s => s.Me?.Status) == "testing", "own user has nick and status");
            Check(admin.Eventually(s => s.Privileges.Has(PrivilegeKey.KickUsers)), "privileges received");
        }

        static void Chat()
        {
            var admin = Connected("Admin", true);
            var guest = Connected("Guest", false);
            uint guestId = guest.Get(s => s.MyId), adminId = admin.Get(s => s.MyId);
            Check(admin.Eventually(s => s.Users.Any(u => u.Nick == "Guest")), "admin sees guest join");
            Check(admin.Get(s => s.Notifications().Any(n => n.Kind == NotificationKind.UserJoined && n.Nick == "Guest" && n.Chat == Wired.PublicChat)),
                  "a user joining is a notification");
            Check(guest.Get(s => s.Notifications().Any(n => n.Kind == NotificationKind.Connected)), "logging in is a notification");

            var lines = new List<string>();
            guest.Do(s => s.ChatLineAdded += (room, line) => lines.Add(line.Kind + ":" + line.Nick + ":" + line.Text));
            admin.Do(s => s.Say("hello\r\nsecond line"));
            Check(guest.Eventually(s => lines.Contains("Say:Admin:hello") && lines.Contains("Say:Admin:second line")),
                  "multi-line chat arrives as separate lines (raised through ChatLineAdded)");
            Check(guest.Get(s => s.Notifications().Any(n => n.Kind == NotificationKind.Chat && n.Nick == "Admin" && n.Text == "hello")),
                  "what others say is a notification");
            Check(admin.Eventually(s => s.PublicRoom.Lines.Any(l => l.Text == "second line")) &&
                  !admin.Get(s => s.Notifications().Any(n => n.Kind == NotificationKind.Chat)), "what I say myself is not");

            guest.Do(s => s.Action("waves"));
            Check(admin.Eventually(s => s.PublicRoom.Lines.Any(l => l.Kind == ChatLineKind.Action && l.Text == "waves" && l.UserId == guestId)), "action message");

            guest.Do(s => s.SetNick("Guesty"));
            Check(admin.Eventually(s => s.User(guestId)?.Nick == "Guesty"), "nick change seen");
            Check(admin.Eventually(s => s.PublicRoom.Lines.Any(l => l.Text == "Guest is now known as Guesty.")), "nick change announced");
            guest.Do(s => s.SetStatus("busy"));
            Check(admin.Eventually(s => s.User(guestId)?.Status == "busy"), "status change seen");

            admin.Do(s => s.SetTopic("Welcome"));
            Check(guest.Eventually(s => s.PublicRoom.Topic?.Text == "Welcome"), "topic");

            admin.Do(s => s.SendPrivateMessage("psst", guestId));
            Check(guest.Eventually(s => s.Conversations.FirstOrDefault()?.Messages.FirstOrDefault()?.Text == "psst"), "private message arrives");
            Check(guest.Get(s => s.Conversations[0].UserId == adminId && s.Conversations[0].Unread == 1), "conversation has sender and unread count");
            Check(guest.Get(s => s.Notifications().Any(n => n.Kind == NotificationKind.PrivateMessage && n.Text == "psst")), "private message notification");

            admin.Do(s => s.Broadcast("attention"));
            Check(guest.Eventually(s => s.Notifications().Any(n => n.Kind == NotificationKind.Broadcast && n.Text == "attention")), "broadcast notification");
            guest.Do(s => s.Broadcast("nope"));
            Check(guest.Eventually(s => s.Notifications().Any(n => n.Kind == NotificationKind.Error && n.Text == "Broadcast: Permission Denied")),
                  "errors name the command that failed");

            UserInfo info = null;
            guest.Do(s => s.GetInfo(adminId, i => info = i));
            Check(guest.Eventually(s => info != null), "get info");
            Check(info != null && info.Nick == "Admin" && info.ClientVersion.StartsWith("Swirl for Windows/1.0"), "info has nick and client version");
        }

        static IEnumerable<SessionNotification> Notifications(this WiredSession s)
        {
            return clients.First(c => c.Session == s).Notifications;
        }

        static void PrivateChat()
        {
            var admin = Connected("Admin", true);
            var guest = Connected("Guest", false);
            uint guestId = guest.Get(s => s.MyId);
            admin.Eventually(s => s.User(guestId) != null);

            admin.Do(s => s.StartPrivateChat(guestId));
            Check(guest.Eventually(s => s.Invitations.Count == 1), "invitation arrives");
            guest.Do(s => s.Accept(s.Invitations[0]));
            Check(admin.Eventually(s => s.PrivateRooms.FirstOrDefault()?.Users.Count == 2), "admin's private chat has 2 users");
            Check(guest.Eventually(s => s.PrivateRooms.FirstOrDefault()?.Users.Count == 2), "guest's private chat has 2 users");

            uint roomId = admin.Get(s => s.PrivateRooms.First().Id);
            admin.Do(s => s.SetTopic("secret", roomId));
            admin.Do(s => s.Say("just us", roomId));
            Check(guest.Eventually(s => s.Rooms[roomId].Lines.Any(l => l.Text == "just us")), "private chat message");
            Check(guest.Get(s => !s.PublicRoom.Lines.Any(l => l.Text == "just us")), "not in public chat");
            Check(guest.Eventually(s => s.Rooms[roomId].Topic?.Text == "secret"), "private topic");

            guest.Do(s => s.Leave(roomId));
            Check(admin.Eventually(s => s.Rooms[roomId].Users.Count == 1), "leave seen");

            admin.Do(s => s.StartPrivateChat(guestId));
            Check(guest.Eventually(s => s.Invitations.Count == 1), "second invitation");
            guest.Do(s => s.Decline(s.Invitations[0]));
            Check(admin.Eventually(s => s.PrivateRooms.Any(r => r.Lines.Any(l => l.Text == "Guest declined the invitation."))), "decline seen");
        }

        static void News()
        {
            var admin = Connected("Admin", true);
            var guest = Connected("Guest", false);
            var marker = "news " + Guid.NewGuid();
            guest.Do(s => s.PostNews(marker));
            Check(admin.Eventually(s => s.News.LastOrDefault()?.Text == marker && s.News.Last().Nick == "Guest"), "posted news arrives");
            Check(admin.Get(s => s.Notifications().Any(n => n.Kind == NotificationKind.NewsPosted && n.Nick == "Guest" && n.Text == marker)),
                  "a new post is a notification");
            // The reloaded list holds new objects, so its last post is another one.
            var announced = admin.Get(s => s.News.LastOrDefault());
            admin.Do(s => s.ReloadNews());
            Check(admin.Eventually(s => s.News.LastOrDefault() != announced && s.News.LastOrDefault()?.Text == marker && s.News.Last().Date != null),
                  "reloaded news has it with a date");
        }

        static void Files()
        {
            var guest = Connected("Guest", false);
            var folder = "/Uploads/test-" + Guid.NewGuid().ToString("N").Substring(0, 8);

            guest.Do(s => s.List("/"));
            Check(guest.Eventually(s => s.Listings.ContainsKey("/") && !s.Listings["/"].Loading &&
                                        s.Listings["/"].Items.Any(i => i.Path == "/Uploads" && i.Kind == FileKind.Uploads)), "list / shows Uploads");
            guest.Do(s => s.CreateFolder(folder));
            Check(guest.Eventually(s => s.Listings.ContainsKey("/Uploads") && s.Listings["/Uploads"].Items.Any(i => i.Path == folder)), "create folder");

            var content = RandomBytes(2500000);
            var local = Path.Combine(temp, "payload.bin");
            File.WriteAllBytes(local, content);
            var bundle = Path.Combine(temp, "Bundle");
            Directory.CreateDirectory(Path.Combine(bundle, "Inner"));
            File.WriteAllText(Path.Combine(bundle, "a.txt"), "a");
            File.WriteAllText(Path.Combine(bundle, "Inner", "b.txt"), "bb");

            guest.Do(s => { s.Upload(local, folder); s.Upload(bundle, folder); });
            Check(guest.Eventually(s => s.Transfers.Count == 3 && s.Transfers.All(t => t.State == TransferState.Finished), 20000),
                  "file and folder uploads finish: " + string.Join(", ", guest.Get(s => s.Transfers.Select(t => t.State + " " + t.Error))));

            RemoteFileInfo info = null;
            guest.Do(s => s.Stat(folder + "/payload.bin", (i, e) => info = i));
            Check(guest.Eventually(s => info != null), "stat");
            Check(info != null && info.Size == content.Length && info.Checksum == Wired.Checksum(local), "uploaded size and checksum match");

            var fileItem = guest.Get(s => s.Listings[folder].Items.FirstOrDefault(i => i.Name == "payload.bin"));
            Check(fileItem != null, "listing refreshed after upload");
            guest.Do(s => { s.ClearFinishedTransfers(); s.Download(fileItem); });
            Check(guest.Eventually(s => s.Transfers.FirstOrDefault()?.State == TransferState.Finished, 20000), "download finishes");
            var downloaded = guest.Get(s => s.Transfers[0].LocalPath);
            Check(File.ReadAllBytes(downloaded).SequenceEqual(content), "downloaded bytes match");
            Check(!File.Exists(downloaded + Wired.PartialSuffix), "partial file renamed away");

            guest.Do(s => { s.ClearFinishedTransfers(); s.Download(fileItem); });
            Check(guest.Eventually(s => s.Transfers.FirstOrDefault()?.State == TransferState.Finished, 20000), "second download finishes");
            Check(Path.GetFileName(guest.Get(s => s.Transfers[0].LocalPath)) == "payload 2.bin", "second download gets a new name");

            var bundleItem = guest.Get(s => s.Listings[folder].Items.FirstOrDefault(i => i.Name == "Bundle"));
            guest.Do(s => { s.ClearFinishedTransfers(); s.Download(bundleItem); });
            Check(guest.Eventually(s => s.Transfers.Count == 2 && s.Transfers.All(t => t.State == TransferState.Finished), 20000), "folder download finishes");
            var root = Path.Combine(guest.Get(s => s.DownloadsFolder), "Bundle");
            Check(File.Exists(Path.Combine(root, "Inner", "b.txt")) && File.ReadAllText(Path.Combine(root, "Inner", "b.txt")) == "bb", "folder downloaded recursively");

            guest.Do(s => s.Search("payload"));
            Check(guest.Eventually(s => s.SearchResults != null && s.SearchResults.Any(i => i.Path == folder + "/payload.bin")), "search");

            guest.Do(s => { s.ClearFinishedTransfers(); s.Upload(local, folder); });
            Check(guest.Eventually(s => s.Transfers.FirstOrDefault()?.State == TransferState.Failed &&
                                        s.Transfers[0].Error == "File or Directory Exists"), "upload onto existing file fails with the right error");

            // Cancelling a running download keeps the partial file for later.
            var big = RandomBytes(8000000);
            var bigLocal = Path.Combine(temp, "big.bin");
            File.WriteAllBytes(bigLocal, big);
            guest.Do(s => { s.ClearFinishedTransfers(); s.Upload(bigLocal, folder); });
            Check(guest.Eventually(s => s.Transfers.FirstOrDefault()?.State == TransferState.Finished, 30000), "8 MB upload");
        }

        static void ResumeDownload()
        {
            var admin = Connected("Admin", true);
            var content = RandomBytes(3000000);
            var name = "resume-" + Guid.NewGuid().ToString("N").Substring(0, 8) + ".bin";
            var local = Path.Combine(temp, name);
            File.WriteAllBytes(local, content);
            admin.Do(s => s.Upload(local, "/Uploads"));
            Check(admin.Eventually(s => s.Transfers.FirstOrDefault()?.State == TransferState.Finished, 20000), "upload for resume test");

            var downloads = admin.Get(s => s.DownloadsFolder);
            Directory.CreateDirectory(downloads);
            File.WriteAllBytes(Path.Combine(downloads, name + Wired.PartialSuffix), content.Take(1500000).ToArray());

            admin.Do(s => { s.ClearFinishedTransfers(); s.List("/Uploads"); });
            Check(admin.Eventually(s => s.Listings.ContainsKey("/Uploads") && s.Listings["/Uploads"].Items.Any(i => i.Name == name)), "file listed");
            var item = admin.Get(s => s.Listings["/Uploads"].Items.First(i => i.Name == name));
            admin.Do(s => s.Download(item));
            Check(admin.Eventually(s => s.Transfers.FirstOrDefault()?.State == TransferState.Finished, 20000), "resumed download finishes");
            Check(admin.Get(s => s.Transfers[0].Offset) == 1500000, "download resumed from the partial file");
            Check(File.ReadAllBytes(Path.Combine(downloads, name)).SequenceEqual(content), "resumed content intact");
            admin.Do(s => s.Delete("/Uploads/" + name));
        }

        static void Accounts()
        {
            var admin = Connected("Admin", true);
            var name = "user" + Guid.NewGuid().ToString("N").Substring(0, 6);
            admin.Do(s => s.ReloadAccounts());
            Check(admin.Eventually(s => s.UserAccounts.Contains("admin") && s.UserAccounts.Contains("guest")), "account list");

            var p = new Privileges();
            p[PrivilegeKey.Download] = 1;
            p[PrivilegeKey.DownloadSpeed] = 5000;
            admin.Do(s => s.SaveAccount(new AccountSpec { Name = name, Privileges = p }, true, "pw"));
            Check(admin.Eventually(s => s.UserAccounts.Contains(name)), "account created");

            AccountSpec spec = null;
            admin.Do(s => s.ReadAccount(name, false, (a, e) => spec = a));
            Check(admin.Eventually(s => spec != null), "account read");
            Check(spec != null && spec.Password == Wired.Sha1Hex("pw") && spec.Privileges[PrivilegeKey.DownloadSpeed] == 5000, "account fields round-trip");

            var user = Make("NewUser");
            Check(user.Login(address, name, "pw").Item1, "new account can log in");

            string failure = null;
            admin.Do(s => s.ReadAccount("no-such-user", false, (a, e) => failure = e));
            Check(admin.Eventually(s => failure != null), "reading a missing account fails: " + failure);

            admin.Do(s => s.DeleteAccount(name, false));
            Check(admin.Eventually(s => !s.UserAccounts.Contains(name)), "account deleted");
        }

        // MARK: Keepalive and reconnect (through Tests/flaky_proxy.py)

        static Client Fast(string nick)
        {
            var c = Make(nick);
            c.Do(s =>
            {
                s.KeepaliveInterval = TimeSpan.FromSeconds(1);   // PING 1 s after each PONG; dead if no PONG within 1 s
                s.ReconnectDelays = new[] { 0.5, 1.0 };
                s.LoginTimeout = TimeSpan.FromSeconds(2);
            });
            return c;
        }

        static void Drop() => File.WriteAllText(Path.Combine(control, "drop"), "");
        static void Freeze(bool on)
        {
            var f = Path.Combine(control, "freeze");
            if (on) File.WriteAllText(f, ""); else if (File.Exists(f)) File.Delete(f);
        }

        static void Keepalive()
        {
            var c = Fast("Pinger");
            Check(c.Login(proxy, "guest", "").Item1, "logs in through the proxy");
            Thread.Sleep(4000);
            Check(c.Get(s => s.Status) == ConnectionStatus.Connected, "idle with 1 s keepalive: several PING/PONG rounds, still connected");
        }

        static void ReconnectAfterDrop()
        {
            var admin = Connected("Admin", true);
            var guest = Fast("Guest");
            Check(guest.Login(proxy, "guest", "").Item1, "guest logs in through the proxy");
            uint guestId = guest.Get(s => s.MyId);
            admin.Eventually(s => s.User(guestId) != null);
            admin.Do(s => s.SetTopic("Reconnect test topic"));
            guest.Eventually(s => s.PublicRoom.Topic != null && s.PublicRoom.Topic.Text == "Reconnect test topic");
            guest.Do(s => s.Say("before the drop"));
            guest.Eventually(s => s.PublicRoom.Lines.Any(l => l.Text == "before the drop"));
            admin.Do(s => s.SendPrivateMessage("hello guest", guestId));
            guest.Eventually(s => s.Conversations.Count > 0);

            Drop();
            Check(guest.Eventually(s => s.IsReconnecting), "notices the drop");
            Check(guest.Get(s => s.IsOnline), "still shows the server while reconnecting");
            Check(guest.Eventually(s => s.Status == ConnectionStatus.Connected), "reconnects by itself");
            var lines = guest.Get(s => s.PublicRoom.Lines.Select(l => l.Text).ToList());
            Check(lines.Contains("before the drop"), "chat history kept");
            Check(lines.Any(l => l.StartsWith("Connection lost")) && lines.Contains("Reconnected."), "lost / reconnected lines");
            Check(guest.Get(s => s.Conversations[0].Messages[0].Text) == "hello guest", "private messages kept");
            Check(!guest.Notifications.Any(n => n.Kind == NotificationKind.Disconnected), "no Disconnected alert for a recovered drop");
            Check(!lines.Skip(lines.LastIndexOf("Reconnected.")).Any(l => l.Contains("changed the topic")), "the re-sent topic isn't announced as a change");
            uint newId = guest.Get(s => s.MyId);
            Check(guest.Eventually(s => s.Users.Any(u => u.Id == newId)), "user list reloaded");
            Check(admin.Eventually(s => s.User(newId)?.Nick == "Guest"), "others see it rejoin");
            guest.Do(s => s.Say("after the drop"));
            Check(admin.Eventually(s => s.PublicRoom.Lines.Any(l => l.Text == "after the drop")), "chat works again");
        }

        static void SilentConnection()
        {
            var c = Fast("Silent");
            Check(c.Login(proxy, "guest", "").Item1, "logs in");
            Freeze(true);
            try
            {
                Check(c.Eventually(s => s.IsReconnecting, 8000), "silent connection detected by the keepalive");
                Check(c.Get(s => s.PublicRoom.Lines.Any(l => l.Text.Contains("stopped responding"))), "says why");
                Thread.Sleep(3000);
                Check(c.Get(s => s.IsReconnecting && s.ReconnectAttempt > 1), "attempts that hang time out and are retried");
            }
            finally { Freeze(false); }
            Check(c.Eventually(s => s.Status == ConnectionStatus.Connected, 12000), "recovers once the network is back");
        }

        static void DisconnectAndReconnectNow()
        {
            var c = Fast("Quitter");
            c.Do(s => s.ReconnectDelays = new[] { 60.0 });
            Check(c.Login(proxy, "guest", "").Item1, "logs in");
            Drop();
            Check(c.Eventually(s => s.IsReconnecting), "reconnecting");
            Check(c.Get(s => s.NextReconnect.HasValue && s.NextReconnect.Value > DateTime.Now.AddSeconds(30)), "next attempt is 60 s away");
            c.Do(s => s.ReconnectNow());
            Check(c.Eventually(s => s.Status == ConnectionStatus.Connected, 5000), "Reconnect Now skips the wait");
            Drop();
            Check(c.Eventually(s => s.IsReconnecting), "reconnecting again");
            c.Do(s => s.Disconnect());
            Thread.Sleep(1000);
            Check(c.Get(s => s.Status) == ConnectionStatus.Disconnected, "Disconnect stops reconnecting");
        }

        static void NoReconnectAfterKick()
        {
            var admin = Connected("Admin", true);
            var guest = Fast("Kicked");
            Check(guest.Login(proxy, "guest", "").Item1, "logs in");
            uint id = guest.Get(s => s.MyId);
            admin.Eventually(s => s.User(id) != null);
            admin.Do(s => s.Kick(id, "bye"));
            Check(guest.Eventually(s => s.Status == ConnectionStatus.Disconnected), "kicked");
            Thread.Sleep(2000);
            Check(guest.Get(s => s.Status) == ConnectionStatus.Disconnected, "a kick is not retried");
        }

        static void RefusedLoginStops()
        {
            var admin = Connected("Admin", true);
            var name = "rc" + Guid.NewGuid().ToString("N").Substring(0, 6);
            admin.Do(s => s.SaveAccount(new AccountSpec { Name = name }, true, "old"));
            admin.Eventually(s => s.UserAccounts.Contains(name));
            var user = Fast("Changeling");
            user.Do(s => s.ReconnectDelays = new[] { 1.5 });
            Check(user.Login(proxy, name, "old").Item1, "logs in");
            Drop();
            Check(user.Eventually(s => s.IsReconnecting), "reconnecting");
            AccountSpec spec = null;
            admin.Do(s => s.ReadAccount(name, false, (a, e) => spec = a));
            admin.Eventually(s => spec != null);
            admin.Do(s => s.SaveAccount(spec, false, "new"));
            Check(user.Eventually(s => s.Status == ConnectionStatus.Failed && s.FailureMessage.Contains("Login failed"), 8000),
                  "a changed password ends reconnecting with a clear message");
            admin.Do(s => s.DeleteAccount(name, false));
        }

        static void Kick()
        {
            var admin = Connected("Admin", true);
            var guest = Connected("Guest", false);
            uint guestId = guest.Get(s => s.MyId);
            admin.Eventually(s => s.User(guestId) != null);
            admin.Do(s => s.Kick(guestId, "bye"));
            Check(guest.Eventually(s => s.Notifications().Any(n => n.Kind == NotificationKind.Kicked && n.Nick == "Admin" && n.Text == "bye")), "kicked notification");
            Check(guest.Eventually(s => s.Status == ConnectionStatus.Disconnected), "kicked client disconnected");
            Check(admin.Eventually(s => s.User(guestId) == null && s.PublicRoom.Lines.Any(l => l.Text == "Guest was kicked by Admin: bye.")), "kick announced");
        }
    }
}
