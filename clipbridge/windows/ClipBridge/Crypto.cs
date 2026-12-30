// ClipBridge protocol v1 primitives on .NET Framework 4.8 (CNG). Mirrors clipbridge/linux/clipbridge/crypto.py.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Web.Script.Serialization;

namespace ClipBridge
{
    class ProtoError : Exception { public ProtoError(string m) : base(m) { } }

    static class J
    {
        static JavaScriptSerializer S => new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
        public static Dictionary<string, object> Parse(byte[] b) => Parse(Encoding.UTF8.GetString(b));
        public static Dictionary<string, object> Parse(string s)
        {
            var o = S.Deserialize<Dictionary<string, object>>(s);
            if (o == null) throw new ProtoError("not an object");
            return o;
        }
        public static string Write(object o) => S.Serialize(o);
        public static byte[] Bytes(object o) => Encoding.UTF8.GetBytes(S.Serialize(o));
        public static string Str(this Dictionary<string, object> d, string k) =>
            d != null && d.TryGetValue(k, out var v) && v != null ? Convert.ToString(v, System.Globalization.CultureInfo.InvariantCulture) : "";
        public static long Int(this Dictionary<string, object> d, string k)
        {
            if (d == null || !d.TryGetValue(k, out var v) || v == null) return 0;
            try { return Convert.ToInt64(v, System.Globalization.CultureInfo.InvariantCulture); } catch { return 0; }
        }
        public static double Num(this Dictionary<string, object> d, string k, double def = 0)
        {
            if (d == null || !d.TryGetValue(k, out var v) || v == null) return def;
            try { return Convert.ToDouble(v, System.Globalization.CultureInfo.InvariantCulture); } catch { return def; }
        }
        public static bool Bool(this Dictionary<string, object> d, string k) => d != null && d.TryGetValue(k, out var v) && v is bool b && b;
        public static Dictionary<string, object> Dict(this Dictionary<string, object> d, string k) =>
            d != null && d.TryGetValue(k, out var v) ? v as Dictionary<string, object> : null;
        public static List<Dictionary<string, object>> List(this Dictionary<string, object> d, string k)
        {
            var o = new List<Dictionary<string, object>>();
            if (d != null && d.TryGetValue(k, out var v) && v is System.Collections.IEnumerable e && !(v is string))
                foreach (var x in e) if (x is Dictionary<string, object> m) o.Add(m);
            return o;
        }
    }

    /// A P-256 private key; serves both signing and agreement. `Raw` is D (32) | X (32) | Y (32).
    sealed class Key
    {
        readonly ECParameters p;
        public Key()
        {
            using (var e = ECDsa.Create(ECCurve.NamedCurves.nistP256)) p = e.ExportParameters(true);
        }
        public Key(byte[] raw)
        {
            if (raw == null || raw.Length != 96) throw new ProtoError("bad key");
            p = new ECParameters { Curve = ECCurve.NamedCurves.nistP256, D = C.Sub(raw, 0, 32), Q = new ECPoint { X = C.Sub(raw, 32, 32), Y = C.Sub(raw, 64, 32) } };
        }
        public Key(byte[] d, byte[] pub) : this(C.Cat(d, C.Sub(pub, 1, 64))) { }
        public byte[] Raw => C.Cat(Pad(p.D), Pad(p.Q.X), Pad(p.Q.Y));
        public byte[] D => Pad(p.D);
        public byte[] Pub => C.Cat(new byte[] { 4 }, Pad(p.Q.X), Pad(p.Q.Y));
        static byte[] Pad(byte[] b) { if (b.Length == 32) return b; var o = new byte[32]; Buffer.BlockCopy(b, 0, o, 32 - b.Length, b.Length); return o; }

        public static ECParameters PubParams(byte[] pub)
        {
            if (pub == null || pub.Length != 65 || pub[0] != 4) throw new ProtoError("bad public key");
            return new ECParameters { Curve = ECCurve.NamedCurves.nistP256, Q = new ECPoint { X = C.Sub(pub, 1, 32), Y = C.Sub(pub, 33, 32) } };
        }

        /// SHA-256 of the shared X coordinate.
        public byte[] Dh(byte[] peerPub)
        {
            using (var me = ECDiffieHellman.Create(p))
            using (var other = ECDiffieHellman.Create(PubParams(peerPub)))
                return me.DeriveKeyFromHash(other.PublicKey, HashAlgorithmName.SHA256);
        }

