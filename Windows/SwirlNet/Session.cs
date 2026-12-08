using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;

namespace Swirl.Core
{
    /// <summary>
    /// A connection to one Wired 1.1 server and everything known about it.
    ///
    /// All state is read and changed through the <c>post</c> callback given to the
    /// constructor (in a WinForms app, <c>a => form.BeginInvoke(a)</c>), and every
    /// event is raised there, so the UI can use it directly.
    /// </summary>
    public sealed class WiredSession
    {
        private readonly Action<Action> post;

        // MARK: Events (raised on the post context)

        /// <summary>Connection status, server info, banner, privileges or your own user changed.</summary>
        public event Action StatusChanged;
        public event Action<uint> UsersChanged;
        public event Action<uint, ChatLine> ChatLineAdded;
        public event Action<uint> ChatCleared;
        public event Action<uint> TopicChanged;
        /// <summary>A private chat was created, joined or left.</summary>
        public event Action RoomsChanged;
        public event Action NewsChanged;
        public event Action<uint> ConversationChanged;
        public event Action ConversationsChanged;
        public event Action<string> ListingChanged;
        public event Action SearchChanged;
        public event Action<TransferItem> TransferChanged;
        public event Action TransfersChanged;
        public event Action AccountsChanged;
        public event Action<SessionNotification> Notification;

        // MARK: Settings

        public string Nick { get; private set; }
        public string StatusText { get; private set; }
        public int Icon { get; private set; }
        public byte[] Image { get; private set; }
        public string DownloadsFolder { get; set; }
        /// <summary>The chat the user is looking at; other chats count unread lines.</summary>
        public uint? ActiveRoom { get; set; }
        public uint? ActiveConversation { get; set; }

        // MARK: State

        public ConnectionStatus Status { get; private set; } = ConnectionStatus.Disconnected;
        public string FailureMessage { get; private set; }
        public string Host { get; private set; } = "";
        public int Port { get; private set; } = Wired.DefaultPort;
        public string Login { get; private set; } = "";
        public ServerInfo ServerInfo { get; private set; }
        public byte[] Banner { get; private set; }
        public uint MyId { get; private set; }
        public Privileges Privileges { get; private set; } = new Privileges();
        public Dictionary<uint, ChatRoom> Rooms { get; } = new Dictionary<uint, ChatRoom>();
        /// <summary>Newest first.</summary>
        public List<NewsPost> News { get; private set; } = new List<NewsPost>();
        public List<Conversation> Conversations { get; } = new List<Conversation>();
        public List<Invitation> Invitations { get; } = new List<Invitation>();
        public Dictionary<string, DirectoryListing> Listings { get; } = new Dictionary<string, DirectoryListing>();
        public List<FileItem> SearchResults { get; private set; }
        public bool Searching { get; private set; }
        public List<TransferItem> Transfers { get; } = new List<TransferItem>();
        public List<string> UserAccounts { get; private set; } = new List<string>();
        public List<string> GroupAccounts { get; private set; } = new List<string>();

        public ChatRoom PublicRoom { get { ChatRoom r; return Rooms.TryGetValue(Wired.PublicChat, out r) ? r : null; } }
        public List<User> Users => PublicRoom?.Users ?? new List<User>();
        public User Me => PublicRoom?.User(MyId);
        public IEnumerable<ChatRoom> PrivateRooms => Rooms.Values.Where(r => !r.IsPublic).OrderBy(r => r.Id);
        public User User(uint id) => PublicRoom?.User(id);

        // MARK: Private state

        private ControlConnection connection;
        private Action<bool, string> loginCompletion;
        private string password = "";
        private readonly Dictionary<uint, List<User>> pendingUserLists = new Dictionary<uint, List<User>>();
        private List<NewsPost> pendingNews;
        private readonly Dictionary<string, List<FileItem>> pendingListings = new Dictionary<string, List<FileItem>>();
        private readonly Dictionary<string, List<Action<DirectoryListing>>> listCallbacks = new Dictionary<string, List<Action<DirectoryListing>>>();
        private List<FileItem> pendingSearch = new List<FileItem>();
        /// <summary>
        /// SEARCH commands that haven't been answered, by a 421 or an error.
        /// Only the last one's results are shown.
        /// </summary>
        private int searchesUnderWay;
        /// <summary>NEWS commands whose list hasn't ended (321).</summary>
        private int newsListsUnderWay;
        /// <summary>
        /// News posted (322) in that time. A list replaces <see cref="News"/>,
        /// and may or may not have them.
        /// </summary>
        private List<NewsPost> newsPostedMeanwhile = new List<NewsPost>();
        private readonly Dictionary<string, List<Action<RemoteFileInfo, string>>> statCallbacks = new Dictionary<string, List<Action<RemoteFileInfo, string>>>();
        private readonly Dictionary<uint, List<Action<UserInfo>>> infoCallbacks = new Dictionary<uint, List<Action<UserInfo>>>();
        private readonly Dictionary<string, List<Action<AccountSpec, string>>> accountCallbacks = new Dictionary<string, List<Action<AccountSpec, string>>>();
        private List<string> pendingUserAccounts = new List<string>();
        private List<string> pendingGroupAccounts = new List<string>();
        private readonly Queue<uint?> privateChatInvites = new Queue<uint?>();
        private readonly HashSet<string> quietFolders = new HashSet<string>();
        /// <summary>A command that was sent and whose outcome isn't known yet.</summary>
        private sealed class SentCommand
        {
            public string Name;
            public string Key;
            public DateTime Sent = DateTime.UtcNow;
        }
        /// <summary>
        /// Wired errors don't say which command they answer, so the commands still
        /// open are kept here, oldest first, and an error goes to the first one
        /// that can produce it (see <see cref="TakeCommand"/>).
        /// </summary>
        private readonly List<SentCommand> unanswered = new List<SentCommand>();

        private sealed class Runtime
        {
            public string PartialPath;
            /// <summary>
            /// The local files a download keeps to itself, as <see cref="DownloadNames.Claim"/>
            /// gave them. They are given back where the runtime is dropped.
            /// </summary>
            public string[] Names;
            /// <summary>
            /// The transfer's place among the GETs and PUTs sent, once its own
            /// is out. Until then (0) no answer from the server can be meant for it.
            /// </summary>
            public int Asked;
            public DataConnection Connection;
            public DateTime Start = DateTime.UtcNow;
            public long Pending;
            public int Scheduled;
        }
        private readonly Dictionary<Guid, Runtime> runtime = new Dictionary<Guid, Runtime>();
        private int transfersAsked;

        /// <summary>Forgets a transfer's runtime state and gives its local names back.</summary>
        private Runtime DropRuntime(Guid id)
        {
            Runtime rt;
            if (!runtime.TryGetValue(id, out rt)) return null;
            runtime.Remove(id);
            DownloadNames.Release(rt.Names);
            rt.Names = null;
            return rt;
        }

        // MARK: Keepalive and reconnecting

        /// <summary>Reconnect by itself when the connection drops (not after a kick, ban or bad password).</summary>
        public bool AutoReconnect { get; set; } = true;
        /// <summary>
        /// Time to wait after a PONG before sending the next PING. Routers forget idle
        /// connections, so a connected session pings now and then.
        /// </summary>
        public TimeSpan KeepaliveInterval { get; set; } = TimeSpan.FromSeconds(60);
        /// <summary>No PONG this long after a PING means the connection is dead.</summary>
        public TimeSpan PongTimeout => KeepaliveInterval;
        /// <summary>Seconds to wait before each reconnect attempt; the last one repeats.</summary>
        public double[] ReconnectDelays { get; set; } = { 2, 5, 10, 30, 60, 120 };
        /// <summary>A login that hasn't finished by then is given up on.</summary>
        public TimeSpan LoginTimeout { get; set; } = TimeSpan.FromSeconds(20);
        public int ReconnectAttempt { get; private set; }
        /// <summary>When the next reconnect attempt happens (local time), or null while one is under way.</summary>
        public DateTime? NextReconnect { get; private set; }
        public bool IsReconnecting => Status == ConnectionStatus.Reconnecting;
        /// <summary>True while there's a server to show: connected, or briefly reconnecting.</summary>
        public bool IsOnline => Status == ConnectionStatus.Connected || IsReconnecting;

        /// <summary>Bumped to cancel the pending keepalive step (the next PING, or its PONG deadline).</summary>
        private int keepaliveGeneration;
        private bool awaitingPong;
        private int reconnectGeneration;
        /// <summary>Set when we were kicked or banned, so the drop that follows isn't retried.</summary>
        private bool removedByServer;

        public WiredSession(string nick, string status, byte[] image, string downloadsFolder, Action<Action> post)
        {
            Nick = nick;
            StatusText = status ?? "";
            Image = image;
            DownloadsFolder = downloadsFolder;
            this.post = post;
        }

        // MARK: Connecting

        /// <summary>
        /// Connects and logs in. <paramref name="address"/> may be "host" or "host:port".
        /// <paramref name="completion"/> gets (success, error message).
        /// </summary>
        public void Connect(string address, string login, string password, Action<bool, string> completion)
        {
            Disconnect();
            // Also when there was nothing to disconnect: threads can be opened
            // and listings asked for while disconnected.
            ResetState();
            var parsed = ParseAddress(address);
            Host = parsed.Item1;
            Port = parsed.Item2;
            Login = string.IsNullOrEmpty(login) ? "guest" : login;
            this.password = password ?? "";
            removedByServer = false;
            Status = ConnectionStatus.Connecting;
            FailureMessage = null;
            Open(completion);
        }

