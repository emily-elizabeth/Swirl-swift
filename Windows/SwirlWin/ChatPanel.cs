using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Linq;
using System.Windows.Forms;
using Swirl.Core;

namespace Swirl.Windows
{
    /// <summary>A chat transcript with its user list; used for public and private chats.</summary>
    internal sealed class ChatPanel : UserControl
    {
        private readonly MainForm owner;
        private readonly uint roomId;
        private readonly Label topicLabel;
        private readonly LinkLabel editTopic;
        private readonly Button leaveButton;
        private readonly RichTextBox transcript;
        private readonly SpellTextBox input;
        private readonly Panel inputHolder;
        private readonly UserList users;
        private string fontKey;

        private WiredSession Session => owner.Session;
        private ChatRoom Room { get { ChatRoom r; return Session.Rooms.TryGetValue(roomId, out r) ? r : null; } }

        public ChatPanel(MainForm owner, uint roomId)
        {
            this.owner = owner;
            this.roomId = roomId;

            topicLabel = new Label
            {
                Dock = DockStyle.Fill, AutoEllipsis = true, TextAlign = ContentAlignment.MiddleLeft, UseMnemonic = false,
                Margin = new Padding(0),
            };
            editTopic = new LinkLabel { Text = "Edit Topic", AutoSize = true, Anchor = AnchorStyles.Right, Margin = new Padding(Dpi.S(8), 0, Dpi.S(4), 0) };
            leaveButton = new Button
            {
                Text = "Leave Chat", AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Anchor = AnchorStyles.Right,
                Visible = roomId != Wired.PublicChat, Margin = new Padding(Dpi.S(4), 0, 0, 0), Padding = new Padding(Dpi.S(4), 0, Dpi.S(4), 0),
            };
            var topicBar = new TableLayoutPanel
            {
                Dock = DockStyle.Top, ColumnCount = 3, RowCount = 1, AutoSize = true,
                MinimumSize = new Size(0, Dpi.S(34)), Padding = new Padding(Dpi.S(8), Dpi.S(3), Dpi.S(6), Dpi.S(3)),
            };
            topicBar.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            topicBar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            topicBar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            topicBar.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            topicBar.Controls.Add(topicLabel, 0, 0);
            topicBar.Controls.Add(editTopic, 1, 0);
            topicBar.Controls.Add(leaveButton, 2, 0);

            transcript = new RichTextBox
            {
                Dock = DockStyle.Fill, ReadOnly = true, BorderStyle = BorderStyle.None, DetectUrls = true,
                BackColor = SystemColors.Window, HideSelection = false, ScrollBars = RichTextBoxScrollBars.Vertical,
            };
            input = new SpellTextBox { Dock = DockStyle.Bottom };
            inputHolder = new Panel { Dock = DockStyle.Bottom, Height = input.PreferredHeight + Dpi.S(12), Padding = new Padding(Dpi.S(6)) };
            inputHolder.Controls.Add(input);

            var left = new Panel { Dock = DockStyle.Fill };
            left.Controls.Add(transcript);
            left.Controls.Add(new Label { Dock = DockStyle.Top, Height = 1, BackColor = SystemColors.ControlDark });
            left.Controls.Add(topicBar);
            left.Controls.Add(inputHolder);

            users = new UserList(owner, roomId) { Dock = DockStyle.Fill };

            var split = new SplitContainer { Dock = DockStyle.Fill, FixedPanel = FixedPanel.Panel2 };
            split.Panel1.Controls.Add(left);
            split.Panel2.Controls.Add(users);
            Controls.Add(split);
            HandleCreated += (s, e) =>
            {
                try
                {
                    split.Panel2MinSize = Dpi.S(150);
                    split.SplitterDistance = Math.Max(split.Panel1MinSize, split.Width - Dpi.S(250));
                }
                catch (InvalidOperationException) { }
            };

            input.KeyDown += OnInputKey;
            transcript.LinkClicked += (s, e) => OpenLink(e.LinkText);
            editTopic.LinkClicked += (s, e) => EditTopic();
            leaveButton.Click += (s, e) => Session.Leave(roomId);

            Session.ChatLineAdded += OnLine;
            Session.ChatCleared += OnCleared;
            Session.TopicChanged += OnTopic;
            Session.StatusChanged += UpdateTopic;
            AppSettings.Changed += ApplyFont;
            Disposed += (s, e) =>
            {
                Session.ChatLineAdded -= OnLine;
                Session.ChatCleared -= OnCleared;
                Session.TopicChanged -= OnTopic;
                Session.StatusChanged -= UpdateTopic;
                AppSettings.Changed -= ApplyFont;
            };

            ApplyFont();
            UpdateTopic();
        }

