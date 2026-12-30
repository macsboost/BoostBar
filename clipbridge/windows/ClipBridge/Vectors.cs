// Checks clipbridge/vectors/v1.json, the test messages every platform's core must reproduce, and a loopback sync.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using D = System.Collections.Generic.Dictionary<string, object>;

namespace ClipBridge
{
    static class Vectors
    {
        public static List<string> Check(D v)
        {
            var bad = new List<string>();
            void Eq(string name, string got, string want) { if (got != want) bad.Add(name); }
            byte[] H(string s) => C.Unhex(s);
            string Try(Func<byte[]> f) { try { return C.Hex(f()); } catch (Exception e) { return "error: " + e.Message; } }
            var K = new Dictionary<string, Key>();
            foreach (var kv in v.Dict("keys"))
            {
                var e = (D)kv.Value;
                try { K[kv.Key] = new Key(H(e.Str("priv")), H(e.Str("pub"))); Eq("pub " + kv.Key, C.Hex(K[kv.Key].Pub), e.Str("pub")); } catch { bad.Add("key " + kv.Key); }
            }
            if (K.Count < 7) { bad.Add("keys missing"); return bad; }
            Key sA = K["signA"], aA = K["agreeA"], sB = K["signB"], aB = K["agreeB"], eI = K["ephI"], eR = K["ephR"], eS = K["ephSeal"];
            var h = v.Dict("hkdf");
            Eq("hkdf", C.Hex(C.Hkdf(H(h.Str("ikm")), H(h.Str("salt")), H(h.Str("info")), (int)h.Int("len"))), h.Str("out"));
            Eq("dh", Try(() => eI.Dh(eR.Pub)), v.Dict("dh").Str("out"));
            Eq("dh other side", Try(() => eR.Dh(eI.Pub)), v.Dict("dh").Str("out"));
            string idA = C.MemberId(sA.Pub, aA.Pub), idB = C.MemberId(sB.Pub, aB.Pub);
            Eq("member id A", idA, v.Dict("member_id").Str("A"));
            Eq("member id B", idB, v.Dict("member_id").Str("B"));
            var t = v.Dict("tags"); var secret = H(t.Str("group_secret")); var w = (ulong)t.Int("window");
            Eq("group tag", C.Hex(C.GroupTag(secret, w)), t.Str("group_tag"));
            Eq("group ble uuid", C.GroupBleUuid(secret, w), t.Str("group_ble_uuid"));
            var i = v.Dict("invite");
            Eq("code", C.NormalizeCode(i.Str("code_typed")), i.Str("code"));
            var ik = C.InviteKey(i.Str("code_typed"));
            Eq("invite key", C.Hex(ik), i.Str("key"));
            Eq("invite tag", C.Hex(C.InviteTag(ik)), i.Str("tag"));
            Eq("invite ble uuid", C.InviteBleUuid(ik), i.Str("ble_uuid"));
            var a = v.Dict("aead"); var ctr = (ulong)a.Int("counter");
            Eq("aead seal", Try(() => C.Seal(H(a.Str("key")), ctr, H(a.Str("plain")), H(a.Str("aad")))), a.Str("boxed"));
            Eq("aead open", Try(() => C.Open(H(a.Str("key")), ctr, H(a.Str("boxed")), H(a.Str("aad")))), a.Str("plain"));
            var s = v.Dict("sign");
            if (!C.Verify(sA.Pub, H(s.Str("msg")), H(s.Str("sig")))) bad.Add("verify");
            if (C.Verify(sB.Pub, H(s.Str("msg")), H(s.Str("sig")))) bad.Add("verify rejects");
            try { if (!C.Verify(sA.Pub, H(s.Str("msg")), sA.Sign(H(s.Str("msg"))))) bad.Add("sign then verify"); } catch { bad.Add("sign"); }
            var se = v.Dict("session"); byte[] nI = H(se.Str("nI")), nR = H(se.Str("nR"));
            var th = C.Sha256(C.Cat(C.U("CB1 session"), eI.Pub, nI, eR.Pub, nR));
            Eq("session th", C.Hex(th), se.Str("th"));
            byte[] shared; try { shared = eI.Dh(eR.Pub); } catch { shared = new byte[32]; }
            var k = C.Hkdf(shared, secret, th, 64);
            Eq("session kI", C.Hex(C.Sub(k, 0, 32)), se.Str("kI"));
            Eq("session kR", C.Hex(C.Sub(k, 32, 32)), se.Str("kR"));
            Eq("session frame", Try(() => C.Cat(new byte[] { 0x10 }, C.Seal(C.Sub(k, 0, 32), 1, H(se.Str("frame_plain"))))), se.Str("frame"));
            var p = v.Dict("pairing");
            var commit = C.Sha256(C.Cat(eI.Pub, nI));
            Eq("pair commit", C.Hex(commit), p.Str("commit"));
            Eq("pair proof", C.Hex(C.Hmac(ik, C.Cat(C.U("CB1 pair"), commit))), p.Str("proof"));
            var pth = C.Sha256(C.Cat(C.U("CB1 pairing"), commit, eR.Pub, nR, eI.Pub, nI));
            Eq("pair th", C.Hex(pth), p.Str("th"));
            var pk = C.Hkdf(shared, ik, pth, 64);
            Eq("pair kJ", C.Hex(C.Sub(pk, 0, 32)), p.Str("kJ"));
            Eq("pair kV", C.Hex(C.Sub(pk, 32, 32)), p.Str("kV"));
            Eq("pair sas", C.Sas(pth, sA.Pub, sB.Pub), p.Str("sas"));
            // December 2026 (0.5.5): the number after a key press. A joins B; both signing keys are fixed before the joiner
            // opens its commitment
            var pq = v.Dict("pair_key");
            var kc = KeyPair.Commit(eI.Pub, nI, sA.Pub);
            Eq("pair key commit", C.Hex(kc), pq.Str("commit"));
            Eq("pair key proof", C.Hex(C.Hmac(ik, C.Cat(C.U("CB1 key"), kc))), pq.Str("proof"));
            var kth = KeyPair.Th(H(pq.Str("sidJ")), H(pq.Str("sidV")), kc, eR.Pub, nR, sB.Pub, eI.Pub, nI, sA.Pub);
            Eq("pair key th", C.Hex(kth), pq.Str("th"));
            var kk = C.Hkdf(shared, ik, kth, 64);
            Eq("pair key kJ", C.Hex(C.Sub(kk, 0, 32)), pq.Str("kJ"));
            Eq("pair key kV", C.Hex(C.Sub(kk, 32, 32)), pq.Str("kV"));
            Eq("pair key sas", C.Sas(kth, sA.Pub, sB.Pub), pq.Str("sas"));
            Eq("pair key signed", C.Hex(C.Cat(C.U("CB1 key J"), kth)) + C.Hex(C.Cat(C.U("CB1 key V"), kth)), pq.Str("signed_J") + pq.Str("signed_V"));
            // the joiner's "received" in key pairing is an empty text, sealed: it must seal to the tag alone and open again
            Eq("seal of nothing", Try(() => C.Open(H(a.Str("key")), ctr, C.Seal(H(a.Str("key")), ctr, new byte[0]))), "");
            try { if (C.Seal(H(a.Str("key")), ctr, new byte[0]).Length != 16) bad.Add("seal of nothing, length"); } catch { bad.Add("seal of nothing, length"); }
            var sl = v.Dict("sealed");
            Eq("seal_to", Try(() => C.SealTo(aA, idA, aB.Pub, idB, H(sl.Str("plain")), eS)), sl.Str("boxed"));
            Eq("open_from", Try(() => C.OpenFrom(aB, idB, aA.Pub, idA, H(sl.Str("boxed")))), sl.Str("plain"));
            var hp = v.Dict("http");
            Eq("http message", Encoding.UTF8.GetString(C.HttpSigMessage(hp.Str("method"), hp.Str("path"), hp.Int("time"), H(hp.Str("body")))), hp.Str("message"));
            var hv = v.Dict("hold");
            var hk = (hv.ContainsKey("keys") ? hv["keys"] as System.Collections.IEnumerable : null)?.Cast<object>().Select(Convert.ToInt32).ToArray();
            if (hk != null && hk.Length == 2)
            {
                var pw = Hold.Candidates(hk, (int)hv.Int("ms"));
                Eq("hold pw0", Encoding.UTF8.GetString(pw[0]), hv.Str("pw0"));
                Eq("hold pw1", Encoding.UTF8.GetString(pw[1]), hv.Str("pw1"));
                Eq("hold gen", Try(() => Hold.ToBytes(Hold.Generator(pw[0]))), hv.Str("gen"));
                var sj = new Hold.Speke(pw[0], H(hv.Str("privJ"))); var sv = new Hold.Speke(pw[0], H(hv.Str("privV")));
                Eq("hold pubJ", C.Hex(sj.Pub), hv.Str("pubJ"));
                Eq("hold pubV", C.Hex(sv.Pub), hv.Str("pubV"));
                Eq("hold z", Try(() => sj.Shared(sv.Pub)), hv.Str("z"));
                Eq("hold z other side", Try(() => sv.Shared(sj.Pub)), hv.Str("z"));
                var hk2 = Hold.Key(H(hv.Str("transcript")), 1, 0, H(hv.Str("z")));
                Eq("hold key", C.Hex(hk2), hv.Str("key"));
                Eq("hold tags", C.Hex(Hold.Tag(hk2, "V")) + C.Hex(Hold.Tag(hk2, "J")), hv.Str("tagV") + hv.Str("tagJ"));
                Eq("hold invite key", C.Hex(Hold.InviteKey(hk2)), hv.Str("invite_key"));
                try { sv.Shared(new byte[256]); bad.Add("hold rejects 0"); } catch { }
                Eq("hold presence", Hold.PresenceUuid(1, H(hv.Str("sidB"))), hv.Str("presence"));
                Eq("hold pair", Hold.PairUuid(H(hv.Str("sidA")), H(hv.Str("sidB"))), hv.Str("pair"));
                if (!C.Eq(Hold.ParsePresence(hv.Str("presence"))?.Item2, H(hv.Str("sidB")))) bad.Add("hold parse presence");
                var h1 = v.Dict("hold_one"); var p1 = Hold.Candidates(new[] { (int)h1.Int("key") }, (int)h1.Int("ms"));
                Eq("hold one pw0", Encoding.UTF8.GetString(p1[0]), h1.Str("pw0"));
                Eq("hold one pw1", Encoding.UTF8.GetString(p1[1]), h1.Str("pw1"));
                Eq("hold one gen", Try(() => Hold.ToBytes(Hold.Generator(p1[0]))), h1.Str("gen"));
            }
            else bad.Add("hold vectors missing");
            var sm = v.Dict("summary"); var got = C.TextSummary(sm.Str("text"));
            if (got.Int("chars") != sm.Int("chars") || got.Int("words") != sm.Int("words") || got.Int("lines") != sm.Int("lines")) bad.Add("summary");
            return bad;
        }

