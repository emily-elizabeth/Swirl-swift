using System;
using System.Collections.Generic;
using System.Drawing;
using System.Linq;
using System.Windows.Forms;
using Swirl.Core;

namespace Swirl.Windows
{
    /// <summary>Lists the server's user and group accounts and edits them.</summary>
    internal sealed class AccountsPanel : UserControl
    {
        private readonly MainForm owner;
        private readonly ListView list;
        private readonly ListViewGroup usersGroup = new ListViewGroup("Users");
        private readonly ListViewGroup groupsGroup = new ListViewGroup("Groups");
        private readonly ToolStripButton newUser, newGroup, deleteButton;
        private readonly Panel editorHost;
        private AccountEditor editor;

        private WiredSession Session => owner.Session;

        public AccountsPanel(MainForm owner)
        {
            this.owner = owner;
            var bar = new ToolStrip { GripStyle = ToolStripGripStyle.Hidden };
            newUser = new ToolStripButton("New User");
            newGroup = new ToolStripButton("New Group");
            deleteButton = new ToolStripButton("Delete…");
            var reload = new ToolStripButton("Reload");
            bar.Items.AddRange(new ToolStripItem[] { newUser, newGroup, deleteButton, new ToolStripSeparator(), reload });

            list = new ListView
            {
                Dock = DockStyle.Fill, View = View.Details, HeaderStyle = ColumnHeaderStyle.None, FullRowSelect = true,
                MultiSelect = false, HideSelection = false, BorderStyle = BorderStyle.None,
            };
            list.Columns.Add("Account", Dpi.S(180));
            list.Groups.Add(usersGroup);
            list.Groups.Add(groupsGroup);
            list.Resize += (s, e) => list.Columns[0].Width = Math.Max(Dpi.S(80), list.ClientSize.Width - 2);

            editorHost = new Panel { Dock = DockStyle.Fill, AutoScroll = true };
            ShowPlaceholder("Select an account to edit it.");

            var split = new SplitContainer { Dock = DockStyle.Fill, FixedPanel = FixedPanel.Panel1 };
            split.Panel1.Controls.Add(list);
            split.Panel2.Controls.Add(editorHost);
            Controls.Add(split);
            Controls.Add(bar);
            HandleCreated += (s, e) => { try { split.SplitterDistance = Dpi.S(220); } catch (InvalidOperationException) { } };

            newUser.Click += (s, e) => Edit(new AccountSpec { IsGroup = false }, true);
            newGroup.Click += (s, e) => Edit(new AccountSpec { IsGroup = true }, true);
            reload.Click += (s, e) => Session.ReloadAccounts();
            deleteButton.Click += (s, e) => DeleteSelected();
            list.SelectedIndexChanged += (s, e) => LoadSelected();

            Session.AccountsChanged += Render;
            Session.StatusChanged += UpdateButtons;
            Disposed += (s, e) => { Session.AccountsChanged -= Render; Session.StatusChanged -= UpdateButtons; };
            VisibleChanged += (s, e) => { if (Visible && Session.Status == ConnectionStatus.Connected) Session.ReloadAccounts(); };
            UpdateButtons();
        }

        private void UpdateButtons()
        {
            var p = Session.Privileges;
            newUser.Enabled = newGroup.Enabled = p.Has(PrivilegeKey.CreateAccounts);
            deleteButton.Enabled = list.SelectedItems.Count > 0 && p.Has(PrivilegeKey.DeleteAccounts);
        }

        private void Render()
        {
            string selectedKey = list.SelectedItems.Count > 0 ? (string)list.SelectedItems[0].Tag : null;
            list.BeginUpdate();
            list.Items.Clear();
            foreach (var name in Session.UserAccounts)
                list.Items.Add(new ListViewItem(name, usersGroup) { Tag = "u:" + name });
            foreach (var name in Session.GroupAccounts)
                list.Items.Add(new ListViewItem(name, groupsGroup) { Tag = "g:" + name });
            foreach (ListViewItem item in list.Items)
                if ((string)item.Tag == selectedKey) item.Selected = true;
            list.EndUpdate();
            UpdateButtons();
        }

