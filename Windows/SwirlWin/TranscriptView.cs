using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace Swirl.Windows
{
    /// <summary>One piece of a transcript line: text, and the style it's shown in.</summary>
    internal struct TranscriptRun
    {
        public readonly string Style;
        public readonly string Text;

        public TranscriptRun(string style, string text)
        {
            Style = style;
            Text = text ?? "";
        }
    }

    /// <summary>
    /// Shows chat, private messages and news with Microsoft Edge WebView2, so
    /// emoji are drawn in colour (RichTextBox draws them with GDI, in black and
    /// white). Text only ever goes into the page as text, never as HTML; links
    /// in it are made clickable and open in the default browser.
    /// </summary>
    /// <remarks>
    /// Styles: "time", "nick", "nick me", "text", "action", "broadcast",
    /// "notice" and "muted" for lines; "nick", "date" and "body" for news posts.
    /// </remarks>
    internal sealed class TranscriptView : UserControl
    {
        private const string RuntimeDownload = "https://go.microsoft.com/fwlink/p/?LinkId=2124703";

        // One for every view: they share a data folder.
        private static Task<CoreWebView2Environment> environment;

        private readonly WebView2 web;
        private readonly List<string> pending = new List<string>();
        private bool started, loaded, flushQueued;

        public TranscriptView()
        {
            BackColor = SystemColors.Window;
            web = new WebView2 { Dock = DockStyle.Fill, DefaultBackgroundColor = SystemColors.Window };
            Controls.Add(web);
            Queue("{\"op\":\"colors\",\"back\":" + Json(Css(SystemColors.Window))
                  + ",\"text\":" + Json(Css(SystemColors.WindowText))
                  + ",\"gray\":" + Json(Css(SystemColors.GrayText)) + "}");
            QueueFont();
        }

        public static TranscriptRun Run(string style, string text) => new TranscriptRun(style, text);

        public void Clear() => Queue("{\"op\":\"clear\"}");

        /// <summary>Adds a line ("line", "post" or "placeholder") made of runs. The view
        /// follows new lines when it was already at the bottom.</summary>
        public void Add(string block, params TranscriptRun[] runs)
        {
            var op = new StringBuilder("{\"op\":\"add\",\"block\":").Append(Json(block)).Append(",\"runs\":[");
            for (int i = 0; i < runs.Length; i++)
            {
                if (i > 0) op.Append(',');
                op.Append("{\"c\":").Append(Json(runs[i].Style)).Append(",\"t\":").Append(Json(runs[i].Text)).Append('}');
            }
            Queue(op.Append("]}").ToString());
        }

        public void ScrollToEnd() => Queue("{\"op\":\"end\"}");

        public void ScrollToTop() => Queue("{\"op\":\"top\"}");

        protected override void OnFontChanged(EventArgs e)
        {
            base.OnFontChanged(e);
            QueueFont();
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            if (!started)
            {
                started = true;
                Start();
            }
        }

        private async void Start()
        {
            try
            {
                if (environment == null)
                {
                    var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Swirl", "WebView2");
                    environment = CoreWebView2Environment.CreateAsync(null, folder);
                }
                await web.EnsureCoreWebView2Async(await environment);
            }
            catch (WebView2RuntimeNotFoundException)
            {
                ShowProblem("Swirl shows chat with Microsoft Edge WebView2, which isn't installed. Get it from Microsoft.", RuntimeDownload);
                return;
            }
            catch (Exception ex)
            {
                ShowProblem("The chat view couldn't start: " + ex.Message, null);
                return;
            }
            if (IsDisposed) return;

            var core = web.CoreWebView2;
            var settings = core.Settings;
            settings.AreDevToolsEnabled = false;
            settings.AreDefaultScriptDialogsEnabled = false;
            settings.AreBrowserAcceleratorKeysEnabled = false;   // no reload, find or print; copy still works
            settings.IsStatusBarEnabled = false;
            settings.IsZoomControlEnabled = false;               // the size comes from the chat font setting
            settings.IsGeneralAutofillEnabled = false;
            settings.IsPasswordAutosaveEnabled = false;
            settings.IsWebMessageEnabled = true;

            core.WebMessageReceived += (s, e) => OpenLink(e.TryGetWebMessageAsString());
            core.NewWindowRequested += (s, e) => { e.Handled = true; OpenLink(e.Uri); };
            // The page is the only thing ever shown: no links, dropped files or reloads.
            core.NavigationStarting += (s, e) => { if (loaded) e.Cancel = true; };
            core.NavigationCompleted += (s, e) =>
            {
                if (loaded) return;
                loaded = true;
                Flush();
            };
            core.NavigateToString(Page);
        }

        private void Queue(string op)
        {
            if (IsDisposed) return;
            pending.Add(op);
            // A burst of lines (a redraw, say) goes over in one script.
            if (loaded && !flushQueued && IsHandleCreated)
            {
                flushQueued = true;
                BeginInvoke((Action)(() => { flushQueued = false; Flush(); }));
            }
        }

        private void Flush()
        {
            if (!loaded || pending.Count == 0 || IsDisposed) return;
            var script = "swirl.run([" + string.Join(",", pending) + "])";
            pending.Clear();
            try { _ = web.ExecuteScriptAsync(script); }
            catch (InvalidOperationException) { }   // closing
        }

        private void QueueFont()
        {
            var font = Font;
            Queue("{\"op\":\"font\",\"family\":" + Json(font.Name)
                  + ",\"size\":" + font.SizeInPoints.ToString("0.##", System.Globalization.CultureInfo.InvariantCulture) + "}");
        }

        private void ShowProblem(string message, string link)
        {
            if (IsDisposed) return;
            web.Visible = false;
            var label = new LinkLabel { Dock = DockStyle.Fill, Text = message, Padding = new Padding(Dpi.S(8)) };
            if (link != null) label.LinkArea = new LinkArea(message.LastIndexOf("Get it", StringComparison.Ordinal), "Get it from Microsoft".Length);
            else label.LinkArea = new LinkArea(0, 0);
            label.LinkClicked += (s, e) => OpenLink(link);
            Controls.Add(label);
        }

        /// <summary>Opens web and mail links in the default browser or mail program; nothing else.</summary>
        private static void OpenLink(string link)
        {
            if (string.IsNullOrEmpty(link)) return;
            if (link.StartsWith("www.", StringComparison.OrdinalIgnoreCase)) link = "http://" + link;
            if (!Uri.TryCreate(link, UriKind.Absolute, out var uri)) return;
            if (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps
                && uri.Scheme != Uri.UriSchemeFtp && uri.Scheme != Uri.UriSchemeMailto) return;
            try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true }); }
            catch (Exception) { }
        }

        private static string Css(Color c) => "#" + c.R.ToString("X2") + c.G.ToString("X2") + c.B.ToString("X2");

        /// <summary>A JSON string literal.</summary>
        internal static string Json(string s)
        {
            var b = new StringBuilder(s.Length + 2).Append('"');
            foreach (var ch in s)
            {
                switch (ch)
                {
                    case '"': b.Append("\\\""); break;
                    case '\\': b.Append("\\\\"); break;
                    case '\n': b.Append("\\n"); break;
                    case '\r': b.Append("\\r"); break;
                    case '\t': b.Append("\\t"); break;
                    default:
                        // Control characters, and the two line separators JavaScript once refused in strings.
                        if (ch < ' ' || ch == '\u2028' || ch == '\u2029') b.Append("\\u").Append(((int)ch).ToString("x4"));
                        else b.Append(ch);
                        break;
                }
            }
            return b.Append('"').ToString();
        }

        private const string Page = @"<!DOCTYPE html>
