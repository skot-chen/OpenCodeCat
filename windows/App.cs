// UsageCat (formerly OpenCodeCat) for Windows — UI: the floating cat, the detail panel, the tray icon.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using Forms = System.Windows.Forms;

namespace OpenCodeCat
{
    public static class AppInfo
    {
        // the product name lives here only
        public const string Name = "UsageCat";
        public const string Version = "1.2.0";
    }

    // ================= data + fetching =================

    public class Fetcher
    {
        public Usage Usage;
        public string Error;
        public DateTime? LastUpdated;
        public ProviderKind Kind = ProviderKind.OpenCode;
        public string ProviderName, Endpoint;
        public event Action Changed;

        readonly Dictionary<string, object> settings;
        int seq;
        // one client for the whole app (a new one per refresh would leak sockets)
        static readonly HttpClient Http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };

        public Fetcher(Dictionary<string, object> settings)
        {
            this.settings = settings;
            Kind = Providers.Parse(Core.Str(settings, "kind", "opencode"));
            LoadProvider();
        }

        static string NameKey(ProviderKind k) { return "name." + Providers.Id(k); }
        static string EndpointKey(ProviderKind k) { return "endpoint." + Providers.Id(k); }

        public string SavedName(ProviderKind k) { return Core.Str(settings, NameKey(k), Providers.DefaultName(k)); }
        public string SavedEndpoint(ProviderKind k) { return Core.Str(settings, EndpointKey(k), Providers.DefaultEndpoint(k)); }

        void LoadProvider()
        {
            ProviderName = SavedName(Kind);
            Endpoint = SavedEndpoint(Kind);
        }

        public string Host { get { return Core.Host(Endpoint); } }

        void Raise() { if (Changed != null) Changed(); }

        void Fail(string msg)
        {
            Error = msg;
            LastUpdated = DateTime.Now;
            Raise();
        }

        static string Bust(string url)
        {
            return url + (url.Contains("?") ? "&" : "?") + "_t=" + DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        }

        static async Task<Tuple<int, string>> Get(string url, string key, ProviderKind kind, Login login)
        {
            HttpRequestMessage req = new HttpRequestMessage(HttpMethod.Get, Bust(url));
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
            if (kind == ProviderKind.Claude) req.Headers.TryAddWithoutValidation("anthropic-beta", "oauth-2025-04-20");
            if (kind == ProviderKind.Codex)
            {
                req.Headers.TryAddWithoutValidation("User-Agent", "codex-cli");
                req.Headers.TryAddWithoutValidation("OAI-Product-Sku", "codex");
                if (login != null && login.AccountId != null) req.Headers.TryAddWithoutValidation("ChatGPT-Account-ID", login.AccountId);
            }
            req.Headers.CacheControl = new CacheControlHeaderValue { NoCache = true };
            using (HttpResponseMessage r = await Http.SendAsync(req).ConfigureAwait(true))
            {
                string body = await r.Content.ReadAsStringAsync().ConfigureAwait(true);
                return Tuple.Create((int)r.StatusCode, body);
            }
        }

        string HttpError(int code, string body)
        {
            if (code == 401 && Kind == ProviderKind.Claude)
                return L.T("Claude 登录已失效：在终端运行一次 claude 即可刷新", "Claude login expired: run claude once in a terminal to refresh it");
            if (code == 401 && Kind == ProviderKind.Codex)
                return L.T("Codex 登录已失效：在终端运行一次 codex 即可刷新", "Codex login expired: run codex once in a terminal to refresh it");
            string d = Core.ErrorDetail(body);
            string b = "HTTP " + code + L.T("（", " (") + Host + L.T("）", ")");
            return d != null ? b + ": " + d : b;
        }

