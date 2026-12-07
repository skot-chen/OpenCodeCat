// OpenCodeCat for Windows — pure logic (no UI): usage parsing, keys, settings.
// Same behaviour as the macOS app (Sources/opencode-usage-widget/FloatingCatView.swift).
// C# 5 / .NET Framework 4.x: builds with the csc.exe that ships with Windows (see build.ps1).
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Web.Script.Serialization;

namespace OpenCodeCat
{
    public class UsageWindow
    {
        public double Percent;
        public string ResetsAt = "";   // ISO 8601, "" = unknown
        public string Detail = "";     // e.g. "$0.59 / $14.00"
    }

    public class Usage
    {
        public UsageWindow Rolling, Weekly, Monthly;
        public bool IsEmpty { get { return Rolling == null && Weekly == null && Monthly == null; } }
        /// <summary>The big number on the cat: monthly if known, else weekly, else 5-hour.</summary>
        public UsageWindow Headline { get { return Monthly ?? Weekly ?? Rolling; } }
    }

    /// <summary>Language: L.T("中文", "English") picks by L.En (saved in settings, default from Windows).</summary>
    public static class L
    {
        public static bool En;
        public static event Action Changed;
        public static string T(string zh, string en) { return En ? en : zh; }
        public static void Toggle() { En = !En; if (Changed != null) Changed(); }
    }

    public enum ProviderKind { OpenCode, CommandCode }

    public static class Providers
    {
        public static string Id(ProviderKind k) { return k == ProviderKind.OpenCode ? "opencode" : "commandcode"; }
        public static ProviderKind Parse(string s) { return s == "commandcode" ? ProviderKind.CommandCode : ProviderKind.OpenCode; }
        public static string Title(ProviderKind k) { return k == ProviderKind.OpenCode ? "OpenCode" : "Command Code"; }
        public static string DefaultName(ProviderKind k) { return k == ProviderKind.OpenCode ? "OpenCode Go" : "Command Code"; }
        public static string DefaultEndpoint(ProviderKind k)
        {
            return k == ProviderKind.OpenCode ? "https://opencode.ai/zen/go/v1/usage" : "https://api.commandcode.ai";
        }
        public static string EnvName(ProviderKind k) { return k == ProviderKind.OpenCode ? "OPENCODE_GO_API_KEY" : "COMMANDCODE_API_KEY"; }
        /// <summary>Where the panel saves the key (same file names as on macOS).</summary>
        public static string KeyFile(ProviderKind k)
        {
            return Path.Combine(Core.Home, k == ProviderKind.OpenCode ? ".opencode-usage-key" : ".opencodecat-commandcode-key");
        }
    }

    public static class Core
    {
        static readonly JavaScriptSerializer Json = new JavaScriptSerializer();

        /// <summary>Home folder. OPENCODECAT_HOME overrides it (tests use a scratch folder, never the real one).</summary>
        public static string Home
        {
            get
            {
                string h = Environment.GetEnvironmentVariable("OPENCODECAT_HOME");
                return string.IsNullOrEmpty(h) ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) : h;
            }
        }