        /// <summary>Uses the chat font from Settings, redrawing the transcript when it changes.</summary>
        private void ApplyFont()
        {
            if (fontKey == AppSettings.ChatFontKey) return;
            fontKey = AppSettings.ChatFontKey;
            transcript.Font = AppSettings.ChatFont;
            input.Font = AppSettings.ChatFont;
            inputHolder.Height = input.PreferredHeight + Dpi.S(12);
            transcript.Clear();
            var room = Room;
            if (room != null) foreach (var line in room.Lines) Append(line);
        }

        public void FocusInput()
        {
            if (IsHandleCreated) BeginInvoke((Action)(() => input.Focus()));
        }

        private void OnLine(uint room, ChatLine line)
        {
            if (room != roomId) return;
            Append(line);
            if (Visible && ContainsFocus) Session.MarkRoomRead(roomId);
        }

        private void OnCleared(uint room)
        {
            if (room == roomId) transcript.Clear();
        }

        private void OnTopic(uint room)
        {
            if (room == roomId) UpdateTopic();
        }

        private void UpdateTopic()
        {
            var topic = Room?.Topic;
            if (topic != null && topic.Text.Length > 0)
            {
                topicLabel.Text = topic.Text + "   — set by " + topic.Nick + (topic.Date.HasValue ? ", " + Format.Date(topic.Date) : "");
                topicLabel.ForeColor = SystemColors.ControlText;
            }
            else
            {
                topicLabel.Text = roomId == Wired.PublicChat ? "No topic" : "Private chat";
                topicLabel.ForeColor = SystemColors.GrayText;
            }
            editTopic.Visible = roomId != Wired.PublicChat || Session.Privileges.Has(PrivilegeKey.ChangeTopic);
            // Nothing can be sent while reconnecting; typed text stays put.
            input.ReadOnly = Session.Status != ConnectionStatus.Connected;
        }

        private void EditTopic()
        {
            var text = InputDialog.Ask(FindForm(), "Change Topic", "New topic:", Room?.Topic?.Text ?? "", "Set Topic", spellCheck: true);
            if (text != null) Session.SetTopic(text, roomId);
        }

        private void Append(ChatLine line)
        {
            var box = transcript;
            bool atEnd = box.SelectionStart >= box.TextLength - 1 || box.TextLength == 0;
            var baseFont = box.Font;
            box.SelectionStart = box.TextLength;
            box.SelectionLength = 0;
            if (box.TextLength > 0) box.AppendText("\n");

            Write(box, Format.Time(line.Date) + "  ", SystemColors.GrayText, baseFont);
            switch (line.Kind)
            {
                case ChatLineKind.Say:
                    Write(box, line.Nick + ": ", line.UserId == Session.MyId ? Color.RoyalBlue : SystemColors.WindowText, new Font(baseFont, FontStyle.Bold));
                    Write(box, line.Text, SystemColors.WindowText, baseFont);
                    break;
                case ChatLineKind.Action:
                    Write(box, "• " + line.Nick + " " + line.Text, SystemColors.WindowText, new Font(baseFont, FontStyle.Italic));
                    break;
                case ChatLineKind.Broadcast:
                    Write(box, "Broadcast from " + line.Nick + ": ", Color.DarkOrange, new Font(baseFont, FontStyle.Bold));
                    Write(box, line.Text, SystemColors.WindowText, baseFont);
                    break;
                default:
                    Write(box, line.Text, SystemColors.GrayText, baseFont);
                    break;
            }
            if (atEnd)
            {
                box.SelectionStart = box.TextLength;
                box.ScrollToCaret();
            }
        }