        public async void Fetch()
        {
            int my = ++seq;
            ProviderKind kind = Kind;
            Login login = kind == ProviderKind.Claude ? Core.ClaudeLogin() : kind == ProviderKind.Codex ? Core.CodexLogin() : null;
            if (kind == ProviderKind.Claude && login == null)
            {
                Fail(L.T("没找到 Claude Code 登录：先在终端运行 claude 并登录", "No Claude Code login found: run claude in a terminal and sign in"));
                return;
            }
            if (kind == ProviderKind.Codex && login == null)
            {
                Fail(L.T("没找到 Codex 登录：先在终端运行 codex 并用 ChatGPT 账号登录", "No Codex login found: run codex in a terminal and sign in with ChatGPT"));
                return;
            }
            if (login != null && login.Expired)
            {
                // never refresh the token ourselves: that would replace the CLI's own login
                Fail(L.T("Claude 登录已过期：在终端运行一次 claude 即可刷新", "Claude login expired: run claude once in a terminal to refresh it"));
                return;
            }
            string key = login != null ? login.Token : Core.ApiKey(kind);
            if (key.Length == 0)
            {
                Fail(kind == ProviderKind.OpenCode
                    ? L.T("未找到 key（点详情面板 ⚙ 填写，或写入 ~/.opencode-usage-key）", "No key found (click ⚙ in the panel, or write it to ~/.opencode-usage-key)")
                    : L.T("未找到 key（点详情面板 ⚙ 填写，或先在终端运行 cmd login）", "No key found (click ⚙ in the panel, or run cmd login in a terminal first)"));
                return;
            }
            if (!Core.ValidUrl(Endpoint)) { Fail(L.T("接口地址无效：", "Invalid address: ") + Endpoint); return; }
            string baseUrl = Endpoint.TrimEnd('/');
            try
            {
                Usage u;
                Tuple<int, string> r = await Get(kind == ProviderKind.CommandCode ? baseUrl + "/alpha/billing/credits" : Endpoint, key, kind, login);
                if (my != seq) return;   // a newer refresh started (provider changed / clicked twice)
                if (r.Item1 != 200) { Fail(HttpError(r.Item1, r.Item2)); return; }
                if (kind == ProviderKind.OpenCode) u = Core.ParseOpenCode(r.Item2);
                else if (kind == ProviderKind.Claude) u = Core.ParseClaude(r.Item2);
                else if (kind == ProviderKind.Codex) u = Core.ParseCodex(r.Item2);
                else
                {
                    string subs = null;
                    try
                    {
                        Tuple<int, string> s = await Get(baseUrl + "/alpha/billing/subscriptions", key, kind, null);
                        if (s.Item1 == 200) subs = s.Item2;
                    }
                    catch { }   // monthly bar is optional
                    if (my != seq) return;
                    u = Core.ParseCommandCode(r.Item2, subs);
                }
                if (u == null)
                {
                    string snippet = r.Item2.Length > 300 ? r.Item2.Substring(0, 300) : r.Item2;
                    Fail(L.T("用量解析失败（", "Could not read usage (") + Host + L.T("）：", "): ") + snippet);
                    return;
                }
                Usage = u;
                Error = null;
                LastUpdated = DateTime.Now;
                Raise();
            }
            catch (Exception ex)
            {
                if (my != seq) return;
                Exception e = ex is AggregateException && ex.InnerException != null ? ex.InnerException : ex;
                Fail((e is TaskCanceledException ? L.T("请求超时", "Request timed out") : e.Message) + L.T("（", " (") + Host + L.T("）", ")"));
            }
        }

        /// <summary>Save from the panel. Empty key = keep the current one (an env-var key is never copied into the file).</summary>
        public string Save(ProviderKind k, string name, string endpoint, string key)
        {
            name = (name ?? "").Trim(); endpoint = (endpoint ?? "").Trim(); key = (key ?? "").Trim();
            if (endpoint.Length > 0 && !Core.ValidUrl(endpoint)) return L.T("接口地址无效：", "Invalid address: ") + endpoint;
            settings["kind"] = Providers.Id(k);
            if (name.Length > 0) settings[NameKey(k)] = name;
            if (endpoint.Length > 0) settings[EndpointKey(k)] = endpoint;
            Core.SaveSettings(settings);
            if (key.Length > 0 && !Providers.UsesLogin(k)) Core.WriteKeyFile(Providers.KeyFile(k), key);
            Kind = k;
            LoadProvider();
            Usage = null;
            Fetch();
            return null;
        }