        private void LoadSelected()
        {
            UpdateButtons();
            if (list.SelectedItems.Count == 0) return;
            var key = (string)list.SelectedItems[0].Tag;
            bool group = key.StartsWith("g:");
            var name = key.Substring(2);
            ShowPlaceholder("Loading…");
            Session.ReadAccount(name, group, (spec, error) =>
            {
                if (IsDisposed) return;
                if (spec != null) Edit(spec, false);
                else ShowPlaceholder(error ?? "Couldn't read the account.");
            });
        }

        private void DeleteSelected()
        {
            if (list.SelectedItems.Count == 0) return;
            var key = (string)list.SelectedItems[0].Tag;
            var name = key.Substring(2);
            if (MessageBox.Show(FindForm(), "Delete the account \"" + name + "\"? People logged in with it stay connected until they log out.",
                                "Delete Account", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning) != DialogResult.OK) return;
            Session.DeleteAccount(name, key.StartsWith("g:"));
            ShowPlaceholder("Select an account to edit it.");
        }

        private void ShowPlaceholder(string text)
        {
            editorHost.Controls.Clear();
            editor = null;
            editorHost.Controls.Add(new Label { Text = text, Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter, ForeColor = SystemColors.GrayText });
        }

        private void Edit(AccountSpec spec, bool isNew)
        {
            if (isNew) list.SelectedItems.Clear();
            editorHost.Controls.Clear();
            editor = new AccountEditor(Session, spec, isNew) { Dock = DockStyle.Top };
            editor.Saved += () =>
            {
                if (isNew) ShowPlaceholder("Saved. Select an account to edit it.");
            };
            editorHost.Controls.Add(editor);
        }
    }

    internal sealed class AccountEditor : UserControl
    {
        private readonly WiredSession session;
        private readonly AccountSpec spec;
        private readonly bool isNew;
        private readonly TextBox name, password;
        private readonly CheckBox removePassword;
        private readonly ComboBox group;
        private readonly CheckedListBox flags;
        private readonly Dictionary<PrivilegeKey, NumericUpDown> numbers = new Dictionary<PrivilegeKey, NumericUpDown>();
        private readonly Label groupNote;
        private readonly List<PrivilegeKey> flagKeys;

        public event Action Saved;

        public AccountEditor(WiredSession session, AccountSpec spec, bool isNew)
        {
            this.session = session;
            this.spec = spec;
            this.isNew = isNew;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
            Padding = new Padding(Dpi.S(14));

            var grid = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 2 };
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            int row = 0;

            var title = new Label
            {
                Text = isNew ? (spec.IsGroup ? "New Group" : "New User") : (spec.IsGroup ? "Group: " : "User: ") + spec.Name,
                Font = new Font(SystemFonts.MessageBoxFont.FontFamily, 12f, FontStyle.Bold), AutoSize = true,
                Margin = new Padding(0, 0, 0, Dpi.S(10)),
            };
            grid.Controls.Add(title, 0, row);
            grid.SetColumnSpan(title, 2);
            row++;

            name = new TextBox { Text = spec.Name, Width = Dpi.S(240), Enabled = isNew };
            AddRow(grid, ref row, spec.IsGroup ? "Group name:" : "Login:", name);

            if (!spec.IsGroup)
            {
                password = new TextBox { Width = Dpi.S(240), UseSystemPasswordChar = true };
                AddRow(grid, ref row, isNew ? "Password:" : "New password:", password);
                if (!isNew)
                {
                    removePassword = new CheckBox { Text = "Remove the password", AutoSize = true };
                    removePassword.CheckedChanged += (s, e) => password.Enabled = !removePassword.Checked;
                    AddRow(grid, ref row, "", removePassword);
                }
                group = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = Dpi.S(240) };
                group.Items.Add("(none)");
                foreach (var g in session.GroupAccounts) group.Items.Add(g);
                group.SelectedItem = string.IsNullOrEmpty(spec.Group) || !session.GroupAccounts.Contains(spec.Group) ? "(none)" : spec.Group;
                group.SelectedIndexChanged += (s, e) => UpdateGroupNote();
                AddRow(grid, ref row, "Group:", group);
            }

