using System;
using System.Collections.Generic;
using System.Drawing;
using System.Windows.Forms;

namespace BoostBar
{
    /// Prompts that would otherwise pile up at launch (the welcome, the screen saver pack offer, an update, the tip jar)
    /// wait their turn here, so only one is on screen at a time. Each step gets a `done` to call once it has been answered.
    static class PromptQueue
    {
        static readonly Queue<Action<Action>> steps = new Queue<Action<Action>>();
        static bool running;

        public static void Add(Action<Action> step) { steps.Enqueue(step); Next(); }

        static void Next()
        {
            if (running || steps.Count == 0) return;
            running = true;
            var step = steps.Dequeue();
            bool finished = false;
            step(() =>
            {
                if (finished) return;
                finished = true;
                running = false;
                // let the window that just closed finish closing before the next one opens
                var t = new Timer { Interval = 300 };
                t.Tick += (s, e) => { t.Stop(); t.Dispose(); Next(); };
                t.Start();
            });
        }
    }

    /// The one short window a fresh install sees: what is on the taskbar and where Settings is.
    /// The tip jar is no longer part of first run (it is in the menu, and shows once after a few days).
    class WelcomeForm : Form
    {
        public static void ShowIfFreshInstall()
        {
            if (!Prefs.FreshInstall) return;
            PromptQueue.Add(done =>
            {
                var t = new Timer { Interval = 1000 };
                t.Tick += (s, e) =>
                {
                    t.Stop(); t.Dispose();
                    var f = new WelcomeForm();
                    f.FormClosed += (s2, e2) => done();
                    f.Show();
                    f.Activate();
                };
                t.Start();
            });
        }

        WelcomeForm()
        {
            Text = "Welcome to BoostBar";
            Icon = App.AppIcon(32);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false; MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            AutoScaleMode = AutoScaleMode.Dpi;
            Font = new Font("Segoe UI", 10f);
            AccessibleName = "Welcome to BoostBar";
            var dark = Theme.AppsUseDark;
            BackColor = dark ? Color.FromArgb(32, 32, 32) : SystemColors.Window;
            ForeColor = dark ? Color.White : SystemColors.WindowText;

            var flow = new FlowLayoutPanel
            {
                FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoSize = true,
                AutoSizeMode = AutoSizeMode.GrowAndShrink, Padding = new Padding(22, 18, 22, 16), Dock = DockStyle.Fill,
            };
            const int W = 420;
            flow.Controls.Add(new Label { Text = "Welcome to BoostBar", Font = new Font("Segoe UI Semibold", 14f), AutoSize = true, Margin = new Padding(0, 0, 0, 10) });
            foreach (var line in new[]
            {
                "BoostBar now lives on your taskbar, next to the clock.",
                "It shows your network, CPU, memory, battery and more. Point at any piece for a detailed chart.",
                "Right-click BoostBar, or click its tray icon, to open the menu. Settings is in that menu, where you can turn each piece on or off.",
            })
                flow.Controls.Add(new Label { Text = line, AutoSize = true, MaximumSize = new Size(W, 0), Margin = new Padding(0, 0, 0, 8) });

            var buttons = new FlowLayoutPanel { FlowDirection = FlowDirection.LeftToRight, AutoSize = true, Margin = new Padding(0, 10, 0, 0) };
            var ok = new Button { Text = "Got it", AutoSize = true, DialogResult = DialogResult.OK };
            var settings = new Button { Text = "Open Settings", AutoSize = true };
            if (dark) foreach (var b in new[] { ok, settings }) { b.FlatStyle = FlatStyle.Flat; b.BackColor = Color.FromArgb(55, 55, 55); b.ForeColor = Color.White; }
            ok.Click += (s, e) => Close();
            settings.Click += (s, e) => { Close(); SettingsForm.ShowShared(null); };
            buttons.Controls.Add(ok);
            buttons.Controls.Add(settings);
            flow.Controls.Add(buttons);
            AcceptButton = ok;
            CancelButton = ok;

            Controls.Add(flow);
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
        }
    }
}
