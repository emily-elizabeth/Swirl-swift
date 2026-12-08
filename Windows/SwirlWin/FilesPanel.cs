using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Windows.Forms;
using Swirl.Core;

namespace Swirl.Windows
{
    internal sealed class NewsPanel : UserControl
    {
        private readonly MainForm owner;
        private readonly RichTextBox view;
        private readonly ToolStripButton post, clear;
        private string fontKey;

        private WiredSession Session => owner.Session;

        public NewsPanel(MainForm owner)
        {
            this.owner = owner;
            var bar = new ToolStrip { GripStyle = ToolStripGripStyle.Hidden };
            post = new ToolStripButton("Post News…");
            var reload = new ToolStripButton("Reload");
            clear = new ToolStripButton("Clear News…");
            bar.Items.AddRange(new ToolStripItem[] { post, reload, new ToolStripSeparator(), clear });

            view = new RichTextBox
            {
                Dock = DockStyle.Fill, ReadOnly = true, BorderStyle = BorderStyle.None, BackColor = SystemColors.Window,
                Font = AppSettings.ChatFont, DetectUrls = true,
            };
            Controls.Add(view);
            Controls.Add(bar);

            post.Click += (s, e) =>
            {
                var text = InputDialog.Ask(FindForm(), "Post News", "Your post:", "", "Post", multiline: true, spellCheck: true);
                if (!string.IsNullOrWhiteSpace(text)) Session.PostNews(text.Trim().Replace("\r\n", "\n"));
            };
            reload.Click += (s, e) => Session.ReloadNews();
            clear.Click += (s, e) =>
            {
                if (MessageBox.Show(FindForm(), "Clear all news on this server? This removes every post for everyone.",
                                    "Clear News", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning) == DialogResult.OK)
                    Session.ClearNews();
            };
            view.LinkClicked += (s, e) => { try { Process.Start(e.LinkText); } catch (Exception) { } };

            Session.NewsChanged += Render;
            Session.StatusChanged += UpdateButtons;
            AppSettings.Changed += ApplyFont;
            Disposed += (s, e) => { Session.NewsChanged -= Render; Session.StatusChanged -= UpdateButtons; AppSettings.Changed -= ApplyFont; };
            fontKey = AppSettings.ChatFontKey;
            Render();
            UpdateButtons();
        }

        private void ApplyFont()
        {
            if (fontKey == AppSettings.ChatFontKey) return;
            fontKey = AppSettings.ChatFontKey;
            view.Font = AppSettings.ChatFont;
            Render();
        }

        private void UpdateButtons()
        {
            post.Enabled = Session.Privileges.Has(PrivilegeKey.PostNews);
            clear.Visible = Session.Privileges.Has(PrivilegeKey.ClearNews);
        }

        private void Render()
        {
            view.Clear();
            if (Session.News.Count == 0)
            {
                view.SelectionColor = SystemColors.GrayText;
                view.AppendText("No news yet.");
                return;
            }
            var bold = new Font(view.Font, FontStyle.Bold);
            var small = new Font(view.Font.FontFamily, Math.Max(7f, view.Font.Size * 0.85f));
            // The session keeps the news oldest first; the newest goes on top.
            for (int i = Session.News.Count - 1; i >= 0; i--)
            {
                var p = Session.News[i];
                if (view.TextLength > 0) view.AppendText("\n\n");
                view.SelectionStart = view.TextLength;
                view.SelectionFont = bold;
                view.SelectionColor = SystemColors.WindowText;
                view.AppendText(p.Nick);
                view.SelectionFont = small;
                view.SelectionColor = SystemColors.GrayText;
                view.AppendText("   " + Format.Date(p.Date) + "\n");
                view.SelectionFont = view.Font;
                view.SelectionColor = SystemColors.WindowText;
                view.AppendText(p.Text.Replace("\r", ""));
            }
            view.SelectionStart = 0;
            view.ScrollToCaret();
        }
    }

    /// <summary>Browses the server's files.</summary>
    internal sealed class FilesPanel : UserControl
    {
        private readonly MainForm owner;
        private readonly ListView list;
        private readonly ImageList icons;
        private readonly Label pathLabel, footer;
        private readonly ToolStripButton back, up, newFolder, upload, download, delete, info;
        private readonly ToolStripTextBox searchBox;
        private readonly Stack<string> history = new Stack<string>();
        private string path = "/";
        private int sortColumn;
        private bool sortDescending;

