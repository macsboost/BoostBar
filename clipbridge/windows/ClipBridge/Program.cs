// ClipBridge for Windows, the standalone app. ("Beta" stays in its lock and folder names: BoostBar shares them, and
// changing them would lose the group of everyone who has it.)
//   ClipBridge.exe --selftest FILE     check the shared test messages and a loopback sync, write PASS/FAIL lines to FILE
//   ClipBridge.exe --bonjour-check FILE  announce on Windows' Bonjour service, ask for it, take it back; the result in FILE
//   ClipBridge.exe --render DIR        draw the tray icon states to PNGs in DIR
using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace ClipBridge
{
    static class Program
    {
        [STAThread]
        static int Main(string[] args)
        {
            int i = Array.IndexOf(args, "--selftest");
            if (i >= 0)
            {
                var o = new List<string>(); bool failed = false;
                try
                {
                    using (var s = typeof(Program).Assembly.GetManifestResourceStream("v1.json"))
                    using (var r = new StreamReader(s, Encoding.UTF8))
                    {
                        var bad = Vectors.Check(J.Parse(r.ReadToEnd()));
                        o.Add(bad.Count == 0 ? "PASS vectors" : "FAIL vectors: " + string.Join(", ", bad)); failed |= bad.Count > 0;
                    }
                    var lb = Vectors.Loopback();
                    var up = Updates.SelfTest();
                    o.Add(up.Count == 0 ? "PASS updates" : "FAIL updates: " + string.Join(", ", up)); failed |= up.Count > 0;
                    // December 2026: the paperclip's states and the words for a copy that didn't go across
                    var art = ClipArt.SelfTest(); art.AddRange(Art.SelfTest());
                    o.Add(art.Count == 0 ? "PASS paperclip" : "FAIL paperclip: " + string.Join(", ", art)); failed |= art.Count > 0;
                    var pv = PreviewPainter.SelfTest();
                    o.Add(pv.Count == 0 ? "PASS previews" : "FAIL previews: " + string.Join(", ", pv)); failed |= pv.Count > 0;
                    o.Add(lb.Count == 0 ? "PASS loopback" : "FAIL loopback: " + string.Join(", ", lb)); failed |= lb.Count > 0;
                }
                catch (Exception e) { o.Add("FAIL exception: " + e); failed = true; }
                if (i + 1 < args.Length) File.WriteAllLines(args[i + 1], o);
                return failed ? 1 : 0;
            }
            i = Array.IndexOf(args, "--bonjour-check");
            if (i >= 0)
            {
                var o = new List<string>(); List<string> bad;
                try { bad = Bonjour.Check(o); } catch (Exception e) { bad = new List<string> { e.ToString() }; }
                o.Add(bad.Count == 0 ? "PASS bonjour" : "FAIL bonjour: " + string.Join(", ", bad));
                if (i + 1 < args.Length) lock (o) File.WriteAllLines(args[i + 1], o);
                return bad.Count == 0 ? 0 : 1;
            }
            i = Array.IndexOf(args, "--render");
            if (i >= 0 && i + 1 < args.Length)
            {
                Directory.CreateDirectory(args[i + 1]);
                var shots = new[]
                {
                    Tuple.Create("ready", "ready", (double?)null, "send", false), Tuple.Create("alone", "alone", (double?)null, "send", false),
                    Tuple.Create("paused", "paused", (double?)null, "send", false), Tuple.Create("sending-40", "ready", (double?)0.4, "send", false),
                    Tuple.Create("receiving-70", "ready", (double?)0.7, "recv", false), Tuple.Create("failed", "ready", (double?)0.5, "send", true),
                };
                foreach (var s in shots.Concat(new[] { Tuple.Create("ready-glow", "ready", (double?)null, "send", false), Tuple.Create("didnt-go-across", "ready", (double?)null, "send", false) }))
                    using (var clip = Art.Paperclip(128, s.Item2, s.Item3, s.Item4, s.Item5, Color.White, s.Item1 == "ready-glow", s.Item1 == "didnt-go-across"))
                    using (var bmp = new Bitmap(128, 128))
                    using (var g = Graphics.FromImage(bmp))
                    {
                        g.Clear(Color.FromArgb(40, 40, 46)); g.DrawImage(clip, 0, 0);
                        bmp.Save(Path.Combine(args[i + 1], s.Item1 + ".png"));
                    }
                return 0;
            }

            bool first;
            using (var mutex = new Mutex(true, @"Local\ClipBridgeBeta-" + Environment.UserName, out first))      // one copy per login
            {
                if (!first) { MessageBox.Show("ClipBridge is already running for this login. Look for the paperclip in the tray.", "ClipBridge"); return 0; }
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ClipBridge Beta");
                var store = new Store(dir, Environment.UserName + " on " + Environment.MachineName, "windows");
                Application.Run(new Shell(store, dir));
            }
            return 0;
        }
    }
}
