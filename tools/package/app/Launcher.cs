// Pacific Together installer. C# 5 (the .NET Framework csc every Windows has), WinForms, no dependencies.
// Install logic stays in install.ps1; this app only drives it and shows the bundled texts. A release is a zip: this exe next to
// install.ps1, the docs and game/. No embedded payload: Defender flagged the 0.9.0 exe that unpacked DLLs (Wacatac.C!ml).
// Test flag: --shot <png> renders the window to a PNG and exits.
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

[assembly: System.Reflection.AssemblyTitle("Pacific Together installer")]
[assembly: System.Reflection.AssemblyProduct("Pacific Together")]
[assembly: System.Reflection.AssemblyDescription("Installs the Pacific Together co-op mod for Pacific Drive")]
[assembly: System.Reflection.AssemblyVersion("0.9.4.1")]

static class Pal
{
    public static readonly Color Bg = Color.FromArgb(0x12, 0x17, 0x1A), Panel = Color.FromArgb(0x1A, 0x21, 0x25),
        Edge = Color.FromArgb(0x35, 0x42, 0x46), Text = Color.FromArgb(0xE2, 0xDD, 0xCC), Dim = Color.FromArgb(0x95, 0xA3, 0xA0),
        Teal = Color.FromArgb(0x5C, 0xB5, 0xAC), Amber = Color.FromArgb(0xE6, 0xAE, 0x3E), Rust = Color.FromArgb(0xD0, 0x6A, 0x45);
}

static class UI
{
    public static float Px = 1f;     // device pixels per 96-dpi pixel, times the test scale
    public static float Pt = 1f;     // test scale for font sizes (the OS scales points by itself)
    public static int S(int v) { return (int)Math.Round(v * Px); }
    public static Font Head(float pt, bool bold) { return Make("Bahnschrift SemiBold", "Segoe UI Semibold", pt, bold ? FontStyle.Bold : FontStyle.Regular); }
    public static Font Body(float pt) { return Make("Segoe UI", "Arial", pt, FontStyle.Regular); }
    public static Font Mono(float pt) { return Make("Consolas", "Courier New", pt, FontStyle.Regular); }
    static Font Make(string a, string b, float pt, FontStyle st)
    {
        var f = new Font(a, pt * Pt, st);
        return f.Name.Equals(a, StringComparison.OrdinalIgnoreCase) ? f : new Font(b, pt * Pt, st);
    }
}

enum Kind { Normal, Primary, Danger }

class PtButton : Button
{
    public Kind K = Kind.Normal;

    bool hover, down;
    public PtButton(string text, Kind k)
    {
        K = k; Text = text; FlatStyle = FlatStyle.Flat; UseMnemonic = true;
        Font = UI.Head(10f, false);
        SetStyle(ControlStyles.Selectable | ControlStyles.UserPaint, true);
        MouseEnter += delegate { hover = true; Invalidate(); };
        MouseLeave += delegate { hover = false; down = false; Invalidate(); };
        MouseDown += delegate { down = true; Invalidate(); };
        MouseUp += delegate { down = false; Invalidate(); };
        GotFocus += delegate { Invalidate(); };
        LostFocus += delegate { Invalidate(); };
        Cursor = Cursors.Hand; AccessibleRole = AccessibleRole.PushButton;
    }
    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics; var r = new Rectangle(0, 0, Width - 1, Height - 1);
        Color fill = Pal.Bg, fg = Pal.Text, border = Pal.Edge;
        if (K == Kind.Primary) { fill = down ? Color.FromArgb(0xB8, 0x86, 0x28) : hover ? Color.FromArgb(0xF2, 0xBD, 0x58) : Pal.Amber; fg = Color.FromArgb(0x1B, 0x14, 0x06); border = fill; }
        else if (K == Kind.Danger) { fg = Pal.Rust; border = Pal.Rust; if (hover) fill = Color.FromArgb(0x2A, 0x1C, 0x18); }