        public static string SettingsDir
        {
            get
            {
                string h = Environment.GetEnvironmentVariable("OPENCODECAT_HOME");
                return string.IsNullOrEmpty(h)
                    ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "OpenCodeCat")
                    : Path.Combine(h, "settings");
            }
        }

        // ---------- JSON helpers ----------

        public static object ParseJson(string text)
        {
            try { return Json.DeserializeObject(text); } catch { return null; }
        }

        static IDictionary<string, object> Obj(object o) { return o as IDictionary<string, object>; }

        static object Get(IDictionary<string, object> d, string key)
        {
            object v;
            return d != null && d.TryGetValue(key, out v) ? v : null;
        }

        static double? Num(object o)
        {
            if (o == null || o is bool) return null;
            if (o is string)
            {
                double d;
                string s = ((string)o).Trim().Replace("%", "");
                return double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out d) ? d : (double?)null;
            }
            try { return Convert.ToDouble(o, CultureInfo.InvariantCulture); } catch { return null; }
        }

        // ---------- OpenCode (and compatible relays) ----------

        /// <summary>One window: percent may be a number, an integer, "45%" or a 0-1 fraction.</summary>
        static UsageWindow OpenCodeWindow(object o)
        {
            IDictionary<string, object> d = Obj(o);
            if (d == null) return null;
            UsageWindow w = new UsageWindow();
            double? p = Num(Get(d, "percent"));
            w.Percent = p ?? 0;
            // some relays send 0-1 fractions (0.96 = 96%); the official API sends 0-100 (1 = 1%)
            if (w.Percent > 0 && w.Percent < 1) w.Percent *= 100;
            w.ResetsAt = Get(d, "resetsAt") as string ?? "";
            return w;
        }

        static Usage OpenCodeWindows(object o)
        {
            IDictionary<string, object> d = Obj(o);
            if (d == null) return null;
            Usage u = new Usage
            {
                Rolling = OpenCodeWindow(Get(d, "rolling")),
                Weekly = OpenCodeWindow(Get(d, "weekly")),
                Monthly = OpenCodeWindow(Get(d, "monthly")),
            };
            return u.IsEmpty ? null : u;
        }

        /// <summary>{"usage":{...}} / {"data":{"usage":{...}}} / windows at the top level.</summary>
        public static Usage ParseOpenCode(string text)
        {
            IDictionary<string, object> j = Obj(ParseJson(text));
            if (j == null) return null;
            Usage u = OpenCodeWindows(Get(j, "usage"));
            if (u != null) return u;
            u = OpenCodeWindows(Get(Obj(Get(j, "data")), "usage"));
            if (u != null) return u;
            if (j.ContainsKey("rolling") || j.ContainsKey("weekly") || j.ContainsKey("monthly")) return OpenCodeWindows(j);
            return null;
        }

        // ---------- Command Code ----------

        /// <summary>Monthly allowance per plan (US$). The API only reports what is left, so the cap comes
        /// from this table (taken from the community tool cmd-usage); unknown plans show no monthly bar.</summary>
        public static readonly Dictionary<string, double> CommandCodePlanCaps = new Dictionary<string, double>
        {
            { "individual-go", 10 }, { "individual-goat", 70 }, { "individual-pro", 80 },
            { "individual-max-10", 150 }, { "individual-max-20", 300 }, { "teams-pro", 40 },
        };

        public static string Money(double v) { return "$" + v.ToString("0.00", CultureInfo.InvariantCulture); }

        /// <summary>Epoch milliseconds -> ISO; 0 / tiny values mean "no reset time".</summary>
        public static string IsoFromEpochMs(object o)
        {
            double? ms = Num(o);
            if (ms == null || ms.Value < 1000000000000.0) return "";
            DateTime t = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddMilliseconds(ms.Value);
            return t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
        }

        /// <summary>/alpha/billing/credits (required) + /alpha/billing/subscriptions (optional, for the monthly bar).</summary>
        public static Usage ParseCommandCode(string credits, string subscriptions)
        {
            IDictionary<string, object> c = Obj(ParseJson(credits));
            IDictionary<string, object> cr = Obj(Get(c, "credits"));
            if (cr == null) return null;
            Usage u = new Usage();
            IDictionary<string, object> limits = Obj(Get(c, "windowLimits"));
            u.Rolling = CommandCodeWindow(Obj(Get(limits, "fiveHour")));
            u.Weekly = CommandCodeWindow(Obj(Get(limits, "weekly")));
            if (subscriptions != null)
            {
                IDictionary<string, object> d = Obj(Get(Obj(ParseJson(subscriptions)), "data"));
                string plan = Get(d, "planId") as string;
                double cap;
                double? remaining = Num(Get(cr, "monthlyCredits"));
                if (plan != null && remaining != null && CommandCodePlanCaps.TryGetValue(plan, out cap))
                {
                    double used = Math.Min(Math.Max(cap - remaining.Value, 0), cap);
                    u.Monthly = new UsageWindow
                    {
                        Percent = used / cap * 100,
                        ResetsAt = Get(d, "currentPeriodEnd") as string ?? "",
                        Detail = Money(used) + " / " + Money(cap),
                    };
                }
            }
            return u.IsEmpty ? null : u;
        }

        static UsageWindow CommandCodeWindow(IDictionary<string, object> w)
        {
            double? used = Num(Get(w, "used")), cap = Num(Get(w, "cap"));
            if (used == null || cap == null || cap.Value <= 0) return null;
            UsageWindow r = new UsageWindow
            {
                Percent = used.Value / cap.Value * 100,
                ResetsAt = IsoFromEpochMs(Get(w, "resetAt")),
                Detail = Money(used.Value) + " / " + Money(cap.Value),
            };
            if (Get(w, "exceeded") is bool && (bool)Get(w, "exceeded")) r.Percent = Math.Max(r.Percent, 100);
            return r;
        }

        /// <summary>Message from an error body: {"error":{"message"}} / {"message"} / {"error":"..."}.</summary>
        public static string ErrorDetail(string text)
        {
            IDictionary<string, object> j = Obj(ParseJson(text ?? ""));
            if (j == null) return null;
            string m = Get(Obj(Get(j, "error")), "message") as string;
            return m ?? Get(j, "message") as string ?? Get(j, "error") as string;
        }

        // ---------- keys ----------

        public static string ReadKeyFile(string path)
        {
            try { return File.Exists(path) ? File.ReadAllText(path, Encoding.UTF8).Trim() : ""; } catch { return ""; }
        }

        public static void WriteKeyFile(string path, string key)
        {
            File.WriteAllText(path, key, new UTF8Encoding(false));
        }

        /// <summary>~/.commandcode/auth.json written by `cmd login`: {"apiKey": "..."}.</summary>
        public static string CommandCodeCliKey()
        {
            string p = Path.Combine(Home, ".commandcode", "auth.json");
            try
            {
                string k = File.Exists(p) ? Get(Obj(ParseJson(File.ReadAllText(p))), "apiKey") as string : null;
                return k == null ? "" : k.Trim();
            }
            catch { return ""; }
        }

        /// <summary>Key order: saved by the panel > environment variable > (Command Code) CLI login.</summary>
        public static string ApiKey(ProviderKind k)
        {
            string f = ReadKeyFile(Providers.KeyFile(k));
            if (f.Length > 0) return f;
            string e = Environment.GetEnvironmentVariable(Providers.EnvName(k));
            if (!string.IsNullOrEmpty(e)) return e.Trim();
            return k == ProviderKind.CommandCode ? CommandCodeCliKey() : "";
        }

        // ---------- dates ----------

        public static DateTime? ParseIso(string s)
        {
            DateTime t;
            if (string.IsNullOrEmpty(s)) return null;
            return DateTime.TryParse(s, CultureInfo.InvariantCulture,
                DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out t) ? t : (DateTime?)null;
        }

        /// <summary>"12-27 08:00 · 剩20天" (local time), or "?".</summary>
        public static string ResetsText(UsageWindow w, DateTime nowUtc)
        {
            if (w == null) return "?";
            DateTime? t = ParseIso(w.ResetsAt);
            if (t == null) return "?";
            string abs = t.Value.ToLocalTime().ToString("MM-dd HH:mm", CultureInfo.InvariantCulture);
            int days = (int)((t.Value - nowUtc).TotalDays);
            return days > 0 ? abs + L.T(" · 剩" + days + "天", " · " + days + "d left") : abs;
        }

        /// <summary>Whole days until reset; null when unknown or already past.</summary>
        public static int? ResetsDays(UsageWindow w, DateTime nowUtc)
        {
            if (w == null) return null;
            DateTime? t = ParseIso(w.ResetsAt);
            if (t == null) return null;
            int days = (int)((t.Value - nowUtc).TotalDays);
            return days >= 0 ? days : (int?)null;
        }

        // ---------- settings ----------

        public static Dictionary<string, object> LoadSettings()
        {
            try
            {
                string p = Path.Combine(SettingsDir, "settings.json");
                IDictionary<string, object> d = File.Exists(p) ? Obj(ParseJson(File.ReadAllText(p, Encoding.UTF8))) : null;
                return d == null ? new Dictionary<string, object>() : new Dictionary<string, object>(d);
            }
            catch { return new Dictionary<string, object>(); }
        }

        public static void SaveSettings(Dictionary<string, object> s)
        {
            Directory.CreateDirectory(SettingsDir);
            string p = Path.Combine(SettingsDir, "settings.json");
            File.WriteAllText(p + ".tmp", Json.Serialize(s), new UTF8Encoding(false));
            if (File.Exists(p)) File.Delete(p);
            File.Move(p + ".tmp", p);
        }

        public static string Str(Dictionary<string, object> s, string key, string fallback)
        {
            object v;
            string r = s.TryGetValue(key, out v) ? v as string : null;
            return string.IsNullOrEmpty(r) ? fallback : r;
        }

        public static double? Dbl(Dictionary<string, object> s, string key)
        {
            object v;
            return s.TryGetValue(key, out v) ? Num(v) : null;
        }

        public static bool ValidUrl(string s)
        {
            Uri u;
            return Uri.TryCreate(s, UriKind.Absolute, out u) && (u.Scheme == "http" || u.Scheme == "https");
        }

        public static string Host(string endpoint)
        {
            Uri u;
            return Uri.TryCreate(endpoint, UriKind.Absolute, out u) ? u.Host : L.T("地址无效", "invalid address");
        }
    }
}