        public byte[] Sign(byte[] msg)
        {
            using (var e = ECDsa.Create(p)) return e.SignData(msg, HashAlgorithmName.SHA256);
        }
    }

    static class C
    {
        public const string CodeAlphabet = "ABCDEFGHJKMNPQRSTVWXYZ23456789";
        public const int TagWindow = 300;
        static readonly RandomNumberGenerator Rng = RandomNumberGenerator.Create();

        public static byte[] U(string s) => Encoding.UTF8.GetBytes(s);
        public static byte[] Cat(params byte[][] parts)
        {
            var o = new byte[parts.Sum(x => x.Length)];
            int at = 0;
            foreach (var x in parts) { Buffer.BlockCopy(x, 0, o, at, x.Length); at += x.Length; }
            return o;
        }
        public static byte[] Sub(byte[] b, int off, int len) { var o = new byte[len]; Buffer.BlockCopy(b, off, o, 0, len); return o; }
        public static byte[] Sub(byte[] b, int off) => Sub(b, off, b.Length - off);
        public static bool Eq(byte[] a, byte[] b) => a != null && b != null && a.Length == b.Length && a.SequenceEqual(b);
        public static byte[] Random(int n) { var b = new byte[n]; lock (Rng) Rng.GetBytes(b); return b; }
        public static string Hex(byte[] b) { var sb = new StringBuilder(b.Length * 2); foreach (var x in b) sb.Append(x.ToString("x2")); return sb.ToString(); }
        public static byte[] Unhex(string s)
        {
            var o = new byte[s.Length / 2];
            for (int i = 0; i < o.Length; i++) o[i] = Convert.ToByte(s.Substring(i * 2, 2), 16);
            return o;
        }
        public static string B64(byte[] b) => Convert.ToBase64String(b);
        public static byte[] Unb64(string s) { try { return Convert.FromBase64String(s ?? ""); } catch { return null; } }
        public static byte[] U64(ulong v) { var b = BitConverter.GetBytes(v); if (BitConverter.IsLittleEndian) Array.Reverse(b); return b; }
        public static byte[] U32(uint v) { var b = BitConverter.GetBytes(v); if (BitConverter.IsLittleEndian) Array.Reverse(b); return b; }
        public static byte[] U16(ushort v) => new[] { (byte)(v >> 8), (byte)v };
        public static uint ReadU32(byte[] b, int off = 0) => (uint)(b[off] << 24 | b[off + 1] << 16 | b[off + 2] << 8 | b[off + 3]);

        public static byte[] Sha256(byte[] d) { using (var h = SHA256.Create()) return h.ComputeHash(d); }
        public static byte[] Hmac(byte[] key, byte[] msg) { using (var h = new HMACSHA256(key)) return h.ComputeHash(msg); }

        public static byte[] Hkdf(byte[] ikm, byte[] salt, byte[] info, int length)
        {
            var prk = Hmac(salt == null || salt.Length == 0 ? new byte[32] : salt, ikm);
            var o = new List<byte>();
            var t = new byte[0];
            for (byte i = 1; o.Count < length; i++) { t = Hmac(prk, Cat(t, info, new[] { i })); o.AddRange(t); }
            return o.Take(length).ToArray();
        }

        public static bool Verify(byte[] pub, byte[] msg, byte[] sig)
        {
            try
            {
                if (sig == null || sig.Length != 64) return false;
                using (var e = ECDsa.Create(Key.PubParams(pub))) return e.VerifyData(msg, sig, HashAlgorithmName.SHA256);
            }
            catch { return false; }
        }

        public static byte[] Nonce(ulong counter) => Cat(new byte[4], U64(counter));
        public static byte[] Seal(byte[] key, ulong counter, byte[] plain, byte[] aad = null) => Gcm.Encrypt(key, Nonce(counter), plain, aad ?? new byte[0]);
        public static byte[] Open(byte[] key, ulong counter, byte[] boxed, byte[] aad = null) => Gcm.Decrypt(key, Nonce(counter), boxed, aad ?? new byte[0]);