        else if (hover) { fill = Pal.Panel; border = Pal.Dim; }
        if (!Enabled) { fg = Color.FromArgb(0x5E, 0x69, 0x68); border = Pal.Edge; if (K == Kind.Primary) fill = Pal.Panel; }
        using (var b = new SolidBrush(fill)) g.FillRectangle(b, 0, 0, Width, Height);
        using (var p = new Pen(border)) g.DrawRectangle(p, r);

        var flags = TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | (ShowKeyboardCues ? 0 : TextFormatFlags.HidePrefix);
        TextRenderer.DrawText(g, Text, Font, new Rectangle(0, 0, Width, Height), fg, flags);
        if (Focused && ShowFocusCues) using (var p = new Pen(Pal.Teal, Math.Max(2, UI.S(2)))) g.DrawRectangle(p, UI.S(2), UI.S(2), Width - 1 - UI.S(4), Height - 1 - UI.S(4));
    }
}

class Header : Control
{
    public string Version = "";
    public Header() { SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true); }
    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics; g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        using (var b = new SolidBrush(Pal.Panel)) g.FillRectangle(b, ClientRectangle);
        int pad = UI.S(24);
        using (var f = UI.Head(24f, false))
            TextRenderer.DrawText(g, "PACIFIC TOGETHER", f, new Point(pad, UI.S(10)), Pal.Text, TextFormatFlags.NoPadding);
        using (var f = UI.Body(9f))
            TextRenderer.DrawText(g, "MOD INSTALLER FOR PACIFIC DRIVE", f, new Point(pad + UI.S(2), UI.S(52)), Pal.Teal, TextFormatFlags.NoPadding);
        using (var f = UI.Mono(9.5f))
        {
            var sz = TextRenderer.MeasureText(g, Version, f);
            var box = new Rectangle(Width - pad - sz.Width - UI.S(16), UI.S(22), sz.Width + UI.S(16), sz.Height + UI.S(8));
            using (var p = new Pen(Pal.Amber, Math.Max(1, UI.S(1)))) g.DrawRectangle(p, box);
            TextRenderer.DrawText(g, Version, f, new Point(box.X + UI.S(8), box.Y + UI.S(4)), Pal.Amber, TextFormatFlags.NoPadding);
        }
        // the road's centre line: dashed amber, the one thing on the screen that is pure Pacific Northwest back road
        using (var p = new Pen(Pal.Amber, Math.Max(2, UI.S(3))) { DashPattern = new float[] { 5f, 3f } })
            g.DrawLine(p, 0, Height - UI.S(4), Width, Height - UI.S(4));
    }
}

