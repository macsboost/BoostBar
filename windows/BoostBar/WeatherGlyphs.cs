using System;
using System.Drawing;
using System.Drawing.Drawing2D;

namespace BoostBar
{
    /// The weather tile's glyphs, drawn as shapes in one colour (the Mac uses SF Symbols; Windows has no weather
    /// symbol font to lean on). Each fits a box about 14 units wide and 13 tall, centred on (cx, cy).
    static class WeatherGlyphs
    {
        public static void Draw(Graphics g, WeatherGlyph k, float cx, float cy, Color c)
        {
            var state = g.Save();
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            using (var b = new SolidBrush(c))
            using (var pen = new Pen(c, 1.3f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
            {
                switch (k)
                {
                    case WeatherGlyph.Sun: Sun(g, b, pen, cx, cy, 3f, 4.4f, 6.2f, 8); break;
                    case WeatherGlyph.Moon: Moon(g, b, cx, cy, 5f); break;
                    case WeatherGlyph.CloudSun:
                        Sun(g, b, pen, cx + 3.2f, cy - 2.6f, 2.2f, 3.3f, 4.6f, 8);
                        CloudOver(g, b, cx - 1.2f, cy + 1.8f, 0.82f);
                        break;
                    case WeatherGlyph.CloudMoon:
                        Moon(g, b, cx + 3.2f, cy - 2.4f, 3.6f);
                        CloudOver(g, b, cx - 1.2f, cy + 1.8f, 0.82f);
                        break;
                    case WeatherGlyph.Cloud: Cloud(g, b, cx, cy, 1f); break;
                    case WeatherGlyph.Fog:
                        Cloud(g, b, cx, cy - 2.6f, 0.86f);
                        g.DrawLine(pen, cx - 5, cy + 3f, cx + 5, cy + 3f);
                        g.DrawLine(pen, cx - 3.4f, cy + 5.6f, cx + 3.4f, cy + 5.6f);
                        break;
                    case WeatherGlyph.Drizzle:
                        Cloud(g, b, cx, cy - 2.2f, 0.9f);
                        Dot(g, b, cx - 2.4f, cy + 4.2f, 0.9f); Dot(g, b, cx + 2.2f, cy + 4.2f, 0.9f);
                        break;
                    case WeatherGlyph.Rain:
                        Cloud(g, b, cx, cy - 2.2f, 0.9f);
                        for (var i = -1; i <= 1; i++) g.DrawLine(pen, cx + i * 3.2f + 0.6f, cy + 2.8f, cx + i * 3.2f - 0.6f, cy + 5.6f);
                        break;
                    case WeatherGlyph.HeavyRain:
                        Cloud(g, b, cx, cy - 2.6f, 0.9f);
                        using (var heavy = new Pen(c, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                            for (var i = 0; i < 4; i++) g.DrawLine(heavy, cx - 4.2f + i * 2.9f + 0.8f, cy + 2.2f, cx - 4.2f + i * 2.9f - 0.8f, cy + 6.2f);
                        break;
                    case WeatherGlyph.Thunder:
                        Cloud(g, b, cx, cy - 2.6f, 0.9f);
                        Bolt(g, b, cx + 0.4f, cy + 3.6f, 0.62f);
                        break;
                    case WeatherGlyph.Snow:
                        Cloud(g, b, cx, cy - 2.2f, 0.9f);
                        for (var i = -1; i <= 1; i++) Dot(g, b, cx + i * 3.2f, cy + (i == 0 ? 5.4f : 3.8f), 1.05f);
                        break;
                    case WeatherGlyph.Sleet:
                        Cloud(g, b, cx, cy - 2.2f, 0.9f);
                        g.DrawLine(pen, cx - 2.6f, cy + 2.8f, cx - 3.6f, cy + 5.4f);
                        Dot(g, b, cx, cy + 4.6f, 1.05f);
                        g.DrawLine(pen, cx + 3.6f, cy + 2.8f, cx + 2.6f, cy + 5.4f);
                        break;
                    case WeatherGlyph.Wind:
                        // three streams, the upper two curling back at the end
                        g.DrawLine(pen, cx - 6, cy - 2.2f, cx + 1.6f, cy - 2.2f);
                        g.DrawArc(pen, cx - 0.4f, cy - 6.2f, 4, 4, 90, -250);
                        g.DrawLine(pen, cx - 6, cy + 0.8f, cx + 4.2f, cy + 0.8f);
                        g.DrawArc(pen, cx + 2.4f, cy - 2.8f, 3.6f, 3.6f, 90, -230);
                        g.DrawLine(pen, cx - 6, cy + 3.8f, cx + 0.6f, cy + 3.8f);
                        break;
                    case WeatherGlyph.Tornado:
                    {
                        // a funnel: bands narrowing and leaning as they go down
                        float[] half = { 6f, 4.8f, 3.4f, 2.2f, 1.1f }, lean = { 0, 0.4f, 1.1f, 0.5f, -0.6f };
                        using (var band = new Pen(c, 1.5f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                            for (var i = 0; i < half.Length; i++) g.DrawLine(band, cx + lean[i] - half[i], cy - 5 + i * 2.5f, cx + lean[i] + half[i], cy - 5 + i * 2.5f);
                        break;
                    }
                    case WeatherGlyph.Hurricane:
                        // an eye with two arms sweeping round it
                        g.DrawEllipse(pen, cx - 2.1f, cy - 2.1f, 4.2f, 4.2f);
                        using (var arm = new Pen(c, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
                        {
                            g.DrawArc(arm, cx - 5, cy - 5, 10, 10, 200, 130);
                            g.DrawArc(arm, cx - 5, cy - 5, 10, 10, 20, 130);
                            g.DrawLine(arm, cx + 4.6f, cy - 1.9f, cx + 6.2f, cy - 5.4f);
                            g.DrawLine(arm, cx - 4.6f, cy + 1.9f, cx - 6.2f, cy + 5.4f);
                        }
                        break;
                    case WeatherGlyph.Warning:
                    {
                        using (var p = new GraphicsPath())
                        {
                            p.AddPolygon(new[] { new PointF(cx, cy - 5.8f), new PointF(cx + 6.4f, cy + 5.2f), new PointF(cx - 6.4f, cy + 5.2f) });
                            using (var edge = new Pen(c, 1.4f) { LineJoin = LineJoin.Round }) { g.FillPath(b, p); g.DrawPath(edge, p); }
                        }
                        // the exclamation mark is cut out of the triangle
                        var mode = g.CompositingMode;
                        g.CompositingMode = CompositingMode.SourceCopy;
                        using (var hole = new SolidBrush(Color.Transparent))
                        {
                            g.FillRectangle(hole, cx - 0.75f, cy - 2.4f, 1.5f, 4.2f);
                            g.FillEllipse(hole, cx - 0.9f, cy + 2.7f, 1.8f, 1.8f);
                        }
                        g.CompositingMode = mode;
                        break;
                    }
                    case WeatherGlyph.Bolt: Bolt(g, b, cx, cy, 1.25f); break;
                    case WeatherGlyph.Umbrella:
                        g.FillPie(b, cx - 6, cy - 5.6f, 12, 11.2f, 180, 180);
                        g.DrawLine(pen, cx, cy - 0.4f, cx, cy + 4.6f);
                        g.DrawArc(pen, cx - 2.6f, cy + 3.2f, 2.6f, 2.8f, 0, 180);
                        break;
                    case WeatherGlyph.ThermoHot:
                        Thermometer(g, b, pen, cx - 2.2f, cy);
                        Sun(g, b, pen, cx + 4f, cy - 2.6f, 1.5f, 2.5f, 3.5f, 6);
                        break;
                    case WeatherGlyph.ThermoCold:
                        Thermometer(g, b, pen, cx - 2.2f, cy);
                        Flake(g, pen, cx + 4f, cy - 2.4f, 2.9f, false);
                        break;
                    case WeatherGlyph.Snowflake: Flake(g, pen, cx, cy, 5.8f, true); break;
                }
            }
            g.Restore(state);
        }

        static void Dot(Graphics g, Brush b, float x, float y, float r) => g.FillEllipse(b, x - r, y - r, r * 2, r * 2);

        static void Sun(Graphics g, Brush b, Pen pen, float cx, float cy, float disc, float from, float to, int rays)
        {
            Dot(g, b, cx, cy, disc);
            for (var i = 0; i < rays; i++)
            {
                var a = i * 2 * Math.PI / rays;
                float cos = (float)Math.Cos(a), sin = (float)Math.Sin(a);
                g.DrawLine(pen, cx + cos * from, cy + sin * from, cx + cos * to, cy + sin * to);
            }
        }

        /// A crescent: a disc with a smaller disc, set toward the upper right, taken out of it.
        static void Moon(Graphics g, Brush b, float cx, float cy, float R)
        {
            double dx = R * 0.5, dy = -R * 0.36, R1 = R * 0.84;
            var d = Math.Sqrt(dx * dx + dy * dy);
            var a = (R * R - R1 * R1 + d * d) / (2 * d);
            var h = Math.Sqrt(Math.Max(0, R * R - a * a));
            var phi = Math.Atan2(dy, dx) * 180 / Math.PI;                      // GDI+ angles: clockwise from 3 o'clock, y down
            var alpha = Math.Acos(Math.Max(-1, Math.Min(1, a / R))) * 180 / Math.PI;
            var gamma = Math.Atan2(h, a - d) * 180 / Math.PI;
            using (var p = new GraphicsPath())
            {
                // the long way round the outside, then back along the inner circle
                p.AddArc(cx - R, cy - R, R * 2, R * 2, (float)(phi + alpha), (float)(360 - 2 * alpha));
                p.AddArc((float)(cx + dx - R1), (float)(cy + dy - R1), (float)(R1 * 2), (float)(R1 * 2), (float)(phi - gamma), (float)-(360 - 2 * gamma));
                p.CloseFigure();
                g.FillPath(b, p);
            }
        }

        static GraphicsPath CloudPath(float cx, float cy, float s)
        {
            var p = new GraphicsPath(FillMode.Winding);
            p.AddEllipse(cx - 3.8f * s, cy - 3.6f * s, 6f * s, 6f * s);
            p.AddEllipse(cx + 0.8f * s, cy - 1.2f * s, 4.6f * s, 4.6f * s);
            p.AddEllipse(cx - 5.8f * s, cy - 1.0f * s, 4.4f * s, 4.4f * s);
            p.AddRectangle(new RectangleF(cx - 3.6f * s, cy + 0.4f * s, 6.7f * s, 3f * s));
            return p;
        }

        static void Cloud(Graphics g, Brush b, float cx, float cy, float s)
        {
            using (var p = CloudPath(cx, cy, s)) g.FillPath(b, p);
        }

        /// A cloud in front of something: a thin gap is cleared round it first, so the two read as separate shapes.
        static void CloudOver(Graphics g, Brush b, float cx, float cy, float s)
        {
            using (var p = CloudPath(cx, cy, s))
            {
                var mode = g.CompositingMode;
                g.CompositingMode = CompositingMode.SourceCopy;
                using (var clear = new SolidBrush(Color.Transparent))
                using (var gap = new Pen(Color.Transparent, 2.2f) { LineJoin = LineJoin.Round })
                {
                    g.FillPath(clear, p);
                    foreach (var part in Parts(cx, cy, s)) g.DrawPath(gap, part);
                }
                g.CompositingMode = mode;
                g.FillPath(b, p);
            }
        }

        /// The cloud's puffs one at a time (outlining the whole path would also stroke the seams between them).
        static GraphicsPath[] Parts(float cx, float cy, float s)
        {
            GraphicsPath E(float x, float y, float w) { var p = new GraphicsPath(); p.AddEllipse(x, y, w, w); return p; }
            var r = new GraphicsPath(); r.AddRectangle(new RectangleF(cx - 3.6f * s, cy + 0.4f * s, 6.7f * s, 3f * s));
            return new[] { E(cx - 3.8f * s, cy - 3.6f * s, 6f * s), E(cx + 0.8f * s, cy - 1.2f * s, 4.6f * s), E(cx - 5.8f * s, cy - 1.0f * s, 4.4f * s), r };
        }

        static void Bolt(Graphics g, Brush b, float cx, float cy, float s)
        {
            g.FillPolygon(b, new[]
            {
                new PointF(cx + 1.2f * s, cy - 5f * s), new PointF(cx - 2.6f * s, cy + 0.6f * s), new PointF(cx - 0.2f * s, cy + 0.6f * s),
                new PointF(cx - 1.2f * s, cy + 5f * s), new PointF(cx + 2.6f * s, cy - 0.8f * s), new PointF(cx + 0.2f * s, cy - 0.8f * s),
            });
        }

        static void Thermometer(Graphics g, Brush b, Pen pen, float cx, float cy)
        {
            using (var stem = new Pen(pen.Color, 2.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round }) g.DrawLine(stem, cx, cy - 4.6f, cx, cy + 2f);
            Dot(g, b, cx, cy + 3.4f, 2.6f);
        }

        static void Flake(Graphics g, Pen pen, float cx, float cy, float r, bool barbs)
        {
            for (var i = 0; i < 3; i++)
            {
                var a = Math.PI / 2 + i * Math.PI / 3;
                float cos = (float)Math.Cos(a), sin = (float)Math.Sin(a);
                g.DrawLine(pen, cx - cos * r, cy - sin * r, cx + cos * r, cy + sin * r);
                if (!barbs) continue;
                foreach (var end in new[] { -1f, 1f })
                {
                    float bx = cx + cos * r * 0.62f * end, by = cy + sin * r * 0.62f * end;
                    foreach (var side in new[] { -1.0, 1.0 })
                    {
                        var t = a + (end > 0 ? 0 : Math.PI) + side * 0.9;
                        g.DrawLine(pen, bx, by, bx + (float)Math.Cos(t) * r * 0.3f, by + (float)Math.Sin(t) * r * 0.3f);
                    }
                }
            }
        }
    }
}
