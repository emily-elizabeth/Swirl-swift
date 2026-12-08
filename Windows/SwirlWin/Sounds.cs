using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Media;
using System.Windows.Forms;

namespace Swirl.Windows
{
    /// <summary>What a sound can be assigned to in Settings.</summary>
    internal enum SoundEvent { Connected, UserJoined, UserLeft, Chat, PrivateMessage, NewsPosted, TransferFinished }

    /// <summary>
    /// The sounds for events. What is chosen for an event is kept in the settings as
    /// <see cref="None"/>, <see cref="WindowsDefault"/> or the path of a .wav file.
    /// </summary>
    internal static class Sounds
    {
        public const string None = "none";
        /// <summary>The sound Windows itself has for a notice ("Asterisk" in its sound settings).</summary>
        public const string WindowsDefault = "default";

        public static string Title(SoundEvent e)
        {
            switch (e)
            {
                case SoundEvent.Connected: return "Connected";
                case SoundEvent.UserJoined: return "User joined";
                case SoundEvent.UserLeft: return "User left";
                case SoundEvent.Chat: return "Chat";
                case SoundEvent.PrivateMessage: return "Private message";
                case SoundEvent.NewsPosted: return "News posted";
                default: return "Transfers finished";
            }
        }

        /// <summary>What plays while nothing has been chosen.</summary>
        public static string DefaultFor(SoundEvent e) => e == SoundEvent.PrivateMessage ? WindowsDefault : None;

        /// <summary>The .wav files that come with Windows, by name.</summary>
        public static List<string> Installed()
        {
            var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Media");
            try
            {
                // "*.wav" alone also finds longer extensions that begin with it.
                return Directory.GetFiles(folder, "*.wav")
                    .Where(f => f.EndsWith(".wav", StringComparison.OrdinalIgnoreCase))
                    .OrderBy(f => Path.GetFileNameWithoutExtension(f), StringComparer.CurrentCultureIgnoreCase).ToList();
            }
            catch (IOException) { return new List<string>(); }
            catch (UnauthorizedAccessException) { return new List<string>(); }
        }

        public static void Play(SoundEvent e) => Play(AppSettings.Sound(e));

        /// <summary>
        /// Plays what is chosen for an event. False if that is a file which is gone or
        /// which Windows can't play: SoundPlayer takes .wav files only, and of those not
        /// every kind.
        /// </summary>
        public static bool Play(string choice)
        {
            if (choice == None) return true;
            if (choice == WindowsDefault)
            {
                SystemSounds.Asterisk.Play();
                return true;
            }
            if (!File.Exists(choice)) return false;
            try
            {
                // Play reads the file's header and hands the path to Windows, which plays
                // it by itself, so the player isn't needed after that.
                using (var player = new SoundPlayer(choice)) player.Play();
                return true;
            }
            catch (InvalidOperationException) { return false; }
            catch (FileNotFoundException) { return false; }
            catch (UriFormatException) { return false; }    // a path SoundPlayer can't take
        }
    }

    /// <summary>
    /// The dialog to choose a sound for each event. OK puts the choices into the
    /// dictionary it was given; saving them is left to the caller.
    /// </summary>
    internal sealed class SoundsForm : Form
    {
        /// <summary>An entry of a sound list.</summary>
        private sealed class Choice
        {
            public readonly string Name, Value;
            public Choice(string name, string value) { Name = name; Value = value; }
            public override string ToString() => Name;
        }

        public SoundsForm(Dictionary<SoundEvent, string> sounds)
        {
            Text = "Sounds";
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
            var installed = Sounds.Installed();
            var lists = new Dictionary<SoundEvent, ComboBox>();
            int row = 0;
            foreach (SoundEvent sound in Enum.GetValues(typeof(SoundEvent)))
            {
                var list = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = Dpi.S(200) };
                list.Items.Add(new Choice("None", Sounds.None));
                list.Items.Add(new Choice("Windows default", Sounds.WindowsDefault));
                foreach (var path in installed) list.Items.Add(FileChoice(path));
                SelectChoice(list, sounds[sound]);
                lists[sound] = list;

                var play = new Button { Text = "Play", AutoSize = true };
                var choose = new Button { Text = "Choose File…", AutoSize = true };
                play.Click += (s, e) => Preview(list);
                choose.Click += (s, e) =>
                {
                    using (var dialog = new OpenFileDialog { Filter = "Sounds|*.wav", Title = "Choose a sound" })
                    {
                        if (dialog.ShowDialog(this) != DialogResult.OK) return;
                        SelectChoice(list, dialog.FileName);
                        Preview(list);
                    }
                };
                var controls = new FlowLayoutPanel { AutoSize = true, WrapContents = false };
                controls.Controls.AddRange(new Control[] { list, play, choose });
                grid.Controls.Add(new Label { Text = Sounds.Title(sound) + ":", AutoSize = true, Anchor = AnchorStyles.Left, Margin = new Padding(0, Dpi.S(6), Dpi.S(8), 0) }, 0, row);
                grid.Controls.Add(controls, 1, row);
                row++;
            }
            var note = new Label { Text = "Chat plays for what others write in a chat you are in.\nPrivate message stays quiet while you are looking at that conversation.\nTransfers finished plays when the last transfer under way is done.", AutoSize = true, ForeColor = SystemColors.GrayText, Margin = new Padding(0, Dpi.S(10), 0, 0) };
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

            ok.Click += (s, e) =>
            {
                foreach (var pair in lists) sounds[pair.Key] = ((Choice)pair.Value.SelectedItem).Value;
            };
        }

        private static Choice FileChoice(string path)
        {
            return new Choice(Path.GetFileNameWithoutExtension(path) + (File.Exists(path) ? "" : " (missing)"), path);
        }

        /// <summary>Selects the entry for a choice. A file that isn't in the list gets an entry of its own.</summary>
        private static void SelectChoice(ComboBox list, string choice)
        {
            int i = list.Items.Cast<Choice>().ToList().FindIndex(c => string.Equals(c.Value, choice, StringComparison.OrdinalIgnoreCase));
            list.SelectedIndex = i >= 0 ? i : list.Items.Add(FileChoice(choice));
        }

        /// <summary>Plays what a list has selected, and says so if that can't be played.</summary>
        private void Preview(ComboBox list)
        {
            var choice = ((Choice)list.SelectedItem).Value;
            if (Sounds.Play(choice)) return;
            MessageBox.Show(this, File.Exists(choice)
                                ? "Windows can't play this file. It has to be a .wav file, and not every kind of .wav file will do."
                                : "This file isn't there any more.",
                            "Sounds", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
    }
}
