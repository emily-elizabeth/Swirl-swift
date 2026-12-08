using System;
using System.Globalization;
using System.Windows.Forms;
using System.Windows.Forms.Integration;
using System.Windows.Markup;
using W = System.Windows;
using WC = System.Windows.Controls;
using WI = System.Windows.Input;
using WM = System.Windows.Media;

namespace Swirl.Windows
{
    /// <summary>
    /// A text box that underlines misspelled words and offers corrections when
    /// one is right-clicked, using Windows' own spell checker. WinForms' TextBox
    /// has none, so this hosts WPF's, and acts like a TextBox to the code around
    /// it: Text, Clear, SelectAll, Focus, ReadOnly, Font and KeyDown.
    /// </summary>
    internal sealed class SpellTextBox : ElementHost
    {
        private readonly WC.TextBox box;
        private bool multiline;

        public SpellTextBox()
        {
            box = new WC.TextBox
            {
                BorderThickness = new W.Thickness(1),
                Padding = new W.Thickness(2, 1, 2, 1),
                VerticalContentAlignment = W.VerticalAlignment.Center,
                // Words are checked in the language of the text, which WPF otherwise takes to be en-US.
                Language = XmlLanguage.GetLanguage(CultureInfo.CurrentCulture.IetfLanguageTag),
            };
            WC.SpellCheck.SetIsEnabled(box, true);
            box.PreviewKeyDown += OnPreviewKeyDown;
            box.TextChanged += (s, e) => OnTextChanged(EventArgs.Empty);
            Child = box;
            ApplyFont();
        }

        /// <summary>On unless turned off, for text that isn't prose (names, say).</summary>
        public bool CheckSpelling
        {
            get { return WC.SpellCheck.GetIsEnabled(box); }
            set { WC.SpellCheck.SetIsEnabled(box, value); }
        }

        public override string Text
        {
            // The base constructor can ask before the box exists.
            get { return box == null ? base.Text : box.Text; }
            set { if (box == null) base.Text = value; else box.Text = value ?? ""; }
        }

        public bool Multiline
        {
            get { return multiline; }
            set
            {
                multiline = value;
                box.AcceptsReturn = value;
                box.TextWrapping = value ? W.TextWrapping.Wrap : W.TextWrapping.NoWrap;
                box.VerticalScrollBarVisibility = value ? WC.ScrollBarVisibility.Auto : WC.ScrollBarVisibility.Hidden;
                box.VerticalContentAlignment = value ? W.VerticalAlignment.Top : W.VerticalAlignment.Center;
                if (!value) Height = PreferredHeight;
            }
        }

        public bool ReadOnly
        {
            get { return box.IsReadOnly; }
            set { box.IsReadOnly = value; }
        }

        public int TextLength => box.Text.Length;

        /// <summary>The height of one line of text, as TextBox.PreferredHeight.</summary>
        public int PreferredHeight
        {
            get
            {
                var dips = box.FontFamily.LineSpacing * box.FontSize
                    + box.Padding.Top + box.Padding.Bottom
                    + box.BorderThickness.Top + box.BorderThickness.Bottom + 4;
                return Dpi.S((int)Math.Ceiling(dips));
            }
        }

        public void Clear() => box.Clear();

        public void SelectAll() => box.SelectAll();

        public new bool Focus()
        {
            var focused = base.Focus();
            box.Focus();
            return focused;
        }

        /// <summary>Raised for each key, before the box acts on it. Setting Handled
        /// or SuppressKeyPress keeps the box from acting on it.</summary>
        public new event KeyEventHandler KeyDown;

        private void OnPreviewKeyDown(object sender, WI.KeyEventArgs e)
        {
            var handler = KeyDown;
            if (handler == null) return;
            var key = e.Key == WI.Key.System ? e.SystemKey : e.Key;
            var keys = (Keys)WI.KeyInterop.VirtualKeyFromKey(key);
            var modifiers = WI.Keyboard.Modifiers;
            if ((modifiers & WI.ModifierKeys.Control) != 0) keys |= Keys.Control;
            if ((modifiers & WI.ModifierKeys.Shift) != 0) keys |= Keys.Shift;
            if ((modifiers & WI.ModifierKeys.Alt) != 0) keys |= Keys.Alt;
            var args = new KeyEventArgs(keys);
            handler(this, args);
            if (args.Handled || args.SuppressKeyPress) e.Handled = true;
        }

        protected override void OnFontChanged(EventArgs e)
        {
            base.OnFontChanged(e);
            ApplyFont();
        }

        protected override void OnEnabledChanged(EventArgs e)
        {
            base.OnEnabledChanged(e);
            box.IsEnabled = Enabled;
        }

        private void ApplyFont()
        {
            if (box == null) return;
            var font = Font;
            box.FontFamily = new WM.FontFamily(font.Name);
            box.FontSize = font.SizeInPoints * 96.0 / 72.0;   // WPF sizes are in 1/96 inch
            box.FontWeight = font.Bold ? W.FontWeights.Bold : W.FontWeights.Normal;
            box.FontStyle = font.Italic ? W.FontStyles.Italic : W.FontStyles.Normal;
            if (!multiline) Height = PreferredHeight;
        }
    }
}
