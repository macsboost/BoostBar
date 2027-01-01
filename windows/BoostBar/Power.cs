using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace BoostBar
{
    /// "Keep Awake": tells Windows the system (and optionally the display) is in use. No admin needed.
    /// Ends when turned off or when the timer runs out. Quitting ends Windows' request, but Keep Awake itself is
    /// remembered and comes back on at the next start (an update installing itself, a crash, a restart of the PC).
    class KeepAwake
    {
        readonly Timer expiry = new Timer();
        public bool IsPreventing { get; private set; }
        public DateTime? Until { get; private set; }
        public event Action Changed;
        bool display;

        /// Called when the time is up, to end everything that goes with Keep Awake (null: just Allow).
        public Action OnExpire;

        public KeepAwake() { expiry.Tick += (s, e) => { expiry.Stop(); if (OnExpire != null) OnExpire(); else Allow(); }; }

        public bool KeepDisplayAwake
        {
            get => display;
            set { display = value; if (IsPreventing) Apply(); }
        }

        public void Prevent(TimeSpan? duration)
        {
            IsPreventing = true;
            Apply();
            expiry.Stop();
            if (duration.HasValue)
            {
                Until = DateTime.Now + duration.Value;
                expiry.Interval = (int)Math.Min(int.MaxValue, Math.Max(1000, duration.Value.TotalMilliseconds));
                expiry.Start();
            }
            else Until = null;
            Prefs.SaveKeepAwake(true, Until?.ToUniversalTime());
            Changed?.Invoke();
        }

        /// Keep Awake is turned off (by hand, or its time ran out): it stays off at the next start too.
        public void Allow()
        {
            expiry.Stop();
            Until = null;
            IsPreventing = false;
            Prefs.SaveKeepAwake(false, null);
            Native.SetThreadExecutionState(Native.ES_CONTINUOUS);
            Changed?.Invoke();
        }

        /// BoostBar is quitting: Windows' request goes, but Keep Awake stays saved for the next start. The idle timer
        /// is reset first, so the PC can't fall asleep in the moment an update takes to put the new copy in place.
        public void ReleaseForQuit()
        {
            expiry.Stop();
            if (!IsPreventing) return;
            Native.SetThreadExecutionState(Native.ES_SYSTEM_REQUIRED);
            Native.SetThreadExecutionState(Native.ES_CONTINUOUS);
        }

        /// At the start: turn Keep Awake back on if it was on when BoostBar last stopped, with the time it had left.
        public void RestoreSaved()
        {
            if (IsPreventing) return;
            var r = Resume(Prefs.KeepAwakeOn, Prefs.KeepAwakeUntilUtc, DateTime.UtcNow);
            if (!r.On) { if (Prefs.KeepAwakeOn) Prefs.SaveKeepAwake(false, null); return; }
            Prevent(r.Left);
        }

        /// What a saved Keep Awake means now: off if it wasn't on or its time ran out while BoostBar wasn't running;
        /// otherwise on, with the time left (null: until it is turned off).
        public static (bool On, TimeSpan? Left) Resume(bool on, DateTime? untilUtc, DateTime nowUtc)
        {
            if (!on) return (false, null);
            if (!untilUtc.HasValue) return (true, null);
            var left = untilUtc.Value - nowUtc;
            return left.TotalSeconds > 1 ? (true, (TimeSpan?)left) : (false, (TimeSpan?)null);
        }

        void Apply()
        {
            var f = Native.ES_CONTINUOUS | Native.ES_SYSTEM_REQUIRED;
            if (display) f |= Native.ES_DISPLAY_REQUIRED;
            Native.SetThreadExecutionState(f);
        }
    }

    /// "Stay awake with the lid closed": sets the active power plan's lid-close action to "Do nothing"
    /// (plugged in and on battery) and puts back what was there when turned off. Like the Mac's
    /// pmset disablesleep, it stays that way after quitting or restarting until you turn it off.
    static class LidSleep
    {
        static Guid ButtonsGroup = new Guid("4f971e89-eebd-4455-a8de-9e59040e7347");
        static Guid LidAction = new Guid("5ca83367-6e45-459f-a27b-476b1d01c936");

        static bool ActiveScheme(out Guid scheme)
        {
            scheme = Guid.Empty;
            if (Native.PowerGetActiveScheme(IntPtr.Zero, out var p) != 0 || p == IntPtr.Zero) return false;
            try { scheme = (Guid)Marshal.PtrToStructure(p, typeof(Guid)); return true; }
            finally { Native.LocalFree(p); }
        }

        static bool Read(out uint ac, out uint dc)
        {
            ac = dc = 1;
            if (!ActiveScheme(out var s)) return false;
            var ok = Native.PowerReadACValueIndex(IntPtr.Zero, ref s, ref ButtonsGroup, ref LidAction, out ac) == 0;
            ok &= Native.PowerReadDCValueIndex(IntPtr.Zero, ref s, ref ButtonsGroup, ref LidAction, out dc) == 0;
            return ok;
        }

        /// Lid action is "Do nothing" both plugged in and on battery.
        public static bool IsDisabled => Read(out var ac, out var dc) && ac == 0 && dc == 0;

        /// BoostBar set the lid action (and will put the old one back), as opposed to someone's own "Do nothing" in
        /// Windows' power options, which is theirs to keep. Before 1.3.195 only the saved old values told.
        static bool Ours
        {
            get { var v = Prefs.GetInt("lidByBoostBar", -1); return v >= 0 ? v == 1 : Prefs.GetInt("lidPrevAC", -1) >= 0; }
            set => Prefs.SetInt("lidByBoostBar", value ? 1 : 0);
        }

        /// Staying awake with the lid closed is on, by BoostBar's doing.
        public static bool On => Available && Ours && IsDisabled;

        /// Laptops only: desktops have no lid setting worth changing.
        public static bool Available => BatteryMonitor.HasBattery;

        public static bool Set(bool stayAwake)
        {
            if (!Read(out var ac, out var dc)) return false;
            uint newAc, newDc;
            if (stayAwake)
            {
                if (!On)
                {
                    Prefs.SetInt("lidPrevAC", (int)ac);
                    Prefs.SetInt("lidPrevDC", (int)dc);
                }
                newAc = newDc = 0;
            }
            else
            {
                newAc = (uint)Math.Max(0, Prefs.GetInt("lidPrevAC", 1));
                newDc = (uint)Math.Max(0, Prefs.GetInt("lidPrevDC", 1));
            }
            if (ActiveScheme(out var s) &&
                Native.PowerWriteACValueIndex(IntPtr.Zero, ref s, ref ButtonsGroup, ref LidAction, newAc) == 0 &&
                Native.PowerWriteDCValueIndex(IntPtr.Zero, ref s, ref ButtonsGroup, ref LidAction, newDc) == 0 &&
                Native.PowerSetActiveScheme(IntPtr.Zero, ref s) == 0)
            {
                Ours = stayAwake;
                return true;
            }
            // Some managed PCs only allow this as an administrator: ask once through UAC.
            var cmd = $"/c powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION {newAc} && " +
                      $"powercfg /setdcvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION {newDc} && powercfg /setactive SCHEME_CURRENT";
            if (!Shell.RunElevated("cmd.exe", cmd) || !Read(out ac, out dc) || ac != newAc || dc != newDc) return false;
            Ours = stayAwake;
            return true;
        }
    }

    static class SleepNow
    {
        public static void Go()
        {
            // Classic sleep; on Modern Standby PCs that call can fail, so fall back to turning the display off,
            // which lets those PCs drop into standby.
            if (!Native.SetSuspendState(false, false, false))
                Native.PostMessage(new IntPtr(0xFFFF), Native.WM_SYSCOMMAND, new IntPtr(Native.SC_MONITORPOWER), new IntPtr(2));
        }
    }
}
