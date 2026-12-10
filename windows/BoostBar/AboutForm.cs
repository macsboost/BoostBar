using System;
using System.Drawing;
using System.Windows.Forms;

namespace BoostBar
{
    /// "About BoostBar" + the energydrinkware tip page.
    class AboutForm : Form
    {
        static AboutForm shared;
        const string Amount = "4.95", StripeUrl = "https://biz-cord.com/boostbar/donate";
        static readonly (string Title, string Url)[] Sites =
        {
            ("macsboost.com", "https://macsboost.com"), ("ssi-d.com", "https://ssi-d.com"), ("x1racing.com", "https://x1racing.com"),
            ("buildflyingcars.com", "https://buildflyingcars.com"), ("biz-cord.com", "https://biz-cord.com"),
        };
        static readonly (string Title, string Url)[] Socials = { ("@realx1racing", "https://x.com/realx1racing"), ("@macsboost", "https://x.com/macsboost"), ("@solarsi_d", "https://x.com/solarsi_d") };

        /// Not part of first run any more: the tip jar shows once, a few days after a fresh install, in turn with any other
        /// prompt. It is always in the menu. Called at launch and once a day.
        public static void ShowAfterAFewDays()
        {
            if (Prefs.GetBool("supportShownOnce", false)) return;
            if (!DateTime.TryParse(Prefs.GetString("firstLaunchDate", ""), System.Globalization.CultureInfo.InvariantCulture,
                    System.Globalization.DateTimeStyles.RoundtripKind, out var first) || (DateTime.UtcNow - first).TotalDays < 4) return;
            Prefs.SetBool("supportShownOnce", true);
            PromptQueue.Add(done =>
            {
                ShowShared();
                // the window hides rather than closes, so its turn ends when it is hidden
                EventHandler h = null;
                h = (s, e) => { if (!shared.Visible) { shared.VisibleChanged -= h; done(); } };
                shared.VisibleChanged += h;
            });
        }

        public static void ShowShared()
        {
            // follows Windows' light or dark app mode, like Settings (and the Mac's About)
            if (shared != null && !shared.IsDisposed && shared.dark != Theme.AppsUseDark && !shared.Visible) { shared.Dispose(); shared = null; }
            if (shared == null || shared.IsDisposed) shared = new AboutForm();
            shared.Show();
            shared.Activate();
        }

        static string Esc(string s) => Uri.EscapeDataString(s);

        public AboutForm()
        {
            Text = "About BoostBar";
            Icon = App.AppIcon(32);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            AutoScaleMode = AutoScaleMode.Dpi;
            Font = new Font("Segoe UI", 9.5f);
            BackColor = Color.FromArgb(18, 19, 18);
            ForeColor = Color.White;
            // As on the Mac: the window is exactly as wide as the MACSBOOST banner, which runs edge to edge across the
            // top, and everything under it is centred. The height is fitted to the content once it's laid out.
            const int W = 600, Pad = 20, TextW = W - 2 * Pad;
            ClientSize = new Size(W, 700);

            int bannerH = 0;
            using (var st = typeof(AboutForm).Assembly.GetManifestResourceStream("SupportBanner.jpg"))
                if (st != null)
                {
                    var img = Image.FromStream(st);
                    bannerH = (int)Math.Round(img.Height * (W / (double)img.Width));
                    banner = new PictureBox { Image = img, SizeMode = PictureBoxSizeMode.Zoom, Location = Point.Empty, Size = new Size(W, bannerH), Cursor = Cursors.Hand, Margin = Padding.Empty };
                    banner.Click += (s, e) => Shell.Open("https://macsboost.com");
                    Controls.Add(banner);
                }

            body = new TableLayoutPanel { Location = new Point(0, bannerH), Width = W, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
                ColumnCount = 1, Padding = new Padding(Pad, 14, Pad, 16), MinimumSize = new Size(W, 0), MaximumSize = new Size(W, 0) };
            body.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, TextW));
            Controls.Add(body);
            void Add(Control c, int above = 0, int below = 6)
            {
                c.Anchor = AnchorStyles.None;                          // centred in the column
                c.Margin = new Padding(0, above, 0, below);
                body.Controls.Add(c);
            }
            Label Lbl(string text, Color? color = null, Font font = null) => new Label
            {
                Text = text, AutoSize = true, MaximumSize = new Size(TextW, 0), TextAlign = ContentAlignment.MiddleCenter,
                ForeColor = color ?? Color.White, Font = font ?? Font,
            };

            Add(Lbl("BoostBar " + Updater.CurrentVersion + " is energydrinkware ⚡", Color.FromArgb(116, 251, 76), new Font("Segoe UI Semibold", 14f)));
            Add(Lbl("It's free. Shop Amazon through MacsBoost and the boost keeps coming, at no extra cost to you.\nBy Mac McAlpine · MacsBoost"), 0, 8);