<html><head><meta charset=""utf-8"">
<meta http-equiv=""Content-Security-Policy"" content=""default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'"">
<style>
  :root { --back: #fff; --text: #000; --gray: #6d6d6d; }
  html, body { margin: 0; background: var(--back); color: var(--text); }
  body { padding: 4px 6px; font-family: 'Segoe UI', 'Segoe UI Emoji', sans-serif; font-size: 10pt; cursor: default; }
  .line, .placeholder { white-space: pre-wrap; overflow-wrap: anywhere; }
  .time, .muted, .notice, .date { color: var(--gray); }
  .nick { font-weight: bold; }
  .me { color: #4169e1; }
  .action { font-style: italic; }
  .broadcast { color: #ff8c00; font-weight: bold; }
  .post + .post { margin-top: 1.1em; }
  .post .date { font-size: 0.85em; margin-left: 0.8em; }
  .post .body { display: block; white-space: pre-wrap; overflow-wrap: anywhere; }
  a { color: #0066cc; cursor: pointer; }
</style></head>
<body><div id=""log""></div>
<script>
'use strict';
const log = document.getElementById('log');
const links = /(?:https?:\/\/|ftp:\/\/|mailto:|www\.)[^\s<>""]+/gi;

// Text with its links made clickable; never parsed as HTML.
function addText(parent, s) {
  let at = 0, m;
  links.lastIndex = 0;
  while ((m = links.exec(s)) !== null) {
    const url = m[0].replace(/[.,;:!?'"")\]}]+$/, '');
    if (url.length < 5) continue;
    parent.append(s.slice(at, m.index));
    const a = document.createElement('a');
    a.href = /^www\./i.test(url) ? 'http://' + url : url;
    a.textContent = url;
    parent.append(a);
    at = m.index + url.length;
    links.lastIndex = at;
  }
  parent.append(s.slice(at));
}

function atEnd() {
  return window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 30;
}

window.swirl = {
  run(ops) {
    let follow = atEnd(), top = false;
    for (const op of ops) {
      switch (op.op) {
        case 'clear': log.textContent = ''; follow = true; top = false; break;
        case 'add': {
          const line = document.createElement('div');
          line.className = op.block;
          for (const r of op.runs) {
            const span = document.createElement('span');
            span.className = r.c;
            addText(span, r.t);
            line.append(span);
          }
          log.append(line);
          break;
        }
        case 'font':
          document.body.style.fontFamily = '""' + op.family.replace(/[""\\]/g, '') + '"", ""Segoe UI Emoji"", sans-serif';
          document.body.style.fontSize = op.size + 'pt';
          break;
        case 'colors': {
          const style = document.documentElement.style;
          style.setProperty('--back', op.back);
          style.setProperty('--text', op.text);
          style.setProperty('--gray', op.gray);
          break;
        }
        case 'end': follow = true; top = false; break;
        case 'top': top = true; follow = false; break;
      }
    }
    if (top) window.scrollTo(0, 0);
    else if (follow) window.scrollTo(0, document.documentElement.scrollHeight);
  }
};

document.addEventListener('click', e => {
  const a = e.target.closest('a');
  if (!a) return;
  e.preventDefault();
  window.chrome.webview.postMessage(a.href);
});
</script></body></html>";
    }
}
