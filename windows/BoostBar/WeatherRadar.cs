using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Threading.Tasks;

namespace BoostBar
{
    /// Web-Mercator tile arithmetic (the scheme radar tiles are cut in).
    static class TileMath
    {
        public static (int X, int Y) Tile(double lat, double lon, int zoom)
        {
            var n = Math.Pow(2, zoom);
            var x = (int)Math.Floor(WorldX(lon) * n);
            var y = (int)Math.Floor(WorldY(lat) * n);
            return (Math.Min(Math.Max(x, 0), (int)n - 1), Math.Min(Math.Max(y, 0), (int)n - 1));
        }

        /// The north-west corner of tile (x, y).
        public static (double Lat, double Lon) Corner(int x, int y, int zoom)
        {
            var n = Math.Pow(2, zoom);
            return (Math.Atan(Math.Sinh(Math.PI * (1 - 2 * y / n))) * 180 / Math.PI, x / n * 360 - 180);
        }

        /// Where a longitude / latitude falls across the whole Mercator world, 0…1 (x eastward, y southward).
        public static double WorldX(double lon) => (lon + 180) / 360;
        public static double WorldY(double lat)
        {
            var r = lat * Math.PI / 180;
            return (1 - Math.Log(Math.Tan(r) + 1 / Math.Cos(r)) / Math.PI) / 2;
        }
    }

    /// How much ground the radar picture spans, side to side. Auto is the regional view, closing in as rain gets nearer.
    enum RadarSpan { Auto = 0, Wide, Regional, Local, Close, Tight }
    /// Where the radar comes from: RainViewer's smoothed mosaic, or NEXRAD (N0Q) from the Iowa Environmental Mesonet.
    enum RadarStyle { RainViewer = 0, Enhanced }
    enum RadarOutlook { Clear, RainForecast, Raining }

    /// The hover panel's radar: a loop of the last 50 minutes of NEXRAD reflectivity (the Iowa Environmental Mesonet's
    /// public tiles, one frame every 10 minutes) over state and county lines from the same service. (The Mac draws it
    /// over an Apple Maps picture; Windows has no map an app can use without an account, so the borders stand in.)
    /// Nothing is downloaded until the panel is first opened, and then at most once every five minutes.
    class WeatherRadar
    {
        public const int Width = 368, Height = 172;
        public static string Attribution => Prefs.WeatherRadarStyle == RadarStyle.RainViewer
            ? "Radar: weather data by RainViewer (rainviewer.com); borders: Iowa Environmental Mesonet"
            : "Radar and borders: NEXRAD via Iowa Environmental Mesonet";
        public static readonly string[] StyleTitles = { "RainViewer (worldwide, smooth)", "NEXRAD (US only, fine detail)" };

        /// RainViewer's free tiles stop at zoom 7; asked for at 512 pixels, a tile carries what a 256-pixel one would a zoom closer.
        public static int RainViewerZoom(double widthMeters, double lat) => Math.Min(7, Math.Max(3, Zoom(widthMeters, lat) - 1));

        /// RainViewer's list of frames: the last six of the past two hours (ten minutes apart), oldest first, as the
        /// start of each frame's tile addresses and how many minutes old it is (counted from the newest).
        public static List<(string Base, int Age)> RainViewerFrames(J j)
        {
            var host = j["host"].Str;
            var all = new List<(string, double)>();
            if (host != null)
                foreach (var f in j["radar"]["past"].Arr)
                    if (f["path"].Str != null && f["time"].Num.HasValue) all.Add((host + f["path"].Str, f["time"].Num.Value));
            if (all.Count == 0) return new List<(string, int)>();
            var newest = all[all.Count - 1].Item2;
            return all.Skip(Math.Max(0, all.Count - 6)).Select(f => (f.Item1, (int)Math.Round((newest - f.Item2) / 60))).ToList();
        }
        const string Server = "https://mesonet.agron.iastate.edu";
        /// Drawn at twice the panel's size, so it stays sharp on a scaled display.
        const int Px = 2;

        public static readonly RadarSpan[] Spans = { RadarSpan.Auto, RadarSpan.Wide, RadarSpan.Regional, RadarSpan.Local, RadarSpan.Close, RadarSpan.Tight };

        /// Metres across (null for Auto, which picks by the weather).
        public static double? Meters(RadarSpan s)
        {
            switch (s)
            {
                case RadarSpan.Wide: return 805000;
                case RadarSpan.Regional: return 420000;
                case RadarSpan.Local: return 161000;
                case RadarSpan.Close: return 80500;
                case RadarSpan.Tight: return 40250;
                default: return null;
            }
        }

