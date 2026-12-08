using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Windows.Forms;
using Swirl.Core;

namespace Swirl.Windows
{
    /// <summary>One window = one connection: the connect screen, then the server's tabs.</summary>
    internal sealed class MainForm : Form
    {
        public WiredSession Session { get; }

        private readonly ConnectPanel connectPanel;
        private readonly TabControl tabs;
        private readonly TabPage chatPage, messagesPage, newsPage, filesPage, transfersPage, accountsPage;
        private readonly ChatPanel publicChat;
        private readonly MessagesPanel messages;
        private readonly FilesPanel files;
        private readonly TransfersPanel transfers;
        private readonly Dictionary<uint, TabPage> privatePages = new Dictionary<uint, TabPage>();
        private readonly ToolStripStatusLabel statusLabel;
        private readonly ToolStripMenuItem disconnectItem;
        private readonly PictureBox bannerBox;
        private readonly ToolStripMenuItem bookmarksMenu;
        private readonly Panel reconnectBar;
        private readonly Label reconnectLabel;
        /// <summary>A transfer has finished and the sound for that hasn't played yet.</summary>
        private bool transferSoundDue;
        private readonly Timer reconnectTicker;
        private bool wasConnected;
        private string lastAddress = "", lastLogin = "", lastPassword = "";

