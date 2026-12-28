// Pairing by holding a key (0.4.21): both machines on their pairing screen, the same key pressed and let go together on
// both. Which key and how long it was held make a short secret, checked with SPEKE (a password key exchange) so it never
// travels and can't be tested offline. Any number of machines may be on their pairing screens (0.5.3): only those that
// press at the same moment are considered, and exactly one must fit. See PROTOCOL.md section 6a; hold.py is the reference.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Numerics;
using System.Security.Cryptography;

namespace ClipBridge
{
    static class Hold
    {
        public const int Size = 256, BinMs = 300, MinMs = 500;
        public const int PeerTries = 5;               // wrong attempts one other machine gets, then this pairing screen ignores it
        public const int Tries = 20;                  // wrong attempts in all, whoever made them (a machine can pretend to be new ones)
        public const double TogetherMs = 500;         // the two keys must have gone down this close together
        public const double GatherSecs = 2.5;         // after letting go: how long machines that let go too are listened for
        public const double LaterSecs = 1.5;          // how long a caller is kept waiting for our own key to come up
        public const int Crowd = 32;                  // most machines called for one press
        public const double IdleSecs = 300;           // a pairing screen with nothing pressed closes after this
        public const double ReadySecs = 5, WaitSecs = 4;

        static readonly BigInteger P = Parse(
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD" +
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED" +
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F" +
            "83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B" +
            "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510" +
            "15728E5A8AACAA68FFFFFFFFFFFFFFFF");

        /// The keys that count, by physical position: PC scan codes (set 1). Letters, digits, punctuation, space.
        public static readonly HashSet<int> Keys = new HashSet<int>(Enumerable.Range(0x02, 12).Concat(Enumerable.Range(0x10, 12))
            .Concat(Enumerable.Range(0x1E, 12)).Concat(Enumerable.Range(0x2B, 11)).Concat(new[] { 0x39 }));

        static BigInteger Parse(string hex) => FromBytes(C.Unhex(hex.ToLowerInvariant()));
        public static BigInteger FromBytes(byte[] be) { var le = be.Reverse().Concat(new byte[] { 0 }).ToArray(); return new BigInteger(le); }
        public static byte[] ToBytes(BigInteger n)
        {
            var le = n.ToByteArray();                         // little-endian, maybe with a sign byte
            var o = new byte[Size];
            for (int i = 0; i < Math.Min(le.Length, Size); i++) o[Size - 1 - i] = le[i];
            return o;
        }

        /// The two secrets a hold could stand for: its own step of hold time first, then the nearer neighbouring step.
        /// `keys` is one key, or two; one and two never share a secret.
        public static byte[][] Candidates(IEnumerable<int> keys, int ms)
        {
            var k = keys.OrderBy(x => x).ToArray();
            int step = ms / BinMs, rest = ms % BinMs;
            int near = rest < BinMs / 2 ? step - 1 : step + 1;
            if (k.Length == 1) return new[] { step, near }.Select(s => C.U($"CB1 hold one|{k[0]:x2}|{s}")).ToArray();
            return new[] { step, near }.Select(s => C.U($"CB1 hold 1|{k[0]:x2}+{k[1]:x2}|{s}")).ToArray();
        }

        public static BigInteger Generator(byte[] pw)
        {
            var x = new List<byte>();
            using (var h = SHA512.Create())
                for (int i = 0; i < 5; i++) x.AddRange(h.ComputeHash(C.Cat(C.U("CB1 speke"), new[] { (byte)i }, pw)));
            var g = BigInteger.ModPow(FromBytes(x.ToArray()) % P, 2, P);
            if (g < 2) throw new ProtoError("bad generator");
            return g;
        }

        public sealed class Speke
        {
            readonly BigInteger a;
            public readonly byte[] Pub;
            public Speke(byte[] pw, byte[] priv = null)
            {
                var e = (byte[])(priv ?? C.Random(32)).Clone();
                e[e.Length - 1] |= 1;
                a = FromBytes(e);
                Pub = ToBytes(BigInteger.ModPow(Generator(pw), a, P));
            }
            public byte[] Shared(byte[] other)
            {
                if (other == null || other.Length != Size) throw new ProtoError("bad public value");
                var y = FromBytes(other);
                if (y < 2 || y > P - 2) throw new ProtoError("bad public value");
                var z = BigInteger.ModPow(y, a, P);
                if (z < 2) throw new ProtoError("bad shared value");
                return ToBytes(z);
            }
        }