        private WiredSession Session => owner.Session;
        private bool ShowingSearch => Session.SearchResults != null || Session.Searching;

        public FilesPanel(MainForm owner)
        {
            this.owner = owner;
            var bar = new ToolStrip { GripStyle = ToolStripGripStyle.Hidden };
            back = new ToolStripButton("◀ Back");
            up = new ToolStripButton("▲ Up");
            var reload = new ToolStripButton("Reload");
            newFolder = new ToolStripButton("New Folder…");
            upload = new ToolStripButton("Upload…");
            download = new ToolStripButton("Download");
            delete = new ToolStripButton("Delete…");
            info = new ToolStripButton("Get Info");
            searchBox = new ToolStripTextBox { Alignment = ToolStripItemAlignment.Right, AutoSize = false, Size = new Size(Dpi.S(180), Dpi.S(23)), ToolTipText = "Search files (press Enter)" };
            var searchLabel = new ToolStripLabel("Search:") { Alignment = ToolStripItemAlignment.Right };
            bar.Items.AddRange(new ToolStripItem[]
            {
                back, up, reload, new ToolStripSeparator(), newFolder, upload, download, delete, info, searchBox, searchLabel,
            });

            pathLabel = new Label { Dock = DockStyle.Top, Height = Dpi.S(26), TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(Dpi.S(8), 0, 0, 0), UseMnemonic = false, AutoEllipsis = true };
            footer = new Label { Dock = DockStyle.Bottom, Height = Dpi.S(22), TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(Dpi.S(8), 0, 0, 0), ForeColor = SystemColors.GrayText };

            icons = new ImageList { ImageSize = new Size(Dpi.S(16), Dpi.S(16)), ColorDepth = ColorDepth.Depth32Bit };
            list = new ListView
            {
                Dock = DockStyle.Fill, View = View.Details, FullRowSelect = true, SmallImageList = icons,
                AllowDrop = true, HideSelection = false, BorderStyle = BorderStyle.None,
            };
            list.Columns.Add("Name", Dpi.S(320));
            list.Columns.Add("Size", Dpi.S(90), HorizontalAlignment.Right);
            list.Columns.Add("Modified", Dpi.S(150));
            list.Columns.Add("Kind", Dpi.S(150));

            Controls.Add(list);
            Controls.Add(pathLabel);
            Controls.Add(footer);
            Controls.Add(bar);

            back.Click += (s, e) => { if (history.Count > 0) Navigate(history.Pop()); };
            up.Click += (s, e) => Go(WiredPath.Parent(path));
            reload.Click += (s, e) => { if (ShowingSearch) RunSearch(); else Session.List(path); };
            newFolder.Click += (s, e) => NewFolder();
            upload.Click += (s, e) => ChooseUpload();
            download.Click += (s, e) => DownloadSelected();
            delete.Click += (s, e) => DeleteSelected();
            info.Click += (s, e) => { var item = SelectedItems.FirstOrDefault(); if (item != null) ShowInfo(item); };
            searchBox.KeyDown += (s, e) =>
            {
                if (e.KeyCode == Keys.Enter) { e.SuppressKeyPress = true; RunSearch(); }
                else if (e.KeyCode == Keys.Escape) { e.SuppressKeyPress = true; EndSearch(); }
            };
            searchBox.TextChanged += (s, e) => { if (searchBox.Text.Length == 0 && ShowingSearch) EndSearch(); };

            list.DoubleClick += (s, e) => { var item = SelectedItems.FirstOrDefault(); if (item != null) Open(item); };
            list.KeyDown += OnListKey;
            list.SelectedIndexChanged += (s, e) => UpdateButtons();
            list.ColumnClick += (s, e) =>
            {
                if (e.Column == sortColumn) sortDescending = !sortDescending;
                else { sortColumn = e.Column; sortDescending = false; }
                Render();
            };
            list.DragEnter += (s, e) => e.Effect = e.Data.GetDataPresent(DataFormats.FileDrop) && CanUpload ? DragDropEffects.Copy : DragDropEffects.None;
            list.DragDrop += (s, e) =>
            {
                var dropped = e.Data.GetData(DataFormats.FileDrop) as string[];
                if (dropped != null && CanUpload) Upload(dropped);
            };

            var menu = new ContextMenuStrip();
            menu.Opening += (s, e) => BuildMenu(menu);
            list.ContextMenuStrip = menu;

            Session.ListingChanged += OnListing;
            Session.SearchChanged += Render;
            Session.StatusChanged += UpdateButtons;
            Disposed += (s, e) =>
            {
                Session.ListingChanged -= OnListing;
                Session.SearchChanged -= Render;
                Session.StatusChanged -= UpdateButtons;
            };
            Render();
        }