        /// <summary>Opens the control connection and logs in with the stored address and login.</summary>
        private void Open(Action<bool, string> completion)
        {
            // A non-null loginCompletion marks "logging in" for the handlers below.
            loginCompletion = completion ?? ((ok, error) => { });
            passedOverDuringLogin = null;
            StatusChanged?.Invoke();

            var conn = new ControlConnection();
            connection = conn;
            conn.MessageReceived += m => post(() => { if (conn == connection) Handle(m); });
            conn.Closed += e => post(() => { if (conn == connection) ConnectionClosed(e); });
            System.Threading.Tasks.Task.Delay(LoginTimeout).ContinueWith(_ => post(() =>
            {
                if (conn != connection || loginCompletion == null) return;
                if (passedOverDuringLogin != null)
                {
                    // Something answered, but not the way a Wired server does. Trying again won't change that.
                    FailLogin(Host + ":" + Port + " didn't complete the login. It answered: " + passedOverDuringLogin + ".", permanent: true);
                }
                else
                {
                    FailLogin(Host + ":" + Port + " didn't answer.");
                }
            }));
            conn.ConnectAsync(Host, Port).ContinueWith(t => post(() =>
            {
                if (conn != connection) return;
                if (t.IsFaulted)
                {
                    var e = t.Exception?.GetBaseException();
                    FailLogin("Couldn't connect to " + Host + ":" + Port + ": " + (e?.Message ?? "unknown error"));
                }
                else
                {
                    conn.Send("HELLO");
                }
            }));
        }

        /// <summary>Disconnects, and stops any reconnecting.</summary>
        public void Disconnect()
        {
            if (connection == null && !IsReconnecting) return;
            StopKeepalive();
            reconnectGeneration++;
            ReconnectAttempt = 0;
            NextReconnect = null;
            var conn = connection;
            connection = null;
            conn?.Close();
            loginCompletion = null;
            ResetState();
            Status = ConnectionStatus.Disconnected;
            StatusChanged?.Invoke();
        }

        /// <summary>Skips the wait and tries to reconnect straight away.</summary>
        public void ReconnectNow()
        {
            if (!IsReconnecting || connection != null) return;
            reconnectGeneration++;
            AttemptReconnect();
        }

        public static Tuple<string, int> ParseAddress(string address)
        {
            var text = (address ?? "").Trim();
            if (text.StartsWith("wired://", StringComparison.OrdinalIgnoreCase)) text = text.Substring(8);
            int slash = text.IndexOf('/');
            if (slash >= 0) text = text.Substring(0, slash);
            int port;
            if (text.StartsWith("["))
            {
                int close = text.IndexOf(']');
                if (close > 0)
                {
                    var host = text.Substring(1, close - 1);
                    var rest = text.Substring(close + 1);
                    if (rest.StartsWith(":") && int.TryParse(rest.Substring(1), out port)) return Tuple.Create(host, port);
                    return Tuple.Create(host, Wired.DefaultPort);
                }
            }
            var parts = text.Split(':');
            if (parts.Length == 2 && int.TryParse(parts[1], out port)) return Tuple.Create(parts[0], port);
            return Tuple.Create(text, Wired.DefaultPort);
        }

        /// <summary>
        /// A login that didn't work. While reconnecting, network trouble just means
        /// "try again later"; a refused login (<paramref name="permanent"/>) stops for good.
        /// </summary>
        private void FailLogin(string message, bool permanent = false)
        {
            var completion = loginCompletion;
            loginCompletion = null;
            var conn = connection;
            connection = null;
            conn?.Close();
            if (IsReconnecting && !permanent)
            {
                ScheduleReconnect();
                return;
            }
            ReconnectAttempt = 0;
            NextReconnect = null;
            ResetState();
            Status = ConnectionStatus.Failed;
            FailureMessage = message;
            StatusChanged?.Invoke();
            completion?.Invoke(false, message);
        }

        private void ConnectionClosed(Exception error)
        {
            if (loginCompletion != null)
            {
                FailLogin("The server closed the connection" + (error != null ? " (" + error.Message + ")" : "") + ".");
                return;
            }
            StopKeepalive();
            connection = null;
            if (AutoReconnect && !removedByServer && Status == ConnectionStatus.Connected)
            {
                ConnectionLost(error?.Message);
                return;
            }
            ResetState();
            Status = ConnectionStatus.Disconnected;
            StatusChanged?.Invoke();
            Notify(new SessionNotification { Kind = NotificationKind.Disconnected, Text = error?.Message });
        }

        /// <summary>Keeps the chat transcript and messages, drops what the server forgot, and retries.</summary>
        private void ConnectionLost(string reason)
        {
            bool hadPrivateChats = Rooms.Keys.Any(k => k != Wired.PublicChat);
            ResetState(keepPublicChat: true);
            AddLine(Wired.PublicChat, ChatLineKind.Event,
                    "Connection lost" + (string.IsNullOrEmpty(reason) ? "" : " (" + reason + ")") + ". Reconnecting…", "", 0);
            if (hadPrivateChats)
                AddLine(Wired.PublicChat, ChatLineKind.Event, "Private chats ended when the connection dropped.", "", 0);
            ReconnectAttempt = 0;
            Status = ConnectionStatus.Reconnecting;
            ScheduleReconnect();
        }

        private void ScheduleReconnect()
        {
            ReconnectAttempt++;
            var delay = ReconnectDelays[Math.Min(ReconnectAttempt, ReconnectDelays.Length) - 1];
            Status = ConnectionStatus.Reconnecting;
            NextReconnect = DateTime.Now.AddSeconds(delay);
            StatusChanged?.Invoke();
            int generation = ++reconnectGeneration;
            System.Threading.Tasks.Task.Delay(TimeSpan.FromSeconds(delay)).ContinueWith(_ => post(() =>
            {
                if (generation == reconnectGeneration) AttemptReconnect();
            }));
        }

        private void AttemptReconnect()
        {
            if (!IsReconnecting || connection != null) return;
            NextReconnect = null;
            Open(null);
        }

        // Keepalive: PING, wait for the PONG, wait KeepaliveInterval, PING again.

        private void StartKeepalive()
        {
            StopKeepalive();
            ScheduleKeepalive(KeepaliveInterval, SendPing);
        }

        private void StopKeepalive()
        {
            keepaliveGeneration++;
            awaitingPong = false;
        }

        private void ScheduleKeepalive(TimeSpan delay, Action step)
        {
            int generation = ++keepaliveGeneration;
            System.Threading.Tasks.Task.Delay(delay).ContinueWith(_ => post(() =>
            {
                if (generation == keepaliveGeneration) step();
            }));
        }

        private void SendPing()
        {
            if (Status != ConnectionStatus.Connected || connection == null) return;
            awaitingPong = true;
            Send("PING", "");
            ScheduleKeepalive(PongTimeout, PongMissed);
        }

        private void PongReceived()
        {
            if (!awaitingPong) return;
            awaitingPong = false;
            ScheduleKeepalive(KeepaliveInterval, SendPing);
        }

        private void PongMissed()
        {
            if (!awaitingPong || Status != ConnectionStatus.Connected || connection == null) return;
            // No answer to our PING: give up on this connection now rather than
            // waiting minutes for Windows to notice.
            awaitingPong = false;
            var conn = connection;
            connection = null;
            conn.Close();
            ConnectionClosed(new IOException("the server stopped responding"));
        }

        private void ResetState(bool keepPublicChat = false)
        {
            foreach (var pair in runtime)
            {
                pair.Value.Connection?.Cancel();
                DownloadNames.Release(pair.Value.Names);
                pair.Value.Names = null;
            }
            runtime.Clear();
            foreach (var t in Transfers.Where(t => t.IsActive))
            {
                t.State = TransferState.Failed;
                t.Error = "Disconnected";
            }
            ChatRoom publicRoom;
            if (keepPublicChat && Rooms.TryGetValue(Wired.PublicChat, out publicRoom))
            {
                publicRoom.Users.Clear();
                Rooms.Clear();
                Rooms[Wired.PublicChat] = publicRoom;
                UsersChanged?.Invoke(Wired.PublicChat);
            }
            else
            {
                Rooms.Clear();
                Listings.Clear();
            }
            Invitations.Clear();
            if (keepPublicChat)
            {
                // The messages stay to be read, but the ids they were kept under
                // will belong to other users. Counting down from the top gives
                // ids no server hands out, so nothing can be sent to them.
                for (int i = 0; i < Conversations.Count; i++) Conversations[i].UserId = uint.MaxValue - (uint)i;
            }
            else
            {
                Conversations.Clear();
                News = new List<NewsPost>();
                UserAccounts = new List<string>();
                GroupAccounts = new List<string>();
                ServerInfo = null;
                Banner = null;
                Privileges = new Privileges();
            }
            pendingUserLists.Clear();
            pendingNews = null;
            pendingListings.Clear();
            pendingSearch = new List<FileItem>();
            pendingUserAccounts = new List<string>();
            pendingGroupAccounts = new List<string>();
            quietFolders.Clear();
            listCallbacks.Clear();
            var stats = statCallbacks.Values.SelectMany(callbacks => callbacks).ToList();
            statCallbacks.Clear();
            infoCallbacks.Clear();
            var accounts = accountCallbacks.Values.SelectMany(callbacks => callbacks).ToList();
            accountCallbacks.Clear();
            privateChatInvites.Clear();
            SearchResults = null;
            Searching = false;
            searchesUnderWay = 0;
            newsListsUnderWay = 0;
            newsPostedMeanwhile = new List<NewsPost>();
            unanswered.Clear();
            if (!keepPublicChat) MyId = 0;
            RoomsChanged?.Invoke();
            TransfersChanged?.Invoke();
            ConversationsChanged?.Invoke();
            SearchChanged?.Invoke();
            if (!keepPublicChat)
            {
                NewsChanged?.Invoke();
                AccountsChanged?.Invoke();
            }
            // Whoever waits for an answer is told that none will come. Last, so
            // that what they do in turn finds the state reset.
            foreach (var callback in stats) callback(null, "Disconnected");
            foreach (var callback in accounts) callback(null, "Disconnected");
        }