        sealed class Clip : IClipboardWriter
        {
            public volatile string Text; public volatile byte[] Image; public Engine E;
            public void WriteText(string s) { Text = s; E?.LocalChangeStarted(); E?.ClipboardChanged(s); }
            public void WriteFiles(byte[] d) { Image = d; }
            public void WillWrite(Dictionary<string, object> meta, string from) { }
            public void WriteRich(RichText r) { Text = r.Text; }
            public void WriteOffer(Dictionary<string, object> meta, byte[] manifest) { Image = manifest; }
            public void WriteImage(byte[] d, string mime) { Image = d; E?.LocalChangeStarted(); E?.ClipboardImage(d, mime, 4032, 3024); }
        }
        sealed class UI : IEngineUI
        {
            public volatile string Sas = "";
            public void StateChanged() { }
            public void TransferChanged(Transfer t) { }
            public void JoinRequest(D peer, string sas, Action<bool> respond) { Sas = sas; respond(true); }
            public void Log(D line) { }
            public void RemovedFromGroup() { }
        }

        /// One-key pairing (PROTOCOL.md section 6a) between two fresh engines on ::1: another key misses, a "no" on either
        /// machine lets nobody in, and two yeses to the same number pair them.
        static void OneKey(Engine p, Engine q, List<string> bad)
        {
            var lp = new Lan(p, loopbackOnly: true, ipv4: false); var lq = new Lan(q, loopbackOnly: true, ipv4: false);
            Tuple<string, string, string> Hold2(int[] kp, int[] kq, bool yesP = true, bool yesQ = true)
            {
                var l = new object(); string rp = "", rq = "", np = "", nq = "";
                if (p.HoldOpen == null) p.OpenHold();
                if (q.HoldOpen == null) q.OpenHold();
                p.HoldSeen(0, q.HoldOpen.Sid, "::1", lq.TcpPort); q.HoldSeen(0, p.HoldOpen.Sid, "::1", lp.TcpPort);
                p.HoldRelease(kp, 1500, (r, n) => { lock (l) rp = r; }, (who, n, answer) => { lock (l) np = n; answer(yesP); });
                q.HoldRelease(kq, 1690, (r, n) => { lock (l) rq = r; }, (who, n, answer) => { lock (l) nq = n; answer(yesQ); });
                var end = DateTime.UtcNow.AddSeconds(20);
                while (DateTime.UtcNow < end) { lock (l) if (rp != "" && rq != "") break; Thread.Sleep(20); }
                lock (l) return Tuple.Create(rp + " " + rq, np, nq);
            }
            void Check(string what, string got, string want) { if (got != want) bad.Add("one key, " + what + ": " + got); }
            int[] five = { 0x06 }, six = { 0x07 }, both = { 0x06, 0x07 };
            var miss = Hold2(five, six);
            Check("another key", miss.Item1, "miss miss");
            if (miss.Item2 != "" || miss.Item3 != "") bad.Add("one key: a number shown on a miss");
            Check("one against two", Hold2(five, both).Item1, "miss refused");
            Check("no here", Hold2(five, five, false, true).Item1, "closed closed");
            Check("no there", Hold2(five, five, true, false).Item1, "closed closed");
            if (p.Members().Count != 0 || q.Members().Count != 0) bad.Add("one key: someone got in after a no");
            var ok = Hold2(five, five);
            Check("the same key", ok.Item1, "paired paired");
            if (ok.Item2.Length != 6 || ok.Item2 != ok.Item3) bad.Add("one key: the numbers differ");
            if (p.Members().Count != 1 || q.Members().Count != 1) bad.Add("one key: not in one group");
        }

