using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;

namespace BoostBar
{
    /// The four screen savers come as their own download, the Greatest Thing Since Flying Bread Screensaver Pack, so the
    /// installer stays small. The installer offers it (installing on its own after 10 seconds), BoostBar asks the first
    /// time it runs if it isn't there, Settings ▸ Screen Saver installs or removes it, and an installed pack is kept at
    /// BoostBar's own version. It unpacks next to BoostBar.exe: the screen saver program, its four .scr names, the
    /// WebView2 libraries it needs and the scene pages in savers\.
    static class SaverPack
    {
        public const string Name = "Greatest Thing Since Flying Bread Screensaver Pack";
        public const string Asset = "BoostBar-Screensavers-Windows.saverpack";     // a zip archive
        const string AskedKey = "saverPackAsked";
        public static bool Busy { get; private set; }

        static string Dir => Path.GetDirectoryName(Application.ExecutablePath);
        static string VersionFile => Path.Combine(Dir, "savers", "pack.version");

        public static bool IsInstalled =>
            File.Exists(Path.Combine(Dir, "BoostBarSaver.exe")) && SaverConfig.Scenes.All(s => File.Exists(ScreenSavers.PathFor(s)))
            && SaverConfig.Scenes.All(s => File.Exists(Path.Combine(Dir, "savers", s + ".html")));
        public static bool IsPartlyInstalled => SaverConfig.Scenes.Any(s => File.Exists(ScreenSavers.PathFor(s)));

        /// The pack's version (older packs came inside the installer and carry no version file: those count as "0").
        public static string InstalledVersion
        {
            get
            {
                if (!IsPartlyInstalled) return null;
                try { return File.Exists(VersionFile) ? File.ReadAllText(VersionFile).Trim() : "0"; } catch { return "0"; }
            }
        }

        public static string Status
        {
            get
            {
                if (Busy) return "Downloading the pack…";
                if (!IsPartlyInstalled) return "Not installed. The pack has all four: Flying Cars, Starships, Starlink and Watercraft Racing.";
                var v = InstalledVersion;
                var vs = v != null && v != "0" ? " (version " + v + ")" : "";
                return IsInstalled ? "✓ Installed" + vs + "." : "Partly installed" + vs + " — Install again to get all four.";
            }
        }

        /// At launch: the first time, ask; afterwards keep an installed pack at BoostBar's version, quietly.
        public static void CheckAtLaunch()
        {
            if (IsPartlyInstalled)
            {
                Prefs.SetBool(AskedKey, true);
                var v = InstalledVersion;
                if (v != Updater.CurrentVersion && Updater.IsNewer(Updater.CurrentVersion, v)) Install(quiet: true, done: null);
                return;
            }
            if (Prefs.GetBool(AskedKey, false)) return;     // asked before (here, or by the installer)
            Prefs.SetBool(AskedKey, true);
            PromptQueue.Add(done => Offer("Screensavers not detected.", ok => done()));
        }

        /// "Do you want to download them?"; Yes installs the pack, then calls back with whether it worked.
        public static void Offer(string reason, Action<bool> done)
        {
            var r = MessageBox.Show(reason + " Do you want to download them?\n\nThe " + Name + ": X1 SkyRacer Flying Cars, Starships, Starlink and " +
                "Watercraft Racing, as real Windows screen savers. It's a separate download so BoostBar stays small. You can install or remove " +
                "it any time in Settings ▸ Screen Saver.", "BoostBar", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
            if (r != DialogResult.Yes) { done?.Invoke(false); return; }
            Install(quiet: false, done: done);
        }

        static HttpClient Client()
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            var c = new HttpClient { Timeout = TimeSpan.FromMinutes(10) };
            c.DefaultRequestHeaders.UserAgent.ParseAdd("BoostBar-Windows/" + Updater.CurrentVersion);
            return c;
        }