        public MainForm()
        {
            Text = "Swirl";
            Font = SystemFonts.MessageBoxFont;
            ClientSize = new Size(Dpi.S(980), Dpi.S(640));
            MinimumSize = new Size(Dpi.S(720), Dpi.S(460));
            StartPosition = FormStartPosition.WindowsDefaultLocation;
            Icon = AppIcon.Window;

            Session = new WiredSession(AppSettings.Nick, AppSettings.Status, AppSettings.Icon, AppSettings.DownloadsFolder, Post);

            // Menu
            var menu = new MenuStrip();
            var fileMenu = new ToolStripMenuItem("&File");
            fileMenu.DropDownItems.Add(new ToolStripMenuItem("&New Connection", null, (s, e) => SwirlContext.Current.NewWindow(), Keys.Control | Keys.N));
            disconnectItem = new ToolStripMenuItem("&Disconnect", null, (s, e) => Session.Disconnect(), Keys.Control | Keys.D) { Enabled = false };
            fileMenu.DropDownItems.Add(disconnectItem);
            fileMenu.DropDownItems.Add(new ToolStripSeparator());
            fileMenu.DropDownItems.Add(new ToolStripMenuItem("&Settings…", null, (s, e) => ShowSettings(), Keys.Control | Keys.Oemcomma) { ShortcutKeyDisplayString = "Ctrl+," });
            fileMenu.DropDownItems.Add(new ToolStripSeparator());
            fileMenu.DropDownItems.Add(new ToolStripMenuItem("&Close Window", null, (s, e) => Close(), Keys.Control | Keys.W));
            var helpMenu = new ToolStripMenuItem("&Help");
            helpMenu.DropDownItems.Add(new ToolStripMenuItem("&About Swirl", null, (s, e) => ShowAbout()));
            var viewMenu = new ToolStripMenuItem("&View");
            viewMenu.DropDownItems.Add(new ToolStripMenuItem("&Bigger Text", null, (s, e) => AppSettings.StepChatFontSize(1), Keys.Control | Keys.Oemplus) { ShortcutKeyDisplayString = "Ctrl++" });
            viewMenu.DropDownItems.Add(new ToolStripMenuItem("&Smaller Text", null, (s, e) => AppSettings.StepChatFontSize(-1), Keys.Control | Keys.OemMinus) { ShortcutKeyDisplayString = "Ctrl+-" });
            viewMenu.DropDownItems.Add(new ToolStripMenuItem("&Actual Size", null, (s, e) => AppSettings.StepChatFontSize(0), Keys.Control | Keys.D0) { ShortcutKeyDisplayString = "Ctrl+0" });
            viewMenu.DropDownItems.Add(new ToolStripSeparator());
            viewMenu.DropDownItems.Add(new ToolStripMenuItem("Chat &Font…", null, (s, e) => ShowSettings()));
            bookmarksMenu = new ToolStripMenuItem("&Bookmarks");
            menu.Items.Add(fileMenu);
            menu.Items.Add(viewMenu);
            menu.Items.Add(bookmarksMenu);
            menu.Items.Add(helpMenu);
            MainMenuStrip = menu;

            // Status bar
            var status = new StatusStrip();
            statusLabel = new ToolStripStatusLabel("Not connected") { Spring = true, TextAlign = ContentAlignment.MiddleLeft };
            status.Items.Add(statusLabel);

            // Tabs
            tabs = new TabControl { Dock = DockStyle.Fill, Padding = new Point(Dpi.S(12), Dpi.S(4)) };
            publicChat = new ChatPanel(this, Wired.PublicChat) { Dock = DockStyle.Fill };
            messages = new MessagesPanel(this) { Dock = DockStyle.Fill };
            files = new FilesPanel(this) { Dock = DockStyle.Fill };
            transfers = new TransfersPanel(this) { Dock = DockStyle.Fill };
            chatPage = Page("Chat", publicChat);
            messagesPage = Page("Messages", messages);
            newsPage = Page("News", new NewsPanel(this) { Dock = DockStyle.Fill });
            filesPage = Page("Files", files);
            transfersPage = Page("Transfers", transfers);
            accountsPage = Page("Accounts", new AccountsPanel(this) { Dock = DockStyle.Fill });
            tabs.TabPages.AddRange(new[] { chatPage, messagesPage, newsPage, filesPage, transfersPage });
            tabs.SelectedIndexChanged += (s, e) => TabSelected();

            bannerBox = new PictureBox { Dock = DockStyle.Top, Height = 0, SizeMode = PictureBoxSizeMode.Zoom, Visible = false };

            connectPanel = new ConnectPanel(this) { Dock = DockStyle.Fill };

            // Shown while a dropped connection is being re-established.
            reconnectLabel = new Label
            {
                Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleLeft, AutoEllipsis = true,
                ForeColor = Color.FromArgb(90, 60, 0), Padding = new Padding(Dpi.S(10), 0, 0, 0),
            };
            var reconnectNow = new Button { Text = "Reconnect Now", AutoSize = true, Margin = new Padding(Dpi.S(4), Dpi.S(5), Dpi.S(4), 0) };
            var giveUp = new Button { Text = "Disconnect", AutoSize = true, Margin = new Padding(Dpi.S(4), Dpi.S(5), Dpi.S(8), 0) };
            reconnectNow.Click += (s, e) => Session.ReconnectNow();
            giveUp.Click += (s, e) => Session.Disconnect();
            var reconnectButtons = new FlowLayoutPanel { Dock = DockStyle.Right, AutoSize = true, WrapContents = false, BackColor = Color.Transparent };
            reconnectButtons.Controls.Add(reconnectNow);
            reconnectButtons.Controls.Add(giveUp);
            reconnectBar = new Panel { Dock = DockStyle.Top, Height = Dpi.S(38), BackColor = Color.FromArgb(255, 243, 205), Visible = false };
            reconnectBar.Controls.Add(reconnectLabel);
            reconnectBar.Controls.Add(reconnectButtons);
            reconnectTicker = new Timer { Interval = 500 };
            reconnectTicker.Tick += (s, e) => UpdateReconnectBar();

            Controls.Add(tabs);
            Controls.Add(bannerBox);
            Controls.Add(reconnectBar);
            Controls.Add(connectPanel);
            Controls.Add(status);
            Controls.Add(menu);
            ShowConnected(false);

            Session.StatusChanged += OnStatusChanged;
            Session.RoomsChanged += SyncRooms;
            Session.ConversationsChanged += UpdateTabTitles;
            Session.TransfersChanged += UpdateTabTitles;
            Session.TransferChanged += t => UpdateTabTitles();
            Session.TransfersChanged += PlayTransferSoundIfDue;
            Session.TransferChanged += t =>
            {
                if (t.State == TransferState.Finished) transferSoundDue = true;
                PlayTransferSoundIfDue();
            };
            Session.Notification += n => BeginInvoke((Action)(() => ShowNotification(n)));
            AppSettings.Changed += ApplySettings;
            Bookmarks.Changed += BuildBookmarksMenu;
            BuildBookmarksMenu();
            FormClosed += (s, e) =>
            {
                reconnectTicker.Stop();
                AppSettings.Changed -= ApplySettings;
                Bookmarks.Changed -= BuildBookmarksMenu;
                Session.Disconnect();
            };
        }

        private void UpdateReconnectBar()
        {
            bool reconnecting = Session.IsReconnecting;
            if (reconnectBar.Visible != reconnecting) reconnectBar.Visible = reconnecting;
            if (!reconnecting)
            {
                reconnectTicker.Stop();
                return;
            }
            if (!reconnectTicker.Enabled) reconnectTicker.Start();
            var next = Session.NextReconnect;
            int seconds = next.HasValue ? (int)Math.Ceiling((next.Value - DateTime.Now).TotalSeconds) : 0;
            reconnectLabel.Text = "Connection to " + Session.Host + " lost. " +
                (seconds > 0 ? "Reconnecting in " + seconds + " s" : "Reconnecting now") +
                (Session.ReconnectAttempt > 1 ? " (attempt " + Session.ReconnectAttempt + ")" : "") + "…";
        }