        private void Send(string name, string key, params string[] fields)
        {
            DropUnansweredCommands();
            unanswered.Add(new SentCommand { Name = name, Key = key ?? "" });
            connection?.Send(name, fields);
            // A command that succeeds without a reply is followed by a PING. The
            // 202 for it comes after any error the command caused, so it tells
            // when the command is settled.
            if (name != "PING" && !AnsweredCommands.Contains(name)) Send("PING", "");
        }

        // MARK: Matching replies to commands

        /// <summary>
        /// Commands a server answers with a message of their own when they
        /// succeed. The others succeed silently; <see cref="Send"/> puts a PING behind them.
        /// </summary>
        private static readonly HashSet<string> AnsweredCommands = new HashSet<string>
        {
            "GET", "PUT", "STAT", "LIST", "SEARCH", "INFO", "WHO", "NEWS", "PRIVCHAT",
            "READUSER", "READGROUP", "USERS", "GROUPS", "PING",
        };

        /// <summary>
        /// The errors each command can come back with, from RFC 2 §6.2 and from
        /// what servers do in practice. 500 to 503 can follow any command.
        /// </summary>
        private static readonly Dictionary<string, int[]> PossibleErrors = new Dictionary<string, int[]>
        {
            { "SAY", new[] { 516 } }, { "ME", new[] { 516 } }, { "TOPIC", new[] { 516 } }, { "BROADCAST", new[] { 516 } },
            { "MSG", new[] { 512 } }, { "WHO", new[] { 516 } }, { "INVITE", new[] { 512, 516 } }, { "JOIN", new[] { 516 } },
            { "INFO", new[] { 512, 516 } }, { "KICK", new[] { 512, 515, 516 } }, { "BAN", new[] { 512, 515, 516 } },
            { "POST", new[] { 516 } }, { "CLEARNEWS", new[] { 516 } },
            { "LIST", new[] { 520 } }, { "STAT", new[] { 520 } }, { "SEARCH", new[] { 520 } },
            { "GET", new[] { 516, 520, 523 } }, { "PUT", new[] { 516, 520, 521, 522, 523 } },
            { "FOLDER", new[] { 516, 520, 521 } }, { "DELETE", new[] { 516, 520 } }, { "MOVE", new[] { 516, 520, 521 } },
            { "COMMENT", new[] { 516, 520, 521 } }, { "TYPE", new[] { 516, 520 } },
            { "USERS", new[] { 516 } }, { "GROUPS", new[] { 516 } },
            { "READUSER", new[] { 513, 516 } }, { "READGROUP", new[] { 513, 516 } },
            { "CREATEUSER", new[] { 513, 514, 516 } }, { "CREATEGROUP", new[] { 514, 516 } },
            { "EDITUSER", new[] { 513, 516 } }, { "EDITGROUP", new[] { 513, 516 } },
            { "DELETEUSER", new[] { 513, 516 } }, { "DELETEGROUP", new[] { 513, 516 } },
        };

        private static bool CanFail(string name, int code)
        {
            if (name == "PING") return false;
            if (code >= 500 && code <= 503) return true;
            int[] codes;
            return PossibleErrors.TryGetValue(name, out codes) && Array.IndexOf(codes, code) >= 0;
        }

        /// <summary>
        /// How long a command stays open without an answer. One that a server
        /// never answers would otherwise collect every later error it could
        /// have caused.
        /// </summary>
        private static readonly TimeSpan AnswerLifetime = TimeSpan.FromSeconds(30);

        private void DropUnansweredCommands()
        {
            var cutoff = DateTime.UtcNow - AnswerLifetime;
            if (unanswered.Count == 0 || unanswered[0].Sent >= cutoff) return;
            foreach (var old in unanswered)
            {
                if (old.Sent < cutoff && old.Name == "FOLDER") quietFolders.Remove(old.Key);
            }
            unanswered.RemoveAll(sent => sent.Sent < cutoff);
        }

        /// <summary>
        /// Notes that the answer to a command arrived: to the oldest open one with
        /// one of these names and, if <paramref name="key"/> isn't null, this key.
        /// </summary>
        private void NoteAnswer(string key, params string[] names)
        {
            int index = unanswered.FindIndex(sent => Array.IndexOf(names, sent.Name) >= 0 && (key == null || sent.Key == key));
            if (index >= 0) Settle(index);
        }

        /// <summary>The command an error with this code belongs to: the oldest open one that can produce it.</summary>
        private SentCommand TakeCommand(int code)
        {
            DropUnansweredCommands();
            int index = unanswered.FindIndex(sent => CanFail(sent.Name, code));
            if (index < 0) return null;
            var taken = unanswered[index];
            Settle(index);
            return taken;
        }

        /// <summary>
        /// Closes the command at <paramref name="index"/>, and with it the commands
        /// before it that succeed silently: a server that answers in order, as the
        /// original does, would have sent an error for one of those first. Commands
        /// with a reply of their own stay open until it comes.
        /// </summary>
        private void Settle(int index)
        {
            var earlier = unanswered.GetRange(0, index);
            foreach (var passed in earlier)
            {
                if (passed.Name == "FOLDER") quietFolders.Remove(passed.Key);
            }
            unanswered.RemoveRange(0, index + 1);
            unanswered.InsertRange(0, earlier.Where(sent => AnsweredCommands.Contains(sent.Name)).ToList());
        }

        private void Notify(SessionNotification n) => Notification?.Invoke(n);

        public static readonly string ClientVersion = MakeClientVersion();

        private static string MakeClientVersion()
        {
            // Plain Environment APIs, so the library needs nothing beyond .NET Framework 4.8.
            bool windows = Environment.OSVersion.Platform == PlatformID.Win32NT;
            string os = windows ? "Windows" : "Unix";
            string cpu = (Environment.GetEnvironmentVariable("PROCESSOR_ARCHITEW6432")
                          ?? Environment.GetEnvironmentVariable("PROCESSOR_ARCHITECTURE") ?? "").ToUpperInvariant();
            string arch = cpu == "ARM64" ? "arm64" : Environment.Is64BitOperatingSystem ? "x86_64" : "i386";
            return "Swirl for Windows/1.0 (" + os + "; " + Environment.OSVersion.Version + "; " + arch + ")";
        }

        // MARK: Incoming messages

        private void Handle(WiredMessage m)
        {
            switch (m.Code)
            {
                case 202: NoteAnswer(null, "PING"); break;
                case 308: NoteAnswer(null, "INFO"); break;
                case 311: NoteAnswer(m[0], "WHO"); break;
                case 321: NoteAnswer(null, "NEWS"); break;
                case 330: NoteAnswer(null, "PRIVCHAT"); break;
                case 400:
                case 401: NoteAnswer(m[0], "GET", "PUT"); break;
                case 402: NoteAnswer(m[0], "STAT"); break;
                case 411: NoteAnswer(m[0], "LIST"); break;
                case 421: NoteAnswer(null, "SEARCH"); break;
                case 600: NoteAnswer(m[0], "READUSER"); break;
                case 601: NoteAnswer(m[0], "READGROUP"); break;
                case 611: NoteAnswer(null, "USERS"); break;
                case 621: NoteAnswer(null, "GROUPS"); break;
            }
            switch (m.Code)
            {
                case 200: OnServerInformation(m); break;
                case 201: OnLoginSucceeded(m); break;
                case 202: PongReceived(); break;
                case 203: Banner = Core.User.Base64(m[0]); StatusChanged?.Invoke(); break;
                case 300: OnChat(m, false); break;
                case 301: OnChat(m, true); break;
                case 302: OnClientJoined(m); break;
                case 303: OnClientLeft(m); break;
                case 304: OnStatusChange(m); break;
                case 305: OnPrivateMessage(m); break;
                case 306: OnClientRemoved(m, false); break;
                case 307: OnClientRemoved(m, true); break;
                case 308: OnUserInfo(m); break;
                case 309: OnBroadcast(m); break;
                case 310:
                    {
                        List<User> list;
                        if (!pendingUserLists.TryGetValue(m.Id(0), out list)) pendingUserLists[m.Id(0)] = list = new List<User>();
                        list.Add(Core.User.From(m));
                        break;
                    }
                case 311: OnUserListDone(m); break;
                case 320:
                    if (pendingNews == null) pendingNews = new List<NewsPost>();
                    pendingNews.Add(new NewsPost { Nick = m[0], Date = m.Date(1), Text = m[2] });
                    break;
                case 321: OnNewsDone(); break;
                case 322: OnNewsPosted(new NewsPost { Nick = m[0], Date = m.Date(1), Text = m[2] }); break;
                case 330: OnPrivateChatCreated(m); break;
                case 331: OnInvited(m); break;
                case 332: AddLine(m.Id(0), ChatLineKind.Event, NickOf(m.Id(1)) + " declined the invitation.", "", 0); break;
                case 340:
                    UpdateUser(m.Id(0), u => u.Image = Core.User.Base64(m[1]));
                    break;
                case 341: OnTopic(m); break;
                case 400: OnTransferReady(m); break;
                case 401: OnTransferQueued(m); break;
                case 402: OnFileInfo(m); break;
                case 410:
                    {
                        var item = FileItem.From(m);
                        if (item == null) break;
                        var parent = WiredPath.Parent(item.Path);
                        List<FileItem> list;
                        if (!pendingListings.TryGetValue(parent, out list)) pendingListings[parent] = list = new List<FileItem>();
                        list.Add(item);
                        break;
                    }
                case 411: OnListingDone(m); break;
                case 420:
                    {
                        var item = FileItem.From(m);
                        if (item != null) pendingSearch.Add(item);
                        break;
                    }
                case 421: OnSearchDone(false); break;
                case 600: OnAccount(m, false); break;
                case 601: OnAccount(m, true); break;
                case 602:
                    Privileges = new Privileges(m.Fields);
                    StatusChanged?.Invoke();
                    break;
                case 610: pendingUserAccounts.Add(m[0]); break;
                case 611:
                    UserAccounts = pendingUserAccounts.OrderBy(n => n, StringComparer.OrdinalIgnoreCase).ToList();
                    pendingUserAccounts = new List<string>();
                    AccountsChanged?.Invoke();
                    break;
                case 620: pendingGroupAccounts.Add(m[0]); break;
                case 621:
                    GroupAccounts = pendingGroupAccounts.OrderBy(n => n, StringComparer.OrdinalIgnoreCase).ToList();
                    pendingGroupAccounts = new List<string>();
                    AccountsChanged?.Invoke();
                    break;
                default:
                    if (m.Code >= 500 && m.Code < 600) OnError(m);
                    break;
            }
        }

