using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace BoostBar
{
    /// A big, warm, glowing button for the About window's "Shop at Amazon": an orange gradient with a soft glow that
    /// breathes, a shine that sweeps across it now and then, and a brighter glow under the pointer. The glow is drawn in
    /// a margin inside the control, so the control is a little bigger than the button. With Windows' animation effects
    /// off it holds a steady glow and nothing moves.
    class GlowButton : Control
    {
        const int Margin0 = 14, Radius = 16;
        readonly string title, subtitle;
        readonly Timer timer = new Timer { Interval = 33 };
        readonly DateTime born = DateTime.UtcNow;
        bool hovering, pressed;
        double hoverSweepAt = -10;

        public GlowButton(string title, string subtitle, Size button)
        {
            this.title = title; this.subtitle = subtitle;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint |
                     ControlStyles.ResizeRedraw | ControlStyles.SupportsTransparentBackColor, true);
            Size = new Size(button.Width + 2 * Margin0, button.Height + 2 * Margin0);
            Cursor = Cursors.Hand;
            AccessibleRole = AccessibleRole.PushButton;
            AccessibleName = title + ". " + subtitle;
            TabStop = true;
            timer.Tick += (s, e) => Invalidate();
        }

        double Now => (DateTime.UtcNow - born).TotalSeconds;
        static bool Still => Theme.ReduceMotion;

        protected override void OnHandleCreated(EventArgs e) { base.OnHandleCreated(e); if (!Still) timer.Start(); }
        protected override void Dispose(bool disposing) { if (disposing) timer.Dispose(); base.Dispose(disposing); }
        protected override void OnMouseEnter(EventArgs e) { hovering = true; hoverSweepAt = Now; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovering = false; pressed = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { pressed = true; Invalidate(); } base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { pressed = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
        protected override bool IsInputKey(Keys k) => k == Keys.Enter || k == Keys.Space || base.IsInputKey(k);
        protected override void OnKeyUp(KeyEventArgs e) { if (e.KeyCode == Keys.Enter || e.KeyCode == Keys.Space) OnClick(EventArgs.Empty); base.OnKeyUp(e); }

        static GraphicsPath Round(RectangleF r, float rad)
        {
            var p = new GraphicsPath();
            float d = rad * 2;
            p.AddArc(r.X, r.Y, d, d, 180, 90);
            p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
            p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            p.CloseFigure();
            return p;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            g.Clear(BackColor);
            var face = new RectangleF(Margin0, Margin0, Width - 2 * Margin0 - 1, Height - 2 * Margin0 - 1);
            double t = Now;

            // the glow: rings of soft orange around the face, breathing in and out
            double breathe = Still ? 0.6 : 0.5 + 0.5 * Math.Sin(t * Math.PI / 1.3);
            float reach = (float)((hovering ? 13 : 8) + (hovering ? 1 : 5) * breathe);
            int strength = (int)((hovering ? 70 : 40) + 25 * breathe);
            for (int i = (int)reach; i >= 1; i--)
            {
                var r = RectangleF.Inflate(face, i, i);
                int a = (int)(strength * Math.Pow(1 - i / (reach + 1), 2));
                using (var path = Round(r, Radius + i))
                using (var b = new SolidBrush(Color.FromArgb(Math.Min(255, a), 255, 150, 0)))
                    g.FillPath(b, path);
            }

            // the face: warm orange, brighter under the pointer, a touch darker while pressed
            var top = hovering ? Color.FromArgb(255, 220, 102) : Color.FromArgb(255, 199, 61);
            var bottom = hovering ? Color.FromArgb(255, 158, 20) : Color.FromArgb(255, 140, 0);
            if (pressed) { top = Color.FromArgb(240, 180, 50); bottom = Color.FromArgb(225, 120, 0); }
            using (var path = Round(face, Radius))
            {
                using (var b = new LinearGradientBrush(face, top, bottom, LinearGradientMode.Vertical)) g.FillPath(b, path);

                // the shine: a slanted band of light that slides across every few seconds, and once on hover
                double since = hovering && t - hoverSweepAt < 0.9 ? t - hoverSweepAt : ((t - 0.6) % 3.2 + 3.2) % 3.2;
                if (!Still && since < 0.9)
                {
                    double k = since / 0.9; k = k * k * (3 - 2 * k);
                    float bandW = face.Width * 0.35f, x = (float)(face.X - bandW * 1.5 + (face.Width + bandW * 2.5) * k);
                    var clip = g.Clip; g.SetClip(path);
                    using (var band = new GraphicsPath())
                    {
                        float skew = face.Height * 0.45f;
                        band.AddPolygon(new[] { new PointF(x + skew, face.Top), new PointF(x + skew + bandW, face.Top),
                                                new PointF(x + bandW - skew, face.Bottom), new PointF(x - skew, face.Bottom) });
                        using (var b = new LinearGradientBrush(new RectangleF(x - skew, face.Top, bandW + 2 * skew, face.Height),
                                   Color.FromArgb(0, 255, 255, 255), Color.FromArgb(0, 255, 255, 255), LinearGradientMode.Horizontal))
                        {
                            b.InterpolationColors = new ColorBlend
                            {
                                Colors = new[] { Color.FromArgb(0, 255, 255, 255), Color.FromArgb(140, 255, 255, 255), Color.FromArgb(0, 255, 255, 255) },
                                Positions = new[] { 0f, 0.5f, 1f },
                            };
                            g.FillPath(b, band);
                        }
                    }
                    g.Clip = clip;
                }
                using (var pen = new Pen(Color.FromArgb(140, 255, 255, 255), 1f)) g.DrawPath(pen, path);
                if (Focused)
                    using (var pen = new Pen(Color.FromArgb(200, 40, 20, 0), 1.5f) { DashStyle = DashStyle.Dot })
                    using (var ring = Round(RectangleF.Inflate(face, -4, -4), Radius - 4))
                        g.DrawPath(pen, ring);
            }

            // the words, in dark ink on the orange
            var ink = Color.FromArgb(26, 15, 0);
            var fmt = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center, Trimming = StringTrimming.EllipsisCharacter };
            using (var big = new Font("Segoe UI Black", 17f, FontStyle.Regular, GraphicsUnit.Point))
            using (var small = new Font("Segoe UI Semibold", 9f, FontStyle.Regular, GraphicsUnit.Point))
            using (var b1 = new SolidBrush(ink))
            using (var b2 = new SolidBrush(Color.FromArgb(200, ink)))
            {
                float bigH = big.GetHeight(g), smallH = small.GetHeight(g), gap = 0;
                float y0 = face.Y + (face.Height - bigH - smallH - gap) / 2;
                g.DrawString(title, big, b1, new RectangleF(face.X + 6, y0, face.Width - 12, bigH), fmt);
                g.DrawString(subtitle, small, b2, new RectangleF(face.X + 6, y0 + bigH + gap, face.Width - 12, smallH), fmt);
            }
        }
    }
}