            groupNote = new Label { AutoSize = true, ForeColor = SystemColors.GrayText, Margin = new Padding(0, Dpi.S(10), 0, 0) };
            grid.Controls.Add(groupNote, 0, row);
            grid.SetColumnSpan(groupNote, 2);
            row++;

            var privilegesLabel = new Label { Text = "Privileges:", AutoSize = true, Margin = new Padding(0, Dpi.S(10), Dpi.S(6), 0) };
            flagKeys = Privileges.All.Where(k => !Privileges.IsNumeric(k)).ToList();
            flags = new CheckedListBox { CheckOnClick = true, Width = Dpi.S(260), Height = Dpi.S(20) * Math.Min(flagKeys.Count, 19), IntegralHeight = false, Margin = new Padding(0, Dpi.S(10), 0, 0) };
            foreach (var key in flagKeys) flags.Items.Add(Privileges.Label(key), spec.Privileges.Has(key));
            grid.Controls.Add(privilegesLabel, 0, row);
            grid.Controls.Add(flags, 1, row);
            row++;

            foreach (var key in Privileges.All.Where(Privileges.IsNumeric))
            {
                var box = new NumericUpDown { Minimum = 0, Maximum = int.MaxValue, Width = Dpi.S(120), Value = Math.Max(0, spec.Privileges[key]), ThousandsSeparator = true };
                numbers[key] = box;
                AddRow(grid, ref row, Privileges.Label(key) + ":", box);
            }

            var save = new Button { Text = isNew ? "Create" : "Save", AutoSize = true, Margin = new Padding(0, Dpi.S(14), 0, 0) };
            save.Click += (s, e) => Save();
            grid.Controls.Add(save, 1, row);