        private void OnServerInformation(WiredMessage m)
        {
            ServerInfo = new ServerInfo
            {
                AppVersion = m[0], ProtocolVersion = m[1], Name = m[2], Description = m[3],
                StartTime = m.Date(4), FilesCount = m.Int(5), FilesSize = m.Long(6),
            };
            if (loginCompletion != null && connection != null)
            {
                connection.Send("NICK", string.IsNullOrEmpty(Nick) ? Login : Nick);
                if (ServerSupportsWired11)
                {
                    connection.Send("ICON", Icon.ToString(), Image != null ? Convert.ToBase64String(Image) : "");
                    connection.Send("STATUS", StatusText);
                }
                else
                {
                    connection.Send("ICON", Icon.ToString());
                }
                connection.Send("CLIENT", ClientVersion);
                connection.Send("USER", Login);
                connection.Send("PASS", string.IsNullOrEmpty(password) ? "" : Wired.Sha1Hex(password));
            }
            StatusChanged?.Invoke();
        }

        /// <summary>
        /// The text of the last error that was passed over during this login
        /// (see <see cref="OnError"/>), for the message if the login never completes.
        /// </summary>
        private string passedOverDuringLogin;

        /// <summary>
        /// Whether the server speaks Wired 1.1. STATUS and BANNER came with it
        /// (RFC 2 §1.4), and a 1.0 server answers them with 501. So did the image
        /// in ICON (§6.2.19); the original 1.0 server reads a command in one
        /// piece of at most 8 KB, which an image would run over.
        /// A server that names no version is taken to be current.
        /// </summary>
        internal bool ServerSupportsWired11
        {
            get
            {
                var version = (ServerInfo?.ProtocolVersion ?? "").Trim();
                var parts = version.Split('.');
                int major = LeadingNumber(parts[0]);
                if (major < 0) return true;
                int minor = parts.Length > 1 ? Math.Max(0, LeadingNumber(parts[1])) : 0;
                return major > 1 || (major == 1 && minor >= 1);
            }
        }

        /// <summary>The number a text starts with, or -1 if it starts with none.</summary>
        private static int LeadingNumber(string text)
        {
            int number = 0, digits = 0;
            while (digits < text.Length && digits < 6 && text[digits] >= '0' && text[digits] <= '9')
            {
                number = number * 10 + (text[digits] - '0');
                digits++;
            }
            return digits == 0 ? -1 : number;
        }

        private void OnLoginSucceeded(WiredMessage m)
        {
            MyId = m.Id(0);
            // Nothing asked for before this login can still be answered.
            unanswered.Clear();
            bool wasReconnecting = IsReconnecting;
            Status = ConnectionStatus.Connected;
            ReconnectAttempt = 0;
            NextReconnect = null;
            if (!Rooms.ContainsKey(Wired.PublicChat)) Rooms[Wired.PublicChat] = new ChatRoom(Wired.PublicChat);
            if (wasReconnecting) AddLine(Wired.PublicChat, ChatLineKind.Event, "Reconnected.", "", 0);
            StartKeepalive();
            var completion = loginCompletion;
            loginCompletion = null;
            connection?.Send("WHO", "1");
            connection?.Send("PRIVILEGES");
            // Nothing asked for before this login is still to be answered,
            // whether it went out on the old connection or on none.
            searchesUnderWay = 0;
            pendingSearch = new List<FileItem>();
            if (Searching)
            {
                Searching = false;
                SearchChanged?.Invoke();
            }
            pendingNews = null;
            newsPostedMeanwhile = new List<NewsPost>();
            newsListsUnderWay = 1;
            connection?.Send("NEWS");
            if (ServerSupportsWired11) connection?.Send("BANNER");
            else Banner = null;     // not the one of the server this window showed before
            StatusChanged?.Invoke();
            completion?.Invoke(true, null);
            Notify(new SessionNotification { Kind = NotificationKind.Connected });
        }

        /// <summary>
        /// Puts the posts of a news reply in the order <see cref="News"/> keeps them:
        /// oldest first. RFC 2 §7.3.13 says servers send them that way, but the original
        /// server sends the newest first. A reply whose first date is earlier than its
        /// last is taken as it is; any other is taken to be newest first and reversed.
        /// </summary>
        internal static List<NewsPost> Chronological(List<NewsPost> posts)
        {
            var oldestFirst = new List<NewsPost>(posts);
            DateTime? first = posts.Count > 0 ? posts[0].Date : null;
            DateTime? last = posts.Count > 0 ? posts[posts.Count - 1].Date : null;
            // False when a date is missing, too.
            if (!(first < last)) oldestFirst.Reverse();
            return oldestFirst;
        }

        private void OnNewsPosted(NewsPost post)
        {
            News.Add(post);
            if (newsListsUnderWay > 0) newsPostedMeanwhile.Add(post);
            NewsChanged?.Invoke();
            Notify(new SessionNotification { Kind = NotificationKind.NewsPosted, Nick = post.Nick, Text = post.Text });
        }

        private void OnNewsDone()
        {
            var posts = Chronological(pendingNews ?? new List<NewsPost>());
            foreach (var post in newsPostedMeanwhile)
            {
                if (!posts.Any(p => p.Nick == post.Nick && p.Date == post.Date && p.Text == post.Text)) posts.Add(post);
            }
            News = posts;
            pendingNews = null;
            newsListsUnderWay = Math.Max(0, newsListsUnderWay - 1);
            if (newsListsUnderWay == 0) newsPostedMeanwhile = new List<NewsPost>();
            NewsChanged?.Invoke();
        }

        /// <summary>
        /// A 421, or an error, ends one search. Results are shown for the last
        /// one sent only, and only if the search wasn't cleared since.
        /// </summary>
        private void OnSearchDone(bool failed)
        {
            searchesUnderWay = Math.Max(0, searchesUnderWay - 1);
            if (searchesUnderWay == 0 && Searching)
            {
                if (!failed) SearchResults = pendingSearch;
                Searching = false;
            }
            pendingSearch = new List<FileItem>();
            SearchChanged?.Invoke();
        }

        private string NickOf(uint id)
        {
            foreach (var room in Rooms.Values)
            {
                var u = room.User(id);
                if (u != null) return u.Nick;
            }
            var c = Conversations.FirstOrDefault(x => x.UserId == id);
            return c != null ? c.Nick : "User " + id;
        }

        private void AddLine(uint roomId, ChatLineKind kind, string text, string nick, uint userId)
        {
            ChatRoom room;
            if (!Rooms.TryGetValue(roomId, out room)) return;
            var line = new ChatLine { Date = DateTime.Now, Kind = kind, Text = text, Nick = nick, UserId = userId };
            room.Lines.Add(line);
            if (room.Lines.Count > 5000) room.Lines.RemoveRange(0, 1000);
            if (ActiveRoom != roomId && kind != ChatLineKind.Event)
            {
                room.Unread++;
                RoomsChanged?.Invoke();
            }
            ChatLineAdded?.Invoke(roomId, line);
        }

        private void OnChat(WiredMessage m, bool action)
        {
            uint roomId = m.Id(0), userId = m.Id(1);
            string nick = NickOf(userId);
            AddLine(roomId, action ? ChatLineKind.Action : ChatLineKind.Say, m[2], nick, userId);
            if (Rooms.ContainsKey(roomId) && userId != MyId)
                Notify(new SessionNotification { Kind = NotificationKind.Chat, Chat = roomId, UserId = userId, Nick = nick, Text = m[2] });
        }