        /// <summary>Back to the root, after (re)connecting.</summary>
        public void Reset()
        {
            history.Clear();
            searchBox.Text = "";
            Navigate("/");
        }

        private List<FileItem> Items
        {
            get
            {
                List<FileItem> source;
                if (ShowingSearch) source = Session.SearchResults ?? new List<FileItem>();
                else
                {
                    DirectoryListing listing;
                    source = Session.Listings.TryGetValue(path, out listing) ? listing.Items : new List<FileItem>();
                }
                IEnumerable<FileItem> sorted;
                switch (sortColumn)
                {
                    case 1: sorted = source.OrderBy(i => i.Kind.IsFolder() ? 0 : 1).ThenBy(i => i.Size); break;
                    case 2: sorted = source.OrderBy(i => i.Modified ?? DateTime.MinValue); break;
                    case 3: sorted = source.OrderBy(i => ShellIcons.TypeName(i), StringComparer.CurrentCultureIgnoreCase); break;
                    default: sorted = source.OrderBy(i => i.Name, StringComparer.CurrentCultureIgnoreCase); break;
                }
                var result = sorted.ToList();
                if (sortDescending) result.Reverse();
                return result;
            }
        }

        private List<FileItem> SelectedItems => list.SelectedItems.Cast<ListViewItem>().Select(i => (FileItem)i.Tag).ToList();

        private FileKind CurrentFolderKind
        {
            get
            {
                if (path == "/") return FileKind.Directory;
                DirectoryListing parent;
                if (!Session.Listings.TryGetValue(WiredPath.Parent(path), out parent)) return FileKind.Directory;
                var me = parent.Items.FirstOrDefault(i => i.Path == path);
                return me != null ? me.Kind : FileKind.Directory;
            }
        }

        /// <summary>
        /// Mirrors the server's rule: "upload" works in uploads folders and drop boxes,
        /// "upload anywhere" everywhere. The server only reports free space where you
        /// may upload, which settles it once the listing has arrived.
        /// </summary>
        private bool CanUpload
        {
            get
            {
                var p = Session.Privileges;
                if (p.Has(PrivilegeKey.UploadAnywhere)) return true;
                if (!p.Has(PrivilegeKey.Upload)) return false;
                DirectoryListing listing;
                if (Session.Listings.TryGetValue(path, out listing) && listing.FreeSpace > 0) return true;
                var kind = CurrentFolderKind;
                return kind == FileKind.Uploads || kind == FileKind.DropBox;
            }
        }

        private bool CanCreateFolder => Session.Privileges.Has(PrivilegeKey.CreateFolders) || CanUpload;

        private void OnListing(string changed)
        {
            if (changed == path || changed == WiredPath.Parent(path)) Render();
        }

        private void Render()
        {
            var selected = new HashSet<string>(SelectedItems.Select(i => i.Path));
            list.BeginUpdate();
            list.Items.Clear();
            foreach (var item in Items)
            {
                var row = new ListViewItem(ShowingSearch ? item.Path : item.Name, ShellIcons.Key(icons, item)) { Tag = item };
                row.SubItems.Add(Format.Size(item));
                row.SubItems.Add(Format.Date(item.Modified));
                row.SubItems.Add(ShellIcons.TypeName(item));
                if (item.Name.EndsWith(Wired.PartialSuffix)) row.ForeColor = SystemColors.GrayText;
                list.Items.Add(row);
                if (selected.Contains(item.Path)) row.Selected = true;
            }
            list.EndUpdate();

            DirectoryListing listing;
            Session.Listings.TryGetValue(path, out listing);
            if (ShowingSearch)
            {
                pathLabel.Text = Session.Searching ? "Searching…" : "Search results for \"" + searchBox.Text + "\"   (Esc to go back)";
            }
            else
            {
                pathLabel.Text = "Files" + (path == "/" ? "" : path.Replace("/", "  ›  ")) + (listing != null && listing.Loading ? "   (loading…)" : "");
            }
            var count = list.Items.Count;
            var text = count + (count == 1 ? " item" : " items");
            if (!ShowingSearch && listing != null && listing.FreeSpace > 0) text += "  •  " + Format.Bytes(listing.FreeSpace) + " available";
            if (!ShowingSearch && !CanUpload) text += "  •  You can't upload here";
            footer.Text = text;
            UpdateButtons();
        }