        private static TabPage Page(string title, Control content)
        {
            var page = new TabPage(title) { UseVisualStyleBackColor = true };
            page.Controls.Add(content);
            return page;
        }

        /// <summary>Session callbacks hop onto the UI thread through here.</summary>
        private void Post(Action action)
        {
            if (IsDisposed || !IsHandleCreated) return;
            try { BeginInvoke(action); }
            catch (InvalidOperationException) { }
        }

        private void ShowConnected(bool connected)
        {
            SuspendLayout();
            connectPanel.Visible = !connected;
            tabs.Visible = connected;
            disconnectItem.Enabled = connected;
            if (!connected) bannerBox.Visible = false;
            ResumeLayout();
        }

        private void OnStatusChanged()
        {
            // Reconnecting counts as connected here, so the window keeps showing the server.
            bool connected = Session.IsOnline;
            UpdateReconnectBar();
            if (connected != wasConnected)
            {
                wasConnected = connected;
                ShowConnected(connected);
                if (connected)
                {
                    tabs.SelectedTab = chatPage;
                    files.Reset();
                    publicChat.FocusInput();
                }
                else
                {
                    connectPanel.Reset();
                    foreach (var page in privatePages.Values.ToList()) { tabs.TabPages.Remove(page); page.Dispose(); }
                    privatePages.Clear();
                }
            }
            connectPanel.UpdateStatus();

            var info = Session.ServerInfo;
            Text = connected && info != null ? info.Name + " — Swirl" : "Swirl";
            statusLabel.Text = Session.IsReconnecting ? "Reconnecting to " + Session.Host + "…"
                : connected
                ? (info?.Description ?? "") + "   •   " + Session.Users.Count + " user" + (Session.Users.Count == 1 ? "" : "s") + " online   •   " + Session.Host
                : "Not connected";

            if (connected && Session.Banner != null && !bannerBox.Visible)
            {
                try
                {
                    var image = Image.FromStream(new MemoryStream(Session.Banner));
                    bannerBox.Image = image;
                    bannerBox.Height = Math.Min(Dpi.S(80), image.Height);
                    bannerBox.Visible = true;
                }
                catch (ArgumentException) { }
            }

            if (bookmarksMenu.DropDownItems.Count > 0) bookmarksMenu.DropDownItems[0].Enabled = connected;

            bool admin = Session.Privileges.Has(PrivilegeKey.EditAccounts);
            if (connected && admin && !tabs.TabPages.Contains(accountsPage)) tabs.TabPages.Add(accountsPage);
            if ((!connected || !admin) && tabs.TabPages.Contains(accountsPage)) tabs.TabPages.Remove(accountsPage);
            UpdateTabTitles();
        }

        /// <summary>Adds and removes tabs for private chats.</summary>
        private void SyncRooms()
        {
            var rooms = Session.PrivateRooms.ToList();
            foreach (var room in rooms)
            {
                if (privatePages.ContainsKey(room.Id)) continue;
                var panel = new ChatPanel(this, room.Id) { Dock = DockStyle.Fill };
                var page = Page("Private Chat", panel);
                privatePages[room.Id] = page;
                tabs.TabPages.Insert(1 + privatePages.Count - 1, page);
            }
            foreach (var id in privatePages.Keys.ToList())
            {
                if (rooms.Any(r => r.Id == id)) continue;
                var page = privatePages[id];
                privatePages.Remove(id);
                tabs.TabPages.Remove(page);
                page.Dispose();
            }
            UpdateTabTitles();
        }

        private static string WithCount(string title, int count) => count > 0 ? title + " (" + count + ")" : title;

        private void UpdateTabTitles()
        {
            var publicRoom = Session.PublicRoom;
            Retitle(chatPage, WithCount("Chat", publicRoom?.Unread ?? 0));
            Retitle(messagesPage, WithCount("Messages", Session.Conversations.Sum(c => c.Unread)));
            Retitle(transfersPage, WithCount("Transfers", Session.Transfers.Count(t => t.IsActive)));
            foreach (var pair in privatePages)
            {
                ChatRoom room;
                if (!Session.Rooms.TryGetValue(pair.Key, out room)) continue;
                var others = room.Users.Where(u => u.Id != Session.MyId).Select(u => u.Nick).ToList();
                Retitle(pair.Value, WithCount(others.Count > 0 ? string.Join(", ", others) : "Private Chat", room.Unread));
            }
        }

        private static void Retitle(TabPage page, string title)
        {
            if (page.Text != title) page.Text = title;
        }