            // the big glowing Amazon button (twice the size of the old pay buttons), with the card tip beside it.
            // MacsBoost's Amazon page on macsboost.com carries the Associates links: Amazon doesn't allow them inside installed software.
            var pays = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false };
            var shop = new GlowButton("Shop at Amazon", "Same Amazon prices · keeps the boost coming", new Size(300, 72)) { BackColor = BackColor, Margin = Padding.Empty };
            new ToolTip().SetToolTip(shop, "Opens MacsBoost's Amazon page on macsboost.com");
            shop.Click += (s, e) => Shell.Open(App.ShopPage);
            pays.Controls.Add(shop);
            var card = new Button { Text = "Card  $" + Amount, BackColor = Color.FromArgb(99, 91, 255), ForeColor = Color.White, FlatStyle = FlatStyle.Flat,
                Width = 150, Height = 40, Font = new Font("Segoe UI Semibold", 10f), Margin = new Padding(4, (shop.Height - 40) / 2, 0, 0) };
            card.FlatAppearance.BorderSize = 0;
            new ToolTip().SetToolTip(card, "Buy Mac a $" + Amount + " energy drink by card (Stripe) on biz-cord.com");
            card.Click += (s, e) =>
            {
                Shell.Open(StripeUrl + "?amount=" + Amount + "&app=BoostBar&version=" + Esc(Updater.CurrentVersion) + "&platform=windows");
                App.Shared?.Tipped();
            };
            pays.Controls.Add(card);
            Add(pays, 0, 4);
            Add(Lbl("As an Amazon Associate, MacsBoost earns from qualifying purchases. Card tips go through Stripe on biz-cord.com.",
                     Color.FromArgb(170, 170, 170), new Font("Segoe UI", 8.5f)), 0, 14);

            Add(Lbl("More from MacsBoost", null, new Font("Segoe UI Semibold", 10.5f)), 0, 4);
            // two centred rows of links: the sites, then the socials and GitHub
            FlowLayoutPanel Row() => new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false };
            var sites = Row();
            foreach (var (title, url) in Sites) sites.Controls.Add(Link(title, url));
            Add(sites, 0, 2);
            var social = Row();
            foreach (var (title, url) in Socials) social.Controls.Add(Link(title, url));
            social.Controls.Add(Link("GitHub", Updater.RepoPage));
            Add(social, 0, 10);

            var credit = new LinkLabel { Text = "Thanks to Dave Plummer for the HDD LED inspiration. Check out TMOG (Task Manager OG).", AutoSize = true, MaximumSize = new Size(TextW, 0),
                TextAlign = ContentAlignment.MiddleCenter, LinkColor = Color.FromArgb(116, 251, 76), ForeColor = Color.FromArgb(200, 200, 200) };
            credit.Links.Add(credit.Text.IndexOf("TMOG"), "TMOG (Task Manager OG)".Length, "https://tmog.org");
            credit.LinkClicked += (s, e) => Shell.Open((string)e.Link.LinkData);
            Add(credit, 0, 4);
            // the holiday lights' light stream speaks the same protocol as Dave Plummer's NightDriverStrip
            Add(Lbl("The holiday lights can play a light stream made for NightDriverStrip, Dave Plummer's open-source LED project.",
                    Color.FromArgb(170, 170, 170), new Font("Segoe UI", 8.5f)), 0, 8);
            Add(Lbl("Free to use either way, may the boost be with you!"), 0, 10);
            var small = new Font("Segoe UI", 8.5f);
            Add(Lbl("BoostBar sends biz-cord.com one anonymous install count per version (no personal info). Turn it off in Settings ▸ General.", Color.FromArgb(150, 150, 150), small));
            Add(Lbl("© 2026 MacsBoost / X1 Racing · Mac McAlpine · MIT License", Color.FromArgb(150, 150, 150), small), 0, 2);
            // the notices installed next to BoostBar.exe (falls back to the copy on GitHub)
            var licenses = new LinkLabel { Text = "Licenses", AutoSize = true, Font = small, LinkColor = Color.FromArgb(116, 251, 76), ActiveLinkColor = Color.White };
            licenses.LinkClicked += (s, e) =>
            {
                var local = System.IO.Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "THIRD-PARTY-NOTICES.txt");
                Shell.Open(System.IO.File.Exists(local) ? local : Updater.RepoPage + "/blob/main/THIRD-PARTY-NOTICES.txt");
            };
            Add(licenses, 0, 8);
            FitToContent();
            if (dark) HandleCreated += (s, e) => Theme.TitleBar(this, true);
            else Lighten(this);
        }

        readonly bool dark = Theme.AppsUseDark;

        /// Light mode: the dark page's colours swapped for light ones (the pay buttons keep their own colours, and the
        /// Amazon button's glow takes the light background).
        void Lighten(Control root)
        {
            if (root == this) { BackColor = SystemColors.Window; ForeColor = SystemColors.WindowText; }
            foreach (Control c in root.Controls)
            {
                if (c is Button) continue;
                if (c.BackColor.ToArgb() == Color.FromArgb(18, 19, 18).ToArgb()) c.BackColor = SystemColors.Window;
                var f = c.ForeColor;
                if (f.ToArgb() == Color.White.ToArgb()) c.ForeColor = SystemColors.WindowText;
                else if (f.R == f.G && f.G == f.B && f.R >= 140) c.ForeColor = Color.FromArgb(95, 95, 95);   // the greys
                if (c is LinkLabel l) { l.LinkColor = Color.FromArgb(30, 125, 20); l.ActiveLinkColor = Color.FromArgb(10, 80, 10); }
                Lighten(c);
            }
        }

        PictureBox banner;
        TableLayoutPanel body;

        /// The window hugs the banner's width and the content's height (after any DPI scaling has been applied).
        void FitToContent()
        {
            if (body == null) return;
            body.PerformLayout();
            var w = banner != null ? banner.Width : body.Width;
            ClientSize = new Size(w, body.Bottom);
        }

        protected override void OnLoad(EventArgs e)
        {
            base.OnLoad(e);
            FitToContent();
            CenterToScreen();
        }

        static LinkLabel Link(string title, string url)
        {
            var l = new LinkLabel { Text = title, AutoSize = true, LinkColor = Color.FromArgb(116, 251, 76), ActiveLinkColor = Color.White, Margin = new Padding(7, 0, 7, 2) };
            l.LinkClicked += (s, e) => Shell.Open(url);
            return l;
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (e.CloseReason == CloseReason.UserClosing) { e.Cancel = true; Hide(); }
            base.OnFormClosing(e);
        }
    }
}
