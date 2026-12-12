using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace BoostBar
{
    /// The base map under the hover panel's radar: OpenStreetMap data from OpenFreeMap's free vector tiles
    /// (OpenMapTiles schema), drawn here in a dark style: land and water, country and state lines, the main roads and
    /// a few city names. No key, no account; tiles are cached on disk and fetched only while the weather panel wants
    /// the radar. Credit: "© OpenMapTiles © OpenStreetMap". Same drawing as the Mac's OSMMap.swift.
    static class OsmMap
    {
        public const string Credit = "© OpenMapTiles © OpenStreetMap";
        const string TileJson = "https://tiles.openfreemap.org/planet";

        public static (double X, double Y) World(double lat, double lon, double zoom)
        {
            var n = 256 * Math.Pow(2, zoom);
            var la = Math.Max(-85.05112878, Math.Min(85.05112878, lat)) * Math.PI / 180;
            return ((lon + 180) / 360 * n, (1 - Math.Log(Math.Tan(la) + 1 / Math.Cos(la)) / Math.PI) / 2 * n);
        }

        /// The fractional zoom at which `widthMeters` of ground spans `points` across.
        public static double Zoom(double widthMeters, double points, double lat) =>
            Math.Log(156543.03392 * Math.Cos(lat * Math.PI / 180) * points / Math.Max(widthMeters, 1), 2);

        /// The map for a place and a width of ground, `w`×`h` points drawn at `px` pixels a point, and where a place
        /// lands on it (as a share of the width and height from the top left); null when no tiles could be had.
        public static async Task<(Bitmap Map, Func<double, double, PointF> Project)?> Render(double lat, double lon, double widthMeters, int w, int h, int px)
        {
            var zf = Zoom(widthMeters, w, lat);
            var zt = Math.Max(0, Math.Min(14, (int)Math.Floor(zf)));
            var c = World(lat, lon, zf);
            double left = c.X - w / 2.0, top = c.Y - h / 2.0, k = Math.Pow(2, zf - zt);
            int t0x = (int)Math.Floor(left / k / 256), t1x = (int)Math.Floor((left + w) / k / 256);
            int t0y = Math.Max(0, (int)Math.Floor(top / k / 256)), n = 1 << zt, t1y = Math.Min(n - 1, (int)Math.Floor((top + h) / k / 256));
            var want = new List<(int X, int Y, int Wrapped)>();
            for (var ty = t0y; ty <= t1y; ty++) for (var tx = t0x; tx <= t1x; tx++) want.Add((tx, ty, ((tx % n) + n) % n));
            var tpl = await Template().ConfigureAwait(false);
            if (tpl == null) return null;
            var got = await Task.WhenAll(want.Select(async t => (t, Layers: Mvt.Decode(await Tile(zt, t.Wrapped, t.Y, tpl).ConfigureAwait(false))))).ConfigureAwait(false);
            if (!got.Any(g => g.Layers != null)) return null;
            var placed = got.Where(g => g.Layers != null).Select(g => (Ox: g.t.X * 256 * k - left, Oy: g.t.Y * 256 * k - top, g.Layers)).ToList();
            var bmp = Draw(placed, k, zt, w, h, px);
            Func<double, double, PointF> project = (la, lo) => { var p = World(la, lo, zf); return new PointF((float)((p.X - left) / w), (float)((p.Y - top) / h)); };
            return (bmp, project);
        }

        static readonly Color Land = Color.FromArgb(255, 30, 34, 39), Water = Color.FromArgb(255, 15, 35, 51);

        static Bitmap Draw(List<(double Ox, double Oy, List<Mvt.Layer> Layers)> placed, double k, int zoom, int w, int h, int px)
        {
            var bmp = new Bitmap(w * px, h * px, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
                g.ScaleTransform(px, px);
                g.Clear(Land);
                IEnumerable<(Mvt.Feature F, double Ox, double Oy, double Ext)> Each(string layer) =>
                    from t in placed from l in t.Layers where l.Name == layer from f in l.Features select (f, t.Ox, t.Oy, l.Extent);
                GraphicsPath PathOf(Mvt.Feature f, double ox, double oy, double ext)
                {
                    var p = new GraphicsPath(FillMode.Alternate); var s = 256 * k / ext;
                    foreach (var ring in f.Rings)
                    {
                        if (ring.Count < 2) continue;
                        var pts = ring.Select(q => new PointF((float)(ox + q.X * s), (float)(oy + q.Y * s))).ToArray();
                        if (f.Type == 3) p.AddPolygon(pts); else { p.StartFigure(); p.AddLines(pts); }
                    }
                    return p;
                }

                using (var b = new SolidBrush(Water))
                    foreach (var e in Each("water")) if (e.F.Type == 3) using (var p = PathOf(e.F, e.Ox, e.Oy, e.Ext)) g.FillPath(b, p);
                if (zoom >= 8)
                    using (var pen = new Pen(Water, 1f))
                        foreach (var e in Each("waterway")) if (e.F.Str("class") == "river") using (var p = PathOf(e.F, e.Ox, e.Oy, e.Ext)) g.DrawPath(pen, p);
                var roads = new[] { ("primary", 0.6f, Color.FromArgb(255, 84, 89, 97), 8), ("trunk", 0.9f, Color.FromArgb(255, 140, 117, 79), 5), ("motorway", 1.2f, Color.FromArgb(255, 184, 138, 74), 4) };
                foreach (var (cls, width, col, minZ) in roads)
                {
                    if (zoom < minZ) continue;
                    using (var pen = new Pen(col, width) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
                        foreach (var e in Each("transportation"))
                            if (e.F.Type == 2 && e.F.Str("class") == cls && e.F.Str("brunnel") != "tunnel") using (var p = PathOf(e.F, e.Ox, e.Oy, e.Ext)) g.DrawPath(pen, p);
                }
                using (var pen = new Pen(Color.FromArgb(255, 107, 115, 125), 0.7f) { DashPattern = new[] { 4.3f, 2.9f } })
                    foreach (var e in Each("boundary"))
                    { var a = e.F.Int("admin_level"); if (a >= 3 && a <= 4 && e.F.Int("maritime") != 1) using (var p = PathOf(e.F, e.Ox, e.Oy, e.Ext)) g.DrawPath(pen, p); }
                using (var pen = new Pen(Color.FromArgb(255, 158, 166, 176), 1.1f))
                    foreach (var e in Each("boundary"))
                        if (e.F.Int("admin_level") == 2 && e.F.Int("maritime") != 1) using (var p = PathOf(e.F, e.Ox, e.Oy, e.Ext)) g.DrawPath(pen, p);

                // city names: the most important first, none overlapping, none on top of the "you are here" dot
                var classes = zoom >= 9 ? new[] { "city", "town", "village" } : new[] { "city", "town" };
                var names = new List<(string Name, PointF At, int Rank)>();
                foreach (var e in Each("place"))
                {
                    var cls = e.F.Str("class"); var ci = Array.IndexOf(classes, cls);
                    var name = e.F.Str("name:latin") ?? e.F.Str("name:en") ?? e.F.Str("name");
                    if (e.F.Type != 1 || ci < 0 || name == null || e.F.Rings.Count == 0 || e.F.Rings[0].Count == 0) continue;
                    var s = 256 * k / e.Ext; var q = e.F.Rings[0][0];
                    names.Add((name, new PointF((float)(e.Ox + q.X * s), (float)(e.Oy + q.Y * s)), ci * 100 + (e.F.Int("rank") ?? 50)));
                }
                var taken = new List<RectangleF> { new RectangleF(w / 2f - 10, h / 2f - 10, 20, 20) };
                var shown = 0;
                using (var font = new Font("Segoe UI Semibold", 9f, GraphicsUnit.Pixel))
                using (var ink = new SolidBrush(Color.FromArgb(184, 255, 255, 255)))
                using (var halo = new SolidBrush(Color.FromArgb(200, 0, 0, 0)))
                using (var dot = new SolidBrush(Color.FromArgb(140, 255, 255, 255)))
                    foreach (var nm in names.OrderBy(x => x.Rank))
                    {
                        if (shown >= 9) break;
                        var sz = g.MeasureString(nm.Name, font);
                        var r = new RectangleF(nm.At.X + 3, nm.At.Y - sz.Height / 2, sz.Width, sz.Height);
                        if (r.Left < 2 || r.Right > w - 2 || r.Top < 14 || r.Bottom > h - 18) continue;     // clear of the credit and captions
                        if (taken.Any(t => RectangleF.Inflate(t, 4, 2).IntersectsWith(r))) continue;
                        taken.Add(r); shown++;
                        g.FillEllipse(dot, nm.At.X - 1.3f, nm.At.Y - 1.3f, 2.6f, 2.6f);
                        foreach (var (dx, dy) in new[] { (-0.8f, 0f), (0.8f, 0f), (0f, -0.8f), (0f, 0.8f) }) g.DrawString(nm.Name, font, halo, r.X + dx, r.Y + dy);
                        g.DrawString(nm.Name, font, ink, r.X, r.Y);
                    }
            }
            return bmp;
        }

        // ---- tiles (OpenFreeMap), cached on disk

        static string template; static DateTime templateAt = DateTime.MinValue;
        static readonly string CacheDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "BoostBar", "osm");

        /// The versioned tile address from the TileJSON (looked up once a day; the last one is remembered on disk).
        static async Task<string> Template()
        {
            if (template != null && (DateTime.UtcNow - templateAt).TotalHours < 24) return template;
            var saved = Path.Combine(CacheDir, "template.txt");
            try
            {
                var t = (await WeatherHttp.Get(TileJson).ConfigureAwait(false))["tiles"][0].Str;
                if (!string.IsNullOrEmpty(t))
                {
                    template = t; templateAt = DateTime.UtcNow;
                    try { Directory.CreateDirectory(CacheDir); File.WriteAllText(saved, t); } catch { }
                    return t;
                }
            }
            catch { }
            if (template == null) try { template = File.ReadAllText(saved).Trim(); } catch { }
            return template;
        }

        /// One tile: from the cache if it is under a day old, else downloaded (a copy up to 30 days old is used when the
        /// download fails, so the map still shows offline).
        static async Task<byte[]> Tile(int z, int x, int y, string tpl)
        {
            var file = Path.Combine(CacheDir, z.ToString(), x.ToString(), y + ".pbf");
            byte[] stale = null;
            try
            {
                if (File.Exists(file))
                {
                    var age = DateTime.UtcNow - File.GetLastWriteTimeUtc(file);
                    if (age.TotalDays < 1) return File.ReadAllBytes(file);
                    if (age.TotalDays < 30) stale = File.ReadAllBytes(file);
                }
            }
            catch { }
            try
            {
                var d = await WeatherHttp.Bytes(tpl.Replace("{z}", z.ToString()).Replace("{x}", x.ToString()).Replace("{y}", y.ToString())).ConfigureAwait(false);
                d = Gunzip(d) ?? d;
                try { Directory.CreateDirectory(Path.GetDirectoryName(file)); File.WriteAllBytes(file, d); } catch { }
                return d;
            }
            catch { return stale; }
        }

        public static byte[] Gunzip(byte[] d)
        {
            if (d == null || d.Length < 18 || d[0] != 0x1f || d[1] != 0x8b) return null;
            try
            {
                using (var i = new GZipStream(new MemoryStream(d), CompressionMode.Decompress))
                using (var o = new MemoryStream()) { i.CopyTo(o); return o.ToArray(); }
            }
            catch { return null; }
        }
    }

    /// A reader for Mapbox Vector Tiles (protobuf): layers, features, their tags and geometry.
    static class Mvt
    {
        public sealed class Feature
        {
            public int Type;                    // 1 point, 2 line, 3 polygon
            public List<List<(double X, double Y)>> Rings = new List<List<(double X, double Y)>>();
            public Dictionary<string, object> Tags = new Dictionary<string, object>();
            public string Str(string k) => Tags.TryGetValue(k, out var v) ? v as string : null;
            public int? Int(string k)
            {
                if (!Tags.TryGetValue(k, out var v)) return null;
                if (v is long l) return (int)l; if (v is double d) return (int)d;
                if (v is string s && int.TryParse(s, out var i)) return i;
                return null;
            }
        }
        public sealed class Layer { public string Name = ""; public double Extent = 4096; public List<Feature> Features = new List<Feature>(); }

        static readonly HashSet<string> Wanted = new HashSet<string> { "water", "waterway", "transportation", "boundary", "place" };

        struct Reader
        {
            readonly byte[] d; public int I; readonly int end;
            public Reader(byte[] d, int i, int end) { this.d = d; I = i; this.end = end; }
            public bool More => I < end;
            public ulong? Varint()
            {
                ulong v = 0; var s = 0;
                while (I < end) { var b = d[I++]; v |= (ulong)(b & 0x7f) << s; if (b < 0x80) return v; s += 7; if (s > 63) return null; }
                return null;
            }
            public (int Field, int Wire)? Key() { var k = Varint(); return k.HasValue ? ((int)(k.Value >> 3), (int)(k.Value & 7)) : ((int, int)?)null; }
            public (int Start, int End)? Bytes()
            {
                var n = Varint(); if (!n.HasValue || I + (int)n.Value > end) return null;
                var r = (I, I + (int)n.Value); I += (int)n.Value; return r;
            }
            public bool Skip(int wire)
            {
                switch (wire)
                {
                    case 0: return Varint().HasValue;
                    case 1: I += 8; return I <= end;
                    case 2: return Bytes().HasValue;
                    case 5: I += 4; return I <= end;
                    default: return false;
                }
            }
            public List<ulong> Packed()
            {
                var out_ = new List<ulong>(); var r = Bytes(); if (!r.HasValue) return out_;
                var sub = new Reader(d, r.Value.Start, r.Value.End);
                while (sub.More) { var v = sub.Varint(); if (!v.HasValue) break; out_.Add(v.Value); }
                return out_;
            }
        }

        static long Zigzag(ulong v) => (long)(v >> 1) ^ -(long)(v & 1);
        static string Utf8(byte[] d, (int Start, int End) r) => Encoding.UTF8.GetString(d, r.Start, r.End - r.Start);

        public static List<Layer> Decode(byte[] d)
        {
            if (d == null) return null;
            var layers = new List<Layer>();
            var r = new Reader(d, 0, d.Length);
            while (r.More)
            {
                var k = r.Key(); if (!k.HasValue) return null;
                if (k.Value.Field == 3 && k.Value.Wire == 2) { var b = r.Bytes(); if (!b.HasValue) return null; var l = DecodeLayer(d, b.Value); if (l != null) layers.Add(l); }
                else if (!r.Skip(k.Value.Wire)) return null;
            }
            return layers;
        }

        static Layer DecodeLayer(byte[] d, (int Start, int End) range)
        {
            var r = new Reader(d, range.Start, range.End);
            var l = new Layer(); var keys = new List<string>(); var values = new List<object>(); var raw = new List<(int, int)>();
            while (r.More)
            {
                var k = r.Key(); if (!k.HasValue) return null;
                var (f, w) = k.Value;
                if (f == 1 && w == 2) { var b = r.Bytes(); if (b.HasValue) l.Name = Utf8(d, b.Value); }
                else if (f == 2 && w == 2) { var b = r.Bytes(); if (b.HasValue) raw.Add(b.Value); }
                else if (f == 3 && w == 2) { var b = r.Bytes(); if (b.HasValue) keys.Add(Utf8(d, b.Value)); }
                else if (f == 4 && w == 2) { var b = r.Bytes(); if (b.HasValue) values.Add(Value(d, b.Value)); }
                else if (f == 5 && w == 0) { var v = r.Varint(); if (v.HasValue) l.Extent = v.Value; }
                else if (!r.Skip(w)) return null;
            }
            if (!Wanted.Contains(l.Name)) return l;             // only the layers the map draws are worth unpacking
            foreach (var b in raw) { var f = DecodeFeature(d, b, keys, values); if (f != null) l.Features.Add(f); }
            return l;
        }

        static object Value(byte[] d, (int Start, int End) range)
        {
            var r = new Reader(d, range.Start, range.End); object o = "";
            while (r.More)
            {
                var k = r.Key(); if (!k.HasValue) break;
                var (f, w) = k.Value;
                if (f == 1 && w == 2) { var b = r.Bytes(); if (b.HasValue) o = Utf8(d, b.Value); }
                else if (f == 2 && w == 5) { if (r.I + 4 > range.End) break; o = (double)BitConverter.ToSingle(d, r.I); r.I += 4; }
                else if (f == 3 && w == 1) { if (r.I + 8 > range.End) break; o = BitConverter.ToDouble(d, r.I); r.I += 8; }
                else if ((f == 4 || f == 5) && w == 0) { var v = r.Varint(); if (v.HasValue) o = (long)v.Value; }
                else if (f == 6 && w == 0) { var v = r.Varint(); if (v.HasValue) o = Zigzag(v.Value); }
                else if (f == 7 && w == 0) { var v = r.Varint(); if (v.HasValue) o = v.Value != 0; }
                else if (!r.Skip(w)) break;
            }
            return o;
        }

        static Feature DecodeFeature(byte[] d, (int Start, int End) range, List<string> keys, List<object> values)
        {
            var r = new Reader(d, range.Start, range.End);
            var f = new Feature(); List<ulong> tags = null, geom = null;
            while (r.More)
            {
                var k = r.Key(); if (!k.HasValue) return null;
                var (fi, w) = k.Value;
                if (fi == 2 && w == 2) tags = r.Packed();
                else if (fi == 3 && w == 0) f.Type = (int)(r.Varint() ?? 0);
                else if (fi == 4 && w == 2) geom = r.Packed();
                else if (!r.Skip(w)) return null;
            }
            for (var t = 0; tags != null && t + 1 < tags.Count; t += 2)
            {
                int ki = (int)tags[t], vi = (int)tags[t + 1];
                if (ki < keys.Count && vi < values.Count) f.Tags[keys[ki]] = values[vi];
            }
            // geometry commands: MoveTo(1), LineTo(2), ClosePath(7), with zigzag deltas
            long x = 0, y = 0; var g = 0; List<(double X, double Y)> ring = null;
            while (geom != null && g < geom.Count)
            {
                var cmd = geom[g] & 7; var count = (int)(geom[g] >> 3); g++;
                if (cmd == 1 || cmd == 2)
                {
                    for (var c = 0; c < count && g + 1 < geom.Count; c++)
                    {
                        x += Zigzag(geom[g]); y += Zigzag(geom[g + 1]); g += 2;
                        if (cmd == 1)
                        {
                            if (ring != null && ring.Count > 0) f.Rings.Add(ring);
                            ring = new List<(double X, double Y)> { (x, y) };
                            if (f.Type == 1) { f.Rings.Add(ring); ring = null; }
                        }
                        else ring?.Add((x, y));
                    }
                }
                else if (cmd != 7) break;
            }
            if (ring != null && ring.Count > 0) f.Rings.Add(ring);
            return f;
        }
    }
}