        /// December 2026 (0.5.5, PROTOCOL.md section 6a): the number exchange of key pairing, over in-memory pipes. Both sides
        /// show the same number; a bare 27 doesn't count and the joiner's own does; a side that shows one signing key and
        /// then signs with another is refused, on either side; without the invite key nothing is answered, and a caller
        /// with the earlier exchange is told apart.
        static void KeyNumber(string tmp, Func<Tuple<QueuePipe, QueuePipe>> pair, List<string> bad)
        {
            Store sj = new Store(Path.Combine(tmp, "key-j"), "key-j", "windows"), sv = new Store(Path.Combine(tmp, "key-v"), "key-v", "windows"),
                  sx = new Store(Path.Combine(tmp, "key-x"), "key-x", "windows");
            byte[] ikey = C.Random(32), sidJ = C.Random(7), sidV = C.Random(7);
            // honest on both sides: the same number
            var w = pair();
            var hv = new KeyInviter(w.Item2, ikey, sidJ, sidV, sv.Me, sv.Sign);
            string nv = "", nj = "";
            var t = new Thread(() => { try { nv = hv.Start(); } catch { } }) { IsBackground = true }; t.Start();
            var hj = new KeyJoiner(w.Item1, ikey, sidJ, sidV, sj.Me, sj.Sign);
            try { nj = hj.Start(); } catch (Exception ex) { bad.Add("key number, joiner: " + ex.Message); }
            t.Join(5000);
            if (nj.Length != 6 || nj != nv) bad.Add("key number: the numbers differ");
            else
            {
                // a bare 27 from the path doesn't count; the joiner's own does
                w.Item2.Feed(new byte[] { 0x27 });
                var bundle = new D { ["group_id"] = "g", ["secret"] = "s", ["members"] = new object[0], ["removed"] = new D() };
                if (hv.Approve(bundle, 1)) bad.Add("key number: a bare 27 counted");
                bool ok = false;
                t = new Thread(() => { ok = hv.Approve(bundle, 3); }) { IsBackground = true }; t.Start();
                try
                {
                    var f = w.Item1.Recv(3);
                    if (f.Length < 1 || f[0] != 0x25) bad.Add("key number: no 25");
                    if (hj.Finish(3).Str("group_id") != "g") bad.Add("key number: the group didn't arrive");
                }
                catch (Exception ex) { bad.Add("key number, finish: " + ex.Message); }
                t.Join(5000);
                if (!ok) bad.Add("key number: the joiner's own 27 didn't count");
            }
            // an inviter that holds the invite key, shows one signing key in 4D and signs with another in 24
            var w2 = pair();
            string errJ = "";
            t = new Thread(() => { try { new KeyJoiner(w2.Item1, ikey, sidJ, sidV, sj.Me, sj.Sign).Start(); } catch (Exception ex) { errJ = ex.Message; } }) { IsBackground = true }; t.Start();
            try
            {
                var y = w2.Item2;
                var f = y.Recv(5); var commit = C.Sub(f, 1, 32);
                var ek = new Key(); var n = C.Random(16);
                y.Send(C.Cat(new byte[] { 0x4D }, ek.Pub, n, sv.Sign.Pub));
                var r = y.Recv(5); byte[] eJ = C.Sub(r, 1, 65), nJ = C.Sub(r, 66, 16), spJ = C.Sub(r, 82);
                var th = KeyPair.Th(sidJ, sidV, commit, ek.Pub, n, sv.Sign.Pub, eJ, nJ, spJ);
                var k = C.Hkdf(ek.Dh(eJ), ikey, th, 64);
                y.Recv(5);
                var other = new D(sx.Me) { ["sig"] = C.B64(sx.Sign.Sign(C.Cat(C.U("CB1 key V"), th))) };       // another identity, well signed
                y.Send(C.Cat(new byte[] { 0x24 }, C.Seal(C.Sub(k, 32, 32), 0, J.Bytes(other))));
            }
            catch (Exception ex) { bad.Add("key number, another identity after 4D: " + ex.Message); }
            t.Join(5000);
            if (errJ != "not the identity it showed first") bad.Add("key number: another identity than in 4D wasn't refused: " + errJ);
            // a joiner that commits to one signing key and signs with another
            var w3 = pair();
            string errV = "";
            t = new Thread(() => { try { new KeyInviter(w3.Item2, ikey, sidJ, sidV, sv.Me, sv.Sign).Start(); } catch (Exception ex) { errV = ex.Message; } }) { IsBackground = true }; t.Start();
            try
            {
                var x = w3.Item1;
                var ek = new Key(); var n = C.Random(16);
                var commit = KeyPair.Commit(ek.Pub, n, sj.Sign.Pub);
                x.Send(C.Cat(new byte[] { 0x4F }, commit, C.Hmac(ikey, C.Cat(C.U("CB1 key"), commit))));
                var r = x.Recv(5); byte[] eV = C.Sub(r, 1, 65), nV = C.Sub(r, 66, 16), spV = C.Sub(r, 82);
                x.Send(C.Cat(new byte[] { 0x4E }, ek.Pub, n, sj.Sign.Pub));
                var th = KeyPair.Th(sidJ, sidV, commit, eV, nV, spV, ek.Pub, n, sj.Sign.Pub);
                var k = C.Hkdf(ek.Dh(eV), ikey, th, 64);
                var other = new D(sx.Me) { ["sig"] = C.B64(sx.Sign.Sign(C.Cat(C.U("CB1 key J"), th))) };
                x.Send(C.Cat(new byte[] { 0x24 }, C.Seal(C.Sub(k, 0, 32), 0, J.Bytes(other))));
            }
            catch (Exception ex) { bad.Add("key number, another identity after 4E: " + ex.Message); }
            t.Join(5000);
            if (errV != "not the identity it committed to") bad.Add("key number: another identity than committed to wasn't refused: " + errV);
            // without the invite key nothing is answered, and a caller with the earlier exchange is told apart
            foreach (var c in new[] { Tuple.Create((byte)0x4F, "wrong key"), Tuple.Create((byte)0x21, KeyPair.Older) })
            {
                var w4 = pair();
                try
                {
                    w4.Item1.Send(C.Cat(new byte[] { c.Item1 }, new byte[64]));
                    new KeyInviter(w4.Item2, ikey, sidJ, sidV, sv.Me, sv.Sign).Start();
                    bad.Add("key number: answered a first frame " + c.Item1 + " without the key");
                }
                catch (Exception ex) { if (ex.Message != c.Item2) bad.Add("key number, first frame " + c.Item1 + ": " + ex.Message); }
            }
        }