        private void UpdateButtons()
        {
            var p = Session.Privileges;
            int n = list.SelectedItems.Count;
            back.Enabled = history.Count > 0 && !ShowingSearch;
            up.Enabled = path != "/" && !ShowingSearch;
            newFolder.Enabled = CanCreateFolder && !ShowingSearch;
            upload.Enabled = CanUpload && !ShowingSearch;
            download.Enabled = n > 0 && p.Has(PrivilegeKey.Download);
            delete.Enabled = n > 0 && p.Has(PrivilegeKey.DeleteFiles);
            info.Enabled = n == 1;
        }

        private void BuildMenu(ContextMenuStrip menu)
        {
            menu.Items.Clear();
            var selected = SelectedItems;
            var p = Session.Privileges;
            if (selected.Count == 1 && selected[0].Kind.IsFolder()) menu.Items.Add(Item("Open", true, () => Open(selected[0])));
            if (selected.Count > 0) menu.Items.Add(Item("Download", p.Has(PrivilegeKey.Download), DownloadSelected));
            if (selected.Count == 1)
            {
                menu.Items.Add(Item("Get Info", true, () => ShowInfo(selected[0])));
                menu.Items.Add(Item("Rename…", p.Has(PrivilegeKey.AlterFiles), () => Rename(selected[0])));
                if (ShowingSearch) menu.Items.Add(Item("Show in Folder", true, () => { var item = selected[0]; EndSearch(); Go(WiredPath.Parent(item.Path)); }));
            }
            if (selected.Count > 0)
            {
                menu.Items.Add(new ToolStripSeparator());
                menu.Items.Add(Item("Delete…", p.Has(PrivilegeKey.DeleteFiles), DeleteSelected));
            }
            if (selected.Count == 0 && !ShowingSearch)
            {
                menu.Items.Add(Item("New Folder…", CanCreateFolder, NewFolder));
                menu.Items.Add(Item("Upload…", CanUpload, ChooseUpload));
                menu.Items.Add(Item("Reload", true, () => Session.List(path)));
            }
        }

        private static ToolStripMenuItem Item(string text, bool enabled, Action action)
        {
            var item = new ToolStripMenuItem(text) { Enabled = enabled };
            item.Click += (s, e) => action();
            return item;
        }

        private void OnListKey(object sender, KeyEventArgs e)
        {
            var item = SelectedItems.FirstOrDefault();
            if (e.KeyCode == Keys.Enter && item != null) { e.SuppressKeyPress = true; Open(item); }
            else if (e.KeyCode == Keys.Back && !ShowingSearch) { e.SuppressKeyPress = true; Go(WiredPath.Parent(path)); }
            else if (e.KeyCode == Keys.Delete && item != null) { e.SuppressKeyPress = true; DeleteSelected(); }
            else if (e.KeyCode == Keys.F2 && item != null) { e.SuppressKeyPress = true; Rename(item); }
            else if (e.KeyCode == Keys.F5) { e.SuppressKeyPress = true; Session.List(path); }
        }

        private void Open(FileItem item)
        {
            if (item.Kind.IsFolder())
            {
                if (ShowingSearch) EndSearch();
                Go(item.Path);
            }
            else if (Session.Privileges.Has(PrivilegeKey.Download))
            {
                Session.Download(item);
                owner.ShowTransfers();
            }
        }

        private void Go(string newPath)
        {
            if (newPath == path) return;
            history.Push(path);
            Navigate(newPath);
        }

        private void Navigate(string newPath)
        {
            path = newPath;
            list.SelectedItems.Clear();
            if (Session.Status == ConnectionStatus.Connected) Session.List(newPath);
            Render();
        }

        private void RunSearch()
        {
            var query = searchBox.Text.Trim();
            if (query.Length == 0) EndSearch();
            else Session.Search(query);
        }

        private void EndSearch()
        {
            if (searchBox.Text.Length > 0) searchBox.Text = "";
            Session.ClearSearch();
        }

        private void NewFolder()
        {
            var name = InputDialog.Ask(FindForm(), "New Folder", "Name of the new folder:", "", "Create");
            if (!string.IsNullOrWhiteSpace(name)) Session.CreateFolder(WiredPath.Join(path, name.Trim()));
        }