        private void OnClientJoined(WiredMessage m)
        {
            uint roomId = m.Id(0);
            ChatRoom room;
            if (!Rooms.TryGetValue(roomId, out room)) return;
            var user = Core.User.From(m);
            int i = room.Users.FindIndex(u => u.Id == user.Id);
            if (i >= 0) room.Users[i] = user; else room.Users.Add(user);
            UsersChanged?.Invoke(roomId);
            if (!room.IsPublic) RoomsChanged?.Invoke();
            AddLine(roomId, ChatLineKind.Event, user.Nick + " joined.", "", 0);
            if (user.Id != MyId) Notify(new SessionNotification { Kind = NotificationKind.UserJoined, Chat = roomId, UserId = user.Id, Nick = user.Nick });
        }

        private void OnClientLeft(WiredMessage m)
        {
            uint roomId = m.Id(0), userId = m.Id(1);
            ChatRoom room;
            if (!Rooms.TryGetValue(roomId, out room)) return;
            var user = room.User(userId);
            if (user == null) return;
            room.Users.Remove(user);
            UsersChanged?.Invoke(roomId);
            if (!room.IsPublic) RoomsChanged?.Invoke();
            AddLine(roomId, ChatLineKind.Event, user.Nick + " left.", "", 0);
            if (roomId == Wired.PublicChat) RemoveEverywhere(userId);
            if (userId != MyId) Notify(new SessionNotification { Kind = NotificationKind.UserLeft, Chat = roomId, UserId = userId, Nick = user.Nick });
        }

        private void RemoveEverywhere(uint userId)
        {
            foreach (var room in Rooms.Values.Where(r => !r.IsPublic).ToList())
            {
                var user = room.User(userId);
                if (user == null) continue;
                room.Users.Remove(user);
                UsersChanged?.Invoke(room.Id);
                AddLine(room.Id, ChatLineKind.Event, user.Nick + " left.", "", 0);
            }
            Invitations.RemoveAll(i => i.FromUser == userId);
            RoomsChanged?.Invoke();
        }

        private void UpdateUser(uint id, Action<User> change)
        {
            foreach (var room in Rooms.Values)
            {
                var u = room.User(id);
                if (u == null) continue;
                change(u);
                UsersChanged?.Invoke(room.Id);
            }
            if (id == MyId) StatusChanged?.Invoke();
        }

        private void OnStatusChange(WiredMessage m)
        {
            uint id = m.Id(0);
            var existing = User(id);
            var oldNick = existing?.Nick;
            UpdateUser(id, u =>
            {
                u.Idle = m.Bool(1); u.Admin = m.Bool(2); u.Icon = m.Int(3); u.Nick = m[4];
                if (m.Fields.Length > 5) u.Status = m[5];
            });
            if (oldNick != null && oldNick != m[4])
            {
                foreach (var room in Rooms.Values.Where(r => r.User(id) != null).ToList())
                    AddLine(room.Id, ChatLineKind.Event, oldNick + " is now known as " + m[4] + ".", "", 0);
                var c = Conversations.FirstOrDefault(x => x.UserId == id);
                if (c != null)
                {
                    c.Nick = m[4];
                    ConversationsChanged?.Invoke();
                }
                RoomsChanged?.Invoke();
            }
        }

        private void OnPrivateMessage(WiredMessage m)
        {
            uint id = m.Id(0);
            var nick = NickOf(id);
            var c = Conversations.FirstOrDefault(x => x.UserId == id);
            bool created = c == null;
            if (created)
            {
                c = new Conversation { UserId = id, Nick = nick };
                Conversations.Add(c);
            }
            c.Nick = nick;
            c.Messages.Add(new PrivateMessage { Date = DateTime.Now, Incoming = true, Text = m[1] });
            if (ActiveConversation != id) c.Unread++;
            if (created) ConversationsChanged?.Invoke();
            ConversationChanged?.Invoke(id);
            ConversationsChanged?.Invoke();
            Notify(new SessionNotification { Kind = NotificationKind.PrivateMessage, UserId = id, Nick = nick, Text = m[1] });
        }

        private void OnClientRemoved(WiredMessage m, bool banned)
        {
            uint victim = m.Id(0), killer = m.Id(1);
            string victimNick = NickOf(victim), killerNick = NickOf(killer), reason = m[2];
            AddLine(Wired.PublicChat, ChatLineKind.Event,
                victimNick + " was " + (banned ? "banned" : "kicked") + " by " + killerNick + (reason.Length > 0 ? ": " + reason : "") + ".", "", 0);
            var room = PublicRoom;
            if (room != null)
            {
                room.Users.RemoveAll(u => u.Id == victim);
                UsersChanged?.Invoke(Wired.PublicChat);
            }
            RemoveEverywhere(victim);
            if (victim == MyId)
            {
                removedByServer = true;
                Notify(new SessionNotification { Kind = NotificationKind.Kicked, Nick = killerNick, Text = reason, Banned = banned });
            }
            else Notify(new SessionNotification { Kind = NotificationKind.UserLeft, Chat = Wired.PublicChat, UserId = victim, Nick = victimNick });
        }

        private void OnUserInfo(WiredMessage m)
        {
            List<Action<UserInfo>> callbacks;
            if (!infoCallbacks.TryGetValue(m.Id(0), out callbacks)) return;
            infoCallbacks.Remove(m.Id(0));
            var info = UserInfo.From(m);
            foreach (var cb in callbacks) cb(info);
        }

        private void OnBroadcast(WiredMessage m)
        {
            var nick = NickOf(m.Id(0));
            AddLine(Wired.PublicChat, ChatLineKind.Broadcast, m[1], nick, m.Id(0));
            Notify(new SessionNotification { Kind = NotificationKind.Broadcast, UserId = m.Id(0), Nick = nick, Text = m[1] });
        }

        private void OnUserListDone(WiredMessage m)
        {
            uint roomId = m.Id(0);
            List<User> users;
            if (!pendingUserLists.TryGetValue(roomId, out users)) users = new List<User>();
            pendingUserLists.Remove(roomId);
            ChatRoom room;
            if (!Rooms.TryGetValue(roomId, out room)) Rooms[roomId] = room = new ChatRoom(roomId);
            room.Users.Clear();
            room.Users.AddRange(users);
            UsersChanged?.Invoke(roomId);
            if (!room.IsPublic) RoomsChanged?.Invoke();
            if (roomId == Wired.PublicChat) StatusChanged?.Invoke();
        }

        private void OnTopic(WiredMessage m)
        {
            uint roomId = m.Id(0);
            ChatRoom room;
            if (!Rooms.TryGetValue(roomId, out room)) return;
            var topic = new Topic { Nick = m[1], Login = m[2], Date = m.Date(4), Text = m[5] };
            // The first topic after login or joining is just shown; later ones are changes.
            // (After a reconnect the server re-sends the same topic, which isn't a change.)
            bool isChange = room.Topic != null ? room.Topic.Text != topic.Text : room.Lines.Count > 0;
            room.Topic = topic;
            TopicChanged?.Invoke(roomId);
            if (isChange) AddLine(roomId, ChatLineKind.Event, topic.Nick + " changed the topic to \"" + topic.Text + "\".", "", 0);
        }

        private void OnPrivateChatCreated(WiredMessage m)
        {
            uint roomId = m.Id(0);
            var room = new ChatRoom(roomId);
            var me = Me;
            if (me != null) room.Users.Add(me);
            Rooms[roomId] = room;
            uint? invite = privateChatInvites.Count > 0 ? privateChatInvites.Dequeue() : null;
            if (invite.HasValue) Send("INVITE", NickOf(invite.Value), invite.Value.ToString(), roomId.ToString());
            RoomsChanged?.Invoke();
        }

        private void OnInvited(WiredMessage m)
        {
            var invitation = new Invitation { Chat = m.Id(0), FromUser = m.Id(1), FromNick = NickOf(m.Id(1)) };
            Invitations.RemoveAll(i => i.Chat == invitation.Chat);
            Invitations.Add(invitation);
            Notify(new SessionNotification { Kind = NotificationKind.Invitation, Invitation = invitation, Nick = invitation.FromNick, UserId = invitation.FromUser });
        }

        private void OnListingDone(WiredMessage m)
        {
            var path = m[0];
            List<FileItem> items;
            if (!pendingListings.TryGetValue(path, out items)) items = new List<FileItem>();
            pendingListings.Remove(path);
            var listing = new DirectoryListing
            {
                Items = items.OrderBy(i => i.Name, StringComparer.OrdinalIgnoreCase).ToList(),
                FreeSpace = m.Long(1),
                Loading = false,
            };
            Listings[path] = listing;
            ListingChanged?.Invoke(path);
            List<Action<DirectoryListing>> callbacks;
            if (listCallbacks.TryGetValue(path, out callbacks))
            {
                listCallbacks.Remove(path);
                foreach (var cb in callbacks) cb(listing);
            }
        }

        private void OnFileInfo(WiredMessage m)
        {
            var kind = m.Int(1);
            var info = new RemoteFileInfo
            {
                Path = m[0], Kind = kind >= 0 && kind <= 3 ? (FileKind)kind : FileKind.File, Size = m.Long(2),
                Created = m.Date(3), Modified = m.Date(4), Checksum = m[5], Comment = m[6],
            };
            List<Action<RemoteFileInfo, string>> callbacks;
            if (!statCallbacks.TryGetValue(info.Path, out callbacks)) return;
            statCallbacks.Remove(info.Path);
            foreach (var cb in callbacks) cb(info, null);
        }

