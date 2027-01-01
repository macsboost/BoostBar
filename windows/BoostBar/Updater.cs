using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;

namespace BoostBar
{
    /// Starts BoostBar when you sign in (HKCU Run key).
    static class LoginItem
    {
        const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
        public static bool IsEnabled
        {
            get { try { using (var k = Registry.CurrentUser.OpenSubKey(RunKey)) return k?.GetValue("BoostBar") != null; } catch { return false; } }
        }
        public static void Set(bool on)
        {
            using (var k = Registry.CurrentUser.CreateSubKey(RunKey))
            {
                if (on) k.SetValue("BoostBar", "\"" + Application.ExecutablePath + "\" --login");
                else k.DeleteValue("BoostBar", false);
            }
        }
    }

    /// Checks GitHub Releases for a newer BoostBar-Setup.exe and installs it in place (checksum verified).
    class Updater
    {
        public const string Repo = "macsboost/BoostBar";
        public static string ReleasesPage => "https://github.com/" + Repo + "/releases";
        public static string RepoPage => "https://github.com/" + Repo;
        const string SetupAsset = "BoostBar-Setup.exe";

        public static string CurrentVersion
        {
            get
            {
                var v = Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
                if (string.IsNullOrEmpty(v)) v = Application.ProductVersion;
                var plus = v.IndexOf('+');
                return plus > 0 ? v.Substring(0, plus) : v;
            }
        }

        readonly SynchronizationContext ui = SynchronizationContext.Current;
        bool checking;

        static HttpClient Client()
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            var c = new HttpClient { Timeout = TimeSpan.FromSeconds(30) };
            c.DefaultRequestHeaders.UserAgent.ParseAdd("BoostBar-Windows/" + CurrentVersion);
            return c;
        }

        public void Check(bool userInitiated)
        {
            if (checking) return;
            checking = true;
            Task.Run(async () =>
            {
                string error = null;
                Dictionary<string, object> rel = null;
                try
                {
                    using (var c = Client())
                    {
                        c.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
                        var resp = await c.GetAsync("https://api.github.com/repos/" + Repo + "/releases/latest");
                        if (!resp.IsSuccessStatusCode) error = Friendly(null, resp);
                        else rel = Json.Parse(await resp.Content.ReadAsStringAsync());
                    }
                }
                catch (Exception e) { error = Friendly(e, null); }
                ui.Post(_ =>
                {
                    checking = false;
                    if (rel == null) { if (userInitiated) Alert("Couldn't check for updates", error ?? "Unexpected reply from GitHub."); return; }
                    if (userInitiated) Handle(rel, true);
                    else PromptQueue.Add(done => { try { Handle(rel, false); } finally { done(); } });   // in turn with other prompts
                }, null);
            });
        }

        void Handle(Dictionary<string, object> rel, bool userInitiated)
        {
            var tag = rel.Str("tag_name") ?? "";
            var latest = tag.StartsWith("v") ? tag.Substring(1) : tag;
            if (!IsNewer(latest, CurrentVersion))
            {
                if (userInitiated) Alert("You're up to date", "BoostBar " + CurrentVersion + " is the latest version.");
                return;
            }
            string setupUrl = null, shaUrl = null;
            if (rel.TryGetValue("assets", out var a) && a is IEnumerable list)
                foreach (var o in list)
                    if (o is Dictionary<string, object> asset)
                    {
                        var name = asset.Str("name");
                        if (name == SetupAsset) setupUrl = asset.Str("browser_download_url");
                        if (name == SetupAsset + ".sha256") shaUrl = asset.Str("browser_download_url");
                    }
            if (setupUrl == null || shaUrl == null)
            {
                // The Mac build can finish first: the Windows installer joins the release a few minutes later.
                if (userInitiated && MessageBox.Show("BoostBar " + latest + " is out, but its Windows installer isn't posted yet. Open the releases page?",
                        "BoostBar", MessageBoxButtons.YesNo, MessageBoxIcon.Information) == DialogResult.Yes)
                    Shell.Open(rel.Str("html_url") ?? ReleasesPage);
                return;
            }
            if (!userInitiated && Prefs.AutoUpdate) { Install(setupUrl, shaUrl, latest, quiet: true); return; }

            var notes = PlainNotes(rel.Str("body"));
            using (var f = new UpdatePrompt(latest, notes))
            {
                var r = f.ShowDialog();
                if (f.AutoFromNowOn) Prefs.AutoUpdate = true;
                if (r == DialogResult.Yes) Install(setupUrl, shaUrl, latest, quiet: false);
                else if (r == DialogResult.Retry) Shell.Open(rel.Str("html_url") ?? ReleasesPage);
            }
        }