        /// <summary>Back to defaults for the current type, and forget the key saved by the panel.</summary>
        public void Reset()
        {
            settings.Remove(NameKey(Kind));
            settings.Remove(EndpointKey(Kind));
            Core.SaveSettings(settings);
            if (!Providers.UsesLogin(Kind)) try { File.Delete(Providers.KeyFile(Kind)); } catch { }
            LoadProvider();
            Usage = null;
            Fetch();
        }
    }

    // ================= look =================

    static class Look
    {
        public static readonly FontFamily Font = new FontFamily("Microsoft YaHei UI, Segoe UI");
        public static readonly Brush Ink = Hex("#2B2620");
        public static readonly Brush Muted = Hex("#8A7F6E");
        public static readonly Brush Track = Hex("#14000000");

        public static SolidColorBrush Hex(string s)
        {
            SolidColorBrush b = new SolidColorBrush((Color)ColorConverter.ConvertFromString(s));
            b.Freeze();
            return b;
        }

        /// <summary>Same four steps as macOS: green &lt;40, yellow &lt;70, orange &lt;90, red from 90.</summary>
        public static Brush Level(double p)
        {
            return p >= 90 ? Hex("#E5484D") : p >= 70 ? Hex("#F08C2E") : p >= 40 ? Hex("#E2B714") : Hex("#3FA86B");
        }

        public static Brush DaysColor(int? d)
        {
            if (d == null) return Muted;
            return d <= 3 ? Hex("#E5484D") : d <= 10 ? Hex("#F08C2E") : Hex("#3FA86B");
        }

        public static TextBlock Text(string s, double size, Brush color, FontWeight weight)
        {
            return new TextBlock { Text = s, FontSize = size, Foreground = color, FontWeight = weight, FontFamily = Font };
        }

        public static FrameworkElement Bar(double? p, double width, double height)
        {
            Grid g = new Grid { Width = width, Height = height, HorizontalAlignment = HorizontalAlignment.Left };
            g.Children.Add(new Border { Background = Track, CornerRadius = new CornerRadius(height / 2) });
            if (p != null)
                g.Children.Add(new Border
                {
                    Background = Level(p.Value), CornerRadius = new CornerRadius(height / 2),
                    HorizontalAlignment = HorizontalAlignment.Left,
                    Width = Math.Max(height, width * Math.Min(p.Value, 100) / 100),
                });
            return g;
        }
    }

    // ================= the floating cat =================

    public class CatWindow : Window
    {
        readonly Fetcher fetcher;
        readonly Dictionary<string, object> settings;
        readonly List<BitmapSource> frames;
        readonly Image cat = new Image { Width = 56, Height = 36, Stretch = Stretch.Uniform };
        readonly StackPanel side = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 0, 0) };
        readonly Button close = new Button();
        int frame;
        bool hover;
        Point? downAt;
        bool dragged;
        Point? restore;            // where the cat was before it grew on hover
        PanelWindow panel;
        public Action ToggleTray;

        public CatWindow(Fetcher f, Dictionary<string, object> s, List<BitmapSource> frames)
        {
            fetcher = f; settings = s; this.frames = frames;
            Title = AppInfo.Name;
            WindowStyle = WindowStyle.None; AllowsTransparency = true; Background = Brushes.Transparent;
            Topmost = true; ShowInTaskbar = false; ResizeMode = ResizeMode.NoResize;
            SizeToContent = SizeToContent.WidthAndHeight;
            RenderOptions.SetBitmapScalingMode(cat, BitmapScalingMode.NearestNeighbor);

            // soft white pill: a black cat stays readable on dark wallpapers too
            StackPanel row = new StackPanel { Orientation = Orientation.Horizontal };
            row.Children.Add(cat);
            row.Children.Add(side);
            Border pill = new Border
            {
                Child = row, Padding = new Thickness(10, 6, 12, 6), CornerRadius = new CornerRadius(14),
                Background = Look.Hex("#D9FFFFFF"), Margin = new Thickness(6),
                Effect = new DropShadowEffect { BlurRadius = 10, ShadowDepth = 2, Opacity = 0.25 },
            };
            close.Content = Look.Text("×", 12, Look.Muted, FontWeights.Bold);
            close.Width = 18; close.Height = 18; close.Padding = new Thickness(0);
            close.Background = Brushes.White; close.BorderBrush = Look.Hex("#22000000");
            close.HorizontalAlignment = HorizontalAlignment.Right; close.VerticalAlignment = VerticalAlignment.Top;
            close.Visibility = Visibility.Collapsed; close.ToolTip = L.T("关闭浮标（退出程序）", "Close the cat (quit)"); close.Cursor = Cursors.Hand;
            close.Click += (a, b) => Application.Current.Shutdown();
            Grid root = new Grid();
            root.Children.Add(pill);
            root.Children.Add(close);
            Content = root;

            MouseEnter += (a, b) => SetHover(true);
            MouseLeave += (a, b) => { if (Mouse.LeftButton != MouseButtonState.Pressed) SetHover(false); };
            MouseLeftButtonDown += (a, b) => { downAt = b.GetPosition(this); dragged = false; };
            MouseMove += OnMove;
            MouseLeftButtonUp += (a, b) =>
            {
                if (!dragged && downAt != null && !(b.OriginalSource is Button) && !IsInside(b.OriginalSource as DependencyObject, close)) TogglePanel();
                downAt = null;
            };
            ContextMenu = BuildMenu();

            DispatcherTimer anim = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(280) };
            anim.Tick += (a, b) => { if (frames.Count > 0) { frame = (frame + 1) % frames.Count; cat.Source = frames[frame]; } };
            anim.Start();
            if (frames.Count > 0) cat.Source = frames[0];

            fetcher.Changed += Render;
            L.Changed += () => { ContextMenu = BuildMenu(); close.ToolTip = L.T("关闭浮标（退出程序）", "Close the cat (quit)"); Render(); };
            Loaded += (a, b) => { PlaceStart(); Render(); };
        }

        static bool IsInside(DependencyObject o, DependencyObject parent)
        {
            while (o != null) { if (o == parent) return true; o = VisualTreeHelper.GetParent(o); }
            return false;
        }

        public ContextMenu BuildMenu()
        {
            ContextMenu m = new ContextMenu();
            Add(m, L.T("显示 / 隐藏详情面板", "Show / hide details"), TogglePanel);
            Add(m, L.T("立即刷新", "Refresh now"), fetcher.Fetch);
            Add(m, L.T("放回右下角", "Move back to bottom right"), ResetPosition);
            Add(m, L.T("English", "中文"), L.Toggle);
            Add(m, L.T("隐藏浮标（托盘图标可再打开）", "Hide the cat (tray icon brings it back)"), () => { if (ToggleTray != null) ToggleTray(); });
            m.Items.Add(new Separator());
            Add(m, L.T("关闭浮标（退出）", "Close the cat (quit)"), () => Application.Current.Shutdown());
            return m;
        }

        static void Add(ContextMenu m, string text, Action act)
        {
            MenuItem i = new MenuItem { Header = text };
            i.Click += (a, b) => act();
            m.Items.Add(i);
        }

        void OnMove(object s, MouseEventArgs e)
        {
            if (downAt == null || e.LeftButton != MouseButtonState.Pressed) return;
            Vector d = e.GetPosition(this) - downAt.Value;
            if (Math.Abs(d.X) + Math.Abs(d.Y) < 4) return;
            dragged = true;
            restore = null;
            ClosePanel();
            try { DragMove(); } catch (InvalidOperationException) { }
            downAt = null;
            KeepOnScreen();
            SavePosition();
            SetHover(IsMouseOver);
        }

        void SetHover(bool h)
        {
            if (hover == h) return;
            hover = h;
            if (h) restore = new Point(Left, Top);
            Render();
            UpdateLayout();
            if (h) KeepOnScreen();
            else if (restore != null) { Left = restore.Value.X; Top = restore.Value.Y; restore = null; }
        }

        void Render()
        {
            side.Children.Clear();
            Usage u = fetcher.Usage;
            close.Visibility = hover ? Visibility.Visible : Visibility.Collapsed;
            if (hover)
            {
                side.Children.Add(Meter("5h", u != null && u.Rolling != null ? u.Rolling.Percent : (double?)null));
                side.Children.Add(Meter(L.T("周", "Wk"), u != null && u.Weekly != null ? u.Weekly.Percent : (double?)null));
                if (!Providers.UsesLogin(fetcher.Kind))   // Claude / Codex have no monthly limit
                    side.Children.Add(Meter(L.T("月", "Mo"), u != null && u.Monthly != null ? u.Monthly.Percent : (double?)null));
                return;
            }
            UsageWindow head = u == null ? null : u.Headline;
            int? days = Core.ResetsDays(head, DateTime.UtcNow);
            TextBlock d = null;
            if (days != null) d = Look.Text(L.T("剩" + days + "天", days + "d left"), 11, Look.DaysColor(days), FontWeights.SemiBold);
            else if (fetcher.Error != null || head != null) d = Look.Text(L.T("?天", "? d"), 11, Look.Muted, FontWeights.SemiBold);
            if (d != null) { d.HorizontalAlignment = HorizontalAlignment.Right; side.Children.Add(d); }
            TextBlock big;
            if (head != null) big = Look.Text((head.Percent >= 90 ? "⚠ " : "") + (int)head.Percent + "%", 14, Look.Level(head.Percent), FontWeights.Bold);
            else if (fetcher.Error != null) big = Look.Text("⚠", 14, Look.Hex("#E5484D"), FontWeights.Bold);
            else big = Look.Text("…", 14, Look.Muted, FontWeights.Bold);
            big.HorizontalAlignment = HorizontalAlignment.Right;
            side.Children.Add(big);
            ToolTip = fetcher.Error;
        }

        static FrameworkElement Meter(string label, double? p)
        {
            StackPanel r = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 1, 0, 1) };
            TextBlock l = Look.Text(label, 10, Look.Muted, FontWeights.Normal);
            l.Width = 18;
            r.Children.Add(l);
            FrameworkElement bar = Look.Bar(p, 44, 6);
            bar.VerticalAlignment = VerticalAlignment.Center;
            r.Children.Add(bar);
            r.Children.Add(p == null ? Look.Text(" ?", 10, Look.Muted, FontWeights.Normal)
                                     : Look.Text(" " + (int)p.Value + "%", 10, Look.Level(p.Value), FontWeights.Bold));
            return r;
        }

        // ----- position -----

        void PlaceStart()
        {
            double? x = Core.Dbl(settings, "x"), y = Core.Dbl(settings, "y");
            if (x != null && y != null && MostlyVisible(new Rect(x.Value, y.Value, ActualWidth, ActualHeight)))
            {
                Left = x.Value; Top = y.Value;
            }
            else ResetPosition();
        }

        public void ResetPosition()
        {
            restore = null;
            Rect wa = SystemParameters.WorkArea;
            // bottom right, just above the taskbar: top right would cover the close buttons of maximised windows
            Left = wa.Right - ActualWidth - 12;
            Top = wa.Bottom - ActualHeight - 12;
            settings.Remove("x"); settings.Remove("y");
            Core.SaveSettings(settings);
        }

        static bool MostlyVisible(Rect r)
        {
            foreach (Forms.Screen s in Forms.Screen.AllScreens)
            {
                Rect wa = new Rect(s.WorkingArea.X, s.WorkingArea.Y, s.WorkingArea.Width, s.WorkingArea.Height);
                wa.Intersect(r);
                if (!wa.IsEmpty && wa.Width * wa.Height >= r.Width * r.Height * 0.5) return true;
            }
            return false;
        }

        Rect ScreenArea()
        {
            Forms.Screen s = Forms.Screen.FromPoint(new System.Drawing.Point((int)(Left + 10), (int)(Top + 10)));
            // WPF units = pixels at 100% scale; convert the screen rect with the window's DPI
            PresentationSource src = PresentationSource.FromVisual(this);
            double sx = src != null ? src.CompositionTarget.TransformToDevice.M11 : 1;
            double sy = src != null ? src.CompositionTarget.TransformToDevice.M22 : 1;
            return new Rect(s.WorkingArea.X / sx, s.WorkingArea.Y / sy, s.WorkingArea.Width / sx, s.WorkingArea.Height / sy);
        }

        void KeepOnScreen()
        {
            Rect v = ScreenArea();
            if (Left + ActualWidth > v.Right) Left = v.Right - ActualWidth;
            if (Left < v.Left) Left = v.Left;
            if (Top + ActualHeight > v.Bottom) Top = v.Bottom - ActualHeight;
            if (Top < v.Top) Top = v.Top;
        }

        void SavePosition()
        {
            settings["x"] = Left; settings["y"] = Top;
            Core.SaveSettings(settings);
        }

        public void ScreensChanged()
        {
            if (!MostlyVisible(new Rect(Left, Top, ActualWidth, ActualHeight))) ResetPosition();
        }

        // ----- panel -----

        public void TogglePanel()
        {
            if (panel != null) { ClosePanel(); return; }
            panel = new PanelWindow(fetcher);
            panel.Closed += (a, b) => panel = null;
            panel.Show();
            panel.UpdateLayout();
            Rect v = ScreenArea();
            double x = Math.Min(Math.Max(Left, v.Left + 8), v.Right - panel.ActualWidth - 8);
            double y = Top + ActualHeight + 4;
            if (y + panel.ActualHeight > v.Bottom) y = Math.Max(v.Top, Top - panel.ActualHeight - 4);
            panel.Left = x; panel.Top = y;
            panel.Activate();
        }

        void ClosePanel() { if (panel != null) panel.Close(); }
    }

    // ================= the detail panel =================

    public class PanelWindow : Window
    {
        readonly Fetcher fetcher;
        readonly StackPanel body = new StackPanel();
        bool editing;
        ProviderKind editKind;
        TextBox nameBox, endpointBox, keyText;
        PasswordBox keyBox;

        public PanelWindow(Fetcher f)
        {
            fetcher = f;
            Title = AppInfo.Name;
            WindowStyle = WindowStyle.None; AllowsTransparency = true; Background = Brushes.Transparent;
            Topmost = true; ShowInTaskbar = false; ResizeMode = ResizeMode.NoResize;
            SizeToContent = SizeToContent.WidthAndHeight;
            FontFamily = Look.Font;
            Content = new Border
            {
                Child = body, Width = 270, Padding = new Thickness(14), Margin = new Thickness(12),
                CornerRadius = new CornerRadius(16), Background = Look.Hex("#FFFAF7F1"),
                BorderBrush = Look.Hex("#E7DFD1"), BorderThickness = new Thickness(1),
                Effect = new DropShadowEffect { BlurRadius = 16, ShadowDepth = 3, Opacity = 0.25 },
            };
            // drag the panel by its background
            MouseLeftButtonDown += (a, b) =>
            {
                if (b.OriginalSource is TextBox || b.OriginalSource is PasswordBox) return;
                try { DragMove(); } catch (InvalidOperationException) { }
            };
            KeyDown += (a, b) => { if (b.Key == Key.Escape) Close(); };
            fetcher.Changed += Render;
            Action relang = () => { editing = false; Render(); };
            L.Changed += relang;
            Closed += (a, b) => { fetcher.Changed -= Render; L.Changed -= relang; };
            Render();
        }

        void Render()
        {
            if (editing) return;   // don't wipe what the user is typing
            body.Children.Clear();
            body.Children.Add(Header());
            if (fetcher.Error != null) body.Children.Add(Banner(fetcher.Error, "#E5484D"));
            Usage u = fetcher.Usage;
            body.Children.Add(Card(L.T("5 小时窗口", "5-hour window"), u == null ? null : u.Rolling, false));
            body.Children.Add(Card(L.T("本周", "This week"), u == null ? null : u.Weekly, false));
            if (!Providers.UsesLogin(fetcher.Kind))   // Claude / Codex have no monthly limit
                body.Children.Add(Card(L.T("本月", "This month"), u == null ? null : u.Monthly, true));
            if (u != null && u.Monthly != null && u.Monthly.Percent >= 90) body.Children.Add(Banner(L.T("月额度将用尽，请留意重置时间", "Monthly allowance almost used up — check the reset time"), "#E5484D"));
            body.Children.Add(Footer());
        }

        FrameworkElement Header()
        {
            DockPanel h = new DockPanel { Margin = new Thickness(0, 0, 0, 8), LastChildFill = true };
            Ellipse dot = new Ellipse { Width = 8, Height = 8, Fill = fetcher.Error != null ? Look.Hex("#E5484D") : Look.Hex("#3FA86B"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 0, 0) };
            DockPanel.SetDock(dot, Dock.Right);
            h.Children.Add(dot);
            Button lang = SmallButton(L.T("EN", "中文"), L.T("Switch to English", "切换到中文"));
            lang.Click += (a, b) => L.Toggle();
            DockPanel.SetDock(lang, Dock.Right);
            h.Children.Add(lang);
            Button gear = SmallButton("⚙", L.T("设置：类型 / 名称 / key / 接口地址", "Settings: type / name / key / address"));
            gear.Click += (a, b) => StartEditing();
            DockPanel.SetDock(gear, Dock.Right);
            h.Children.Add(gear);
            TextBlock icon = Look.Text("🐱", 18, Look.Ink, FontWeights.Normal);
            icon.Margin = new Thickness(0, 0, 8, 0);
            DockPanel.SetDock(icon, Dock.Left);
            h.Children.Add(icon);
            StackPanel t = new StackPanel();
            t.Children.Add(Look.Text(fetcher.ProviderName, 14, Look.Ink, FontWeights.Bold));
            t.Children.Add(Look.Text(fetcher.Host + L.T(" · 每 60 秒刷新", " · every 60 s"), 10, Look.Muted, FontWeights.Normal));
            h.Children.Add(t);
            return h;
        }

        static Button SmallButton(string text, string tip)
        {
            return new Button
            {
                Content = text, ToolTip = tip, Padding = new Thickness(6, 0, 6, 0), Margin = new Thickness(4, 0, 0, 0),
                Background = Brushes.Transparent, BorderThickness = new Thickness(0), Cursor = Cursors.Hand,
                Foreground = Look.Muted, FontSize = 13, VerticalAlignment = VerticalAlignment.Center,
            };
        }

        static FrameworkElement Banner(string text, string color)
        {
            TextBlock t = Look.Text(text, 11, Look.Hex(color), FontWeights.SemiBold);
            t.TextWrapping = TextWrapping.Wrap;
            return new Border
            {
                Child = t, Padding = new Thickness(10, 6, 10, 6), Margin = new Thickness(0, 0, 0, 8),
                CornerRadius = new CornerRadius(10), Background = Look.Hex("#1FE5484D"),
            };
        }

        static FrameworkElement Card(string label, UsageWindow w, bool highlight)
        {
            StackPanel c = new StackPanel();
            DockPanel top = new DockPanel { LastChildFill = true };
            TextBlock pct = w == null ? Look.Text("?", 15, Look.Muted, FontWeights.Bold)
                                      : Look.Text((int)w.Percent + "%", 15, Look.Level(w.Percent), FontWeights.Bold);
            pct.FontFamily = new FontFamily("Consolas");
            DockPanel.SetDock(pct, Dock.Right);
            top.Children.Add(pct);
            TextBlock reset = Look.Text(Core.ResetsText(w, DateTime.UtcNow), 10, Look.Muted, FontWeights.Normal);
            reset.VerticalAlignment = VerticalAlignment.Center; reset.Margin = new Thickness(0, 0, 6, 0);
            DockPanel.SetDock(reset, Dock.Right);
            top.Children.Add(reset);
            top.Children.Add(Look.Text(label, 13, Look.Ink, FontWeights.SemiBold));
            c.Children.Add(top);
            FrameworkElement bar = Look.Bar(w == null ? (double?)null : w.Percent, 220, 8);
            bar.Margin = new Thickness(0, 6, 0, 0);
            c.Children.Add(bar);
            if (w != null && w.Detail.Length > 0)
            {
                TextBlock d = Look.Text(w.Detail, 10, Look.Muted, FontWeights.Normal);
                d.Margin = new Thickness(0, 4, 0, 0);
                c.Children.Add(d);
            }
            return new Border
            {
                Child = c, Padding = new Thickness(10), Margin = new Thickness(0, 0, 0, 8), CornerRadius = new CornerRadius(12),
                Background = Look.Hex("#0D000000"),
                BorderBrush = highlight && w != null ? Look.Level(w.Percent) : Brushes.Transparent,
                BorderThickness = new Thickness(highlight && w != null ? 1 : 0),
            };
        }

        FrameworkElement Footer()
        {
            StackPanel f = new StackPanel();
            f.Children.Add(Look.Text(L.T("更新于 ", "Updated ") + (fetcher.LastUpdated == null ? "-" : fetcher.LastUpdated.Value.ToString("HH:mm", CultureInfo.InvariantCulture)), 10, Look.Muted, FontWeights.Normal));
            DockPanel row = new DockPanel { Margin = new Thickness(0, 6, 0, 0) };
            Button quit = new Button { Content = L.T("退出", "Quit"), Background = Brushes.Transparent, BorderThickness = new Thickness(0), Foreground = Look.Muted, Cursor = Cursors.Hand };
            quit.Click += (a, b) => Application.Current.Shutdown();
            DockPanel.SetDock(quit, Dock.Right);
            row.Children.Add(quit);
            Button refresh = new Button { Content = L.T("立即刷新", "Refresh now"), Padding = new Thickness(10, 2, 10, 2), HorizontalAlignment = HorizontalAlignment.Left, Cursor = Cursors.Hand };
            refresh.Click += (a, b) => fetcher.Fetch();
            row.Children.Add(refresh);
            f.Children.Add(row);
            return f;
        }

        // ----- settings -----

        void StartEditing()
        {
            editing = true;
            editKind = fetcher.Kind;
            RenderSettings(fetcher.ProviderName, fetcher.Endpoint, Core.ReadKeyFile(Providers.KeyFile(fetcher.Kind)));
        }

        void RenderSettings(string name, string endpoint, string key)
        {
            body.Children.Clear();
            body.Children.Add(Look.Text(L.T("渠道设置", "Provider settings"), 13, Look.Ink, FontWeights.SemiBold));

            // provider type: two toggle buttons
            UniformGrid seg = new UniformGrid { Columns = 2, Margin = new Thickness(0, 8, 0, 4) };
            foreach (ProviderKind k in Providers.All)
            {
                ProviderKind kk = k;
                ToggleButton b = new ToggleButton { Content = Providers.Title(k), IsChecked = k == editKind, Padding = new Thickness(6, 3, 6, 3), Margin = new Thickness(0, 0, 4, 4), Cursor = Cursors.Hand };
                b.Click += (a, e) =>
                {
                    editKind = kk;
                    RenderSettings(fetcher.SavedName(kk), fetcher.SavedEndpoint(kk), Core.ReadKeyFile(Providers.KeyFile(kk)));
                };
                seg.Children.Add(b);
            }
            body.Children.Add(seg);

            nameBox = new TextBox { Text = name };
            body.Children.Add(Field(L.T("名称", "Name"), nameBox));

            if (Providers.UsesLogin(editKind))
            {
                bool claude = editKind == ProviderKind.Claude;
                Login l = claude ? Core.ClaudeLogin() : Core.CodexLogin();
                string tool = claude ? "claude" : "codex";
                string status = l == null
                    ? L.T("没找到登录：先在终端运行 " + tool + " 并登录", "No login found: run " + tool + " in a terminal and sign in")
                    : l.Expired
                        ? L.T("登录已过期：在终端运行一次 " + tool + " 即可刷新", "Login expired: run " + tool + " once in a terminal")
                        : L.T("已找到 " + (claude ? "Claude Code" : "Codex") + " 的登录，不用填 key", "Found the " + (claude ? "Claude Code" : "Codex") + " login; no key needed");
                TextBlock st = Look.Text(status, 11, l != null && !l.Expired ? Look.Hex("#3FA86B") : Look.Hex("#E5484D"), FontWeights.SemiBold);
                st.TextWrapping = TextWrapping.Wrap;
                st.Margin = new Thickness(0, 8, 0, 0);
                body.Children.Add(st);
                TextBlock how = Look.Text(L.T("用的是 " + tool + " 命令行自己的登录信息，只读取、不保存、不上传；本程序不会替你刷新登录。",
                    "Uses the " + tool + " CLI's own login: read only, never saved or uploaded; this app never refreshes it."), 10, Look.Muted, FontWeights.Normal);
                how.TextWrapping = TextWrapping.Wrap;
                body.Children.Add(how);
            }
            keyBox = new PasswordBox { Password = key };
            keyText = new TextBox { Text = key, Visibility = Visibility.Collapsed };
            Grid kg = new Grid();
            kg.Children.Add(keyBox);
            kg.Children.Add(keyText);
            CheckBox show = new CheckBox { Content = L.T("显示", "Show"), FontSize = 10, Margin = new Thickness(0, 3, 0, 0), Foreground = Look.Muted };
            show.Checked += (a, b) => { keyText.Text = keyBox.Password; keyBox.Visibility = Visibility.Collapsed; keyText.Visibility = Visibility.Visible; };
            show.Unchecked += (a, b) => { keyBox.Password = keyText.Text; keyText.Visibility = Visibility.Collapsed; keyBox.Visibility = Visibility.Visible; };
            StackPanel ks = new StackPanel();
            ks.Children.Add(kg);
            ks.Children.Add(show);
            bool cli = editKind == ProviderKind.CommandCode && Core.CommandCodeCliKey().Length > 0;
            if (!Providers.UsesLogin(editKind))
                body.Children.Add(Field(cli ? L.T("Key（留空 = 用 cmd login 的 key）", "Key (empty = use the cmd login key)") : L.T("Key（留空 = 不更换）", "Key (empty = keep current)"), ks));

            endpointBox = new TextBox { Text = endpoint };
            if (!Providers.UsesLogin(editKind))
                body.Children.Add(Field(editKind == ProviderKind.OpenCode ? L.T("用量接口", "Usage endpoint") : L.T("API 地址（一般不用改）", "API address (usually leave as is)"), endpointBox));
            if (editKind == ProviderKind.CommandCode)
            {
                TextBlock note = Look.Text(L.T("月度额度按套餐估算（Go / GOAT / Pro / Max / Teams）", "Monthly allowance is estimated from your plan (Go / GOAT / Pro / Max / Teams)"), 10, Look.Muted, FontWeights.Normal);
                note.TextWrapping = TextWrapping.Wrap;
                body.Children.Add(note);
            }

            DockPanel row = new DockPanel { Margin = new Thickness(0, 10, 0, 0) };
            Button save = new Button { Content = L.T("保存", "Save"), Padding = new Thickness(12, 2, 12, 2), IsDefault = true, Cursor = Cursors.Hand, Background = Look.Hex("#E8842C"), Foreground = Brushes.White, BorderThickness = new Thickness(0) };
            save.Click += (a, b) =>
            {
                string k = keyText.Visibility == Visibility.Visible ? keyText.Text : keyBox.Password;
                string err = fetcher.Save(editKind, nameBox.Text, endpointBox.Text, k);
                if (err != null) { MessageBox.Show(this, err, AppInfo.Name); return; }
                editing = false;
                Render();
            };
            DockPanel.SetDock(save, Dock.Right);
            row.Children.Add(save);
            Button cancel = new Button { Content = L.T("取消", "Cancel"), Margin = new Thickness(0, 0, 6, 0), Background = Brushes.Transparent, BorderThickness = new Thickness(0), Cursor = Cursors.Hand };
            cancel.Click += (a, b) => { editing = false; Render(); };
            DockPanel.SetDock(cancel, Dock.Right);
            row.Children.Add(cancel);
            Button reset = new Button { Content = L.T("恢复默认", "Reset to default"), HorizontalAlignment = HorizontalAlignment.Left, Background = Brushes.Transparent, BorderThickness = new Thickness(0), Foreground = Look.Muted, Cursor = Cursors.Hand };
            reset.Click += (a, b) => { editing = false; fetcher.Kind = editKind; fetcher.Reset(); Render(); };
            row.Children.Add(reset);
            body.Children.Add(row);
        }

        static FrameworkElement Field(string title, FrameworkElement input)
        {
            StackPanel s = new StackPanel { Margin = new Thickness(0, 6, 0, 0) };
            s.Children.Add(Look.Text(title, 10, Look.Muted, FontWeights.Normal));
            input.Margin = new Thickness(0, 2, 0, 0);
            s.Children.Add(input);
            return s;
        }
    }

    // ================= start =================

    public static class Program
    {
        [STAThread]
        public static int Main(string[] args)
        {
            ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072;   // TLS 1.2
            bool first;
            using (System.Threading.Mutex m = new System.Threading.Mutex(true, "OpenCodeCat.single", out first))
            {
                if (!first) return 0;   // already running
                Application app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
                Dictionary<string, object> settings = Core.LoadSettings();
                string lang = Core.Str(settings, "lang", System.Globalization.CultureInfo.CurrentUICulture.Name.StartsWith("zh") ? "zh" : "en");
                L.En = lang == "en";
                Fetcher fetcher = new Fetcher(settings);
                CatWindow cat = new CatWindow(fetcher, settings, LoadFrames());

                Forms.NotifyIcon tray = new Forms.NotifyIcon { Text = AppInfo.Name, Visible = true };
                using (Stream s = typeof(Program).Assembly.GetManifestResourceStream("OpenCodeCat.app.ico"))
                    if (s != null) tray.Icon = new System.Drawing.Icon(s);
                Action toggle = () => { if (cat.IsVisible) cat.Hide(); else { cat.Show(); cat.Activate(); } };
                cat.ToggleTray = toggle;
                tray.MouseClick += (a, b) => { if (b.Button == Forms.MouseButtons.Left) toggle(); };
                Action buildTray = () =>
                {
                    Forms.ContextMenuStrip menu = new Forms.ContextMenuStrip();
                    menu.Items.Add(L.T("显示 / 隐藏小猫", "Show / hide the cat"), null, (a, b) => toggle());
                    menu.Items.Add(L.T("详情面板", "Details"), null, (a, b) => { if (!cat.IsVisible) cat.Show(); cat.TogglePanel(); });
                    menu.Items.Add(L.T("立即刷新", "Refresh now"), null, (a, b) => fetcher.Fetch());
                    menu.Items.Add(L.T("放回右下角", "Move back to bottom right"), null, (a, b) => { cat.Show(); cat.ResetPosition(); });
                    menu.Items.Add(L.T("English", "中文"), null, (a, b) => L.Toggle());
                    menu.Items.Add(new Forms.ToolStripSeparator());
                    menu.Items.Add(L.T("退出", "Quit"), null, (a, b) => app.Shutdown());
                    tray.ContextMenuStrip = menu;
                };
                buildTray();
                L.Changed += () => { settings["lang"] = L.En ? "en" : "zh"; Core.SaveSettings(settings); buildTray(); };
                app.Exit += (a, b) => { tray.Visible = false; tray.Dispose(); };
                Microsoft.Win32.SystemEvents.DisplaySettingsChanged += (a, b) => cat.Dispatcher.BeginInvoke(new Action(cat.ScreensChanged));

                DispatcherTimer timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(60) };
                timer.Tick += (a, b) => fetcher.Fetch();
                timer.Start();
                cat.Show();
                fetcher.Fetch();
                app.Run();
            }
            return 0;
        }

        static List<BitmapSource> LoadFrames()
        {
            List<BitmapSource> l = new List<BitmapSource>();
            for (int i = 0; i < 5; i++)
            {
                Stream s = typeof(Program).Assembly.GetManifestResourceStream("OpenCodeCat.frame" + i + ".png");
                if (s == null) continue;
                BitmapImage b = new BitmapImage();
                b.BeginInit(); b.StreamSource = s; b.CacheOption = BitmapCacheOption.OnLoad; b.EndInit(); b.Freeze();
                l.Add(b);
            }
            return l;
        }
    }
}