        private void TabSelected()
        {
            var page = tabs.SelectedTab;
            Session.ActiveRoom = null;
            Session.ActiveConversation = null;
            if (page == chatPage)
            {
                Session.ActiveRoom = Wired.PublicChat;
                Session.MarkRoomRead(Wired.PublicChat);
                publicChat.FocusInput();
            }
            else if (page == messagesPage)
            {
                messages.Activated();
            }
            else
            {
                foreach (var pair in privatePages)
                {
                    if (pair.Value != page) continue;
                    Session.ActiveRoom = pair.Key;
                    Session.MarkRoomRead(pair.Key);
                    ((ChatPanel)page.Controls[0]).FocusInput();
                }
            }
            UpdateTabTitles();
        }

        // MARK: Actions used by the panels

        public void OpenConversation(uint userId)
        {
            Session.OpenConversation(userId);
            tabs.SelectedTab = messagesPage;
            messages.Select(userId);
        }

        public void ShowUserInfo(uint userId)
        {
            // Show the dialog after the session has finished handling the reply.
            Session.GetInfo(userId, info => BeginInvoke((Action)(() =>
            {
                using (var form = new UserInfoForm(this, info)) form.ShowDialog(this);
            })));
        }

        public void ShowTransfers() => tabs.SelectedTab = transfersPage;

        public void SelectRoom(uint id)
        {
            if (id == Wired.PublicChat) tabs.SelectedTab = chatPage;
            else
            {
                TabPage page;
                if (privatePages.TryGetValue(id, out page)) tabs.SelectedTab = page;
            }
        }

        public bool IsShowingConversation(uint userId)
        {
            return ContainsFocus && tabs.SelectedTab == messagesPage && messages.SelectedUser == userId;
        }

        /// <summary>
        /// One sound for a folder or a batch of files: it waits until none of them is
        /// under way any more, however the last one ends.
        /// </summary>
        private void PlayTransferSoundIfDue()
        {
            if (!transferSoundDue || Session.Transfers.Any(t => t.IsActive)) return;
            transferSoundDue = false;
            Sounds.Play(SoundEvent.TransferFinished);
        }

