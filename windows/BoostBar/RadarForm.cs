using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace BoostBar
{
    /// The big radar window, opened by clicking the weather piece: the live map with the radar loop, a time slider and
    /// the controls the hover panel leaves out, plus warnings, rain timing and the weather station's readings. The page
    /// is Resources\RadarWindow.html (shared with the Mac and Linux), served to WebView2 from a private https name so
    /// its remembered choices stick; the app hands it the place, the units and the latest readings. Without the
    /// WebView2 runtime the same page opens in the browser instead.
    sealed class RadarForm : Form
    {
        static RadarForm open;
        const string Host = "radar.boostbar.invalid";
        readonly WeatherCenter weather;
        WebView2 web;
        bool ready;

        public static void ShowFor(WeatherCenter w)
        {
            if (open != null && !open.IsDisposed) { open.Activate(); open.Update_(); return; }
            open = new RadarForm(w);
            open.Show();
        }

        /// Fresh readings for an open window (called when the weather changes).
        public static void UpdateOpen() { if (open != null && !open.IsDisposed) open.Update_(); }

        RadarForm(WeatherCenter w)
        {
            weather = w;
            Text = "Radar" + (string.IsNullOrEmpty(Prefs.WeatherPlace) ? "" : " · " + Prefs.WeatherPlace);
            BackColor = Color.FromArgb(13, 17, 23);
            StartPosition = FormStartPosition.CenterScreen;
            var area = Screen.PrimaryScreen.WorkingArea;
            Size = new Size(Math.Min(1100, area.Width - 80), Math.Min(720, area.Height - 80));
            MinimumSize = new Size(520, 380);
            try { using (var s = typeof(RadarForm).Assembly.GetManifestResourceStream("BoostBar.ico")) if (s != null) Icon = new Icon(s); } catch { }
            FormClosed += (s, e) => { web?.Dispose(); web = null; open = null; };     // nothing keeps running once it's closed
            Load += async (s, e) => await Start();
        }

        static string PageFolder => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "BoostBar", "radar");

        /// The page, written out of the app beside a file name WebView2 (or the browser) can load.
        static string WritePage(string boot)
        {
            using (var s = typeof(RadarForm).Assembly.GetManifestResourceStream("RadarWindow.html"))
            using (var r = new StreamReader(s, Encoding.UTF8))
            {
                var html = r.ReadToEnd();
                if (boot != null) html = html.Replace("<head>", "<head><script>" + boot + "</script>");
                Directory.CreateDirectory(PageFolder);
                var file = Path.Combine(PageFolder, boot == null ? "RadarWindow.html" : "RadarWindow-browser.html");
                File.WriteAllText(file, html, Encoding.UTF8);
                return file;
            }
        }

        async System.Threading.Tasks.Task Start()
        {
            try
            {
                WritePage(null);
                web = new WebView2 { Dock = DockStyle.Fill, DefaultBackgroundColor = BackColor };
                Controls.Add(web);
                // its own data folder: the About page's and the screen savers' WebView2 run with other options
                var data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "BoostBar", "WebView2-Radar");
                await web.EnsureCoreWebView2Async(await CoreWebView2Environment.CreateAsync(null, data));
                if (web == null) return;
                var core = web.CoreWebView2;
                core.Settings.AreDevToolsEnabled = false;
                core.Settings.IsStatusBarEnabled = false;
                core.Settings.AreDefaultContextMenusEnabled = false;
                core.SetVirtualHostNameToFolderMapping(Host, PageFolder, CoreWebView2HostResourceAccessKind.DenyCors);
                await core.AddScriptToExecuteOnDocumentCreatedAsync("window.boostbar = " + Json(Config()) + ";");
                // links in the page (the map credits) open in the browser
                core.NewWindowRequested += (s, e) => { e.Handled = true; Outside(e.Uri); };
                core.NavigationStarting += (s, e) => { if (!e.Uri.StartsWith("https://" + Host + "/", StringComparison.OrdinalIgnoreCase)) { e.Cancel = true; if (e.IsUserInitiated) Outside(e.Uri); } };
                core.NavigationCompleted += (s, e) => { ready = e.IsSuccess; Update_(); };
                core.Navigate("https://" + Host + "/RadarWindow.html");
            }
            catch
            {
                // no WebView2 runtime: the same page in the browser, with today's readings written into it
                try { Outside(new Uri(WritePage("window.boostbar = " + Json(Config()) + ";")).AbsoluteUri); } catch { }
                BeginInvoke(new Action(Close));
            }
        }

        static void Outside(string uri) { try { Process.Start(new ProcessStartInfo(uri) { UseShellExecute = true }); } catch { } }

        void Update_()
        {
            if (!ready || web?.CoreWebView2 == null) return;
            try { _ = web.CoreWebView2.ExecuteScriptAsync("window.bbUpdate && window.bbUpdate(" + Json(Live()) + ")"); } catch { }
        }

        Dictionary<string, object> Config()
        {
            var c = Prefs.WeatherCoordinate ?? (33.6891, -78.8867);
            var us = Prefs.WeatherUnits != WeatherUnits.Metric;
            var o = new Dictionary<string, object> { ["lat"] = c.Lat, ["lon"] = c.Lon, ["place"] = Prefs.WeatherPlace, ["fahrenheit"] = us, ["miles"] = us, ["zoom"] = 7 };
            foreach (var kv in Live()) o[kv.Key] = kv.Value;
            return o;
        }

        Dictionary<string, object> Live()
        {
            var o = new Dictionary<string, object>();
            var now = weather.Current;
            if (now != null) o["now"] = Reading(now);
            var st = weather.StationSnapshot;
            if (st == null) o["station"] = null;
            else
            {
                var d = new Dictionary<string, object>
                {
                    ["name"] = st.Value.Name, ["reading"] = Reading(st.Value.Reading),
                    ["strikes"] = st.Value.Strikes.Where(s => (DateTime.UtcNow - s.Time).TotalHours < 1).Select(s => (object)new Dictionary<string, object> { ["km"] = s.Km }).ToList(),
                };
                if (st.Value.LastHeard.HasValue) d["heardSecondsAgo"] = (DateTime.UtcNow - st.Value.LastHeard.Value).TotalSeconds;
                o["station"] = d;
            }
            return o;
        }

        static Dictionary<string, object> Reading(WeatherNow n)
        {
            var r = new Dictionary<string, object>();
            void Put(string k, double? v) { if (v.HasValue && !double.IsNaN(v.Value) && !double.IsInfinity(v.Value)) r[k] = v.Value; }
            Put("tempC", n.TempC); Put("feelsC", n.FeelsC); Put("humidity", n.Humidity); Put("windMS", n.WindMS); Put("gustMS", n.GustMS);
            Put("windDir", n.WindDir); Put("pressureHPa", n.PressureHPa); Put("rainRateMMH", n.RainRateMMH); Put("rainTodayMM", n.RainTodayMM);
            return r;
        }

        /// A small JSON writer for the values handed to the page (strings, numbers, booleans, lists and dictionaries).
        public static string Json(object v)
        {
            switch (v)
            {
                case null: return "null";
                case bool b: return b ? "true" : "false";
                case string s:
                    var sb = new StringBuilder("\"");
                    foreach (var ch in s)
                    {
                        if (ch == '"' || ch == '\\') sb.Append('\\').Append(ch);
                        else if (ch < 0x20 || ch == '<' || ch == '>' || ch == '&' || ch == (char)0x2028 || ch == (char)0x2029) sb.Append("\\u").Append(((int)ch).ToString("x4"));
                        else sb.Append(ch);
                    }
                    return sb.Append('"').ToString();
                case double d: return d.ToString("R", CultureInfo.InvariantCulture);
                case int i: return i.ToString(CultureInfo.InvariantCulture);
                case Dictionary<string, object> m: return "{" + string.Join(",", m.Select(kv => Json(kv.Key) + ":" + Json(kv.Value))) + "}";
                case System.Collections.IEnumerable e: return "[" + string.Join(",", e.Cast<object>().Select(Json)) + "]";
                default: return Json(Convert.ToString(v, CultureInfo.InvariantCulture));
            }
        }
    }
}
