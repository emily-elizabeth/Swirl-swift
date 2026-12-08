using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using Swirl.Core;

namespace Swirl.Windows
{
    internal static class Format
    {
        public static string Bytes(long count)
        {
            string[] units = { "bytes", "KB", "MB", "GB", "TB" };
            if (count < 1000) return count + (count == 1 ? " byte" : " bytes");
            double value = count;
            int unit = 0;
            while (value >= 1000 && unit < units.Length - 1)
            {
                value /= 1000;
                unit++;
            }
            return value.ToString(value < 10 ? "0.0" : "0") + " " + units[unit];
        }

        public static string Date(DateTime? date) => date.HasValue ? date.Value.ToString("g") : "—";

        public static string Time(DateTime date) => date.ToString("t");

        public static string Duration(TimeSpan span)
        {
            if (span.TotalSeconds < 60) return Math.Max(1, (int)span.TotalSeconds) + "s";
            if (span.TotalMinutes < 60) return (int)span.TotalMinutes + "m " + span.Seconds + "s";
            if (span.TotalHours < 24) return (int)span.TotalHours + "h " + span.Minutes + "m";
            return (int)span.TotalDays + "d " + span.Hours + "h";
        }

        public static string Since(DateTime? date) => date.HasValue ? Duration(DateTime.Now - date.Value) : "—";

        public static string Size(FileItem item)
        {
            return item.Kind.IsFolder() ? item.Size + (item.Size == 1 ? " item" : " items") : Bytes(item.Size);
        }
    }

    internal static class Dpi
    {
        private static float? scale;

        /// <summary>Scales a 96-DPI pixel size to the screen's DPI.</summary>
        public static int S(int pixels)
        {
            if (!scale.HasValue)
            {
                using (var g = Graphics.FromHwnd(IntPtr.Zero)) scale = g.DpiX / 96f;
            }
            return (int)Math.Round(pixels * scale.Value);
        }
    }

    internal static class UserImages
    {
        /// <summary>A square bitmap of the user's custom image, or a generic silhouette.</summary>
        public static Bitmap Make(byte[] data, int size)
        {
            var bitmap = new Bitmap(size, size, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bitmap))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                Image source = null;
                try
                {
                    if (data != null && data.Length > 0) source = Image.FromStream(new MemoryStream(data));
                }
                catch (ArgumentException) { source = null; }