        public static string Title(RadarSpan s)
        {
            switch (s)
            {
                case RadarSpan.Wide: return "500 miles across (800 km)";
                case RadarSpan.Regional: return "260 miles across (420 km)";
                case RadarSpan.Local: return "100 miles across (160 km)";
                case RadarSpan.Close: return "50 miles across (80 km)";
                case RadarSpan.Tight: return "25 miles across (40 km)";
                default: return "Automatic (260, 100 or 50 miles, by the weather)";
            }
        }

        public static double WidthFor(RadarSpan span, RadarOutlook outlook) =>
            Meters(span) ?? Meters(outlook == RadarOutlook.Clear ? RadarSpan.Regional : outlook == RadarOutlook.RainForecast ? RadarSpan.Local : RadarSpan.Close).Value;

        /// The tile zoom whose tiles are about half the picture's width (so a handful cover it, at close to full sharpness).
        public static int Zoom(double widthMeters, double lat)
        {
            var around = 40075017.0 * Math.Cos(lat * Math.PI / 180);
            return Math.Min(10, Math.Max(4, (int)Math.Floor(Math.Log(2.2 * around / Math.Max(widthMeters, 1), 2))));
        }

        /// NEXRAD covers the contiguous United States (this mosaic doesn't reach Alaska, Hawaii or anywhere abroad).
        public static bool Covers(double lat, double lon) => lat > 23 && lat < 51 && lon > -127 && lon < -65;
        /// Whether a radar source reaches the place: RainViewer's mosaic is worldwide, NEXRAD's stops at the US border.
        public static bool Covers(RadarStyle s, double lat, double lon) => s == RadarStyle.RainViewer || Covers(lat, lon);

        /// One tile and where it lands on the picture, as a share of the picture's width and height (origin top-left).
        public struct Placed { public int X, Y; public RectangleF Rect; }

        /// The tiles that cover a picture `widthMeters` across centred on (lat, lon).
        public static List<Placed> Layout(double lat, double lon, double widthMeters, int zoom)
        {
            var around = 40075017.0 * Math.Cos(lat * Math.PI / 180);
            var dx = widthMeters / around;                          // the picture's share of the world's width
            var dy = dx * Height / Width;                           // Mercator keeps shapes, so the same scale both ways
            double x0 = TileMath.WorldX(lon) - dx / 2, y0 = TileMath.WorldY(lat) - dy / 2;
            var n = Math.Pow(2, zoom);
            var list = new List<Placed>();
            for (var ty = (int)Math.Floor(y0 * n); ty <= (int)Math.Floor((y0 + dy) * n); ty++)
                for (var tx = (int)Math.Floor(x0 * n); tx <= (int)Math.Floor((x0 + dx) * n); tx++)
                {
                    if (tx < 0 || ty < 0 || tx >= n || ty >= n) continue;
                    list.Add(new Placed { X = tx, Y = ty, Rect = new RectangleF((float)((tx / n - x0) / dx), (float)((ty / n - y0) / dy), (float)(1 / n / dx), (float)(1 / n / dy)) });
                }
            return list;
        }

        /// Minutes back, oldest first; the last is the current mosaic.
        static readonly int[] Lags = { 50, 40, 30, 20, 10, 0 };

        double widthMeters = Meters(RadarSpan.Regional).Value;
        (double Lat, double Lon)? center;
        Bitmap basemap;
        /// The map under the radar came from OpenStreetMap (its credit is drawn on it), not the Mesonet's state lines.
        bool basemapIsOsm;
        Bitmap[] frames = new Bitmap[0];
        DateTime? loadedAt;
        bool loading;
        public bool Failed { get; private set; }
        /// Called (on the thread that asked) when a download finishes.
        public Action OnUpdate;

        public int FrameCount => frames.Length;
        public bool IsReady => frames.Length > 0;
        int[] ages = Lags;
        public int AgeOf(int i) => i >= 0 && i < ages.Length ? ages[i] : 0;

        /// Call when the hover panel wants the radar; downloads only if there's nothing fresh.
        /// NEXRAD's product code: N0Q, 256 levels half a dBZ apart.
        public static string Product(RadarStyle s) => "n0q";
        RadarStyle style = RadarStyle.RainViewer;