        void Install(string setupUrl, string shaUrl, string version, bool quiet)
        {
            App.Shared?.Flash(quiet ? "⬇  Updating BoostBar to " + version + "…" : "⬇  Downloading update " + version + "…");
            Task.Run(async () =>
            {
                string error = null, path = null;
                try
                {
                    using (var c = Client())
                    {
                        c.Timeout = TimeSpan.FromMinutes(10);
                        var expected = (await c.GetStringAsync(shaUrl)).Trim().Split(' ', '\t', '\r', '\n')[0].ToLowerInvariant();
                        var bytes = await c.GetByteArrayAsync(setupUrl);
                        string actual;
                        using (var sha = SHA256.Create()) actual = string.Concat(sha.ComputeHash(bytes).Select(b => b.ToString("x2")));
                        if (expected.Length != 64 || actual != expected) error = "The download didn't match its published checksum, so it wasn't installed.";
                        else
                        {
                            path = Path.Combine(Path.GetTempPath(), "BoostBar-Setup-" + version + ".exe");
                            File.WriteAllBytes(path, bytes);
                        }
                    }
                }
                catch (Exception e) { error = Friendly(e, null); }
                ui.Post(_ =>
                {
                    if (error != null) { if (!quiet) Alert("Update failed", error); return; }   // quiet: try again next launch
                    void Run()
                    {
                        try
                        {
                            Process.Start(new ProcessStartInfo(path, quiet ? "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS" : "/SILENT /NORESTART /CLOSEAPPLICATIONS")
                            { UseShellExecute = true });
                            Application.Exit();
                        }
                        catch (Exception e) { if (!quiet) Alert("Update failed", e.Message); }
                    }
                    if (!quiet) { Run(); return; }
                    // a quiet update: say so for a moment before BoostBar closes for the installer
                    App.Shared?.Flash("⬇  Installing BoostBar " + version + ". Back in a moment.");
                    var t = new System.Windows.Forms.Timer { Interval = 2500 };
                    t.Tick += (s, e) => { t.Stop(); t.Dispose(); Run(); };
                    t.Start();
                }, null);
            });
        }

        /// At launch: delete installers left in the temp folder by earlier updates (an installer can't delete itself).
        public static void DeleteOldInstallers()
        {
            try
            {
                foreach (var f in Directory.GetFiles(Path.GetTempPath(), "BoostBar-Setup-*.exe"))
                    try { if ((DateTime.Now - File.GetLastWriteTime(f)).TotalMinutes > 10) File.Delete(f); } catch { }
            }
            catch { }
        }

        /// Plain words for a failed request: offline, GitHub's rate limit, or the error itself.
        static string Friendly(Exception e, HttpResponseMessage resp)
        {
            if (e != null)
            {
                var b = e is AggregateException ae ? ae.GetBaseException() : e;
                if (b is HttpRequestException || b is TaskCanceledException || b is WebException)
                    return "This PC seems to be offline, or GitHub can't be reached. Try again when you're connected.";
                return b.Message;
            }
            var code = (int)resp.StatusCode;
            var remaining = resp.Headers.TryGetValues("X-RateLimit-Remaining", out var v) ? v.FirstOrDefault() : null;
            if (code == 429 || (code == 403 && remaining == "0"))
                return "GitHub is limiting how often this PC can check. Try again in an hour, or open the releases page.";
            if (code == 404) return "No releases are published yet.";
            return "GitHub answered with an error (HTTP " + code + "). Try again later.";
        }

        /// The release notes as a short plain paragraph: the first paragraph with words in it, without headings, Markdown
        /// symbols or links (GitHub's generated "Full Changelog" line is skipped).
        public static string PlainNotes(string body, int limit = 280)
        {
            if (string.IsNullOrWhiteSpace(body)) return "";
            foreach (var para in body.Replace("\r", "").Split(new[] { "\n\n" }, StringSplitOptions.None))
            {
                var p = string.Join("\n", para.Split('\n').Where(l => !l.TrimStart().StartsWith("#")));
                foreach (var (pattern, repl) in new[]
                {
                    (@"!\[[^\]]*\]\([^)]*\)", ""), (@"\[([^\]]*)\]\([^)]*\)", "$1"), (@"https?://\S+", ""),
                    (@"(?m)^\s*([-*+]|\d+\.)\s+", ""), (@"(?m)^\s*>\s?", ""), (@"[*_`~]+", ""), (@"\s+", " "),
                })
                    p = System.Text.RegularExpressions.Regex.Replace(p, pattern, repl);
                p = p.Trim();
                if (p == "" || p.ToLowerInvariant().StartsWith("full changelog")) continue;
                return p.Length > limit ? p.Substring(0, limit).Trim() + "…" : p;
            }
            return "";
        }