                if (source != null)
                {
                    float s = Math.Min((float)size / source.Width, (float)size / source.Height);
                    float w = source.Width * s, h = source.Height * s;
                    g.DrawImage(source, (size - w) / 2, (size - h) / 2, w, h);
                    source.Dispose();
                }
                else
                {
                    using (var bg = new SolidBrush(Color.FromArgb(200, 205, 212)))
                    using (var fg = new SolidBrush(Color.White))
                    {
                        g.FillEllipse(bg, 0, 0, size - 1, size - 1);
                        float head = size * 0.36f;
                        g.FillEllipse(fg, (size - head) / 2, size * 0.18f, head, head);
                        var state = g.Save();
                        using (var clip = new GraphicsPath())
                        {
                            clip.AddEllipse(0, 0, size - 1, size - 1);
                            g.SetClip(clip);
                            g.FillEllipse(fg, size * 0.18f, size * 0.58f, size * 0.64f, size * 0.6f);
                        }
                        g.Restore(state);
                    }
                }
            }
            return bitmap;
        }

        /// <summary>Scales a picture file down to the 32×32 PNG Wired clients expect.</summary>
        public static byte[] IconPng(string path)
        {
            using (var source = Image.FromFile(path))
            using (var bitmap = new Bitmap(32, 32, PixelFormat.Format32bppArgb))
            {
                using (var g = Graphics.FromImage(bitmap))
                {
                    g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    float s = Math.Min(32f / source.Width, 32f / source.Height);
                    float w = source.Width * s, h = source.Height * s;
                    g.DrawImage(source, (32 - w) / 2, (32 - h) / 2, w, h);
                }
                using (var ms = new MemoryStream())
                {
                    bitmap.Save(ms, ImageFormat.Png);
                    return ms.ToArray();
                }
            }
        }
    }

    /// <summary>Windows' own icons and type names for files, by extension.</summary>
    internal static class ShellIcons
    {
        private const uint SHGFI_ICON = 0x100, SHGFI_SMALLICON = 0x1, SHGFI_USEFILEATTRIBUTES = 0x10, SHGFI_TYPENAME = 0x400;
        private const uint FILE_ATTRIBUTE_DIRECTORY = 0x10, FILE_ATTRIBUTE_NORMAL = 0x80;

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct SHFILEINFO
        {
            public IntPtr hIcon;
            public int iIcon;
            public uint dwAttributes;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szDisplayName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)] public string szTypeName;
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr SHGetFileInfo(string path, uint attributes, ref SHFILEINFO info, uint size, uint flags);

        [DllImport("user32.dll")]
        private static extern bool DestroyIcon(IntPtr icon);

        private static readonly Dictionary<string, string> typeNames = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        /// <summary>Returns the ImageList key for an item, adding its icon on first use.</summary>
        public static string Key(ImageList list, FileItem item)
        {
            string key = item.Kind.IsFolder() ? "folder:" + (int)item.Kind : "ext:" + Path.GetExtension(item.Name).ToLowerInvariant();
            if (list.Images.ContainsKey(key)) return key;
            Image image = null;
            try
            {
                var info = new SHFILEINFO();
                var name = item.Kind.IsFolder() ? "folder" : "file" + Path.GetExtension(item.Name);
                SHGetFileInfo(name, item.Kind.IsFolder() ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL, ref info,
                              (uint)Marshal.SizeOf(typeof(SHFILEINFO)), SHGFI_ICON | SHGFI_SMALLICON | SHGFI_USEFILEATTRIBUTES);
                if (info.hIcon != IntPtr.Zero)
                {
                    using (var icon = Icon.FromHandle(info.hIcon)) image = icon.ToBitmap();
                    DestroyIcon(info.hIcon);
                }
            }
            catch (Exception) { image = null; }
            if (image == null) image = item.Kind.IsFolder() ? SystemIcons.Application.ToBitmap() : SystemIcons.WinLogo.ToBitmap();
            list.Images.Add(key, image);
            return key;
        }

        public static string TypeName(FileItem item)
        {
            if (item.Kind.IsFolder()) return item.Kind.Label();
            var ext = Path.GetExtension(item.Name);
            if (ext.Length == 0) return "File";
            string name;
            if (typeNames.TryGetValue(ext, out name)) return name;
            name = ext.TrimStart('.').ToUpperInvariant() + " File";
            try
            {
                var info = new SHFILEINFO();
                SHGetFileInfo("file" + ext, FILE_ATTRIBUTE_NORMAL, ref info, (uint)Marshal.SizeOf(typeof(SHFILEINFO)),
                              SHGFI_TYPENAME | SHGFI_USEFILEATTRIBUTES);
                if (!string.IsNullOrEmpty(info.szTypeName)) name = info.szTypeName;
            }
            catch (Exception) { }
            typeNames[ext] = name;
            return name;
        }
    }

    internal static class NativeMethods
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct FLASHWINFO
        {
            public uint cbSize;
            public IntPtr hwnd;
            public uint dwFlags;
            public uint uCount;
            public uint dwTimeout;
        }

        [DllImport("user32.dll")]
        private static extern bool FlashWindowEx(ref FLASHWINFO info);

        /// <summary>Flashes the taskbar button until the window comes to the front.</summary>
        public static void Flash(Form form)
        {
            try
            {
                var info = new FLASHWINFO
                {
                    cbSize = (uint)Marshal.SizeOf(typeof(FLASHWINFO)),
                    hwnd = form.Handle,
                    dwFlags = 3 | 12, // FLASHW_ALL | FLASHW_TIMERNOFG
                    uCount = uint.MaxValue,
                    dwTimeout = 0,
                };
                FlashWindowEx(ref info);
            }
            catch (Exception) { }
        }
    }

    /// <summary>A small "enter some text" dialog.</summary>
    internal sealed class InputDialog : Form
    {
        private readonly SpellTextBox input;

        private InputDialog(string title, string prompt, string initial, string okText, bool multiline, bool spellCheck)
        {
            Text = title;
            Font = SystemFonts.MessageBoxFont;
            FormBorderStyle = multiline ? FormBorderStyle.Sizable : FormBorderStyle.FixedDialog;
            Icon = AppIcon.Window;
            MinimizeBox = false;
            MaximizeBox = false;
            ShowInTaskbar = false;
            StartPosition = FormStartPosition.CenterParent;
            ClientSize = new Size(Dpi.S(420), Dpi.S(multiline ? 260 : 130));
            MinimumSize = new Size(Dpi.S(320), Dpi.S(multiline ? 200 : 150));
            Padding = new Padding(Dpi.S(12));

            var label = new Label { Text = prompt, Dock = DockStyle.Top, AutoSize = true, Padding = new Padding(0, 0, 0, Dpi.S(6)) };
            input = new SpellTextBox
            {
                Multiline = multiline,
                CheckSpelling = spellCheck,
                Text = initial ?? "",
                Dock = multiline ? DockStyle.Fill : DockStyle.Top,
            };
            // Enter (in one line) and Escape close the dialog, as the OK and Cancel buttons do.
            input.KeyDown += (s, e) =>
            {
                if (e.KeyCode == Keys.Escape) { e.Handled = true; DialogResult = DialogResult.Cancel; }
                else if (e.KeyCode == Keys.Enter && !multiline) { e.Handled = true; DialogResult = DialogResult.OK; }
            };
            var ok = new Button { Text = okText, DialogResult = DialogResult.OK, AutoSize = true };
            var cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, AutoSize = true };
            var buttons = new FlowLayoutPanel
            {
                Dock = DockStyle.Bottom, FlowDirection = FlowDirection.RightToLeft, AutoSize = true,
                Padding = new Padding(0, Dpi.S(8), 0, 0),
            };
            buttons.Controls.Add(cancel);
            buttons.Controls.Add(ok);
            Controls.Add(input);
            Controls.Add(label);
            Controls.Add(buttons);
            AcceptButton = multiline ? null : ok;
            CancelButton = cancel;
            Shown += (s, e) => { input.Focus(); input.SelectAll(); };
        }

        /// <summary>Returns the entered text, or null if cancelled. spellCheck underlines
        /// misspelled words, for prose rather than names.</summary>
        public static string Ask(IWin32Window owner, string title, string prompt, string initial = "", string okText = "OK",
                                 bool multiline = false, bool spellCheck = false)
        {
            using (var dialog = new InputDialog(title, prompt, initial, okText, multiline, spellCheck))
                return dialog.ShowDialog(owner) == DialogResult.OK ? dialog.input.Text : null;
        }
    }

    /// <summary>Swirl's icon for window title bars, from the Swirl.ico built into the program.</summary>
    internal static class AppIcon
    {
        private static Icon window;

        public static Icon Window
        {
            get
            {
                if (window != null) return window;
                using (var stream = typeof(AppIcon).Assembly.GetManifestResourceStream("Swirl.ico"))
                    window = stream != null ? new Icon(stream) : SystemIcons.Application;
                return window;
            }
        }
    }
}