        private static void Write(RichTextBox box, string text, Color color, Font font)
        {
            box.SelectionStart = box.TextLength;
            box.SelectionLength = 0;
            box.SelectionColor = color;
            box.SelectionFont = font;
            box.AppendText(text);
        }

        private static void OpenLink(string link)
        {
            try { Process.Start(new ProcessStartInfo(link) { UseShellExecute = true }); }
            catch (Exception) { }
        }

        private void OnInputKey(object sender, KeyEventArgs e)
        {
            if (e.KeyCode != Keys.Enter) return;
            e.SuppressKeyPress = true;
            var text = input.Text.Trim();
            input.Clear();
            if (text.Length == 0) return;

            if (text.StartsWith("/") && !text.StartsWith("//"))
            {
                int space = text.IndexOf(' ');
                var command = (space < 0 ? text.Substring(1) : text.Substring(1, space - 1)).ToLowerInvariant();
                var argument = space < 0 ? "" : text.Substring(space + 1).Trim();
                switch (command)
                {
                    case "me": Session.Action(argument, roomId); return;
                    case "topic": Session.SetTopic(argument, roomId); return;
                    case "nick":
                        if (argument.Length > 0) { AppSettings.Nick = argument; AppSettings.Save(); }
                        return;
                    case "status":
                    case "away":
                        AppSettings.Status = argument;
                        AppSettings.Save();
                        return;
                    case "broadcast": Session.Broadcast(argument); return;
                    case "clear": Session.ClearChat(roomId); return;
                }
            }
            Session.Say(text.StartsWith("//") ? text.Substring(1) : text, roomId);
        }
    }

    /// <summary>The users in a chat, with the usual actions in a context menu.</summary>
    internal sealed class UserList : UserControl
    {
        private readonly MainForm owner;
        private readonly uint roomId;
        private readonly ListView list;
        private readonly ImageList images;
        private readonly Dictionary<uint, int> imageHashes = new Dictionary<uint, int>();

        private WiredSession Session => owner.Session;

        public UserList(MainForm owner, uint roomId)
        {
            this.owner = owner;
            this.roomId = roomId;
            images = new ImageList { ImageSize = new Size(Dpi.S(28), Dpi.S(28)), ColorDepth = ColorDepth.Depth32Bit };
            list = new ListView
            {
                Dock = DockStyle.Fill, View = View.Details, HeaderStyle = ColumnHeaderStyle.None, FullRowSelect = true,
                MultiSelect = false, SmallImageList = images, BorderStyle = BorderStyle.None, ShowItemToolTips = true,
            };
            list.Columns.Add("User", Dpi.S(200));
            list.Resize += (s, e) => { if (list.Columns.Count > 0) list.Columns[0].Width = Math.Max(Dpi.S(80), list.ClientSize.Width - 2); };
            Controls.Add(list);

            var menu = new ContextMenuStrip();
            menu.Opening += (s, e) => BuildMenu(menu, e);
            list.ContextMenuStrip = menu;
            list.DoubleClick += (s, e) =>
            {
                var user = Selected;
                if (user != null && user.Id != Session.MyId) owner.OpenConversation(user.Id);
            };

            Session.UsersChanged += OnUsersChanged;
            Session.StatusChanged += Reload;
            Disposed += (s, e) =>
            {
                Session.UsersChanged -= OnUsersChanged;
                Session.StatusChanged -= Reload;
            };
            Reload();
        }

        private User Selected
        {
            get
            {
                if (list.SelectedItems.Count == 0) return null;
                var id = (uint)list.SelectedItems[0].Tag;
                ChatRoom room;
                return Session.Rooms.TryGetValue(roomId, out room) ? room.User(id) : null;
            }
        }

        private void OnUsersChanged(uint room)
        {
            if (room == roomId) Reload();
        }