        /// `BoostBar.exe --selftest <file>`: the version comparison and the notes cleanup the updater relies on, written to
        /// the file (a Windows app has no console); exit 0 = passed.
        public static int SelfTest(string path)
        {
            int checks = 0, failures = 0;
            var log = new System.Text.StringBuilder();
            void Expect(bool ok, string what) { checks++; if (!ok) { failures++; log.AppendLine("FAIL " + what); } }
            foreach (var (a, b, want) in new[]
            {
                ("1.3.148", "1.3.147", true), ("1.3.147", "1.3.148", false), ("1.3.147", "1.3.147", false),
                ("1.10.0", "1.9.9", true), ("2.0", "1.99.99", true), ("1.3", "1.3.0", false), ("1.3.0.1", "1.3", true),
                ("1.3.148-beta", "1.3.147", true), ("1.3.147", "1.3.147-beta", false), ("v1.3.148", "1.3.147", false),
            })
                Expect(IsNewer(a, b) == want, "IsNewer(" + a + ", " + b + ") should be " + want);
            foreach (var (body, want) in new[]
            {
                ((string)null, ""),
                ("## What's Changed\n* Fix by @someone in https://github.com/x/y/pull/1\n\n**Full Changelog**: https://x", "Fix by @someone in"),
                ("Santa season: a **hat** on the [eyes](https://x.com).\n\nSecond paragraph.", "Santa season: a hat on the eyes."),
                ("- one\n- two", "one two"),
            })
                Expect(PlainNotes(body) == want, "PlainNotes(" + (body ?? "null") + ") = \"" + PlainNotes(body) + "\", wanted \"" + want + "\"");
            Expect(PlainNotes(string.Concat(Enumerable.Repeat("word ", 200))).Length <= 281, "PlainNotes is capped");
            // Keep Awake comes back after a restart of BoostBar: on stays on, a timer keeps what it has left, and a
            // timer that ran out in the meantime (or Keep Awake turned off) stays off.
            var t0 = new DateTime(2027, 1, 1, 12, 0, 0, DateTimeKind.Utc);
            Expect(KeepAwake.Resume(false, null, t0) == (false, (TimeSpan?)null), "Keep Awake off stays off");
            Expect(!KeepAwake.Resume(false, t0.AddMinutes(10), t0).On, "off stays off even with a time saved");
            Expect(KeepAwake.Resume(true, null, t0) == (true, (TimeSpan?)null), "Keep Awake on comes back on");
            Expect(KeepAwake.Resume(true, t0.AddMinutes(10), t0) == (true, (TimeSpan?)TimeSpan.FromMinutes(10)), "a timer keeps its time left");
            Expect(!KeepAwake.Resume(true, t0.AddSeconds(-5), t0).On, "a timer that ran out stays off");
            Expect(!KeepAwake.Resume(true, t0, t0).On, "a timer ending now is off");
            log.AppendLine(failures == 0 ? "self-test: all " + checks + " checks passed" : "self-test: " + failures + " of " + checks + " checks FAILED");
            if (path != null) File.WriteAllText(path, log.ToString());
            return failures == 0 ? 0 : 1;
        }

        public static bool IsNewer(string a, string b)
        {
            int[] P(string s) => s.Split('.').Select(x => int.TryParse(new string(x.TakeWhile(char.IsDigit).ToArray()), out var n) ? n : 0).ToArray();
            var x1 = P(a); var y1 = P(b);
            for (var i = 0; i < Math.Max(x1.Length, y1.Length); i++)
            {
                var p = i < x1.Length ? x1[i] : 0; var q = i < y1.Length ? y1[i] : 0;
                if (p != q) return p > q;
            }
            return false;
        }