        public async Task RefreshIfNeeded(double lat, double lon, double width, RadarStyle wanted = RadarStyle.RainViewer)
        {
            if (!Covers(wanted, lat, lon) || loading) return;
            var restyled = wanted != style;
            style = wanted;
            var moved = !center.HasValue || Math.Abs(center.Value.Lat - lat) > 0.05 || Math.Abs(center.Value.Lon - lon) > 0.05 || Math.Abs(width - widthMeters) > 1 || restyled;
            if (!moved && loadedAt.HasValue && (DateTime.UtcNow - loadedAt.Value).TotalSeconds < 300) return;
            loading = true; Failed = false;
            if (moved) { center = (lat, lon); widthMeters = width; frames = new Bitmap[0]; basemap = null; OnUpdate?.Invoke(); }
            try
            {
                var zoom = Zoom(width, lat);
                var layout = Layout(lat, lon, width, zoom);
                async Task<Bitmap> Layer(string endpoint, string layer)
                {
                    var tiles = await Task.WhenAll(layout.Select(async t =>
                    {
                        try { return (t, Bytes: await WeatherHttp.Bytes(Server + endpoint + "/1.0.0/" + layer + "/" + zoom + "/" + t.X + "/" + t.Y + ".png").ConfigureAwait(false)); }
                        catch { return (t, Bytes: (byte[])null); }
                    })).ConfigureAwait(false);
                    return tiles.Any(t => t.Bytes != null) ? Compose(tiles.Where(t => t.Bytes != null).Select(t => (t.t.Rect, t.Bytes))) : null;
                }
                // the map: OpenStreetMap (OpenFreeMap's tiles, drawn by OsmMap); if those can't be had, the Mesonet's state
                // and county lines in the US, and plain ground elsewhere. The radar is fetched fresh each time.
                var osm = basemap != null ? Task.FromResult<(Bitmap Map, Func<double, double, PointF> Project)?>(null) : OsmMap.Render(lat, lon, width, Width, Height, Px);
                var borders = Task.Run(async () =>
                {
                    if (basemap != null) return null;
                    try { var m = await osm.ConfigureAwait(false); if (m != null) { basemapIsOsm = true; return m.Value.Map; } } catch { }
                    basemapIsOsm = false;
                    return Covers(lat, lon) ? await Borders(Layer, zoom).ConfigureAwait(false) : null;
                });
                Task<Bitmap[]> radar;
                var newAges = Lags;
                if (style == RadarStyle.RainViewer)
                {
                    var list = RainViewerFrames(await WeatherHttp.Get("https://api.rainviewer.com/public/weather-maps.json"));
                    int rz = RainViewerZoom(width, lat);
                    var rlayout = Layout(lat, lon, width, rz);
                    // color scheme 2 (the free tier's), smoothed, snow in its own colors
                    radar = Task.WhenAll(list.Select(async f =>
                    {
                        var tiles = await Task.WhenAll(rlayout.Select(async t =>
                        {
                            try { return (t, Bytes: await WeatherHttp.Bytes(f.Base + "/512/" + rz + "/" + t.X + "/" + t.Y + "/2/1_1.png").ConfigureAwait(false)); }
                            catch { return (t, Bytes: (byte[])null); }
                        })).ConfigureAwait(false);
                        return tiles.Any(t => t.Bytes != null) ? Compose(tiles.Where(t => t.Bytes != null).Select(t => (t.t.Rect, t.Bytes))) : null;
                    }));
                    newAges = list.Select(f => f.Age).ToArray();
                }
                else
                {
                    var name = "nexrad-" + Product(style) + "-900913";
                    radar = Task.WhenAll(Lags.Select(lag => Layer("/cache/tile.py", lag == 0 ? name : name + "-m" + lag.ToString("00", CultureInfo.InvariantCulture) + "m")));
                }
                var got = await radar;
                var b = await borders;
                if (b != null) basemap = b;
                if (got.Any(f => f != null)) { frames = got; ages = newAges; loadedAt = DateTime.UtcNow; Failed = false; }
                else Failed = frames.Length == 0;
            }
            catch { Failed = frames.Length == 0; }
            finally { loading = false; }
            OnUpdate?.Invoke();
        }

        /// State lines, with county lines under them once the view is close enough for counties to mean something.
        static async Task<Bitmap> Borders(Func<string, string, Task<Bitmap>> layer, int zoom)
        {
            var states = layer("/c/tile.py", "usstates");
            var counties = zoom >= 8 ? layer("/c/tile.py", "uscounties") : Task.FromResult<Bitmap>(null);
            Bitmap s = await states.ConfigureAwait(false), c = await counties.ConfigureAwait(false);
            if (s == null && c == null) return null;
            var bmp = new Bitmap(Width * Px, Height * Px, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                if (c != null) DrawAsInk(g, c, Color.FromArgb(255, 150, 160, 175), 0.45f);
                if (s != null) DrawAsInk(g, s, Color.FromArgb(255, 205, 212, 224), 0.9f);
            }
            return bmp;
        }

        /// Draws a line layer in one colour, whatever colour the service drew its lines in: only the tile's own
        /// transparency is kept.
        static void DrawAsInk(Graphics g, Bitmap layer, Color ink, float alpha)
        {
            var m = new ColorMatrix(new[]
            {
                new float[] { 0, 0, 0, 0, 0 }, new float[] { 0, 0, 0, 0, 0 }, new float[] { 0, 0, 0, 0, 0 },
                new float[] { 0, 0, 0, alpha, 0 }, new float[] { ink.R / 255f, ink.G / 255f, ink.B / 255f, 0, 1 },
            });
            using (var a = new ImageAttributes())
            {
                a.SetColorMatrix(m);
                g.DrawImage(layer, new Rectangle(0, 0, layer.Width, layer.Height), 0, 0, layer.Width, layer.Height, GraphicsUnit.Pixel, a);
            }
        }