        private void Reload()
        {
            ChatRoom room;
            if (!Session.Rooms.TryGetValue(roomId, out room)) { list.Items.Clear(); return; }
            uint? selected = list.SelectedItems.Count > 0 ? (uint?)list.SelectedItems[0].Tag : null;

            list.BeginUpdate();
            list.Items.Clear();
            foreach (var user in room.Users)
            {
                var key = "u" + user.Id;
                int hash = user.Image == null ? 0 : user.Image.Length ^ (user.Image.Length > 16 ? BitConverter.ToInt32(user.Image, user.Image.Length / 2) : 1);
                int known;
                if (!imageHashes.TryGetValue(user.Id, out known) || known != hash || !images.Images.ContainsKey(key))
                {
                    if (images.Images.ContainsKey(key)) images.Images.RemoveByKey(key);
                    images.Images.Add(key, UserImages.Make(user.Image, images.ImageSize.Width));
                    imageHashes[user.Id] = hash;
                }
                var text = user.Nick + (user.Id == Session.MyId ? " (you)" : "") + (user.Status.Length > 0 ? "  —  " + user.Status : "");
                var item = new ListViewItem(text, key)
                {
                    Tag = user.Id,
                    ForeColor = user.Idle ? SystemColors.GrayText : user.Admin ? Color.Firebrick : SystemColors.WindowText,
                    ToolTipText = user.Nick + (user.Idle ? " (idle)" : "") + "\n" + user.Login + "@" + user.Ip,
                };
                list.Items.Add(item);
                if (selected == user.Id) item.Selected = true;
            }
            list.EndUpdate();
        }

        private void BuildMenu(ContextMenuStrip menu, System.ComponentModel.CancelEventArgs e)
        {
            menu.Items.Clear();
            var user = Selected;
            if (user == null) { e.Cancel = true; return; }
            bool isMe = user.Id == Session.MyId;
            var p = Session.Privileges;

            menu.Items.Add(Item("Send Message", !isMe, () => owner.OpenConversation(user.Id)));
            menu.Items.Add(Item("Get Info", p.Has(PrivilegeKey.GetUserInfo), () => owner.ShowUserInfo(user.Id)));
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(Item("Start Private Chat", !isMe, () => Session.StartPrivateChat(user.Id)));
            var rooms = Session.PrivateRooms.Where(r => r.User(user.Id) == null).ToList();
            if (rooms.Count > 0 && !isMe)
            {
                var invite = new ToolStripMenuItem("Invite to Private Chat");
                foreach (var room in rooms)
                {
                    var id = room.Id;
                    invite.DropDownItems.Add(Item(string.Join(", ", room.Users.Select(u => u.Nick)), true, () => Session.Invite(user.Id, id)));
                }
                menu.Items.Add(invite);
            }
            if (p.Has(PrivilegeKey.KickUsers) || p.Has(PrivilegeKey.BanUsers))
            {
                menu.Items.Add(new ToolStripSeparator());
                menu.Items.Add(Item("Kick…", !isMe && p.Has(PrivilegeKey.KickUsers), () => Remove(user, false)));
                menu.Items.Add(Item("Ban…", !isMe && p.Has(PrivilegeKey.BanUsers), () => Remove(user, true)));
            }
        }

        private static ToolStripMenuItem Item(string text, bool enabled, Action action)
        {
            var item = new ToolStripMenuItem(text) { Enabled = enabled };
            item.Click += (s, e) => action();
            return item;
        }

        private void Remove(User user, bool ban)
        {
            var reason = InputDialog.Ask(FindForm(), (ban ? "Ban " : "Kick ") + user.Nick, "Reason (optional):", "", ban ? "Ban" : "Kick", spellCheck: true);
            if (reason == null) return;
            if (ban) Session.Ban(user.Id, reason); else Session.Kick(user.Id, reason);
        }
    }

    /// <summary>Private message conversations, one per user.</summary>
    internal sealed class MessagesPanel : UserControl
    {
        private readonly MainForm owner;
        private readonly ListBox conversations;
        private readonly RichTextBox thread;
        private readonly SpellTextBox input;
        private readonly Label offline;
        private readonly Panel messageInputHolder;
        private bool syncing;
        private string fontKey;

        private WiredSession Session => owner.Session;
        public uint? SelectedUser { get; private set; }

