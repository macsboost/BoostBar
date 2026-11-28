using System;
using System.Collections.Generic;
using System.Linq;

namespace BoostBar
{
    /// Things worth a heads-up (Settings ▸ Alerts), as on the Mac: when one trips the eyes react, a small red badge
    /// shows on the strip until it clears, and — if switched on — Windows shows a notification (at most once every
    /// 15 minutes per alert). Windows has no temperature reading BoostBar can use without admin rights, so there's no
    /// "running hot" alert here.
    enum AlertKind { Cpu, Memory, Battery, Disk, Network }

    static class AlertInfo
    {
        public static readonly AlertKind[] All = { AlertKind.Cpu, AlertKind.Memory, AlertKind.Battery, AlertKind.Disk, AlertKind.Network };
        public static string Key(AlertKind k) => k.ToString().ToLowerInvariant();
        public static string Title(AlertKind k)
        {
            switch (k)
            {
                case AlertKind.Cpu: return "CPU stays busy";
                case AlertKind.Memory: return "Memory pressure";
                case AlertKind.Battery: return "Battery low";
                case AlertKind.Disk: return "System drive almost full";
                default: return "Network spike";
            }
        }
        public static Emotion Emotion(AlertKind k)
        {
            switch (k)
            {
                case AlertKind.Cpu: return BoostBar.Emotion.Angry;
                case AlertKind.Memory: return BoostBar.Emotion.Alarmed;
                case AlertKind.Battery: return BoostBar.Emotion.Sad;
                case AlertKind.Disk: return BoostBar.Emotion.Alarmed;
                default: return BoostBar.Emotion.Startled;
            }
        }
        public static double DefaultThreshold(AlertKind k)
        {
            switch (k)
            {
                case AlertKind.Cpu: return 90;
                case AlertKind.Memory: return 1;     // 0 = elevated or critical, 1 = critical only
                case AlertKind.Battery: return 15;
                case AlertKind.Disk: return 10;
                default: return 50;                  // MB/s
            }
        }
        public static bool On(AlertKind k) => Prefs.GetBool("alert." + Key(k), k != AlertKind.Network);
        public static void SetOn(AlertKind k, bool v) => Prefs.SetBool("alert." + Key(k), v);
        public static double Threshold(AlertKind k) => Prefs.GetDouble("alert." + Key(k) + ".threshold", DefaultThreshold(k));
        public static void SetThreshold(AlertKind k, double v) => Prefs.SetDouble("alert." + Key(k) + ".threshold", v);
        public static double CpuSeconds { get => Prefs.GetDouble("alert.cpu.seconds", 60); set => Prefs.SetDouble("alert.cpu.seconds", value); }
        public static bool Badge { get => Prefs.GetBool("alert.badge", true); set => Prefs.SetBool("alert.badge", value); }
        public static bool Eyes { get => Prefs.GetBool("alert.eyes", true); set => Prefs.SetBool("alert.eyes", value); }
        public static bool Notify { get => Prefs.GetBool("alert.notify", false); set => Prefs.SetBool("alert.notify", value); }
    }

    class AlertInputs
    {
        public double Cpu; public int MemoryPressure; public int? BatteryPercent; public bool OnCharger;
        public string DiskName; public double? DiskFreeFraction; public long DiskFree; public double NetBytesPerSecond;
    }

    class AlertCenter
    {
        public List<(AlertKind Kind, string Message)> Active = new List<(AlertKind, string)>();
        public event Action<AlertKind, string> Raised;
        public event Action Changed;
        readonly Dictionary<AlertKind, double> over = new Dictionary<AlertKind, double>();
        readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();

        static string Secs(double s) => s < 60 ? (int)s + " s" : s % 60 == 0 ? (int)(s / 60) + " min" : (s / 60).ToString("0.0") + " min";

        public void Evaluate(AlertInputs i)
        {
            var now = clock.Elapsed.TotalSeconds;
            var wasOn = new HashSet<AlertKind>(Active.Select(a => a.Kind));
            var next = new List<(AlertKind, string)>();
            bool Held(AlertKind k, bool tripped, double secs)
            {
                if (!tripped) { over.Remove(k); return false; }
                if (!over.ContainsKey(k)) over[k] = now;
                return now - over[k] >= secs;
            }
            foreach (var k in AlertInfo.All)
            {
                if (!AlertInfo.On(k)) { over.Remove(k); continue; }
                var t = AlertInfo.Threshold(k);
                var on = wasOn.Contains(k);
                switch (k)
                {
                    case AlertKind.Cpu:
                        if (Held(k, i.Cpu * 100 >= (on ? t - 10 : t), on ? 0 : AlertInfo.CpuSeconds))
                            next.Add((k, "CPU above " + t.ToString("0") + "% for over " + Secs(AlertInfo.CpuSeconds)));
                        break;
                    case AlertKind.Memory:
                        if (Held(k, t < 0.5 ? i.MemoryPressure > 1 : i.MemoryPressure >= 4, 5))
                            next.Add((k, "Memory pressure is " + (i.MemoryPressure >= 4 ? "critical" : "elevated")));
                        break;
                    case AlertKind.Battery:
                        if (!i.BatteryPercent.HasValue) { over.Remove(k); break; }
                        if (Held(k, !i.OnCharger && i.BatteryPercent.Value <= (on ? t + 2 : t), 0))
                            next.Add((k, "Battery at " + i.BatteryPercent.Value + "% — time to plug in"));
                        break;
                    case AlertKind.Disk:
                        if (!i.DiskFreeFraction.HasValue) break;
                        if (Held(k, i.DiskFreeFraction.Value * 100 <= (on ? t + 1 : t), 0))
                            next.Add((k, i.DiskName + ": " + (i.DiskFreeFraction.Value * 100).ToString("0") + "% free (" + Fmt.Bytes(i.DiskFree) + ")"));
                        break;
                    case AlertKind.Network:
                        if (Held(k, i.NetBytesPerSecond >= (on ? t / 2 : t) * 1e6, on ? 0 : 3))
                            next.Add((k, "Network at " + Fmt.Rate(i.NetBytesPerSecond, Prefs.UseBits)));
                        break;
                }
            }
            var changed = next.Count != Active.Count || next.Where((n, j) => n.Item1 != Active[j].Kind || n.Item2 != Active[j].Message).Any();
            Active = next.Select(n => (n.Item1, n.Item2)).ToList();
            foreach (var n in next) if (!wasOn.Contains(n.Item1)) Raised?.Invoke(n.Item1, n.Item2);
            if (changed) Changed?.Invoke();
        }
    }
}