        // Bluetooth: while the pairing screen is open a machine advertises prefix ‖ in a group with others ‖ screen id;
        // after the keys go up both sides advertise and scan for one id made from both screen ids.
        static readonly byte[] BlePrefix = C.Sub(C.Sha256(C.U("CB1 hold ble")), 0, 8);
        public const double BleExtra = 8;
        public const double ConfirmSecs = 120;               // how long each person has to say the numbers match (one-key pairing)

        /// The radar: how far out a machine sits. Ping on a log scale (1 ms near the middle, 300 ms at the edge), or
        /// Bluetooth signal strength (-35 dBm near the middle, -95 dBm at the edge).
        public static double RadiusForPing(double ms) => 0.18 + 0.77 * Math.Max(0, Math.Min(1, Math.Log10(Math.Max(1, ms)) / Math.Log10(300)));
        public static double RadiusForRssi(double dbm) => 0.18 + 0.77 * Math.Max(0, Math.Min(1, (-dbm - 35) / 60));
        public static string PresenceUuid(byte flag, byte[] sid) => C.UuidStr(C.Cat(BlePrefix, new[] { flag }, sid));
        public static Tuple<byte, byte[]> ParsePresence(string u)
        {
            byte[] b;
            try { b = C.Unhex(u.Replace("-", "").ToLowerInvariant()); } catch { return null; }
            if (b == null || b.Length != 16 || !C.Eq(C.Sub(b, 0, 8), BlePrefix) || b[8] > 1) return null;
            return Tuple.Create(b[8], C.Sub(b, 9, 7));
        }
        public static string PairUuid(byte[] a, byte[] b)
        {
            bool aFirst = true;
            for (int i = 0; i < Math.Min(a.Length, b.Length); i++) if (a[i] != b[i]) { aFirst = a[i] < b[i]; break; }
            return C.UuidStr(C.Sub(C.Sha256(C.Cat(C.U("CB1 hold pair"), aFirst ? a : b, aFirst ? b : a)), 0, 16));
        }

        public static byte[] Key(byte[] transcript, int i, int j, byte[] z) => C.Sha256(C.Cat(C.U("CB1 hold"), transcript, new[] { (byte)i, (byte)j }, z));
        public static byte[] Tag(byte[] k, string who) => C.Sub(C.Hmac(k, C.U("CB1 hold " + who)), 0, 16);
        /// What the two sides of a match say the rest with: the joiner's key, then the inviter's.
        public static byte[][] TogetherKeys(byte[] k) { var b = C.Hkdf(k, new byte[0], C.U("CB1 hold together"), 64); return new[] { C.Sub(b, 0, 32), C.Sub(b, 32, 32) }; }
        public static byte[] InviteKey(byte[] k) => C.Hkdf(k, new byte[0], C.U("CB1 hold invite"), 32);

        /// Watches key presses on the pairing screen. A key down starts a one-key hold; a second key makes it a
        /// two-key hold from that moment. The first of them to go up ends it. A third key spoils it until every key is up again.
        public sealed class Tracker
        {
            readonly HashSet<int> down = new HashSet<int>();
            HashSet<int> keys; double? start; bool spoiled;
            public void KeyDown(int code, double t)
            {
                if (!down.Add(code)) return;
                if (down.Count <= 2 && !spoiled) { keys = new HashSet<int>(down); start = t; }
                else if (down.Count > 2) { spoiled = true; start = null; }
            }
            public Tuple<int[], int> KeyUp(int code, double t)
            {
                Tuple<int[], int> got = null;
                if (start != null && !spoiled && keys.Contains(code))
                {
                    got = Tuple.Create(keys.OrderBy(x => x).ToArray(), (int)Math.Round((t - start.Value) * 1000));
                    start = null; spoiled = true;
                }
                down.Remove(code);
                if (down.Count == 0) { keys = null; start = null; spoiled = false; }
                return got;
            }
        }
    }
}