        private void OnAccount(WiredMessage m, bool group)
        {
            var spec = group
                ? new AccountSpec { Name = m[0], IsGroup = true, Privileges = new Privileges(m.Fields.Skip(1)) }
                : new AccountSpec { Name = m[0], Password = m[1], Group = m[2], Privileges = new Privileges(m.Fields.Skip(3)) };
            var key = (group ? "g:" : "u:") + spec.Name;
            List<Action<AccountSpec, string>> callbacks;
            if (!accountCallbacks.TryGetValue(key, out callbacks)) return;
            accountCallbacks.Remove(key);
            foreach (var cb in callbacks) cb(spec, null);
        }

        private void OnError(WiredMessage m)
        {
            var text = string.IsNullOrEmpty(m[0]) ? "Error " + m.Code : m[0];
            if (loginCompletion != null)
            {
                if (m.Code == 510) FailLogin("Login failed. Check the login and password.", permanent: true);
                else if (m.Code == 511) FailLogin("You are banned from this server.", permanent: true);
                // "Not recognized", "not implemented", "syntax error": the server
                // didn't take one of the commands of the login sequence. That
                // doesn't decide the login; a 201 or 510 for PASS does. If
                // neither comes, the login times out with this text.
                else if (m.Code == 501 || m.Code == 502 || m.Code == 503) passedOverDuringLogin = text;
                else FailLogin("The server refused the login: " + text + ".", permanent: true);
                return;
            }
            var failed = TakeCommand(m.Code);
            string command = failed?.Name, key = failed?.Key ?? "";
            switch (command)
            {
                case "GET":
                case "PUT":
                    {
                        // Only a transfer that is still waiting for its answer: one
                        // that has its 400 can't be the one refused.
                        var t = WaitingTransfer(key, command == "GET" ? TransferKind.Download : TransferKind.Upload, queued: false);
                        if (t != null)
                        {
                            t.State = TransferState.Failed;
                            t.Error = text;
                            DropRuntime(t.Id);
                            TransferChanged?.Invoke(t);
                            return;
                        }
                        break;
                    }
                case "STAT":
                    {
                        List<Action<RemoteFileInfo, string>> callbacks;
                        if (statCallbacks.TryGetValue(key, out callbacks))
                        {
                            statCallbacks.Remove(key);
                            foreach (var cb in callbacks) cb(null, text);
                            return;
                        }
                        break;
                    }
                case "READUSER":
                case "READGROUP":
                    {
                        var k = (command == "READGROUP" ? "g:" : "u:") + key;
                        List<Action<AccountSpec, string>> callbacks;
                        if (accountCallbacks.TryGetValue(k, out callbacks))
                        {
                            accountCallbacks.Remove(k);
                            foreach (var cb in callbacks) cb(null, text);
                            return;
                        }
                        break;
                    }
                case "LIST":
                    {
                        DirectoryListing listing;
                        if (Listings.TryGetValue(key, out listing)) listing.Loading = false;
                        listCallbacks.Remove(key);
                        ListingChanged?.Invoke(key);
                        break;
                    }
                case "INFO":
                    {
                        // The key is the user's id. The message names the user.
                        uint userId;
                        if (uint.TryParse(key, out userId))
                        {
                            infoCallbacks.Remove(userId);
                            key = NickOf(userId);
                        }
                        break;
                    }
                case "SEARCH":
                    OnSearchDone(true);
                    break;
                case "NEWS":
                    // No list will come for this one.
                    newsListsUnderWay = Math.Max(0, newsListsUnderWay - 1);
                    if (newsListsUnderWay == 0) newsPostedMeanwhile = new List<NewsPost>();
                    break;
                case "CLEARNEWS":
                    // The list was emptied here when the command went out.
                    ReloadNews();
                    break;
                case "FOLDER":
                    if (quietFolders.Remove(key)) return;
                    break;
            }
            var what = command != null ? DescribeCommand(command, key) : "";
            Notify(new SessionNotification { Kind = NotificationKind.Error, Text = what.Length > 0 ? what + ": " + text : text });
        }

        public static string DescribeCommand(string name, string key)
        {
            var labels = new Dictionary<string, string>
            {
                { "GET", "Download" }, { "PUT", "Upload" }, { "LIST", "List" }, { "STAT", "Get info" },
                { "FOLDER", "New folder" }, { "DELETE", "Delete" }, { "MOVE", "Move" }, { "COMMENT", "Comment" },
                { "TYPE", "Folder type" }, { "MSG", "Private message" }, { "INFO", "Get info" }, { "KICK", "Kick" },
                { "BAN", "Ban" }, { "TOPIC", "Topic" }, { "BROADCAST", "Broadcast" }, { "POST", "Post news" },
                { "CLEARNEWS", "Clear news" }, { "CREATEUSER", "Create account" }, { "CREATEGROUP", "Create group" },
                { "EDITUSER", "Edit account" }, { "EDITGROUP", "Edit group" }, { "DELETEUSER", "Delete account" },
                { "DELETEGROUP", "Delete group" }, { "READUSER", "Read account" }, { "READGROUP", "Read group" },
                { "USERS", "List accounts" }, { "GROUPS", "List groups" }, { "SEARCH", "Search" },
                { "INVITE", "Invite" }, { "JOIN", "Join" }, { "DECLINE", "Decline" }, { "LEAVE", "Leave" },
                { "SAY", "Chat" }, { "ME", "Chat" }, { "WHO", "User list" }, { "NEWS", "News" }, { "PRIVCHAT", "Private chat" },
                { "NICK", "Nick" }, { "STATUS", "Status" }, { "ICON", "Icon" },
            };
            string label;
            if (!labels.TryGetValue(name, out label)) label = name;
            return string.IsNullOrEmpty(key) ? label : label + " " + key;
        }

        // MARK: Chat

        public void Say(string text, uint room = Wired.PublicChat)
        {
            foreach (var line in (text ?? "").Split(new[] { "\r\n", "\n", "\r" }, StringSplitOptions.RemoveEmptyEntries))
                Send("SAY", "", room.ToString(), line);
        }

        public void Action(string text, uint room = Wired.PublicChat)
        {
            if (string.IsNullOrEmpty(text)) return;
            Send("ME", "", room.ToString(), text);
        }

        public void SetTopic(string text, uint room = Wired.PublicChat) => Send("TOPIC", "", room.ToString(), text ?? "");

        public void Broadcast(string text)
        {
            if (string.IsNullOrEmpty(text)) return;
            Send("BROADCAST", "", text);
        }

        public void SendPrivateMessage(string text, uint userId)
        {
            if (string.IsNullOrEmpty(text)) return;
            Send("MSG", NickOf(userId), userId.ToString(), text);
            var c = OpenConversation(userId);
            c.Messages.Add(new PrivateMessage { Date = DateTime.Now, Incoming = false, Text = text });
            ConversationChanged?.Invoke(userId);
        }

        /// <summary>Makes sure a conversation exists (for opening an empty thread).</summary>
        public Conversation OpenConversation(uint userId)
        {
            var c = Conversations.FirstOrDefault(x => x.UserId == userId);
            if (c != null) return c;
            c = new Conversation { UserId = userId, Nick = NickOf(userId) };
            Conversations.Add(c);
            ConversationsChanged?.Invoke();
            return c;
        }

        public void CloseConversation(uint userId)
        {
            Conversations.RemoveAll(c => c.UserId == userId);
            ConversationsChanged?.Invoke();
        }

        public void MarkRoomRead(uint id)
        {
            ChatRoom room;
            if (!Rooms.TryGetValue(id, out room) || room.Unread == 0) return;
            room.Unread = 0;
            RoomsChanged?.Invoke();
        }

        public void MarkConversationRead(uint id)
        {
            var c = Conversations.FirstOrDefault(x => x.UserId == id);
            if (c == null || c.Unread == 0) return;
            c.Unread = 0;
            ConversationsChanged?.Invoke();
        }

        public void ClearChat(uint roomId)
        {
            ChatRoom room;
            if (Rooms.TryGetValue(roomId, out room))
            {
                room.Lines.Clear();
                ChatCleared?.Invoke(roomId);
            }
        }

        /// <summary>Creates a private chat, optionally inviting someone straight away.</summary>
        public void StartPrivateChat(uint? inviting = null)
        {
            privateChatInvites.Enqueue(inviting);
            Send("PRIVCHAT", "");
        }

        public void Invite(uint userId, uint room) => Send("INVITE", NickOf(userId), userId.ToString(), room.ToString());

        public void Accept(Invitation invitation)
        {
            Invitations.RemoveAll(i => i.Chat == invitation.Chat);
            Rooms[invitation.Chat] = new ChatRoom(invitation.Chat);
            Send("JOIN", "", invitation.Chat.ToString());
            Send("WHO", invitation.Chat.ToString(), invitation.Chat.ToString());
            RoomsChanged?.Invoke();
        }

        public void Decline(Invitation invitation)
        {
            Invitations.RemoveAll(i => i.Chat == invitation.Chat);
            Send("DECLINE", "", invitation.Chat.ToString());
        }

        public void Leave(uint room)
        {
            if (room == Wired.PublicChat) return;
            Send("LEAVE", "", room.ToString());
            Rooms.Remove(room);
            RoomsChanged?.Invoke();
        }

        // MARK: Identity

        public void SetNick(string nick)
        {
            Nick = nick;
            if (Status == ConnectionStatus.Connected) Send("NICK", "", nick);
        }

