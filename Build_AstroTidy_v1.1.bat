<# :
@echo off
title "Building AstroTidy v1.1 (.exe)..."
echo Compiling native Windows executable...
powershell -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Expression ([System.IO.File]::ReadAllText('%~f0'))"
exit /b
#>

$AppDir = Join-Path -Path $PWD.Path -ChildPath "AstroTidy"
if (-not (Test-Path -LiteralPath $AppDir)) { New-Item -ItemType Directory -Path $AppDir | Out-Null }
$CsPath  = Join-Path $AppDir "Program.cs"
$ExePath = Join-Path $AppDir "AstroTidy.exe"
$IcoPath = Join-Path $AppDir "astrotidy.ico"

$CSharpCode = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Net;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.VisualBasic.FileIO;

namespace AstroFITSOrganizer
{
    public enum OpType { MoveFile, CopyFile, RecycleBinFolder }
    public class FileOpRecord { public OpType Type { get; set; } public string SourcePath { get; set; } public string DestPath { get; set; } }
    public class BatchTransaction { public string Description { get; set; } public List<FileOpRecord> Ops { get; set; } public BatchTransaction() { Ops = new List<FileOpRecord>(); } }
    public class UndoRedoManager {
        private readonly Stack<BatchTransaction> _undo = new Stack<BatchTransaction>(), _redo = new Stack<BatchTransaction>();
        public bool CanUndo { get { return _undo.Count > 0; } }
        public bool CanRedo { get { return _redo.Count > 0; } }
        public void Record(BatchTransaction tx) { if (tx != null && tx.Ops.Count > 0) { _undo.Push(tx); _redo.Clear(); } }
        private static void RestoreFromRecycleBin(string folderName) {
            try {
                Type shellType = Type.GetTypeFromProgID("Shell.Application");
                dynamic shell = Activator.CreateInstance(shellType);
                dynamic bin = shell.NameSpace(10);
                foreach (dynamic item in bin.Items()) {
                    if (string.Equals((string)item.Name, folderName, StringComparison.OrdinalIgnoreCase)) {
                        item.InvokeVerb("undelete");
                        break;
                    }
                }
            } catch { }
        }
        public string Undo() {
            if (!CanUndo) return "Nothing to undo.";
            var tx = _undo.Pop();
            for (int i = tx.Ops.Count - 1; i >= 0; i--) {
                var op = tx.Ops[i];
                try {
                    if (op.Type == OpType.MoveFile && File.Exists(op.DestPath)) { Directory.CreateDirectory(Path.GetDirectoryName(op.SourcePath)); File.Move(op.DestPath, op.SourcePath); }
                    else if (op.Type == OpType.CopyFile && File.Exists(op.DestPath)) File.Delete(op.DestPath);
                    else if (op.Type == OpType.RecycleBinFolder) { RestoreFromRecycleBin(Path.GetFileName(op.SourcePath)); System.Threading.Thread.Sleep(250); }
                } catch { }
            }
            _redo.Push(tx); return "Undid: " + tx.Description;
        }
        public string Redo() {
            if (!CanRedo) return "Nothing to redo.";
            var tx = _redo.Pop();
            foreach (var op in tx.Ops) {
                try {
                    if (op.Type == OpType.MoveFile && File.Exists(op.SourcePath)) { Directory.CreateDirectory(Path.GetDirectoryName(op.DestPath)); File.Move(op.SourcePath, op.DestPath); }
                    else if (op.Type == OpType.CopyFile && File.Exists(op.SourcePath)) { Directory.CreateDirectory(Path.GetDirectoryName(op.DestPath)); File.Copy(op.SourcePath, op.DestPath, true); }
                    else if (op.Type == OpType.RecycleBinFolder && Directory.Exists(op.SourcePath)) { FileSystem.DeleteDirectory(op.SourcePath, UIOption.OnlyErrorDialogs, RecycleOption.SendToRecycleBin); }
                } catch { }
            }
            _undo.Push(tx); return "Redid: " + tx.Description;
        }
    }
    public class AppSettings
    {
        public bool CopyLights { get; set; }
        public bool Recurse { get; set; }
        public List<bool> CopyDarksList { get; set; }
        public bool CopyFlats { get; set; }
        public bool CopyBiases { get; set; }
        public bool AutoMatchCal { get; set; }
        public bool AutoCalEnabled { get; set; }
        public bool AutoCalShowPopup { get; set; }
        public double AutoCalRotTol { get; set; }
        public int AutoCalMaxDays { get; set; }
        public double AutoCalTempTol { get; set; }
        public double AutoCalExpTolPct { get; set; }
        public bool DryRun { get; set; } public bool DarkMode { get; set; } public bool UseSirilNew { get; set; } public bool UseSirilArchive { get; set; } public bool ArchiveDryRun { get; set; } public int ActiveTabIndex { get; set; } public int WinWidth { get; set; } public int WinHeight { get; set; }
        public string DefaultBase { get; set; }
        public string ArchiveRoot { get; set; }
        public double RotationTolerance { get; set; } public double DarkTempTol { get; set; }
        public int DateWindowDays { get; set; }
        public int GroupingModeIndex { get; set; }
        public bool FlattenPI { get; set; }
        public bool PruneEmptyFolders { get; set; }
        public bool EnableGlobalDelete { get; set; } public bool ExportAstroBinCsv { get; set; } public Dictionary<string, string> AstroBinFilterIds { get; set; }
        public string IgnoreFolders { get; set; }

        public AppSettings()
        {
            CopyLights = false; Recurse = true; CopyDarksList = new List<bool> { true };
            CopyFlats = true; CopyBiases = true; AutoMatchCal = true; DryRun = false;
            DefaultBase = ""; ArchiveRoot = ""; RotationTolerance = 0.5; DarkTempTol = 1.5; DateWindowDays = 3; AutoCalEnabled = false; AutoCalShowPopup = true; AutoCalRotTol = 1.0; AutoCalMaxDays = 30; AutoCalTempTol = 1.5; AutoCalExpTolPct = 0.0;
            GroupingModeIndex = 0; FlattenPI = true; PruneEmptyFolders = true; EnableGlobalDelete = false; AstroBinFilterIds = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            IgnoreFolders = "Biases, Darks, Flats, Masters, Folder Groups for PI, Folder Groups For Siril";
        }
    }    public class AstroMetadata
    {
        public string ObjectName { get; set; }
        public string Filter { get; set; }
        public string Exposure { get; set; }
        public string ImageType { get; set; }
        public DateTime? DateObs { get; set; }
        public double? RotationAngle { get; set; }
        public bool IsMaster { get; set; }
        public string MasterSoftware { get; set; } public double? SensorTemp { get; set; } public int? Gain { get; set; } public int Binning { get; set; }
    }

    public class ScannedFileItem
    {
        public string FullPath { get; set; }
        public long SizeBytes { get; set; }
        public AstroMetadata Meta { get; set; }
        public string Category { get; set; }
        public bool IsDuplicate { get; set; }
    }

    public class TargetAuditRow
    {
        public bool Include { get; set; }
        public string TargetFolder { get; set; }
        public string FullPath { get; set; }
        public string FlatGroup { get; set; }
        public string DateRange { get; set; }
        public string RotationSummary { get; set; }
        public string LightsSummary { get; set; }
        public string FlatsStatus { get; set; }
        public string DarksStatus { get; set; }
        public string BiasStatus { get; set; }
        public bool CanDeleteFlats { get; set; }
        public bool CanDeleteDarks { get; set; }
        public bool CanDeleteBiases { get; set; }
        public bool DeleteMatchedRawCal { get; set; }
        public string ReclaimableDisplay { get; set; }
        public string ActionPlan { get; set; }
        public DateTime? MinDate { get; set; }
        public DateTime? MaxDate { get; set; }
        public double? MedianAngle { get; set; }
        public long TotalSizeBytes { get; set; }
        public long DuplicateBytes { get; set; }
        public long ReclaimableRawCalBytes { get; set; }
        public long IntermediateXisfBytes { get; set; }
        public bool HasPIFolder { get; set; }
        public List<ScannedFileItem> Files { get; set; }
        public TargetAuditRow() { Include = true; Files = new List<ScannedFileItem>(); }
    }

    public class DarkSetRow
    {
        public Button SelectButton { get; set; }
        public Label CountLabel { get; set; }
        public CheckBox CopyCheckBox { get; set; }
        public Button RemoveButton { get; set; }
        public string[] Files { get; set; }
        public DarkSetRow() { Files = new string[0]; }
    }

    public class MainForm : Form
    {
    private const string CurrentAppVersion = "1.1.0";
    private const string VersionCheckUrl = "https://" + "raw." + "githubusercontent.com" + "/Shady-Hill-AP/Astro-Tidy/main/version.json";

    private class RemoteVersionInfo {
        public string version { get; set; }
        public string url { get; set; }
        public string notes { get; set; }
    }
        [DllImport("shell32.dll", CharSet = CharSet.Auto)]
        private static extern int ExtractIconEx(string file, int index, out IntPtr large, out IntPtr small, int nIcons);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
        private static extern IntPtr CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileTime(IntPtr hFile, IntPtr lpCreationTime, IntPtr lpLastAccessTime, ref long lpLastWriteTime);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        private static void ForceFolderTimestamp(string path, DateTime dt) {
            try { Directory.SetLastWriteTime(path, dt); return; } catch { }
            IntPtr h = CreateFile(path, 0x0100, 0x07, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
            if (h != IntPtr.Zero && h != new IntPtr(-1)) {
                long ft = dt.ToFileTime();
                SetFileTime(h, IntPtr.Zero, IntPtr.Zero, ref ft);
                CloseHandle(h);
            }
        }

        [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);
        private bool _darkMode = false;

        private void ApplyTheme() {
            Color bgForm = _darkMode ? Color.FromArgb(16, 7, 7) : SystemColors.Control;
            Color bgBox  = _darkMode ? Color.FromArgb(24, 10, 10) : SystemColors.Control;
            Color bgIn   = _darkMode ? Color.FromArgb(34, 14, 14) : SystemColors.Window;
            Color bgBtn  = _darkMode ? Color.FromArgb(52, 18, 18) : SystemColors.Control;
            Color fgMain = _darkMode ? Color.FromArgb(232, 88, 88) : SystemColors.ControlText;
            BackColor = bgForm; ForeColor = fgMain;
            if (btnDarkMode != null) btnDarkMode.Text = _darkMode ? "Day Mode" : "Night Mode";
            try { int u = _darkMode ? 1 : 0; DwmSetWindowAttribute(Handle, 20, ref u, 4); } catch { }
            Action<Control> walk = null;
            walk = parent => {
                foreach (Control c in parent.Controls) {
                    if (c is PictureBox) continue;
                    if (c is TabPage || c is GroupBox) { c.BackColor = bgBox; c.ForeColor = fgMain; }
                    else if (c is TextBox || c is ComboBox || c is NumericUpDown) { c.BackColor = bgIn; c.ForeColor = fgMain; }
                    else if (c is Button && c != btnRun && c != btnScanArchive && c != btnExecuteArchive) { c.BackColor = bgBtn; c.ForeColor = fgMain; }
                    else if (c is Label && c != lblStorageSummary && c != lblQueueSummary) { c.ForeColor = fgMain; }
                    else if (c is CheckBox || c is RadioButton) { c.BackColor = bgBox; c.ForeColor = fgMain; }
                    if (c.HasChildren) walk(c);
                }
            };
            walk(this);
        }

        protected override bool ProcessCmdKey(ref Message msg, Keys keyData) {
            if (keyData == Keys.F1) { ShowUserGuide(tabMain.SelectedIndex == 0 ? "tab1" : "tab2"); return true; }
            if (keyData == (Keys.Control | Keys.Z)) { var m = tabMain.SelectedIndex == 0 ? _newUndoMgr : _archUndoMgr; if (m.CanUndo) { Log(tabMain.SelectedIndex == 0 ? txtLog : txtArchiveLog, m.Undo()); RefreshArrowButtons(); } return true; }
            if (keyData == (Keys.Control | Keys.Y)) { var m = tabMain.SelectedIndex == 0 ? _newUndoMgr : _archUndoMgr; if (m.CanRedo) { Log(tabMain.SelectedIndex == 0 ? txtLog : txtArchiveLog, m.Redo()); RefreshArrowButtons(); } return true; }
            return base.ProcessCmdKey(ref msg, keyData);
        }
        private readonly string _settingsFile; private readonly string _startupFolder; private Button btnDarkMode;
        private bool _isLoadingSettings = false;
        private ToolTip _toolTip;
        private TabControl tabMain;
        private TextBox txtBaseDir, txtLights, txtDest, txtLog;
        private Button btnBaseDir, btnLightsFolder, btnLightsFiles, btnLightsClear, btnDest, btnAddDarkSet, btnFlats, btnBiases, btnClearCal, btnRun;
        private Label lblLightsCount, lblFlatsCount, lblBiasesCount, lblQueueSummary;
        private CheckBox chkCopyLights, chkRecurse, chkCopyFlats, chkCopyBiases, chkAutoMatchCal, chkDryRun;
        private RadioButton rbNewPI, rbNewSiril, rbArchPI, rbArchSiril;
        private CheckBox chkArchiveDryRun;
        private PictureBox _pbNewUndo, _pbNewRedo, _pbArchUndo, _pbArchRedo, _pbNewHelp, _pbArchHelp;
        private Form _guideForm;
        private PictureBox CreateHelpCircleBox(string anchor) {
            var pb = new PictureBox { Size = new Size(24, 24), Cursor = Cursors.Hand, BackColor = Color.Transparent, Anchor = AnchorStyles.Top | AnchorStyles.Right };
            pb.Paint += (s, e) => {
                e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                using (var brush = new SolidBrush(Color.FromArgb(0, 115, 220)))
                using (var sf = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center })
                using (var fnt = new Font("Segoe UI", 10.5f, FontStyle.Bold)) {
                    e.Graphics.FillEllipse(brush, 1, 1, 21, 21);
                    e.Graphics.DrawString("?", fnt, Brushes.White, new RectangleF(1, 1, 21, 22), sf);
                }
            };
            pb.Click += (s, e) => ShowUserGuide(anchor);
            return pb;
        }
        private readonly UndoRedoManager _newUndoMgr = new UndoRedoManager(), _archUndoMgr = new UndoRedoManager();
        private void RefreshArrowButtons() {
            if (InvokeRequired) { Invoke(new Action(RefreshArrowButtons)); return; }
            if (_pbNewUndo != null) _pbNewUndo.Invalidate(); if (_pbNewRedo != null) _pbNewRedo.Invalidate();
            if (_pbArchUndo != null) _pbArchUndo.Invalidate(); if (_pbArchRedo != null) _pbArchRedo.Invalidate();
        }
        private PictureBox CreateBlueArrowBox(bool isRedo, Func<bool> isEnabled, Action onClick) {
            var pb = new PictureBox { Size = new Size(26, 22), Cursor = Cursors.Hand, BackColor = Color.Transparent };
            pb.Paint += (s, e) => {
                e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                Color c = isEnabled() ? Color.FromArgb(0, 115, 220) : Color.FromArgb(115, 175, 235);
                using (var pen = new Pen(c, 2.5f) { StartCap = System.Drawing.Drawing2D.LineCap.Round, EndCap = System.Drawing.Drawing2D.LineCap.Round })
                using (var brush = new SolidBrush(c)) {
                    if (!isRedo) { e.Graphics.DrawArc(pen, 7, 5, 14, 12, 260, 190); e.Graphics.FillPolygon(brush, new[] { new PointF(3, 8), new PointF(10, 2), new PointF(10, 13) }); }
                    else { e.Graphics.DrawArc(pen, 5, 5, 14, 12, 90, 190); e.Graphics.FillPolygon(brush, new[] { new PointF(23, 8), new PointF(16, 2), new PointF(16, 13) }); }
                }
            };
            pb.Click += (s, e) => { if (isEnabled()) { onClick(); RefreshArrowButtons(); } };
            return pb;
        }
        private GroupBox grpCal;
        private ProgressBar progressBar;
        private readonly List<DarkSetRow> _darkRows = new List<DarkSetRow>();
        private readonly List<string> _lightFolders = new List<string>(), _lightFilesList = new List<string>();
        private string[] _flatFiles = new string[0], _biasFiles = new string[0];
        private string _sessionDir = "";

        private TextBox txtArchiveRoot, txtIgnoreFolders, txtArchiveLog;
        private Button btnBrowseArchive, btnPruneNow, btnScanArchive, btnRecomputeGroups, btnSaveReport, btnLoadSnapshot, btnExecuteArchive;
        private ComboBox cmbGroupMode;
        private NumericUpDown numRotTol, numDateDays, numDarkTempTol;
        private CheckBox chkFlattenPI, chkPruneEmpty, chkEnableGlobalDelete;
        private CheckBox chkAutoCal;
        private Button btnAutoCalGear;
        private double _acRotTol = 1.0, _acTempTol = 1.5, _acExpPct = 0.0;
        private int _acMaxDays = 30;
        private bool _acShowPopup = true;