        public static string MemberId(byte[] signPub, byte[] agreePub) => Hex(Sub(Sha256(Cat(signPub, agreePub)), 0, 16));
        public static ulong Window() => (ulong)DateTimeOffset.UtcNow.ToUnixTimeSeconds() / TagWindow;
        public static byte[] GroupTag(byte[] secret, ulong w) => Sub(Hmac(secret, Cat(U("CB1 tag"), U64(w))), 0, 8);
        public static string GroupBleUuid(byte[] secret, ulong w = 0) => UuidStr(Sub(Hmac(secret, Cat(U("CB1 ble"), U64(w))), 0, 16));
        public static string NormalizeCode(string code) => new string((code ?? "").ToUpperInvariant().Where(c => CodeAlphabet.IndexOf(c) >= 0).ToArray());
        public static string NewCode() => new string(Random(8).Select(b => CodeAlphabet[b % CodeAlphabet.Length]).ToArray());
        public static byte[] InviteKey(string code) => Hkdf(U(NormalizeCode(code)), U("CB1 invite"), new byte[0], 32);
        public static byte[] InviteTag(byte[] ikey) => Sub(Hmac(ikey, U("tag")), 0, 8);
        public static string InviteBleUuid(byte[] ikey) => UuidStr(Sub(Hmac(ikey, U("ble")), 0, 16));
        public static string UuidStr(byte[] b) { var h = Hex(b); return $"{h.Substring(0, 8)}-{h.Substring(8, 4)}-{h.Substring(12, 4)}-{h.Substring(16, 4)}-{h.Substring(20, 12)}"; }

        public static string Sas(byte[] th, byte[] signPubJoiner, byte[] signPubInviter) =>
            (ReadU32(Sha256(Cat(U("CB1 sas"), th, signPubJoiner, signPubInviter))) % 1000000).ToString("D6");

        public static byte[] SealTo(Key senderAgree, string senderId, byte[] recipAgreePub, string recipId, byte[] plain, Key eph = null)
        {
            eph = eph ?? new Key();
            var ids = Cat(Unhex(senderId), Unhex(recipId));
            var key = Hkdf(Cat(eph.Dh(recipAgreePub), senderAgree.Dh(recipAgreePub)), U("CB1 seal"), ids, 32);
            return Cat(new byte[] { 0x31 }, eph.Pub, Seal(key, 0, plain, ids));
        }

        public static byte[] OpenFrom(Key recipAgree, string recipId, byte[] senderAgreePub, string senderId, byte[] boxed)
        {
            if (boxed == null || boxed.Length < 1 + 65 + 16 || boxed[0] != 0x31) throw new ProtoError("not a sealed message");
            var ephPub = Sub(boxed, 1, 65);
            var ids = Cat(Unhex(senderId), Unhex(recipId));
            var key = Hkdf(Cat(recipAgree.Dh(ephPub), recipAgree.Dh(senderAgreePub)), U("CB1 seal"), ids, 32);
            return Open(key, 0, Sub(boxed, 66), ids);
        }

        public static byte[] HttpSigMessage(string method, string path, long time, byte[] body) =>
            U($"CB1 http\n{method.ToUpperInvariant()}\n{path}\n{time}\n{Hex(Sha256(body))}");

        /// Counts for the hover: characters are Unicode code points, words split on whitespace.
        public static Dictionary<string, object> TextSummary(string text)
        {
            int chars = 0, words = 0, lines = text.Length == 0 ? 0 : 1;
            bool inWord = false;
            foreach (var ch in text)
            {
                if (!char.IsLowSurrogate(ch)) chars++;
                if (ch == '\n') lines++;
                bool ws = char.IsWhiteSpace(ch);
                if (!ws && !inWord) words++;
                inWord = !ws;
            }
            return new Dictionary<string, object> { ["chars"] = chars, ["words"] = words, ["lines"] = lines };
        }
    }