        private void Rename(FileItem item)
        {
            var name = InputDialog.Ask(FindForm(), "Rename", "New name for \"" + item.Name + "\":", item.Name, "Rename");
            if (!string.IsNullOrWhiteSpace(name) && name.Trim() != item.Name)
                Session.Move(item.Path, WiredPath.Join(WiredPath.Parent(item.Path), name.Trim()));
        }

        private void DeleteSelected()
        {
            var items = SelectedItems;
            if (items.Count == 0) return;
            var what = items.Count == 1 ? "\"" + items[0].Name + "\"" : items.Count + " items";
            if (MessageBox.Show(FindForm(), "Delete " + what + "? Folders are deleted with everything in them. This can't be undone.",
                                "Delete", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning) != DialogResult.OK) return;
            foreach (var item in items) Session.Delete(item.Path);
        }

        private void DownloadSelected()
        {
            foreach (var item in SelectedItems) Session.Download(item);
            owner.ShowTransfers();
        }

        private void ChooseUpload()
        {
            using (var dialog = new OpenFileDialog { Multiselect = true, Title = "Upload to " + path })
            {
                if (dialog.ShowDialog(FindForm()) == DialogResult.OK) Upload(dialog.FileNames);
            }
        }

        private void Upload(IEnumerable<string> paths)
        {
            foreach (var p in paths) Session.Upload(p, path);
            owner.ShowTransfers();
        }

        private void ShowInfo(FileItem item)
        {
            using (var form = new FileInfoForm(Session, item)) form.ShowDialog(FindForm());
        }
    }

    internal sealed class TransfersPanel : UserControl
    {
        private readonly MainForm owner;
        private readonly ListView list;
        private readonly ToolStripButton stop, remove, show;
        private readonly Dictionary<Guid, ListViewItem> rows = new Dictionary<Guid, ListViewItem>();

        private WiredSession Session => owner.Session;

        public TransfersPanel(MainForm owner)
        {
            this.owner = owner;
            var bar = new ToolStrip { GripStyle = ToolStripGripStyle.Hidden };
            stop = new ToolStripButton("Stop");
            remove = new ToolStripButton("Remove");
            var clear = new ToolStripButton("Clear Finished");
            show = new ToolStripButton("Show in Explorer");
            var openFolder = new ToolStripButton("Open Downloads Folder");
            bar.Items.AddRange(new ToolStripItem[] { stop, remove, clear, new ToolStripSeparator(), show, openFolder });

            list = new ListView
            {
                Dock = DockStyle.Fill, View = View.Details, FullRowSelect = true, OwnerDraw = true,
                HideSelection = false, BorderStyle = BorderStyle.None,
            };
            list.Columns.Add("", Dpi.S(28));
            list.Columns.Add("Name", Dpi.S(260));
            list.Columns.Add("Progress", Dpi.S(160));
            list.Columns.Add("Status", Dpi.S(360));
            list.DrawColumnHeader += (s, e) => e.DrawDefault = true;
            list.DrawItem += (s, e) => { };
            list.DrawSubItem += DrawSubItem;
            list.SelectedIndexChanged += (s, e) => UpdateButtons();
            list.DoubleClick += (s, e) => ShowInExplorer();

            Controls.Add(list);
            Controls.Add(bar);

            stop.Click += (s, e) => { foreach (var t in Selected) Session.Cancel(t); };
            remove.Click += (s, e) => { foreach (var t in Selected) Session.RemoveTransfer(t); };
            clear.Click += (s, e) => Session.ClearFinishedTransfers();
            show.Click += (s, e) => ShowInExplorer();
            openFolder.Click += (s, e) =>
            {
                try
                {
                    Directory.CreateDirectory(Session.DownloadsFolder);
                    Process.Start("explorer.exe", "\"" + Session.DownloadsFolder + "\"");
                }
                catch (Exception) { }
            };

            Session.TransfersChanged += Reload;
            Session.TransferChanged += OnTransfer;
            Disposed += (s, e) => { Session.TransfersChanged -= Reload; Session.TransferChanged -= OnTransfer; };
            Reload();
        }

        private List<TransferItem> Selected => list.SelectedItems.Cast<ListViewItem>().Select(i => (TransferItem)i.Tag).ToList();

