// The standalone app's own things, which BoostBar has its own versions of: About, and looking for a newer ClipBridge.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Net.Http;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace ClipBridge
{
    static class About
    {
        public static string Version => Regex.Match(Application.ProductVersion, @"^\d+(\.\d+)*").Value;

        /// MacsBoost's About page in the browser: Shop at Amazon, and Buy Mac an Energy Drink.
        public static void Open() => Go("https://biz-cord.com/boostbar/about.html?ref=clipbridge&app=ClipBridge&from=app&platform=windows&v=" + Version);

        public static void Go(string url) { try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); } catch { } }
    }

    /// ClipBridge's releases are tags named clipbridge-v<version> in BoostBar's repository. GitHub's "latest release"
    /// there is always BoostBar's, so this reads the tags. It asks at start and once a day, sends nothing but the
    /// request, and never installs by itself: a newer version shows in the menu and opens its download page.
    sealed class Updates
    {
        const string Tags = "https://api.github.com/repos/macsboost/BoostBar/git/matching-refs/tags/clipbridge-v";
        public volatile string Newer;
        System.Threading.Timer timer;

        public void Start() => timer = new System.Threading.Timer(_ => { var t = Check(); }, null, TimeSpan.FromSeconds(5), TimeSpan.FromDays(1));

        /// The highest clipbridge-v version in GitHub's answer.
        public static string Newest(string answer) => Regex.Matches(answer, "\"ref\"\\s*:\\s*\"refs/tags/clipbridge-v(\\d+\\.\\d+(?:\\.\\d+)?)\"").Cast<Match>()
            .Select(m => m.Groups[1].Value).OrderByDescending(v => new Version(v)).FirstOrDefault();

        public static bool IsNewer(string a, string b) => System.Version.TryParse(a, out var x) && System.Version.TryParse(b, out var y) && x > y;

        /// Null when it worked (see Newer), otherwise why it couldn't tell.
        public async Task<string> Check()
        {
            try
            {
                System.Net.ServicePointManager.SecurityProtocol |= System.Net.SecurityProtocolType.Tls12;
                using (var c = new HttpClient { Timeout = TimeSpan.FromSeconds(15) })
                {
                    c.DefaultRequestHeaders.UserAgent.ParseAdd("ClipBridge/" + About.Version);
                    c.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
                    var v = Newest(await c.GetStringAsync(Tags).ConfigureAwait(false));
                    Newer = v != null && IsNewer(v, About.Version) ? v : null;
                    return null;
                }
            }
            catch { return "GitHub could not be reached. Try again later."; }
        }

        public static void OpenDownload(string v) => About.Go("https://github.com/macsboost/BoostBar/releases/tag/clipbridge-v" + v);

        /// Check for updates... in the menu: always says what it found.
        public async void Ask()
        {
            var problem = await Check();
            var v = Newer;
            if (problem != null) MessageBox.Show(problem, "ClipBridge");
            else if (v == null) MessageBox.Show("ClipBridge " + About.Version + " is the newest version.", "ClipBridge");
            else if (MessageBox.Show("ClipBridge " + v + " is available. You have " + About.Version + ".\n\nOpen the download page? Quit ClipBridge before you replace its folder. Your machines stay paired.",
                                     "ClipBridge", MessageBoxButtons.YesNo) == DialogResult.Yes) OpenDownload(v);
        }

        public static List<string> SelfTest()
        {
            var bad = new List<string>();
            if (Newest("[{\"ref\":\"refs/tags/clipbridge-v0.5.0\"},{\"ref\": \"refs/tags/clipbridge-v0.10.1\"},{\"ref\":\"refs/tags/clipbridge-v0.9.9\"},{\"ref\":\"refs/tags/clipbridge-vnext\"}]") != "0.10.1") bad.Add("newest version");
            if (Newest("[]") != null) bad.Add("no versions");
            if (IsNewer("0.5.0", "0.5.0") || !IsNewer("0.10.0", "0.9.0")) bad.Add("version order");
            return bad;
        }
    }
}
