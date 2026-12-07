// Logic tests for the Windows app (same cases as the macOS --selftest). Built and run by build.ps1.
using System;
using System.IO;

namespace OpenCodeCat
{
    public static class Tests
    {
        static int fails;

        static void Check(bool ok, string name)
        {
            Console.WriteLine((ok ? "ok   " : "FAIL ") + name);
            if (!ok) fails++;
        }

        static bool Near(double a, double b) { return Math.Abs(a - b) < 0.001; }

        public static int Main()
        {
            // scratch home: never touch the real key files or settings
            string home = Path.Combine(Path.GetTempPath(), "occ-test-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(home);
            Environment.SetEnvironmentVariable("OPENCODECAT_HOME", home);
            Environment.SetEnvironmentVariable("COMMANDCODE_API_KEY", null);
            Environment.SetEnvironmentVariable("OPENCODE_GO_API_KEY", null);
            try { Run(home); }
            finally { Directory.Delete(home, true); }
            Console.WriteLine(fails == 0 ? "all tests passed" : fails + " failed");
            return fails == 0 ? 0 : 1;
        }

        static void Run(string home)
        {
            // OpenCode / relay shapes
            Usage a = Core.ParseOpenCode("{\"usage\":{\"rolling\":{\"percent\":12},\"weekly\":{\"percent\":\"45%\"},\"monthly\":{\"percent\":0.96,\"resetsAt\":\"2026-12-31T00:00:00Z\"}}}");
            Check(a != null && a.Rolling.Percent == 12, "opencode: integer percent");
            Check(a != null && a.Weekly.Percent == 45, "opencode: string percent");
            Check(a != null && Near(a.Monthly.Percent, 96), "opencode: 0-1 fraction becomes 0-100");
            Usage b = Core.ParseOpenCode("{\"data\":{\"usage\":{\"monthly\":{\"percent\":1}}}}");
            Check(b != null && b.Monthly.Percent == 1, "opencode: data.usage, 1 stays 1%");
            Usage c0 = Core.ParseOpenCode("{\"weekly\":{\"percent\":5}}");
            Check(c0 != null && c0.Weekly.Percent == 5 && c0.Headline == c0.Weekly, "opencode: top-level windows, headline falls back to weekly");
            Check(Core.ParseOpenCode("{\"hello\":1}") == null && Core.ParseOpenCode("not json") == null, "opencode: unknown shape -> null");

            // Command Code
            string credits = "{\"credits\":{\"monthlyCredits\":63.03,\"purchasedCredits\":0,\"freeCredits\":0},\"windowLimits\":{\"fiveHour\":{\"used\":0.59,\"cap\":14,\"exceeded\":false,\"resetAt\":1796600000000},\"weekly\":{\"used\":35,\"cap\":35,\"exceeded\":true,\"resetAt\":0}}}";
            string subs = "{\"data\":{\"status\":\"active\",\"planId\":\"individual-goat\",\"currentPeriodStart\":\"2026-11-27T00:00:00.000Z\",\"currentPeriodEnd\":\"2026-12-27T00:00:00.000Z\"}}";
            Usage c = Core.ParseCommandCode(credits, subs);
            Check(c != null && Near(c.Rolling.Percent, 0.59 / 14 * 100), "commandcode: 5h percent = used / cap");
            Check(c != null && c.Rolling.Detail == "$0.59 / $14.00", "commandcode: 5h dollars");
            Check(c != null && c.Rolling.ResetsAt == "2026-12-06T23:33:20Z", "commandcode: epoch ms -> ISO");
            Check(c != null && c.Weekly.Percent == 100 && c.Weekly.ResetsAt == "", "commandcode: exceeded = 100%, resetAt 0 = none");
            Check(c != null && Near(c.Monthly.Percent, (70 - 63.03) / 70 * 100), "commandcode: monthly from GOAT cap $70");
            DateTime now = new DateTime(2026, 12, 7, 0, 0, 0, DateTimeKind.Utc);
            Check(Core.ResetsDays(c.Monthly, now) == 20, "commandcode: 20 days to period end");
            L.En = false;
            Check(Core.ResetsText(c.Monthly, now).EndsWith(" · 剩20天"), "reset text (zh)");
            L.En = true;
            Check(Core.ResetsText(c.Monthly, now).EndsWith(" · 20d left"), "reset text (en)");
            L.En = false;
            Usage noPlan = Core.ParseCommandCode(credits, "{\"data\":{\"planId\":\"individual-provider\"}}");
            Check(noPlan != null && noPlan.Monthly == null && noPlan.Rolling != null && noPlan.Headline == noPlan.Weekly, "commandcode: unknown plan -> no monthly, headline = weekly");
            Check(Core.ParseCommandCode(credits, null).Weekly != null, "commandcode: subscriptions optional");
            Check(Core.ParseCommandCode("{\"error\":\"x\"}", null) == null, "commandcode: bad body -> null");
            Check(Core.ErrorDetail("{\"error\":{\"message\":\"bad key\"}}") == "bad key" && Core.ErrorDetail("{\"message\":\"m\"}") == "m", "error message extracted");

            // keys: saved file > env > cmd login file; each type has its own file
            Check(Core.ApiKey(ProviderKind.CommandCode) == "", "no key anywhere -> empty");
            Directory.CreateDirectory(Path.Combine(home, ".commandcode"));
            File.WriteAllText(Path.Combine(home, ".commandcode", "auth.json"), "{\"apiKey\":\"sk_cli\",\"keyName\":\"cli\"}");
            Check(Core.ApiKey(ProviderKind.CommandCode) == "sk_cli", "commandcode: key from cmd login");
            Environment.SetEnvironmentVariable("COMMANDCODE_API_KEY", "sk_env");
            Check(Core.ApiKey(ProviderKind.CommandCode) == "sk_env", "env beats cmd login");
            Core.WriteKeyFile(Providers.KeyFile(ProviderKind.CommandCode), "sk_saved\n");
            Check(Core.ApiKey(ProviderKind.CommandCode) == "sk_saved", "panel-saved key beats env");
            Check(Core.ApiKey(ProviderKind.OpenCode) == "", "opencode does not see the commandcode key");
            Environment.SetEnvironmentVariable("COMMANDCODE_API_KEY", null);

            // settings round trip
            var s = Core.LoadSettings();
            s["kind"] = "commandcode"; s["x"] = 120.5; s["lang"] = "en";
            Core.SaveSettings(s);
            var s2 = Core.LoadSettings();
            Check(Core.Str(s2, "kind", "") == "commandcode" && Core.Dbl(s2, "x") == 120.5 && Core.Str(s2, "lang", "") == "en", "settings saved and read back");
            Check(Core.ValidUrl("https://api.commandcode.ai") && !Core.ValidUrl("ftp://x") && !Core.ValidUrl("nope"), "url check");
        }
    }
}