class App : Form
{
    static readonly string BaseDir = AppDomain.CurrentDomain.BaseDirectory;
    static readonly string Script = Path.Combine(BaseDir, "install.ps1");
    static readonly string Settings = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
        @"PacificTogether\launcher.txt");
    const string GameBinary = @"PenDriverPro\Binaries\Win64";

    readonly TextBox folder, output;
    readonly Label state;
    readonly PtButton browse, install, uninstall;
    bool busy;

    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int v, int size);

    public App()
    {
        Text = "Pacific Together Installer";
        BackColor = Pal.Bg;
        ForeColor = Pal.Text;
        Font = UI.Body(10f);
        AutoScaleMode = AutoScaleMode.None;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(UI.S(690), UI.S(380));
        MinimumSize = new Size(UI.S(540), UI.S(375));

        var header = new Header { Dock = DockStyle.Top, Height = UI.S(86), Version = BundledVersion() };
        var body = new TableLayoutPanel {
            ColumnCount = 1, RowCount = 5, Dock = DockStyle.Fill,
            Padding = new Padding(UI.S(24), UI.S(18), UI.S(24), UI.S(20))
        };
        body.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        body.RowStyles.Add(new RowStyle(SizeType.Absolute, UI.S(24)));
        body.RowStyles.Add(new RowStyle(SizeType.Absolute, UI.S(36)));
        body.RowStyles.Add(new RowStyle(SizeType.Absolute, UI.S(33)));
        body.RowStyles.Add(new RowStyle(SizeType.Absolute, UI.S(51)));
        body.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        var caption = new Label { Text = "&Pacific Drive folder", AutoSize = true, Font = UI.Head(10f, false) };
        body.Controls.Add(caption, 0, 0);

        var path = new TableLayoutPanel { ColumnCount = 2, RowCount = 1, Dock = DockStyle.Fill, Margin = new Padding(0) };
        path.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        path.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, UI.S(108)));
        folder = new TextBox {
            Dock = DockStyle.Fill, BorderStyle = BorderStyle.FixedSingle, BackColor = Pal.Panel,
            ForeColor = Pal.Text, Font = UI.Body(11f), Margin = new Padding(0, UI.S(3), UI.S(10), 0),
            AccessibleName = "Pacific Drive folder"
        };
        browse = new PtButton("&Browse…", Kind.Normal) { Dock = DockStyle.Fill, Margin = new Padding(0, 0, 0, UI.S(3)) };
        browse.Click += delegate {
            using (var dialog = new FolderBrowserDialog { Description = "Select the Pacific Drive folder",
                SelectedPath = Directory.Exists(folder.Text.Trim()) ? folder.Text.Trim() : "",
                ShowNewFolderButton = false })
                if (dialog.ShowDialog(this) == DialogResult.OK) folder.Text = dialog.SelectedPath;
        };
        path.Controls.Add(folder, 0, 0);
        path.Controls.Add(browse, 1, 0);
        body.Controls.Add(path, 0, 1);

        state = new Label { Dock = DockStyle.Fill, ForeColor = Pal.Dim, AutoEllipsis = true, TextAlign = ContentAlignment.MiddleLeft };
        body.Controls.Add(state, 0, 2);

        var actions = new FlowLayoutPanel { Dock = DockStyle.Fill, Margin = new Padding(0), WrapContents = false };
        install = new PtButton("&Install", Kind.Primary) { Size = new Size(UI.S(142), UI.S(39)), Margin = new Padding(0, 0, UI.S(10), 0) };
        uninstall = new PtButton("&Uninstall", Kind.Danger) { Size = new Size(UI.S(116), UI.S(39)), Margin = new Padding(0) };
        actions.Controls.AddRange(new Control[] { install, uninstall });
        body.Controls.Add(actions, 0, 3);

        output = new TextBox {
            Dock = DockStyle.Fill, Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical,
            BackColor = Pal.Panel, ForeColor = Pal.Dim, BorderStyle = BorderStyle.None, Font = UI.Mono(9.5f),
            Margin = new Padding(0), AccessibleName = "Installer output"
        };
        body.Controls.Add(output, 0, 4);
        Controls.Add(body);
        Controls.Add(header);

        folder.Text = LoadFolder();
        folder.TextChanged += delegate { RefreshState(); };
        install.Click += delegate { Execute(false); };
        uninstall.Click += delegate
        {
            if (MessageBox.Show(this, "Remove Pacific Together from this folder? Saves and other mods will be kept.",
                Text, MessageBoxButtons.OKCancel, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) == DialogResult.OK)
                Execute(true);
        };
        FormClosing += delegate (object sender, FormClosingEventArgs e) { if (busy) e.Cancel = true; };
        Load += delegate { int v = 1; try { DwmSetWindowAttribute(Handle, 20, ref v, 4); } catch { } };
        RefreshState();
    }

    static string Stamp(string bin)
    {
        try { return File.ReadAllText(Path.Combine(bin, @"ue4ss\Mods\PacificTogether\version.txt")).Trim(); }
        catch (IOException) { return ""; }
        catch (UnauthorizedAccessException) { return ""; }
    }

    static string BundledVersion()
    {
        var stamp = Stamp(Path.Combine(BaseDir, "game"));
        var version = Regex.Match(stamp, @"^PacificTogether-([\d.]+)");
        return version.Success ? "v" + version.Groups[1].Value : "";
    }

    string GameRoot()
    {
        try
        {
            var text = folder.Text.Trim();
            if (text.Length == 0) return null;
            var root = Path.GetFullPath(text);
            return File.Exists(Path.Combine(root, GameBinary, "PenDriverPro-Win64-Shipping.exe")) ? root : null;
        }
        catch (ArgumentException) { return null; }
        catch (NotSupportedException) { return null; }
        catch (PathTooLongException) { return null; }
    }

    void RefreshState()
    {
        var root = GameRoot();
        folder.ReadOnly = busy;
        browse.Enabled = !busy;
        install.Enabled = !busy && root != null;
        uninstall.Enabled = false;
        state.ForeColor = root == null ? Pal.Dim : Pal.Teal;
        if (root == null)
        {
            state.Text = "Choose the game folder containing PenDriverPro.";
            return;
        }

        var bin = Path.Combine(root, GameBinary);
        var paks = Path.Combine(root, @"PenDriverPro\Content\Paks\~mods");
        bool lua = Directory.Exists(Path.Combine(bin, @"ue4ss\Mods\PacificTogether"));
        bool native = Directory.Exists(Path.Combine(bin, @"ue4ss\Mods\PacificTogetherNative"));
        bool cabin = File.Exists(Path.Combine(paks, "PT_Coop_P.pak"));
        bool menu = File.Exists(Path.Combine(paks, "PT_Multiplayer_P.pak"));
        bool installed = lua && native && cabin && menu;
        bool present = lua || native || cabin || menu;
        uninstall.Enabled = !busy && present;
        var stamp = Stamp(bin);
        state.Text = busy ? "Applying changes…" : installed
            ? "Installed" + (stamp.Length != 0 ? "  ·  " + stamp : "")
            : present ? "Partial installation. Install to repair." : "Pacific Drive found. Mod not installed.";
    }

    static string LoadFolder()
    {
        try
        {
            var previous = File.ReadLines(Settings).FirstOrDefault();
            if (!string.IsNullOrWhiteSpace(previous)) return previous;
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        if (!File.Exists(Script)) return "";
        var text = new StringBuilder();
        try { if (Run("-Find", line => text.AppendLine(line)) == 0) return text.ToString().Trim(); }
        catch (Exception) { }
        return "";
    }

    static string QuotePath(string path)
    {
        int slashCount = path.Length - path.TrimEnd('\\').Length;
        return "\"" + path + new string('\\', slashCount) + "\"";
    }

    static int Run(string args, Action<string> line)
    {
        var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File " + QuotePath(Script) + " " + args) {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8, WorkingDirectory = BaseDir
        };
        using (var process = Process.Start(psi))
        {
            DataReceivedEventHandler receive = (s, e) => { if (e.Data != null) line(e.Data); };
            process.OutputDataReceived += receive;
            process.ErrorDataReceived += receive;
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();
            process.WaitForExit();
            return process.ExitCode;
        }
    }

    void Log(string text)
    {
        if (output.InvokeRequired) { output.BeginInvoke(new Action<string>(Log), text); return; }
        output.AppendText(text + Environment.NewLine);
    }

    void Execute(bool remove)
    {
        var root = GameRoot();
        if (busy || root == null) return;
        output.Clear();
        if (!File.Exists(Script))
        {
            Log("Extract the entire archive and run PacificTogether.exe from the extracted folder.");
            return;
        }
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(Settings));
            File.WriteAllText(Settings, root);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        busy = true;
        UseWaitCursor = true;
        RefreshState();
        ThreadPool.QueueUserWorkItem(delegate
        {
            int code = 1;
            try { code = Run("-GameDir " + QuotePath(root) + (remove ? " -Uninstall" : ""), Log); }
            catch (Exception ex) { Log("ERROR: " + ex.Message); }
            BeginInvoke(new Action(delegate
            {
                busy = false;
                UseWaitCursor = false;
                RefreshState();
                if (code != 0) Log("The operation stopped. See the details above.");
            }));
        });
    }

    [STAThread]
    static void Main(string[] args)
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        using (var graphics = Graphics.FromHwnd(IntPtr.Zero)) UI.Px = graphics.DpiX / 96f;
        var form = new App();
        if (args.Length == 2 && args[0] == "--shot")
            form.Shown += delegate
            {
                using (var bitmap = new Bitmap(form.Width, form.Height))
                {
                    form.DrawToBitmap(bitmap, new Rectangle(Point.Empty, form.Size));
                    bitmap.Save(args[1], System.Drawing.Imaging.ImageFormat.Png);
                }
                form.Close();
            };
        Application.Run(form);
    }
}