        private bool ShowAutoCalDialog(bool forceShow) {
            if (!forceShow && !_acShowPopup) return true;
            using (var dlg = new Form { Text = "AutoCal Master Matching Tolerances", Size = new Size(430, 295), StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false, MinimizeBox = false, Font = new Font("Segoe UI", 9.5f) }) {
                var l1 = new Label { Text = "Flat Rotation Tolerance (± deg):", Location = new Point(20, 22), AutoSize = true };
                var nRot = new NumericUpDown { Location = new Point(280, 19), Size = new Size(95, 25), DecimalPlaces = 1, Increment = 0.2m, Minimum = 0.1m, Maximum = 15.0m, Value = (decimal)_acRotTol };
                var l2 = new Label { Text = "Flat Max Date Gap (days):", Location = new Point(20, 58), AutoSize = true };
                var nDay = new NumericUpDown { Location = new Point(280, 55), Size = new Size(95, 25), Minimum = 1, Maximum = 365, Value = _acMaxDays };
                var l3 = new Label { Text = "Dark/Bias Sensor Temp Tol (± °C):", Location = new Point(20, 94), AutoSize = true };
                var nTmp = new NumericUpDown { Location = new Point(280, 91), Size = new Size(95, 25), DecimalPlaces = 1, Increment = 0.5m, Minimum = 0.5m, Maximum = 15.0m, Value = (decimal)_acTempTol };
                var l4 = new Label { Text = "Dark Exposure Tolerance (± %):", Location = new Point(20, 130), AutoSize = true };
                var nExp = new NumericUpDown { Location = new Point(280, 127), Size = new Size(95, 25), DecimalPlaces = 0, Increment = 5m, Minimum = 0m, Maximum = 50m, Value = (decimal)_acExpPct };
                var chkPop = new CheckBox { Text = forceShow ? "Show this popup automatically before Reorganization" : "Don't show this popup again (re-enable via ⚙ button)", Location = new Point(20, 170), AutoSize = true, Checked = forceShow ? _acShowPopup : false };
                var btnOk = new Button { Text = "Apply && Continue", DialogResult = DialogResult.OK, Location = new Point(165, 212), Size = new Size(140, 30), BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat };
                var btnCan = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, Location = new Point(312, 212), Size = new Size(80, 30) };
                                dlg.Controls.AddRange(new Control[] { l1, nRot, l2, nDay, l3, nTmp, l4, nExp, chkPop, btnOk, btnCan });
                if (_toolTip != null) {
                    _toolTip.SetToolTip(nRot, "Maximum camera rotation angle difference (± degrees, 180° flip-aware) allowed for matching Master Flats.");
                    _toolTip.SetToolTip(nDay, "Maximum date gap (in days) between target Lights and donor Master Flats.");
                    _toolTip.SetToolTip(nTmp, "Maximum sensor temperature difference (± °C) allowed when matching Master Darks and Master Biases.");
                    _toolTip.SetToolTip(nExp, "Allowed exposure duration variance (± %) for scalable Master Darks (0% = exact exposure match only).");
                    _toolTip.SetToolTip(chkPop, "Control whether this tolerance window opens automatically before running Reorganization with AutoCal.");
                    _toolTip.SetToolTip(btnOk, "Save these AutoCal tolerances and proceed.");
                    _toolTip.SetToolTip(btnCan, "Cancel reorganization and return to the Archive Audit grid.");
                }
                dlg.AcceptButton = btnOk; dlg.CancelButton = btnCan;
                if (dlg.ShowDialog(this) != DialogResult.OK) return false;
                _acRotTol = (double)nRot.Value; _acMaxDays = (int)nDay.Value; _acTempTol = (double)nTmp.Value; _acExpPct = (double)nExp.Value;
                _acShowPopup = forceShow ? chkPop.Checked : !chkPop.Checked;
                SaveAppSettings();
                return true;
            }
        }
        private Label lblStorageSummary;
        private DataGridView dgvAudit;
        private ProgressBar pbArchive;
        private BindingList<TargetAuditRow> _auditRows = new BindingList<TargetAuditRow>();
        private CheckBox _hdrChkRun, _hdrChkDel;        public MainForm(string startupFolder = null)
        {
            _startupFolder = startupFolder; _settingsFile = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "settings.json");
            InitializeUI();
            LoadAppSettings();
        this.Shown += async (s, e) => await CheckForUpdatesAsync(false); if (!string.IsNullOrWhiteSpace(_startupFolder) && Directory.Exists(_startupFolder)) { tabMain.SelectedIndex = 1; txtArchiveRoot.Text = _startupFolder; AddDroppedOrPickedPaths(new[] { _startupFolder }); }
        }

        private void InitializeUI()
        {
            Text = "AstroTidy v1.0 — FITS & XISF Project Organizer";
            ClientSize = new Size(1444, 720);
            StartPosition = FormStartPosition.CenterScreen;
            MinimumSize = new Size(1200, 680);
            FormBorderStyle = FormBorderStyle.Sizable;
            MaximizeBox = true;
            AutoScaleMode = AutoScaleMode.None;
            AllowDrop = true;
            Font = new Font("Segoe UI", 9.5f);
            FormClosing += (s, e) => SaveAppSettings();

            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            tabMain = new TabControl { Location = new Point(0, 0), Size = new Size(1444, 720), Dock = DockStyle.Fill };
            var tabNew = new TabPage("  New Session Sorter  ") { Size = new Size(1428, 666) };
            var tabArchive = new TabPage("  Legacy Archive Audit & Reorganizer  ") { Size = new Size(1428, 666) };
            tabMain.TabPages.Add(tabNew);
            tabMain.TabPages.Add(tabArchive);
            btnDarkMode = new Button { Text = "Night Mode", Size = new Size(96, 26), Padding = new Padding(0), TextAlign = ContentAlignment.MiddleCenter, Font = new Font("Segoe UI", 8.5f), Location = new Point(ClientSize.Width - 112, 1), Anchor = AnchorStyles.Top | AnchorStyles.Right, FlatStyle = FlatStyle.Flat }; btnDarkMode.Click += (s, e) => { _darkMode = !_darkMode; ApplyTheme(); SaveAppSettings(); }; Controls.Add(btnDarkMode); Controls.Add(tabMain); btnDarkMode.BringToFront();

            InitializeNewSessionTab(tabNew);
            InitializeArchiveTab(tabArchive);
            AttachFolderDrop(txtBaseDir, p => { _sessionDir = p; SaveAppSettings(); });
            AttachFolderDrop(txtDest, p => SaveAppSettings());
            AttachFolderDrop(txtArchiveRoot, p => SaveAppSettings());
            SetupTooltips();
            rbNewPI.CheckedChanged += (s, e) => SaveAppSettings();
            rbNewSiril.CheckedChanged += (s, e) => SaveAppSettings();
            rbArchPI.CheckedChanged += (s, e) => SaveAppSettings();
            rbArchSiril.CheckedChanged += (s, e) => SaveAppSettings();
            chkArchiveDryRun.CheckedChanged += (s, e) => SaveAppSettings();
            tabMain.SelectedIndexChanged += (s, e) => SaveAppSettings();
            AddDarkSetRow(true, false);
        }

        private void InitializeNewSessionTab(TabPage page)
        {
            _pbNewUndo = CreateBlueArrowBox(false, () => _newUndoMgr.CanUndo, () => Log(txtLog, _newUndoMgr.Undo())); _pbNewUndo.Location = new Point(18, 7); _pbNewRedo = CreateBlueArrowBox(true, () => _newUndoMgr.CanRedo, () => Log(txtLog, _newUndoMgr.Redo())); _pbNewRedo.Location = new Point(48, 7); _pbNewHelp = CreateHelpCircleBox("tab1"); _pbNewHelp.Location = new Point(page.ClientSize.Width - 36, 6); page.Controls.AddRange(new Control[] { _pbNewUndo, _pbNewRedo, _pbNewHelp }); var lblBaseDir = new Label { Text = "Default Startup Folder (always opens here first when browsing for Lights):", Location = new Point(84, 12), AutoSize = true };
            txtBaseDir = new TextBox { Location = new Point(20, 34), Size = new Size(1278, 25), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            btnBaseDir = new Button { Text = "Set Base...", Location = new Point(1308, 32), Size = new Size(100, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            page.Controls.AddRange(new Control[] { lblBaseDir, txtBaseDir, btnBaseDir });

            var lblLights = new Label { Text = "Lights Source Queue (drag && drop folders/files here, or use buttons):", Location = new Point(20, 72), AutoSize = true };
            txtLights = new TextBox { Location = new Point(20, 95), Size = new Size(1098, 25), ReadOnly = true, AllowDrop = true, Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            btnLightsFolder = new Button { Text = "+ Folder...", Location = new Point(1126, 93), Size = new Size(95, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            btnLightsFiles = new Button { Text = "+ Files...", Location = new Point(1228, 93), Size = new Size(85, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            btnLightsClear = new Button { Text = "Clear", Location = new Point(1320, 93), Size = new Size(88, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            lblLightsCount = new Label { Text = "0 Light file(s) selected", ForeColor = Color.FromArgb(0, 102, 204), Location = new Point(20, 125), AutoSize = true };
            chkCopyLights = new CheckBox { Text = "Copy Lights (keep originals)", Location = new Point(210, 123), AutoSize = true };
            chkRecurse = new CheckBox { Text = "Include subfolders", Location = new Point(425, 123), AutoSize = true };
            page.Controls.AddRange(new Control[] { lblLights, txtLights, btnLightsFolder, btnLightsFiles, btnLightsClear, lblLightsCount, chkCopyLights, chkRecurse });

            lblQueueSummary = new Label {
                Text = "Live Queue Summary: Drop or select Light frames to preview Targets, Filters, Exposures, Temp & Gain.",
                Location = new Point(20, 148), Size = new Size(1388, 22), BackColor = Color.FromArgb(235, 243, 252),
                ForeColor = Color.FromArgb(15, 65, 125), TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(6, 0, 6, 0),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            page.Controls.Add(lblQueueSummary);
            var lblDest = new Label { Text = "Destination Folder (pick your Projects root OR an existing Object folder):", Location = new Point(20, 176), AutoSize = true };
            txtDest = new TextBox { Location = new Point(20, 198), Size = new Size(1278, 25), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            btnDest = new Button { Text = "Folder...", Location = new Point(1308, 196), Size = new Size(100, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            page.Controls.AddRange(new Control[] { lblDest, txtDest, btnDest });            grpCal = new GroupBox {
                Text = "Calibration Files / Masters (Uncheck 'Copy' to Move instead)",
                Location = new Point(20, 234), Size = new Size(1388, 175),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            btnAddDarkSet = new Button { Text = "+ Add Dark Set", Location = new Point(1253, 25), Size = new Size(120, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            btnFlats = new Button { Text = "Select Flats...", Size = new Size(135, 28) };
            lblFlatsCount = new Label { Text = "0 files selected", AutoSize = true };
            chkCopyFlats = new CheckBox { Text = "Copy", AutoSize = true };
            btnBiases = new Button { Text = "Select Biases...", Size = new Size(135, 28) };
            lblBiasesCount = new Label { Text = "0 files selected", AutoSize = true };
            chkCopyBiases = new CheckBox { Text = "Copy", AutoSize = true };
            btnClearCal = new Button { Text = "Clear All", Size = new Size(95, 28) };
            chkAutoMatchCal = new CheckBox { Text = "Auto-match Darks (exposure, temp && gain) && Flats (filter) to queued Lights | Temp Tol (±°C):", AutoSize = true };
            numDarkTempTol = new NumericUpDown { Size = new Size(54, 24), DecimalPlaces = 1, Increment = 0.5m, Minimum = 0.5m, Maximum = 15.0m, Value = 1.5m };
            grpCal.Controls.Add(numDarkTempTol);
            grpCal.Controls.AddRange(new Control[] { btnAddDarkSet, btnFlats, lblFlatsCount, chkCopyFlats, btnBiases, lblBiasesCount, chkCopyBiases, btnClearCal, chkAutoMatchCal });
            page.Controls.Add(grpCal);

            chkDryRun = new CheckBox { Text = "Dry-Run Preview (simulate folder structure && matched files without moving/copying)", AutoSize = true };
            btnRun = new Button {
                Text = "Build Project Folders && Sort Files", TextAlign = ContentAlignment.MiddleCenter,
                Size = new Size(1388, 38), BackColor = Color.FromArgb(0, 120, 215),
                ForeColor = Color.White, UseVisualStyleBackColor = false,
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            progressBar = new ProgressBar { Size = new Size(1388, 16), Style = ProgressBarStyle.Continuous, Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            txtLog = new TextBox { Size = new Size(1388, 190), Multiline = true, ScrollBars = ScrollBars.Vertical, ReadOnly = true, Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            rbNewPI = new RadioButton { Text = "PixInsight Ready", Checked = true, AutoSize = true, Location = new Point(560, 123) }; rbNewSiril = new RadioButton { Text = "Siril Ready", AutoSize = true, Location = new Point(695, 123) }; chkNewAbCsv = new CheckBox { Text = "Export AstroBin CSV", AutoSize = true, Location = new Point(800, 123) }; var btnNewAbIds = new Button { Text = "Filter IDs...", Size = new Size(82, 24), Location = new Point(952, 120), Font = new Font("Segoe UI", 8.5f) }; btnNewAbIds.Click += (s, e) => ShowAstroBinFilterDialog(); chkNewAbCsv.CheckedChanged += (s, e) => { if (chkArchAbCsv != null) chkArchAbCsv.Checked = chkNewAbCsv.Checked; SaveAppSettings(); }; page.Controls.AddRange(new Control[] { rbNewPI, rbNewSiril, chkNewAbCsv, btnNewAbIds, chkDryRun, btnRun, progressBar, txtLog });

            btnAddDarkSet.Click += (s, e) => { AddDarkSetRow(true, true); SaveAppSettings(); };
            DragEnter += HandleDragEnter; DragDrop += HandleDragDrop;
            txtLights.DragEnter += HandleDragEnter; txtLights.DragDrop += HandleDragDrop;
            foreach (var chk in new[] { chkCopyLights, chkCopyFlats, chkCopyBiases, chkAutoMatchCal }) chk.CheckedChanged += (s, e) => SaveAppSettings();
            chkDryRun.CheckedChanged += (s, e) => { SaveAppSettings(); UpdateRunButtonAppearance(); };
            chkRecurse.CheckedChanged += (s, e) => { SaveAppSettings(); UpdateLightsDisplay(); };
            txtBaseDir.TextChanged += (s, e) => SaveAppSettings();
            txtDest.TextChanged += (s, e) => SaveAppSettings();

            btnBaseDir.Click += (s, e) => { string p = SelectExplorerFolder("Open Default Startup Folder", txtBaseDir.Text.Trim()); if (p != null) { txtBaseDir.Text = p; _sessionDir = p; SaveAppSettings(); } };
            btnLightsFolder.Click += (s, e) => { string p = SelectExplorerFolder("Open Lights Folder", !string.IsNullOrWhiteSpace(_sessionDir) ? _sessionDir : txtBaseDir.Text.Trim()); if (p != null) AddDroppedOrPickedPaths(new[] { p }); };
            btnLightsFiles.Click += (s, e) => { var f = SelectAstroFiles("Select Light Frames", !string.IsNullOrWhiteSpace(_sessionDir) ? _sessionDir : txtBaseDir.Text.Trim()); if (f.Length > 0) AddDroppedOrPickedPaths(f); };
            btnLightsClear.Click += (s, e) => { _lightFolders.Clear(); _lightFilesList.Clear(); _sessionDir = txtBaseDir.Text.Trim(); UpdateLightsDisplay(); };
            btnDest.Click += (s, e) => { string p = SelectExplorerFolder("Open Destination Folder", !string.IsNullOrWhiteSpace(txtDest.Text) ? txtDest.Text.Trim() : txtBaseDir.Text.Trim()); if (p != null) txtDest.Text = p; };
            btnFlats.Click += (s, e) => { var f = SelectAstroFiles("Select Flat Frames / Masters", txtBaseDir.Text.Trim()); if (f.Length > 0) { _flatFiles = f; lblFlatsCount.Text = f.Length + " Flat file(s) selected"; } };
            btnBiases.Click += (s, e) => { var f = SelectAstroFiles("Select Bias Frames / Master", txtBaseDir.Text.Trim()); if (f.Length > 0) { _biasFiles = f; lblBiasesCount.Text = f.Length + " Bias file(s) selected"; } };
            btnClearCal.Click += (s, e) => { foreach (var r in _darkRows) { r.Files = new string[0]; r.CountLabel.Text = "0 files selected"; } _flatFiles = new string[0]; _biasFiles = new string[0]; lblFlatsCount.Text = "0 files selected"; lblBiasesCount.Text = "0 files selected"; };
            btnRun.Click += async (s, e) => await RunOrganizerAsync();
        }        private void InitializeArchiveTab(TabPage page)
        {
            _pbArchUndo = CreateBlueArrowBox(false, () => _archUndoMgr.CanUndo, () => Log(txtArchiveLog, _archUndoMgr.Undo())); _pbArchUndo.Location = new Point(16, 7); _pbArchRedo = CreateBlueArrowBox(true, () => _archUndoMgr.CanRedo, () => Log(txtArchiveLog, _archUndoMgr.Redo())); _pbArchRedo.Location = new Point(46, 7); _pbArchHelp = CreateHelpCircleBox("tab2"); _pbArchHelp.Location = new Point(page.ClientSize.Width - 36, 6); page.Controls.AddRange(new Control[] { _pbArchUndo, _pbArchRedo, _pbArchHelp }); var lblArchRoot = new Label { Text = "Archive Root Folder (preserves existing target folder names):", Location = new Point(82, 12), AutoSize = true };
            txtArchiveRoot = new TextBox { Location = new Point(16, 33), Size = new Size(1178, 25), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            btnBrowseArchive = new Button { Text = "Browse...", Location = new Point(1202, 31), Size = new Size(95, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            btnScanArchive = new Button { Text = "Scan && Audit", Location = new Point(1303, 31), Size = new Size(125, 28), BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Anchor = AnchorStyles.Top | AnchorStyles.Right };

            var lblIgnore = new Label { Text = "Ignore Utility Folders (comma-separated):", Location = new Point(16, 66), AutoSize = true };
            txtIgnoreFolders = new TextBox { Location = new Point(290, 63), Size = new Size(1138, 24), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };

            var grpRules = new GroupBox { Text = "Grouping, Cleanup && Safeguard Rules", Location = new Point(16, 93), Size = new Size(1412, 78), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            var lblGroup = new Label { Text = "Flat Grouping:", Location = new Point(12, 23), AutoSize = true };
            cmbGroupMode = new ComboBox { Location = new Point(105, 20), Size = new Size(255, 26), DropDownStyle = ComboBoxStyle.DropDownList };
            cmbGroupMode.Items.AddRange(new object[] { "Rotation Angle + Chronological Date", "Rotation Angle Only", "Date Window Only (Days)", "Individual Target (No Sharing)" });
            cmbGroupMode.SelectedIndex = 0;

            var lblRot = new Label { Text = "Rot. Tol (°):", Location = new Point(368, 23), AutoSize = true };
            numRotTol = new NumericUpDown { Location = new Point(442, 21), Size = new Size(56, 25), DecimalPlaces = 1, Increment = 0.1m, Minimum = 0.1m, Maximum = 15.0m, Value = 0.5m };
            var lblDays = new Label { Text = "Date Win (d):", Location = new Point(506, 23), AutoSize = true };
            numDateDays = new NumericUpDown { Location = new Point(594, 21), Size = new Size(50, 25), Minimum = 1, Maximum = 90, Value = 3 };
            btnRecomputeGroups = new Button { Text = "Re-Group", Location = new Point(652, 19), Size = new Size(85, 27) };

            chkFlattenPI = new CheckBox { Text = "Flatten 'PI' wrapper folders", Location = new Point(12, 50), AutoSize = true, Checked = true, Visible = false };
            chkPruneEmpty = new CheckBox { Text = "Delete empty non-critical folders", Location = new Point(12, 50), AutoSize = true, Checked = true };
            btnPruneNow = new Button { Text = "Prune Empty Now", Location = new Point(745, 19), Size = new Size(125, 27) }; chkEnableGlobalDelete = new CheckBox { Text = "Send Master-verified raw .fit cal files to Recycle Bin (grouped by target)", Location = new Point(232, 50), AutoSize = true, ForeColor = Color.DarkRed };
            rbArchPI = new RadioButton { Text = "PixInsight Ready", Checked = true, AutoSize = true, Location = new Point(880, 21) }; rbArchSiril = new RadioButton { Text = "Siril Ready", AutoSize = true, Location = new Point(1015, 21) }; chkArchiveDryRun = new CheckBox { Text = "Dry-Run Preview", Location = new Point(880, 50), AutoSize = true, ForeColor = Color.DarkGreen }; grpRules.Controls.AddRange(new Control[] { lblGroup, cmbGroupMode, lblRot, numRotTol, lblDays, numDateDays, btnRecomputeGroups, btnPruneNow, chkFlattenPI, chkPruneEmpty, chkEnableGlobalDelete, rbArchPI, rbArchSiril, chkArchiveDryRun });

            lblStorageSummary = new Label {
                Text = "Storage Audit: Click 'Scan & Audit' to analyze targets, rotation epochs, duplicate frames, and reclaimable space.",
                Location = new Point(16, 177), Size = new Size(1412, 24), BackColor = Color.FromArgb(235, 243, 252),
                ForeColor = Color.FromArgb(15, 65, 125), TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(6, 0, 6, 0),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            dgvAudit = new DataGridView {
                Location = new Point(16, 206), Size = new Size(1412, 325), AutoGenerateColumns = false, AllowUserToAddRows = false,
                AllowUserToDeleteRows = false, RowHeadersVisible = false, SelectionMode = DataGridViewSelectionMode.FullRowSelect,
                BackgroundColor = Color.White, AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, ColumnHeadersHeight = 28, ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.DisableResizing,
                Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right
            };

            btnSaveReport = new Button { Text = "Save Report (Excel / CSV / TXT / JSON)...", Location = new Point(16, 538), Size = new Size(215, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            btnLoadSnapshot = new Button { Text = "Load Saved JSON...", Location = new Point(238, 538), Size = new Size(145, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            btnExecuteArchive = new Button { Text = "Execute Verified Reorganization", Location = new Point(1163, 538), Size = new Size(265, 32), BackColor = Color.FromArgb(46, 125, 50), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Enabled = false, Anchor = AnchorStyles.Bottom | AnchorStyles.Right };

            pbArchive = new ProgressBar { Location = new Point(16, 575), Size = new Size(1412, 14), Style = ProgressBarStyle.Continuous, Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            txtArchiveLog = new TextBox { Location = new Point(16, 594), Size = new Size(1412, 100), Multiline = true, ScrollBars = ScrollBars.Vertical, ReadOnly = true, Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };

            ConfigureAuditGridColumns();
                        chkAutoCal = new CheckBox { Text = "AutoCal", Location = new Point(1042, 544), AutoSize = true, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold), ForeColor = Color.FromArgb(0, 102, 204) };
            btnAutoCalGear = new Button { Text = "⚙", Location = new Point(1124, 539), Size = new Size(32, 30), Font = new Font("Segoe UI", 11f) };
            chkArchAbCsv = new CheckBox { Text = "Export AstroBin CSV", Location = new Point(800, 544), AutoSize = true }; var btnArchAbIds = new Button { Text = "Filter IDs...", Size = new Size(82, 26), Location = new Point(952, 541), Font = new Font("Segoe UI", 8.5f) }; btnArchAbIds.Click += (s, e) => ShowAstroBinFilterDialog(); chkArchAbCsv.CheckedChanged += (s, e) => { if (chkNewAbCsv != null) chkNewAbCsv.Checked = chkArchAbCsv.Checked; SaveAppSettings(); }; page.Controls.AddRange(new Control[] { lblArchRoot, txtArchiveRoot, btnBrowseArchive, btnScanArchive, lblIgnore, txtIgnoreFolders, grpRules, lblStorageSummary, dgvAudit, btnSaveReport, btnLoadSnapshot, chkArchAbCsv, btnArchAbIds, chkAutoCal, btnAutoCalGear, btnExecuteArchive, pbArchive, txtArchiveLog });
            chkAutoCal.CheckedChanged += (s, e) => SaveAppSettings();
            btnAutoCalGear.Click += (s, e) => ShowAutoCalDialog(true);

            // Remove Right anchor so WinForms doesn't fight manual full-width sizing
            foreach (Control c in new Control[] { txtArchiveRoot, btnBrowseArchive, btnScanArchive, txtIgnoreFolders, grpRules, lblStorageSummary, dgvAudit, btnExecuteArchive, pbArchive, txtArchiveLog })
                c.Anchor &= ~AnchorStyles.Right;

            Action layoutArchiveTab = () => {
                int w = tabMain.DisplayRectangle.Width;
                if (w < 400) return;
                int rightEdge = w - 16;

                btnScanArchive.Left = rightEdge - btnScanArchive.Width; _pbArchHelp.Left = rightEdge - _pbArchHelp.Width;
                btnBrowseArchive.Left = btnScanArchive.Left - 6 - btnBrowseArchive.Width;
                txtArchiveRoot.Width = Math.Max(200, btnBrowseArchive.Left - 8 - txtArchiveRoot.Left);

                txtIgnoreFolders.Width = Math.Max(200, rightEdge - txtIgnoreFolders.Left);
                grpRules.Width = rightEdge - grpRules.Left;
                lblStorageSummary.Width = rightEdge - lblStorageSummary.Left;
                dgvAudit.Width = rightEdge - dgvAudit.Left;
                pbArchive.Width = rightEdge - pbArchive.Left;
                txtArchiveLog.Width = rightEdge - txtArchiveLog.Left;
                btnExecuteArchive.Left = rightEdge - btnExecuteArchive.Width; btnAutoCalGear.Left = btnExecuteArchive.Left - 8 - btnAutoCalGear.Width; chkAutoCal.Left = btnAutoCalGear.Left - 6 - chkAutoCal.Width; btnArchAbIds.Left = chkAutoCal.Left - 10 - btnArchAbIds.Width; chkArchAbCsv.Left = btnArchAbIds.Left - 6 - chkArchAbCsv.Width;
            };
            page.Layout += (s, e) => layoutArchiveTab();
            page.Resize += (s, e) => layoutArchiveTab();
            tabMain.SelectedIndexChanged += (s, e) => layoutArchiveTab();
            this.Shown += (s, e) => layoutArchiveTab();
        }        private void ConfigureAuditGridColumns()
        {
            dgvAudit.Columns.Add(new DataGridViewCheckBoxColumn { DataPropertyName = "Include", HeaderText = "", FillWeight = 36 });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "TargetFolder", HeaderText = "Target Folder", FillWeight = 110, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "FlatGroup", HeaderText = "Flat Group (Editable)", FillWeight = 110 });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "DateRange", HeaderText = "Date Range", FillWeight = 100, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "RotationSummary", HeaderText = "Rotation", FillWeight = 76, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "LightsSummary", HeaderText = "Lights", FillWeight = 60, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "FlatsStatus", HeaderText = "Flats", FillWeight = 80, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "DarksStatus", HeaderText = "Darks", FillWeight = 80, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "BiasStatus", HeaderText = "Biases", FillWeight = 75, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewCheckBoxColumn { DataPropertyName = "DeleteMatchedRawCal", HeaderText = "     Del .fit", FillWeight = 78 });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "ReclaimableDisplay", HeaderText = "Reclaimable", FillWeight = 88, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "ActionPlan", HeaderText = "Reorg Plan", FillWeight = 95 });
            dgvAudit.DataSource = _auditRows;

            Color[] groupTints = new[] {
                Color.FromArgb(236, 245, 255),
                Color.FromArgb(240, 250, 240),
                Color.FromArgb(255, 248, 232),
                Color.FromArgb(245, 240, 255)
            };
            dgvAudit.RowPrePaint += (s, e) => {
                if (e.RowIndex < 0 || e.RowIndex >= _auditRows.Count) return;
                string curGrp = _auditRows[e.RowIndex].FlatGroup ?? "";
                int grpIdx = 0;
                for (int i = 1; i <= e.RowIndex; i++)
                    if ((_auditRows[i].FlatGroup ?? "") != (_auditRows[i - 1].FlatGroup ?? "")) grpIdx++;
                dgvAudit.Rows[e.RowIndex].DefaultCellStyle.BackColor = groupTints[grpIdx % groupTints.Length];
            };

            bool sortAsc = true;
            dgvAudit.ColumnHeaderMouseClick += (s, e) => {
                string prop = dgvAudit.Columns[e.ColumnIndex].DataPropertyName;
                if (string.IsNullOrEmpty(prop) || prop == "Include" || prop == "DeleteMatchedRawCal") return;
                IEnumerable<TargetAuditRow> q = _auditRows;
                if (prop == "TargetFolder") q = sortAsc ? q.OrderBy(r => r.TargetFolder) : q.OrderByDescending(r => r.TargetFolder);
                else if (prop == "FlatGroup") q = sortAsc ? q.OrderBy(r => r.FlatGroup).ThenBy(r => r.MinDate ?? DateTime.MaxValue) : q.OrderByDescending(r => r.FlatGroup);
                else if (prop == "DateRange") q = sortAsc ? q.OrderBy(r => r.MinDate ?? DateTime.MaxValue) : q.OrderByDescending(r => r.MinDate ?? DateTime.MinValue);
                else if (prop == "RotationSummary") q = sortAsc ? q.OrderBy(r => r.MedianAngle ?? 999) : q.OrderByDescending(r => r.MedianAngle ?? -1);
                else if (prop == "ReclaimableDisplay") q = sortAsc ? q.OrderBy(r => r.DuplicateBytes + r.IntermediateXisfBytes + r.ReclaimableRawCalBytes) : q.OrderByDescending(r => r.DuplicateBytes + r.IntermediateXisfBytes + r.ReclaimableRawCalBytes);
                var list = q.ToList();
                _auditRows.Clear();
                foreach (var item in list) _auditRows.Add(item);
                sortAsc = !sortAsc;
                dgvAudit.Refresh();
            };

            _hdrChkRun = new CheckBox { Size = new Size(15, 15), BackColor = Color.Transparent, Checked = true };
            _hdrChkDel = new CheckBox { Size = new Size(15, 15), BackColor = Color.Transparent, Checked = false };
            dgvAudit.Controls.Add(_hdrChkRun);
            dgvAudit.Controls.Add(_hdrChkDel);

            Action positionHeaderChecks = () => {
                if (dgvAudit.Columns.Count < 10) return;
                Rectangle r0 = dgvAudit.GetCellDisplayRectangle(0, -1, true);
                _hdrChkRun.Location = new Point(r0.Left + Math.Max(2, (r0.Width - _hdrChkRun.Width) / 2), r0.Top + Math.Max(2, (r0.Height - _hdrChkRun.Height) / 2));
                _hdrChkRun.Visible = r0.Width > 16;

                Rectangle r9 = dgvAudit.GetCellDisplayRectangle(9, -1, true);
                _hdrChkDel.Location = new Point(r9.Left + 5, r9.Top + Math.Max(2, (r9.Height - _hdrChkDel.Height) / 2));
                _hdrChkDel.Visible = r9.Width > 16;
            };

            dgvAudit.ColumnWidthChanged += (s, e) => positionHeaderChecks();
            dgvAudit.Scroll += (s, e) => positionHeaderChecks();
            dgvAudit.SizeChanged += (s, e) => positionHeaderChecks();
            dgvAudit.DataBindingComplete += (s, e) => positionHeaderChecks();

            _hdrChkRun.Click += (s, e) => {
                dgvAudit.EndEdit();
                foreach (var row in _auditRows) row.Include = _hdrChkRun.Checked;
                dgvAudit.Refresh();
            };

            _hdrChkDel.Click += (s, e) => {
                dgvAudit.EndEdit();
                foreach (var row in _auditRows)
                    row.DeleteMatchedRawCal = _hdrChkDel.Checked && (row.CanDeleteFlats || row.CanDeleteDarks || row.CanDeleteBiases);
                if (chkEnableGlobalDelete.Checked != _hdrChkDel.Checked) chkEnableGlobalDelete.Checked = _hdrChkDel.Checked;
                dgvAudit.Refresh();
                UpdateStorageSummaryLabel();
            };

            dgvAudit.CurrentCellDirtyStateChanged += (s, e) => {
                if (dgvAudit.IsCurrentCellDirty) dgvAudit.CommitEdit(DataGridViewDataErrorContexts.Commit);
            };
            dgvAudit.CellValueChanged += (s, e) => {
                if (e.RowIndex >= 0 && dgvAudit.Columns[e.ColumnIndex].DataPropertyName == "DeleteMatchedRawCal")
                    UpdateStorageSummaryLabel();
            };

            dgvAudit.CellBeginEdit += (s, e) => {
                if (e.RowIndex >= 0 && dgvAudit.Columns[e.ColumnIndex].DataPropertyName == "DeleteMatchedRawCal") {
                    var row = _auditRows[e.RowIndex];
                    if (!row.CanDeleteFlats && !row.CanDeleteDarks && !row.CanDeleteBiases) {
                        e.Cancel = true;
                        bool hasAnyRaw = row.FlatsStatus.Contains(".fit") || row.DarksStatus.Contains(".fit") || row.BiasStatus.Contains(".fit");
                        string msg = hasAnyRaw
                            ? "Safeguard Blocked: No matching Master calibration files were detected for '" + row.TargetFolder + "'. Raw .fit files cannot be deleted without verified Masters."
                            : "Nothing to Delete: '" + row.TargetFolder + "' has no raw .fit calibration files (only Master calibration files exist).";
                        MessageBox.Show(msg, "Deletion Safeguard", MessageBoxButtons.OK, MessageBoxIcon.Information);
                    }
                }
            };

            btnBrowseArchive.Click += (s, e) => { string p = SelectExplorerFolder("Select Archive Root Folder", !string.IsNullOrWhiteSpace(txtArchiveRoot.Text) ? txtArchiveRoot.Text.Trim() : txtBaseDir.Text.Trim()); if (p != null) { txtArchiveRoot.Text = p; SaveAppSettings(); } };
            btnScanArchive.Click += async (s, e) => await ScanArchiveAsync();
            btnRecomputeGroups.Click += (s, e) => { RecomputeFlatGroups(); UpdateStorageSummaryLabel(); };
            btnPruneNow.Click += (s, e) => {
                string r = txtArchiveRoot.Text.Trim(); if (!Directory.Exists(r)) return;
                var ign = new HashSet<string>(txtIgnoreFolders.Text.Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(x => x.Trim()), StringComparer.OrdinalIgnoreCase);
                int before = Directory.GetDirectories(r, "*", System.IO.SearchOption.AllDirectories).Length;
                foreach (string d in Directory.GetDirectories(r)) if (!ign.Contains(Path.GetFileName(d)) && !Path.GetFileName(d).EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)) PruneEmptyDirectories(d);
                int after = Directory.GetDirectories(r, "*", System.IO.SearchOption.AllDirectories).Length;
                Log(txtArchiveLog, string.Format("Pruned {0} empty folder(s) across {1}.", Math.Max(0, before - after), r));
            };
            chkEnableGlobalDelete.CheckedChanged += (s, e) => {
                foreach (var row in _auditRows) row.DeleteMatchedRawCal = chkEnableGlobalDelete.Checked && (row.CanDeleteFlats || row.CanDeleteDarks || row.CanDeleteBiases);
                dgvAudit.Refresh(); UpdateStorageSummaryLabel(); SaveAppSettings();
            };
            btnSaveReport.Click += (s, e) => ExportAuditReport();
            btnLoadSnapshot.Click += (s, e) => LoadAuditSnapshot();
            btnExecuteArchive.Click += async (s, e) => await ExecuteArchiveReorganizationAsync();

            foreach (var c in new Control[] { txtArchiveRoot, txtIgnoreFolders }) c.TextChanged += (s, e) => SaveAppSettings();
            cmbGroupMode.SelectedIndexChanged += (s, e) => SaveAppSettings();
            numRotTol.ValueChanged += (s, e) => SaveAppSettings(); numDarkTempTol.ValueChanged += (s, e) => SaveAppSettings();
            numDateDays.ValueChanged += (s, e) => SaveAppSettings();
            chkFlattenPI.CheckedChanged += (s, e) => SaveAppSettings();
            chkPruneEmpty.CheckedChanged += (s, e) => SaveAppSettings();
        }

        private void AddDarkSetRow(bool copyChecked, bool allowRemove)
        {
            var row = new DarkSetRow {
                SelectButton = new Button { Size = new Size(135, 28) },
                CountLabel = new Label { Text = "0 files selected", AutoSize = true },
                CopyCheckBox = new CheckBox { Text = "Copy", Checked = copyChecked, AutoSize = true }
            };
            row.SelectButton.Click += (s, e) => { int idx = _darkRows.IndexOf(row) + 1; var f = SelectAstroFiles(string.Format("Select Dark Frames / Master (Set {0})", idx), txtBaseDir.Text.Trim()); if (f.Length > 0) { row.Files = f; row.CountLabel.Text = f.Length + " Dark file(s) selected"; } };
            row.CopyCheckBox.CheckedChanged += (s, e) => SaveAppSettings();
            grpCal.Controls.AddRange(new Control[] { row.SelectButton, row.CountLabel, row.CopyCheckBox });
            if (allowRemove) {
                row.RemoveButton = new Button { Text = "X", Size = new Size(26, 26), ForeColor = Color.Firebrick };
                row.RemoveButton.Click += (s, e) => { RemoveDarkSetRow(row); SaveAppSettings(); };
                grpCal.Controls.Add(row.RemoveButton);
            }
            if (_toolTip != null) {
                _toolTip.SetToolTip(row.SelectButton, "Select raw Dark frames or a Master Dark (.xisf / .fit) for this exposure set.");
                _toolTip.SetToolTip(row.CopyCheckBox, "Checked: Copy Darks. Unchecked: Move Darks when sorting the final target.");
                if (row.RemoveButton != null) _toolTip.SetToolTip(row.RemoveButton, "Remove this Dark frame set row.");
            }
            _darkRows.Add(row);
            RefreshCalibrationLayout();
        }        private void RemoveDarkSetRow(DarkSetRow row)
        {
            if (_darkRows.Count <= 1) return;
            grpCal.Controls.Remove(row.SelectButton); grpCal.Controls.Remove(row.CountLabel); grpCal.Controls.Remove(row.CopyCheckBox);
            if (row.RemoveButton != null) grpCal.Controls.Remove(row.RemoveButton);
            row.SelectButton.Dispose(); row.CountLabel.Dispose(); row.CopyCheckBox.Dispose();
            if (row.RemoveButton != null) row.RemoveButton.Dispose();
            _darkRows.Remove(row);
            RefreshCalibrationLayout();
        }

        private void RefreshCalibrationLayout()
        {
            int y = 25;
            for (int i = 0; i < _darkRows.Count; i++)
            {
                var row = _darkRows[i];
                row.SelectButton.Text = string.Format("Select Darks {0}...", i + 1);
                row.SelectButton.Location = new Point(15, y);
                row.CountLabel.Location = new Point(160, y + 5);
                row.CopyCheckBox.Location = new Point(380, y + 3);
                if (row.RemoveButton != null) row.RemoveButton.Location = new Point(445, y + 1);
                y += 35;
            }
            btnFlats.Location = new Point(15, y); lblFlatsCount.Location = new Point(160, y + 5); chkCopyFlats.Location = new Point(380, y + 3); y += 35;
            btnBiases.Location = new Point(15, y); lblBiasesCount.Location = new Point(160, y + 5); chkCopyBiases.Location = new Point(380, y + 3);
            btnClearCal.Location = new Point(grpCal.Width - 115, y); btnClearCal.Anchor = AnchorStyles.Top | AnchorStyles.Right; y += 39;
            chkAutoMatchCal.Location = new Point(15, y); numDarkTempTol.Location = new Point(565, y - 2); numDarkTempTol.Location = new Point(515, y - 2);
            grpCal.Size = new Size(grpCal.Width, y + 34);

            int belowCalY = grpCal.Bottom + 10;
            chkDryRun.Location = new Point(20, belowCalY);
            btnRun.Location = new Point(20, belowCalY + 27);
            progressBar.Location = new Point(20, belowCalY + 72);
            txtLog.Location = new Point(20, belowCalY + 96);
            txtLog.Height = Math.Max(120, tabMain.TabPages[0].ClientSize.Height - txtLog.Top - 16);
        }

        private void SetupTooltips()
        {
            _toolTip = new ToolTip { InitialDelay = 400, ReshowDelay = 150, AutoPopDelay = 15000, ShowAlways = true };
            _toolTip.SetToolTip(txtBaseDir, "Saved default startup directory opened first when browsing for Lights. Supports drag & drop.");
            _toolTip.SetToolTip(btnBaseDir, "Browse in File Explorer to choose your default startup directory.");
            _toolTip.SetToolTip(txtLights, "Queue of Light frame folders or files to sort. Drag & drop folders/files directly here.");
            _toolTip.SetToolTip(btnLightsFolder, "Add an entire folder of Light frames to the sorting queue.");
            _toolTip.SetToolTip(btnLightsFiles, "Add individual Light frame files to the sorting queue.");
            _toolTip.SetToolTip(btnLightsClear, "Clear all queued Light folders and files.");
            _toolTip.SetToolTip(chkCopyLights, "Checked: Copy Lights and keep originals. Unchecked: Move Lights.");
            _toolTip.SetToolTip(chkRecurse, "Include all nested subfolders when scanning queued Light folders.");
            _toolTip.SetToolTip(txtDest, "Destination Projects root folder or existing Object folder. Supports drag & drop.");
            _toolTip.SetToolTip(btnDest, "Browse in File Explorer to choose the Destination folder.");
            _toolTip.SetToolTip(btnAddDarkSet, "Add another Dark frame set for multiple exposure lengths.");
            _toolTip.SetToolTip(btnFlats, "Select raw Flat frames or Master Flats (.xisf / .fit).");
            _toolTip.SetToolTip(chkCopyFlats, "Checked: Copy Flats. Unchecked: Move Flats on the final target.");
            _toolTip.SetToolTip(btnBiases, "Select raw Bias frames or Master Bias (.xisf / .fit).");
            _toolTip.SetToolTip(chkCopyBiases, "Checked: Copy Biases. Unchecked: Move Biases on the final target.");
            _toolTip.SetToolTip(btnClearCal, "Clear all selected Dark, Flat, and Bias calibration files.");
            _toolTip.SetToolTip(chkAutoMatchCal, "Auto-match Darks by exposure and Flats by filter to each target's Lights.");
            _toolTip.SetToolTip(chkDryRun, "Simulate folder structure and matching without moving or copying files.");
            _toolTip.SetToolTip(btnRun, "Create Stacked and Frames subfolders and sort all queued files.");
            _toolTip.SetToolTip(txtArchiveRoot, "Root folder containing existing target folders (e.g., X:\\Astrophotography\\C8_Subs). Supports drag & drop.");
            _toolTip.SetToolTip(btnBrowseArchive, "Browse in File Explorer to choose your Archive Root folder.");
            _toolTip.SetToolTip(btnScanArchive, "Read-only scan: analyzes headers, detects raw vs. Master calibration files, and calculates reclaimable space.");
            _toolTip.SetToolTip(txtIgnoreFolders, "Comma-separated folder names in your Archive Root to skip.");
            _toolTip.SetToolTip(cmbGroupMode, "Choose how targets are grouped to share Master Flats.");
            _toolTip.SetToolTip(numRotTol, "Maximum camera rotation angle difference (degrees) before starting a new Flat group.");
            _toolTip.SetToolTip(numDateDays, "Maximum gap in days between sessions when grouping by Date Window.");
            _toolTip.SetToolTip(btnRecomputeGroups, "Recalculate Flat Groups using the current grouping mode and tolerances.");
            _toolTip.SetToolTip(chkFlattenPI, "Pull contents of unnecessary 'PI' or 'pi' wrapper folders up into the target root folder.");
            _toolTip.SetToolTip(chkPruneEmpty, "Delete leftover empty subfolders while protecting Stacked and .pxiproject bundles.");
            _toolTip.SetToolTip(chkEnableGlobalDelete, "Safeguard: Enables Recycle Bin cleanup ONLY for targets where verified Masters match raw .fit files.");
                        _toolTip.SetToolTip(_pbNewUndo, "Undo last New Session sorting batch (unlimited session history).");
            _toolTip.SetToolTip(_pbNewRedo, "Redo previously undone New Session sorting batch.");
            _toolTip.SetToolTip(_pbArchUndo, "Undo last Archive reorganization batch, including restoring recycled files.");
            _toolTip.SetToolTip(_pbArchRedo, "Redo previously undone Archive reorganization batch."); _toolTip.SetToolTip(_pbNewHelp, "Open Complete AstroTidy User Guide (New Session Sorter)."); _toolTip.SetToolTip(_pbArchHelp, "Open Complete AstroTidy User Guide (Legacy Archive & AutoCal).");
            _toolTip.SetToolTip(rbNewPI, "PixInsight Ready: Creates Stacked and Frames\\Lights\\<Filter>\\<Exposure> folders.");
            _toolTip.SetToolTip(rbNewSiril, "Siril Ready: Creates lights, flats, darks, biases, process, masters folders and Siril_Preprocess.ssf.");
            _toolTip.SetToolTip(lblQueueSummary, "Live header summary showing detected Targets, Filters, Exposure times, Sensor Temp, and Gain.");
            _toolTip.SetToolTip(numDarkTempTol, "Maximum sensor temperature difference (± °C) allowed when auto-matching Darks to Lights.");
            _toolTip.SetToolTip(btnPruneNow, "Immediately delete empty non-critical subfolders across the Archive Root without reorganizing files.");
            _toolTip.SetToolTip(rbArchPI, "PixInsight Ready: Organizes archive targets into Stacked and Frames\\Lights\\<Filter>\\<Exposure>.");
            _toolTip.SetToolTip(rbArchSiril, "Siril Ready: Organizes archive targets into lights, flats, darks, biases, masters, process + Siril_Preprocess.ssf.");
            _toolTip.SetToolTip(chkArchiveDryRun, "Simulate archive reorganization, AutoCal matches, and Recycle Bin cleanup without modifying disk.");
            _toolTip.SetToolTip(btnSaveReport, "Save the audit report as a Color-Coded Excel spreadsheet (.xls), CSV, formatted TXT/Markdown, or reloadable JSON.");
            _toolTip.SetToolTip(btnLoadSnapshot, "Reload a saved JSON audit snapshot without re-scanning your drive.");
            _toolTip.SetToolTip(btnExecuteArchive, "Execute reorganization for all checked targets."); if (chkNewAbCsv != null) _toolTip.SetToolTip(chkNewAbCsv, "Automatically saves astrobin_acquisitions.csv in each sorted object folder for AstroBin Import from CSV."); if (chkArchAbCsv != null) _toolTip.SetToolTip(chkArchAbCsv, "Automatically saves astrobin_acquisitions.csv in each reorganized target folder for AstroBin Import from CSV."); _toolTip.SetToolTip(chkAutoCal, "AutoCal: Automatically copies matching Master Flats, Darks & Biases from other projects/Masters folders into targets missing Masters."); _toolTip.SetToolTip(btnAutoCalGear, "Configure AutoCal tolerances and popup settings.");
        }        private void UpdateRunButtonAppearance()
        {
            btnRun.Text = chkDryRun.Checked ? "Preview Folder Structure (Dry Run)" : "Build Project Folders && Sort Files";
            btnRun.BackColor = chkDryRun.Checked ? Color.FromArgb(46, 125, 50) : Color.FromArgb(0, 120, 215);
        }

        private void AttachFolderDrop(TextBox box, Action<string> onDropped)
        {
            box.AllowDrop = true;
            box.DragEnter += (s, e) => { e.Effect = e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None; };
            box.DragDrop += (s, e) => {
                var items = e.Data.GetData(DataFormats.FileDrop) as string[];
                if (items != null && items.Length > 0)
                {
                    string p = Directory.Exists(items[0]) ? items[0] : Path.GetDirectoryName(items[0]);
                    if (!string.IsNullOrWhiteSpace(p) && Directory.Exists(p)) { box.Text = p; if (onDropped != null) onDropped(p); }
                }
            };
        }

        private void HandleDragEnter(object sender, DragEventArgs e) { e.Effect = e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None; }
        private void HandleDragDrop(object sender, DragEventArgs e) { var d = e.Data.GetData(DataFormats.FileDrop) as string[]; if (d != null && d.Length > 0) AddDroppedOrPickedPaths(d); }

        private void AddDroppedOrPickedPaths(IEnumerable<string> paths)
        {
            var validExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".fit", ".fits", ".fts", ".xisf" };
            string firstParent = null;
            foreach (string rawPath in paths)
            {
                if (Directory.Exists(rawPath)) { if (!_lightFolders.Contains(rawPath)) _lightFolders.Add(rawPath); if (firstParent == null) firstParent = Path.GetDirectoryName(rawPath) ?? rawPath; }
                else if (File.Exists(rawPath) && validExts.Contains(Path.GetExtension(rawPath))) { if (!_lightFilesList.Contains(rawPath)) _lightFilesList.Add(rawPath); if (firstParent == null) firstParent = Path.GetDirectoryName(rawPath) ?? ""; }
            }
            if (!string.IsNullOrWhiteSpace(firstParent)) { _sessionDir = firstParent; if (string.IsNullOrWhiteSpace(txtDest.Text)) txtDest.Text = firstParent; }
            UpdateLightsDisplay();
        }

        private void LoadAppSettings()
        {
            _isLoadingSettings = true;
            var s = new AppSettings();
            if (File.Exists(_settingsFile)) { try { s = new JavaScriptSerializer().Deserialize<AppSettings>(File.ReadAllText(_settingsFile, Encoding.UTF8)) ?? new AppSettings(); } catch { } }
            chkCopyLights.Checked = s.CopyLights; chkRecurse.Checked = s.Recurse;
            chkCopyFlats.Checked = s.CopyFlats; chkCopyBiases.Checked = s.CopyBiases;
            chkAutoMatchCal.Checked = s.AutoMatchCal; chkDryRun.Checked = s.DryRun;
            txtBaseDir.Text = s.DefaultBase ?? ""; _sessionDir = txtBaseDir.Text;
            txtArchiveRoot.Text = !string.IsNullOrWhiteSpace(s.ArchiveRoot) ? s.ArchiveRoot : txtBaseDir.Text;
            txtIgnoreFolders.Text = s.IgnoreFolders ?? "Biases, Darks, Flats, Masters, Folder Groups for PI, Folder Groups For Siril";
            if (s.RotationTolerance >= 0.1 && s.RotationTolerance <= 15.0) numRotTol.Value = (decimal)s.RotationTolerance; if (s.DarkTempTol >= 0.5 && s.DarkTempTol <= 15.0) numDarkTempTol.Value = (decimal)s.DarkTempTol;
            if (s.DateWindowDays >= 1 && s.DateWindowDays <= 90) numDateDays.Value = s.DateWindowDays;
            if (s.GroupingModeIndex >= 0 && s.GroupingModeIndex < cmbGroupMode.Items.Count) cmbGroupMode.SelectedIndex = s.GroupingModeIndex;
            chkFlattenPI.Checked = true; chkPruneEmpty.Checked = s.PruneEmptyFolders; chkEnableGlobalDelete.Checked = s.EnableGlobalDelete; if (chkNewAbCsv != null) chkNewAbCsv.Checked = s.ExportAstroBinCsv; if (chkArchAbCsv != null) chkArchAbCsv.Checked = s.ExportAstroBinCsv; if (s.AstroBinFilterIds != null) _abFilterIds = new Dictionary<string, string>(s.AstroBinFilterIds, StringComparer.OrdinalIgnoreCase);
            if (s.CopyDarksList != null && s.CopyDarksList.Count > 0)
            {
                while (_darkRows.Count > 1) RemoveDarkSetRow(_darkRows[_darkRows.Count - 1]);
                _darkRows[0].CopyCheckBox.Checked = s.CopyDarksList[0];
                for (int i = 1; i < s.CopyDarksList.Count; i++) AddDarkSetRow(s.CopyDarksList[i], true);
            }
            UpdateRunButtonAppearance();
            if (s.UseSirilNew && rbNewSiril != null) rbNewSiril.Checked = true;
            if (s.UseSirilArchive && rbArchSiril != null) rbArchSiril.Checked = true;
            if (chkArchiveDryRun != null) chkArchiveDryRun.Checked = s.ArchiveDryRun; _darkMode = s.DarkMode; ApplyTheme(); if (chkAutoCal != null) chkAutoCal.Checked = s.AutoCalEnabled; _acShowPopup = s.AutoCalShowPopup; if (s.AutoCalRotTol > 0) _acRotTol = s.AutoCalRotTol; if (s.AutoCalMaxDays > 0) _acMaxDays = s.AutoCalMaxDays; if (s.AutoCalTempTol > 0) _acTempTol = s.AutoCalTempTol; _acExpPct = s.AutoCalExpTolPct;
            if (s.ActiveTabIndex >= 0 && s.ActiveTabIndex < tabMain.TabPages.Count) tabMain.SelectedIndex = s.ActiveTabIndex;
            if (s.WinWidth >= 1200 && s.WinHeight >= 680) ClientSize = new Size(s.WinWidth, s.WinHeight);
            _isLoadingSettings = false;
        }

        private void SaveAppSettings()
        {
            if (_isLoadingSettings) return;
            try
            {
                var s = new AppSettings {
                    CopyLights = chkCopyLights.Checked, Recurse = chkRecurse.Checked,
                    CopyDarksList = _darkRows.Select(r => r.CopyCheckBox.Checked).ToList(),
                    CopyFlats = chkCopyFlats.Checked, CopyBiases = chkCopyBiases.Checked,
                    AutoMatchCal = chkAutoMatchCal.Checked, DryRun = chkDryRun.Checked,
                    UseSirilNew = rbNewSiril != null && rbNewSiril.Checked,
                    UseSirilArchive = rbArchSiril != null && rbArchSiril.Checked,
                    ArchiveDryRun = chkArchiveDryRun != null && chkArchiveDryRun.Checked, DarkMode = _darkMode, AutoCalEnabled = chkAutoCal != null && chkAutoCal.Checked, AutoCalShowPopup = _acShowPopup, AutoCalRotTol = _acRotTol, AutoCalMaxDays = _acMaxDays, AutoCalTempTol = _acTempTol, AutoCalExpTolPct = _acExpPct,
                    ActiveTabIndex = tabMain != null ? tabMain.SelectedIndex : 0,
                    WinWidth = ClientSize.Width, WinHeight = ClientSize.Height,
                    DefaultBase = txtBaseDir.Text.Trim(), ArchiveRoot = txtArchiveRoot.Text.Trim(),
                    RotationTolerance = (double)numRotTol.Value, DarkTempTol = (double)numDarkTempTol.Value, DateWindowDays = (int)numDateDays.Value,
                    GroupingModeIndex = cmbGroupMode.SelectedIndex, FlattenPI = chkFlattenPI.Checked,
                    PruneEmptyFolders = chkPruneEmpty.Checked, EnableGlobalDelete = chkEnableGlobalDelete.Checked, ExportAstroBinCsv = chkNewAbCsv != null && chkNewAbCsv.Checked, AstroBinFilterIds = new Dictionary<string, string>(_abFilterIds),
                    IgnoreFolders = txtIgnoreFolders.Text.Trim()
                };
                File.WriteAllText(_settingsFile, new JavaScriptSerializer().Serialize(s), Encoding.UTF8);
            }
            catch { }
        }        private string SelectExplorerFolder(string title, string startDir)
        {
            using (var dialog = new OpenFileDialog { Title = title, ValidateNames = false, CheckFileExists = false, CheckPathExists = true, FileName = "Select This Folder" })
            {
                if (!string.IsNullOrWhiteSpace(startDir) && Directory.Exists(startDir)) dialog.InitialDirectory = startDir;
                if (dialog.ShowDialog() == DialogResult.OK)
                {
                    string picked = Path.GetDirectoryName(dialog.FileName);
                    if (!string.IsNullOrWhiteSpace(picked) && Directory.Exists(picked)) return picked;
                }
            }
            return null;
        }

        private string[] SelectAstroFiles(string title, string startDir)
        {
            using (var dialog = new OpenFileDialog { Title = title, Multiselect = true, Filter = "Astro Files (*.fit;*.fits;*.fts;*.xisf)|*.fit;*.fits;*.fts;*.xisf|All Files (*.*)|*.*" })
            {
                if (!string.IsNullOrWhiteSpace(startDir) && Directory.Exists(startDir)) dialog.InitialDirectory = startDir;
                if (dialog.ShowDialog() == DialogResult.OK) return dialog.FileNames;
            }
            return new string[0];
        }

        private static AstroMetadata GetAstroMetadata(string filePath)
        {
            string ext = Path.GetExtension(filePath).ToLowerInvariant();
            string baseName = Path.GetFileNameWithoutExtension(filePath);
            string lowerName = baseName.ToLowerInvariant(), lowerPath = filePath.ToLowerInvariant();
            bool isXisf = ext == ".xisf";
            int maxRead = isXisf ? 32768 : 4096;
            byte[] buffer = new byte[maxRead];
            int bytesRead = 0;
            try { using (var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) bytesRead = fs.Read(buffer, 0, maxRead); } catch { }

            string header = bytesRead > 0 ? Encoding.UTF8.GetString(buffer, 0, bytesRead) : "";
            string obj = isXisf ? ExtractXisfVal(header, "OBJECT|OBJNAME|TARGET|TARGNAME") : ExtractFitsStr(header, "OBJECT|OBJNAME|TARGET|TARGNAME");
            string filter = isXisf ? ExtractXisfVal(header, "FILTER|FILTER1|FILTNAME|INSFLNAM") : ExtractFitsStr(header, "FILTER|FILTER1|FILTNAME|INSFLNAM");
            string exp = isXisf ? ExtractXisfNum(header, "EXPTIME|EXPOSURE") : ExtractFitsNum(header, "EXPTIME|EXPOSURE");
            string imgType = isXisf ? ExtractXisfVal(header, "IMAGETYP|FRAMETYP") : ExtractFitsStr(header, "IMAGETYP|FRAMETYP");
            string dateStr = isXisf ? ExtractXisfVal(header, "DATE-OBS|DATE_OBS") : ExtractFitsStr(header, "DATE-OBS|DATE_OBS");
            string rotStr = isXisf ? ExtractXisfVal(header, "ANGLE|ROTATANG|POSANG|CROTA2|SKYPA") : ExtractFitsRaw(header, "ANGLE|ROTATANG|POSANG|CROTA2|SKYPA");
            string sw = isXisf ? ExtractXisfVal(header, "SWCREATE|CREATOR|PROGRAM") : ExtractFitsStr(header, "SWCREATE|CREATOR|PROGRAM");
            string tStr = isXisf ? ExtractXisfVal(header, "CCD-TEMP|SET-TEMP|CCDTEMP") : ExtractFitsRaw(header, "CCD-TEMP|SET-TEMP|CCDTEMP");
            string gStr = isXisf ? ExtractXisfVal(header, "GAIN|EGAIN") : ExtractFitsRaw(header, "GAIN|EGAIN");
            int nCombine = 1; int.TryParse(isXisf ? ExtractXisfVal(header, "NCOMBINE|STACKCNT") : ExtractFitsRaw(header, "NCOMBINE|STACKCNT"), out nCombine);

            DateTime? parsedDate = null;
            DateTime dt;
            if (!string.IsNullOrWhiteSpace(dateStr) && DateTime.TryParse(dateStr.Trim('\''), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out dt)) parsedDate = dt;
            if (!parsedDate.HasValue) {
                var mFnDate = Regex.Match(baseName, @"(20\d{2})[-_]?(\d{2})[-_]?(\d{2})");
                if (mFnDate.Success && DateTime.TryParseExact(mFnDate.Groups[1].Value + mFnDate.Groups[2].Value + mFnDate.Groups[3].Value, "yyyyMMdd", CultureInfo.InvariantCulture, DateTimeStyles.None, out dt)) parsedDate = dt;
            }

            double? parsedAngle = null; double ang;
            if (!string.IsNullOrWhiteSpace(rotStr) && double.TryParse(rotStr.Trim('\''), NumberStyles.Float, CultureInfo.InvariantCulture, out ang)) parsedAngle = Math.Round(((ang % 360) + 360) % 360, 2);
            if (!parsedAngle.HasValue) {
                var mFnAng = Regex.Match(baseName, @"(?:^|[_\-\s])(\d+(?:\.\d+)?)deg(?:$|[_\-\s])", RegexOptions.IgnoreCase);
                if (mFnAng.Success && double.TryParse(mFnAng.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out ang)) parsedAngle = Math.Round(((ang % 360) + 360) % 360, 2);
            }

            bool isMaster = (imgType ?? "").ToLowerInvariant().Contains("master")
                || Regex.IsMatch(lowerName, @"^(master[-_]?(flat|dark|bias|offset|light)|pp_(flat|dark|bias)_stacked|(flat|dark|bias)_stacked|mf-|md-|mb-|bpm-|ln_reference_light)")
                || (nCombine > 1 && (lowerPath.Contains(@"\master") || lowerPath.Contains(@"\masters")));

            string masterSoftware = !isMaster ? "" : (isXisf || (sw ?? "").ToLowerInvariant().Contains("pixinsight") ? "PixInsight" : (lowerName.Contains("_stacked") ? "Siril" : (Regex.IsMatch(lowerName, @"^(mf-|md-|mb-|bpm-)") ? "APP" : (lowerName.Contains("masteroffset") ? "DSS" : "Master"))));

            if (string.IsNullOrWhiteSpace(filter)) { var mF = Regex.Match(baseName, @"(?:^|[_\-\s])(?:FILTER[-_])?(Ha|H-alpha|OIII|O3|SII|S2|Lum|Luminance|Red|Green|Blue|UVIR|IRCut|DualBand|H|O|S|L|R|G|B)(?:$|[_\-\s])", RegexOptions.IgnoreCase); filter = mF.Success ? mF.Groups[1].Value : "NoFilter"; }
            if (string.IsNullOrWhiteSpace(exp)) { var mE = Regex.Match(baseName, @"(?:^|[_\-\s])(?:EXPOSURE[-_])?(\d+(?:\.\d+)?)s(?:$|[_\-\s])", RegexOptions.IgnoreCase); double v; exp = (mE.Success && double.TryParse(mE.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v)) ? ((v % 1 == 0) ? ((int)v) + "s" : v + "s") : "UnknownExp"; }
            if (string.IsNullOrWhiteSpace(obj)) obj = "Unknown_Object";

            double? parsedTemp = null; double tv;
            if (!string.IsNullOrWhiteSpace(tStr) && double.TryParse(tStr.Trim('\''), NumberStyles.Float, CultureInfo.InvariantCulture, out tv)) parsedTemp = Math.Round(tv, 1);
            string bStr = isXisf ? ExtractXisfVal(header, "XBINNING|BINNING") : ExtractFitsRaw(header, "XBINNING|BINNING"); int pBin = 1; double bv; if (!string.IsNullOrWhiteSpace(bStr) && double.TryParse(bStr.Trim('\''), NumberStyles.Float, CultureInfo.InvariantCulture, out bv) && bv >= 1 && bv <= 4) pBin = (int)Math.Round(bv); int? parsedGain = null; double gv;
            if (!string.IsNullOrWhiteSpace(gStr) && double.TryParse(gStr.Trim('\''), NumberStyles.Float, CultureInfo.InvariantCulture, out gv)) parsedGain = (int)Math.Round(gv);
            return new AstroMetadata { ObjectName = Regex.Replace(obj, @"[\\/:*?""<>|]", "_"), Filter = Regex.Replace(filter, @"[\\/:*?""<>|]", "_"), Exposure = exp, ImageType = imgType ?? "", DateObs = parsedDate, RotationAngle = parsedAngle, IsMaster = isMaster, MasterSoftware = masterSoftware, SensorTemp = parsedTemp, Gain = parsedGain, Binning = pBin };
        }        private static string ExtractXisfVal(string h, string k) { var m = Regex.Match(h, @"name=""(?:" + k + @")""[^>]*value=""([^""]+)"""); return m.Success ? m.Groups[1].Value.Trim().Trim('\'') : null; }
        private static string ExtractXisfNum(string h, string k) { var m = Regex.Match(h, @"name=""(?:" + k + @")""[^>]*value=""'?([0-9.+-Ee]+)'?"""); double v; return (m.Success && double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v)) ? ((v % 1 == 0) ? ((int)v) + "s" : v + "s") : null; }
        private static string ExtractFitsStr(string h, string k) { var m = Regex.Match(h, @"(?:" + k + @")\s*=\s*'([^']+)'"); return m.Success ? m.Groups[1].Value.Trim() : null; }
        private static string ExtractFitsRaw(string h, string k) { var m = Regex.Match(h, @"(?:" + k + @")\s*=\s*'?([0-9.+-Ee]+)'?"); return m.Success ? m.Groups[1].Value.Trim() : null; }
        private static string ExtractFitsNum(string h, string k) { string r = ExtractFitsRaw(h, k); double v; return (r != null && double.TryParse(r, NumberStyles.Float, CultureInfo.InvariantCulture, out v)) ? ((v % 1 == 0) ? ((int)v) + "s" : v + "s") : null; }

        private List<FileInfo> GetQueuedLightItems()
        {
            var items = new List<FileInfo>(); var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var validExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".fit", ".fits", ".fts", ".xisf" };
            var opt = chkRecurse.Checked ? System.IO.SearchOption.AllDirectories : System.IO.SearchOption.TopDirectoryOnly;
            foreach (string f in _lightFolders) if (Directory.Exists(f)) foreach (string p in Directory.EnumerateFiles(f, "*.*", opt)) if (validExts.Contains(Path.GetExtension(p)) && seen.Add(p)) items.Add(new FileInfo(p));
            foreach (string p in _lightFilesList) if (File.Exists(p) && seen.Add(p)) items.Add(new FileInfo(p));
            return items;
        }

        private int _previewSeq = 0;
        private async void UpdateLightsDisplay()
        {
            if (_lightFolders.Count == 0 && _lightFilesList.Count == 0) {
                txtLights.Text = ""; lblLightsCount.Text = "0 Light file(s) selected";
                if (lblQueueSummary != null) lblQueueSummary.Text = "Live Queue Summary: Drop or select Light frames to preview Targets, Filters, Exposures, Temp & Gain.";
                return;
            }
            var items = GetQueuedLightItems();
            txtLights.Text = (_lightFolders.Count == 1 && _lightFilesList.Count == 0) ? _lightFolders[0] : string.Format("{0} folder(s), {1} file(s)", _lightFolders.Count, _lightFilesList.Count);
            lblLightsCount.Text = string.Format("{0} Light file(s) selected", items.Count);
            if (lblQueueSummary == null || items.Count == 0) return;
            int seq = ++_previewSeq;
            lblQueueSummary.Text = string.Format("Scanning headers for {0} Light frame(s)...", items.Count);
            var summary = await Task.Run(() => {
                var objs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                var filts = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                var exps = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                var temps = new HashSet<string>(); var gains = new HashSet<string>();
                int step = Math.Max(1, items.Count / 60);
                for (int i = 0; i < items.Count; i += step) {
                    var m = GetAstroMetadata(items[i].FullName);
                    objs.Add(m.ObjectName); filts.Add(m.Filter); exps.Add(m.Exposure);
                    if (m.SensorTemp.HasValue) temps.Add(m.SensorTemp.Value.ToString("0.#") + "°C");
                    if (m.Gain.HasValue) gains.Add("Gain " + m.Gain.Value);
                }
                string tg = (temps.Count > 0 || gains.Count > 0) ? "  |  Sensor: " + string.Join("/", temps.Concat(gains)) : "";
                return string.Format("Targets: {0}  |  Filters: {1}  |  Exposures: {2}{3}", string.Join(", ", objs), string.Join(", ", filts), string.Join(", ", exps), tg);
            });
            if (seq == _previewSeq) lblQueueSummary.Text = summary;
        }

        private static string GetObjectProjectRoot(string baseDest, string objName)
        {
            string cleanDest = baseDest.TrimEnd('\\', '/'); string leaf = Path.GetFileName(cleanDest) ?? "";
            return Regex.Replace(leaf, @"[\s_]+", "").ToLowerInvariant() == Regex.Replace(objName, @"[\s_]+", "").ToLowerInvariant() ? cleanDest : Path.Combine(cleanDest, objName);
        }

                private static string GetDuplicateSignature(string filePath, AstroMetadata meta = null)
        {
            long len = 0;
            try { len = new FileInfo(filePath).Length; } catch { }
            if (meta != null && meta.DateObs.HasValue)
                return "DATE|" + meta.DateObs.Value.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fff") + "|" + len;
            try {
                using (var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                using (var sha = SHA256.Create()) {
                    int maxBytes = (int)Math.Min(65536, fs.Length);
                    byte[] buf = new byte[maxBytes];
                    int read = fs.Read(buf, 0, maxBytes);
                    byte[] hash = sha.ComputeHash(buf, 0, read);
                    return "SHA|" + BitConverter.ToString(hash).Replace("-", "") + "|" + len;
                }
            } catch {
                return "NAME|" + Path.GetFileName(filePath) + "|" + len;
            }
        }

        private static readonly Dictionary<string, HashSet<string>> _destSigCache = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);

        private static HashSet<string> GetDestSignatures(string destDir)
        {
            HashSet<string> set;
            if (!_destSigCache.TryGetValue(destDir, out set)) {
                set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                if (Directory.Exists(destDir)) {
                    foreach (string existing in Directory.EnumerateFiles(destDir)) {
                        try { set.Add(GetDuplicateSignature(existing, GetAstroMetadata(existing))); } catch { }
                    }
                }
                _destSigCache[destDir] = set;
            }
            return set;
        }

                private Dictionary<string, string> _abFilterIds = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        private CheckBox chkNewAbCsv, chkArchAbCsv;
                private static string CanonicalFilterKey(string f) {
            string u = (f ?? "").Trim().ToUpperInvariant();
            if (u == "H" || u == "HA" || u == "H-ALPHA" || u == "HALPHA") return "HA";
            if (u == "O" || u == "O3" || u == "OIII") return "OIII";
            if (u == "S" || u == "S2" || u == "SII") return "SII";
            if (u == "L" || u == "LUM" || u == "LUMINANCE") return "LUM";
            if (u == "R" || u == "RED") return "RED";
            if (u == "G" || u == "GREEN") return "GREEN";
            if (u == "B" || u == "BLUE") return "BLUE";
            return u;
        }
        private static string ResolveIdFromMap(string rawFilter, IDictionary<string, string> map) {
            string f = (rawFilter ?? "").Trim();
            if (map.ContainsKey(f) && Regex.IsMatch((map[f] ?? "").Trim(), @"^\d+$")) return map[f].Trim();
            string canon = CanonicalFilterKey(f);
            foreach (var kv in map) if (CanonicalFilterKey(kv.Key) == canon && Regex.IsMatch((kv.Value ?? "").Trim(), @"^\d+$")) return kv.Value.Trim();
            return "";
        }
        private string ResolveAstroBinFilterId(string rawFilter) { return ResolveIdFromMap(rawFilter, _abFilterIds); }
        private void WriteAstroBinCsvForFolder(string objRoot) {
            if (!Directory.Exists(objRoot)) return;
            var lights = new List<AstroMetadata>();
            int dCnt = 0, fCnt = 0, bCnt = 0, mdCnt = 0, mfCnt = 0, mbCnt = 0;
            foreach (var fi in EnumerateSafeAstroFiles(objRoot)) {
                var m = GetAstroMetadata(fi.FullName); string cat = ClassifyFileCategory(fi.FullName, m);
                if (cat == "Processed") continue;
                if (m.IsMaster) { if (cat == "MasterDark") mdCnt++; else if (cat == "MasterFlat") mfCnt++; else if (cat == "MasterBias") mbCnt++; continue; }
                if (cat == "RawLight") lights.Add(m); else if (cat == "RawDark") dCnt++; else if (cat == "RawFlat") fCnt++; else if (cat == "RawBias") bCnt++;
            }
            if (lights.Count == 0) return;
            int finalDarks = dCnt > 0 ? dCnt : (mdCnt > 0 ? 1 : 0), finalFlats = fCnt > 0 ? fCnt : (mfCnt > 0 ? 1 : 0), finalBias = bCnt > 0 ? bCnt : (mbCnt > 0 ? 1 : 0);
            var sb = new StringBuilder();
            sb.Append("date,filter,number,duration,binning,gain,sensorCooling,darks,flats,bias\n");
            foreach (var g in lights.GroupBy(l => new { D = l.DateObs.HasValue ? l.DateObs.Value.ToString("yyyy-MM-dd") : "", F = l.Filter ?? "NoFilter", E = (l.Exposure ?? "").TrimEnd('s', 'S'), B = l.Binning > 0 ? l.Binning : 1, G = l.Gain, T = l.SensorTemp })) {
                sb.Append(string.Join(",", g.Key.D, ResolveAstroBinFilterId(g.Key.F), g.Count(), g.Key.E, g.Key.B, g.Key.G.HasValue ? g.Key.G.ToString() : "", g.Key.T.HasValue ? ((int)Math.Round(g.Key.T.Value)).ToString() : "", finalDarks, finalFlats, finalBias) + "\n");
            }
            File.WriteAllText(Path.Combine(objRoot, "astrobin_acquisitions.csv"), sb.ToString(), new UTF8Encoding(false));
        }


        private void ShowNoFilterFilesDialog(List<string> noFilterPaths) {
            using (var dlg = new Form { Text = "Files Detected with 'NoFilter' (" + noFilterPaths.Count + ")", Size = new Size(760, 440), MinimumSize = new Size(520, 300), StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.Sizable, Font = new Font("Segoe UI", 9.5f) }) {
                var lbl = new Label { Text = "The following files did not contain a recognizable FILTER keyword in their header or filename:", Location = new Point(14, 12), Size = new Size(715, 22), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
                var box = new TextBox { Location = new Point(14, 38), Size = new Size(716, 312), Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Both, WordWrap = false, Font = new Font("Consolas", 9f), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, Text = noFilterPaths.Count > 0 ? string.Join(Environment.NewLine, noFilterPaths) : "No 'NoFilter' files currently cached." };
                var btnCopy = new Button { Text = "Copy List to Clipboard", Location = new Point(14, 360), Size = new Size(165, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
                btnCopy.Click += (s, e) => { if (noFilterPaths.Count > 0) Clipboard.SetText(box.Text); };
                var btnClose = new Button { Text = "Close", DialogResult = DialogResult.OK, Location = new Point(650, 360), Size = new Size(80, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
                dlg.Controls.AddRange(new Control[] { lbl, box, btnCopy, btnClose });
                dlg.ShowDialog(this);
            }
        }
        private void ShowAstroBinFilterDialog() {
            var noFilterFiles = new List<string>();
            using (var dlg = new Form { Text = "AstroBin Numeric Filter IDs", Size = new Size(540, 430), MinimumSize = new Size(480, 340), StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.Sizable, Font = new Font("Segoe UI", 9.5f) }) {
                var lblHelp = new Label { Text = "Map your FITS header filter names to numeric AstroBin Equipment IDs (hover over a filter in AstroBin Gear to see its ID in the URL):", Location = new Point(16, 12), Size = new Size(492, 38), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
                var grid = new DataGridView { Location = new Point(16, 56), Size = new Size(492, 276), AllowUserToAddRows = true, AllowUserToDeleteRows = true, RowHeadersVisible = false, AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, BackgroundColor = Color.White, Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
                grid.Columns.Add("FitsFilter", "FITS Header Filter Name"); grid.Columns.Add("AstroBinId", "AstroBin Numeric ID (e.g. 1389)");
                var btnNoFlt = new Button { Text = "View NoFilter (0)", Location = new Point(196, 344), Size = new Size(125, 30), Enabled = false, Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
                btnNoFlt.Click += (s, e) => ShowNoFilterFilesDialog(noFilterFiles);


                Action<IEnumerable<string>, bool> populateGrid = (detectedNames, pruneUnused) => {
                    var currentMap = new Dictionary<string, string>(_abFilterIds, StringComparer.OrdinalIgnoreCase);
                    foreach (DataGridViewRow gr in grid.Rows) { if (gr.IsNewRow) continue; string k = (gr.Cells[0].Value ?? "").ToString().Trim(); string v = (gr.Cells[1].Value ?? "").ToString().Trim(); if (!string.IsNullOrWhiteSpace(k) && !string.IsNullOrWhiteSpace(v)) currentMap[k] = v; }
                    var detList = detectedNames.Where(x => !string.IsNullOrWhiteSpace(x)).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
                    grid.Rows.Clear();
                    var addedKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    foreach (string name in detList) if (addedKeys.Add(name)) grid.Rows.Add(name, ResolveIdFromMap(name, currentMap));
                    if (!pruneUnused) {
                        foreach (var kv in currentMap) if (addedKeys.Add(kv.Key)) grid.Rows.Add(kv.Key, kv.Value);
                        if (addedKeys.Count == 0) foreach (var d in new[] { "Ha", "OIII", "SII", "Lum", "Red", "Green", "Blue" }) grid.Rows.Add(d, "");
                    }
                    btnNoFlt.Text = "View NoFilter (" + noFilterFiles.Count + ")"; btnNoFlt.Enabled = noFilterFiles.Count > 0;
                };
                var initialDetected = new List<string>();
                foreach (var r in _auditRows) foreach (var f in r.Files.Where(x => x.Category == "RawLight")) { string fn = (f.Meta.Filter ?? "").Trim(); if (!string.IsNullOrWhiteSpace(fn)) { initialDetected.Add(fn); if (fn.Equals("NoFilter", StringComparison.OrdinalIgnoreCase)) noFilterFiles.Add(f.FullPath); } }
                populateGrid(initialDetected, false);
                var btnScan = new Button { Text = "Detect from FITS Headers", Location = new Point(16, 344), Size = new Size(174, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
                btnScan.Click += async (s, e) => {
                    btnScan.Enabled = false; btnScan.Text = "Scanning (0)...";
                    string archPath = txtArchiveRoot.Text.Trim();
                    var qFolders = _lightFolders.Where(Directory.Exists).ToList();
                    var ignSet = new HashSet<string>(txtIgnoreFolders.Text.Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(x => x.Trim()), StringComparer.OrdinalIgnoreCase);
                    var scanRes = await Task.Run(() => {
                        var foundFilters = new HashSet<string>(StringComparer.OrdinalIgnoreCase); var noFlts = new List<string>(); var targetDirs = new List<string>();
                        if (!string.IsNullOrWhiteSpace(archPath) && Directory.Exists(archPath)) foreach (string sub in Directory.GetDirectories(archPath)) if (!ignSet.Contains(Path.GetFileName(sub))) targetDirs.Add(sub);
                        targetDirs.AddRange(qFolders); int scanned = 0;
                        foreach (string dir in targetDirs.Distinct(StringComparer.OrdinalIgnoreCase)) {
                            foreach (var fi in EnumerateSafeAstroFiles(dir)) {
                                if (fi.Extension.Equals(".xisf", StringComparison.OrdinalIgnoreCase)) continue;
                                var meta = GetAstroMetadata(fi.FullName); string cat = ClassifyFileCategory(fi.FullName, meta);
                                if (cat != "RawLight" && cat != "RawFlat") continue;
                                string flt = (meta.Filter ?? "").Trim();
                                if (!string.IsNullOrWhiteSpace(flt)) { foundFilters.Add(flt); if (flt.Equals("NoFilter", StringComparison.OrdinalIgnoreCase)) noFlts.Add(fi.FullName); }
                                if (++scanned % 250 == 0) { int c = scanned; try { dlg.BeginInvoke(new Action(() => { if (!dlg.IsDisposed) btnScan.Text = "Scanning (" + c + ")..."; })); } catch { } }
                            }
                        }
                        return Tuple.Create(foundFilters.ToList(), noFlts);
                    });
                    if (!dlg.IsDisposed) { noFilterFiles.Clear(); noFilterFiles.AddRange(scanRes.Item2); populateGrid(scanRes.Item1, true); btnScan.Text = "Detect from FITS Headers"; btnScan.Enabled = true; }
                };
                var btnOk = new Button { Text = "Save", DialogResult = DialogResult.OK, Location = new Point(340, 344), Size = new Size(80, 30), BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
                var btnCancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, Location = new Point(428, 344), Size = new Size(80, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
                dlg.Controls.AddRange(new Control[] { lblHelp, grid, btnScan, btnNoFlt, btnOk, btnCancel });
                dlg.AcceptButton = btnOk; dlg.CancelButton = btnCancel;
                if (dlg.ShowDialog(this) == DialogResult.OK) {
                    var updated = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                    foreach (DataGridViewRow r in grid.Rows) { if (r.IsNewRow) continue; string k = (r.Cells[0].Value ?? "").ToString().Trim(); string v = (r.Cells[1].Value ?? "").ToString().Trim(); if (!string.IsNullOrWhiteSpace(k) && !string.IsNullOrWhiteSpace(v)) updated[k] = v; }
                    _abFilterIds = updated; SaveAppSettings();
                }
            }
        }
        private static string GetNoonToNoonNightFolder(AstroMetadata meta, Dictionary<string, Dictionary<DateTime, string>> nightMap, string scopeKey)
        {
            if (meta == null || !meta.DateObs.HasValue) return "Night_1";
            DateTime sessionDay = meta.DateObs.Value.AddHours(-12).Date;
            Dictionary<DateTime, string> map;
            if (!nightMap.TryGetValue(scopeKey, out map)) {
                map = new Dictionary<DateTime, string>();
                nightMap[scopeKey] = map;
            }
            string label;
            if (!map.TryGetValue(sessionDay, out label)) {
                label = "Night_" + (map.Count + 1);
                map[sessionDay] = label;
            }
            return label;
        }

        private static BatchTransaction _activeTx;
        private static string TransferFile(string sourcePath, string destDir, bool copy, bool skipDuplicates = false, AstroMetadata meta = null)
        {
            Directory.CreateDirectory(destDir);
            string destFile = Path.Combine(destDir, Path.GetFileName(sourcePath));
            if (string.Equals(Path.GetFullPath(sourcePath), Path.GetFullPath(destFile), StringComparison.OrdinalIgnoreCase)) return "SAME";

            if (skipDuplicates) {
                var sigs = GetDestSignatures(destDir);
                string srcSig = GetDuplicateSignature(sourcePath, meta ?? GetAstroMetadata(sourcePath));
                if (sigs.Contains(srcSig)) return "DUPLICATE";
                sigs.Add(srcSig);

                if (File.Exists(destFile)) {
                    string stem = Path.GetFileNameWithoutExtension(sourcePath);
                    string ext = Path.GetExtension(sourcePath);
                    int n = 2;
                    while (File.Exists(destFile)) {
                        destFile = Path.Combine(destDir, string.Format("{0}_{1}{2}", stem, n++, ext));
                    }
                }
            }

            DateTime origWrite = File.GetLastWriteTime(sourcePath);
            if (copy) { File.Copy(sourcePath, destFile, true); File.SetLastWriteTime(destFile, origWrite); if (_activeTx != null) _activeTx.Ops.Add(new FileOpRecord { Type = OpType.CopyFile, SourcePath = sourcePath, DestPath = destFile }); }
            else { if (File.Exists(destFile)) { File.SetAttributes(destFile, FileAttributes.Normal); File.Delete(destFile); } File.SetAttributes(sourcePath, FileAttributes.Normal); File.Move(sourcePath, destFile); if (_activeTx != null) _activeTx.Ops.Add(new FileOpRecord { Type = OpType.MoveFile, SourcePath = sourcePath, DestPath = destFile }); }
            return "OK";
        }

        private void Log(TextBox box, string msg) { if (box.InvokeRequired) box.Invoke(new Action(() => box.AppendText(msg + Environment.NewLine))); else box.AppendText(msg + Environment.NewLine); }

        private static void GenerateSirilScript(string objRoot) {
            bool hasBias = Directory.Exists(Path.Combine(objRoot, "biases")) && Directory.EnumerateFiles(Path.Combine(objRoot, "biases")).Any();
            bool hasDark = Directory.Exists(Path.Combine(objRoot, "darks")) && Directory.EnumerateFiles(Path.Combine(objRoot, "darks")).Any();
            bool hasFlat = Directory.Exists(Path.Combine(objRoot, "flats")) && Directory.EnumerateFiles(Path.Combine(objRoot, "flats")).Any();
            var sb = new StringBuilder();
            sb.AppendLine("requires 1.2.0");
            sb.AppendLine("setext fit");
            if (hasBias) { sb.AppendLine("cd biases\r\nconvert bias -out=../process\r\ncd ../process\r\nstack bias rej 3 3 -nonorm -out=../masters/bias_stacked\r\ncd .."); }
            if (hasDark) { sb.AppendLine("cd darks\r\nconvert dark -out=../process\r\ncd ../process\r\nstack dark rej 3 3 -nonorm -out=../masters/dark_stacked\r\ncd .."); }
            if (hasFlat) {
                sb.AppendLine("cd flats\r\nconvert flat -out=../process\r\ncd ../process");
                sb.AppendLine(hasBias ? "calibrate flat -bias=../masters/bias_stacked\r\nstack pp_flat rej 3 3 -norm=mul -out=../masters/pp_flat_stacked" : "stack flat rej 3 3 -norm=mul -out=../masters/pp_flat_stacked");
                sb.AppendLine("cd ..");
            }
            sb.AppendLine("cd lights\r\nconvert light -out=../process\r\ncd ../process");
            string calCmd = "calibrate light" + (hasDark ? " -dark=../masters/dark_stacked" : "") + (hasFlat ? " -flat=../masters/pp_flat_stacked" : "") + (hasDark ? " -cc=dark" : "") + " -cfa -equalize_cfa -debayer";
            sb.AppendLine(calCmd);
            sb.AppendLine("register pp_light\r\nstack r_pp_light rej 3 3 -norm=addscale -output_norm -rgb_equal -out=../result");
            sb.AppendLine("cd ..\r\nclose");
            Directory.CreateDirectory(Path.Combine(objRoot, "masters"));
            File.WriteAllText(Path.Combine(objRoot, "Siril_Preprocess.ssf"), sb.ToString(), Encoding.ASCII);
        }

        private async Task RunOrganizerAsync()
        {
            SaveAppSettings(); string dest = txtDest.Text.Trim();
            if ((_lightFolders.Count == 0 && _lightFilesList.Count == 0) || string.IsNullOrWhiteSpace(dest)) { MessageBox.Show("Select Lights and a Destination Folder.", "Missing Input", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
            txtLog.Clear(); var allLights = GetQueuedLightItems(); _activeTx = new BatchTransaction { Description = "Sort " + allLights.Count + " Lights" }; if (allLights.Count == 0) { Log(txtLog, "No .fit/.fits/.fts/.xisf files found."); return; }
            btnRun.Enabled = false; progressBar.Value = 0; progressBar.Maximum = allLights.Count;
            bool isDry = chkDryRun.Checked, autoM = chkAutoMatchCal.Checked, copyL = chkCopyLights.Checked, isSiril = rbNewSiril.Checked; double tempTol = (double)numDarkTempTol.Value;
            var darkSets = _darkRows.Select(r => Tuple.Create(r.Files, r.CopyCheckBox.Checked)).ToList();
            var flatFiles = _flatFiles; bool copyF = chkCopyFlats.Checked; var biasFiles = _biasFiles; bool copyB = chkCopyBiases.Checked;

            await Task.Run(() => {
                var roots = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                var exps = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);
                var temps = new Dictionary<string, List<double>>(StringComparer.OrdinalIgnoreCase);
                var gains = new Dictionary<string, HashSet<int>>(StringComparer.OrdinalIgnoreCase);
                var filts = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);
                var nightMap = new Dictionary<string, Dictionary<DateTime, string>>(StringComparer.OrdinalIgnoreCase);
                var parsedLights = allLights.Select(f => new { File = f, Meta = GetAstroMetadata(f.FullName) })
                    .OrderBy(x => x.Meta.DateObs ?? DateTime.MaxValue)
                    .ThenBy(x => x.File.Name)
                    .ToList();
                _destSigCache.Clear(); int count = 0;
                foreach (var item in parsedLights) {
                    var file = item.File; var meta = item.Meta; string objRoot = GetObjectProjectRoot(dest, meta.ObjectName); roots[meta.ObjectName] = objRoot;
                    if (!exps.ContainsKey(objRoot)) exps[objRoot] = new HashSet<string>(StringComparer.OrdinalIgnoreCase); exps[objRoot].Add(meta.Exposure);
                    if (meta.SensorTemp.HasValue) { if (!temps.ContainsKey(objRoot)) temps[objRoot] = new List<double>(); temps[objRoot].Add(meta.SensorTemp.Value); }
                    if (meta.Gain.HasValue) { if (!gains.ContainsKey(objRoot)) gains[objRoot] = new HashSet<int>(); gains[objRoot].Add(meta.Gain.Value); }
                    if (!filts.ContainsKey(objRoot)) filts[objRoot] = new HashSet<string>(StringComparer.OrdinalIgnoreCase); filts[objRoot].Add(meta.Filter);
                    string nightDir = GetNoonToNoonNightFolder(meta, nightMap, objRoot + "|" + meta.Filter);
                    if (!isDry) {
                        Directory.CreateDirectory(Path.Combine(objRoot, isSiril ? "process" : "Stacked"));
                        string res = TransferFile(file.FullName, isSiril ? Path.Combine(objRoot, "lights") : Path.Combine(objRoot, "Frames", "Lights", meta.Filter, nightDir, meta.Exposure), copyL, true, meta);
                        if (res == "DUPLICATE") Log(txtLog, string.Format("  [SKIPPED Duplicate Light] {0} -> already exists in {1}", file.Name, Path.GetFileName(objRoot)));
                    }
                    int c = ++count; Invoke(new Action(() => progressBar.Value = c));
                }
                var rootList = roots.Values.ToList();
                for (int i = 0; i < rootList.Count; i++) {
                    string objRoot = rootList[i], framesDir = Path.Combine(objRoot, "Frames"); bool isLast = (i == rootList.Count - 1);
                                        foreach (var set in darkSets) if (set.Item1.Length > 0) foreach (string d in set.Item1) if (File.Exists(d)) {
                        var dm = GetAstroMetadata(d);
                        bool expOk = exps[objRoot].Contains(dm.Exposure);
                        bool tempOk = !dm.SensorTemp.HasValue || !temps.ContainsKey(objRoot) || temps[objRoot].Any(lt => Math.Abs(lt - dm.SensorTemp.Value) <= tempTol);
                        bool gainOk = !dm.Gain.HasValue || !gains.ContainsKey(objRoot) || gains[objRoot].Contains(dm.Gain.Value);
                        if (!autoM || (expOk && tempOk && gainOk)) {
                            Log(txtLog, string.Format("  [MATCHED Dark] {0} -> {1}", Path.GetFileName(d), Path.GetFileName(objRoot)));
                            if (!isDry) TransferFile(d, isSiril ? Path.Combine(objRoot, "darks") : Path.Combine(framesDir, "Darks", dm.Exposure), set.Item2 || !isLast);
                        } else {
                            string why = !expOk ? "Exposure (" + dm.Exposure + ")" : (!tempOk ? "Temp (" + dm.SensorTemp + "°C)" : "Gain (" + dm.Gain + ")");
                            Log(txtLog, string.Format("  [SKIPPED Dark] {0} — Mismatched {1}", Path.GetFileName(d), why));
                        }
                    }
                    if (!isDry && isSiril) { GenerateSirilScript(objRoot); Log(txtLog, "  [SIRIL] Generated Siril_Preprocess.ssf in " + Path.GetFileName(objRoot)); }
                    if (flatFiles.Length > 0) foreach (string f in flatFiles) if (File.Exists(f)) { var fm = GetAstroMetadata(f); if ((!autoM || filts[objRoot].Contains(fm.Filter)) && !isDry) TransferFile(f, rbNewSiril.Checked ? Path.Combine(objRoot, "flats") : Path.Combine(framesDir, "Flats", fm.Filter), copyF || !isLast); }
                    if (biasFiles.Length > 0) foreach (string b in biasFiles) if (File.Exists(b) && !isDry) TransferFile(b, Path.Combine(framesDir, "Biases"), copyB || !isLast); if (!isDry && chkNewAbCsv.Checked) { WriteAstroBinCsvForFolder(objRoot); Log(txtLog, "  [AstroBin CSV] Saved astrobin_acquisitions.csv in " + Path.GetFileName(objRoot)); }
                }
            });
            if (!isDry && _activeTx != null) { _newUndoMgr.Record(_activeTx); RefreshArrowButtons(); } _activeTx = null; Log(txtLog, isDry ? "Dry-run preview complete." : "All done! Project structure is ready.");
            btnRun.Enabled = true;
        }        private static IEnumerable<FileInfo> EnumerateSafeAstroFiles(string rootDir)
        {
            var validExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".fit", ".fits", ".fts", ".xisf" };
            var stack = new Stack<string>(); stack.Push(rootDir);
            while (stack.Count > 0) {
                string current = stack.Pop();
                if ((Path.GetFileName(current) ?? "").EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)) continue;
                string[] subDirs = new string[0], files = new string[0];
                try { subDirs = Directory.GetDirectories(current); } catch { }
                try { files = Directory.GetFiles(current); } catch { }
                foreach (string d in subDirs) stack.Push(d);
                foreach (string f in files) if (validExts.Contains(Path.GetExtension(f))) yield return new FileInfo(f);
            }
        }

        private static string ClassifyFileCategory(string fullPath, AstroMetadata meta)
        {
            string lowerName = Path.GetFileNameWithoutExtension(fullPath).ToLowerInvariant(), lowerPath = fullPath.ToLowerInvariant(), imgType = (meta.ImageType ?? "").ToLowerInvariant();
            if (Regex.IsMatch(lowerName, @"^(masterlight|ln_reference_light|composed|starless|rgb_stars|integration)")) return "Processed";
            if (imgType.Contains("flat") || lowerName.Contains("flat") || lowerPath.Contains(@"\flats\") || lowerPath.Contains(@"\flat\")) return meta.IsMaster ? "MasterFlat" : "RawFlat";
            if (imgType.Contains("dark") || lowerName.Contains("dark") || lowerPath.Contains(@"\darks\") || lowerPath.Contains(@"\dark\")) return meta.IsMaster ? "MasterDark" : "RawDark";
            if (imgType.Contains("bias") || imgType.Contains("offset") || lowerName.Contains("bias") || lowerName.Contains("offset") || lowerPath.Contains(@"\biases\") || lowerPath.Contains(@"\bias\")) return meta.IsMaster ? "MasterBias" : "RawBias";
            if (Path.GetExtension(fullPath).Equals(".xisf", StringComparison.OrdinalIgnoreCase) && !meta.IsMaster) return "Processed";
            if (imgType.Contains("light") || lowerName.StartsWith("light_") || lowerPath.Contains(@"\lights\") || lowerPath.Contains(@"\night")) return "RawLight";
            return "RawLight";
        }

        private async Task ScanArchiveAsync()
        {
            SaveAppSettings(); string root = txtArchiveRoot.Text.Trim();
            if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root)) { MessageBox.Show("Select a valid Archive Root Folder first.", "Invalid Folder", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
            btnScanArchive.Enabled = false; btnExecuteArchive.Enabled = false; txtArchiveLog.Clear(); _auditRows.Clear();

            var ignoreSet = new HashSet<string>(txtIgnoreFolders.Text.Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(x => x.Trim()), StringComparer.OrdinalIgnoreCase);
            var targetDirs = Directory.GetDirectories(root).Where(d => !ignoreSet.Contains(Path.GetFileName(d)) && !Path.GetFileName(d).EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)).OrderBy(d => Path.GetFileName(d)).ToList();

            var swScan = Stopwatch.StartNew();
            string curScanTarget = "Starting...";
            var uiTimer = new System.Windows.Forms.Timer { Interval = 200 };
            uiTimer.Tick += (ts, te) => { lblStorageSummary.Text = string.Format("{0}  |  Elapsed: {1:0.0}s", curScanTarget, swScan.Elapsed.TotalSeconds); };
            uiTimer.Start();

            pbArchive.Value = 0; pbArchive.Maximum = Math.Max(1, targetDirs.Count);
            Log(txtArchiveLog, string.Format("Scanning {0} target folder(s) in {1}...", targetDirs.Count, root));

            var results = await Task.Run(() => {
                var rows = new List<TargetAuditRow>(); int idx = 0;
                foreach (string dir in targetDirs) {
                    curScanTarget = string.Format("Scanning ({0}/{1}): {2}...", idx + 1, targetDirs.Count, Path.GetFileName(dir));
                    rows.Add(AnalyzeSingleTargetFolder(dir));
                    int c = ++idx; Invoke(new Action(() => pbArchive.Value = c));
                }
                return rows;
            });

            uiTimer.Stop(); uiTimer.Dispose(); swScan.Stop();
            foreach (var r in results) _auditRows.Add(r);
            RecomputeFlatGroups();
            UpdateStorageSummaryLabel();
            int totalFiles = _auditRows.Sum(r => r.Files.Count);
            string elapsedStr = swScan.Elapsed.TotalMinutes >= 1.0 ? string.Format("{0}m {1:0.0}s", (int)swScan.Elapsed.TotalMinutes, swScan.Elapsed.Seconds + (swScan.Elapsed.Milliseconds / 1000.0)) : string.Format("{0:0.00}s", swScan.Elapsed.TotalSeconds);
            lblStorageSummary.Text += string.Format("  |  Scan Time: {0} ({1:N0} files)", elapsedStr, totalFiles);
            Log(txtArchiveLog, string.Format("Audit complete in {0} ({1:N0} files scanned across {2} targets).", elapsedStr, totalFiles, _auditRows.Count));
            btnScanArchive.Enabled = true; btnExecuteArchive.Enabled = _auditRows.Count > 0;
        }        private static TargetAuditRow AnalyzeSingleTargetFolder(string targetDir)
        {
            var row = new TargetAuditRow { TargetFolder = Path.GetFileName(targetDir), FullPath = targetDir, HasPIFolder = Directory.GetDirectories(targetDir).Any(d => Path.GetFileName(d).Equals("PI", StringComparison.OrdinalIgnoreCase)) };
            var allFiles = EnumerateSafeAstroFiles(targetDir).ToList();
            var scannedItems = new ScannedFileItem[allFiles.Count];
            Parallel.For(0, allFiles.Count, new ParallelOptions { MaxDegreeOfParallelism = 6 }, i => {
                var fi = allFiles[i]; string ln = Path.GetFileNameWithoutExtension(fi.Name).ToLowerInvariant(), lp = fi.FullName.ToLowerInvariant();
                bool isXisf = fi.Extension.Equals(".xisf", StringComparison.OrdinalIgnoreCase);
                bool obviousBias = !isXisf && (ln.StartsWith("bias_") || lp.Contains(@"\biases\")) && !ln.Contains("master");
                bool obviousDark = !isXisf && (ln.StartsWith("dark_") || lp.Contains(@"\darks\")) && !ln.Contains("master");
                bool obviousProc = Regex.IsMatch(ln, @"^(masterlight|ln_reference_light|composed|starless|rgb_stars|integration)");
                AstroMetadata meta;
                if (obviousBias || obviousDark || obviousProc) {
                    var mExp = Regex.Match(ln, @"(?:^|[_\-\s])(\d+(?:\.\d+)?)s(?:$|[_\-\s])");
                    double expVal; string normExp = (mExp.Success && double.TryParse(mExp.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out expVal)) ? ((expVal % 1 == 0) ? ((int)expVal) + "s" : expVal + "s") : "UnknownExp";
                    meta = new AstroMetadata { ObjectName = row.TargetFolder, Filter = "NoFilter", Exposure = normExp, ImageType = obviousBias ? "Bias" : (obviousDark ? "Dark" : "MasterLight"), IsMaster = obviousProc };
                } else meta = GetAstroMetadata(fi.FullName);
                scannedItems[i] = new ScannedFileItem { FullPath = fi.FullName, SizeBytes = fi.Length, Meta = meta, Category = ClassifyFileCategory(fi.FullName, meta) };
            });

            var seenSig = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var item in scannedItems) {
                item.IsDuplicate = (item.Category.StartsWith("Raw") && !seenSig.Add(GetDuplicateSignature(item.FullPath, item.Meta)));
                row.TotalSizeBytes += item.SizeBytes; if (item.IsDuplicate) row.DuplicateBytes += item.SizeBytes; row.Files.Add(item);
            }

            var lights = row.Files.Where(f => f.Category == "RawLight").ToList();
            var rawFlats = row.Files.Where(f => f.Category == "RawFlat").ToList(); var masterFlats = row.Files.Where(f => f.Category == "MasterFlat").ToList();
            var rawDarks = row.Files.Where(f => f.Category == "RawDark").ToList(); var masterDarks = row.Files.Where(f => f.Category == "MasterDark").ToList();
            var rawBiases = row.Files.Where(f => f.Category == "RawBias").ToList(); var masterBiases = row.Files.Where(f => f.Category == "MasterBias").ToList();

            var dates = lights.Where(l => l.Meta.DateObs.HasValue).Select(l => l.Meta.DateObs.Value).OrderBy(d => d).ToList();
            if (dates.Count > 0) { row.MinDate = dates.First(); row.MaxDate = dates.Last(); row.DateRange = row.MinDate.Value.Date == row.MaxDate.Value.Date ? row.MinDate.Value.ToString("yyyy-MM-dd") : string.Format("{0:yyyy-MM-dd} to {1:yyyy-MM-dd}", row.MinDate.Value, row.MaxDate.Value); }
            else row.DateRange = "No Date Header";

            var angles = lights.Where(l => l.Meta.RotationAngle.HasValue).Select(l => Math.Round(l.Meta.RotationAngle.Value % 180.0, 2)).OrderBy(a => a).ToList();
            if (angles.Count > 0) { row.MedianAngle = angles[angles.Count / 2]; row.RotationSummary = string.Format("{0:0.0}° / {1:0.0}°", row.MedianAngle.Value, row.MedianAngle.Value + 180.0); }
            else row.RotationSummary = "N/A";

            row.LightsSummary = string.Format("{0} raw", lights.Count);
            row.FlatsStatus = FormatCalStatus(rawFlats.Count, masterFlats); row.DarksStatus = FormatCalStatus(rawDarks.Count, masterDarks); row.BiasStatus = FormatCalStatus(rawBiases.Count, masterBiases);

            Func<string, string> normFilt = f => {
                string u = (f ?? "").Trim().ToUpperInvariant();
                if (u == "R" || u == "RED") return "R";
                if (u == "G" || u == "GREEN") return "G";
                if (u == "B" || u == "BLUE") return "B";
                if (u == "L" || u == "LUM" || u == "LUMINANCE") return "L";
                if (u == "H" || u == "HA" || u == "H-ALPHA" || u == "HALPHA") return "H";
                if (u == "O" || u == "O3" || u == "OIII") return "O";
                if (u == "S" || u == "S2" || u == "SII") return "S";
                return u;
            };
            var mfFilters = new HashSet<string>(masterFlats.Select(m => normFilt(m.Meta.Filter)), StringComparer.OrdinalIgnoreCase);
            var mdExps = new HashSet<string>(masterDarks.Select(m => m.Meta.Exposure), StringComparer.OrdinalIgnoreCase);
            row.CanDeleteFlats = rawFlats.Count > 0 && masterFlats.Count > 0 && rawFlats.All(rf => mfFilters.Contains(normFilt(rf.Meta.Filter)));
            row.CanDeleteDarks = rawDarks.Count > 0 && masterDarks.Count > 0 && rawDarks.All(rd => mdExps.Contains(rd.Meta.Exposure));
            row.CanDeleteBiases = rawBiases.Count > 0 && masterBiases.Count > 0;

            row.IntermediateXisfBytes = row.Files.Where(f => f.Category == "Processed" && !Regex.IsMatch(Path.GetFileName(f.FullPath), @"^(masterLight|LN_Reference_Light)|(?:starless|rgb_stars|composed|final|spcc|bxt|nxt|dbe|abe|integration)", RegexOptions.IgnoreCase)).Sum(f => f.SizeBytes);
            long matchedBytes = (row.CanDeleteFlats ? rawFlats.Sum(f => f.SizeBytes) : 0) + (row.CanDeleteDarks ? rawDarks.Sum(f => f.SizeBytes) : 0) + (row.CanDeleteBiases ? rawBiases.Sum(f => f.SizeBytes) : 0);
            row.ReclaimableRawCalBytes = matchedBytes; row.ReclaimableDisplay = FormatBytes(row.DuplicateBytes + row.IntermediateXisfBytes + matchedBytes);
            var actions = new List<string>(); if (row.HasPIFolder) actions.Add("Flatten PI"); if (row.DuplicateBytes > 0) actions.Add("Dedupe"); actions.Add("Sort Frames");
            row.ActionPlan = string.Join(" + ", actions);
            return row;
        }

        private static string FormatCalStatus(int rawCount, List<ScannedFileItem> masters)
        {
            if (masters.Count > 0 && rawCount > 0) return string.Format("{0} .fit + {1} Mst", rawCount, masters.Count);
            if (masters.Count > 0) return string.Format("Only {0} ({1})", masters.Select(m => m.Meta.MasterSoftware).FirstOrDefault(s => !string.IsNullOrEmpty(s)) ?? "Master", masters.Count);
            return rawCount > 0 ? string.Format("Only .fit ({0})", rawCount) : "None";
        }

        private static double AngularDiff(double a, double b) { double d = Math.Abs((a % 180.0) - (b % 180.0)); return d > 90.0 ? 180.0 - d : d; }        private void RecomputeFlatGroups()
        {
            if (_auditRows.Count == 0) return;
            int mode = cmbGroupMode.SelectedIndex; double rotTol = (double)numRotTol.Value; int dateDays = (int)numDateDays.Value;
            if (mode == 3) { foreach (var r in _auditRows) r.FlatGroup = r.TargetFolder; }
            else if (mode == 0) {
                var dated = _auditRows.Where(r => r.MinDate.HasValue).OrderBy(r => r.MinDate.Value).ToList();
                int grpNum = 1; double? curAng = null; DateTime? gStart = null, gEnd = null; var members = new List<TargetAuditRow>();
                Action flush = () => { if (members.Count == 0) return; string lbl = string.Format("Epoch {0:00} ({1}, {2:MM/dd}-{3:MM/dd})", grpNum++, curAng.HasValue ? string.Format("{0:0.0}°/{1:0.0}°", curAng.Value, curAng.Value + 180.0) : "NoAng", gStart, gEnd); foreach (var m in members) m.FlatGroup = lbl; members.Clear(); };
                foreach (var r in dated) {
                    if (members.Count == 0) { members.Add(r); curAng = r.MedianAngle; gStart = r.MinDate; gEnd = r.MaxDate ?? r.MinDate; }
                    else if ((curAng.HasValue && r.MedianAngle.HasValue && AngularDiff(curAng.Value, r.MedianAngle.Value) > rotTol) || (curAng.HasValue != r.MedianAngle.HasValue)) { flush(); members.Add(r); curAng = r.MedianAngle; gStart = r.MinDate; gEnd = r.MaxDate ?? r.MinDate; }
                    else { members.Add(r); if (r.MaxDate.HasValue && (!gEnd.HasValue || r.MaxDate.Value > gEnd.Value)) gEnd = r.MaxDate; }
                }
                flush(); foreach (var r in _auditRows.Where(r => !r.MinDate.HasValue)) r.FlatGroup = "Unscheduled / No Date";
            } else if (mode == 1) {
                var anchors = new List<Tuple<double, string>>(); int grpNum = 1;
                foreach (var r in _auditRows) {
                    if (!r.MedianAngle.HasValue) { r.FlatGroup = "No Angle Header"; continue; }
                    var m = anchors.FirstOrDefault(a => AngularDiff(a.Item1, r.MedianAngle.Value) <= rotTol);
                    if (m != null) r.FlatGroup = m.Item2;
                    else { string lbl = string.Format("RotGroup {0:00} (~{1:0.0}°)", grpNum++, r.MedianAngle.Value); anchors.Add(Tuple.Create(r.MedianAngle.Value, lbl)); r.FlatGroup = lbl; }
                }
            } else if (mode == 2) {
                var dated = _auditRows.Where(r => r.MinDate.HasValue).OrderBy(r => r.MinDate.Value).ToList();
                int grpNum = 1; DateTime? wStart = null, wLast = null; var members = new List<TargetAuditRow>();
                Action flushD = () => { if (members.Count == 0) return; string lbl = string.Format("DateGrp {0:00} ({1:yyyy-MM-dd}..{2:MM-dd})", grpNum++, wStart, wLast); foreach (var m in members) m.FlatGroup = lbl; members.Clear(); };
                foreach (var r in dated) {
                    if (members.Count == 0) { members.Add(r); wStart = r.MinDate; wLast = r.MaxDate ?? r.MinDate; }
                    else if ((r.MinDate.Value - wLast.Value).TotalDays > dateDays) { flushD(); members.Add(r); wStart = r.MinDate; wLast = r.MaxDate ?? r.MinDate; }
                    else { members.Add(r); if ((r.MaxDate ?? r.MinDate.Value) > wLast.Value) wLast = r.MaxDate ?? r.MinDate.Value; }
                }
                flushD(); foreach (var r in _auditRows.Where(r => !r.MinDate.HasValue)) r.FlatGroup = "No Date Header";
            }
            Func<string, string> normFilt = f => {
                string u = (f ?? "").Trim().ToUpperInvariant();
                if (u == "R" || u == "RED") return "R"; if (u == "G" || u == "GREEN") return "G";
                if (u == "B" || u == "BLUE") return "B"; if (u == "L" || u == "LUM" || u == "LUMINANCE") return "L";
                if (u == "H" || u == "HA" || u == "H-ALPHA" || u == "HALPHA") return "H";
                if (u == "O" || u == "O3" || u == "OIII") return "O"; if (u == "S" || u == "S2" || u == "SII") return "S";
                return u;
            };
            var allMstDarks = _auditRows.SelectMany(x => x.Files).Where(f => f.Category == "MasterDark").ToList();
            var allMstBiases = _auditRows.SelectMany(x => x.Files).Where(f => f.Category == "MasterBias").ToList();

            foreach (var grp in _auditRows.GroupBy(r => r.FlatGroup ?? "")) {
                var grpMstFlats = grp.SelectMany(x => x.Files).Where(f => f.Category == "MasterFlat").ToList();
                var grpMstDarks = grp.SelectMany(x => x.Files).Where(f => f.Category == "MasterDark").ToList();
                var grpMstBiases = grp.SelectMany(x => x.Files).Where(f => f.Category == "MasterBias").ToList();
                if (grpMstDarks.Count == 0) grpMstDarks = allMstDarks;
                if (grpMstBiases.Count == 0) grpMstBiases = allMstBiases;

                var gMfFilters = new HashSet<string>(grpMstFlats.Select(m => normFilt(m.Meta.Filter)), StringComparer.OrdinalIgnoreCase);
                var gMdExps = new HashSet<string>(grpMstDarks.Select(m => m.Meta.Exposure), StringComparer.OrdinalIgnoreCase);

                foreach (var r in grp) {
                    var rFlats = r.Files.Where(f => f.Category == "RawFlat").ToList(); var mFlats = r.Files.Where(f => f.Category == "MasterFlat").ToList();
                    var rDarks = r.Files.Where(f => f.Category == "RawDark").ToList(); var mDarks = r.Files.Where(f => f.Category == "MasterDark").ToList();
                    var rBiases = r.Files.Where(f => f.Category == "RawBias").ToList(); var mBiases = r.Files.Where(f => f.Category == "MasterBias").ToList();

                    r.CanDeleteFlats = rFlats.Count > 0 && grpMstFlats.Count > 0 && rFlats.All(rf => gMfFilters.Contains(normFilt(rf.Meta.Filter)));
                    r.CanDeleteDarks = rDarks.Count > 0 && grpMstDarks.Count > 0 && rDarks.All(rd => gMdExps.Contains(rd.Meta.Exposure));
                    r.CanDeleteBiases = rBiases.Count > 0 && grpMstBiases.Count > 0;

                    r.FlatsStatus = (mFlats.Count == 0 && r.CanDeleteFlats) ? string.Format("{0} .fit (Grp Mst)", rFlats.Count) : FormatCalStatus(rFlats.Count, mFlats);
                    r.DarksStatus = (mDarks.Count == 0 && r.CanDeleteDarks) ? string.Format("{0} .fit (Grp Mst)", rDarks.Count) : FormatCalStatus(rDarks.Count, mDarks);
                    r.BiasStatus  = (mBiases.Count == 0 && r.CanDeleteBiases) ? string.Format("{0} .fit (Grp Mst)", rBiases.Count) : FormatCalStatus(rBiases.Count, mBiases);

                    long matchedBytes = (r.CanDeleteFlats ? rFlats.Sum(f => f.SizeBytes) : 0) + (r.CanDeleteDarks ? rDarks.Sum(f => f.SizeBytes) : 0) + (r.CanDeleteBiases ? rBiases.Sum(f => f.SizeBytes) : 0);
                    r.ReclaimableRawCalBytes = matchedBytes;
                    r.ReclaimableDisplay = FormatBytes(r.DuplicateBytes + r.IntermediateXisfBytes + matchedBytes);
                }
            }
            var sorted = _auditRows.OrderBy(r => r.FlatGroup).ThenBy(r => r.MinDate ?? DateTime.MaxValue).ThenBy(r => r.TargetFolder).ToList();
            _auditRows.Clear();
            foreach (var item in sorted) _auditRows.Add(item);
            dgvAudit.Refresh();
        }

        private void UpdateStorageSummaryLabel()
        {
            long tot = _auditRows.Sum(r => r.TotalSizeBytes), dup = _auditRows.Sum(r => r.DuplicateBytes), xisf = _auditRows.Sum(r => r.IntermediateXisfBytes), elig = _auditRows.Sum(r => r.ReclaimableRawCalBytes), sel = _auditRows.Where(r => r.DeleteMatchedRawCal).Sum(r => r.ReclaimableRawCalBytes);
            lblStorageSummary.Text = string.Format("Scanned: {0} ({1} targets)  |  Duplicates: {2}  |  Temp .xisf: {3}  |  Verified .fit: {4}  |  Total Cleanup: {5}", FormatBytes(tot), _auditRows.Count, FormatBytes(dup), FormatBytes(xisf), FormatBytes(elig), FormatBytes(dup + xisf + sel));
        }

        private static string FormatBytes(long b) { if (b <= 0) return "0 MB"; double gb = b / 1073741824.0; return gb >= 1.0 ? gb.ToString("0.00") + " GB" : (b / 1048576.0).ToString("0.0") + " MB"; }
        private static string CsvEsc(string s) { return "\"" + (s ?? "").Replace("\"", "\"\"") + "\""; }

        private void ExportAuditReport()
        {
            if (_auditRows.Count == 0) { MessageBox.Show("Run 'Scan & Audit' first.", "No Data", MessageBoxButtons.OK, MessageBoxIcon.Information); return; }
            using (var dlg = new SaveFileDialog { Title = "Save Archive Audit Report", Filter = "Color-Coded Excel Spreadsheet (*.xls)|*.xls|CSV Spreadsheet (*.csv)|*.csv|Formatted Text (*.txt)|*.txt|Markdown (*.md)|*.md|JSON Snapshot (*.json)|*.json", FileName = "Astro_Archive_Audit_" + DateTime.Now.ToString("yyyyMMdd_HHmm") }) {
                if (!string.IsNullOrWhiteSpace(txtArchiveRoot.Text) && Directory.Exists(txtArchiveRoot.Text)) dlg.InitialDirectory = txtArchiveRoot.Text;
                if (dlg.ShowDialog() != DialogResult.OK) return;
                string ext = Path.GetExtension(dlg.FileName).ToLowerInvariant();
                if (ext == ".xls") {
                    string[] hexTints = new[] { "#ECF5FF", "#F0FAF0", "#FFF8E8", "#F5F0FF" };
                    var sb = new StringBuilder();
                    sb.AppendLine("<html><head><meta charset=\"utf-8\"><style>");
                    sb.AppendLine("body { font-family: 'Segoe UI', Calibri, Arial, sans-serif; font-size: 10pt; }");
                    sb.AppendLine("table { border-collapse: collapse; width: 100%; }");
                    sb.AppendLine("th { background-color: #0078D7; color: #FFFFFF; font-weight: bold; padding: 6px 8px; border: 1px solid #B0C4DE; text-align: left; }");
                    sb.AppendLine("td { padding: 5px 8px; border: 1px solid #D0D7DE; white-space: nowrap; }");
                    sb.AppendLine(".summary { background-color: #EBF3FC; color: #0F417D; font-weight: bold; padding: 8px; border: 1px solid #B0C4DE; margin-bottom: 8px; }");
                    sb.AppendLine("</style></head><body>");
                    sb.AppendLine("<div class=\"summary\">" + System.Net.WebUtility.HtmlEncode(lblStorageSummary.Text) + "</div>");
                    sb.AppendLine("<table><thead><tr><th>Run</th><th>Target Folder</th><th>Flat Group</th><th>Date Range</th><th>Rotation</th><th>Lights</th><th>Flats</th><th>Darks</th><th>Biases</th><th>Del .fit</th><th>Reclaimable</th><th>Reorg Plan</th></tr></thead><tbody>");
                    int grpIdx = 0;
                    for (int i = 0; i < _auditRows.Count; i++) {
                        if (i > 0 && (_auditRows[i].FlatGroup ?? "") != (_auditRows[i - 1].FlatGroup ?? "")) grpIdx++;
                        var r = _auditRows[i];
                        string bg = hexTints[grpIdx % hexTints.Length];
                        sb.AppendFormat("<tr style=\"background-color:{0};\"><td>{1}</td><td><b>{2}</b></td><td>{3}</td><td>{4}</td><td>{5}</td><td>{6}</td><td>{7}</td><td>{8}</td><td>{9}</td><td>{10}</td><td>{11}</td><td>{12}</td></tr>\r\n",
                            bg,
                            r.Include ? "Yes" : "No",
                            System.Net.WebUtility.HtmlEncode(r.TargetFolder),
                            System.Net.WebUtility.HtmlEncode(r.FlatGroup),
                            System.Net.WebUtility.HtmlEncode(r.DateRange),
                            System.Net.WebUtility.HtmlEncode(r.RotationSummary),
                            System.Net.WebUtility.HtmlEncode(r.LightsSummary),
                            System.Net.WebUtility.HtmlEncode(r.FlatsStatus),
                            System.Net.WebUtility.HtmlEncode(r.DarksStatus),
                            System.Net.WebUtility.HtmlEncode(r.BiasStatus),
                            r.DeleteMatchedRawCal ? "Yes" : "No",
                            System.Net.WebUtility.HtmlEncode(r.ReclaimableDisplay),
                            System.Net.WebUtility.HtmlEncode(r.ActionPlan));
                    }
                    sb.AppendLine("</tbody></table></body></html>");
                    File.WriteAllText(dlg.FileName, sb.ToString(), Encoding.UTF8);
                }
                else if (ext == ".json") File.WriteAllText(dlg.FileName, new JavaScriptSerializer { MaxJsonLength = Int32.MaxValue }.Serialize(_auditRows.ToList()), Encoding.UTF8);
                else if (ext == ".csv") {
                    var sb = new StringBuilder(); sb.AppendLine("Include,TargetFolder,FlatGroup,DateRange,Rotation,Lights,Flats,Darks,Biases,DeleteRawFit,DuplicateSize,MasterMatchedCalSize,ActionPlan");
                    foreach (var r in _auditRows) sb.AppendLine(string.Join(",", new[] { r.Include.ToString(), CsvEsc(r.TargetFolder), CsvEsc(r.FlatGroup), CsvEsc(r.DateRange), CsvEsc(r.RotationSummary), CsvEsc(r.LightsSummary), CsvEsc(r.FlatsStatus), CsvEsc(r.DarksStatus), CsvEsc(r.BiasStatus), r.DeleteMatchedRawCal.ToString(), CsvEsc(FormatBytes(r.DuplicateBytes)), CsvEsc(FormatBytes(r.ReclaimableRawCalBytes)), CsvEsc(r.ActionPlan) }));
                    File.WriteAllText(dlg.FileName, sb.ToString(), Encoding.UTF8);
                } else {
                    var sb = new StringBuilder(); sb.AppendLine("# ASTROPHOTOGRAPHY ARCHIVE AUDIT (" + DateTime.Now.ToString("yyyy-MM-dd HH:mm") + ")\n" + lblStorageSummary.Text + "\n" + new string('=', 75));
                    foreach (var g in _auditRows.GroupBy(r => r.FlatGroup)) { sb.AppendLine("\n## " + g.Key); foreach (var r in g) sb.AppendLine(string.Format("  - {0} | {1} | Rot: {2} | {3} | Flats: {4} | Darks: {5} | Bias: {6} | Reclaim: {7}", r.TargetFolder, r.DateRange, r.RotationSummary, r.LightsSummary, r.FlatsStatus, r.DarksStatus, r.BiasStatus, r.ReclaimableDisplay)); }
                    File.WriteAllText(dlg.FileName, sb.ToString(), Encoding.UTF8);
                }
                Log(txtArchiveLog, "Report saved: " + dlg.FileName);
            }
        }

        private void LoadAuditSnapshot()
        {
            using (var dlg = new OpenFileDialog { Title = "Load Saved Audit Snapshot (.json)", Filter = "JSON Snapshot (*.json)|*.json" }) {
                if (dlg.ShowDialog() != DialogResult.OK) return;
                try { var list = new JavaScriptSerializer { MaxJsonLength = Int32.MaxValue }.Deserialize<List<TargetAuditRow>>(File.ReadAllText(dlg.FileName, Encoding.UTF8)); if (list != null) { _auditRows.Clear(); foreach (var i in list) _auditRows.Add(i); UpdateStorageSummaryLabel(); btnExecuteArchive.Enabled = _auditRows.Count > 0; Log(txtArchiveLog, "Loaded: " + dlg.FileName); } }
                catch (Exception ex) { MessageBox.Show("Load error: " + ex.Message, "Error", MessageBoxButtons.OK, MessageBoxIcon.Error); }
            }
        }
        private void ShowUserGuide(string sectionAnchor) {
            if (_guideForm != null && !_guideForm.IsDisposed) {
                _guideForm.BringToFront();
                var existingWb = _guideForm.Controls.OfType<WebBrowser>().FirstOrDefault();
                if (existingWb != null && existingWb.Document != null && !string.IsNullOrEmpty(sectionAnchor))
                    existingWb.Navigate("about:blank");
                return;
            }
            _guideForm = new Form {
                Text = "AstroTidy v1.0 — Complete User Guide & Reference",
                Size = new Size(1060, 740), MinimumSize = new Size(760, 520),
                StartPosition = FormStartPosition.CenterScreen, ShowIcon = true
            };
            try { _guideForm.Icon = this.Icon; } catch { }
            var wb = new WebBrowser { Dock = DockStyle.Fill, IsWebBrowserContextMenuEnabled = true, WebBrowserShortcutsEnabled = true };
            _guideForm.Controls.Add(wb);
            wb.DocumentText = BuildGuideHtml(sectionAnchor);
            _guideForm.Show(this);
        }

        private static string BuildGuideHtml(string anchor) {
            string jumpScript = string.IsNullOrEmpty(anchor) ? "" : "<script>window.onload=function(){var el=document.getElementById('" + anchor + "');if(el)el.scrollIntoView();};</script>";
            return @"<!DOCTYPE html><html><head><meta http-equiv='X-UA-Compatible' content='IE=edge'><meta charset='utf-8'><style>
body{margin:0;font-family:'Segoe UI',Calibri,sans-serif;color:#1e293b;background:#f8fafc;line-height:1.55;}
#nav{position:fixed;top:0;left:0;bottom:0;width:255px;background:#0f172a;color:#e2e8f0;overflow-y:auto;padding:18px 14px;box-sizing:border-box;}
#nav h2{margin:0 0 6px;font-size:16px;color:#38bdf8;}
#nav .sub{font-size:11px;color:#94a3b8;margin-bottom:14px;border-bottom:1px solid #1e293b;padding-bottom:10px;}
#nav a{display:block;color:#cbd5e1;text-decoration:none;padding:5px 8px;border-radius:4px;font-size:12.5px;margin-bottom:2px;}
#nav a:hover{background:#1e293b;color:#38bdf8;}
#nav .sec{font-size:11px;text-transform:uppercase;letter-spacing:.06em;color:#64748b;margin:12px 0 4px 8px;font-weight:bold;}
#main{margin-left:255px;padding:26px 34px;max-width:880px;}
h1{margin-top:0;color:#0f172a;border-bottom:2px solid #0078d7;padding-bottom:8px;font-size:24px;}
h2{color:#0066cc;margin-top:30px;border-bottom:1px solid #cbd5e1;padding-bottom:4px;font-size:19px;}
h3{color:#1e293b;margin-top:18px;font-size:15px;}
.card{background:#fff;border:1px solid #e2e8f0;border-left:4px solid #0078d7;border-radius:6px;padding:12px 16px;margin:12px 0;}
.warn{border-left-color:#dc2626;background:#fef2f2;}
.tip{border-left-color:#16a34a;background:#f0fdf4;}
code,pre{background:#f1f5f9;border:1px solid #e2e8f0;border-radius:4px;font-family:Consolas,monospace;font-size:12.5px;}
code{padding:1px 5px;} pre{padding:10px 12px;overflow-x:auto;}
table{border-collapse:collapse;width:100%;margin:12px 0;background:#fff;font-size:13px;}
th,td{border:1px solid #cbd5e1;padding:7px 10px;text-align:left;} th{background:#eff6ff;color:#1e3a8a;}
</style>"" + jumpScript + @""</head><body>
<div id='nav'>
<h2>AstroTidy v1.0</h2><div class='sub'>Complete Reference Guide<br>Press <b>Ctrl+F</b> anytime to search</div>
<div class='sec'>Getting Started</div>
<a href='#overview'>1. Overview &amp; Formats</a>
<a href='#topbar'>2. Undo, Redo &amp; Settings</a>
<div class='sec'>Tab 1: New Session Sorter</div>
<a href='#tab1'>3. Session Sorter Overview</a>
<a href='#t1-queue'>4. Lights Queue &amp; Live Summary</a>
<a href='#t1-modes'>5. PixInsight vs. Siril Layouts</a>
<a href='#t1-cal'>6. Multi-Dark &amp; Temp/Gain Match</a>
<div class='sec'>Tab 2: Archive Reorganizer</div>
<a href='#tab2'>7. Scan &amp; Audit Engine</a>
<a href='#t2-groups'>8. Flat Grouping &amp; Flip Math</a>
<a href='#t2-safeguards'>9. Safeguards &amp; Recycle Bin</a>
<a href='#t2-autocal'>10. AutoCal Master Harvester</a>
<a href='#t2-reports'>11. Reports &amp; Folder Dates</a>
<a href='#t2-astrobin'>12. AstroBin CSV Exporter</a>
<div class='sec'>Reference</div>
<a href='#faq'>13. Troubleshooting &amp; FAQ</a>
</div><div id='main'><h1>AstroTidy v1.0 — Complete User Guide</h1>
<p><b>AstroTidy</b> is a native Windows FITS &amp; XISF astrophotography project organizer designed to sort incoming imaging sessions and audit, deduplicate, calibrate, and standardize multi-year deep-sky archives for <b>PixInsight (WBPP)</b> and <b>Siril</b>.</p>

<h2 id='overview'>1. Overview &amp; Supported Formats</h2>
<div class='card'><b>Supported Extensions:</b> <code>.fit</code>, <code>.fits</code>, <code>.fts</code>, and <code>.xisf</code>.<br>
<b>2,880-Byte FITS Card Parser:</b> AstroTidy reads strict 80-character ASCII header cards across multi-block FITS headers (including extended N.I.N.A., ASIAIR, SGP, and WCS plate-solve headers) without truncating at 4 KB or misreading comments.<br>
<b>Collision-Proof Duplicate Detection:</b> Raw frames are fingerprinted using <code>DATE-OBS</code> (or a 64 KB SHA-256 content hash + byte size), so two nights of <code>Light_001.fit</code> are never falsely flagged as duplicates.</div>

<h2 id='topbar'>2. Unlimited Session Undo/Redo &amp; Persistent Settings</h2>
<ul>
<li><b>Blue Left Arrow (Undo) &amp; Blue Right Arrow (Redo):</b> Located in the top-left corner of both tabs. Every batch sort or archive reorganization is recorded in an unlimited session stack.</li>
<li><b>Windows Recycle Bin Restore:</b> On Tab 2, clicking Undo automatically invokes Windows Shell undelete on the target's Recycle Bin bundle and restores every moved or recycled file back to its original path.</li>
<li><b>Automatic Settings Persistence:</b> All checkboxes, folders, tolerances, PixInsight/Siril selections, active tab, and window dimensions are saved automatically to <code>settings.json</code> next to <code>AstroTidy.exe</code>.</li>
</ul>

<h2 id='tab1'>3. Tab 1: New Session Sorter</h2>
<p>Use <b>New Session Sorter</b> right after an imaging night to organize raw Lights and calibration frames into clean target folders.</p>
<ul>
<li><b>Default Startup Folder:</b> Sets the initial directory opened when clicking <i>+ Folder...</i> or <i>+ Files...</i>. Supports drag &amp; drop.</li>
<li><b>Copy vs. Move:</b> Uncheck <i>Copy Lights</i> (or per-row <i>Copy</i> checkboxes on Darks/Flats/Biases) to move files instead of copying. When sorting multiple targets in one batch, calibration frames are automatically copied to earlier targets and moved only on the final target so nothing is lost mid-batch.</li>
<li><b>Collision-Proof Duplicate Skip:</b> Existing frames in the target folder are fingerprinted by <code>DATE-OBS</code> / SHA-256 and skipped (<code>[SKIPPED Duplicate Light]</code>) instead of overwritten.</li><li><b>Dry-Run Preview:</b> Simulates folder creation and logs every <code>[MATCHED Dark]</code> and <code>[SKIPPED Dark]</code> decision without touching disk.</li>
</ul>

<h2 id='t1-queue'>4. Lights Queue &amp; Live Queue Summary</h2>
<p>Drag and drop one or more session folders (or individual files) anywhere onto the window or queue box. AstroTidy immediately scans headers in the background and populates the <b>Live Queue Summary</b> banner with detected <b>Targets</b>, <b>Filters</b>, <b>Exposure Lengths</b>, <b>Sensor Temperature (°C)</b>, and <b>Gain</b>.</p>

<h2 id='t1-modes'>5. PixInsight Ready vs. Siril Ready Layouts</h2>
<table><tr><th>Frame Type</th><th>PixInsight Ready Structure</th><th>Siril Ready Structure</th></tr>
<tr><td>Light Frames</td><td><code>&lt;Target&gt;\Frames\Lights\&lt;Filter&gt;\&lt;Exp&gt;\</code></td><td><code>&lt;Target&gt;\lights\</code></td></tr>
<tr><td>Flat Frames</td><td><code>&lt;Target&gt;\Frames\Flats\&lt;Filter&gt;\</code></td><td><code>&lt;Target&gt;\flats\</code></td></tr>
<tr><td>Dark Frames</td><td><code>&lt;Target&gt;\Frames\Darks\&lt;Exp&gt;\</code></td><td><code>&lt;Target&gt;\darks\</code></td></tr>
<tr><td>Bias Frames</td><td><code>&lt;Target&gt;\Frames\Biases\</code></td><td><code>&lt;Target&gt;\biases\</code></td></tr>
<tr><td>Working / Stacks</td><td><code>&lt;Target&gt;\Stacked\</code></td><td><code>&lt;Target&gt;\process\</code>, <code>masters\</code>, + <code>Siril_Preprocess.ssf</code></td></tr></table>
<div class='tip'><b>Automatic Siril Script:</b> When <i>Siril Ready</i> is active, AstroTidy generates a tailored <code>Siril_Preprocess.ssf</code> script inside each target folder based on which calibration folders exist.</div>

<h2 id='t1-cal'>6. Multi-Dark Sets &amp; Temperature/Gain Matching</h2>
<p>Click <b>+ Add Dark Set</b> to queue multiple exposure libraries at once (e.g., 120s, 300s, 600s). When <b>Auto-match Darks</b> is enabled, each Dark is checked against the target's Lights for:</p>
<ol><li><b>Exact Exposure Match</b> (<code>EXPTIME</code>)</li><li><b>Sensor Temperature</b> (<code>CCD-TEMP</code> / <code>SET-TEMP</code> within your adjustable <code>±°C</code> tolerance)</li><li><b>Camera Gain</b> (<code>GAIN</code> / <code>EGAIN</code>)</li></ol>
<h2 id='tab2'>7. Tab 2: Legacy Archive Audit &amp; Reorganizer</h2>
<p>Point <b>Archive Root Folder</b> at a multi-target directory (e.g., <code>X:\Astrophotography\C8_Subs</code>) and click <b>Scan &amp; Audit</b> for a fast, read-only parallel inspection of every target subfolder.</p>
<ul>
<li><b>Ignore Utility Folders:</b> Comma-separated folders (such as <code>Masters, Flats, Darks, Biases</code>) skipped as target projects—and automatically anchored to the bottom of File Explorer date sorting (year 2000) after reorganization.</li>
<li><b>Prune Empty Now:</b> Removes empty junk folders immediately while protecting <code>Frames</code>, <code>Lights</code>, <code>Stacked</code>, and <code>.pxiproject</code> bundles.</li>
</ul>

<h2 id='t2-groups'>8. Flat Grouping Modes &amp; 180° Meridian Flip Math</h2>
<p>AstroTidy groups targets that can safely share Master Flats using modulo-180° camera angle math (so a 180° meridian flip on the same optical train is recognized as the same orientation):</p>
<ul>
<li><b>Rotation Angle + Chronological Date:</b> Splits into a new Epoch whenever camera rotation shifts beyond <i>Rot. Tol (°)</i>.</li>
<li><b>Rotation Angle Only / Date Window Only / Individual Target:</b> Alternative grouping rules; click <b>Re-Group</b> to recalculate instantly without re-scanning disk, or double-click any <i>Flat Group</i> cell to edit it manually.</li>
</ul>

<h2 id='t2-safeguards'>9. Safeguards &amp; Grouped Recycle Bin Cleanup</h2>
<div class='card warn'><b>Zero-Data-Loss Safeguard:</b> Raw <code>.fit</code> calibration files are <b>never</b> deleted unless a verified Master calibration file matching that exact filter or exposure exists in the target or its shared Flat Group. All recycled files are grouped by Target Folder in the Windows Recycle Bin.</div>

<h2 id='t2-autocal'>10. AutoCal Master Harvester &amp; Tolerance Popup</h2>
<p>Check <b>AutoCal</b> next to <i>Execute Verified Reorganization</i> to automatically copy missing Master Flats, Master Darks, and Master Biases from other projects or utility folders (<code>Masters</code>, <code>Flats</code>, <code>Darks</code>, <code>Biases</code>) into any target lacking Masters.</p>
<ul>
<li><b>Tolerance Popup &amp; ⚙ Settings:</b> Clicking Execute with AutoCal checked opens the tolerance dialog (Flat Rotation <code>±°</code>, Flat Max Date Gap <code>days</code>, Dark/Bias Temp <code>±°C</code>, and Dark Exposure Variance <code>±%</code>). Check <i>Don't show this popup again</i> to run silently, or click the <b>⚙</b> button anytime to adjust tolerances or re-enable the popup.</li>
</ul>

<h2 id='t2-reports'>11. Audit Reports, PI Flattening &amp; Folder Timestamps</h2>
<ul>
<li><b>Export Reports:</b> Save color-coded Excel (<code>.xls</code>), <code>.csv</code>, <code>.txt</code>, <code>.md</code>, or reloadable <code>.json</code> audit snapshots.</li>
<li><b>Flatten 'PI' Folders &amp; .pxiproject Isolation:</b> Unwraps nested <code>PI\</code> folders and moves <code>.pxiproject</code> folders into <code>PI_Projects\</code>.</li>
<li><b>Session Date Stamping:</b> Stamps each target folder's Windows modified timestamp to its earliest Light <code>DATE-OBS</code> so File Explorer sorts your targets chronologically by imaging date.</li>
</ul>

<h2 id='t2-astrobin'>12. AstroBin CSV Exporter</h2><p>Check <b>Export AstroBin CSV</b> on either tab to drop a ready-to-paste <code>astrobin_acquisitions.csv</code> file directly into each target's root folder (<code>date,filter,number,duration,binning,gain,sensorCooling,darks,flats,bias</code>). Map your FITS filter names to numeric AstroBin Equipment IDs once inside <code>settings.json</code> under <code>AstroBinFilterIds</code>.</p><h2 id='faq'>13. Troubleshooting &amp; FAQ</h2>
<ul>
<li><b>A target shows ""No Date Header"" or ""N/A"" rotation:</b> Older capture software may omit <code>DATE-OBS</code> or <code>ANGLE</code>; AstroTidy falls back to parsing dates (<code>YYYYMMDD</code>) and angles (<code>123deg</code>) from filenames.</li>
<li><b>Want to test safely first?</b> Enable <b>Dry-Run Preview</b> on either tab to inspect every planned file move, AutoCal match, and Recycle Bin action in the log before modifying any files.</li>
</ul></div></body></html>";
        }
        private static double ParseExpSeconds(string expStr) {
            if (string.IsNullOrWhiteSpace(expStr)) return -1;
            double v; return double.TryParse(expStr.TrimEnd('s', 'S'), NumberStyles.Float, CultureInfo.InvariantCulture, out v) ? v : -1;
        }

        private List<ScannedFileItem> CollectDonorMasters(string archiveRoot, HashSet<string> ignoreSet) {
            var pool = _auditRows.SelectMany(r => r.Files).Where(f => f.Category.StartsWith("Master") && File.Exists(f.FullPath)).ToList();
            if (Directory.Exists(archiveRoot)) {
                foreach (string dir in Directory.GetDirectories(archiveRoot)) {
                    if (!ignoreSet.Contains(Path.GetFileName(dir))) continue;
                    foreach (var fi in EnumerateSafeAstroFiles(dir)) {
                        var meta = GetAstroMetadata(fi.FullName);
                        string cat = ClassifyFileCategory(fi.FullName, meta);
                        if (!cat.StartsWith("Master")) {
                            if (cat.StartsWith("Raw")) cat = "Master" + cat.Substring(3);
                            else continue;
                        }
                        pool.Add(new ScannedFileItem { FullPath = fi.FullName, SizeBytes = fi.Length, Meta = meta, Category = cat });
                    }
                }
            }
            return pool;
        }

        private async Task ExecuteArchiveReorganizationAsync()
        {
            var selected = _auditRows.Where(r => r.Include).OrderBy(r => r.MinDate ?? DateTime.MaxValue).ThenBy(r => r.TargetFolder).ToList();
            bool useAutoCal = chkAutoCal != null && chkAutoCal.Checked;
            if (selected.Count == 0) { MessageBox.Show("No target rows checked.", "Nothing Selected", MessageBoxButtons.OK, MessageBoxIcon.Information); return; } if (useAutoCal && !ShowAutoCalDialog(false)) return;
            long delBytes = selected.Sum(r => r.DuplicateBytes + r.IntermediateXisfBytes + (r.DeleteMatchedRawCal ? r.ReclaimableRawCalBytes : 0));
            if (MessageBox.Show(string.Format("Reorganize {0} target(s)?\nEstimated Recycle Bin cleanup (grouped by Target): {1}", selected.Count, FormatBytes(delBytes)), "Confirm", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;

            btnExecuteArchive.Enabled = false; btnScanArchive.Enabled = false; pbArchive.Value = 0; pbArchive.Maximum = selected.Count;
            bool flattenPI = true, pruneEmpty = chkPruneEmpty.Checked, archDry = chkArchiveDryRun.Checked, archSiril = rbArchSiril.Checked; _activeTx = archDry ? null : new BatchTransaction { Description = "Archive Reorg (" + selected.Count + " targets)" };
            string recycleStageRoot = Path.Combine(Path.GetTempPath(), "AstroTidy_RecycleStage_" + DateTime.Now.ToString("yyyyMMdd_HHmmss"));
            var ignoreFoldersSet = new HashSet<string>(txtIgnoreFolders.Text.Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(x => x.Trim()), StringComparer.OrdinalIgnoreCase);
            string archRootForCal = txtArchiveRoot.Text.Trim();
            double acRot = _acRotTol, acTemp = _acTempTol, acExp = _acExpPct; int acDays = _acMaxDays;
            var donorMasters = useAutoCal ? CollectDonorMasters(archRootForCal, ignoreFoldersSet) : new List<ScannedFileItem>();
            await Task.Run(() => {
                int done = 0;
                Func<string, string> normFilt = f => {
                    string u = (f ?? "").Trim().ToUpperInvariant();
                    if (u == "R" || u == "RED") return "R"; if (u == "G" || u == "GREEN") return "G";
                    if (u == "B" || u == "BLUE") return "B"; if (u == "L" || u == "LUM" || u == "LUMINANCE") return "L";
                    if (u == "H" || u == "HA" || u == "H-ALPHA" || u == "HALPHA") return "H";
                    if (u == "O" || u == "O3" || u == "OIII") return "O"; if (u == "S" || u == "S2" || u == "SII") return "S";
                    return u;
                };
                foreach (var row in selected) {
                                        string targetRoot = row.FullPath, framesDir = Path.Combine(targetRoot, "Frames"), stackedDir = Path.Combine(targetRoot, "Stacked"), masterCalDir = archSiril ? Path.Combine(targetRoot, "masters") : Path.Combine(framesDir, "Master_Cal"), targetRecycleDir = Path.Combine(recycleStageRoot, row.TargetFolder);
                    if (useAutoCal) {
                        var lights = row.Files.Where(x => x.Category == "RawLight").ToList();
                        var neededFilters = lights.Select(l => normFilt(l.Meta.Filter)).Where(x => x != "NOFILTER").Distinct(StringComparer.OrdinalIgnoreCase).ToList();
                        var existingMfFilters = new HashSet<string>(row.Files.Where(x => x.Category == "MasterFlat").Select(m => normFilt(m.Meta.Filter)), StringComparer.OrdinalIgnoreCase);
                        foreach (string nf in neededFilters) {
                            if (existingMfFilters.Contains(nf)) continue;
                            var bestFlat = donorMasters.Where(m => m.Category == "MasterFlat" && normFilt(m.Meta.Filter) == nf)
                                .Where(m => !row.MedianAngle.HasValue || !m.Meta.RotationAngle.HasValue || AngularDiff(row.MedianAngle.Value, m.Meta.RotationAngle.Value % 180.0) <= acRot)
                                .Where(m => !row.MinDate.HasValue || !m.Meta.DateObs.HasValue || Math.Abs((row.MinDate.Value - m.Meta.DateObs.Value).TotalDays) <= acDays)
                                .OrderBy(m => (row.MinDate.HasValue && m.Meta.DateObs.HasValue) ? Math.Abs((row.MinDate.Value - m.Meta.DateObs.Value).TotalDays) : 9999.0).FirstOrDefault();
                            if (bestFlat != null) { Log(txtArchiveLog, string.Format("  [AutoCal] {0} -> Copied Master Flat ({1}): {2}", row.TargetFolder, nf, Path.GetFileName(bestFlat.FullPath))); if (!archDry) SafeTransferFile(bestFlat.FullPath, masterCalDir, true); }
                            else Log(txtArchiveLog, string.Format("  [AutoCal WARNING] {0}: No matching Master Flat found for filter {1}", row.TargetFolder, nf));
                        }
                        var neededExps = lights.Select(l => l.Meta.Exposure).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
                        var existingMdExps = new HashSet<string>(row.Files.Where(x => x.Category == "MasterDark").Select(m => m.Meta.Exposure), StringComparer.OrdinalIgnoreCase);
                        double? lTemp = lights.Where(l => l.Meta.SensorTemp.HasValue).Select(l => l.Meta.SensorTemp).FirstOrDefault();
                        int? lGain = lights.Where(l => l.Meta.Gain.HasValue).Select(l => l.Meta.Gain).FirstOrDefault();
                        foreach (string ne in neededExps) {
                            if (existingMdExps.Contains(ne)) continue;
                            double targetSec = ParseExpSeconds(ne);
                            var bestDark = donorMasters.Where(m => m.Category == "MasterDark").Where(m => {
                                double dSec = ParseExpSeconds(m.Meta.Exposure);
                                bool expOk = string.Equals(m.Meta.Exposure, ne, StringComparison.OrdinalIgnoreCase) || (targetSec > 0 && dSec > 0 && Math.Abs(dSec - targetSec) / targetSec * 100.0 <= acExp);
                                bool tmpOk = !lTemp.HasValue || !m.Meta.SensorTemp.HasValue || Math.Abs(lTemp.Value - m.Meta.SensorTemp.Value) <= acTemp;
                                bool gnOk = !lGain.HasValue || !m.Meta.Gain.HasValue || lGain.Value == m.Meta.Gain.Value;
                                return expOk && tmpOk && gnOk;
                            }).OrderBy(m => Math.Abs(ParseExpSeconds(m.Meta.Exposure) - targetSec)).FirstOrDefault();
                            if (bestDark != null) { Log(txtArchiveLog, string.Format("  [AutoCal] {0} -> Copied Master Dark ({1}): {2}", row.TargetFolder, ne, Path.GetFileName(bestDark.FullPath))); if (!archDry) SafeTransferFile(bestDark.FullPath, masterCalDir, true); }
                            else Log(txtArchiveLog, string.Format("  [AutoCal WARNING] {0}: No matching Master Dark found for {1}", row.TargetFolder, ne));
                        }
                        if (!row.Files.Any(x => x.Category == "MasterBias")) {
                            var bestBias = donorMasters.Where(m => m.Category == "MasterBias" && (!lGain.HasValue || !m.Meta.Gain.HasValue || lGain.Value == m.Meta.Gain.Value)).FirstOrDefault();
                            if (bestBias != null) { Log(txtArchiveLog, string.Format("  [AutoCal] {0} -> Copied Master Bias: {1}", row.TargetFolder, Path.GetFileName(bestBias.FullPath))); if (!archDry) SafeTransferFile(bestBias.FullPath, masterCalDir, true); }
                        }
                    }
                    bool copiedFlatsOk = !row.CanDeleteFlats || row.Files.Any(x => x.Category == "MasterFlat");
                    bool copiedDarksOk = !row.CanDeleteDarks || row.Files.Any(x => x.Category == "MasterDark");
                    bool copiedBiasesOk = !row.CanDeleteBiases || row.Files.Any(x => x.Category == "MasterBias");

                    if (row.DeleteMatchedRawCal) {
                        var peers = _auditRows.Where(x => (x.FlatGroup ?? "") == (row.FlatGroup ?? "") && x != row).ToList();
                        if (row.CanDeleteFlats && !copiedFlatsOk) {
                            var donorFlats = peers.SelectMany(p => p.Files).Where(x => x.Category == "MasterFlat" && File.Exists(x.FullPath)).ToList();
                            copiedFlatsOk = true;
                            foreach (string nf in row.Files.Where(x => x.Category == "RawFlat").Select(x => normFilt(x.Meta.Filter)).Distinct(StringComparer.OrdinalIgnoreCase)) {
                                var m = donorFlats.FirstOrDefault(df => normFilt(df.Meta.Filter) == nf);
                                if (m != null) { SafeTransferFile(m.FullPath, masterCalDir, true); Log(txtArchiveLog, string.Format("  -> Copied shared Master Flat ({0}) to {1}", nf, row.TargetFolder)); }
                                else copiedFlatsOk = false;
                            }
                        }
                        if (row.CanDeleteDarks && !copiedDarksOk) {
                            var donorDarks = peers.SelectMany(p => p.Files).Where(x => x.Category == "MasterDark" && File.Exists(x.FullPath)).ToList();
                            if (donorDarks.Count == 0) donorDarks = _auditRows.SelectMany(p => p.Files).Where(x => x.Category == "MasterDark" && File.Exists(x.FullPath)).ToList();
                            copiedDarksOk = true;
                            foreach (string ne in row.Files.Where(x => x.Category == "RawDark").Select(x => x.Meta.Exposure).Distinct(StringComparer.OrdinalIgnoreCase)) {
                                var m = donorDarks.FirstOrDefault(dd => string.Equals(dd.Meta.Exposure, ne, StringComparison.OrdinalIgnoreCase));
                                if (m != null) { SafeTransferFile(m.FullPath, masterCalDir, true); Log(txtArchiveLog, string.Format("  -> Copied shared Master Dark ({0}) to {1}", ne, row.TargetFolder)); }
                                else copiedDarksOk = false;
                            }
                        }
                        if (row.CanDeleteBiases && !copiedBiasesOk) {
                            var donorBias = peers.SelectMany(p => p.Files).FirstOrDefault(x => x.Category == "MasterBias" && File.Exists(x.FullPath)) ?? _auditRows.SelectMany(p => p.Files).FirstOrDefault(x => x.Category == "MasterBias" && File.Exists(x.FullPath));
                            if (donorBias != null) { SafeTransferFile(donorBias.FullPath, masterCalDir, true); copiedBiasesOk = true; Log(txtArchiveLog, string.Format("  -> Copied shared Master Bias to {0}", row.TargetFolder)); }
                        }
                    }
                    var archNightMap = new Dictionary<string, Dictionary<DateTime, string>>(StringComparer.OrdinalIgnoreCase);
                    var orderedRowFiles = row.Files.OrderBy(x => x.Meta.DateObs ?? DateTime.MaxValue).ThenBy(x => Path.GetFileName(x.FullPath)).ToList();
                    foreach (var f in orderedRowFiles) {
                        if (!File.Exists(f.FullPath)) continue; if (archDry) { Log(txtArchiveLog, "[DRY-RUN] " + f.Category + ": " + Path.GetFileName(f.FullPath)); continue; }
                        bool shouldRecycle = f.IsDuplicate || (row.DeleteMatchedRawCal && ((f.Category == "RawFlat" && row.CanDeleteFlats && copiedFlatsOk) || (f.Category == "RawDark" && row.CanDeleteDarks && copiedDarksOk) || (f.Category == "RawBias" && row.CanDeleteBiases && copiedBiasesOk)));
                        if (shouldRecycle) { SafeTransferFile(f.FullPath, Path.Combine(targetRecycleDir, f.Category.Replace("Raw", "")), false); continue; }
                        if (f.Category == "RawLight") {
                            string nightDir = GetNoonToNoonNightFolder(f.Meta, archNightMap, f.Meta.Filter);
                            SafeTransferFile(f.FullPath, archSiril ? Path.Combine(targetRoot, "lights") : Path.Combine(framesDir, "Lights", f.Meta.Filter, nightDir, f.Meta.Exposure), false);
                        }
                        else if (f.Category == "RawFlat") SafeTransferFile(f.FullPath, archSiril ? Path.Combine(targetRoot, "flats") : Path.Combine(framesDir, "Flats", f.Meta.Filter), false);
                        else if (f.Category == "RawDark") SafeTransferFile(f.FullPath, archSiril ? Path.Combine(targetRoot, "darks") : Path.Combine(framesDir, "Darks", f.Meta.Exposure), false);
                        else if (f.Category == "RawBias") SafeTransferFile(f.FullPath, archSiril ? Path.Combine(targetRoot, "biases") : Path.Combine(framesDir, "Biases"), false);
                        else if (f.Category.StartsWith("Master")) SafeTransferFile(f.FullPath, masterCalDir, false);
                        else if (f.Category == "Processed") {
                            string fn = Path.GetFileName(f.FullPath);
                            if (Regex.IsMatch(fn, @"^(masterLight|LN_Reference_Light)", RegexOptions.IgnoreCase)) SafeTransferFile(f.FullPath, archSiril ? Path.Combine(targetRoot, "process") : stackedDir, false);
                            else if (Regex.IsMatch(fn, @"(starless|rgb_stars|composed|final|spcc|bxt|nxt|dbe|abe|integration)", RegexOptions.IgnoreCase)) SafeTransferFile(f.FullPath, targetRoot, false);
                            else SafeTransferFile(f.FullPath, Path.Combine(targetRecycleDir, "Processed_XISF"), false);
                        }
                    }
                    if (flattenPI) {
                        string piDir = Directory.GetDirectories(targetRoot).FirstOrDefault(d => Path.GetFileName(d).Equals("PI", StringComparison.OrdinalIgnoreCase));
                        if (piDir != null && Directory.Exists(piDir)) {
                            foreach (string sub in Directory.GetDirectories(piDir)) { string sName = Path.GetFileName(sub); if (sName.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)) SafeMoveDirectory(sub, Path.Combine(targetRoot, "PI_Projects", sName)); else if (sName.StartsWith("Stacked", StringComparison.OrdinalIgnoreCase)) SafeMoveDirectory(sub, Path.Combine(targetRoot, sName)); }
                            foreach (string remFile in Directory.GetFiles(piDir)) SafeTransferFile(remFile, targetRoot, false);
                        }
                    }
                    string pxiProjDestDir = Path.Combine(targetRoot, "PI_Projects");
                    foreach (string sub in Directory.GetDirectories(targetRoot)) {
                        string sName = Path.GetFileName(sub);
                        if (sName.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)) {
                            Directory.CreateDirectory(pxiProjDestDir);
                            SafeMoveDirectory(sub, Path.Combine(pxiProjDestDir, sName));
                        }
                    }
                    string oldProcDir = Path.Combine(targetRoot, "Processed_XISF");
                    if (Directory.Exists(oldProcDir)) {
                        foreach (string pf in Directory.GetFiles(oldProcDir, "*", System.IO.SearchOption.AllDirectories))
                            SafeTransferFile(pf, Path.Combine(targetRecycleDir, "Processed_XISF"), false);
                    }
                    if (pruneEmpty) { GC.Collect(); GC.WaitForPendingFinalizers(); System.Threading.Thread.Sleep(250); PruneEmptyDirectories(targetRoot); } if (!archDry && chkArchAbCsv.Checked) { WriteAstroBinCsvForFolder(targetRoot); Log(txtArchiveLog, "  [AstroBin CSV] Saved astrobin_acquisitions.csv in " + row.TargetFolder); }
                    int c = ++done; Invoke(new Action(() => pbArchive.Value = c)); Log(txtArchiveLog, "Reorganized: " + row.TargetFolder);
                }
                if (Directory.Exists(recycleStageRoot)) {
                    foreach (string objStage in Directory.GetDirectories(recycleStageRoot)) { if (_activeTx != null) _activeTx.Ops.Add(new FileOpRecord { Type = OpType.RecycleBinFolder, SourcePath = objStage, DestPath = "RecycleBin" }); FileSystem.DeleteDirectory(objStage, UIOption.OnlyErrorDialogs, RecycleOption.SendToRecycleBin); }
                    try { Directory.Delete(recycleStageRoot, true); } catch { }
                }
                foreach (var row in selected) {
                    DateTime? stampDate = row.MinDate ?? row.MaxDate;
                    if (stampDate.HasValue && Directory.Exists(row.FullPath)) {
                        try {
                            foreach (string subDir in Directory.GetDirectories(row.FullPath, "*", System.IO.SearchOption.AllDirectories).OrderByDescending(d => d.Length))
                                Directory.SetLastWriteTime(subDir, stampDate.Value);
                            Directory.SetLastWriteTime(row.FullPath, stampDate.Value);
                        } catch { }
                    }
                }
            });
            foreach (var row in selected) {
                    DateTime? stampDate = row.MinDate ?? row.MaxDate;
                    if (stampDate.HasValue && Directory.Exists(row.FullPath)) {
                        foreach (string subDir in Directory.GetDirectories(row.FullPath, "*", System.IO.SearchOption.AllDirectories).OrderByDescending(d => d.Length))
                            ForceFolderTimestamp(subDir, stampDate.Value);
                        ForceFolderTimestamp(row.FullPath, stampDate.Value);
                    }
                }
                string archRoot = txtArchiveRoot.Text.Trim();
                if (Directory.Exists(archRoot)) {
                    var utilFolders = new HashSet<string>(txtIgnoreFolders.Text.Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(x => x.Trim()), StringComparer.OrdinalIgnoreCase);
                    DateTime bottomAnchor = new DateTime(2000, 1, 1);
                    foreach (string dir in Directory.GetDirectories(archRoot)) {
                        if (utilFolders.Contains(Path.GetFileName(dir)))
                            ForceFolderTimestamp(dir, bottomAnchor);
                    }
                }
                if (!archDry && _activeTx != null) { _archUndoMgr.Record(_activeTx); RefreshArrowButtons(); } _activeTx = null; Log(txtArchiveLog, archDry ? "=== DRY-RUN PREVIEW COMPLETE (No files modified) ===" : "=== REORGANIZATION COMPLETE! ===");
            btnScanArchive.Enabled = true;
        }

        private static void SafeTransferFile(string src, string dstDir, bool copy) { try { if (!File.Exists(src)) return; File.SetAttributes(src, FileAttributes.Normal); TransferFile(src, dstDir, copy); } catch { } }
        private static void SafeMoveDirectory(string src, string dst) { try { if (!Directory.Exists(src)) return; if (!Directory.Exists(dst)) { FileSystem.MoveDirectory(src, dst, UIOption.OnlyErrorDialogs); return; } foreach (string f in Directory.GetFiles(src)) SafeTransferFile(f, dst, false); foreach (string d in Directory.GetDirectories(src)) SafeMoveDirectory(d, Path.Combine(dst, Path.GetFileName(d))); try { new DirectoryInfo(src).Attributes = FileAttributes.Normal; Directory.Delete(src, false); } catch { } } catch { } }

        private static void PruneEmptyDirectories(string rootDir, bool allowPruneStandard = false)
        {
            var protectedNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "Stacked" };
            var junkFiles = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "thumbs.db", "desktop.ini", ".ds_store" };
            foreach (string dir in Directory.GetDirectories(rootDir)) {
                string name = Path.GetFileName(dir);
                if (name.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)) continue;
                PruneEmptyDirectories(dir, allowPruneStandard || name.Equals("PI", StringComparison.OrdinalIgnoreCase));
                var files = Directory.GetFiles(dir);
                if (files.Length > 0 && files.All(f => junkFiles.Contains(Path.GetFileName(f)))) { foreach (string jf in files) try { File.SetAttributes(jf, FileAttributes.Normal); File.Delete(jf); } catch { } files = Directory.GetFiles(dir); }
                if ((allowPruneStandard || !protectedNames.Contains(name)) && files.Length == 0 && Directory.GetDirectories(dir).Length == 0) for (int t = 0; t < 3; t++) { try { new DirectoryInfo(dir).Attributes = FileAttributes.Normal; Directory.Delete(dir, true); break; } catch { System.Threading.Thread.Sleep(150); } }
            }
        }

            private async Task CheckForUpdatesAsync(bool manualCheck) {
        try {
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
            string json = await Task.Run(() => {
                using (var wc = new WebClient()) {
                    wc.Headers.Add("User-Agent", "AstroTidy-Updater");
                    return wc.DownloadString(VersionCheckUrl + "?t=" + DateTime.UtcNow.Ticks);
                }
            });
            var info = new JavaScriptSerializer().Deserialize<RemoteVersionInfo>(json);
            if (info == null || string.IsNullOrWhiteSpace(info.version) || string.IsNullOrWhiteSpace(info.url)) return;

            Version remoteVer = new Version(info.version.Trim());
            Version localVer = new Version(CurrentAppVersion);
            if (remoteVer > localVer) {
                string msg = string.Format(
                    "A new version of AstroTidy (v{0}) is available!\nYou are currently running v{1}.\n\nWhat's New:\n{2}\n\nWould you like to download and install it now?",
                    info.version, CurrentAppVersion, info.notes ?? "Bug fixes and improvements.");
                if (MessageBox.Show(msg, "AstroTidy Update Available", MessageBoxButtons.YesNo, MessageBoxIcon.Information) == DialogResult.Yes) {
                    await DownloadAndInstallUpdateAsync(info.url);
                }
            } else if (manualCheck) {
                MessageBox.Show("You are running the latest version (v" + CurrentAppVersion + ").", "Up to Date", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
        } catch {
            if (manualCheck)
                MessageBox.Show("Could not reach update server. Check your internet connection.", "Update Check Failed", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
    }

    private async Task DownloadAndInstallUpdateAsync(string downloadUrl) {
        try {
            string tempExe = Path.Combine(Path.GetTempPath(), "AstroTidy_update.exe");
            string targetExe = Application.ExecutablePath;
            string updaterBat = Path.Combine(Path.GetTempPath(), "astrotidy_swap.bat");

            using (var progForm = new Form { Text = "Downloading Update...", Size = new Size(360, 110), StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog, ControlBox = false }) {
                var lbl = new Label { Text = "Downloading AstroTidy update, please wait...", Location = new Point(20, 22), AutoSize = true };
                progForm.Controls.Add(lbl);
                progForm.Show(this);
                Application.DoEvents();

                await Task.Run(() => {
                    ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
                    using (var wc = new WebClient()) {
                        wc.Headers.Add("User-Agent", "AstroTidy-Updater");
                        wc.DownloadFile(downloadUrl, tempExe);
                    }
                });
            }

            string batScript = string.Format(
                "@echo off\r\n" +
                "timeout /t 2 /nobreak >nul\r\n" +
                "move /y \"{0}\" \"{1}\" >nul\r\n" +
                "start \"\" \"{1}\"\r\n" +
                "del \"%~f0\"\r\n",
                tempExe, targetExe);

            File.WriteAllText(updaterBat, batScript, Encoding.ASCII);
            Process.Start(new ProcessStartInfo {
                FileName = updaterBat,
                WindowStyle = ProcessWindowStyle.Hidden,
                CreateNoWindow = true
            });
            Application.Exit();
        } catch (Exception ex) {
            MessageBox.Show("Update failed: " + ex.Message, "Update Error", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }
    [STAThread]
        public static void Main(string[] args) { Application.EnableVisualStyles(); Application.SetCompatibleTextRenderingDefault(false); Application.Run(new MainForm(args != null && args.Length > 0 ? args[0] : null)); }
    }
}
'@

Set-Content -LiteralPath $CsPath -Value $CSharpCode -Encoding UTF8
[System.IO.File]::WriteAllBytes($IcoPath, [Convert]::FromBase64String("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"))
$CscPath = @("$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe", "$env:WINDIR\Microsoft.NET\Framework\v4.0.30319\csc.exe") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
& $CscPath /nologo /optimize+ /target:winexe /win32icon:"$IcoPath" /out:"$ExePath" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll /reference:Microsoft.VisualBasic.dll "$CsPath"
if (Test-Path -LiteralPath $ExePath) {
    Remove-Item -LiteralPath $CsPath -Force -ErrorAction SilentlyContinue
    $Wsh = New-Object -ComObject WScript.Shell
    foreach ($D in (@([Environment]::GetFolderPath("Desktop"), "$env:USERPROFILE\OneDrive\Desktop") | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $D) { $Sc = $Wsh.CreateShortcut((Join-Path $D "AstroTidy.lnk")); $Sc.TargetPath = $ExePath; $Sc.WorkingDirectory = $AppDir; $Sc.IconLocation = "$IcoPath,0"; $Sc.Save() }
    }
    Start-Process -FilePath $ExePath -WorkingDirectory $AppDir
}