        /// Lays downloaded tiles out into one picture-sized bitmap.
        static Bitmap Compose(IEnumerable<(RectangleF Rect, byte[] Bytes)> tiles)
        {
            int w = Width * Px, h = Height * Px;
            var bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.Half;
                foreach (var t in tiles)
                {
                    try
                    {
                        using (var ms = new MemoryStream(t.Bytes))
                        using (var img = Image.FromStream(ms))
                        using (var wrap = new ImageAttributes())
                        {
                            wrap.SetWrapMode(WrapMode.TileFlipXY);      // no faint seam where two tiles meet
                            var dest = new Rectangle((int)Math.Floor(t.Rect.X * w), (int)Math.Floor(t.Rect.Y * h), 0, 0);
                            dest.Width = (int)Math.Ceiling((t.Rect.X + t.Rect.Width) * w) - dest.X;
                            dest.Height = (int)Math.Ceiling((t.Rect.Y + t.Rect.Height) * h) - dest.Y;
                            g.DrawImage(img, dest, 0, 0, img.Width, img.Height, GraphicsUnit.Pixel, wrap);
                        }
                    }
                    catch { }
                }
            }
            return bmp;
        }

        static readonly Font Small = new Font("Segoe UI Semibold", 9.5f, GraphicsUnit.Pixel);

        /// Draws the borders and one radar frame into `r`.
        public void Draw(Graphics g, RectangleF r, int frame, bool metric, string place = null)
        {
            var state = g.Save();
            using (var clip = Round(r, 6))
            {
                g.SetClip(clip, CombineMode.Intersect);
                using (var b = new SolidBrush(Color.FromArgb(255, 30, 36, 46))) g.FillRectangle(b, r);
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                if (basemap != null) g.DrawImage(basemap, r);
                if (frame >= 0 && frame < frames.Length && frames[frame] != null)
                {
                    var fade = new ColorMatrix { Matrix33 = 0.85f };
                    using (var a = new ImageAttributes())
                    {
                        a.SetColorMatrix(fade);
                        var f = frames[frame];
                        g.DrawImage(f, new[] { new PointF(r.X, r.Y), new PointF(r.Right, r.Y), new PointF(r.X, r.Bottom) }, new RectangleF(0, 0, f.Width, f.Height), GraphicsUnit.Pixel, a);
                    }
                }
                // you are here
                float cx = r.X + r.Width / 2, cy = r.Y + r.Height / 2;
                using (var b = new SolidBrush(Color.FromArgb(153, 0, 0, 0))) g.FillEllipse(b, cx - 4, cy - 4, 8, 8);
                using (var b = new SolidBrush(Color.White)) g.FillEllipse(b, cx - 3, cy - 3, 6, 6);
            }
            g.Restore(state);

            var caption = !IsReady ? (Failed ? "Radar unavailable" : "Loading radar…") : AgeOf(frame) == 0 ? "now" : AgeOf(frame) + " min ago";
            using (var b = new SolidBrush(Color.FromArgb(200, 255, 255, 255)))
            {
                g.DrawString(caption, Small, b, r.X + 5, r.Bottom - 16);
                if (IsReady || basemap != null)
                {
                    var across = (metric ? (Math.Round(widthMeters / 1000 / 10) * 10).ToString("0", CultureInfo.InvariantCulture) + " km"
                                         : (Math.Round(widthMeters / 1609.344 / 10) * 10).ToString("0", CultureInfo.InvariantCulture) + " mi") + " across";
                    g.DrawString(across, Small, b, r.Right - 5 - g.MeasureString(across, Small).Width, r.Bottom - 16);
                }
                if (!string.IsNullOrEmpty(place)) g.DrawString(place, Small, b, r.X + 5, r.Y + 4);
            }
            if (basemapIsOsm && basemap != null)
            {
                using (var tiny = new Font("Segoe UI", 7f, GraphicsUnit.Pixel))
                using (var b = new SolidBrush(Color.FromArgb(115, 255, 255, 255)))
                    g.DrawString(OsmMap.Credit, tiny, b, r.Right - 5 - g.MeasureString(OsmMap.Credit, tiny).Width, r.Y + 3);
            }
        }

        static GraphicsPath Round(RectangleF r, float rad)
        {
            var p = new GraphicsPath(); var d = rad * 2;
            p.AddArc(r.X, r.Y, d, d, 180, 90); p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90); p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            p.CloseFigure(); return p;
        }
    }
}