        private void Reload()
        {
            var selected = new HashSet<Guid>(Selected.Select(t => t.Id));
            list.BeginUpdate();
            list.Items.Clear();
            rows.Clear();
            foreach (var t in Enumerable.Reverse(Session.Transfers))
            {
                var row = new ListViewItem(new[] { "", t.Name, "", StatusText(t) }) { Tag = t };
                rows[t.Id] = row;
                list.Items.Add(row);
                if (selected.Contains(t.Id)) row.Selected = true;
            }
            list.EndUpdate();
            UpdateButtons();
        }

        private void OnTransfer(TransferItem t)
        {
            ListViewItem row;
            if (!rows.TryGetValue(t.Id, out row)) { Reload(); return; }
            row.SubItems[3].Text = StatusText(t);
            list.Invalidate(row.Bounds);
            UpdateButtons();
        }

        private void UpdateButtons()
        {
            var selected = Selected;
            stop.Enabled = selected.Any(t => t.IsActive);
            remove.Enabled = selected.Count > 0;
            show.Enabled = selected.Count == 1 && selected[0].State == TransferState.Finished;
        }

        private void ShowInExplorer()
        {
            var t = Selected.FirstOrDefault();
            if (t == null || t.State != TransferState.Finished) return;
            try { Process.Start("explorer.exe", "/select,\"" + t.LocalPath + "\""); }
            catch (Exception) { }
        }

        private void DrawSubItem(object sender, DrawListViewSubItemEventArgs e)
        {
            var t = (TransferItem)e.Item.Tag;
            bool selected = e.Item.Selected;
            using (var bg = new SolidBrush(selected ? SystemColors.Highlight : SystemColors.Window))
                e.Graphics.FillRectangle(bg, e.Bounds);
            var fore = selected ? SystemColors.HighlightText : SystemColors.WindowText;
            var bounds = Rectangle.Inflate(e.Bounds, -Dpi.S(4), 0);

            switch (e.ColumnIndex)
            {
                case 0:
                    {
                        var arrow = t.Kind == TransferKind.Download ? "↓" : "↑";
                        Color c = t.State == TransferState.Failed ? Color.Firebrick
                            : t.State == TransferState.Finished ? Color.SeaGreen
                            : t.State == TransferState.Cancelled ? SystemColors.GrayText : Color.RoyalBlue;
                        using (var f = new Font(list.Font.FontFamily, list.Font.Size + 2, FontStyle.Bold))
                            TextRenderer.DrawText(e.Graphics, arrow, f, e.Bounds, selected ? fore : c, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
                        break;
                    }
                case 2:
                    {
                        var bar = new Rectangle(bounds.X, bounds.Y + bounds.Height / 2 - Dpi.S(5), bounds.Width, Dpi.S(10));
                        if (ProgressBarRenderer.IsSupported)
                        {
                            ProgressBarRenderer.DrawHorizontalBar(e.Graphics, bar);
                            var fill = new Rectangle(bar.X + 1, bar.Y + 1, (int)((bar.Width - 2) * t.Progress), bar.Height - 2);
                            if (fill.Width > 0) ProgressBarRenderer.DrawHorizontalChunks(e.Graphics, fill);
                        }
                        else
                        {
                            e.Graphics.DrawRectangle(SystemPens.ControlDark, bar);
                            e.Graphics.FillRectangle(SystemBrushes.Highlight, bar.X + 1, bar.Y + 1, (int)((bar.Width - 2) * t.Progress), bar.Height - 2);
                        }
                        break;
                    }
                default:
                    TextRenderer.DrawText(e.Graphics, e.SubItem.Text, list.Font, bounds, fore,
                                          TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                    break;
            }
        }

        private static string StatusText(TransferItem t)
        {
            var sizes = Format.Bytes(t.Transferred) + " of " + Format.Bytes(t.Size);
            switch (t.State)
            {
                case TransferState.Preparing: return "Waiting for the server…";
                case TransferState.Queued: return "Queued — position " + t.QueuePosition;
                case TransferState.Connecting: return "Connecting…";
                case TransferState.Running:
                    if (t.Speed <= 0) return sizes;
                    var left = TimeSpan.FromSeconds((t.Size - t.Transferred) / t.Speed);
                    return sizes + " — " + Format.Bytes((long)t.Speed) + "/s — " + Format.Duration(left) + " left";
                case TransferState.Finished: return "Done — " + Format.Bytes(t.Size);
                case TransferState.Failed: return "Failed: " + t.Error;
                default: return "Stopped at " + sizes;
            }
        }
    }
}