            Controls.Add(grid);
            UpdateGroupNote();
        }

        private static void AddRow(TableLayoutPanel grid, ref int row, string caption, Control control)
        {
            var label = new Label { Text = caption, AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, Dpi.S(6), Dpi.S(6), 0) };
            control.Anchor = AnchorStyles.Left;
            grid.Controls.Add(label, 0, row);
            grid.Controls.Add(control, 1, row);
            row++;
        }

        private string SelectedGroup => group == null || group.SelectedIndex <= 0 ? "" : (string)group.SelectedItem;

        private void UpdateGroupNote()
        {
            bool inGroup = SelectedGroup.Length > 0;
            groupNote.Text = inGroup ? "This user gets the privileges of the \"" + SelectedGroup + "\" group; the ones below are ignored." : "";
            groupNote.Visible = inGroup;
            flags.Enabled = !inGroup;
            foreach (var box in numbers.Values) box.Enabled = !inGroup;
        }

        private void Save()
        {
            var accountName = name.Text.Trim();
            if (accountName.Length == 0 || accountName.Contains(":"))
            {
                MessageBox.Show(FindForm(), "Enter a name without a colon.", "Account", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            var privileges = spec.Privileges.Clone();
            for (int i = 0; i < flagKeys.Count; i++) privileges[flagKeys[i]] = flags.GetItemChecked(i) ? 1 : 0;
            foreach (var pair in numbers) privileges[pair.Key] = (int)pair.Value.Value;

            var updated = new AccountSpec
            {
                Name = accountName, IsGroup = spec.IsGroup, Password = spec.Password,
                Group = SelectedGroup, Privileges = privileges,
            };
            string newPassword = null;
            if (!spec.IsGroup)
            {
                if (removePassword != null && removePassword.Checked) newPassword = "";
                else if (password.Text.Length > 0 || isNew) newPassword = password.Text;
                password.Text = "";
            }
            session.SaveAccount(updated, isNew, newPassword);
            Saved?.Invoke();
        }
    }

    internal sealed class UserInfoForm : Form
    {
        public UserInfoForm(MainForm owner, UserInfo info)
        {
            Text = "Info for " + info.Nick;
            Font = SystemFonts.MessageBoxFont;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            Icon = AppIcon.Window;
            MaximizeBox = MinimizeBox = false;
            ShowInTaskbar = false;
            StartPosition = FormStartPosition.CenterParent;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
            Padding = new Padding(Dpi.S(16));

            var grid = new TableLayoutPanel { AutoSize = true, ColumnCount = 2, Dock = DockStyle.Fill };
            var picture = new PictureBox { Image = UserImages.Make(info.Image, Dpi.S(48)), SizeMode = PictureBoxSizeMode.AutoSize };
            var heading = new Label
            {
                Text = info.Nick + (info.Status.Length > 0 ? "\n" + info.Status : ""),
                Font = new Font(Font.FontFamily, 11f, FontStyle.Bold), AutoSize = true,
                ForeColor = info.Admin ? Color.Firebrick : SystemColors.ControlText, Anchor = AnchorStyles.Left,
            };
            grid.Controls.Add(picture, 0, 0);
            grid.Controls.Add(heading, 1, 0);
            int row = 1;
            Action<string, string> add = (caption, value) =>
            {
                grid.Controls.Add(new Label { Text = caption, AutoSize = true, ForeColor = SystemColors.GrayText, Margin = new Padding(0, Dpi.S(4), Dpi.S(10), 0) }, 0, row);
                grid.Controls.Add(new Label { Text = value, AutoSize = true, MaximumSize = new Size(Dpi.S(360), 0), UseMnemonic = false, Margin = new Padding(0, Dpi.S(4), 0, 0) }, 1, row);
                row++;
            };
            add("Login", info.Login);
            add("Address", info.Host.Length == 0 || info.Host == info.Ip ? info.Ip : info.Host + " (" + info.Ip + ")");
            add("Client", info.ClientVersion.Length > 0 ? info.ClientVersion : "Unknown");
            add("Encryption", info.CipherName.Length == 0 ? "—" : info.CipherBits > 0 ? info.CipherName + ", " + info.CipherBits + " bits" : info.CipherName);
            add("Logged in", Format.Date(info.LoginTime) + " (" + Format.Since(info.LoginTime) + " ago)");
            add("Idle", info.Idle ? "Yes, for " + Format.Since(info.IdleTime) : "No");
            if (info.Admin) add("Role", "Administrator");
            foreach (var t in info.Downloads) add("Downloading", WiredPath.Name(t.Path) + " — " + Format.Bytes(t.Transferred) + " of " + Format.Bytes(t.Size) + ", " + Format.Bytes(t.Speed) + "/s");
            foreach (var t in info.Uploads) add("Uploading", WiredPath.Name(t.Path) + " — " + Format.Bytes(t.Transferred) + " of " + Format.Bytes(t.Size) + ", " + Format.Bytes(t.Speed) + "/s");

            var buttons = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.RightToLeft, Dock = DockStyle.Fill, Margin = new Padding(0, Dpi.S(12), 0, 0) };
            var done = new Button { Text = "Done", DialogResult = DialogResult.OK, AutoSize = true };
            var message = new Button { Text = "Send Message", AutoSize = true, Enabled = info.Id != owner.Session.MyId };
            message.Click += (s, e) => { owner.OpenConversation(info.Id); Close(); };
            buttons.Controls.Add(done);
            buttons.Controls.Add(message);
            grid.Controls.Add(buttons, 0, row);
            grid.SetColumnSpan(buttons, 2);

            Controls.Add(grid);
            AcceptButton = done;
            CancelButton = done;
        }
    }

    internal sealed class FileInfoForm : Form
    {
        private readonly WiredSession session;
        private readonly FileItem item;
        private readonly TableLayoutPanel grid;
        private readonly Button save;
        private TextBox comment;
        private ComboBox type;
        private RemoteFileInfo info;

        public FileInfoForm(WiredSession session, FileItem item)
        {
            this.session = session;
            this.item = item;
            Text = "Info for " + item.Name;
            Font = SystemFonts.MessageBoxFont;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            Icon = AppIcon.Window;
            MaximizeBox = MinimizeBox = false;
            ShowInTaskbar = false;
            StartPosition = FormStartPosition.CenterParent;
            ClientSize = new Size(Dpi.S(460), Dpi.S(320));
            Padding = new Padding(Dpi.S(14));

            grid = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, AutoScroll = true };
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            grid.Controls.Add(new Label { Text = "Loading…", AutoSize = true, ForeColor = SystemColors.GrayText });

            var buttons = new FlowLayoutPanel { Dock = DockStyle.Bottom, AutoSize = true, FlowDirection = FlowDirection.RightToLeft };
            var cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, AutoSize = true };
            save = new Button { Text = "Save", AutoSize = true, Enabled = false };
            save.Click += (s, e) => { Save(); Close(); };
            buttons.Controls.Add(cancel);
            buttons.Controls.Add(save);
            Controls.Add(grid);
            Controls.Add(buttons);
            CancelButton = cancel;

            session.Stat(item.Path, (result, error) =>
            {
                if (IsDisposed) return;
                if (result != null) Display(result);
                else
                {
                    grid.Controls.Clear();
                    grid.Controls.Add(new Label { Text = error ?? "Couldn't get info.", AutoSize = true, ForeColor = Color.Firebrick });
                }
            });
        }

        private void Display(RemoteFileInfo result)
        {
            info = result;
            bool canEdit = session.Privileges.Has(PrivilegeKey.AlterFiles);
            grid.SuspendLayout();
            grid.Controls.Clear();
            int row = 0;
            Action<string, Control> add = (caption, control) =>
            {
                grid.Controls.Add(new Label { Text = caption, AutoSize = true, ForeColor = SystemColors.GrayText, Margin = new Padding(0, Dpi.S(6), Dpi.S(10), 0) }, 0, row);
                control.Margin = new Padding(0, Dpi.S(3), 0, 0);
                grid.Controls.Add(control, 1, row);
                row++;
            };
            Func<string, Label> text = s => new Label { Text = s, AutoSize = true, MaximumSize = new Size(Dpi.S(320), 0), UseMnemonic = false };

            add("Path", text(result.Path));
            add("Kind", text(result.Kind.Label()));
            add("Size", text(result.Kind.IsFolder() ? result.Size + " items" : Format.Bytes(result.Size) + " (" + result.Size.ToString("N0") + " bytes)"));
            add("Created", text(Format.Date(result.Created)));
            add("Modified", text(Format.Date(result.Modified)));
            if (result.Checksum.Length > 0)
                add("Checksum", new TextBox { Text = result.Checksum, ReadOnly = true, BorderStyle = BorderStyle.None, Width = Dpi.S(300), BackColor = SystemColors.Control });
            if (result.Kind.IsFolder())
            {
                type = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = Dpi.S(200), Enabled = canEdit };
                type.Items.AddRange(new object[] { FileKind.Directory.Label(), FileKind.Uploads.Label(), FileKind.DropBox.Label() });
                type.SelectedIndex = Math.Max(0, (int)result.Kind - 1);
                add("Folder type", type);
            }
            comment = new TextBox { Text = result.Comment, Multiline = true, Height = Dpi.S(60), Width = Dpi.S(300), ScrollBars = ScrollBars.Vertical, Enabled = canEdit };
            add("Comment", comment);
            grid.ResumeLayout();
            save.Enabled = canEdit;
        }

        private void Save()
        {
            if (info == null) return;
            var newComment = comment.Text.Replace("\r\n", "\n");
            if (newComment != info.Comment) session.SetComment(newComment, info.Path);
            if (type != null)
            {
                var kind = (FileKind)(type.SelectedIndex + 1);
                if (kind != info.Kind) session.SetFolderType(kind, info.Path);
            }
        }
    }

    internal sealed class SettingsForm : Form
    {
        private readonly TextBox nick, status, downloads;
        private readonly PictureBox iconPreview;
        private readonly Label fontPreview;
        /// <summary>The sound chosen for each event, as the Sounds dialog left it.</summary>
        private readonly Dictionary<SoundEvent, string> sounds = new Dictionary<SoundEvent, string>();
        private byte[] icon;
        private string fontName;
        private float fontSize;

        public SettingsForm()
        {
            Text = "Swirl Settings";
            Font = SystemFonts.MessageBoxFont;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            Icon = AppIcon.Window;
            MaximizeBox = MinimizeBox = false;
            ShowInTaskbar = false;
            StartPosition = FormStartPosition.CenterParent;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
            Padding = new Padding(Dpi.S(16));
            icon = AppSettings.Icon;

            var grid = new TableLayoutPanel { AutoSize = true, ColumnCount = 2, Dock = DockStyle.Fill };
            nick = new TextBox { Text = AppSettings.Nick, Width = Dpi.S(280) };
            status = new TextBox { Text = AppSettings.Status, Width = Dpi.S(280) };
            iconPreview = new PictureBox { SizeMode = PictureBoxSizeMode.AutoSize };
            var chooseIcon = new Button { Text = "Choose Picture…", AutoSize = true };
            var removeIcon = new Button { Text = "Remove", AutoSize = true };
            var iconRow = new FlowLayoutPanel { AutoSize = true, WrapContents = false };
            iconRow.Controls.AddRange(new Control[] { iconPreview, chooseIcon, removeIcon });
            downloads = new TextBox { Text = AppSettings.DownloadsFolder, Width = Dpi.S(280), ReadOnly = true };
            var chooseFolder = new Button { Text = "Choose…", AutoSize = true };
            var downloadsRow = new FlowLayoutPanel { AutoSize = true, WrapContents = false };
            downloadsRow.Controls.AddRange(new Control[] { downloads, chooseFolder });
            fontName = AppSettings.ChatFontName;
            fontSize = AppSettings.ChatFontSize;
            fontPreview = new Label { AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, Dpi.S(6), Dpi.S(8), 0), UseMnemonic = false };
            var chooseFont = new Button { Text = "Choose…", AutoSize = true };
            var resetFont = new Button { Text = "Reset", AutoSize = true };
            var fontRow = new FlowLayoutPanel { AutoSize = true, WrapContents = false };
            fontRow.Controls.AddRange(new Control[] { fontPreview, chooseFont, resetFont });
            foreach (SoundEvent sound in Enum.GetValues(typeof(SoundEvent))) sounds[sound] = AppSettings.Sound(sound);
            var chooseSounds = new Button { Text = "Choose Sounds…", AutoSize = true };

            int row = 0;
            Action<string, Control> add = (caption, control) =>
            {
                grid.Controls.Add(new Label { Text = caption, AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, Dpi.S(6), Dpi.S(8), 0) }, 0, row);
                grid.Controls.Add(control, 1, row);
                row++;
            };
            add("Nick:", nick);
            add("Status:", status);
            add("Icon:", iconRow);
            add("Download to:", downloadsRow);
            add("Chat text:", fontRow);
            add("Sounds:", chooseSounds);
            var note = new Label { Text = "Changes apply to open connections right away.\nThe chat font is used for chat, private messages and news;\nCtrl+plus and Ctrl+minus change its size too.", AutoSize = true, ForeColor = SystemColors.GrayText, Margin = new Padding(0, Dpi.S(10), 0, 0) };
            grid.Controls.Add(note, 1, row++);

            var buttons = new FlowLayoutPanel { AutoSize = true, FlowDirection = FlowDirection.RightToLeft, Dock = DockStyle.Fill, Margin = new Padding(0, Dpi.S(12), 0, 0) };
            var ok = new Button { Text = "OK", AutoSize = true, DialogResult = DialogResult.OK };
            var cancel = new Button { Text = "Cancel", AutoSize = true, DialogResult = DialogResult.Cancel };
            buttons.Controls.Add(cancel);
            buttons.Controls.Add(ok);
            grid.Controls.Add(buttons, 0, row);
            grid.SetColumnSpan(buttons, 2);
            Controls.Add(grid);
            AcceptButton = ok;
            CancelButton = cancel;

            chooseIcon.Click += (s, e) =>
            {
                using (var dialog = new OpenFileDialog { Filter = "Pictures|*.png;*.jpg;*.jpeg;*.gif;*.bmp;*.ico|All files|*.*", Title = "Choose an icon" })
                {
                    if (dialog.ShowDialog(this) != DialogResult.OK) return;
                    try
                    {
                        icon = UserImages.IconPng(dialog.FileName);
                        UpdatePreview();
                    }
                    catch (Exception ex)
                    {
                        MessageBox.Show(this, "Couldn't use that picture: " + ex.Message, "Icon", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    }
                }
            };
            removeIcon.Click += (s, e) => { icon = null; UpdatePreview(); };
            chooseFolder.Click += (s, e) =>
            {
                using (var dialog = new FolderBrowserDialog { SelectedPath = downloads.Text, Description = "Where should downloads go?", ShowNewFolderButton = true })
                {
                    if (dialog.ShowDialog(this) == DialogResult.OK) downloads.Text = dialog.SelectedPath;
                }
            };
            chooseFont.Click += (s, e) =>
            {
                // The starting font must stay alive while the dialog is open (it reads it
                // when it appears), so it's disposed only after the dialog closes.
                using (var current = new Font(fontName, fontSize))
                using (var dialog = new FontDialog
                {
                    ShowEffects = false, FontMustExist = true, AllowVerticalFonts = false,
                    MinSize = (int)AppSettings.MinChatFontSize, MaxSize = (int)AppSettings.MaxChatFontSize,
                    Font = current,
                })
                {
                    if (dialog.ShowDialog(this) != DialogResult.OK) return;
                    fontName = dialog.Font.FontFamily.Name;
                    fontSize = dialog.Font.SizeInPoints;
                    UpdateFontPreview();
                }
            };
            chooseSounds.Click += (s, e) =>
            {
                using (var form = new SoundsForm(sounds)) form.ShowDialog(this);
            };
            resetFont.Click += (s, e) =>
            {
                fontName = AppSettings.DefaultChatFontName;
                fontSize = AppSettings.DefaultChatFontSize;
                UpdateFontPreview();
            };
            ok.Click += (s, e) =>
            {
                AppSettings.ChatFontName = fontName;
                AppSettings.ChatFontSize = fontSize;
                AppSettings.Nick = nick.Text.Trim();
                AppSettings.Status = status.Text.Trim();
                AppSettings.Icon = icon;
                AppSettings.DownloadsFolder = downloads.Text;
                foreach (var pair in sounds) AppSettings.SetSound(pair.Key, pair.Value);
                AppSettings.Save();
            };
            UpdatePreview();
            UpdateFontPreview();
        }

        private void UpdateFontPreview()
        {
            var old = fontPreview.Font;
            fontPreview.Font = new Font(fontName, fontSize);
            fontPreview.Text = fontName + ", " + fontSize.ToString("0.#") + " pt";
            if (old != Font) old.Dispose();
        }

        private void UpdatePreview()
        {
            var old = iconPreview.Image;
            iconPreview.Image = UserImages.Make(icon, Dpi.S(32));
            old?.Dispose();
        }
    }
}