        /// December 2026: a machine up to 0.5.2 (a first frame 0x41) isn't paired by a key any more. It is answered 0x44, and
        /// this machine's press ends as a miss that says the other one has an older version: no number, nobody in a group.
        static void OlderKey(Engine p, List<string> bad)
        {
            var lp = new Lan(p, loopbackOnly: true, ipv4: false);
            p.OpenHold();
            p.HoldSeen(0, new byte[7], "::1", 9);            // the lowest screen id there is: this machine is the one that lets it in, and calls nobody
            var l = new object(); string res = "", note = "", shown = "";
            p.HoldRelease(new[] { 0x06 }, 1500, (r, n) => { lock (l) { note = n ?? ""; res = r; } }, (who, n, answer) => { lock (l) shown = n; answer(false); });
            var pipe = TcpPipe.Connect("::1", lp.TcpPort);
            if (pipe == null) bad.Add("older version: no connection");
            else
            {
                try
                {
                    pipe.Send(C.Cat(new byte[] { 0x41 }, new byte[2 * Hold.Size]));
                    var a = pipe.Recv(5);
                    if (a.Length != 1 || a[0] != 0x44) bad.Add("older version: 41 wasn't answered 44");
                }
                catch (Exception ex) { bad.Add("older version: " + ex.Message); }
                pipe.Close();
            }
            var end = DateTime.UtcNow.AddSeconds(15);
            while (DateTime.UtcNow < end) { lock (l) if (res != "") break; Thread.Sleep(20); }
            lock (l)
            {
                if (res != "miss" || !note.Contains("older version")) bad.Add("older version: " + res + " " + note);
                if (shown != "") bad.Add("older version: a number was shown");
            }
            if (p.Members().Count != 0 || p.Group != null) bad.Add("older version: someone is in a group");
            if (p.HoldOpen == null || p.HoldOpen.Tries != Hold.Tries) bad.Add("older version: the pairing screen closed, or a try was counted");
        }