        public MessagesPanel(MainForm owner)
        {
            this.owner = owner;
            conversations = new ListBox { Dock = DockStyle.Fill, IntegralHeight = false, BorderStyle = BorderStyle.None, ItemHeight = Dpi.S(22), DrawMode = DrawMode.OwnerDrawFixed };
            conversations.DrawItem += DrawConversation;
            var closeButton = new Button { Text = "Close Conversation", Dock = DockStyle.Bottom, AutoSize = true };
            var leftPanel = new Panel { Dock = DockStyle.Fill };
            leftPanel.Controls.Add(conversations);
            leftPanel.Controls.Add(closeButton);

            thread = new RichTextBox { Dock = DockStyle.Fill, ReadOnly = true, BorderStyle = BorderStyle.None, BackColor = SystemColors.Window, DetectUrls = true };
            input = new SpellTextBox { Dock = DockStyle.Bottom };
            offline = new Label { Dock = DockStyle.Bottom, ForeColor = SystemColors.GrayText, AutoSize = false, Height = Dpi.S(26), TextAlign = ContentAlignment.MiddleLeft, Visible = false };
            messageInputHolder = new Panel { Dock = DockStyle.Bottom, Height = input.PreferredHeight + Dpi.S(12), Padding = new Padding(Dpi.S(6)) };
            messageInputHolder.Controls.Add(input);
            var right = new Panel { Dock = DockStyle.Fill };
            right.Controls.Add(thread);
            right.Controls.Add(offline);
            right.Controls.Add(messageInputHolder);

            var split = new SplitContainer { Dock = DockStyle.Fill, FixedPanel = FixedPanel.Panel1 };
            split.Panel1.Controls.Add(leftPanel);
            split.Panel2.Controls.Add(right);
            Controls.Add(split);
            HandleCreated += (s, e) => { try { split.SplitterDistance = Dpi.S(200); } catch (InvalidOperationException) { } };

            conversations.SelectedIndexChanged += (s, e) =>
            {
                if (syncing) return;
                var c = conversations.SelectedItem as Conversation;
                ShowConversation(c?.UserId);
            };
            closeButton.Click += (s, e) =>
            {
                if (SelectedUser.HasValue) Session.CloseConversation(SelectedUser.Value);
                ShowConversation(null);
            };
            thread.LinkClicked += (s, e) => { try { System.Diagnostics.Process.Start(e.LinkText); } catch (Exception) { } };
            input.KeyDown += (s, e) =>
            {
                if (e.KeyCode != Keys.Enter) return;
                e.SuppressKeyPress = true;
                var text = input.Text.Trim();
                input.Clear();
                if (text.Length > 0 && SelectedUser.HasValue) Session.SendPrivateMessage(text, SelectedUser.Value);
            };

            Session.ConversationsChanged += ReloadList;
            Session.ConversationChanged += OnConversationChanged;
            Session.UsersChanged += OnUsersChanged;
            AppSettings.Changed += ApplyFont;
            Disposed += (s, e) =>
            {
                Session.ConversationsChanged -= ReloadList;
                Session.ConversationChanged -= OnConversationChanged;
                Session.UsersChanged -= OnUsersChanged;
                AppSettings.Changed -= ApplyFont;
            };
            ApplyFont();
            ReloadList();
            ShowConversation(null);
        }

        private void ApplyFont()
        {
            if (fontKey == AppSettings.ChatFontKey) return;
            fontKey = AppSettings.ChatFontKey;
            thread.Font = AppSettings.ChatFont;
            input.Font = AppSettings.ChatFont;
            messageInputHolder.Height = input.PreferredHeight + Dpi.S(12);
            RenderThread();
        }