        public void SetStatus(string text)
        {
            StatusText = text ?? "";
            if (Status == ConnectionStatus.Connected && ServerSupportsWired11) Send("STATUS", "", StatusText);
        }

        public void SetImage(byte[] png)
        {
            Image = png;
            if (Status == ConnectionStatus.Connected && ServerSupportsWired11) Send("ICON", "", Icon.ToString(), png != null ? Convert.ToBase64String(png) : "");
        }

        // MARK: Users

        public void GetInfo(uint userId, Action<UserInfo> completion)
        {
            List<Action<UserInfo>> list;
            if (!infoCallbacks.TryGetValue(userId, out list)) infoCallbacks[userId] = list = new List<Action<UserInfo>>();
            list.Add(completion);
            Send("INFO", userId.ToString(), userId.ToString());
        }

        public void Kick(uint userId, string reason) => Send("KICK", NickOf(userId), userId.ToString(), reason ?? "");
        public void Ban(uint userId, string reason) => Send("BAN", NickOf(userId), userId.ToString(), reason ?? "");

        // MARK: News

        /// <summary>
        /// Servers differ in the order they send news (the spec says oldest first,
        /// classic servers send newest first), so order by each post's date. Posts from
        /// the same second keep the server's own order; without dates, the server's
        /// order is taken as oldest first, per the spec.
        /// </summary>
        public static List<NewsPost> NewestFirst(List<NewsPost> posts)
        {
            if (posts.Count == 0 || posts.Any(p => !p.Date.HasValue))
            {
                var reversed = new List<NewsPost>(posts);
                reversed.Reverse();
                return reversed;
            }
            bool serverSentNewestFirst = posts[0].Date.Value > posts[posts.Count - 1].Date.Value;
            return posts
                .Select((post, index) => new { post, index })
                .OrderByDescending(x => x.post.Date.Value)
                .ThenBy(x => serverSentNewestFirst ? x.index : -x.index)
                .Select(x => x.post)
                .ToList();
        }

        public void ReloadNews()
        {
            // A list that is arriving is left to arrive.
            if (newsListsUnderWay == 0) pendingNews = null;
            newsListsUnderWay++;
            Send("NEWS", "");
        }

        public void PostNews(string text)
        {
            if (string.IsNullOrEmpty(text)) return;
            Send("POST", "", text);
        }

        public void ClearNews()
        {
            Send("CLEARNEWS", "");
            News.Clear();
            NewsChanged?.Invoke();
        }

        // MARK: Files

        public void List(string path, Action<DirectoryListing> completion = null)
        {
            if (completion != null)
            {
                List<Action<DirectoryListing>> list;
                if (!listCallbacks.TryGetValue(path, out list)) listCallbacks[path] = list = new List<Action<DirectoryListing>>();
                list.Add(completion);
            }
            // What has arrived for an earlier LIST of this path stays: its 411
            // is still to come, and answers everyone who is waiting.
            DirectoryListing listing;
            if (Listings.TryGetValue(path, out listing)) listing.Loading = true;
            else Listings[path] = new DirectoryListing();
            Send("LIST", path, path);
            ListingChanged?.Invoke(path);
        }

        /// <summary><paramref name="completion"/> gets the info, or null and an error message.</summary>
        public void Stat(string path, Action<RemoteFileInfo, string> completion)
        {
            List<Action<RemoteFileInfo, string>> list;
            if (!statCallbacks.TryGetValue(path, out list)) statCallbacks[path] = list = new List<Action<RemoteFileInfo, string>>();
            list.Add(completion);
            Send("STAT", path, path);
        }

        public void Search(string query)
        {
            if (string.IsNullOrEmpty(query))
            {
                ClearSearch();
                return;
            }
            SearchResults = null;
            pendingSearch = new List<FileItem>();
            Searching = true;
            searchesUnderWay++;
            Send("SEARCH", "", query);
            SearchChanged?.Invoke();
        }

        public void ClearSearch()
        {
            SearchResults = null;
            Searching = false;
            SearchChanged?.Invoke();
        }

        public void CreateFolder(string path)
        {
            Send("FOLDER", path, path);
            List(WiredPath.Parent(path));
        }

        public void Delete(string path)
        {
            Send("DELETE", path, path);
            List(WiredPath.Parent(path));
        }

        public void Move(string from, string to)
        {
            Send("MOVE", from, from, to);
            List(WiredPath.Parent(from));
            if (WiredPath.Parent(to) != WiredPath.Parent(from)) List(WiredPath.Parent(to));
        }

        public void SetComment(string comment, string path) => Send("COMMENT", path, path, comment ?? "");

        public void SetFolderType(FileKind kind, string path)
        {
            if (!kind.IsFolder()) return;
            Send("TYPE", path, path, ((int)kind).ToString());
            List(WiredPath.Parent(path));
        }

        // MARK: Accounts

        public void ReloadAccounts()
        {
            pendingUserAccounts = new List<string>();
            pendingGroupAccounts = new List<string>();
            Send("USERS", "");
            Send("GROUPS", "");
        }

        /// <summary><paramref name="completion"/> gets the account, or null and an error message.</summary>
        public void ReadAccount(string name, bool group, Action<AccountSpec, string> completion)
        {
            var key = (group ? "g:" : "u:") + name;
            List<Action<AccountSpec, string>> list;
            if (!accountCallbacks.TryGetValue(key, out list)) accountCallbacks[key] = list = new List<Action<AccountSpec, string>>();
            list.Add(completion);
            Send(group ? "READGROUP" : "READUSER", name, name);
        }

        /// <summary>
        /// Creates or edits an account. For users, <paramref name="newPassword"/> replaces the
        /// password when not null ("" for no password); null keeps the current one.
        /// </summary>
        public void SaveAccount(AccountSpec spec, bool isNew, string newPassword = null)
        {
            if (spec.IsGroup)
            {
                Send(isNew ? "CREATEGROUP" : "EDITGROUP", spec.Name, new[] { spec.Name }.Concat(spec.Privileges.Fields).ToArray());
            }
            else
            {
                var pw = newPassword == null ? spec.Password : (newPassword.Length == 0 ? "" : Wired.Sha1Hex(newPassword));
                Send(isNew ? "CREATEUSER" : "EDITUSER", spec.Name,
                     new[] { spec.Name, pw, spec.Group ?? "" }.Concat(spec.Privileges.Fields).ToArray());
            }
            if (isNew) ReloadAccounts();
        }

        public void DeleteAccount(string name, bool group)
        {
            Send(group ? "DELETEGROUP" : "DELETEUSER", name, name);
            ReloadAccounts();
        }

        // MARK: Transfers

        /// <summary>Downloads a file, or a folder with everything in it, into <paramref name="folder"/>.</summary>
        public void Download(FileItem item, string folder = null)
        {
            var destination = folder ?? DownloadsFolder;
            if (item.Kind.IsFolder()) DownloadFolder(item.Path, Path.Combine(destination, SafeName(item.Name)));
            else DownloadFile(item.Path, item.Size, destination);
        }

        /// <summary>Strips characters Windows doesn't allow in file names.</summary>
        public static string SafeName(string name)
        {
            foreach (var c in Path.GetInvalidFileNameChars()) name = name.Replace(c, '_');
            return name.Length == 0 ? "_" : name;
        }

        private void DownloadFolder(string path, string local)
        {
            try
            {
                Directory.CreateDirectory(local);
            }
            catch (Exception e)
            {
                // A chain of folders nested without end stops here too, once
                // the local path is too long.
                Notify(new SessionNotification { Kind = NotificationKind.Error, Text = DescribeCommand("GET", path) + ": " + e.Message });
                return;
            }
            List(path, listing => { foreach (var item in listing.Items) Download(item, local); });
        }

        private void DownloadFile(string path, long size, string folder)
        {
            Directory.CreateDirectory(folder);
            var basePath = Path.Combine(folder, SafeName(WiredPath.Name(path)));
            var destination = basePath;
            var partial = basePath + Wired.PartialSuffix;
            // A partial file that is lying there is picked up to be resumed,
            // unless a download under way is writing it. Otherwise the download
            // gets a name that neither exists nor is spoken for.
            string[] names = File.Exists(partial) ? DownloadNames.Claim(destination, partial) : null;
            for (int n = 1; names == null; n++)
            {
                destination = n == 1 ? basePath : Numbered(basePath, n);
                partial = destination + Wired.PartialSuffix;
                if (!File.Exists(destination) && !Directory.Exists(destination)) names = DownloadNames.Claim(destination, partial);
            }

            var item = new TransferItem { Kind = TransferKind.Download, RemotePath = path, LocalPath = destination, Size = size };
            Transfers.Add(item);
            runtime[item.Id] = new Runtime { PartialPath = partial, Names = names };
            TransfersChanged?.Invoke();

            long partialSize = Wired.FileSize(partial);
            if (!File.Exists(partial) || partialSize < Wired.ChecksumLength || partialSize > size)
            {
                RequestDownload(item, 0);
                return;
            }
            // Resume if the partial file matches the start of the remote one.
            Stat(path, (info, error) =>
            {
                if (info == null) { RequestDownload(item, 0); return; }
                ThreadPool.QueueUserWorkItem(_ =>
                {
                    var local = Wired.Checksum(partial);
                    post(() => RequestDownload(item, local == info.Checksum ? partialSize : 0));
                });
            });
        }

        private void RequestDownload(TransferItem item, long offset)
        {
            if (item.State != TransferState.Preparing) return;
            item.Offset = offset;
            item.Transferred = offset;
            MarkAsked(item);
            Send("GET", item.RemotePath, item.RemotePath, offset.ToString());
            TransferChanged?.Invoke(item);
        }