        /// Downloads the pack for this version, checks it against its published SHA-256 checksum, unpacks it next to
        /// BoostBar.exe. Returns an error message, or null when it worked.
        /// A local pack (and its .sha256 beside it) can be given instead, for CI: release assets of a draft can't be downloaded.
        public static async Task<string> DownloadAndInstall(string localPack)
        {
            var url = "https://github.com/" + Updater.Repo + "/releases/download/v" + Updater.CurrentVersion + "/" + Asset;
            var work = Path.Combine(Path.GetTempPath(), "BoostBarSavers-" + Guid.NewGuid().ToString("N"));
            try
            {
                byte[] bytes; string expected;
                if (localPack != null)
                {
                    if (!File.Exists(localPack) || !File.Exists(localPack + ".sha256")) return "No pack (or no .sha256) at " + localPack + ".";
                    expected = File.ReadAllText(localPack + ".sha256").Trim().Split(' ', '\t', '\r', '\n')[0].ToLowerInvariant();
                    bytes = File.ReadAllBytes(localPack);
                }
                else using (var c = Client())
                {
                    var sha = await c.GetAsync(url + ".sha256");
                    if (!sha.IsSuccessStatusCode) return "GitHub doesn't have the pack for BoostBar " + Updater.CurrentVersion + " (HTTP " + (int)sha.StatusCode + ").";
                    expected = (await sha.Content.ReadAsStringAsync()).Trim().Split(' ', '\t', '\r', '\n')[0].ToLowerInvariant();
                    bytes = await c.GetByteArrayAsync(url);
                }
                string actual;
                using (var h = SHA256.Create()) actual = string.Concat(h.ComputeHash(bytes).Select(b => b.ToString("x2")));
                if (expected.Length != 64 || actual != expected) return "The download didn't match its published checksum, so it wasn't installed.";
                Directory.CreateDirectory(work);
                var zip = Path.Combine(work, Asset);
                File.WriteAllBytes(zip, bytes);
                var x = Path.Combine(work, "x");
                ZipFile.ExtractToDirectory(zip, x);
                if (!File.Exists(Path.Combine(x, "BoostBarSaver.exe"))) return "The download is missing the screen saver program.";
                foreach (var f in Directory.GetFiles(x, "*", SearchOption.AllDirectories))
                {
                    var rel = f.Substring(x.Length).TrimStart('\\', '/');
                    var dest = Path.Combine(Dir, rel);
                    Directory.CreateDirectory(Path.GetDirectoryName(dest));
                    try { File.Copy(f, dest, true); }
                    catch (IOException) { return "A screen saver is running, so its files are in use. Close it and try again."; }
                }
                File.WriteAllText(VersionFile, Updater.CurrentVersion);
                return null;
            }
            catch (Exception e) { return e.Message; }
            finally { try { Directory.Delete(work, true); } catch { } }
        }

        public static void Install(bool quiet, Action<bool> done)
        {
            if (Busy) { done?.Invoke(false); return; }
            Busy = true;
            SettingsForm.RefreshOpen();
            var ui = System.Threading.SynchronizationContext.Current;
            Task.Run(() => DownloadAndInstall(null)).ContinueWith(t =>
            {
                void Finish(object _)
                {
                    Busy = false;
                    var error = t.Exception?.GetBaseException().Message ?? t.Result;
                    if (error == null) { ScreenSavers.MigrateRenamed(); if (!quiet) App.Shared?.Flash("✓  Screensavers installed"); }
                    else if (!quiet) Updater.Alert("Couldn't install the screensaver pack", error + "\n\nYou can try again in Settings ▸ Screen Saver.");
                    SettingsForm.RefreshOpen();
                    done?.Invoke(error == null);
                }
                if (ui != null) ui.Post(Finish, null); else Finish(null);
            });
        }

        /// Settings ▸ Screen Saver ▸ Remove: takes the screen savers off this PC (and turns Windows' screen saver off if
        /// it was one of them).
        public static void Remove()
        {
            if (MessageBox.Show("Remove the BoostBar screen savers from this PC?\n\nThis deletes Flying Cars, Starships, Starlink and Watercraft Racing " +
                    "and their options. If one of them is your screen saver, Windows' screen saver is turned off. You can download the pack again any time.",
                    "BoostBar", MessageBoxButtons.OKCancel, MessageBoxIcon.Warning) != DialogResult.OK) return;
            var active = ScreenSavers.Active;
            if (active != null && SaverConfig.Scenes.Any(s => ScreenSavers.IsPathOf(active, s))) ScreenSavers.TurnOff();
            foreach (var p in Process.GetProcessesByName("BoostBarSaver")) { try { p.Kill(); } catch { } }
            var problems = 0;
            void Del(string f) { try { if (File.Exists(f)) File.Delete(f); } catch { problems++; } }
            foreach (var s in SaverConfig.Scenes) Del(ScreenSavers.PathFor(s));
            Del(Path.Combine(Dir, "BoostBarJetRacers.scr"));
            foreach (var f in Directory.GetFiles(Dir, "BoostBarSaver.exe*")) Del(f);
            foreach (var f in Directory.GetFiles(Dir, "Microsoft.Web.WebView2.*.dll")) Del(f);
            foreach (var d in new[] { Path.Combine(Dir, "savers"), Path.Combine(Dir, "runtimes") })
                try { if (Directory.Exists(d)) Directory.Delete(d, true); } catch { problems++; }
            try { if (File.Exists(SaverConfig.FilePath)) File.Delete(SaverConfig.FilePath); } catch { }
            if (Prefs.CornerSaver != Corner.None) Prefs.CornerSaver = Corner.None;
            SettingsForm.RefreshOpen();
            if (problems > 0) Updater.Alert("Some files are still in use", "A screen saver may be running. Close it and click Remove again.");
            else App.Shared?.Flash("🗑  Screensavers removed");
        }

        /// The installer's "--install-savers": install now, no BoostBar window; exit code 0 = installed.
        public static int InstallHeadless(string localPack = null)
        {
            try
            {
                var error = Task.Run(() => DownloadAndInstall(localPack)).GetAwaiter().GetResult();
                Prefs.SetBool(AskedKey, true);
                if (error != null) Program.Log(new Exception("Screensaver pack: " + error));
                return error == null ? 0 : 1;
            }
            catch (Exception e) { Program.Log(e); return 1; }
        }
    }
}