        public static void Alert(string title, string text) => MessageBox.Show(text, title, MessageBoxButtons.OK, MessageBoxIcon.Information);
    }

    /// "BoostBar x.y.z is available" with Install / Release Notes / Later and an auto-update checkbox. Laid out like the
    /// Mac's: the title, the version you have, the notes as wrapped text (scrolling only when they're long), the box,
    /// then the buttons along the bottom with Install on the right. The window fits what it holds.
    class UpdatePrompt : Form
    {
        readonly CheckBox auto = new CheckBox { Text = "Install future updates automatically", AutoSize = true, Margin = new Padding(0, 14, 0, 0) };
        public bool AutoFromNowOn => auto.Checked;
        const int TextWidth = 440;

        public UpdatePrompt(string version, string notes)
        {
            Text = "BoostBar Update";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = MinimizeBox = false;
            ShowInTaskbar = true;
            StartPosition = FormStartPosition.CenterScreen;
            Font = new System.Drawing.Font("Segoe UI", 9.5f);
            AutoScaleMode = AutoScaleMode.Dpi;
            TopMost = true;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
            Padding = new Padding(20, 16, 20, 16);

            var col = new TableLayoutPanel { ColumnCount = 1, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Dock = DockStyle.Fill };
            var title = new Label { Text = "BoostBar " + version + " is available", Font = new System.Drawing.Font("Segoe UI Semibold", 13f), AutoSize = true, Margin = new Padding(0) };
            var sub = new Label { Text = "You have " + Updater.CurrentVersion + ".", AutoSize = true, ForeColor = System.Drawing.SystemColors.GrayText, Margin = new Padding(0, 4, 0, 0) };
            col.Controls.Add(title);
            col.Controls.Add(sub);
            if (!string.IsNullOrWhiteSpace(notes))
            {
                // the notes wrap to the window's width; a long set scrolls in a box no taller than about 12 lines
                var body = new Label { Text = notes.Replace("\n", "\r\n"), AutoSize = true, MaximumSize = new System.Drawing.Size(TextWidth - 20, 0), Margin = new Padding(0) };
                var holder = new Panel { AutoScroll = true, Width = TextWidth, Margin = new Padding(0, 12, 0, 0), Padding = new Padding(0, 0, 4, 0) };
                holder.Controls.Add(body);
                col.Controls.Add(holder);
                // sized once the window has its font and DPI scale: all of the notes, up to about 12 lines
                Load += (o, e) => holder.Height = Math.Min(body.PreferredSize.Height + 2, 12 * Font.Height);
            }
            else col.Controls.Add(new Panel { Width = TextWidth, Height = 4, Margin = new Padding(0) });
            col.Controls.Add(auto);

            var buttons = new FlowLayoutPanel { FlowDirection = FlowDirection.RightToLeft, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Width = TextWidth, Dock = DockStyle.Fill, Margin = new Padding(0, 16, 0, 0), WrapContents = false };
            var install = new Button { Text = "Install && Relaunch", DialogResult = DialogResult.Yes, AutoSize = true, MinimumSize = new System.Drawing.Size(150, 32), Margin = new Padding(8, 0, 0, 0) };
            var page = new Button { Text = "Release Notes", DialogResult = DialogResult.Retry, AutoSize = true, MinimumSize = new System.Drawing.Size(112, 32), Margin = new Padding(8, 0, 0, 0) };
            var later = new Button { Text = "Later", DialogResult = DialogResult.Cancel, AutoSize = true, MinimumSize = new System.Drawing.Size(88, 32), Margin = new Padding(0) };
            buttons.Controls.AddRange(new Control[] { install, page, later });
            col.Controls.Add(buttons);
            col.MinimumSize = new System.Drawing.Size(TextWidth, 0);
            Controls.Add(col);
            AcceptButton = install; CancelButton = later;
        }
    }

    /// Anonymous install counter: one small JSON POST to biz-cord.com per version per PC (random ID, version,
    /// Windows version, CPU type). Retries on later launches until the server answers 2xx. Can be turned off.
    static class InstallPing
    {
        const string Endpoint = "https://biz-cord.com/api/public/boostbar/install";

        public static void SendIfNeeded()
        {
            if (!Prefs.ShareInstallCount) return;
            var version = Updater.CurrentVersion;
            var previous = Prefs.GetString("installPingVersion", null);
            if (previous == version) return;
            var id = Prefs.GetString("installID", null);
            if (string.IsNullOrEmpty(id)) { id = Guid.NewGuid().ToString().ToUpperInvariant(); Prefs.SetString("installID", id); }
            var os = Environment.OSVersion.Version;
            var arch = Environment.GetEnvironmentVariable("PROCESSOR_ARCHITEW6432") ?? Environment.GetEnvironmentVariable("PROCESSOR_ARCHITECTURE") ?? "";
            arch = arch.ToUpperInvariant() == "ARM64" ? "arm64" : arch.ToUpperInvariant() == "X86" ? "x86" : "x86_64";
            var body = Json.Write(new Dictionary<string, object>
            {
                ["app"] = "BoostBar", ["event"] = previous == null ? "install" : "update", ["install_id"] = id,
                ["version"] = version, ["previous_version"] = previous, ["platform"] = "windows", ["macos"] = null,
                ["windows"] = $"{os.Major}.{os.Minor}.{os.Build}", ["arch"] = arch, ["channel"] = "windows",
            });
            Task.Run(async () =>
            {
                try
                {
                    ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
                    using (var c = new HttpClient { Timeout = TimeSpan.FromSeconds(15) })
                    {
                        c.DefaultRequestHeaders.UserAgent.ParseAdd("BoostBar-Windows/" + version);
                        var r = await c.PostAsync(Endpoint, new StringContent(body, System.Text.Encoding.UTF8, "application/json"));
                        if (r.IsSuccessStatusCode) Prefs.SetString("installPingVersion", version);
                    }
                }
                catch { }
            });
        }
    }
}
