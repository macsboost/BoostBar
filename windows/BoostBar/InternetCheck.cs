using System;
using System.Net;
using System.Threading.Tasks;

namespace BoostBar
{
    /// Whether the internet is really reachable, for the network meter's red glow (Settings ▸ Network, off by default).
    /// No network at all is known from Windows for free. With a network, a tiny request (the headers of biz-cord.com's
    /// robots.txt, nothing downloaded, redirects refused) is made when the network changes and then every 5 minutes, or
    /// every minute while it is failing. One failure is tried again 10 seconds later before the meter turns red.
    static class InternetCheck
    {
        const string Url = "https://biz-cord.com/robots.txt";
        public static volatile bool NoInternet;
        static bool enabled, checking, lastUp = true;
        static int failures;
        static DateTime next = DateTime.MinValue;

        static bool NetworkUp()
        {
            try { return System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable(); } catch { return true; }
        }

        /// Called about once a second from the app's refresh (on the UI thread).
        public static void Tick(bool on)
        {
            if (!on) { enabled = false; NoInternet = false; return; }
            var now = DateTime.UtcNow;
            if (!enabled) { enabled = true; failures = 0; next = now; lastUp = NetworkUp(); }
            var up = NetworkUp();
            if (up != lastUp) { lastUp = up; failures = 0; next = now; }
            if (checking || now < next) return;
            if (!up) { NoInternet = true; next = now.AddSeconds(60); return; }
            checking = true;
            Task.Run(() =>
            {
                var ok = false;
                try
                {
                    var req = (HttpWebRequest)WebRequest.Create(Url);
                    req.Method = "HEAD";
                    req.AllowAutoRedirect = false;      // a redirect means something in the way (a sign-in page)
                    req.Timeout = 8000;
                    req.CachePolicy = new System.Net.Cache.RequestCachePolicy(System.Net.Cache.RequestCacheLevel.NoCacheNoStore);
                    using (var resp = (HttpWebResponse)req.GetResponse()) ok = resp.StatusCode == HttpStatusCode.OK;
                }
                catch { ok = false; }
                if (ok) { failures = 0; NoInternet = false; next = DateTime.UtcNow.AddMinutes(5); }
                else
                {
                    failures++;
                    if (failures >= 2) NoInternet = true;
                    next = DateTime.UtcNow.AddSeconds(failures < 2 ? 10 : 60);
                }
                checking = false;
            });
        }
    }
}