        private void DrawConversation(object sender, DrawItemEventArgs e)
        {
            e.DrawBackground();
            if (e.Index < 0 || e.Index >= conversations.Items.Count) return;
            var c = (Conversation)conversations.Items[e.Index];
            bool selected = (e.State & DrawItemState.Selected) != 0;
            var color = selected ? SystemColors.HighlightText : Session.User(c.UserId) == null ? SystemColors.GrayText : SystemColors.WindowText;
            var font = c.Unread > 0 ? new Font(e.Font, FontStyle.Bold) : e.Font;
            var text = c.Nick + (c.Unread > 0 ? "  (" + c.Unread + ")" : "");
            TextRenderer.DrawText(e.Graphics, text, font, new Rectangle(e.Bounds.X + Dpi.S(6), e.Bounds.Y, e.Bounds.Width - Dpi.S(6), e.Bounds.Height),
                                  color, TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
            if (font != e.Font) font.Dispose();
        }

        public void Activated()
        {
            if (!SelectedUser.HasValue && Session.Conversations.Count > 0)
            {
                var first = Session.Conversations.FirstOrDefault(c => c.Unread > 0) ?? Session.Conversations[0];
                ShowConversation(first.UserId);
            }
            Session.ActiveConversation = SelectedUser;
            if (SelectedUser.HasValue) Session.MarkConversationRead(SelectedUser.Value);
            input.Focus();
        }

        public void Select(uint userId)
        {
            ReloadList();
            ShowConversation(userId);
        }

        private void ReloadList()
        {
            syncing = true;
            conversations.BeginUpdate();
            conversations.Items.Clear();
            foreach (var c in Session.Conversations) conversations.Items.Add(c);
            bool selectionLost = false;
            if (SelectedUser.HasValue)
            {
                var c = Session.Conversations.FirstOrDefault(x => x.UserId == SelectedUser.Value);
                if (c != null)
                {
                    conversations.SelectedItem = c;
                }
                else
                {
                    // The thread is gone, or a reconnect gave it another id:
                    // the id that was selected may belong to someone else next.
                    SelectedUser = null;
                    Session.ActiveConversation = null;
                    selectionLost = true;
                }
            }
            conversations.EndUpdate();
            syncing = false;
            conversations.Invalidate();
            if (selectionLost)
            {
                RenderThread();
                UpdateOnline();
            }
        }

        private void OnConversationChanged(uint userId)
        {
            if (SelectedUser == userId)
            {
                RenderThread();
                if (owner.IsShowingConversation(userId)) Session.MarkConversationRead(userId);
            }
            conversations.Invalidate();
        }

        private void OnUsersChanged(uint room)
        {
            if (room != Wired.PublicChat) return;
            UpdateOnline();
            conversations.Invalidate();
        }

        private void ShowConversation(uint? userId)
        {
            SelectedUser = userId;
            Session.ActiveConversation = userId;
            if (userId.HasValue) Session.MarkConversationRead(userId.Value);
            syncing = true;
            var c = userId.HasValue ? Session.Conversations.FirstOrDefault(x => x.UserId == userId.Value) : null;
            conversations.SelectedItem = c;
            syncing = false;
            RenderThread();
            UpdateOnline();
            if (userId.HasValue) input.Focus();
        }

        private void UpdateOnline()
        {
            var c = SelectedUser.HasValue ? Session.Conversations.FirstOrDefault(x => x.UserId == SelectedUser.Value) : null;
            bool online = c != null && Session.User(c.UserId) != null;
            input.Parent.Visible = online;
            offline.Visible = c != null && !online;
            offline.Text = c != null ? "   " + c.Nick + " is no longer online." : "";
        }

        private void RenderThread()
        {
            thread.Clear();
            var c = SelectedUser.HasValue ? Session.Conversations.FirstOrDefault(x => x.UserId == SelectedUser.Value) : null;
            if (c == null)
            {
                thread.SelectionColor = SystemColors.GrayText;
                thread.AppendText(Session.Conversations.Count == 0
                    ? "Double-click someone in the chat's user list to send them a message."
                    : "Pick a conversation on the left.");
                return;
            }
            var bold = new Font(thread.Font, FontStyle.Bold);
            foreach (var m in c.Messages)
            {
                if (thread.TextLength > 0) thread.AppendText("\n");
                thread.SelectionStart = thread.TextLength;
                thread.SelectionColor = SystemColors.GrayText;
                thread.SelectionFont = thread.Font;
                thread.AppendText(Format.Time(m.Date) + "  ");
                thread.SelectionColor = m.Incoming ? SystemColors.WindowText : Color.RoyalBlue;
                thread.SelectionFont = bold;
                thread.AppendText((m.Incoming ? c.Nick : "You") + ": ");
                thread.SelectionColor = SystemColors.WindowText;
                thread.SelectionFont = thread.Font;
                thread.AppendText(m.Text);
            }
            thread.SelectionStart = thread.TextLength;
            thread.ScrollToCaret();
        }
    }
}