        private void MarkAsked(TransferItem item)
        {
            Runtime rt;
            if (runtime.TryGetValue(item.Id, out rt)) rt.Asked = ++transfersAsked;
        }

        /// <summary>Uploads a file or a whole folder into the remote folder <paramref name="directory"/>.</summary>
        public void Upload(string local, string directory)
        {
            var name = Path.GetFileName(local.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
            var remote = WiredPath.Join(directory, name);
            if (Directory.Exists(local))
            {
                quietFolders.Add(remote);
                Send("FOLDER", remote, remote);
                foreach (var child in Directory.GetFileSystemEntries(local))
                {
                    var attributes = File.GetAttributes(child);
                    if ((attributes & (FileAttributes.Hidden | FileAttributes.System)) != 0) continue;
                    Upload(child, remote);
                }
                return;
            }
            if (!File.Exists(local)) return;

            var item = new TransferItem { Kind = TransferKind.Upload, RemotePath = remote, LocalPath = local, Size = Wired.FileSize(local) };
            Transfers.Add(item);
            runtime[item.Id] = new Runtime();
            TransfersChanged?.Invoke();
            ThreadPool.QueueUserWorkItem(_ =>
            {
                var checksum = Wired.Checksum(local);
                post(() =>
                {
                    if (item.State != TransferState.Preparing) return;
                    MarkAsked(item);
                    Send("PUT", remote, remote, item.Size.ToString(), checksum);
                });
            });
        }

        public void Cancel(TransferItem item)
        {
            if (!item.IsActive) return;
            item.State = TransferState.Cancelled;
            DropRuntime(item.Id)?.Connection?.Cancel();
            TransferChanged?.Invoke(item);
        }

        public void RemoveTransfer(TransferItem item)
        {
            Cancel(item);
            Transfers.Remove(item);
            TransfersChanged?.Invoke();
        }

        public void ClearFinishedTransfers()
        {
            Transfers.RemoveAll(t => !t.IsActive);
            TransfersChanged?.Invoke();
        }

        /// <summary>
        /// The transfer of <paramref name="path"/> an answer from the server is
        /// for: of those whose GET or PUT is out and has no 400 yet, the one
        /// that asked first. The server names only the path, and answers in
        /// the order it was asked.
        /// </summary>
        private TransferItem WaitingTransfer(string path, TransferKind? kind = null, bool queued = true)
        {
            TransferItem first = null;
            int firstAsked = 0;
            foreach (var t in Transfers)
            {
                if (t.RemotePath != path || (kind.HasValue && t.Kind != kind.Value)) continue;
                if (t.State != TransferState.Preparing && !(queued && t.State == TransferState.Queued)) continue;
                Runtime rt;
                if (!runtime.TryGetValue(t.Id, out rt) || rt.Asked == 0) continue;
                if (first == null || rt.Asked < firstAsked)
                {
                    first = t;
                    firstAsked = rt.Asked;
                }
            }
            return first;
        }

        private void OnTransferQueued(WiredMessage m)
        {
            var t = WaitingTransfer(m[0]);
            if (t == null) return;
            t.State = TransferState.Queued;
            t.QueuePosition = m.Int(1);
            TransferChanged?.Invoke(t);
        }

        private void OnTransferReady(WiredMessage m)
        {
            var t = WaitingTransfer(m[0]);
            if (t == null) return;
            long offset = m.Long(1);
            var key = m[2];
            Runtime rt;
            if (!runtime.TryGetValue(t.Id, out rt)) runtime[t.Id] = rt = new Runtime();
            // The server picks the offset, but only within what is known to be
            // good: for a download, the part of the partial file that was asked
            // to be kept; for an upload, the file itself.
            long limit = t.Kind == TransferKind.Download
                ? Math.Min(t.Offset, rt.PartialPath != null ? Wired.FileSize(rt.PartialPath) : 0)
                : t.Size;
            if (offset < 0 || offset > limit)
            {
                t.State = TransferState.Failed;
                t.Error = "The server wants to continue at byte " + offset + ", which can't be right.";
                DropRuntime(t.Id);
                TransferChanged?.Invoke(t);
                return;
            }
            // The server's transfer port, at the address the control connection
            // reached the server by.
            var address = this.connection?.RemoteAddress;
            if (address == null || Port >= ushort.MaxValue)
            {
                t.State = TransferState.Failed;
                t.Error = "There is no transfer port to connect to.";
                DropRuntime(t.Id);
                TransferChanged?.Invoke(t);
                return;
            }
            t.State = TransferState.Connecting;
            t.Offset = offset;
            t.Transferred = offset;

            var connection = new DataConnection();
            rt.Connection = connection;
            rt.Start = DateTime.UtcNow;
            TransferChanged?.Invoke(t);

            // Network threads add to rt.Pending; progress reaches the UI a few times a second.
            Action<long> progress = bytes =>
            {
                Interlocked.Add(ref rt.Pending, bytes);
                if (Interlocked.Exchange(ref rt.Scheduled, 1) == 0)
                    System.Threading.Tasks.Task.Delay(200).ContinueWith(_ => post(() => FlushProgress(t, rt)));
            };

            // Not as a subtraction first: a download's size comes from the server's listing.
            long remaining = t.Size > offset ? t.Size - offset : 0;
            var task = t.Kind == TransferKind.Download
                ? connection.DownloadAsync(address, Host, Port + 1, key, rt.PartialPath, offset, remaining, progress)
                : connection.UploadAsync(address, Host, Port + 1, key, t.LocalPath, offset, remaining, progress);
            task.ContinueWith(done => post(() =>
            {
                FlushProgress(t, rt);
                TransferFinished(t, rt, done.IsFaulted ? done.Exception.GetBaseException() : null);
            }));
        }

        private void FlushProgress(TransferItem t, Runtime rt)
        {
            Interlocked.Exchange(ref rt.Scheduled, 0);
            long bytes = Interlocked.Exchange(ref rt.Pending, 0);
            if (bytes == 0 || !t.IsActive) return;
            t.Transferred += bytes;
            if (t.State == TransferState.Connecting) t.State = TransferState.Running;
            double elapsed = (DateTime.UtcNow - rt.Start).TotalSeconds;
            if (elapsed > 0.3) t.Speed = (t.Transferred - t.Offset) / elapsed;
            TransferChanged?.Invoke(t);
        }

        private void TransferFinished(TransferItem t, Runtime rt, Exception error)
        {
            Runtime current;
            if (!runtime.TryGetValue(t.Id, out current) || current != rt) return; // cancelled meanwhile
            DropRuntime(t.Id);
            if (!t.IsActive) return;
            if (error != null)
            {
                t.State = TransferState.Failed;
                t.Error = error is OperationCanceledException ? "Stopped" : error.Message;
            }
            else
            {
                if (t.Kind == TransferKind.Download)
                {
                    try
                    {
                        var destination = UniquePath(t.LocalPath);
                        File.Move(rt.PartialPath, destination);
                        t.LocalPath = destination;
                    }
                    catch (Exception e)
                    {
                        t.State = TransferState.Failed;
                        t.Error = "Couldn't save the file: " + e.Message;
                        TransferChanged?.Invoke(t);
                        return;
                    }
                }
                t.Transferred = t.Size;
                t.State = TransferState.Finished;
                if (t.Kind == TransferKind.Upload) List(WiredPath.Parent(t.RemotePath));
            }
            TransferChanged?.Invoke(t);
        }

        /// <summary>"name 2.ext", "name 3.ext" … next to <paramref name="path"/>.</summary>
        private static string Numbered(string path, int n)
        {
            var dir = Path.GetDirectoryName(path) ?? "";
            return Path.Combine(dir, Path.GetFileNameWithoutExtension(path) + " " + n + Path.GetExtension(path));
        }

        public static string UniquePath(string path)
        {
            if (!File.Exists(path) && !Directory.Exists(path)) return path;
            for (int n = 2; ; n++)
            {
                var candidate = Numbered(path, n);
                if (!File.Exists(candidate) && !Directory.Exists(candidate)) return candidate;
            }
        }
    }

    /// <summary>
    /// The local files that downloads under way are going to write, for every
    /// session in the process: each window has its own session, and they share
    /// the downloads folder. A download that hasn't started has written nothing
    /// yet, so these names can't be found by looking at the disk.
    /// </summary>
    internal static class DownloadNames
    {
        private static readonly HashSet<string> taken = new HashSet<string>();

        /// <summary>Two spellings that name one file on a volume that ignores case share a key.</summary>
        private static string Key(string path)
        {
            try { path = Path.GetFullPath(path); }
            catch (Exception) { }   // a path the system won't take is its own key
            return path.ToUpperInvariant();
        }

        /// <summary>
        /// Takes all of <paramref name="paths"/> and returns what to give back to
        /// <see cref="Release"/>, or takes none and returns null if one of them is taken.
        /// </summary>
        public static string[] Claim(params string[] paths)
        {
            var keys = paths.Select(path => Key(path)).ToArray();
            lock (taken)
            {
                foreach (var key in keys)
                {
                    if (taken.Contains(key)) return null;
                }
                foreach (var key in keys) taken.Add(key);
            }
            return keys;
        }

        public static void Release(string[] keys)
        {
            if (keys == null) return;
            lock (taken)
            {
                foreach (var key in keys) taken.Remove(key);
            }
        }
    }
}
