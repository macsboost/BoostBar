// What a member keeps: its two keys (protected with DPAPI for this Windows login) and the group and settings.
using System;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;

namespace ClipBridge
{
    sealed class Store
    {
        readonly string path;
        readonly object gate = new object();
        Dictionary<string, object> d = new Dictionary<string, object>();
        public readonly Key Sign, Agree;

        public Store(string dir, string name, string platform)
        {
            Directory.CreateDirectory(dir);
            path = Path.Combine(dir, "state.json");
            try { if (File.Exists(path)) d = J.Parse(File.ReadAllText(path)); } catch { }
            byte[] keys = null;
            try { var blob = C.Unb64(d.Str("keys")); if (blob != null && blob.Length > 0) keys = ProtectedData.Unprotect(blob, null, DataProtectionScope.CurrentUser); } catch { }
            if (keys != null && keys.Length == 192) { Sign = new Key(C.Sub(keys, 0, 96)); Agree = new Key(C.Sub(keys, 96, 96)); }
            else
            {
                Sign = new Key(); Agree = new Key();
                d["keys"] = C.B64(ProtectedData.Protect(C.Cat(Sign.Raw, Agree.Raw), null, DataProtectionScope.CurrentUser));
                d["added"] = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            }
            var defaults = new Dictionary<string, object>
            {
                ["name"] = name, ["platform"] = platform, ["enabled"] = true, ["paused"] = false, ["display_level"] = 2, ["route_mode"] = "auto", ["network_limit_mb"] = 128,
                ["relay_url"] = "https://biz-cord.com/api/clipbridge/v1", ["linked"] = false, ["added"] = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            };
            foreach (var kv in defaults) if (!d.ContainsKey(kv.Key)) d[kv.Key] = kv.Value;
            Save();
        }

        public Dictionary<string, object> Me => new Dictionary<string, object>
        {
            ["id"] = C.MemberId(Sign.Pub, Agree.Pub), ["sign_pub"] = C.B64(Sign.Pub), ["agree_pub"] = C.B64(Agree.Pub),
            ["name"] = d.Str("name"), ["platform"] = d.Str("platform"), ["added"] = d.Int("added"),
        };

        public object Get(string k) { lock (gate) return d.TryGetValue(k, out var v) ? v : null; }
        public bool Bool(string k) { lock (gate) return d.Bool(k); }
        public string Str(string k) { lock (gate) return d.Str(k); }
        public long Int(string k) { lock (gate) return d.Int(k); }
        public Dictionary<string, object> Group { get { lock (gate) return d.Dict("group"); } }
        public void Set(string k, object v) { lock (gate) { d[k] = v; Save(); } }

        void Save()
        {
            lock (gate)
            {
                try { var tmp = path + ".tmp"; File.WriteAllText(tmp, J.Write(d)); if (File.Exists(path)) File.Delete(path); File.Move(tmp, path); } catch { }
            }
        }
    }
}