        /// Two engines in one process over in-memory pipes: pair, copy both ways, refuse an outsider.
        public static List<string> Loopback()
        {
            var bad = new List<string>();
            var tmp = Path.Combine(Path.GetTempPath(), "clipbridge-selftest-" + Guid.NewGuid().ToString("N"));
            bool Wait(Func<bool> cond, double secs = 8) { var end = DateTime.UtcNow.AddSeconds(secs); while (DateTime.UtcNow < end) { if (cond()) return true; Thread.Sleep(20); } return false; }
            Tuple<Engine, Clip, UI> Make(string name)
            {
                var clip = new Clip(); var ui = new UI();
                var e = new Engine(new Store(Path.Combine(tmp, name), name, "windows"), clip, ui);
                clip.E = e;
                return Tuple.Create(e, clip, ui);
            }
            Tuple<QueuePipe, QueuePipe> Pair()
            {
                QueuePipe x = null, y = null;
                x = new QueuePipe("network", f => y.Feed(f)); y = new QueuePipe("network", f => x.Feed(f));
                return Tuple.Create(x, y);
            }
            try
            {
                var A = Make("alpha"); var B = Make("bravo"); Engine a = A.Item1, b = B.Item1;
                var code = a.StartInvite();
                var jv = Pair();
                T.Spawn(() => a.HandlePipe(jv.Item2, false));
                string seen = "";
                if (!b.JoinWithPipe(jv.Item1, C.InviteKey(code), (s, p) => seen = s)) bad.Add("pairing");
                if (seen.Length != 6 || seen != A.Item3.Sas) bad.Add("matching number");
                var ss = Pair();
                T.Spawn(() => a.HandlePipe(ss.Item1, true));
                T.Spawn(() => b.HandlePipe(ss.Item2, false));
                if (!Wait(() => a.HasSession(b.MeId) && b.HasSession(a.MeId))) bad.Add("session");
                A.Item2.Text = "hello"; a.ClipboardChanged("hello");
                if (!Wait(() => B.Item2.Text == "hello")) bad.Add("copy a to b");
                var big = string.Concat(Enumerable.Repeat("0123456789abcdef\n", 60000));
                B.Item2.Text = big; b.ClipboardChanged(big);
                if (!Wait(() => A.Item2.Text == big, 20)) bad.Add("large copy b to a");
                var photo = C.Random(3 * 1024 * 1024);
                A.Item2.Image = photo; a.ClipboardImage(photo, "image/jpeg", 4032, 3024);
                if (!Wait(() => B.Item2.Image != null && C.Eq(B.Item2.Image, photo), 20)) bad.Add("picture a to b");
                if (b.Last == null || b.Last.Kind != "image" || b.Last.Width != 4032) bad.Add("picture summary");
                // December 2026: a picture over 32 MB goes as a file, sent when pasted (an offer of "Picture.png")
                B.Item2.Image = null;
                var huge = C.Random(Limits.PicturePush + 1024);
                a.LocalChangeStarted(); a.ClipboardImage(huge, "image/png", 9000, 9000);
                if (!Wait(() => B.Item2.Image != null && Encoding.UTF8.GetString(B.Item2.Image).Contains("Picture.png"), 20)) bad.Add("big picture sent as a file");
                var sp = a.SpeedTest(b.MeId, "network");
                if (sp == null || !sp.Up.HasValue || !sp.Down.HasValue || !sp.PingMs.HasValue || sp.UpSize != 10 * 1024 * 1024) bad.Add("speed test");
                a.Store.Set("route_mode", "bluetooth");
                if (a.Route(b.MeId) != null) bad.Add("bluetooth only");
                a.Store.Set("route_mode", "auto");
                // December 2026: a copy that didn't go across is said so. The link goes; a copy made in the next moments
                // names bravo once the grace is over (5 s, shortened here); looking at it ends it; and when the link is
                // back the copy catches up and nothing is wrong any more.
                a.NotDeliveredGrace = 0.4;
                string Said() { var nd = a.NotDelivered(); return nd == null ? "" : nd.Direction + " " + string.Join(", ", nd.Peers.Select(who => who.Name + ": " + who.Why)); }
                void Unlink(Tuple<QueuePipe, QueuePipe> pipes)
                {
                    pipes.Item1.Close(); pipes.Item2.Close();
                    if (!Wait(() => !a.HasSession(b.MeId) && !b.HasSession(a.MeId))) bad.Add("the link didn't end");
                }
                Tuple<QueuePipe, QueuePipe> Link()
                {
                    var made = Pair();
                    T.Spawn(() => a.HandlePipe(made.Item1, true));
                    T.Spawn(() => b.HandlePipe(made.Item2, false));
                    return made;
                }
                Unlink(ss);
                A.Item2.Text = "while bravo was away"; a.ClipboardChanged("while bravo was away");
                if (Said() != "") bad.Add("didn't go across, said too early: " + Said());
                if (!Wait(() => Said() == "out bravo: gone", 3)) bad.Add("didn't go across isn't said: " + Said());
                var relinked = Link();
                if (!Wait(() => B.Item2.Text == "while bravo was away")) bad.Add("catching up when the link is back");
                if (!Wait(() => Said() == "", 3)) bad.Add("it arrived, and didn't go across is still said");
                Unlink(relinked);
                A.Item2.Text = "away again"; a.ClipboardChanged("away again");
                if (!Wait(() => Said() == "out bravo: gone", 3)) bad.Add("didn't go across isn't said the second time: " + Said());
                a.NotDeliveredSeen();
                if (Said() != "") bad.Add("looked at, and still said");
                var again = Link();
                if (!Wait(() => B.Item2.Text == "away again" && a.HasSession(b.MeId) && b.HasSession(a.MeId))) bad.Add("linked again");
                // December 2026 (PROTOCOL.md section 9b): a copy older than the 2 minutes (half a second here) isn't sent
                // when the link comes back. Bravo is only told that it exists, and Get brings it.
                a.CatchUpSecs = 0.5; b.CatchUpSecs = 0.5;
                a.ResumeItself();        // this test copies often enough to trip the breaker, which would hold the copy a moment
                Unlink(again);
                A.Item2.Text = "made a while ago"; a.ClipboardChanged("made a while ago");
                Thread.Sleep(800);
                Link();
                if (!Wait(() => b.OlderOffer() != null && a.HasSession(b.MeId) && b.HasSession(a.MeId)))
                {
                    string Tail(Engine e) { var ls = e.LogSnapshot(); return string.Join("; ", ls.Skip(Math.Max(0, ls.Count - 10)).Select(l => l.Str("what") + " " + l.Str("note"))); }
                    bad.Add("an older copy isn't told [alpha: " + Tail(a) + "] [bravo: " + Tail(b) + "]");
                }
                var oo9 = b.OlderOffer();
                if (oo9 != null && (oo9.Name != "alpha" || oo9.Kind != "text" || oo9.From != a.MeId || oo9.Size != 16 || oo9.Age < 0.5)) bad.Add("older copy: " + oo9.Name + " " + oo9.Kind + " " + oo9.Size);
                Thread.Sleep(300);
                if (B.Item2.Text == "made a while ago") bad.Add("an older copy arrived by itself");
                var told = b.GetOlder();
                if (!told.StartsWith("Getting it from alpha")) bad.Add("get older: " + told);
                if (!Wait(() => B.Item2.Text == "made a while ago")) bad.Add("Get didn't bring the older copy");
                if (!Wait(() => b.OlderOffer() == null, 3)) bad.Add("the older copy is still offered after Get");
                a.CatchUpSecs = Limits.CatchUp; b.CatchUpSecs = Limits.CatchUp;
                a.NotDeliveredSeen();
                var O = Make("outsider"); O.Item1.CreateGroup();
                var oo = Pair();
                T.Spawn(() => a.HandlePipe(oo.Item2, false));
                try { Handshake.Member(oo.Item1, true, O.Item1.MeId, O.Item1.Store.Sign, O.Item1.GroupSecret(), O.Item1.LookupSignPub); bad.Add("outsider got in"); } catch { }

                // IPv6 (PROTOCOL.md section 3): the address rules, then two engines with no IPv4 at all, on ::1
                var h1 = NetAddr.ParseHostPort("[2001:db8::20]:47866");
                if (h1 == null || h1.Item1 != "2001:db8::20" || NetAddr.ParseHostPort("[fd00::5]:1")?.Item2 != 1
                    || NetAddr.ParseHostPort("10.0.0.7:47866")?.Item1 != "10.0.0.7" || NetAddr.ParseHostPort("[fe80::1]:47866") != null
                    || NetAddr.ParseHostPort("[::1]:47866") != null || NetAddr.ParseHostPort("192.0.0.4:47866") != null
                    || NetAddr.ParseHostPort("[2001:db8::20]47866") != null || NetAddr.Bare("fe80::1%12") != "fe80::1"
                    || NetAddr.HostPort("2001:db8::5", 1) != "[2001:db8::5]:1" || NetAddr.Typed("[::1]:5")?.Item2 != 5 || NetAddr.Typed("10.0.0.2")?.Item2 != 47866
                    || NetAddr.Typed("fe80::1%12")?.Item1 != "fe80::1%12" || NetAddr.Text(System.Net.IPAddress.Parse("::ffff:192.168.1.5")) != "192.168.1.5")
                    bad.Add("IPv6 address rules");
                if (System.Net.Sockets.Socket.OSSupportsIPv6)
                {
                    var X = Make("ipv6-x"); var Y = Make("ipv6-y"); Engine x = X.Item1, y = Y.Item1;
                    var lx = new Lan(x, loopbackOnly: true, ipv4: false);
                    var ly = new Lan(y, loopbackOnly: true, ipv4: false);
                    var code6 = x.StartInvite();
                    var p6 = ly.FindInvite(C.InviteKey(code6), 5, "[::1]:" + lx.TcpPort);
                    if (p6 == null || !y.JoinWithPipe(p6, C.InviteKey(code6), (_s, _p) => { })) bad.Add("IPv6 pairing over ::1");
                    else
                    {
                        x.Store.Set("enabled", true); y.Store.Set("enabled", true);
                        if (!Wait(() => x.HasSession(y.MeId) && y.HasSession(x.MeId), 4)) ly.Connect("::1", lx.TcpPort);
                        if (!Wait(() => x.HasSession(y.MeId) && y.HasSession(x.MeId), 10)) bad.Add("IPv6 member session");
                        else
                        {
                            X.Item2.Text = "over IPv6"; x.ClipboardChanged("over IPv6");
                            if (!Wait(() => Y.Item2.Text == "over IPv6")) bad.Add("IPv6 copy x to y");
                            Thread.Sleep(1600);
                            Y.Item2.Text = "and back"; y.ClipboardChanged("and back");
                            if (!Wait(() => X.Item2.Text == "and back")) bad.Add("IPv6 copy y to x");
                        }
                    }
                }
                else bad.Add("IPv6: this machine has none");
                OneKey(Make("one-p").Item1, Make("one-q").Item1, bad);
                KeyNumber(tmp, Pair, bad);
                OlderKey(Make("one-older").Item1, bad);
            }
            catch (Exception e) { bad.Add("exception: " + e.Message); }
            try { Directory.Delete(tmp, true); } catch { }
            return bad;
        }
    }
}