    /// AES-256-GCM through Windows CNG (BCrypt), because .NET Framework has no managed AES-GCM.
    static class Gcm
    {
        [StructLayout(LayoutKind.Sequential)]
        struct AuthInfo
        {
            public int cbSize, dwInfoVersion; public IntPtr pbNonce; public int cbNonce; public IntPtr pbAuthData; public int cbAuthData;
            public IntPtr pbTag; public int cbTag; public IntPtr pbMacContext; public int cbMacContext, cbAAD; public long cbData; public int dwFlags;
        }
        [DllImport("bcrypt.dll", CharSet = CharSet.Unicode)] static extern uint BCryptOpenAlgorithmProvider(out IntPtr h, string alg, string impl, uint flags);
        [DllImport("bcrypt.dll", CharSet = CharSet.Unicode)] static extern uint BCryptSetProperty(IntPtr h, string prop, byte[] input, int cb, uint flags);
        [DllImport("bcrypt.dll")] static extern uint BCryptGenerateSymmetricKey(IntPtr hAlg, out IntPtr hKey, IntPtr obj, int cbObj, byte[] secret, int cbSecret, uint flags);
        [DllImport("bcrypt.dll")] static extern uint BCryptDestroyKey(IntPtr hKey);
        [DllImport("bcrypt.dll")] static extern uint BCryptEncrypt(IntPtr hKey, byte[] input, int cbInput, ref AuthInfo info, IntPtr iv, int cbIv, byte[] output, int cbOutput, out int result, uint flags);
        [DllImport("bcrypt.dll")] static extern uint BCryptDecrypt(IntPtr hKey, byte[] input, int cbInput, ref AuthInfo info, IntPtr iv, int cbIv, byte[] output, int cbOutput, out int result, uint flags);

        static readonly IntPtr Alg = OpenAlg();
        static IntPtr OpenAlg()
        {
            if (BCryptOpenAlgorithmProvider(out var h, "AES", null, 0) != 0) throw new CryptographicException("AES provider");
            var mode = Encoding.Unicode.GetBytes("ChainingModeGCM\0");
            if (BCryptSetProperty(h, "ChainingMode", mode, mode.Length, 0) != 0) throw new CryptographicException("GCM mode");
            return h;
        }

        static byte[] Run(bool encrypt, byte[] key, byte[] nonce, byte[] input, byte[] aad, byte[] tag)
        {
            if (BCryptGenerateSymmetricKey(Alg, out var hKey, IntPtr.Zero, 0, key, key.Length, 0) != 0) throw new CryptographicException("key");
            var hn = GCHandle.Alloc(nonce, GCHandleType.Pinned);
            var ht = GCHandle.Alloc(tag, GCHandleType.Pinned);
            var ha = GCHandle.Alloc(aad, GCHandleType.Pinned);
            try
            {
                var info = new AuthInfo
                {
                    cbSize = Marshal.SizeOf(typeof(AuthInfo)), dwInfoVersion = 1,
                    pbNonce = hn.AddrOfPinnedObject(), cbNonce = nonce.Length,
                    pbAuthData = aad.Length == 0 ? IntPtr.Zero : ha.AddrOfPinnedObject(), cbAuthData = aad.Length,
                    pbTag = ht.AddrOfPinnedObject(), cbTag = tag.Length,
                };
                var output = new byte[input.Length];
                // An empty text (the sealed "received" of key pairing, 0.5.5): CNG gets real buffers with a length of 0,
                // never the address of an empty array.
                byte[] src = input.Length == 0 ? new byte[1] : input, dst = output.Length == 0 ? new byte[1] : output;
                uint st = encrypt
                    ? BCryptEncrypt(hKey, src, input.Length, ref info, IntPtr.Zero, 0, dst, output.Length, out _, 0)
                    : BCryptDecrypt(hKey, src, input.Length, ref info, IntPtr.Zero, 0, dst, output.Length, out _, 0);
                if (st != 0) throw new CryptographicException(encrypt ? "seal failed" : "bad seal");
                return output;
            }
            finally { hn.Free(); ht.Free(); ha.Free(); BCryptDestroyKey(hKey); }
        }

        public static byte[] Encrypt(byte[] key, byte[] nonce, byte[] plain, byte[] aad)
        {
            var tag = new byte[16];
            var ct = Run(true, key, nonce, plain, aad, tag);
            return C.Cat(ct, tag);
        }

        public static byte[] Decrypt(byte[] key, byte[] nonce, byte[] boxed, byte[] aad)
        {
            if (boxed == null || boxed.Length < 16) throw new CryptographicException("short");
            return Run(false, key, nonce, C.Sub(boxed, 0, boxed.Length - 16), aad, C.Sub(boxed, boxed.Length - 16, 16));
        }
    }
}