        private void ShowNotification(SessionNotification n)
        {
            if (IsDisposed) return;
            switch (n.Kind)
            {
                case NotificationKind.Connected:
                    Sounds.Play(SoundEvent.Connected);
                    break;
                case NotificationKind.UserJoined:
                    Sounds.Play(SoundEvent.UserJoined);
                    break;
                case NotificationKind.UserLeft:
                    Sounds.Play(SoundEvent.UserLeft);
                    break;
                case NotificationKind.Chat:
                    Sounds.Play(SoundEvent.Chat);
                    break;
                case NotificationKind.PrivateMessage:
                    if (!IsShowingConversation(n.UserId))
                    {
                        Sounds.Play(SoundEvent.PrivateMessage);
                        if (!ContainsFocus) NativeMethods.Flash(this);
                    }
                    break;
                case NotificationKind.NewsPosted:
                    Sounds.Play(SoundEvent.NewsPosted);
                    break;
                case NotificationKind.Broadcast:
                    NativeMethods.Flash(this);
                    MessageBox.Show(this, n.Text, "Broadcast from " + n.Nick, MessageBoxButtons.OK, MessageBoxIcon.Information);
                    break;
                case NotificationKind.Invitation:
                    {
                        NativeMethods.Flash(this);
                        var answer = MessageBox.Show(this, n.Nick + " invited you to a private chat. Join it?", "Private Chat Invitation",
                                                     MessageBoxButtons.YesNo, MessageBoxIcon.Question);
                        if (Session.Status != ConnectionStatus.Connected) break;
                        if (answer == DialogResult.Yes)
                        {
                            Session.Accept(n.Invitation);
                            SelectRoom(n.Invitation.Chat);
                        }
                        else Session.Decline(n.Invitation);
                        break;
                    }
                case NotificationKind.Error:
                    MessageBox.Show(this, n.Text, "Server Error", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    break;
                case NotificationKind.Kicked:
                    MessageBox.Show(this, "By " + n.Nick + (string.IsNullOrEmpty(n.Text) ? "." : ": " + n.Text),
                                    n.Banned ? "You were banned" : "You were kicked", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    break;
                case NotificationKind.Disconnected:
                    MessageBox.Show(this, string.IsNullOrEmpty(n.Text) ? "The server closed the connection." : n.Text,
                                    "Disconnected", MessageBoxButtons.OK, MessageBoxIcon.Information);
                    break;
            }
        }

        // MARK: Bookmarks

        /// <summary>Called by the connect form so "Add Bookmark" knows what was used.</summary>
        public void RememberConnection(string address, string login, string password)
        {
            lastAddress = address;
            lastLogin = login;
            lastPassword = password;
        }

        /// <summary>Connects here if this window is free, otherwise in a new window.</summary>
        public void OpenBookmark(Bookmark b)
        {
            if (Session.Status == ConnectionStatus.Connected || Session.Status == ConnectionStatus.Connecting)
                SwirlContext.Current.NewWindow(b);
            else
                connectPanel.ConnectTo(b);
        }

        /// <summary>The menu is rebuilt whenever bookmarks change, so Ctrl+1–9 always work.</summary>
        private void BuildBookmarksMenu()
        {
            bookmarksMenu.DropDownItems.Clear();
            bookmarksMenu.DropDownItems.Add(new ToolStripMenuItem("&Add Bookmark for This Server…", null, (s, e) => AddBookmarkForCurrent(), Keys.Control | Keys.B)
            {
                Enabled = Session.Status == ConnectionStatus.Connected,
            });
            bookmarksMenu.DropDownItems.Add(new ToolStripSeparator());
            var all = Bookmarks.All;
            if (all.Count == 0)
            {
                bookmarksMenu.DropDownItems.Add(new ToolStripMenuItem("No Bookmarks") { Enabled = false });
                return;
            }
            for (int i = 0; i < all.Count; i++)
            {
                var b = all[i];
                var item = new ToolStripMenuItem(b.Name.Replace("&", "&&"), null, (s, e) => OpenBookmark(b))
                {
                    ToolTipText = (b.Login.Length > 0 ? b.Login + " @ " : "") + b.Address,
                };
                if (i < 9) item.ShortcutKeys = Keys.Control | (Keys.D1 + i);
                bookmarksMenu.DropDownItems.Add(item);
            }
        }

        private void AddBookmarkForCurrent()
        {
            if (Session.Status != ConnectionStatus.Connected || lastAddress.Length == 0) return;
            var existing = Bookmarks.Matching(lastAddress, lastLogin);
            if (existing != null)
            {
                if (MessageBox.Show(this, "This server is already bookmarked as \"" + existing.Name + "\". Update its saved password?",
                                    "Add Bookmark", MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes)
                    Bookmarks.Update(existing, lastPassword);
                return;
            }
            var suggested = Session.ServerInfo?.Name;
            if (string.IsNullOrWhiteSpace(suggested)) suggested = Session.Host;
            var name = InputDialog.Ask(this, "Add Bookmark", "Name for this bookmark:", suggested, "Save");
            if (!string.IsNullOrWhiteSpace(name)) Bookmarks.Add(name.Trim(), lastAddress, lastLogin, lastPassword);
        }

        private void ShowSettings()
        {
            using (var form = new SettingsForm()) form.ShowDialog(this);
        }

        /// <summary>Settings edits apply to open connections straight away.</summary>
        private void ApplySettings()
        {
            Session.DownloadsFolder = AppSettings.DownloadsFolder;
            if (AppSettings.Nick != Session.Nick) Session.SetNick(AppSettings.Nick);
            if (AppSettings.Status != Session.StatusText) Session.SetStatus(AppSettings.Status);
            var icon = AppSettings.Icon;
            bool same = (icon == null && Session.Image == null) ||
                        (icon != null && Session.Image != null && icon.SequenceEqual(Session.Image));
            if (!same) Session.SetImage(icon);
        }

        private void ShowAbout()
        {
            var info = Session.ServerInfo;
            var text = "Swirl for Windows 1.0\nA Wired 1.1 client.\n\n" + WiredSession.ClientVersion;
            if (Session.Status == ConnectionStatus.Connected && info != null)
                text += "\n\nConnected to " + info.Name + "\n" + info.AppVersion + "\nProtocol " + info.ProtocolVersion +
                        "\n" + info.FilesCount + " files, " + Format.Bytes(info.FilesSize) +
                        "\nUp since " + Format.Date(info.StartTime);
            MessageBox.Show(this, text, "About Swirl", MessageBoxButtons.OK, MessageBoxIcon.Information);
        }
    }

    /// <summary>The bookmarks list and address/login form shown until connected.</summary>
    internal sealed class ConnectPanel : UserControl
    {
        private readonly MainForm owner;
        private readonly TextBox address, login, password;
        private readonly Button connect, cancel, saveBookmark;
        private readonly Label message;
        private readonly ListBox bookmarkList;
        private readonly Label emptyHint;
        private bool filling;

        public ConnectPanel(MainForm owner)
        {
            this.owner = owner;

            // Left: bookmarks
            var heading = new Label
            {
                Text = "Bookmarks", Dock = DockStyle.Top, AutoSize = false, Height = Dpi.S(28),
                Font = new Font(SystemFonts.MessageBoxFont, FontStyle.Bold), TextAlign = ContentAlignment.MiddleLeft,
            };
            bookmarkList = new ListBox
            {
                Dock = DockStyle.Fill, IntegralHeight = false, BorderStyle = BorderStyle.None,
                DrawMode = DrawMode.OwnerDrawFixed, ItemHeight = Dpi.S(40),
            };
            bookmarkList.DrawItem += DrawBookmark;
            emptyHint = new Label
            {
                Text = "No bookmarks yet.\n\nFill in the form, then choose\n\"Save as Bookmark…\".",
                Dock = DockStyle.Fill, TextAlign = ContentAlignment.TopCenter, ForeColor = SystemColors.GrayText,
                Padding = new Padding(0, Dpi.S(20), 0, 0), BackColor = SystemColors.Window,
            };
            var deleteButton = new Button { Text = "Delete", AutoSize = true };
            var listButtons = new FlowLayoutPanel { Dock = DockStyle.Bottom, AutoSize = true, Padding = new Padding(0, Dpi.S(6), 0, 0) };
            listButtons.Controls.Add(deleteButton);
            var listHolder = new Panel { Dock = DockStyle.Fill, BorderStyle = BorderStyle.FixedSingle };
            listHolder.Controls.Add(bookmarkList);
            listHolder.Controls.Add(emptyHint);
            var left = new Panel { Dock = DockStyle.Left, Width = Dpi.S(250), Padding = new Padding(Dpi.S(10)) };
            left.Controls.Add(listHolder);
            left.Controls.Add(heading);
            left.Controls.Add(listButtons);

            // Right: the form, centred
            var title = new Label
            {
                Text = "Connect to a Wired Server",
                Font = new Font(SystemFonts.MessageBoxFont.FontFamily, 14f, FontStyle.Bold),
                AutoSize = true,
                Anchor = AnchorStyles.None,
                Margin = new Padding(0, 0, 0, Dpi.S(14)),
            };
            address = new TextBox { Width = Dpi.S(260), Text = AppSettings.LastAddress };
            login = new TextBox { Width = Dpi.S(260), Text = AppSettings.LastLogin };
            password = new TextBox { Width = Dpi.S(260), UseSystemPasswordChar = true };
            connect = new Button { Text = "Connect", AutoSize = true };
            cancel = new Button { Text = "Cancel", AutoSize = true, Visible = false };
            saveBookmark = new Button { Text = "Save as Bookmark…", AutoSize = true };
            message = new Label
            {
                AutoSize = true, ForeColor = Color.Firebrick, MaximumSize = new Size(Dpi.S(380), 0),
                Anchor = AnchorStyles.None, Margin = new Padding(0, Dpi.S(10), 0, 0),
            };
            var hint = new Label
            {
                Text = "Add \":port\" to the address if the server doesn't use port 2000.\nLeave login empty to sign in as guest.",
                AutoSize = true, ForeColor = SystemColors.GrayText, Anchor = AnchorStyles.None,
                Margin = new Padding(0, Dpi.S(16), 0, 0), TextAlign = ContentAlignment.MiddleCenter,
            };

            var grid = new TableLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 2, Anchor = AnchorStyles.None };
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            grid.Controls.Add(Caption("Address:"), 0, 0);
            grid.Controls.Add(address, 1, 0);
            grid.Controls.Add(Caption("Login:"), 0, 1);
            grid.Controls.Add(login, 1, 1);
            grid.Controls.Add(Caption("Password:"), 0, 2);
            grid.Controls.Add(password, 1, 2);
            var buttons = new FlowLayoutPanel
            {
                AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, FlowDirection = FlowDirection.RightToLeft,
                WrapContents = false, Anchor = AnchorStyles.Right, Margin = new Padding(0, Dpi.S(8), 0, 0),
            };
            buttons.Controls.Add(connect);
            buttons.Controls.Add(cancel);
            buttons.Controls.Add(saveBookmark);
            grid.Controls.Add(buttons, 0, 3);
            grid.SetColumnSpan(buttons, 2);

            var stack = new TableLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 1 };
            stack.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            stack.Controls.Add(title);
            stack.Controls.Add(grid);
            stack.Controls.Add(message);
            stack.Controls.Add(hint);
            var formArea = new Panel { Dock = DockStyle.Fill };
            formArea.Controls.Add(stack);

            Controls.Add(formArea);
            Controls.Add(new Label { Dock = DockStyle.Left, Width = 1, BackColor = SystemColors.ControlDark });
            Controls.Add(left);

            // Keep the form block centred in its area.
            EventHandler center = (s, e) =>
            {
                stack.Location = new Point(Math.Max(0, (formArea.ClientSize.Width - stack.Width) / 2),
                                           Math.Max(0, (formArea.ClientSize.Height - stack.Height) / 2 - Dpi.S(20)));
            };
            formArea.Resize += center;
            stack.SizeChanged += center;

            connect.Click += (s, e) => Connect();
            cancel.Click += (s, e) => { owner.Session.Disconnect(); Reset(); };
            saveBookmark.Click += (s, e) => SaveBookmark();
            deleteButton.Click += (s, e) => DeleteSelected();
            foreach (var box in new[] { address, login, password })
            {
                box.KeyDown += (s, e) =>
                {
                    if (e.KeyCode == Keys.Enter) { e.SuppressKeyPress = true; Connect(); }
                };
            }

            bookmarkList.SelectedIndexChanged += (s, e) => FillFromSelection();
            bookmarkList.DoubleClick += (s, e) => { if (Selected != null) Connect(); };
            bookmarkList.KeyDown += (s, e) =>
            {
                if (e.KeyCode == Keys.Enter && Selected != null) { e.SuppressKeyPress = true; Connect(); }
                else if (e.KeyCode == Keys.Delete && Selected != null) { e.SuppressKeyPress = true; DeleteSelected(); }
                else if (e.KeyCode == Keys.F2 && Selected != null) { e.SuppressKeyPress = true; Rename(Selected); }
            };
            bookmarkList.MouseDown += (s, e) =>
            {
                // Right-click selects the bookmark under the pointer before the menu opens.
                if (e.Button != MouseButtons.Right) return;
                int index = bookmarkList.IndexFromPoint(e.Location);
                if (index >= 0) bookmarkList.SelectedIndex = index;
            };
            var menu = new ContextMenuStrip();
            menu.Opening += (s, e) => BuildMenu(menu, e);
            bookmarkList.ContextMenuStrip = menu;

            Bookmarks.Changed += ReloadBookmarks;
            Disposed += (s, e) => Bookmarks.Changed -= ReloadBookmarks;
            ReloadBookmarks();

            VisibleChanged += (s, e) => { if (Visible) BeginInvoke((Action)(() => (address.Text.Length == 0 ? address : password).Focus())); };
        }

        private Bookmark Selected => bookmarkList.SelectedItem as Bookmark;

        private static Label Caption(string text)
        {
            return new Label { Text = text, AutoSize = true, Anchor = AnchorStyles.Right, Margin = new Padding(0, Dpi.S(6), Dpi.S(6), 0) };
        }

        private void DrawBookmark(object sender, DrawItemEventArgs e)
        {
            e.DrawBackground();
            if (e.Index < 0 || e.Index >= bookmarkList.Items.Count) return;
            var b = (Bookmark)bookmarkList.Items[e.Index];
            bool selected = (e.State & DrawItemState.Selected) != 0;
            var pad = Dpi.S(8);
            var top = new Rectangle(e.Bounds.X + pad, e.Bounds.Y + Dpi.S(3), e.Bounds.Width - pad * 2, e.Bounds.Height / 2);
            var bottom = new Rectangle(top.X, e.Bounds.Y + e.Bounds.Height / 2, top.Width, e.Bounds.Height / 2 - Dpi.S(3));
            using (var bold = new Font(e.Font, FontStyle.Bold))
                TextRenderer.DrawText(e.Graphics, b.Name, bold, top, selected ? SystemColors.HighlightText : SystemColors.WindowText,
                                      TextFormatFlags.Left | TextFormatFlags.Bottom | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            var detail = (b.Login.Length > 0 ? b.Login + " @ " : "") + b.Address;
            TextRenderer.DrawText(e.Graphics, detail, e.Font, bottom, selected ? SystemColors.HighlightText : SystemColors.GrayText,
                                  TextFormatFlags.Left | TextFormatFlags.Top | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            e.DrawFocusRectangle();
        }

        private void ReloadBookmarks()
        {
            var selectedId = Selected?.Id;
            filling = true;
            bookmarkList.BeginUpdate();
            bookmarkList.Items.Clear();
            foreach (var b in Bookmarks.All) bookmarkList.Items.Add(b);
            if (selectedId != null)
            {
                var again = Bookmarks.All.FirstOrDefault(b => b.Id == selectedId);
                if (again != null) bookmarkList.SelectedItem = again;
            }
            bookmarkList.EndUpdate();
            filling = false;
            emptyHint.Visible = bookmarkList.Items.Count == 0;
            bookmarkList.Visible = bookmarkList.Items.Count > 0;
        }

        private void FillFromSelection()
        {
            if (filling) return;
            var b = Selected;
            if (b == null) return;
            address.Text = b.Address;
            login.Text = b.Login;
            password.Text = Bookmarks.Password(b);
            message.Text = "";
        }

        private void BuildMenu(ContextMenuStrip menu, System.ComponentModel.CancelEventArgs e)
        {
            menu.Items.Clear();
            var b = Selected;
            if (b == null) { e.Cancel = true; return; }
            menu.Items.Add(new ToolStripMenuItem("Connect", null, (s, a) => Connect()) { Font = new Font(menu.Font, FontStyle.Bold) });
            menu.Items.Add(new ToolStripMenuItem("Connect in New Window", null, (s, a) => SwirlContext.Current.NewWindow(b)));
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(new ToolStripMenuItem("Rename…", null, (s, a) => Rename(b)));
            menu.Items.Add(new ToolStripMenuItem("Update with Current Details", null, (s, a) => UpdateBookmark(b)));
            menu.Items.Add(new ToolStripMenuItem("Move Up", null, (s, a) => Bookmarks.Move(b, -1)) { Enabled = bookmarkList.SelectedIndex > 0 });
            menu.Items.Add(new ToolStripMenuItem("Move Down", null, (s, a) => Bookmarks.Move(b, 1)) { Enabled = bookmarkList.SelectedIndex < bookmarkList.Items.Count - 1 });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(new ToolStripMenuItem("Delete…", null, (s, a) => DeleteSelected()));
        }

        private static string DefaultName(string addr)
        {
            var host = WiredSession.ParseAddress(addr).Item1;
            return host.Length > 0 ? host : addr;
        }

        private void SaveBookmark()
        {
            var addr = address.Text.Trim();
            if (addr.Length == 0)
            {
                MessageBox.Show(FindForm(), "Enter the server's address first.", "Save as Bookmark", MessageBoxButtons.OK, MessageBoxIcon.Information);
                address.Focus();
                return;
            }
            var name = InputDialog.Ask(FindForm(), "Save as Bookmark", "Name for this bookmark:", DefaultName(addr), "Save");
            if (string.IsNullOrWhiteSpace(name)) return;
            var b = Bookmarks.Add(name.Trim(), addr, login.Text.Trim(), password.Text);
            filling = true;
            bookmarkList.SelectedItem = Bookmarks.Find(b.Id);
            filling = false;
        }

        private void UpdateBookmark(Bookmark b)
        {
            var addr = address.Text.Trim();
            if (addr.Length == 0) return;
            b.Address = addr;
            b.Login = login.Text.Trim();
            Bookmarks.Update(b, password.Text);
        }

        private void Rename(Bookmark b)
        {
            var name = InputDialog.Ask(FindForm(), "Rename Bookmark", "New name:", b.Name, "Rename");
            if (string.IsNullOrWhiteSpace(name)) return;
            b.Name = name.Trim();
            Bookmarks.Update(b, null);
        }

        private void DeleteSelected()
        {
            var b = Selected;
            if (b == null) return;
            if (MessageBox.Show(FindForm(), "Delete the bookmark \"" + b.Name + "\"?", "Delete Bookmark",
                                MessageBoxButtons.OKCancel, MessageBoxIcon.Question) == DialogResult.OK)
                Bookmarks.Remove(b);
        }

        /// <summary>Fills the form from a bookmark and connects.</summary>
        public void ConnectTo(Bookmark b)
        {
            filling = true;
            bookmarkList.SelectedItem = Bookmarks.Find(b.Id);
            filling = false;
            address.Text = b.Address;
            login.Text = b.Login;
            password.Text = Bookmarks.Password(b);
            Connect();
        }

        private void Connect()
        {
            var addr = address.Text.Trim();
            if (addr.Length == 0 || owner.Session.Status == ConnectionStatus.Connecting) return;
            AppSettings.LastAddress = addr;
            AppSettings.LastLogin = login.Text.Trim();
            AppSettings.Save();
            owner.RememberConnection(addr, login.Text.Trim(), password.Text);
            SetBusy(true);
            message.Text = "Connecting to " + addr + "…";
            message.ForeColor = SystemColors.GrayText;
            owner.Session.Connect(addr, login.Text.Trim(), password.Text, (ok, error) => SetBusy(false));
        }

        private void SetBusy(bool busy)
        {
            address.Enabled = login.Enabled = password.Enabled = connect.Enabled = saveBookmark.Enabled = bookmarkList.Enabled = !busy;
            cancel.Visible = busy;
        }

        public void Reset()
        {
            SetBusy(false);
            UpdateStatus();
        }

        public void UpdateStatus()
        {
            var s = owner.Session;
            if (s.Status == ConnectionStatus.Failed)
            {
                message.Text = s.FailureMessage;
                message.ForeColor = Color.Firebrick;
            }
            else if (s.Status == ConnectionStatus.Disconnected)
            {
                message.Text = "";
            }
        }
    }
}
