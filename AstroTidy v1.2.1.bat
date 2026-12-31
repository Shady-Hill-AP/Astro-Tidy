<# :
@echo off
title "Building AstroTidy..."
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
using System.Drawing.Imaging;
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
    // ==================== Safe file handling ====================
    public enum OpType { MoveFile, CopyFile, MoveFolder, MakeFolder, RemoveFolder }
    public class FileOpRecord { public OpType Type { get; set; } public string SourcePath { get; set; } public string DestPath { get; set; } }

    public enum PlanKind { Copy, Move, Remove, Folder, Skip }

    // One line of the plan. Nothing on disk changes until the whole plan has been reviewed.
    public class PlanItem
    {
        public bool Do { get; set; }
        public PlanKind Kind { get; set; }
        public string Source { get; set; }
        public string Dest { get; set; }
        public string Target { get; set; }
        public string Why { get; set; }
        public long SizeBytes { get; set; }
        public bool Decide { get; set; }
        public string ActionText { get { return Kind == PlanKind.Remove ? "Set aside" : Kind == PlanKind.Folder ? "Move folder" : Kind == PlanKind.Skip ? "Leave" : Kind.ToString(); } }
    }

    public static class SafeFiles
    {
        public const string HoldingName = "_AstroTidy Removed", DamagedName = "_Damaged";

        public static bool SamePath(string a, string b) { return string.Equals(Path.GetFullPath(a).TrimEnd('\\', '/'), Path.GetFullPath(b).TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase); }

        public static bool SameContent(string a, string b)
        {
            using (var fa = new FileStream(a, FileMode.Open, FileAccess.Read, FileShare.Read, 1048576, FileOptions.SequentialScan))
            using (var fb = new FileStream(b, FileMode.Open, FileAccess.Read, FileShare.Read, 1048576, FileOptions.SequentialScan))
            {
                if (fa.Length != fb.Length) return false;
                byte[] ba = new byte[1048576], bb = new byte[1048576];
                while (true)
                {
                    int na = Fill(fa, ba), nb = Fill(fb, bb);
                    if (na != nb) return false;
                    if (na == 0) return true;
                    for (int i = 0; i < na; i++) if (ba[i] != bb[i]) return false;
                }
            }
        }
        private static int Fill(Stream s, byte[] b) { int off = 0, n; while (off < b.Length && (n = s.Read(b, off, b.Length - off)) > 0) off += n; return off; }

        // Copies under a temporary name first, so a stopped copy never looks like a finished file. Never overwrites.
        public static void Copy(string src, string dst, bool verify)
        {
            if (File.Exists(dst) || Directory.Exists(dst)) throw new IOException("a file with that name is already there");
            string tmp = dst + ".partial";
            if (File.Exists(tmp)) File.Delete(tmp);
            try
            {
                File.Copy(src, tmp, false);
                if (new FileInfo(tmp).Length != new FileInfo(src).Length || (verify && !SameContent(src, tmp))) throw new IOException("the copy did not match the original");
                File.SetAttributes(tmp, FileAttributes.Normal);
                File.SetLastWriteTimeUtc(tmp, File.GetLastWriteTimeUtc(src));
                File.Move(tmp, dst);
            }
            catch { try { if (File.Exists(tmp)) File.Delete(tmp); } catch { } throw; }
        }

        // Moves without ever overwriting. Between drives, the original is removed only after the copy is checked byte by byte.
        public static void Move(string src, string dst)
        {
            if (File.Exists(dst) || Directory.Exists(dst)) throw new IOException("a file with that name is already there");
            if (SameDrive(src, dst)) { File.Move(src, dst); return; }
            Copy(src, dst, true);
            File.SetAttributes(src, FileAttributes.Normal);
            File.Delete(src);
        }

        public static bool SameDrive(string a, string b) { return string.Equals(Path.GetPathRoot(Path.GetFullPath(a)), Path.GetPathRoot(Path.GetFullPath(b)), StringComparison.OrdinalIgnoreCase); }
    }

    // Hands out names that are free on disk and not already promised to another file in the plan
    public class NameBook
    {
        private readonly HashSet<string> _taken = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        public string Reserve(string dest)
        {
            string dir = Path.GetDirectoryName(dest), stem = Path.GetFileNameWithoutExtension(dest), ext = Path.GetExtension(dest), d = dest;
            for (int n = 2; File.Exists(d) || Directory.Exists(d) || _taken.Contains(d); n++) d = Path.Combine(dir, stem + "_" + n + ext);
            _taken.Add(d);
            return d;
        }
        public void Hold(string path) { _taken.Add(path); }
    }

    public class UndoBatch
    {
        public string FilePath, Description; public bool Undone;
        public List<FileOpRecord> Ops = new List<FileOpRecord>();
    }

    // Undo history that is written to disk as each file is handled, so it survives closing the app or a crash
    public class UndoRedoManager
    {
        private readonly string _dir; private readonly List<UndoBatch> _all = new List<UndoBatch>(); private UndoBatch _cur; private StreamWriter _w;
        private readonly JavaScriptSerializer _js = new JavaScriptSerializer();

        public UndoRedoManager(string name)
        {
            _dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AstroTidy", "undo", name);
            try
            {
                Directory.CreateDirectory(_dir);
                foreach (string f in Directory.GetFiles(_dir, "*.jsonl").OrderBy(x => x))
                {
                    var b = new UndoBatch { FilePath = f };
                    foreach (string line in File.ReadAllLines(f, Encoding.UTF8))
                    {
                        Dictionary<string, object> o; try { o = _js.Deserialize<Dictionary<string, object>>(line); } catch { continue; }
                        if (o == null) continue;
                        if (o.ContainsKey("d")) b.Description = (string)o["d"];
                        else if (o.ContainsKey("u")) b.Undone = (bool)o["u"];
                        else if (o.ContainsKey("t")) b.Ops.Add(new FileOpRecord { Type = (OpType)Convert.ToInt32(o["t"]), SourcePath = (string)o["a"], DestPath = (string)o["b"] });
                    }
                    if (b.Ops.Count > 0) _all.Add(b);
                }
                while (_all.Count > 30) Drop(_all[0]);
            }
            catch { }
        }

        private void Drop(UndoBatch b) { _all.Remove(b); try { File.Delete(b.FilePath); } catch { } }
        // Where files that were moved came from, for every job that can still be undone
        public Dictionary<string, string> Origins()
        {
            var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var b in _all.Where(x => !x.Undone)) foreach (var o in b.Ops) if (o.Type == OpType.MoveFile && o.DestPath != null && o.SourcePath != null) d[o.DestPath] = o.SourcePath;
            return d;
        }
        public bool CanUndo { get { return _cur == null && _all.Any(b => !b.Undone); } }
        public bool CanRedo { get { return _cur == null && _all.Any(b => b.Undone); } }

        public void Begin(string description)
        {
            foreach (var b in _all.Where(x => x.Undone).ToList()) Drop(b);
            _cur = new UndoBatch { Description = description, FilePath = Path.Combine(_dir, DateTime.UtcNow.ToString("yyyyMMddHHmmssfff") + ".jsonl") };
            _w = new StreamWriter(_cur.FilePath, false, new UTF8Encoding(false)) { AutoFlush = true };
            _w.WriteLine(_js.Serialize(new Dictionary<string, object> { { "d", description } }));
        }
        public void Add(OpType t, string a, string b)
        {
            _cur.Ops.Add(new FileOpRecord { Type = t, SourcePath = a, DestPath = b });
            _w.WriteLine(_js.Serialize(new Dictionary<string, object> { { "t", (int)t }, { "a", a }, { "b", b } }));
        }
        public void End()
        {
            if (_cur == null) return;
            _w.Dispose(); _w = null;
            if (_cur.Ops.Count > 0) _all.Add(_cur); else try { File.Delete(_cur.FilePath); } catch { }
            _cur = null;
        }
        private void Mark(UndoBatch b, bool undone) { b.Undone = undone; try { File.AppendAllText(b.FilePath, _js.Serialize(new Dictionary<string, object> { { "u", undone } }) + "\n"); } catch { } }

        public string Undo()
        {
            var b = _all.LastOrDefault(x => !x.Undone); if (b == null) return "Nothing to undo.";
            return Run(b, true);
        }
        public string Redo()
        {
            var b = _all.FirstOrDefault(x => x.Undone); if (b == null) return "Nothing to redo.";
            return Run(b, false);
        }

        private string Run(UndoBatch b, bool undo)
        {
            int ok = 0; var bad = new List<string>();
            var ops = undo ? Enumerable.Reverse(b.Ops) : b.Ops;
            foreach (var op in ops)
            {
                string from = undo ? op.DestPath : op.SourcePath, to = undo ? op.SourcePath : op.DestPath;
                try
                {
                    if (op.Type == OpType.MakeFolder) { if (!undo) Directory.CreateDirectory(op.DestPath); else if (Directory.Exists(op.DestPath) && !Directory.EnumerateFileSystemEntries(op.DestPath).Any()) Directory.Delete(op.DestPath, false); }
                    else if (op.Type == OpType.RemoveFolder) { if (undo) Directory.CreateDirectory(op.SourcePath); else if (Directory.Exists(op.SourcePath) && !Directory.EnumerateFileSystemEntries(op.SourcePath).Any()) Directory.Delete(op.SourcePath, false); }
                    else if (op.Type == OpType.MoveFolder) { if (!Directory.Exists(from)) throw new IOException("the folder is no longer there"); if (Directory.Exists(to)) throw new IOException("a folder with that name is already there"); Directory.CreateDirectory(Path.GetDirectoryName(to)); Directory.Move(from, to); ok++; }
                    else if (op.Type == OpType.MoveFile) { if (!File.Exists(from)) throw new IOException("the file is no longer there"); Directory.CreateDirectory(Path.GetDirectoryName(to)); SafeFiles.Move(from, to); ok++; }
                    else if (undo)
                    {
                        // A copy is removed only while its original still exists and is identical
                        if (!File.Exists(op.DestPath)) continue;
                        if (!File.Exists(op.SourcePath)) throw new IOException("kept, because the original is gone");
                        if (!SafeFiles.SameContent(op.SourcePath, op.DestPath)) throw new IOException("kept, because it has changed since it was copied");
                        File.SetAttributes(op.DestPath, FileAttributes.Normal); File.Delete(op.DestPath); ok++;
                    }
                    else { Directory.CreateDirectory(Path.GetDirectoryName(op.DestPath)); SafeFiles.Copy(op.SourcePath, op.DestPath, false); ok++; }
                }
                catch (Exception ex) { if (op.Type != OpType.MakeFolder && op.Type != OpType.RemoveFolder) bad.Add("  [NOT " + (undo ? "UNDONE" : "REDONE") + "] " + Path.GetFileName(from ?? "") + ": " + ex.Message); }
            }
            if (ok > 0 || bad.Count == 0) Mark(b, undo);
            string head = (undo ? "Undid: " : "Redid: ") + b.Description + " (" + ok + " item(s))";
            return bad.Count == 0 ? head : head + Environment.NewLine + bad.Count + " item(s) could not be changed:" + Environment.NewLine + string.Join(Environment.NewLine, bad.Take(200));
        }
    }

    public class HeaderInfo
    {
        public readonly Dictionary<string, string> Cards = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public string Creator = "";

        public string Text(params string[] keys) { foreach (string k in keys) { string v; if (Cards.TryGetValue(k, out v) && !string.IsNullOrWhiteSpace(v)) return v; } return null; }
        public double? Number(params string[] keys)
        {
            foreach (string k in keys) { string v; double d; if (Cards.TryGetValue(k, out v) && double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out d)) return d; }
            return null;
        }

        public static HeaderInfo Read(string path)
        {
            var h = new HeaderInfo();
            try
            {
                using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 65536))
                {
                    byte[] sig = new byte[16];
                    if (fs.Read(sig, 0, 16) == 16 && Encoding.ASCII.GetString(sig, 0, 8) == "XISF0100")
                    {
                        int len = BitConverter.ToInt32(sig, 8);
                        if (len <= 0 || len > 33554432) return h;
                        byte[] b = new byte[Math.Min(len, fs.Length - 16)]; int off = 0, n;
                        while (off < b.Length && (n = fs.Read(b, off, b.Length - off)) > 0) off += n;
                        string xml = Encoding.UTF8.GetString(b, 0, off);
                        foreach (Match m in Regex.Matches(xml, @"<FITSKeyword\b[^>]*>"))
                        {
                            var kn = Regex.Match(m.Value, @"\bname=""([^""]*)"""); var kv = Regex.Match(m.Value, @"\bvalue=""([^""]*)""");
                            if (kn.Success && kv.Success && !h.Cards.ContainsKey(kn.Groups[1].Value.Trim())) h.Cards[kn.Groups[1].Value.Trim()] = WebUtility.HtmlDecode(kv.Groups[1].Value).Trim().Trim('\'').Trim();
                        }
                        var c = Regex.Match(xml, @"<Property\b[^>]*id=""XISF:CreatorApplication""[^>]*?(?:value=""([^""]*)""[^>]*/>|>([^<]*)<)");
                        if (c.Success) h.Creator = WebUtility.HtmlDecode(c.Groups[1].Value + c.Groups[2].Value).Trim();
                        return h;
                    }
                    // FITS: strict 80-character cards until END, however long the header is
                    fs.Seek(0, SeekOrigin.Begin);
                    byte[] block = new byte[2880]; int total = 0, got;
                    while (total < 576000)
                    {
                        got = 0; int r; while (got < 2880 && (r = fs.Read(block, got, 2880 - got)) > 0) got += r;
                        for (int p = 0; p + 80 <= got; p += 80)
                        {
                            string card = Encoding.ASCII.GetString(block, p, 80), key = card.Substring(0, 8).Trim();
                            if (key == "END") { h.Creator = h.Text("SWCREATE", "CREATOR", "PROGRAM") ?? ""; return h; }
                            if (card[8] != '=' || key == "" || h.Cards.ContainsKey(key)) continue;
                            string v = card.Substring(10).TrimStart();
                            if (v.StartsWith("'")) { int q = 1; var sb = new StringBuilder(); while (q < v.Length) { if (v[q] == '\'') { if (q + 1 < v.Length && v[q + 1] == '\'') { sb.Append('\''); q += 2; continue; } break; } sb.Append(v[q++]); } v = sb.ToString(); }
                            else { int sl = v.IndexOf('/'); if (sl >= 0) v = v.Substring(0, sl); }
                            h.Cards[key] = v.Trim();
                        }
                        total += got; if (got < 2880) break;
                    }
                }
            }
            catch { }
            return h;
        }
    }

    // Finds incomplete and scrambled images
    public static class ImageCheck
    {
        // Returns null when the file looks fine, otherwise a short description of the problem
        public static string Problem(string path, bool deep)
        {
            try
            {
                long size = new FileInfo(path).Length;
                byte[] head = new byte[16];
                using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) if (fs.Read(head, 0, 16) < 16) return "the file is empty or cut off";
                if (Encoding.ASCII.GetString(head, 0, 8) == "XISF0100")
                {
                    int len = BitConverter.ToInt32(head, 8); if (len <= 0 || len + 16L > size) return "the file is cut off";
                    byte[] b = new byte[Math.Min(len, 33554432)];
                    using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) { fs.Seek(16, SeekOrigin.Begin); int o = 0, n; while (o < b.Length && (n = fs.Read(b, o, b.Length - o)) > 0) o += n; }
                    foreach (Match m in Regex.Matches(Encoding.UTF8.GetString(b), @"location=""attachment:(\d+):(\d+)""")) if (long.Parse(m.Groups[1].Value) + long.Parse(m.Groups[2].Value) > size) return "the file is cut off";
                    return null;
                }
                var h = HeaderInfo.Read(path);
                double? bp = h.Number("BITPIX"), n1 = h.Number("NAXIS1"), n2 = h.Number("NAXIS2"), n3 = h.Number("NAXIS3"), nx = h.Number("NAXIS");
                if (!bp.HasValue || !n1.HasValue || !n2.HasValue) return null; // compressed or unusual file: not judged
                long hdr = HeaderLength(path); if (hdr < 0) return "the header is incomplete";
                long data = (long)(n1.Value * n2.Value * (nx >= 3 && n3.HasValue ? n3.Value : 1) * Math.Abs(bp.Value) / 8);
                if (size < hdr + data) return "the file is cut off";
                if (!deep || size > 1500000000L || data < 23040) return null;
                return Shifted(File.ReadAllBytes(path), hdr, data) ? "the image data is scrambled (shows as a ghost image)" : null;
            }
            catch (Exception ex) { return deep ? "it could not be read (" + ex.Message + ")" : null; }
        }

        private static long HeaderLength(string path)
        {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 65536))
            {
                byte[] c = new byte[80];
                for (long p = 0; p < 576000; p += 80) { if (fs.Read(c, 0, 80) < 80) return -1; if (Encoding.ASCII.GetString(c, 0, 8).Trim() == "END") return (p + 80 + 2879) / 2880 * 2880; }
                return -1;
            }
        }

        // The same block of sensor noise twice in a row means the file was copied while it was being rewritten
        public static bool Shifted(byte[] b, long start, long length)
        {
            long end = Math.Min(b.Length, start + length);
            for (int k = 1; k <= 4; k++)
            {
                long lag = 2880L * k;
                for (long p = start; p + lag + 8 <= end; p += 1440)
                {
                    bool same = true;
                    for (int i = 0; i < 8; i++) if (b[p + i] != b[p + lag + i]) { same = false; break; }
                    if (!same) continue;
                    long lo = p, hi = p + 8;
                    while (lo > start && p - lo < lag && b[lo - 1] == b[lo - 1 + lag]) lo--;
                    while (hi + lag < end && hi - p < lag && b[hi] == b[hi + lag]) hi++;
                    if (hi - lo < lag) continue;
                    var distinct = new HashSet<int>();
                    for (long i = lo; i + 1 < hi && distinct.Count <= 12; i += 2) distinct.Add((b[i] << 8) | b[i + 1]);
                    if (distinct.Count > 12) return true;
                }
            }
            return false;
        }
    }

    // Decides whether a master calibration file really stands in for a raw calibration frame
    public static class CalMatch
    {
        // 2 = everything matches, 1 = nothing contradicts it but something is missing from a header, 0 = no match
        public static int Level(ScannedFileItem raw, ScannedFileItem master, double rotTol, int days, double tempTol, out string note)
        {
            note = ""; var r = raw.Meta; var m = master.Meta; var unknown = new List<string>();
            string kind = raw.Category.Substring(3);
            if (master.Category != "Master" + kind) return 0;
            if (r.Binning > 0 && m.Binning > 0 && r.Binning != m.Binning) return 0;
            if (kind == "Flat")
            {
                if (MainForm.FilterKey(r.Filter) != MainForm.FilterKey(m.Filter) || MainForm.FilterKey(r.Filter) == "NOFILTER") return 0;
                if (r.RotationAngle.HasValue && m.RotationAngle.HasValue) { if (MainForm.AngularDiff(r.RotationAngle.Value, m.RotationAngle.Value) > rotTol) return 0; } else unknown.Add("rotation");
                if (r.DateObs.HasValue && m.DateObs.HasValue) { if (Math.Abs((r.DateObs.Value - m.DateObs.Value).TotalDays) > days) return 0; } else unknown.Add("date");
            }
            else
            {
                if (kind != "Bias" && !string.Equals(r.Exposure, m.Exposure, StringComparison.OrdinalIgnoreCase)) return 0;
                if (r.Gain.HasValue && m.Gain.HasValue) { if (r.Gain.Value != m.Gain.Value) return 0; } else unknown.Add("gain");
                if (r.SensorTemp.HasValue && m.SensorTemp.HasValue) { if (Math.Abs(r.SensorTemp.Value - m.SensorTemp.Value) > tempTol) return 0; } else unknown.Add("temperature");
            }
            note = string.Join(" and ", unknown);
            return unknown.Count == 0 ? 2 : 1;
        }

        public static ScannedFileItem Best(ScannedFileItem raw, IEnumerable<ScannedFileItem> masters, double rotTol, int days, double tempTol, out int level, out string note)
        {
            ScannedFileItem best = null; level = 0; note = "";
            foreach (var m in masters) { string n; int l = Level(raw, m, rotTol, days, tempTol, out n); if (l > level) { best = m; level = l; note = n; if (l == 2) break; } }
            return best;
        }
    }

    // Shows every planned change before anything happens
    public class ReviewDialog : AstroForm
    {
        private readonly List<PlanItem> _all; private List<PlanItem> _view;
        private readonly DataGridView _grid; private readonly ComboBox _show; private readonly TextBox _find; private readonly Label _sum;
        private int _sortCol = -1; private bool _asc = true;

        public ReviewDialog(List<PlanItem> items, bool dry, string root)
        {
            _all = items; _view = items;
            Text = dry ? "Dry Run: Nothing Will Be Changed" : "Review the Changes";
            ClientSize = new Size(1160, 640); MinimumSize = new Size(900, 460); StartPosition = FormStartPosition.CenterParent; Font = new Font("Segoe UI", 9.5f); ShowInTaskbar = false; MinimizeBox = false;
            var top = new Label { Location = new Point(14, 12), Size = new Size(1130, 40), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right,
                Text = dry ? "This is what would happen. No files or folders have been changed, and nothing in this window can change them."
                           : "Nothing has been changed yet. Uncheck anything you want to leave where it is. Files that are set aside go to a holding folder. They are not deleted." };
            var l1 = new Label { Text = "Show:", Location = new Point(14, 62), AutoSize = true };
            _show = new ComboBox { Location = new Point(64, 58), Size = new Size(210, 26), DropDownStyle = ComboBoxStyle.DropDownList };
            _show.Items.AddRange(new object[] { "Everything", "Files to set aside", "Needs your decision", "Files to move", "Files to copy", "Left where they are" }); _show.SelectedIndex = 0;
            var l2 = new Label { Text = "Search:", Location = new Point(292, 62), AutoSize = true };
            _find = new TextBox { Location = new Point(352, 59), Size = new Size(250, 25) };
            var on = new Button { Text = "Check All Shown", Location = new Point(620, 57), Size = new Size(130, 28), Enabled = !dry }; var off = new Button { Text = "Uncheck All Shown", Location = new Point(756, 57), Size = new Size(140, 28), Enabled = !dry };
            _grid = new DataGridView { Location = new Point(14, 94), Size = new Size(1132, 462), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, VirtualMode = true, AllowUserToAddRows = false, AllowUserToDeleteRows = false, AllowUserToResizeRows = false, RowHeadersVisible = false, SelectionMode = DataGridViewSelectionMode.FullRowSelect, BackgroundColor = Color.White, AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, ShowCellToolTips = true };
            _grid.Columns.Add(new DataGridViewCheckBoxColumn { HeaderText = "", FillWeight = 26, ReadOnly = dry });
            foreach (var c in new[] { Tuple.Create("What", 62), Tuple.Create("File", 230), Tuple.Create("Target", 90), Tuple.Create("Goes to", 220), Tuple.Create("Why", 260), Tuple.Create("Size", 60) })
                _grid.Columns.Add(new DataGridViewTextBoxColumn { HeaderText = c.Item1, FillWeight = c.Item2, ReadOnly = true, SortMode = DataGridViewColumnSortMode.Programmatic });
            _grid.CellValueNeeded += (s, e) => { if (e.RowIndex >= _view.Count) return; e.Value = e.ColumnIndex == 0 ? (object)_view[e.RowIndex].Do : Cell(_view[e.RowIndex], e.ColumnIndex, root); };
            _grid.CellValuePushed += (s, e) => { if (e.ColumnIndex == 0 && !dry && _view[e.RowIndex].Kind != PlanKind.Skip) { _view[e.RowIndex].Do = Convert.ToBoolean(e.Value); Totals(); } };
            _grid.CellBeginEdit += (s, e) => { if (_view[e.RowIndex].Kind == PlanKind.Skip) e.Cancel = true; };
            _grid.CurrentCellDirtyStateChanged += (s, e) => { if (_grid.IsCurrentCellDirty) _grid.CommitEdit(DataGridViewDataErrorContexts.Commit); };
            _grid.CellToolTipTextNeeded += (s, e) => { if (e.RowIndex >= 0 && e.RowIndex < _view.Count && e.ColumnIndex > 0) { var i = _view[e.RowIndex]; e.ToolTipText = "From: " + i.Source + (i.Dest != null ? "\nTo: " + i.Dest : "") + "\n" + i.Why; } };
            _grid.ColumnHeaderMouseClick += (s, e) => { if (e.ColumnIndex == 0) return; _asc = _sortCol == e.ColumnIndex ? !_asc : true; _sortCol = e.ColumnIndex; Filter(root); };
            _sum = new Label { Location = new Point(14, 564), Size = new Size(1132, 22), Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            var save = new Button { Text = "Save This List...", Location = new Point(14, 594), Size = new Size(130, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            var go = new Button { Text = "Make These Changes", Location = new Point(858, 594), Size = new Size(180, 32), BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, DialogResult = DialogResult.OK, Visible = !dry, Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            var cancel = new Button { Text = dry ? "Close" : "Cancel", Location = new Point(1046, 594), Size = new Size(100, 32), DialogResult = DialogResult.Cancel, Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            _show.SelectedIndexChanged += (s, e) => Filter(root); _find.TextChanged += (s, e) => Filter(root);
            Action<bool> all = v => { foreach (var i in _view) if (i.Kind != PlanKind.Skip) i.Do = v; _grid.Invalidate(); Totals(); };
            on.Click += (s, e) => all(true); off.Click += (s, e) => all(false);
            save.Click += (s, e) =>
            {
                using (var d = new SaveFileDialog { Title = "Save This List", Filter = "Spreadsheet (*.csv)|*.csv", FileName = "AstroTidy_plan_" + DateTime.Now.ToString("yyyyMMdd_HHmm") + ".csv" })
                {
                    if (Night.File(d, this) != DialogResult.OK) return;
                    var sb = new StringBuilder("Checked,What,From,To,Target,Why,Bytes\r\n");
                    foreach (var i in _view) sb.Append(string.Join(",", new[] { i.Do ? "yes" : "no", i.ActionText, Q(i.Source), Q(i.Dest), Q(i.Target), Q(i.Why), i.SizeBytes.ToString() })).Append("\r\n");
                    try { File.WriteAllText(d.FileName, sb.ToString(), new UTF8Encoding(true)); } catch (Exception ex) { NightBox.Show(this, ex.Message, "Could Not Save"); }
                }
            };
            CancelButton = cancel;
            Controls.AddRange(new Control[] { top, l1, _show, l2, _find, on, off, _grid, _sum, save, go, cancel });
            Filter(root);
        }

        private static string Q(string s) { return "\"" + (s ?? "").Replace("\"", "\"\"") + "\""; }
        private static string Cell(PlanItem i, int c, string root)
        {
            if (c == 1) return i.ActionText; if (c == 2) return Path.GetFileName(i.Source); if (c == 3) return i.Target; if (c == 5) return i.Why; if (c == 6) return i.SizeBytes > 0 ? MainForm.FormatBytes(i.SizeBytes) : "";
            string d = i.Dest == null ? "" : Path.GetDirectoryName(i.Dest);
            if (!string.IsNullOrEmpty(root) && d.StartsWith(root, StringComparison.OrdinalIgnoreCase)) d = d.Substring(root.Length).TrimStart('\\', '/');
            string dn = i.Dest == null ? "" : Path.GetFileName(i.Dest);
            return i.Dest != null && !string.Equals(dn, Path.GetFileName(i.Source), StringComparison.OrdinalIgnoreCase) ? Path.Combine(d, dn) + "  (renamed)" : d;
        }

        private void Filter(string root)
        {
            int k = _show.SelectedIndex; string f = _find.Text.Trim();
            IEnumerable<PlanItem> q = _all.Where(i => (k == 0 || (k == 1 && i.Kind == PlanKind.Remove) || (k == 2 && i.Decide) || (k == 3 && (i.Kind == PlanKind.Move || i.Kind == PlanKind.Folder)) || (k == 4 && i.Kind == PlanKind.Copy) || (k == 5 && i.Kind == PlanKind.Skip))
                && (f == "" || i.Source.IndexOf(f, StringComparison.OrdinalIgnoreCase) >= 0 || (i.Dest ?? "").IndexOf(f, StringComparison.OrdinalIgnoreCase) >= 0 || (i.Why ?? "").IndexOf(f, StringComparison.OrdinalIgnoreCase) >= 0));
            if (_sortCol == 6) q = _asc ? q.OrderBy(i => i.SizeBytes) : q.OrderByDescending(i => i.SizeBytes);
            else if (_sortCol > 0) q = _asc ? q.OrderBy(i => Cell(i, _sortCol, root), StringComparer.OrdinalIgnoreCase) : q.OrderByDescending(i => Cell(i, _sortCol, root), StringComparer.OrdinalIgnoreCase);
            _view = q.ToList(); _grid.RowCount = 0; _grid.RowCount = _view.Count; _grid.Invalidate(); Totals();
        }

        private void Totals()
        {
            Func<PlanKind, int> n = k => _all.Count(i => i.Do && i.Kind == k);
            int dec = _all.Count(i => i.Decide && !i.Do);
            _sum.Text = string.Format("Move {0:N0}  |  Copy {1:N0}  |  Set aside {2:N0} ({3})  |  Showing {4:N0} of {5:N0}{6}", n(PlanKind.Move) + n(PlanKind.Folder), n(PlanKind.Copy), n(PlanKind.Remove), MainForm.FormatBytes(_all.Where(i => i.Do && i.Kind == PlanKind.Remove).Sum(i => i.SizeBytes)), _view.Count, _all.Count, dec > 0 ? "  |  " + dec.ToString("N0") + " need your decision" : "");
        }
    }

    // Tabs drawn by the app, so they can be dark
    public class NightTabs : TabControl
    {
        public NightTabs() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); ItemSize = new Size(0, 26); }
        protected override void OnPaint(PaintEventArgs e)
        {
            Color back = Night.On ? Night.Back : SystemColors.Control;
            using (var b = new SolidBrush(back)) e.Graphics.FillRectangle(b, ClientRectangle);
            for (int i = 0; i < TabCount; i++)
            {
                var r = GetTabRect(i); bool sel = i == SelectedIndex;
                using (var b = new SolidBrush(Night.On ? (sel ? Night.Hot : Night.Box) : (sel ? Color.White : Color.FromArgb(228, 230, 234)))) e.Graphics.FillRectangle(b, r);
                using (var p = new Pen(Night.On ? Night.Line : Color.FromArgb(190, 195, 202))) e.Graphics.DrawRectangle(p, r.X, r.Y, r.Width - 1, r.Height);
                TextRenderer.DrawText(e.Graphics, TabPages[i].Text.Trim(), Font, r, Night.On ? (sel ? Night.Bright : Night.Text) : SystemColors.ControlText, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            }
        }
    }

    public class NightBar : Control
    {
        private int _v, _m = 100;
        public ProgressBarStyle Style { get; set; }
        public int Maximum { get { return _m; } set { _m = Math.Max(1, value); Invalidate(); } }
        public int Value { get { return _v; } set { _v = Math.Max(0, Math.Min(_m, value)); Invalidate(); } }
        public NightBar() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); TabStop = false; }
        protected override void OnPaint(PaintEventArgs e)
        {
            using (var b = new SolidBrush(Night.On ? Night.Input : Color.FromArgb(226, 229, 234))) e.Graphics.FillRectangle(b, ClientRectangle);
            using (var b = new SolidBrush(Night.On ? Color.FromArgb(150, 36, 36) : Color.FromArgb(6, 150, 70))) e.Graphics.FillRectangle(b, 0, 0, (int)((long)Width * _v / _m), Height);
            using (var p = new Pen(Night.On ? Night.Line : Color.FromArgb(190, 195, 202))) e.Graphics.DrawRectangle(p, 0, 0, Width - 1, Height - 1);
        }
    }

    // ==================== Night mode, sliders and shared windows ====================
    public static class Night
    {
        public static bool On;
        public static readonly Color Back = Color.FromArgb(14, 4, 4), Box = Color.FromArgb(21, 6, 6), Input = Color.FromArgb(30, 9, 9), Button = Color.FromArgb(46, 12, 12);
        public static readonly Color Line = Color.FromArgb(110, 28, 28), Text = Color.FromArgb(224, 56, 56), Dim = Color.FromArgb(150, 38, 38), Bright = Color.FromArgb(238, 66, 66), Hot = Color.FromArgb(76, 18, 18);

        [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int val, int size);
        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] private static extern int SetWindowTheme(IntPtr h, string app, string id);
        [DllImport("uxtheme.dll", EntryPoint = "#135")] private static extern int SetPreferredAppMode(int mode);
        [DllImport("uxtheme.dll", EntryPoint = "#133")] private static extern bool AllowDarkModeForWindow(IntPtr h, bool allow);
        [DllImport("uxtheme.dll", EntryPoint = "#136")] private static extern void FlushMenuThemes();
        [DllImport("Magnification.dll")] private static extern bool MagInitialize();
        [DllImport("Magnification.dll")] private static extern bool MagSetFullscreenColorEffect(float[] effect);
        private static bool _magReady, _filterOn, _wantFilter;
        private static int _filterDepth;

        private static bool ModernWindows { get { try { return Environment.OSVersion.Platform == PlatformID.Win32NT && Environment.OSVersion.Version.Build >= 0; } catch { return false; } } }

        public static void TitleBar(Form f)
        {
            if (!ModernWindows) return;
            try
            {
                // Windows 11 can color the title bar. Its light style then draws the - [] X buttons in black instead of white.
                int cap = On ? 0x0010103C : unchecked((int)0xFFFFFFFF), txt = On ? 0x003838E0 : unchecked((int)0xFFFFFFFF), brd = On ? 0x001C1C6E : unchecked((int)0xFFFFFFFF);
                bool colored = DwmSetWindowAttribute(f.Handle, 35, ref cap, 4) == 0;
                DwmSetWindowAttribute(f.Handle, 36, ref txt, 4);
                DwmSetWindowAttribute(f.Handle, 34, ref brd, 4);
                int dark = On && !colored ? 1 : 0;
                DwmSetWindowAttribute(f.Handle, 20, ref dark, 4);
            }
            catch { }
        }

        public static void SystemParts()
        {
            if (!ModernWindows) return;
            try { SetPreferredAppMode(On ? 2 : 0); FlushMenuThemes(); } catch { }
        }

        public static void ScrollBars(Control c)
        {
            if (!ModernWindows) return;
            try { AllowDarkModeForWindow(c.Handle, On); } catch { }
            try { SetWindowTheme(c.Handle, On ? "DarkMode_Explorer" : null, null); } catch { }
        }

        // Turns the whole screen red, including other programs. Windows removes it when AstroTidy closes.
        public static bool WholeScreen
        {
            get { return _wantFilter; }
            set { _wantFilter = value; UpdateFilter(); }
        }

        private static void UpdateFilter()
        {
            bool want = On && (_wantFilter || _filterDepth > 0);
            if (want == _filterOn || !ModernWindows) return;
            try
            {
                if (!_magReady) _magReady = MagInitialize();
                if (!_magReady) return;
                float[] red = { 0.35f,0,0,0,0,  0.55f,0,0,0,0,  0.10f,0,0,0,0,  0,0,0,1,0,  0,0,0,0,1 };
                float[] normal = { 1,0,0,0,0,  0,1,0,0,0,  0,0,1,0,0,  0,0,0,1,0,  0,0,0,0,1 };
                if (MagSetFullscreenColorEffect(want ? red : normal)) _filterOn = want;
            }
            catch { }
        }

        public static void Refresh() { UpdateFilter(); }

        // Windows' own file windows cannot be recolored by an app, so the screen turns red while one is open
        public static DialogResult File(CommonDialog d, IWin32Window owner = null)
        {
            _filterDepth++; UpdateFilter();
            try { return owner == null ? d.ShowDialog() : d.ShowDialog(owner); }
            finally { _filterDepth--; UpdateFilter(); }
        }

        public static void Arrow(Graphics g, Rectangle r, Color c, bool up)
        {
            int cx = r.X + r.Width / 2, cy = r.Y + r.Height / 2, s = Math.Max(2, Math.Min(4, Math.Min(r.Width, r.Height) / 3));
            var p = up ? new[] { new Point(cx - s, cy + s / 2), new Point(cx + s, cy + s / 2), new Point(cx, cy - s / 2 - 1) }
                       : new[] { new Point(cx - s, cy - s / 2), new Point(cx + s, cy - s / 2), new Point(cx, cy + s / 2 + 1) };
            using (var b = new SolidBrush(c)) g.FillPolygon(b, p);
        }
    }

    public class NightTip : ToolTip
    {
        public NightTip()
        {
            InitialDelay = 500; ReshowDelay = 120; AutoPopDelay = 30000; ShowAlways = true;
            Draw += (s, e) =>
            {
                using (var b = new SolidBrush(Night.On ? Color.FromArgb(34, 9, 9) : SystemColors.Info)) e.Graphics.FillRectangle(b, e.Bounds);
                using (var p = new Pen(Night.On ? Night.Line : SystemColors.ControlDark)) e.Graphics.DrawRectangle(p, 0, 0, e.Bounds.Width - 1, e.Bounds.Height - 1);
                TextRenderer.DrawText(e.Graphics, e.ToolTipText, e.Font, e.Bounds, Night.On ? Night.Text : SystemColors.InfoText, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            };
            OwnerDraw = true;
        }

        public void Set(Control c, string text) { if (c != null) SetToolTip(c, Wrap(text)); }

        public static string Wrap(string t)
        {
            var sb = new StringBuilder();
            foreach (string para in (t ?? "").Split('\n'))
            {
                if (sb.Length > 0) sb.Append('\n');
                int n = 0;
                foreach (string word in para.Split(' '))
                {
                    if (n > 0 && n + 1 + word.Length > 72) { sb.Append('\n'); n = 0; }
                    else if (n > 0) { sb.Append(' '); n++; }
                    sb.Append(word); n += word.Length;
                }
            }
            return sb.ToString();
        }
    }

    // Sits exactly on top of a dropdown (or a disabled text box) in night mode and draws it in red
    public class NightCover : Control
    {
        public readonly Control Target;
        private int _closedAt;
        private readonly bool _arrowOnly;
        private Rectangle Area { get { return _arrowOnly ? new Rectangle(Target.Right - 20, Target.Top, 20, Target.Height) : Target.Bounds; } }
        public void Place() { if (Bounds != Area) Bounds = Area; }
        public NightCover(Control target)
        {
            Target = target; TabStop = false;
            _arrowOnly = target is ComboBox && ((ComboBox)target).DropDownStyle == ComboBoxStyle.DropDown;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint, true);
            SetStyle(ControlStyles.Selectable, false);
            Anchor = target.Anchor; Font = target.Font; Place();
            EventHandler sync = (s, e) => { Place(); Invalidate(); };
            target.LocationChanged += sync; target.SizeChanged += sync; target.TextChanged += sync; target.GotFocus += sync; target.LostFocus += sync;
            target.EnabledChanged += (s, e) => { if (!(Target is ComboBox)) Visible = Night.On && !Target.Enabled; Invalidate(); };
            var cb = target as ComboBox;
            if (cb != null) { cb.SelectedIndexChanged += sync; cb.DropDownClosed += (s, e) => { _closedAt = Environment.TickCount; Invalidate(); }; }
        }
        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            var cb = Target as ComboBox;
            if (cb == null || !cb.Enabled || e.Button != MouseButtons.Left || unchecked(Environment.TickCount - _closedAt) < 200) return;
            cb.Focus(); cb.DroppedDown = true;
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            var r = ClientRectangle; bool en = Target.Enabled; var cb = Target as ComboBox;
            using (var b = new SolidBrush(Night.Input)) e.Graphics.FillRectangle(b, r);
            int right = cb != null ? 19 : 2;
            string txt = cb != null ? (cb.SelectedIndex >= 0 ? cb.GetItemText(cb.SelectedItem) : "") : Target.Text;
            if (!_arrowOnly) TextRenderer.DrawText(e.Graphics, txt, Target.Font, new Rectangle(2, 0, Math.Max(1, r.Width - right - 2), r.Height), en ? Night.Text : Night.Dim, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            if (cb != null)
            {
                var ar = new Rectangle(r.Width - 18, 1, 17, r.Height - 2);
                using (var b = new SolidBrush(Night.Button)) e.Graphics.FillRectangle(b, ar);
                Night.Arrow(e.Graphics, ar, en ? Night.Text : Night.Dim, false);
            }
            using (var p = new Pen(Target.Focused ? Night.Text : Night.Line)) e.Graphics.DrawRectangle(p, 0, 0, r.Width - 1, r.Height - 1);
        }
    }

    // Every AstroTidy window uses this, so night mode and tooltips are applied before it is shown
    public class AstroForm : Form
    {
        protected override void OnLoad(EventArgs e)
        {
            base.OnLoad(e);
            if (MainForm.Instance != null) MainForm.Instance.PrepareWindow(this);
        }
    }

    public static class NightBox
    {
        public static DialogResult Show(string text) { return Show(null, text, "AstroTidy", MessageBoxButtons.OK, MessageBoxIcon.None); }
        public static DialogResult Show(string text, string caption) { return Show(null, text, caption, MessageBoxButtons.OK, MessageBoxIcon.None); }
        public static DialogResult Show(IWin32Window o, string text, string caption) { return Show(o, text, caption, MessageBoxButtons.OK, MessageBoxIcon.None); }
        public static DialogResult Show(string text, string caption, MessageBoxButtons b, MessageBoxIcon i) { return Show(null, text, caption, b, i); }
        public static DialogResult Show(IWin32Window owner, string text, string caption, MessageBoxButtons buttons, MessageBoxIcon icon)
        {
            if (!Night.On) return owner == null ? MessageBox.Show(text, caption, buttons, icon) : MessageBox.Show(owner, text, caption, buttons, icon);
            using (var f = Build(text, caption, buttons)) return f.ShowDialog(owner ?? MainForm.Instance);
        }

        public static Form Build(string text, string caption, MessageBoxButtons buttons)
        {
            var f = new AstroForm { Text = caption, FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false, MinimizeBox = false, ShowInTaskbar = false, StartPosition = FormStartPosition.CenterParent, Font = new Font("Segoe UI", 9.5f), TopMost = true };
            var lbl = new Label { Text = text, Location = new Point(20, 20), AutoSize = true, MaximumSize = new Size(520, 0), UseMnemonic = false };
            f.Controls.Add(lbl);
            Size sz = lbl.GetPreferredSize(new Size(520, 0));
            var names = buttons == MessageBoxButtons.YesNo ? new[] { "Yes", "No" } : buttons == MessageBoxButtons.YesNoCancel ? new[] { "Yes", "No", "Cancel" } : buttons == MessageBoxButtons.OKCancel ? new[] { "OK", "Cancel" } : new[] { "OK" };
            int w = Math.Max(300, Math.Max(sz.Width + 40, names.Length * 100 + 40));
            f.ClientSize = new Size(w, sz.Height + 84);
            for (int i = 0; i < names.Length; i++)
            {
                var b = new Button { Text = names[i], Size = new Size(88, 30), Location = new Point(w - 20 - (names.Length - i) * 96 + 8, sz.Height + 40), DialogResult = (DialogResult)Enum.Parse(typeof(DialogResult), names[i]) };
                f.Controls.Add(b);
                if (i == 0) f.AcceptButton = b;
                if (i == names.Length - 1) f.CancelButton = b;
            }
            return f;
        }
    }

    // ==================== Clouds and obstructions ====================

    // Reads the raw values of an uncompressed, ZLIB or LZ4 XISF image, without turning them into color
    public static class XisfRaw
    {
        public static float[] Read(string path, out int w, out int h)
        {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            {
                w = h = 0; byte[] sig = new byte[16];
                if (fs.Read(sig, 0, 16) < 16 || Encoding.ASCII.GetString(sig, 0, 8) != "XISF0100") return null;
                int len = BitConverter.ToInt32(sig, 8); if (len <= 0 || len > 64000000) return null;
                byte[] head = new byte[len]; int o = 0, n; while (o < len && (n = fs.Read(head, o, len - o)) > 0) o += n;
                var img = Regex.Match(Encoding.UTF8.GetString(head), "<Image\\b[^>]*>"); if (!img.Success) return null;
                Func<string, string> at = k => Regex.Match(img.Value, "\\b" + k + "=\"([^\"]*)\"").Groups[1].Value;
                string[] g = at("geometry").Split(':'), loc = at("location").Split(':'); if (g.Length < 2 || loc.Length < 3 || loc[0] != "attachment") return null;
                w = int.Parse(g[0]); h = int.Parse(g[1]); byte[] data = new byte[long.Parse(loc[2])]; fs.Seek(long.Parse(loc[1]), SeekOrigin.Begin);
                o = 0; while (o < data.Length && (n = fs.Read(data, o, data.Length - o)) > 0) o += n; if (o < data.Length) return null;
                byte[] raw = DecompressIfNeeded(data, at("compression")); string fmt = at("sampleFormat"); var a = new float[w * h];
                Parallel.For(0, a.Length, i => { a[i] = ReadXisfSample(raw, i, fmt) * 65535f; });
                return a;
            }
        }

        private static byte[] Lz4Decode(byte[] src, int size)
        {
            byte[] dst = new byte[size];
            int s = 0, d = 0;
            while (s < src.Length)
            {
                int token = src[s++], lit = token >> 4, x;
                if (lit == 15) do { x = src[s++]; lit += x; } while (x == 255);
                Buffer.BlockCopy(src, s, dst, d, lit);
                s += lit; d += lit;
                if (s >= src.Length) break;
                int back = src[s] | (src[s + 1] << 8); s += 2;
                int len = token & 15;
                if (len == 15) do { x = src[s++]; len += x; } while (x == 255);
                len += 4;
                if (back == 0 || back > d) throw new Exception("Damaged LZ4 data in XISF file.");
                for (int i = 0; i < len; i++, d++) dst[d] = dst[d - back];
            }
            if (d != size) throw new Exception("Incomplete LZ4 data in XISF file.");
            return dst;
        }

        private static byte[] DecompressIfNeeded(byte[] payload, string compression)
        {
            if (string.IsNullOrWhiteSpace(compression))
                return payload;

            string[] parts = compression.Split(':');
            string codec = parts[0].ToLowerInvariant();
            int uncompressedSize = parts.Length > 1 ? int.Parse(parts[1]) : 0;
            int itemSize = parts.Length > 2 ? int.Parse(parts[2]) : 1;

            if (codec.StartsWith("lz4"))
            {
                byte[] un = Lz4Decode(payload, uncompressedSize);
                return codec.EndsWith("+sh") && itemSize > 1 ? UnshuffleBytes(un, itemSize) : un;
            }
            if (!codec.StartsWith("zlib"))
                throw new Exception("Unsupported XISF compression (" + codec + "). Save master with zlib or no compression in PixInsight.");

            byte[] decompressed = new byte[uncompressedSize];
            using (var ms = new MemoryStream(payload, 2, payload.Length - 2))
            using (var ds = new System.IO.Compression.DeflateStream(ms, System.IO.Compression.CompressionMode.Decompress))
            {
                int offset = 0;
                while (offset < uncompressedSize)
                {
                    int r = ds.Read(decompressed, offset, uncompressedSize - offset);
                    if (r <= 0) break;
                    offset += r;
                }
            }

            if (codec.EndsWith("+sh") && itemSize > 1)
                return UnshuffleBytes(decompressed, itemSize);

            return decompressed;
        }

        private static byte[] UnshuffleBytes(byte[] shuffled, int itemSize)
        {
            int count = shuffled.Length / itemSize;
            byte[] output = new byte[shuffled.Length];
            for (int b = 0; b < itemSize; b++)
            {
                int srcPlane = b * count;
                for (int i = 0; i < count; i++)
                {
                    output[i * itemSize + b] = shuffled[srcPlane + i];
                }
            }
            return output;
        }

        private static float ReadXisfSample(byte[] raw, int index, string format)
        {
            if (format == "Float32")
            {
                int pos = index * 4;
                if (pos + 3 >= raw.Length) return 0f;
                float v = BitConverter.ToSingle(raw, pos);
                return float.IsNaN(v) || float.IsInfinity(v) ? 0f : Math.Max(0f, Math.Min(1f, v));
            }
            if (format == "Float64")
            {
                int pos = index * 8;
                if (pos + 7 >= raw.Length) return 0f;
                double v = BitConverter.ToDouble(raw, pos);
                return double.IsNaN(v) || double.IsInfinity(v) ? 0f : (float)Math.Max(0.0, Math.Min(1.0, v));
            }
            if (format == "UInt16")
            {
                int pos = index * 2;
                if (pos + 1 >= raw.Length) return 0f;
                ushort v = BitConverter.ToUInt16(raw, pos);
                return v / 65535f;
            }
            if (format == "UInt8")
            {
                if (index >= raw.Length) return 0f;
                return raw[index] / 255f;
            }
            if (format == "UInt32")
            {
                int pos = index * 4;
                if (pos + 3 >= raw.Length) return 0f;
                uint v = BitConverter.ToUInt32(raw, pos);
                return (float)(v / 4294967295.0);
            }
            return 0f;
        }

    }

    // What one image shows of the sky
    public class FrameSky
    {
        public string Path, Target = "", Filter = "", Group = "", Reason;
        public int Width, Height, Stars;
        public double RA, Dec, Focal; public bool HasPos;
        public float[] Flux = new float[0];             // brightest stars, brightest first
        public int[] Tiles = new int[SkyCheck.N * SkyCheck.N]; // stars per part of the image
        public DateTime When;
        public bool Bad;
        public float SkyLevel, Noise; public List<int> Spots = new List<int>(); // spots: star positions in the half-size image
        public double Level = 1;                         // brightness of the stars compared with the clear images
    }

    // Finds images where clouds dim the stars, or where something blocks part of the view.
    // Each image is compared only with others of the same target, filter, exposure and camera.
    public static class SkyCheck
    {
        public const string FolderName = "_Obstructed", RejectedName = "_Rejected";
        public const int N = 6, MinFrames = 5, Ranks = 60;

        public static FrameSky Measure(string path) { return Measure(path, null, null); }
        // before gets the untouched pixels, after gets them with the sky taken away
        public static FrameSky Measure(string path, Action<HeaderInfo, float[], int, int> before, Action<HeaderInfo, float[], int, int, FrameSky> after)
        {
            var h = HeaderInfo.Read(path);
            int w, ht; float[] px = ReadPixels(path, h, out w, out ht);
            if (px == null || w < 200 || ht < 200) return null;
            var f = new FrameSky { Path = path, Width = w, Height = ht, Target = (h.Text("OBJECT", "OBJNAME") ?? "").Trim(), Filter = (h.Text("FILTER") ?? "").Trim() };
            Func<string, string> num = k => { double? v = h.Number(k); return v.HasValue ? Math.Round(v.Value, 2).ToString(CultureInfo.InvariantCulture) : ""; };
            f.Group = string.Join("|", new[] { f.Target.ToLowerInvariant(), f.Filter.ToLowerInvariant(), num("EXPTIME") == "" ? num("EXPOSURE") : num("EXPTIME"), num("GAIN"), num("XBINNING"), w + "x" + ht, h.Text("INSTRUME") ?? "" }); f.Focal = h.Number("FOCALLEN") ?? 0;
            double? ra = h.Number("RA"), de = h.Number("DEC");
            if (ra.HasValue && de.HasValue) { f.RA = ra.Value; f.Dec = de.Value; f.HasPos = true; }
            DateTime dt; if (DateTime.TryParse(h.Text("DATE-OBS") ?? "", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out dt)) f.When = dt; else f.When = File.GetLastWriteTimeUtc(path);
            if (before != null) before(h, px, w, ht);
            FindStars(px, w, ht, f);
            if (after != null) after(h, px, w, ht, f);
            return f;
        }

        public static float[] ReadPixels(string path, HeaderInfo h, out int w, out int ht)
        {
            w = ht = 0;
            if (path.EndsWith(".xisf", StringComparison.OrdinalIgnoreCase)) return XisfRaw.Read(path, out w, out ht);
            double? bp = h.Number("BITPIX"), n1 = h.Number("NAXIS1"), n2 = h.Number("NAXIS2");
            if (!bp.HasValue || !n1.HasValue || !n2.HasValue) return null;
            w = (int)n1.Value; ht = (int)n2.Value; int bits = (int)bp.Value, by = Math.Abs(bits) / 8; if (by < 1 || by > 8 || w < 1 || ht < 1 || (long)w * ht > 250000000L) return null;
            double zero = h.Number("BZERO") ?? 0, scale = h.Number("BSCALE") ?? 1; if (scale == 0) scale = 1; if (bits < 0) scale *= 1.0;
            var a = new float[w * ht];
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1048576))
            {
                byte[] c = new byte[80]; long start = -1;
                for (long p = 0; p < 576000; p += 80) { if (fs.Read(c, 0, 80) < 80) return null; if (Encoding.ASCII.GetString(c, 0, 8).Trim() == "END") { start = (p + 80 + 2879) / 2880 * 2880; break; } }
                if (start < 0) return null; fs.Seek(start, SeekOrigin.Begin);
                byte[] row = new byte[w * by], t4 = new byte[4], t8 = new byte[8];
                for (int y = 0; y < ht; y++)
                {
                    int got = 0, r; while (got < row.Length && (r = fs.Read(row, got, row.Length - got)) > 0) got += r;
                    if (got < row.Length) return null;
                    int o = y * w;
                    if (bits == 16) for (int x = 0; x < w; x++) a[o + x] = (float)((short)((row[2 * x] << 8) | row[2 * x + 1]) * scale + zero);
                    else if (bits == 8) for (int x = 0; x < w; x++) a[o + x] = (float)(row[x] * scale + zero);
                    else if (bits == 32) for (int x = 0; x < w; x++) a[o + x] = (float)(((row[4 * x] << 24) | (row[4 * x + 1] << 16) | (row[4 * x + 2] << 8) | row[4 * x + 3]) * scale + zero);
                    else if (bits == -32) for (int x = 0; x < w; x++) { for (int k = 0; k < 4; k++) t4[k] = row[4 * x + 3 - k]; a[o + x] = (float)(BitConverter.ToSingle(t4, 0) * scale + zero); }
                    else if (bits == -64) for (int x = 0; x < w; x++) { for (int k = 0; k < 8; k++) t8[k] = row[8 * x + 7 - k]; a[o + x] = (float)(BitConverter.ToDouble(t8, 0) * scale + zero); }
                    else return null;
                }
            }
            return a;
        }

        private static void FindStars(float[] a, int w, int h, FrameSky f)
        {
            // 1. Take away the sky, separately for each of the four color positions of a color camera
            const int T = 64; int tw = (w + T - 1) / T, th = (h + T - 1) / T; var sky = new float[tw * th * 4]; var buf = new float[(T / 2) * (T / 2)];
            for (int ty = 0; ty < th; ty++) for (int tx = 0; tx < tw; tx++) for (int c = 0; c < 4; c++)
            {
                int n = 0; int x0 = Math.Min(tx * T, Math.Max(0, w - T)) & ~1, y0 = Math.Min(ty * T, Math.Max(0, h - T)) & ~1;
                for (int y = y0 + (c >> 1); y < Math.Min(h, y0 + T); y += 2) for (int x = x0 + (c & 1); x < Math.Min(w, x0 + T); x += 2) { float v = a[y * w + x]; if (!float.IsNaN(v) && n < buf.Length) buf[n++] = v; }
                Array.Sort(buf, 0, n); sky[(ty * tw + tx) * 4 + c] = n > 0 ? buf[n / 2] : 0;
            }
            System.Threading.Tasks.Parallel.For(0, h, y => {
                float gy = (y + 0.5f) / T - 0.5f; int y0 = (int)Math.Floor(gy); float fy = gy - y0; int ya = Math.Max(0, Math.Min(th - 1, y0)), yb = Math.Max(0, Math.Min(th - 1, y0 + 1));
                for (int x = 0; x < w; x++)
                {
                    float gx = (x + 0.5f) / T - 0.5f; int xi = (int)Math.Floor(gx); float fx = gx - xi; int xa = Math.Max(0, Math.Min(tw - 1, xi)), xb = Math.Max(0, Math.Min(tw - 1, xi + 1)), c = (y & 1) * 2 + (x & 1);
                    float s = (sky[(ya * tw + xa) * 4 + c] * (1 - fx) + sky[(ya * tw + xb) * 4 + c] * fx) * (1 - fy) + (sky[(yb * tw + xa) * 4 + c] * (1 - fx) + sky[(yb * tw + xb) * 4 + c] * fx) * fy;
                    float v = a[y * w + x] - s; a[y * w + x] = float.IsNaN(v) ? 0 : v;
                }
            });
            // 2. Drop hot pixels (bright, with nothing around them), then add up groups of 2 x 2 pixels
            int bw = w / 2, bh = h / 2; var b = new float[bw * bh];
            System.Threading.Tasks.Parallel.For(1, bh - 1, by => {
                for (int bx = 1; bx < bw - 1; bx++)
                {
                    float sum = 0;
                    for (int dy = 0; dy < 2; dy++) for (int dx = 0; dx < 2; dx++)
                    {
                        int p = (by * 2 + dy) * w + bx * 2 + dx; float v = a[p];
                        if (v > 0) { float near = a[p - 1] + a[p + 1] + a[p - w] + a[p + w] + a[p - w - 1] + a[p - w + 1] + a[p + w - 1] + a[p + w + 1]; if (near < v * 0.8f) v = Math.Max(0, near / 8); }
                        sum += v;
                    }
                    b[by * bw + bx] = sum;
                }
            });
            // 3. Noise, from the middle part of the values
            var smp = new float[Math.Min(200000, b.Length)]; int step = Math.Max(1, b.Length / smp.Length), m = 0;
            for (int i = 0; i < b.Length && m < smp.Length; i += step) smp[m++] = b[i];
            Array.Sort(smp, 0, m); float med = smp[m / 2], sig = Math.Max(0.5f, (smp[(int)(m * 0.84)] - smp[(int)(m * 0.16)]) / 2);
            // 4. Every bright, star-shaped spot
            var found = new List<float>(); var spots = new List<int>(); object gate = new object();
            System.Threading.Tasks.Parallel.For(1, 33, part => {
                var fl = new List<float>(); var sp = new List<int>(); int ys = Math.Max(5, bh * (part - 1) / 32), ye = Math.Min(bh - 5, bh * part / 32);
                for (int y = ys; y < ye; y++) for (int x = 5; x < bw - 5; x++)
                {
                    int p = y * bw + x; float v = b[p] - med; if (v < 5 * sig) continue;
                    if (b[p - 1] > b[p] || b[p + 1] >= b[p] || b[p - bw] > b[p] || b[p + bw] >= b[p] || b[p - bw - 1] > b[p] || b[p - bw + 1] > b[p] || b[p + bw - 1] >= b[p] || b[p + bw + 1] >= b[p]) continue;
                    float s3 = 0; for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) s3 += b[p + dy * bw + dx] - med;
                    if (s3 < 15 * sig || s3 < 1.35f * v) continue;
                    // Brightness above a ring close to the star, so nebulae do not count as light from the star
                    float s7 = 0, ring = 0; int n7 = 0, nr = 0;
                    for (int dy = -5; dy <= 5; dy++) for (int dx = -5; dx <= 5; dx++) { int d2 = dx * dx + dy * dy; float q = b[p + dy * bw + dx]; if (d2 <= 10) { s7 += q; n7++; } else if (d2 >= 20 && d2 <= 27) { ring += q; nr++; } }
                    float flux = s7 - ring / nr * n7; if (flux < 15 * sig) continue;
                    if (b[p] - ring / nr < 4 * sig) continue;
                    // A thin line such as a satellite trail is bright in one direction only
                    float hx = b[p - 3] + b[p + 3], vy = b[p - 3 * bw] + b[p + 3 * bw], d1 = b[p - 3 * bw - 3] + b[p + 3 * bw + 3], d3 = b[p - 3 * bw + 3] + b[p + 3 * bw - 3]; float mx = Math.Max(Math.Max(hx, vy), Math.Max(d1, d3)) - 2 * med;
                    if (mx > 1.5f * v) continue;
                    fl.Add(flux); sp.Add(p);
                }
                lock (gate) { found.AddRange(fl); spots.AddRange(sp); }
            });
            f.Stars = found.Count; f.Noise = sig; f.Spots = spots; var lv = (float[])sky.Clone(); Array.Sort(lv); f.SkyLevel = lv[lv.Length / 2];
            foreach (int p in spots) f.Tiles[Math.Min(N - 1, (p / bw) * N / bh) * N + Math.Min(N - 1, (p % bw) * N / bw)]++;
            found.Sort((x, y) => y.CompareTo(x)); f.Flux = found.Take(Ranks).ToArray();
        }

        // A value from the clearest images, but not from one single image when there are enough
        private static double Clearest(List<double> v) { v.Sort(); return v[Math.Max(0, Math.Min((int)Math.Floor(0.9 * (v.Count - 1) + 0.5), v.Count >= 6 ? v.Count - 2 : v.Count - 1))]; }
        private static double Pick(List<double> v, double q) { v.Sort(); return v.Count == 0 ? 0 : v[(int)Math.Min(v.Count - 1, Math.Floor(q * (v.Count - 1) + 0.5))]; }

        // Compares the images of one group. strict: 0 = only the worst, 1 = normal, 2 = also thin clouds.
        // Returns false when there is not enough to compare with.
        public static bool Judge(List<FrameSky> all, int strict, out string note)
        {
            note = null; foreach (var f in all) { f.Bad = false; f.Reason = null; f.Level = 1; }
            if (all.Count < MinFrames) { note = "only " + all.Count + " image(s) to compare, at least " + MinFrames + " are needed"; return false; }
            // The clear images are the better part of the group
            var refFlux = new double[Ranks]; for (int k = 0; k < Ranks; k++) refFlux[k] = Clearest(all.Select(f => k < f.Flux.Length ? (double)f.Flux[k] : 0).ToList());
            double refStars = Clearest(all.Select(f => (double)f.Stars).ToList());
            int use = 0; while (use < Ranks && refFlux[use] > 0) use++;
            if (use < 12) { note = "too few stars in these images to judge them"; return false; }
            double limit = strict == 0 ? 0.35 : strict == 2 ? 0.7 : 0.5;
            foreach (var f in all)
            {
                // The very brightest stars are often overexposed, so they are left out
                var r = new List<double>(); for (int k = Math.Min(4, use / 4); k < use; k++) r.Add((k < f.Flux.Length ? f.Flux[k] : 0) / refFlux[k]);
                f.Level = Math.Min(1, Pick(r, 0.5));
                if (f.Stars < 0.12 * refStars) { f.Bad = true; f.Level = Math.Min(f.Level, f.Stars / refStars); f.Reason = f.Stars == 0 ? "No stars visible (thick clouds, or the view is blocked)" : "Almost no stars visible (thick clouds, or the view is blocked)"; }
                else if (f.Level < limit && f.Stars < (strict == 2 ? 0.95 : 0.85) * refStars) { f.Bad = true; f.Reason = "Stars are " + Math.Round((1 - f.Level) * 100) + "% dimmer than in your clear images (clouds, or the view is partly blocked)"; }
            }
            var clear = all.Where(f => !f.Bad).ToList(); if (clear.Count < 3) return true;
            foreach (int g in new[] { N, N / 2 })
            {
                int s = N / g; Func<FrameSky, int, int, int> cnt = (f, x, y) => { int c = 0; for (int j = 0; j < s; j++) for (int i = 0; i < s; i++) c += f.Tiles[(y * s + j) * N + x * s + i]; return c; };
                foreach (var f in all.Where(z => !z.Bad).ToList())
                {
                    // The same part of the image, or the opposite part after a meridian flip, whichever fits better
                    int best = int.MaxValue, usable = 0;
                    foreach (bool flip in new[] { false, true })
                    {
                        var blocked = new bool[g, g]; int ok = 0;
                        for (int y = 0; y < g; y++) for (int x = 0; x < g; x++)
                        {
                            var o = clear.Where(z => z != f).Select(z => (double)(flip ? cnt(z, g - 1 - x, g - 1 - y) : cnt(z, x, y))).ToList(); double want = Pick(o, 0.35) * Math.Min(1, f.Stars / Math.Max(1, refStars) + 0.25);
                            if (want < 9) continue; ok++; if (cnt(f, x, y) <= want * 0.12) blocked[x, y] = true;
                        }
                        int big = 0; var seen = new bool[g, g];
                        for (int y = 0; y < g; y++) for (int x = 0; x < g; x++) if (blocked[x, y] && !seen[x, y])
                        {
                            int size = 0; bool edge = false; var st = new Stack<int>(); st.Push(y * g + x); seen[x, y] = true;
                            while (st.Count > 0) { int q = st.Pop(), qx = q % g, qy = q / g; size++; if (qx == 0 || qy == 0 || qx == g - 1 || qy == g - 1) edge = true; foreach (var d in new[] { new[] { 1, 0 }, new[] { -1, 0 }, new[] { 0, 1 }, new[] { 0, -1 } }) { int nx = qx + d[0], ny = qy + d[1]; if (nx >= 0 && ny >= 0 && nx < g && ny < g && blocked[nx, ny] && !seen[nx, ny]) { seen[nx, ny] = true; st.Push(ny * g + nx); } } }
                            if (edge && size > big) big = size;
                        }
                        if (big < best) best = big; usable = Math.Max(usable, ok);
                    }
                    int need = g == N ? (strict == 2 ? 2 : strict == 0 ? 6 : 3) : (strict == 0 ? 2 : 1);
                    if (usable > 0 && best >= need && best != int.MaxValue) { f.Bad = true; f.Reason = "About " + Math.Round(best * 100.0 / (g * g)) + "% of the image has no stars (something is blocking part of the view)"; }
                }
            }
            // One whole side of the image that lost many of its stars, such as a roof or wall at the edge
            var ok2 = all.Where(f => !f.Bad).ToList();
            foreach (var f in ok2)
            {
                double worst = 0;
                foreach (bool flip in new[] { false, true })
                {
                    double low = 1;
                    for (int side = 0; side < 4; side++)
                    {
                        int sd = side; Func<FrameSky, int, double> strip = (z, q) => { double c = 0; for (int k = 0; k < N; k++) c += z.Tiles[q == 0 ? k : q == 1 ? (N - 1) * N + k : q == 2 ? k * N : k * N + N - 1]; return c / Math.Max(1, z.Stars); };
                        double want = Pick(ok2.Where(z => z != f).Select(z => strip(z, flip ? sd ^ 1 : sd)).ToList(), 0.35);
                        if (want * refStars >= 40) low = Math.Min(low, strip(f, sd) / want);
                    }
                    worst = Math.Max(worst, low);
                }
                if (worst < (strict == 0 ? 0.2 : strict == 2 ? 0.6 : 0.45)) { f.Bad = true; f.Reason = "One side of the image has lost most of its stars (something is blocking the edge of the view)"; }
            }
            return true;
        }

        // Puts images that point at nearly the same place together
        public static List<List<FrameSky>> Groups(IEnumerable<FrameSky> frames)
        {
            var res = new List<List<FrameSky>>();
            foreach (var f in frames.OrderBy(x => x.When))
            {
                var g = res.FirstOrDefault(l => l[0].Group == f.Group && SameField(l[0], f));
                if (g == null) res.Add(g = new List<FrameSky>()); g.Add(f);
            }
            return res;
        }
        public static bool SameField(FrameSky a, FrameSky b)
        {
            if (a.Focal > 0 && b.Focal > 0 && Math.Abs(a.Focal - b.Focal) > 0.1 * a.Focal) return false; // solved focal lengths differ slightly from image to image
            if (!a.HasPos || !b.HasPos) return true;
            double dr = Math.Abs(a.RA - b.RA); if (dr > 180) dr = 360 - dr;
            return Math.Abs(a.Dec - b.Dec) < 0.15 && dr * Math.Cos(a.Dec * Math.PI / 180) < 0.15;
        }

        // The target folder an image belongs to: the one that holds Frames or Lights. Without those, it is the chosen folder.
        public static string TargetRoot(string file, string chosen)
        {
            Func<string, string> up = System.IO.Path.GetDirectoryName, name = p => (System.IO.Path.GetFileName(p) ?? "").ToLowerInvariant();
            chosen = chosen.TrimEnd('\\', '/');
            for (string d = up(file); !string.IsNullOrEmpty(d); d = up(d))
            {
                if (name(d) == "frames") return up(d);
                if (name(d) != "lights") continue;
                string p = up(d); if (name(p) == "frames") return up(p);
                if (p.Length >= chosen.Length) return p;
            }
            return chosen;
        }
        public static string FilterFolder(string filter) { string f = Regex.Replace(filter ?? "", @"[\\/:*?""<>|\x00-\x1f]", "_").Trim().TrimEnd('.', ' '); return f == "" ? "NoFilter" : f; }
    }

    // ==================== Review Bad Frames ====================

    // Sends files to the Windows Recycle Bin. Refuses when the drive has none, so nothing is lost for good.
    public static class Recycler
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct Op64 { public IntPtr hwnd; public uint wFunc; [MarshalAs(UnmanagedType.LPWStr)] public string pFrom; [MarshalAs(UnmanagedType.LPWStr)] public string pTo; public ushort fFlags; public int fAborted; public IntPtr hNames; [MarshalAs(UnmanagedType.LPWStr)] public string title; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 1)]
        private struct Op32 { public IntPtr hwnd; public uint wFunc; [MarshalAs(UnmanagedType.LPWStr)] public string pFrom; [MarshalAs(UnmanagedType.LPWStr)] public string pTo; public ushort fFlags; public int fAborted; public IntPtr hNames; [MarshalAs(UnmanagedType.LPWStr)] public string title; }
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, EntryPoint = "SHFileOperationW")] private static extern int Run64(ref Op64 op);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, EntryPoint = "SHFileOperationW")] private static extern int Run32(ref Op32 op);
        public static Func<string, bool> Test; // used by automated tests

        public static bool HasBin(string path)
        {
            if (Test != null) return true;
            try { return !path.StartsWith(@"\\") && new DriveInfo(Path.GetPathRoot(Path.GetFullPath(path))).DriveType == DriveType.Fixed; } catch { return false; }
        }
        public static bool Send(string file, IntPtr owner)
        {
            if (Test != null) return Test(file);
            if (!HasBin(file) || !File.Exists(file)) return false;
            // Undo allowed, no question for each file, but Windows still warns when a file can't go to the bin
            const ushort flags = 0x40 | 0x10 | 0x4000 | 0x4; string from = Path.GetFullPath(file) + "\0\0";
            try
            {
                if (IntPtr.Size == 8) { var o = new Op64 { hwnd = owner, wFunc = 3, pFrom = from, fFlags = flags }; Run64(ref o); }
                else { var o = new Op32 { hwnd = owner, wFunc = 3, pFrom = from, fFlags = flags }; Run32(ref o); }
            }
            catch { return false; }
            return !File.Exists(file);
        }
    }

    // Turns an image file into a picture with AstroPull's automatic stretch (STF, STF+ or STF++)
    public static class QuickView
    {
        public static Bitmap Render(string path, int boost, bool red)
        {
            var h = HeaderInfo.Read(path); int w, ht; float[] a = SkyCheck.ReadPixels(path, h, out w, out ht);
            if (a == null) throw new Exception("This file can't be shown. It may be damaged.");
            return FromPixels(h, a, w, ht, boost, red);
        }
        public static Bitmap FromPixels(HeaderInfo h, float[] a, int w, int ht, int boost, bool red)
        {
            double? bp = h.Number("BITPIX"); float div = 65535f;
            if (bp.HasValue && bp.Value == 8) div = 255f; else if (bp.HasValue && bp.Value == 32) div = 4294967295f;
            else if (bp.HasValue && bp.Value < 0) { float mx = 0; for (int i = 0; i < a.Length; i += 7) if (a[i] > mx) mx = a[i]; if (mx <= 1.5f) div = 1f; }
            string pat = (h.Text("BAYERPAT", "COLORTYP") ?? "").ToUpperInvariant(); bool color = pat.Length >= 4 && pat.IndexOf('R') >= 0 && pat.IndexOf('B') >= 0;
            int bin = color || (long)w * ht > 16000000L ? 2 : 1, ow = w / bin, oh = ht / bin; int W = w; float D = div; float[] A = a;
            var c = new float[color ? 3 : 1][]; for (int k = 0; k < c.Length; k++) c[k] = new float[ow * oh];
            Parallel.For(0, oh, y =>
            {
                for (int x = 0; x < ow; x++)
                {
                    int o = y * ow + x, p = y * bin * W + x * bin;
                    if (bin == 1) { c[0][o] = A[p] / D; continue; }
                    if (!color) { c[0][o] = (A[p] + A[p + 1] + A[p + W] + A[p + W + 1]) / 4 / D; continue; }
                    float g = 0; for (int k = 0; k < 4; k++) { float v = A[p + (k >> 1) * W + (k & 1)] / D; char f = pat[k]; if (f == 'R') c[0][o] = v; else if (f == 'B') c[2][o] = v; else g += v / 2; }
                    c[1][o] = g;
                }
            });
            var sh = new float[c.Length]; var mid = new float[c.Length];
            for (int k = 0; k < c.Length; k++) { float bg = Stf(c[k], boost, out sh[k], out mid[k]); c[k] = NoHotPixels(c[k], ow, oh, bg); }
            var bmp = new Bitmap(ow, oh, PixelFormat.Format24bppRgb); var bd = bmp.LockBits(new Rectangle(0, 0, ow, oh), ImageLockMode.WriteOnly, PixelFormat.Format24bppRgb);
            try
            {
                int stride = bd.Stride; long scan = bd.Scan0.ToInt64();
                Parallel.For(0, oh, y =>
                {
                    var line = new byte[stride];
                    for (int x = 0; x < ow; x++) for (int k = 0; k < 3; k++) { int q = c.Length == 1 ? 0 : 2 - k; line[x * 3 + k] = (byte)(Mtf(c[q][y * ow + x], sh[q], mid[q]) * 255f + 0.5f); }
                    // Night mode shows the picture in red only
                    if (red) for (int x = 0; x < ow; x++) { float l = (line[x * 3] * 0.15f + line[x * 3 + 1] * 0.45f + line[x * 3 + 2] * 0.4f) * 0.85f; line[x * 3] = line[x * 3 + 1] = (byte)(l * 0.06f); line[x * 3 + 2] = (byte)l; }
                    Marshal.Copy(line, 0, new IntPtr(scan + (long)y * stride), stride);
                });
            }
            finally { bmp.UnlockBits(bd); }
            return bmp;
        }

        private static float[] NoHotPixels(float[] a, int w, int h, float bg)
        {
            var b = (float[])a.Clone();
            Parallel.For(1, h - 1, y =>
            {
                for (int x = 1; x < w - 1; x++)
                {
                    int p = y * w + x; float v = a[p] - bg; if (v <= 0) continue; float m = 0;
                    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) if (i != 0 || j != 0) m = Math.Max(m, a[p + j * w + i] - bg);
                    if (v > 3 * m) b[p] = bg + m;
                }
            });
            return b;
        }
        private static float Mtf(float x, float s, float m)
        {
            x = (x - s) / Math.Max(1e-6f, 1f - s); if (!(x > 0f)) return 0f; if (x >= 1f) return 1f;
            float d = (2f * m - 1f) * x - m; return Math.Abs(d) < 1e-9f ? 0f : Math.Max(0f, Math.Min(1f, (m - 1f) * x / d));
        }
        // The same numbers as AstroPull's live preview
        private static float Stf(float[] ch, int boost, out float shadow, out float midtone)
        {
            int step = Math.Max(1, ch.Length / 40000); var s = new List<float>(); for (int i = 0; i < ch.Length; i += step) if (ch[i] > 0f && ch[i] < 1f) s.Add(ch[i]);
            shadow = 0f; midtone = 0.5f; if (s.Count < 16) return 0f; s.Sort(); float med = s[s.Count / 2]; var dev = s.Select(v => Math.Abs(v - med)).ToList(); dev.Sort(); float mad = dev[dev.Count / 2] * 1.4826f;
            float t = boost == 2 ? 0.43f : boost == 1 ? 0.34f : 0.25f, clip = boost == 2 ? -4.2f : boost == 1 ? -3.5f : -2.8f;
            shadow = mad < 1e-7f ? med * 0.5f : Math.Max(0f, Math.Min(med + clip * mad, med * 0.96f)); float m = Math.Max(1e-5f, med - shadow);
            midtone = Math.Max(0.0002f, Math.Min(0.9995f, m * (t - 1f) / ((2f * t - 1f) * m - t))); return med;
        }
    }

    // Shows one picture. Fits it to the window, or shows it full size where it can be dragged.
    public class PictureCanvas : Control
    {
        private Bitmap _img, _part; private string _msg = ""; private bool _full; private PointF _c = new PointF(0.5f, 0.5f); private Point _down; private PointF _c0; private bool _drag;
        public PictureCanvas() { SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true); }
        public List<float[]> Lines; // trails, as x1 y1 x2 y2 from 0 to 1
        public bool FullSize { get { return _full; } set { _full = value; Cursor = value ? Cursors.SizeAll : Cursors.Default; Invalidate(); } }
        public void Show(Bitmap b, string msg) { _img = b; _msg = msg ?? ""; Invalidate(); }
        protected override void OnMouseDown(MouseEventArgs e) { base.OnMouseDown(e); _down = e.Location; _c0 = _c; _drag = _full; }
        protected override void OnMouseUp(MouseEventArgs e) { base.OnMouseUp(e); _drag = false; }
        protected override void OnMouseMove(MouseEventArgs e)
        {
            base.OnMouseMove(e); if (!_drag || _img == null) return;
            _c = new PointF(Math.Max(0, Math.Min(1, _c0.X - (e.X - _down.X) / (float)_img.Width)), Math.Max(0, Math.Min(1, _c0.Y - (e.Y - _down.Y) / (float)_img.Height))); Invalidate();
        }
        protected override void OnMouseDoubleClick(MouseEventArgs e)
        {
            base.OnMouseDoubleClick(e); if (_img == null) return;
            if (!_full) { var r = Fit(); _c = new PointF(Math.Max(0, Math.Min(1, (e.X - r.X) / (float)r.Width)), Math.Max(0, Math.Min(1, (e.Y - r.Y) / (float)r.Height))); }
            FullSize = !_full;
        }
        private Rectangle Fit() { float s = Math.Min(Width / (float)_img.Width, Height / (float)_img.Height); int w = Math.Max(1, (int)(_img.Width * s)), h = Math.Max(1, (int)(_img.Height * s)); return new Rectangle((Width - w) / 2, (Height - h) / 2, w, h); }
        protected override void OnPaint(PaintEventArgs e)
        {
            e.Graphics.Clear(Night.On ? Color.FromArgb(8, 2, 2) : Color.FromArgb(24, 24, 24));
            if (_img != null)
            {
                if (!_full) { e.Graphics.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBilinear; e.Graphics.DrawImage(_img, Fit());
                    if (Lines != null)
                    {
                        var r = Fit(); e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                        using (var p = new Pen(Night.On ? Night.Bright : Color.FromArgb(255, 200, 0), 1.5f) { DashStyle = System.Drawing.Drawing2D.DashStyle.Dash })
                            foreach (var l in Lines)
                            {
                                float x1 = r.X + l[0] * r.Width, y1 = r.Y + l[1] * r.Height, x2 = r.X + l[2] * r.Width, y2 = r.Y + l[3] * r.Height, len = (float)Math.Sqrt((x2 - x1) * (x2 - x1) + (y2 - y1) * (y2 - y1)); if (len < 1) continue;
                                float nx = -(y2 - y1) / len * 7, ny = (x2 - x1) / len * 7; e.Graphics.DrawLine(p, x1 + nx, y1 + ny, x2 + nx, y2 + ny); e.Graphics.DrawLine(p, x1 - nx, y1 - ny, x2 - nx, y2 - ny);
                            }
                    } }
                else
                {
                    // Only the part that is visible, pixel for pixel
                    int w = Math.Min(Width, _img.Width), h = Math.Min(Height, _img.Height), sx = Math.Max(0, Math.Min(_img.Width - w, (int)(_c.X * _img.Width - Width / 2f))), sy = Math.Max(0, Math.Min(_img.Height - h, (int)(_c.Y * _img.Height - Height / 2f)));
                    if (_part != null) _part.Dispose(); _part = _img.Clone(new Rectangle(sx, sy, w, h), PixelFormat.Format32bppRgb);
                    e.Graphics.DrawImage(_part, new Rectangle((Width - w) / 2, (Height - h) / 2, w, h));
                }
            }
            if (_msg != "") TextRenderer.DrawText(e.Graphics, _msg, Font, ClientRectangle, Night.On ? Night.Text : Color.White, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.WordBreak);
        }
    }

    public class FrameChoice { public string Path; public int Mark; } // 0 = not decided, 1 = keep, 2 = discard

    public class ReviewFramesDialog : AstroForm
    {
        // apply(keep, discard) carries out the choices and returns the files it handled
        private readonly Func<List<string>, List<string>, List<string>> _apply; private readonly Func<List<string>> _pick; private readonly Func<string, string> _keepTo;
        private List<FrameChoice> _items = new List<FrameChoice>(); private readonly ListBox _list; private readonly PictureCanvas _pic; private readonly Label _name, _sum; private readonly Button _go, _stretch, _zoom;
        private readonly Dictionary<string, Bitmap> _cache = new Dictionary<string, Bitmap>(); private readonly List<string> _order = new List<string>(); private readonly HashSet<string> _busy = new HashSet<string>(); private readonly Dictionary<string, string> _failed = new Dictionary<string, string>();
        private int _boost; private bool _closed;
        public static Action<ReviewFramesDialog> TestHook; // used by automated tests

        public ReviewFramesDialog(List<string> files, int boost, Func<string, string> keepTo, Func<List<string>, List<string>, List<string>> apply, Func<List<string>> pick)
        {
            _apply = apply; _pick = pick; _keepTo = keepTo; _boost = Math.Max(0, Math.Min(2, boost));
            Text = "Review Bad Frames"; ClientSize = new Size(1240, 780); MinimumSize = new Size(1000, 560); StartPosition = FormStartPosition.CenterParent; Font = new Font("Segoe UI", 9.5f); ShowInTaskbar = false; MinimizeBox = false; KeyPreview = true;
            var help = new Label { Text = "Space: switch Keep / Discard     K: Keep     D: Discard     U: no choice     Left / Right: previous / next     S: stretch     Z or double-click: zoom", Location = new Point(14, 10), Size = new Size(1212, 22), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false };
            _list = new ListBox { Location = new Point(14, 38), Size = new Size(330, 640), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left, DrawMode = DrawMode.OwnerDrawFixed, ItemHeight = 42, IntegralHeight = false, BorderStyle = BorderStyle.None, Tag = "_darkOv_list", BackColor = Night.On ? Night.Input : Color.White };
            _pic = new PictureCanvas { Location = new Point(354, 66), Size = new Size(872, 612), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            _name = new Label { Location = new Point(354, 38), Size = new Size(872, 24), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false, AutoEllipsis = true, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold) };
            _sum = new Label { Location = new Point(14, 744), Size = new Size(700, 24), Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false };
            int x = 354, y = 690; Func<string, int, Button> add = (t, w) => { var b = new Button { Text = t, Location = new Point(x, y), Size = new Size(w, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left, TabStop = false }; x += w + 6; Controls.Add(b); return b; };
            add("Previous", 80).Click += (s, e) => Go(-1); add("Next", 64).Click += (s, e) => Go(1); x += 10;
            add("Keep (K)", 92).Click += (s, e) => Mark(1, false); add("Discard (D)", 100).Click += (s, e) => Mark(2, false); add("No Choice (U)", 108).Click += (s, e) => Mark(0, false); x += 10;
            _stretch = add("Stretch: STF", 126); _stretch.Click += (s, e) => NextStretch(); _zoom = add("Zoom: Fit", 96); _zoom.Click += (s, e) => Zoom();
            x = 14; add("Keep All", 90).Click += (s, e) => MarkAll(1); add("Discard All", 98).Click += (s, e) => MarkAll(2); add("Other Folder...", 124).Click += (s, e) => PickFolder();
            _go = new Button { Text = "Apply My Choices...", Location = new Point(930, 736), Size = new Size(180, 34), Anchor = AnchorStyles.Bottom | AnchorStyles.Right, BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, TabStop = false };
            var close = new Button { Text = "Close", Location = new Point(1118, 736), Size = new Size(108, 34), Anchor = AnchorStyles.Bottom | AnchorStyles.Right, TabStop = false };
            _go.Click += (s, e) => Apply(true); close.Click += (s, e) => Close();
            Controls.AddRange(new Control[] { help, _list, _name, _pic, _sum, _go, close });
            _list.DrawItem += DrawRow; _list.SelectedIndexChanged += (s, e) => ShowCurrent(); _pic.MouseDoubleClick += (s, e) => ZoomText();
            FormClosing += (s, e) =>
            {
                if (_items.Any(i => i.Mark != 0) && TestHook == null)
                {
                    var a = NightBox.Show(this, "You have marked frames, but the changes have not been made yet.\n\nMake them now?", "Review Bad Frames", MessageBoxButtons.YesNoCancel, MessageBoxIcon.Question);
                    if (a == DialogResult.Cancel || (a == DialogResult.Yes && !Apply(false))) { e.Cancel = true; return; }
                }
                _closed = true;
            };
            Disposed += (s, e) => { _pic.Show(null, ""); foreach (var b in _cache.Values) b.Dispose(); _cache.Clear(); };
            Shown += (s, e) => { Night.ScrollBars(_list); _list.Focus(); if (TestHook != null) TestHook(this); };
            StretchText(); Load(files);
        }

        private new void Load(List<string> files)
        {
            _items = files.Distinct(StringComparer.OrdinalIgnoreCase).Select(f => new FrameChoice { Path = f }).ToList();
            _list.BeginUpdate(); _list.Items.Clear(); foreach (var i in _items) _list.Items.Add(i); _list.EndUpdate();
            if (_items.Count > 0) _list.SelectedIndex = 0; else ShowCurrent(); Totals();
        }
        private FrameChoice Cur { get { return _list.SelectedIndex >= 0 && _list.SelectedIndex < _items.Count ? _items[_list.SelectedIndex] : null; } }
        private void Go(int d) { if (_items.Count > 0) _list.SelectedIndex = Math.Max(0, Math.Min(_items.Count - 1, _list.SelectedIndex + d)); }
        public void Mark(int m, bool next) { var c = Cur; if (c == null) return; c.Mark = m; _list.Invalidate(); Totals(); NameText(); if (next) Go(1); }
        private void MarkAll(int m) { foreach (var i in _items) i.Mark = m; _list.Invalidate(); Totals(); NameText(); }
        private void Zoom() { _pic.FullSize = !_pic.FullSize; ZoomText(); }
        private void ZoomText() { _zoom.Text = _pic.FullSize ? "Zoom: 100%" : "Zoom: Fit"; }
        private void StretchText() { _stretch.Text = "Stretch: " + new[] { "STF", "STF+", "STF++" }[_boost]; }
        private void NextStretch() { _boost = (_boost + 1) % 3; StretchText(); ShowCurrent(); }
        private void PickFolder()
        {
            if (_items.Any(i => i.Mark != 0)) { NightBox.Show(this, "Apply your choices first, or set them back to No Choice.", "Review Bad Frames"); return; }
            var f = _pick(); if (f == null) return;
            if (f.Count == 0) { NightBox.Show(this, "There are no FITS or XISF images in that folder.", "Review Bad Frames"); return; }
            Load(f);
        }

        // Shortcuts work wherever the focus is
        protected override bool ProcessCmdKey(ref Message msg, Keys k)
        {
            switch (k)
            {
                case Keys.Space: var c = Cur; if (c != null) Mark(c.Mark == 2 ? 1 : 2, false); return true;
                case Keys.K: Mark(1, true); return true;
                case Keys.D: Mark(2, true); return true;
                case Keys.U: Mark(0, false); return true;
                case Keys.Left: case Keys.Up: Go(-1); return true;
                case Keys.Right: case Keys.Down: Go(1); return true;
                case Keys.S: NextStretch(); return true;
                case Keys.Z: Zoom(); return true;
                case Keys.Escape: Close(); return true;
            }
            return base.ProcessCmdKey(ref msg, k);
        }

        private void NameText() { var c = Cur; _name.Text = c == null ? "" : (c.Mark == 1 ? "KEEP   " : c.Mark == 2 ? "DISCARD   " : "") + Path.GetFileName(c.Path); }
        private void Totals()
        {
            int k = _items.Count(i => i.Mark == 1), d = _items.Count(i => i.Mark == 2);
            _sum.Text = _items.Count == 0 ? "" : string.Format("{0} frame(s)     Keep {1}     Discard {2}     No choice {3} (these stay where they are)", _items.Count, k, d, _items.Count - k - d); _go.Enabled = k + d > 0;
        }
        private void DrawRow(object s, DrawItemEventArgs e)
        {
            bool n = Night.On, sel = (e.State & DrawItemState.Selected) != 0; if (e.Index < 0 || e.Index >= _items.Count) return; var it = _items[e.Index];
            using (var b = new SolidBrush(n ? (sel ? Night.Hot : Night.Input) : sel ? Color.FromArgb(204, 228, 247) : Color.White)) e.Graphics.FillRectangle(b, e.Bounds);
            Color fg = n ? Night.Text : Color.FromArgb(32, 32, 32); string tag = it.Mark == 1 ? "KEEP" : it.Mark == 2 ? "DISCARD" : "-";
            using (var f = new Font(Font, it.Mark == 0 ? FontStyle.Regular : FontStyle.Bold)) TextRenderer.DrawText(e.Graphics, tag, f, new Rectangle(e.Bounds.X + 6, e.Bounds.Y, 74, e.Bounds.Height), n ? (it.Mark == 0 ? Night.Dim : Night.Bright) : it.Mark == 1 ? Color.FromArgb(16, 124, 16) : it.Mark == 2 ? Color.FromArgb(196, 43, 28) : Color.Gray, TextFormatFlags.VerticalCenter | TextFormatFlags.Left);
            var r = new Rectangle(e.Bounds.X + 80, e.Bounds.Y + 3, e.Bounds.Width - 84, 18); string root = Folder(it.Path);
            TextRenderer.DrawText(e.Graphics, Short(Path.GetFileName(it.Path)), Font, r, fg, TextFormatFlags.Left | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            r.Y += 18; TextRenderer.DrawText(e.Graphics, root, Font, r, n ? Night.Dim : Color.FromArgb(96, 96, 96), TextFormatFlags.Left | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            using (var p = new Pen(n ? Night.Line : Color.FromArgb(225, 225, 225))) e.Graphics.DrawLine(p, e.Bounds.Left, e.Bounds.Bottom - 1, e.Bounds.Right, e.Bounds.Bottom - 1);
        }
        // The end of the name tells the frames apart, so that part is shown
        private static string Short(string f) { return f.Length <= 34 ? f : "..." + f.Substring(f.Length - 32); }
        private static string Folder(string p) { string d = Path.GetDirectoryName(p), u = Path.GetDirectoryName(d) ?? ""; for (int i = 0; i < 3 && !string.IsNullOrEmpty(d); i++) { if (Path.GetFileName(d).StartsWith("_")) return Path.GetFileName(Path.GetDirectoryName(d)) + "  " + Path.GetFileName(d) + p.Substring(d.Length, Path.GetDirectoryName(p).Length - d.Length); d = Path.GetDirectoryName(d); } return Path.GetFileName(u) + Path.DirectorySeparatorChar + Path.GetFileName(Path.GetDirectoryName(p)); }

        private void ShowCurrent()
        {
            var c = Cur; NameText(); if (c == null) { _pic.Show(null, "No bad frames to review."); return; }
            string key = c.Path + "|" + _boost, why; Bitmap b;
            if (_cache.TryGetValue(key, out b)) _pic.Show(b, ""); else if (_failed.TryGetValue(key, out why)) _pic.Show(null, why); else { _pic.Show(null, "Loading..."); Fetch(c.Path, _boost); return; }
            int n = _list.SelectedIndex + 1; if (n < _items.Count) Fetch(_items[n].Path, _boost); // the next one is ready before it is needed
        }
        private void Fetch(string path, int boost)
        {
            string key = path + "|" + boost; if (_cache.ContainsKey(key) || _failed.ContainsKey(key) || !_busy.Add(key)) return; bool red = Night.On;
            Task.Run(() =>
            {
                Bitmap b = null; string err = null; try { b = QuickView.Render(path, boost, red); } catch (Exception ex) { err = "This image can't be shown.\n" + ex.Message; }
                try
                {
                    BeginInvoke(new Action(() =>
                    {
                        _busy.Remove(key); if (_closed || IsDisposed) { if (b != null) b.Dispose(); return; }
                        if (b == null) _failed[key] = err;
                        else
                        {
                            _cache[key] = b; _order.Add(key); string cur = Cur == null ? "" : Cur.Path + "|" + _boost;
                            while (_order.Count > 5) { string old = _order.First(o => o != cur && o != key); _order.Remove(old); _cache[old].Dispose(); _cache.Remove(old); }
                        }
                        if (Cur != null && Cur.Path + "|" + _boost == key) ShowCurrent();
                    }));
                }
                catch { if (b != null) b.Dispose(); }
            });
        }

        public bool Apply(bool ask)
        {
            var keep = _items.Where(i => i.Mark == 1).Select(i => i.Path).ToList(); var drop = _items.Where(i => i.Mark == 2).Select(i => i.Path).ToList(); if (keep.Count + drop.Count == 0) return true;
            var noBin = drop.Where(f => !Recycler.HasBin(f)).ToList();
            if (noBin.Count > 0)
            {
                NightBox.Show(this, noBin.Count + " of the frames to discard are on a drive that has no Recycle Bin, such as a network or USB drive. They will be left where they are, so they are not deleted for good.\n\nYou can delete them yourself in File Explorer.", "No Recycle Bin", MessageBoxButtons.OK, MessageBoxIcon.Information);
                drop = drop.Except(noBin).ToList(); foreach (var i in _items.Where(i => noBin.Contains(i.Path))) i.Mark = 0; Totals(); _list.Invalidate(); if (keep.Count + drop.Count == 0) return true;
            }
            int back = keep.Count(f => _keepTo(f) != null); var lines = new List<string>();
            if (back > 0) lines.Add("Move " + back + " frame(s) back into Frames, so they are used again."); if (keep.Count > back) lines.Add("Leave " + (keep.Count - back) + " kept frame(s) where they are."); if (drop.Count > 0) lines.Add("Send " + drop.Count + " frame(s) to the Recycle Bin.");
            if (ask && TestHook == null && NightBox.Show(this, string.Join("\n", lines) + "\n\nContinue?", "Apply My Choices", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return false;
            _pic.Show(null, "Working..."); Update();
            var done = new HashSet<string>(_apply(keep, drop), StringComparer.OrdinalIgnoreCase); int left = keep.Count + drop.Count - done.Count, at = _list.SelectedIndex;
            _items.RemoveAll(i => done.Contains(i.Path)); _list.BeginUpdate(); _list.Items.Clear(); foreach (var i in _items) _list.Items.Add(i); _list.EndUpdate();
            if (_items.Count > 0) _list.SelectedIndex = Math.Max(0, Math.Min(at, _items.Count - 1)); ShowCurrent(); Totals();
            if (left > 0 && TestHook == null) NightBox.Show(this, left + " frame(s) could not be changed. They are still in the list.", "Some Frames Were Left", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return left == 0;
        }
    }

    // ==================== Blink & Grade: measuring ====================

    public class Trail { public float X1, Y1, X2, Y2; public double Angle, Rho, Strength; public bool Plane; }

    public class FrameGrade
    {
        public string Path, Error; public FrameSky Sky; public byte[] Thumb;
        public double Fwhm, Scale, Round = 1, Coherence; public int Measured; public List<Trail> Trails = new List<Trail>();
        public int Score = -1; public string Reason = "Not measured yet"; public bool Discard;
        public string Word { get { return Score < 0 ? "" : Score >= 85 ? "Excellent" : Score >= 70 ? "Good" : Score >= 50 ? "Fair" : "Poor"; } }
    }

    public static class Grader
    {
        public static Func<string, string> Damage; // says what is wrong with a damaged file, or null
        public static FrameGrade Measure(string path, bool red)
        {
            var g = new FrameGrade { Path = path };
            try
            {
                g.Sky = SkyCheck.Measure(path, (h, a, w, ht) => { using (var b = QuickView.FromPixels(h, a, w, ht, 0, red)) g.Thumb = Small(b, 1200); }, (h, a, w, ht, f) =>
                {
                    double? px = h.Number("XPIXSZ", "PIXSIZE1"), fl = h.Number("FOCALLEN"); if (px.HasValue && fl.HasValue && px.Value > 0 && fl.Value > 0) g.Scale = 206.265 * px.Value / fl.Value;
                    Shapes(a, w, ht, f, !string.IsNullOrWhiteSpace(h.Text("BAYERPAT", "COLORTYP")), g); g.Trails = FindTrails(a, w, ht); f.Spots = null;
                });
                if (g.Sky == null) g.Error = "This file could not be read";
                string bad = Damage == null ? null : Damage(path); if (bad != null) g.Error = "Damaged: " + bad;
            }
            catch (Exception ex) { g.Error = "This file could not be read: " + ex.Message; }
            return g;
        }

        // A smaller copy, kept in memory so blinking is fast
        private static byte[] Small(Bitmap b, int max)
        {
            double s = Math.Min(1, max / (double)Math.Max(b.Width, b.Height)); int w = Math.Max(1, (int)(b.Width * s)), h = Math.Max(1, (int)(b.Height * s));
            using (var t = new Bitmap(w, h, PixelFormat.Format24bppRgb)) using (var ms = new MemoryStream())
            {
                using (var g = Graphics.FromImage(t)) { g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic; g.DrawImage(b, new Rectangle(0, 0, w, h)); }
                var enc = ImageCodecInfo.GetImageEncoders().First(c => c.MimeType == "image/jpeg"); using (var ps = new EncoderParameters(1)) { ps.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 90L); t.Save(ms, enc, ps); }
                return ms.ToArray();
            }
        }

        // Size (FWHM) and roundness of the stars. Each star is matched with an oval bell shape.
        private static void Shapes(float[] a, int w, int h, FrameSky f, bool color, FrameGrade g)
        {
            float[] im = a; int iw = w, ih = h, k = 2, bw = w / 2; // k: from the half-size star list to this image
            if (color)
            {
                // Give the red, green and blue pixels the same weight, so the color pattern does not disturb the shape of the stars
                var sum = new double[4]; foreach (int s in f.Spots) { int x = (s % bw) * 2, y = (s / bw) * 2; if (x < 4 || y < 4 || x >= w - 6 || y >= h - 6) continue; for (int j = -4; j < 6; j++) for (int i = -4; i < 6; i++) sum[((y + j) & 1) * 2 + ((x + i) & 1)] += a[(y + j) * w + x + i]; }
                double mean = sum.Average(); if (sum.Min() <= mean * 0.05) return; im = new float[a.Length]; var gain = sum.Select(v => (float)Math.Min(4, mean / v)).ToArray();
                Parallel.For(0, h, y => { for (int x = 0; x < w; x++) im[y * w + x] = a[y * w + x] * gain[(y & 1) * 2 + (x & 1)]; });
            }
            const int R = 16; float top = 0; for (int i = 0; i < im.Length; i += 3) if (im[i] > top) top = im[i];
            float limit = top > 30000 ? top * 0.8f : float.MaxValue, floor = f.Noise * 4;
            var cand = new List<Tuple<float, int, int>>();
            foreach (int s in f.Spots)
            {
                int x = (s % bw) * k, y = (s / bw) * k; if (x < R + 3 || y < R + 3 || x >= iw - R - 3 || y >= ih - R - 3) continue;
                int bx = x, by = y; for (int j = -1; j <= 2; j++) for (int i = -1; i <= 2; i++) if (im[(y + j) * iw + x + i] > im[by * iw + bx]) { bx = x + i; by = y + j; }
                float v = im[by * iw + bx]; if (v < limit && v > floor) cand.Add(Tuple.Create(v, bx, by));
            }
            var fw = new List<double>(); var ro = new List<double>(); double c2 = 0, s2 = 0, wt = 0;
            foreach (var c in cand.OrderByDescending(t => t.Item1).Take(250))
            {
                double cx = c.Item2, cy = c.Item3, xx = 4, yy = 4, xy = 0; bool ok = false;
                for (int it = 0; it < 40; it++)
                {
                    double det = xx * yy - xy * xy; if (det < 0.02 || xx > 90 || yy > 90) break; double ix = yy / det, iy = xx / det, ixy = -xy / det, sw = 0, mx = 0, my = 0, sxx = 0, syy = 0, sxy = 0;
                    int r = Math.Min(R, (int)Math.Ceiling(3.2 * Math.Sqrt(Math.Max(xx, yy))) + 1), x0 = (int)Math.Round(cx), y0 = (int)Math.Round(cy); if (x0 < r || y0 < r || x0 >= iw - r || y0 >= ih - r) break;
                    for (int y = y0 - r; y <= y0 + r; y++) for (int x = x0 - r; x <= x0 + r; x++)
                    {
                        double dx = x - cx, dy = y - cy, e = ix * dx * dx + 2 * ixy * dx * dy + iy * dy * dy; if (e > 16) continue;
                        double q = Math.Exp(-0.5 * e) * im[y * iw + x]; sw += q; mx += q * dx; my += q * dy; sxx += q * dx * dx; syy += q * dy * dy; sxy += q * dx * dy;
                    }
                    if (sw <= 0) break; mx /= sw; my /= sw; double nx = 2 * (sxx / sw - mx * mx), ny = 2 * (syy / sw - my * my), nz = 2 * (sxy / sw - mx * my); cx += mx; cy += my;
                    if (Math.Abs(cx - c.Item2) > 4 || Math.Abs(cy - c.Item3) > 4 || nx <= 0.05 || ny <= 0.05) break;
                    double ch = Math.Abs(nx - xx) + Math.Abs(ny - yy) + Math.Abs(nz - xy); xx = nx; yy = ny; xy = nz; if (ch < 0.02) { ok = true; break; }
                }
                if (!ok) continue;
                double tr = (xx + yy) / 2, df = Math.Sqrt((xx - yy) * (xx - yy) / 4 + xy * xy), big = tr + df, small = tr - df; if (small <= 0.05) continue;
                fw.Add(2.3548 * Math.Sqrt(Math.Sqrt(big * small))); ro.Add(Math.Sqrt(small / big)); c2 += xx - yy == 0 && xy == 0 ? 0 : (xx - yy) / 2 / big; s2 += xy / big; wt += df / big;
            }
            g.Measured = fw.Count; if (fw.Count < 5) return; fw.Sort(); ro.Sort(); g.Fwhm = fw[fw.Count / 2]; g.Round = ro[ro.Count / 2]; g.Coherence = wt > 0 ? Math.Sqrt(c2 * c2 + s2 * s2) / wt : 0;
        }

        private static readonly Dictionary<string, float[]> Chords = new Dictionary<string, float[]>();
        private const int Angles = 360;

        // Long straight lines: satellites and airplanes
        private static List<Trail> FindTrails(float[] a, int w, int h)
        {
            int bf = Math.Max(1, (Math.Max(w, h) + 799) / 800), W = w / bf, H = h / bf; var b = new float[W * H];
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { float s = 0; for (int j = 0; j < bf; j++) for (int i = 0; i < bf; i++) s += Math.Min(a[(y * bf + j) * w + x * bf + i], 20000f); b[y * W + x] = s; }
            // Take away anything larger than a trail is wide, such as nebulae
            const int T = 14; int tw = W / T, th = H / T; if (tw < 6 || th < 6) return new List<Trail>(); var med = new float[tw * th]; var buf = new float[T * T];
            for (int ty = 0; ty < th; ty++) for (int tx = 0; tx < tw; tx++) { for (int j = 0; j < T; j++) Array.Copy(b, (ty * T + j) * W + tx * T, buf, j * T, T); Array.Sort(buf); med[ty * tw + tx] = buf[buf.Length / 2]; }
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++)
            {
                float gx = Math.Max(0, Math.Min(tw - 1.001f, (x + 0.5f) / T - 0.5f)), gy = Math.Max(0, Math.Min(th - 1.001f, (y + 0.5f) / T - 0.5f)); int ix = (int)gx, iy = (int)gy; float fx = gx - ix, fy = gy - iy;
                b[y * W + x] -= (med[iy * tw + ix] * (1 - fx) + med[iy * tw + ix + 1] * fx) * (1 - fy) + (med[(iy + 1) * tw + ix] * (1 - fx) + med[(iy + 1) * tw + ix + 1] * fx) * fy;
            }
            var sm = (float[])b.Clone(); Array.Sort(sm); float sig = Math.Max(1e-6f, (sm[(int)(sm.Length * 0.8)] - sm[(int)(sm.Length * 0.2)]) / 1.683f), mid = sm[sm.Length / 2];
            // Leave out stars: bright spots that are not long
            var used = new bool[W * H]; var seen = new bool[W * H]; var st = new Stack<int>(); var comp = new List<int>();
            for (int p0 = 0; p0 < b.Length; p0++)
            {
                if (seen[p0] || b[p0] - mid < 4 * sig) continue; comp.Clear(); st.Push(p0); seen[p0] = true; int xa = W, xb = 0, ya = H, yb = 0; float peak = 0;
                while (st.Count > 0) { int p = st.Pop(), x = p % W, y = p / W; comp.Add(p); if (b[p] > peak) peak = b[p]; xa = Math.Min(xa, x); xb = Math.Max(xb, x); ya = Math.Min(ya, y); yb = Math.Max(yb, y); for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) { int nx = x + i, ny = y + j, q = ny * W + nx; if (nx >= 0 && ny >= 0 && nx < W && ny < H && !seen[q] && b[q] - mid >= 4 * sig) { seen[q] = true; st.Push(q); } } }
                double len = Math.Sqrt((xb - xa) * (xb - xa) + (yb - ya) * (yb - ya)); if ((len > 45 && comp.Count < len * 9) || (len >= 12 && comp.Count < len * 3)) continue;
                int grow = peak > 60 * sig ? 4 : peak > 15 * sig ? 3 : 2; foreach (int p in comp) { int x = p % W, y = p / W; for (int j = Math.Max(0, y - grow); j <= Math.Min(H - 1, y + grow); j++) for (int i = Math.Max(0, x - grow); i <= Math.Min(W - 1, x + grow); i++) used[j * W + i] = true; }
            }
            var pts = new List<int>(); int open = 0; for (int y = 2; y < H - 2; y++) for (int x = 2; x < W - 2; x++) { int p = y * W + x; if (used[p]) continue; open++; if (b[p] - mid > 1.5f * sig) pts.Add(p); }
            double rate = pts.Count / (double)Math.Max(1, open); if (rate > 0.25) return new List<Trail>();
            var ct = new float[Angles]; var sn = new float[Angles]; for (int t = 0; t < Angles; t++) { ct[t] = (float)Math.Cos(t * Math.PI / Angles); sn[t] = (float)Math.Sin(t * Math.PI / Angles); }
            int D = (int)Math.Sqrt(W * W + H * H) + 2, NR = 2 * D + 1; float[] chord; string key = W + "x" + H;
            lock (Chords)
                if (!Chords.TryGetValue(key, out chord))
                {
                    chord = new float[Angles * NR]; var cc = chord;
                    Parallel.For(0, Angles, t => { for (int y = 2; y < H - 2; y++) for (int x = 2; x < W - 2; x++) cc[t * NR + D + (int)Math.Round(x * ct[t] + y * sn[t])]++; }); Chords[key] = chord;
                }
            var res = new List<Trail>(); var acc = new int[Angles * NR];
            for (int round = 0; round < 6; round++)
            {
                var P = pts; Parallel.For(0, Angles, t => { int o = t * NR + D; Array.Clear(acc, t * NR, NR); float c = ct[t], s = sn[t]; foreach (int p in P) acc[o + (int)Math.Round((p % W) * c + (p / W) * s)]++; });
                double best = 0; int bi = -1; for (int i = 0; i < acc.Length; i++) { float L = chord[i]; if (L < W * 0.25f) continue; double e = L * rate, z = (acc[i] - e) / Math.Sqrt(e + 1); if (z > best) { best = z; bi = i; } }
                if (best < 8.5) break;
                int bt = bi / NR; float rho = bi % NR - D, cs = ct[bt], sc = sn[bt];
                // Walk along the line: a real trail is there most of the way, and there is nothing beside it
                const int SEG = 24; var hit = new int[SEG]; var len2 = new int[SEG]; int inside = 0, beside = 0;
                Func<int, double> along = p => -(p % W) * sc + (p / W) * cs;
                double tx0 = double.MaxValue, tx1 = double.MinValue; for (int q = -2 * D; q <= 2 * D; q++) { double x = rho * cs - q * sc, y = rho * sc + q * cs; if (x >= 2 && y >= 2 && x < W - 2 && y < H - 2) { tx0 = Math.Min(tx0, q); tx1 = Math.Max(tx1, q); } }
                foreach (int p in pts) { double d = (p % W) * cs + (p / W) * sc - rho; if (Math.Abs(d) <= 1.6) { int s = Math.Max(0, Math.Min(SEG - 1, (int)((along(p) - tx0) / Math.Max(1, tx1 - tx0) * SEG))); hit[s]++; inside++; } else if (Math.Abs(d) >= 6 && Math.Abs(d) <= 9.2) beside++; }
                double segLen = (tx1 - tx0) / SEG, want = segLen * 3.2 * rate; int run = 0, gap = 0, start = 0, bs = 0, be = -1;
                for (int s = 0; s <= SEG; s++)
                {
                    bool on = s < SEG && hit[s] > want + 1.2 * Math.Sqrt(want + 1); if (on) { if (run == 0) start = s; run = s - start + 1; gap = 0; if (run > be - bs + 1) { bs = start; be = s; } } else if (run > 0 && ++gap > 2) { run = 0; gap = 0; }
                }
                double length = (be - bs + 1) * segLen, sideExcess = beside / 2.0 - (tx1 - tx0) * 3.2 * rate, midExcess = inside - (tx1 - tx0) * 3.2 * rate; int on2 = 0; for (int s = bs; s <= be; s++) if (hit[s] > want + 1.2 * Math.Sqrt(want + 1)) on2++;
                bool real = length > W * 0.3 && on2 >= 0.7 * (be - bs + 1) && sideExcess < 0.45 * midExcess;
                if (real)
                {
                    // The flashing lights of an airplane are evenly spaced along the line
                    int n = Math.Max(8, (int)((be - bs + 1) * segLen)); var prof = new float[n]; for (int i = 0; i < n; i++) { double q = tx0 + bs * segLen + i; float m = 0; for (int d = -1; d <= 1; d++) { int x = (int)Math.Round((rho + d) * cs - q * sc), y = (int)Math.Round((rho + d) * sc + q * cs); if (x >= 0 && y >= 0 && x < W && y < H) m = Math.Max(m, b[y * W + x] - mid); } prof[i] = m; }
                    var sp = prof.OrderBy(v => v).ToArray(); float cut = Math.Max(5 * sig, 2.5f * sp[n / 2]); var pk = new List<int>(); for (int i = 1; i < n - 1; i++) if (prof[i] > cut && prof[i] >= prof[i - 1] && prof[i] > prof[i + 1] && (pk.Count == 0 || i - pk[pk.Count - 1] > 8)) pk.Add(i);
                    bool flash = false; double chance = pk.Count * 5.0 / n;
                    if (pk.Count >= 5 && chance < 0.35) for (int k = 0; k < 3 && !flash; k++) for (double gap2 = 12; gap2 <= n / 5.5 && !flash; gap2 += 0.25)
                    {
                        int want2 = 0, got = 0; for (double q = pk[k]; q < n; q += gap2) { want2++; if (pk.Any(v => Math.Abs(v - q) <= 2)) got++; }
                        if (want2 >= 5 && got >= 5 && got >= 0.85 * want2 && pk[k] < 1.5 * gap2) flash = true;
                    }
                    double q0 = tx0 + bs * segLen, q1 = tx0 + (be + 1) * segLen; 
                    res.Add(new Trail { X1 = (float)((rho * cs - q0 * sc) / W), Y1 = (float)((rho * sc + q0 * cs) / H), X2 = (float)((rho * cs - q1 * sc) / W), Y2 = (float)((rho * sc + q1 * cs) / H), Angle = bt * 180.0 / Angles, Rho = rho / W, Strength = best, Plane = flash });
                }
                float r0 = rho; pts = pts.Where(p => Math.Abs((p % W) * cs + (p / W) * sc - r0) > 4).ToList();
                if (!real && round >= 3) break;
            }
            // Two lines side by side are the lights of one airplane
            for (int i = 0; i < res.Count; i++) for (int j = res.Count - 1; j > i; j--)
            {
                double da = Math.Abs(res[i].Angle - res[j].Angle), dr = Math.Abs(res[i].Rho - res[j].Rho); if (da > 90) { da = 180 - da; dr = Math.Abs(res[i].Rho + res[j].Rho); }
                if (da < 2 && dr < 0.06) { if (dr > 0.008) res[i].Plane = true; res.RemoveAt(j); }
            }
            return res;
        }

        // ---------- Scores ----------
        private static double Mid(IEnumerable<double> v, double q) { var l = v.OrderBy(x => x).ToList(); return l.Count == 0 ? 0 : l[(int)Math.Round(q * (l.Count - 1))]; }

        // Compares frames of the same target, filter, exposure and camera, and explains every point that is taken off
        public static void Score(List<FrameGrade> all)
        {
            foreach (var x in all.Where(x => x.Error != null)) { x.Score = 0; x.Reason = x.Error; }
            var by = all.Where(x => x.Error == null && x.Sky != null).ToDictionary(x => x.Sky);
            foreach (var grp in SkyCheck.Groups(by.Keys))
            {
                string note; bool judged = SkyCheck.Judge(grp, 1, out note); var fr = grp.Select(s => by[s]).ToList(); bool few = fr.Count < SkyCheck.MinFrames;
                // The same line in the same place in many frames is the camera, not a satellite
                foreach (var x in fr) x.Trails.RemoveAll(t => { int same = fr.Count(o => o != x && o.Trails.Any(u => Math.Min(Math.Abs(u.Angle - t.Angle), 180 - Math.Abs(u.Angle - t.Angle)) < 4 && Math.Abs(Math.Abs(u.Rho) - Math.Abs(t.Rho)) < 0.015)); return same >= 2 && same >= 0.08 * fr.Count; });
                double sharp = Mid(fr.Where(x => x.Measured >= 5 && !x.Sky.Bad).Select(x => x.Fwhm), 0.25), sky = Mid(fr.Where(x => !x.Sky.Bad).Select(x => (double)x.Sky.SkyLevel), 0.5);
                foreach (var x in fr)
                {
                    var why = new List<Tuple<double, string>>(); Action<double, string> off = (p, t) => { if (p >= 1) why.Add(Tuple.Create(p, t)); }; bool shape = x.Measured >= 5;
                    if (x.Sky.Bad) off(x.Sky.Level < 0.2 || x.Sky.Stars == 0 ? 90 : 60, char.ToLowerInvariant(x.Sky.Reason[0]) + x.Sky.Reason.Substring(1)); else if (judged) off(Math.Min(35, (0.88 - x.Sky.Level) * 90), "stars " + Math.Round((1 - x.Sky.Level) * 100) + "% dimmer than in your clear frames (thin clouds, or low in the sky)");
                    if (!shape && !x.Sky.Bad) off(50, "too few stars to measure");
                    if (shape && !few && sharp > 0) off(Math.Min(45, (x.Fwhm / sharp - 1.08) * 90), "stars " + Math.Round((x.Fwhm / sharp - 1) * 100) + "% larger than in your sharpest frames (focus or unsteady air)");
                    if (shape) off(Math.Min(45, (0.86 - x.Round) * 160), x.Coherence > 0.55 ? "stars stretched in one direction (guiding, wind or a bump)" : "stars not round (tilt, focus or optics)");
                    int pl = x.Trails.Count(t => t.Plane), sa = x.Trails.Count - pl; if (sa > 0) off(Math.Min(14, 4 + 3 * sa), sa == 1 ? "1 trail, probably a satellite" : sa + " trails, probably satellites"); if (pl > 0) off(Math.Min(24, 6 + 9 * pl), pl == 1 ? "1 trail, probably an airplane" : pl + " trails, probably airplanes");
                    if (sky > 0 && !few) off(Math.Min(20, (x.Sky.SkyLevel / sky - 1.25) * 40), "sky " + Math.Round((x.Sky.SkyLevel / sky - 1) * 100) + "% brighter than usual (moon, dawn or lights)");
                    x.Score = (int)Math.Max(0, Math.Round(100 - why.Sum(p => p.Item1))); string s = string.Join("; ", why.OrderByDescending(p => p.Item1).Select(p => p.Item2));
                    x.Reason = s == "" ? "Sharp, round stars and a clear sky" : char.ToUpperInvariant(s[0]) + s.Substring(1); if (few) x.Reason += ". Only " + fr.Count + " frame(s) like this, so sharpness and clouds were not compared";
                }
            }
        }
        public static string Size(FrameGrade g) { return g.Measured < 5 ? "-" : g.Scale > 0 ? (g.Fwhm * g.Scale).ToString("0.0") + "\"" : g.Fwhm.ToString("0.0") + " px"; }
    }

    // ==================== Blink & Grade: the window ====================
    public class BlinkDialog : AstroForm
    {
        // move(frames, folder, reasons) moves the discarded frames and returns the ones it moved. folder is null for the _Rejected folder of each object.
        private readonly Func<List<FrameGrade>, string, List<string>> _move; private readonly Func<string, string, string> _pick;
        private readonly List<FrameGrade> _all; private List<FrameGrade> _view = new List<FrameGrade>();
        private readonly DataGridView _grid; private readonly PictureCanvas _pic; private readonly TextBox _info, _folder; private readonly Label _sum, _state; private readonly ComboBox _show; private readonly NumericUpDown _speed, _below; private readonly Button _play, _go, _zoom; private readonly CheckBox _marks; private readonly RadioButton _toRejected, _toFolder; private readonly NightBar _bar;
        private readonly System.Windows.Forms.Timer _blink = new System.Windows.Forms.Timer(); private readonly System.Threading.CancellationTokenSource _stop = new System.Threading.CancellationTokenSource();
        private Bitmap _img; private int _done, _sort = -1; private bool _asc = true, _closed; private string _full;
        public static Action<BlinkDialog> TestHook; public static bool? TestAnswer; // used by automated tests
        public bool Finished; public List<FrameGrade> Frames { get { return _all; } }

        public BlinkDialog(List<string> files, string title, Func<List<FrameGrade>, string, List<string>> move, Func<string, string, string> pick)
        {
            _move = move; _pick = pick; _all = files.Select(f => new FrameGrade { Path = f }).ToList();
            Text = "Blink & Grade: " + title; ClientSize = new Size(1330, 780); MinimumSize = new Size(1180, 600); StartPosition = FormStartPosition.CenterParent; Font = new Font("Segoe UI", 9.5f); ShowInTaskbar = false; MinimizeBox = false; KeyPreview = true;
            var help = new Label { Text = "P: play / pause     Left / Right: previous / next     Space: discard or keep     D: discard, next     K: keep, next     Z: zoom     T: mark trails", Location = new Point(14, 10), Size = new Size(1300, 22), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false };
            var l1 = new Label { Text = "Show:", Location = new Point(14, 42), AutoSize = true }; _show = new ComboBox { Location = new Point(62, 38), Size = new Size(170, 26), DropDownStyle = ComboBoxStyle.DropDownList }; _show.Items.Add("All frames"); _show.SelectedIndex = 0;
            var l2 = new Label { Text = "Check frames that score below", Location = new Point(250, 42), AutoSize = true, UseMnemonic = false }; _below = new NumericUpDown { Location = new Point(446, 39), Size = new Size(58, 25), Minimum = 1, Maximum = 100, Value = 50 };
            var chk = new Button { Text = "Check", Location = new Point(512, 37), Size = new Size(64, 28) }; var none = new Button { Text = "Uncheck All", Location = new Point(582, 37), Size = new Size(98, 28) };
            _grid = new DataGridView { Location = new Point(14, 74), Size = new Size(666, 546), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, Tag = "_darkOv_grid", VirtualMode = true, AllowUserToAddRows = false, AllowUserToDeleteRows = false, AllowUserToResizeRows = false, RowHeadersVisible = false, MultiSelect = true, SelectionMode = DataGridViewSelectionMode.FullRowSelect, BackgroundColor = Color.White, AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, ScrollBars = ScrollBars.Vertical, ShowCellToolTips = true };
            _grid.Columns.Add(new DataGridViewCheckBoxColumn { HeaderText = "Discard", FillWeight = 52, SortMode = DataGridViewColumnSortMode.NotSortable });
            foreach (var c in new[] { Tuple.Create("Frame", 150), Tuple.Create("Filter", 42), Tuple.Create("Score", 46), Tuple.Create("FWHM", 50), Tuple.Create("Round", 46), Tuple.Create("Stars", 46), Tuple.Create("Trails", 44), Tuple.Create("Reason", 200) }) _grid.Columns.Add(new DataGridViewTextBoxColumn { HeaderText = c.Item1, FillWeight = c.Item2, ReadOnly = true, SortMode = DataGridViewColumnSortMode.Programmatic });
            _pic = new PictureCanvas { Location = new Point(690, 40), Size = new Size(626, 470), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Right };
            int x = 690; Func<string, int, Button> add = (t, w) => { var b = new Button { Text = t, Location = new Point(x, 518), Size = new Size(w, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Right, TabStop = false }; x += w + 5; Controls.Add(b); return b; };
            add("Previous", 78).Click += (s, e) => { Pause(); Go(-1); }; _play = add("Play", 70); _play.Click += (s, e) => Play(); add("Next", 60).Click += (s, e) => { Pause(); Go(1); };
            var l3 = new Label { Text = "Images per second:", Location = new Point(x + 6, 524), AutoSize = true, Anchor = AnchorStyles.Bottom | AnchorStyles.Right }; _speed = new NumericUpDown { Location = new Point(x + 132, 521), Size = new Size(50, 25), Minimum = 1, Maximum = 10, Value = 3, Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            x += 192; _zoom = add("Zoom: Fit", 92); _zoom.Click += (s, e) => Zoom(); _marks = new CheckBox { Text = "Mark trails", Checked = true, Location = new Point(x + 4, 522), Size = new Size(100, 24), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            _info = new TextBox { Location = new Point(690, 556), Size = new Size(626, 102), Anchor = AnchorStyles.Bottom | AnchorStyles.Right, Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, BackColor = Color.White, TabStop = false };
            _sum = new Label { Location = new Point(14, 628), Size = new Size(666, 22), Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false };
            _bar = new NightBar { Location = new Point(14, 656), Size = new Size(300, 14), Anchor = AnchorStyles.Bottom | AnchorStyles.Left, Maximum = Math.Max(1, _all.Count) }; _state = new Label { Location = new Point(322, 652), Size = new Size(358, 22), Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false };
            var l4 = new Label { Text = "Move the discarded frames to:", Location = new Point(14, 688), AutoSize = true, Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            _toRejected = new RadioButton { Text = "A \"" + SkyCheck.RejectedName + "\" folder inside the object folder", Checked = true, Location = new Point(214, 686), Size = new Size(330, 24), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            _toFolder = new RadioButton { Text = "This folder:", Location = new Point(550, 686), Size = new Size(100, 24), Anchor = AnchorStyles.Bottom | AnchorStyles.Left }; _folder = new TextBox { Location = new Point(652, 686), Size = new Size(560, 25), Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, ReadOnly = true };
            var browse = new Button { Text = "Browse...", Location = new Point(1220, 684), Size = new Size(96, 28), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            var save = new Button { Text = "Save This List...", Location = new Point(14, 734), Size = new Size(130, 34), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            _go = new Button { Text = "Execute: Move Discarded Frames...", Location = new Point(950, 734), Size = new Size(250, 34), Anchor = AnchorStyles.Bottom | AnchorStyles.Right, BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Enabled = false }; var close = new Button { Text = "Close", Location = new Point(1208, 734), Size = new Size(108, 34), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };

            _grid.CellValueNeeded += (s, e) => { if (e.RowIndex < _view.Count) e.Value = e.ColumnIndex == 0 ? (object)_view[e.RowIndex].Discard : Cell(_view[e.RowIndex], e.ColumnIndex); };
            _grid.CellValuePushed += (s, e) => { if (e.ColumnIndex == 0 && e.RowIndex < _view.Count) { _view[e.RowIndex].Discard = Convert.ToBoolean(e.Value); Totals(); } };
            _grid.CurrentCellDirtyStateChanged += (s, e) => { if (_grid.IsCurrentCellDirty) _grid.CommitEdit(DataGridViewDataErrorContexts.Commit); };
            _grid.CellToolTipTextNeeded += (s, e) => { if (e.RowIndex >= 0 && e.RowIndex < _view.Count && e.ColumnIndex > 0) e.ToolTipText = e.ColumnIndex == 1 ? Path.GetFileName(_view[e.RowIndex].Path) : Cell(_view[e.RowIndex], e.ColumnIndex); };
            _grid.CellFormatting += (s, e) => { if (e.ColumnIndex != 3 || e.RowIndex >= _view.Count || Night.On) return; int v = _view[e.RowIndex].Score; if (v >= 0) e.CellStyle.ForeColor = v >= 70 ? Color.FromArgb(16, 124, 16) : v >= 50 ? Color.FromArgb(157, 93, 0) : Color.FromArgb(196, 43, 28); };
            _grid.ColumnHeaderMouseClick += (s, e) => { if (e.ColumnIndex == 0) return; _asc = _sort != e.ColumnIndex || !_asc; _sort = e.ColumnIndex; Filter(); };
            _grid.SelectionChanged += (s, e) => ShowCurrent(); _show.SelectedIndexChanged += (s, e) => Filter(); _marks.CheckedChanged += (s, e) => ShowCurrent();
            chk.Click += (s, e) => { foreach (var f in _view) if (f.Score >= 0 && f.Score < _below.Value) f.Discard = true; _grid.Invalidate(); Totals(); }; none.Click += (s, e) => { foreach (var f in _view) f.Discard = false; _grid.Invalidate(); Totals(); };
            _blink.Tick += (s, e) => { if (_view.Count == 0) return; int r = Row; for (int i = 1; i <= _view.Count; i++) { int n = (r + i) % _view.Count; if (_view[n].Thumb != null) { Select(n); break; } } }; _speed.ValueChanged += (s, e) => _blink.Interval = 1000 / (int)_speed.Value; _blink.Interval = 333;
            browse.Click += (s, e) => Browse(); _toFolder.CheckedChanged += (s, e) => { if (_toFolder.Checked && _folder.Text == "") Browse(); }; save.Click += (s, e) => SaveList(); _go.Click += (s, e) => Execute(); close.Click += (s, e) => Close();
            FormClosing += (s, e) =>
            {
                if (_all.Any(f => f.Discard) && TestHook == null && NightBox.Show(this, "You have marked frames to discard, but they have not been moved.\n\nClose anyway?", "Blink & Grade", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) { e.Cancel = true; return; }
                _closed = true; _blink.Stop(); _stop.Cancel();
            };
            Disposed += (s, e) => { _pic.Show(null, ""); if (_img != null) _img.Dispose(); _blink.Dispose(); };
            Shown += (s, e) => { _grid.Focus(); ShowCurrent(); Measure(); if (TestHook != null) TestHook(this); };
            Controls.AddRange(new Control[] { help, l1, _show, l2, _below, chk, none, _grid, _pic, l3, _speed, _marks, _info, _sum, _bar, _state, l4, _toRejected, _toFolder, _folder, browse, save, _go, close });
            if (Night.On) DarkGrid(); Filter();
        }

        private void DarkGrid()
        {
            var g = _grid; g.EnableHeadersVisualStyles = false; g.BackgroundColor = Night.Back; g.GridColor = Color.FromArgb(60, 16, 16); g.BorderStyle = BorderStyle.None; g.ColumnHeadersBorderStyle = DataGridViewHeaderBorderStyle.Single;
            var h = g.ColumnHeadersDefaultCellStyle; h.BackColor = h.SelectionBackColor = Night.Button; h.ForeColor = h.SelectionForeColor = Night.Text; var d = g.DefaultCellStyle; d.BackColor = Night.Input; d.ForeColor = Night.Text; d.SelectionBackColor = Night.Hot; d.SelectionForeColor = Night.Bright;
            g.CellPainting += (s, e) =>
            {
                if (e.RowIndex < 0 || e.ColumnIndex != 0) return; bool sel = (e.State & DataGridViewElementStates.Selected) != 0, on = e.FormattedValue is bool && (bool)e.FormattedValue; var r = e.CellBounds;
                using (var b = new SolidBrush(sel ? Night.Hot : Night.Input)) e.Graphics.FillRectangle(b, r); using (var p = new Pen(g.GridColor)) { e.Graphics.DrawLine(p, r.Left, r.Bottom - 1, r.Right, r.Bottom - 1); e.Graphics.DrawLine(p, r.Right - 1, r.Top, r.Right - 1, r.Bottom); }
                int x = r.X + (r.Width - 13) / 2, y = r.Y + (r.Height - 13) / 2; using (var p = new Pen(Night.Text)) e.Graphics.DrawRectangle(p, x, y, 12, 12); if (on) using (var p = new Pen(Night.Bright, 2)) { e.Graphics.DrawLine(p, x + 3, y + 6, x + 5, y + 9); e.Graphics.DrawLine(p, x + 5, y + 9, x + 10, y + 3); } e.Handled = true;
            };
            foreach (Control c in g.Controls) if (c is ScrollBar) Night.ScrollBars(c);
        }

        // ---------- Measuring in the background ----------
        private void Measure()
        {
            var stop = _stop.Token; bool red = Night.On;
            Task.Run(() =>
            {
                try
                {
                    Parallel.For(0, _all.Count, new ParallelOptions { MaxDegreeOfParallelism = Math.Max(1, Math.Min(3, Environment.ProcessorCount / 2)), CancellationToken = stop }, i =>
                    {
                        var g = Grader.Measure(_all[i].Path, red); if (stop.IsCancellationRequested) return;
                        BeginInvoke(new Action(() => { if (_closed) return; var f = _all[i]; f.Thumb = g.Thumb; f.Sky = g.Sky; f.Error = g.Error; f.Fwhm = g.Fwhm; f.Scale = g.Scale; f.Round = g.Round; f.Coherence = g.Coherence; f.Measured = g.Measured; f.Trails = g.Trails; f.Reason = "Measured. The score comes when all frames are done"; _done++; Progress(); if (Cur == f) ShowCurrent(); }));
                    });
                }
                catch { }
            });
            Progress();
        }
        private void Progress()
        {
            _bar.Value = Math.Min(_bar.Maximum, _done); _grid.Invalidate(); if (_done < _all.Count) { _state.Text = "Measuring " + (_done + 1) + " of " + _all.Count + ". You can blink while it works."; return; }
            Grader.Score(_all); Finished = true; _state.Text = "All frames are measured and graded.";
            foreach (string n in _all.Select(f => Filt(f)).Distinct().OrderBy(n => n)) _show.Items.Add("Filter: " + n); foreach (string w in new[] { "Poor", "Fair", "Good", "Excellent" }) if (_all.Any(f => f.Word == w)) _show.Items.Add("Grade: " + w); if (_all.Any(f => f.Trails.Count > 0)) _show.Items.Add("With trails"); _show.Items.Add("Checked to discard");
            _grid.Invalidate(); Totals(); ShowCurrent();
        }

        // ---------- The list ----------
        private static string Filt(FrameGrade f) { return f.Sky == null || f.Sky.Filter == "" ? "none" : f.Sky.Filter; }
        private int Row { get { return _grid.CurrentCell == null ? -1 : _grid.CurrentCell.RowIndex; } }
        private FrameGrade Cur { get { int r = Row; return r >= 0 && r < _view.Count ? _view[r] : null; } }
        private static string Short(string f) { f = Path.GetFileNameWithoutExtension(f); return f.Length <= 26 ? f : "..." + f.Substring(f.Length - 24); }
        private static string Cell(FrameGrade f, int c)
        {
            bool m = f.Sky != null; return c == 1 ? Short(f.Path) : c == 2 ? (m ? Filt(f) : "") : c == 3 ? (f.Score < 0 ? "" : f.Score.ToString()) : c == 4 ? (m ? Grader.Size(f) : "") : c == 5 ? (m && f.Measured >= 5 ? f.Round.ToString("0.00") : "") : c == 6 ? (m ? f.Sky.Stars.ToString() : "") : c == 7 ? (m && f.Trails.Count > 0 ? f.Trails.Count.ToString() : "") : f.Reason;
        }
        private void Filter()
        {
            string k = Convert.ToString(_show.SelectedItem); var cur = Cur;
            var q = _all.Where(f => k.StartsWith("Filter: ") ? Filt(f) == k.Substring(8) : k.StartsWith("Grade: ") ? f.Word == k.Substring(7) : k == "With trails" ? f.Trails.Count > 0 : k == "Checked to discard" ? f.Discard : true);
            Func<FrameGrade, double> num = f => _sort == 3 ? f.Score : _sort == 4 ? (f.Measured < 5 ? 999 : f.Fwhm) : _sort == 5 ? f.Round : _sort == 6 ? (f.Sky == null ? 0 : f.Sky.Stars) : f.Trails.Count;
            if (_sort >= 3 && _sort <= 7) q = _asc ? q.OrderBy(num) : q.OrderByDescending(num); else if (_sort > 0) q = _asc ? q.OrderBy(f => Cell(f, _sort), StringComparer.OrdinalIgnoreCase) : q.OrderByDescending(f => Cell(f, _sort), StringComparer.OrdinalIgnoreCase);
            _view = q.ToList(); _grid.RowCount = 0; _grid.RowCount = _view.Count; int at = Math.Max(0, _view.IndexOf(cur)); if (_view.Count > 0) Select(at); _grid.Invalidate(); Totals(); ShowCurrent();
        }
        private void Select(int r) { if (r < 0 || r >= _view.Count) return; _grid.CurrentCell = _grid.Rows[r].Cells[1]; }
        private void Go(int d) { if (_view.Count > 0) Select(Math.Max(0, Math.Min(_view.Count - 1, Row + d))); }
        private void Mark(bool discard, bool next) { var c = Cur; if (c == null) return; c.Discard = discard; _grid.Invalidate(); Totals(); ShowCurrent(); if (next) { Pause(); Go(1); } }
        private void Totals()
        {
            int d = _all.Count(f => f.Discard); var ok = _all.Where(f => f.Score >= 0).ToList();
            _sum.Text = string.Format("{0} frame(s)     Keep {1}     Discard {2}", _all.Count, _all.Count - d, d) + (ok.Count > 0 ? "     Average score " + ok.Average(f => f.Score).ToString("0") : ""); _go.Enabled = d > 0;
        }

        // ---------- The picture ----------
        private void ShowCurrent()
        {
            var f = Cur; if (f == null) { _pic.Show(null, _all.Count == 0 ? "No frames." : "No frames match."); _info.Text = ""; return; }
            string text = Path.GetFileName(f.Path) + "\r\n" + (f.Score >= 0 ? "Score " + f.Score + " (" + f.Word + ")" : "Not graded yet") + (f.Discard ? "     DISCARD" : "") + "\r\n" + (f.Sky == null ? "" : "Star size (FWHM): " + Grader.Size(f) + (f.Scale > 0 && f.Measured >= 5 ? " = " + f.Fwhm.ToString("0.0") + " px" : "") + "     Roundness: " + (f.Measured >= 5 ? f.Round.ToString("0.00") : "-") + "     Stars: " + f.Sky.Stars + "     Trails: " + f.Trails.Count + "\r\n") + string.Join("\r\n", f.Reason.Split(new[] { "; " }, StringSplitOptions.None).Select(p => p.Length > 0 ? char.ToUpperInvariant(p[0]) + p.Substring(1) : p));
            if (_info.Text != text) _info.Text = text;
            _pic.Lines = _marks.Checked ? f.Trails.Select(t => new[] { t.X1, t.Y1, t.X2, t.Y2 }).ToList() : null;
            if (_pic.FullSize && !_blink.Enabled) { LoadFull(f); return; }
            Bitmap b = null; if (f.Thumb != null) try { using (var ms = new MemoryStream(f.Thumb)) using (var t = new Bitmap(ms)) b = new Bitmap(t); } catch { }
            _pic.Show(b, b == null ? (f.Error ?? "Measuring...") : ""); if (_img != null) _img.Dispose(); _img = b; _full = null;
        }
        private void LoadFull(FrameGrade f)
        {
            if (_full == f.Path) return; _full = f.Path; string p = f.Path; bool red = Night.On; _pic.Show(null, "Loading...");
            Task.Run(() => { System.Threading.Thread.Sleep(120); if (_full != p) return; Bitmap b = null; try { b = QuickView.Render(p, 0, red); } catch { } try { BeginInvoke(new Action(() => { if (_closed || _full != p) { if (b != null) b.Dispose(); return; } _pic.Show(b, b == null ? "This image can't be shown." : ""); if (_img != null) _img.Dispose(); _img = b; })); } catch { if (b != null) b.Dispose(); } });
        }
        private void Zoom() { Pause(); _pic.FullSize = !_pic.FullSize; _zoom.Text = _pic.FullSize ? "Zoom: 100%" : "Zoom: Fit"; _full = null; ShowCurrent(); }
        private void Play() { if (_blink.Enabled) { Pause(); return; } if (_pic.FullSize) { _pic.FullSize = false; _zoom.Text = "Zoom: Fit"; } _blink.Start(); _play.Text = "Pause"; }
        private void Pause() { _blink.Stop(); _play.Text = "Play"; }

        protected override bool ProcessCmdKey(ref Message msg, Keys k)
        {
            if (!_below.ContainsFocus && !_speed.ContainsFocus && !_show.DroppedDown)
                switch (k)
                {
                    case Keys.P: Play(); return true;
                    case Keys.Space: if (Cur != null) Mark(!Cur.Discard, false); return true;
                    case Keys.D: Mark(true, true); return true;
                    case Keys.K: Mark(false, true); return true;
                    case Keys.Left: case Keys.Up: Pause(); Go(-1); return true;
                    case Keys.Right: case Keys.Down: Pause(); Go(1); return true;
                    case Keys.Z: Zoom(); return true;
                    case Keys.T: _marks.Checked = !_marks.Checked; return true;
                    case Keys.Escape: Close(); return true;
                }
            return base.ProcessCmdKey(ref msg, k);
        }

        // ---------- Doing it ----------
        private void Browse() { string d = _pick("Select a Folder for the Discarded Frames", _folder.Text != "" ? _folder.Text : _all.Count > 0 ? Path.GetDirectoryName(_all[0].Path) : ""); if (d != null) { _folder.Text = d; _toFolder.Checked = true; } else if (_folder.Text == "") _toRejected.Checked = true; }
        public void Execute(string folder) { _folder.Text = folder; _toFolder.Checked = true; Execute(); }
        public void Execute()
        {
            Pause(); var c = _all.Where(f => f.Discard).ToList(); if (c.Count == 0) return; string to = _toFolder.Checked ? _folder.Text : null;
            if (to == "") { NightBox.Show(this, "Choose a folder first.", "Blink & Grade"); return; }
            string ask = "Move " + c.Count + " frame(s) to " + (to == null ? "the \"" + SkyCheck.RejectedName + "\" folder inside the object folder" : "this folder?\n\n" + to + "\n") + (to == null ? "?" : "") + "\n\nNothing is deleted. The other " + (_all.Count - c.Count) + " frame(s) stay where they are.";
            if ((TestAnswer.HasValue ? (TestAnswer.Value ? DialogResult.Yes : DialogResult.No) : NightBox.Show(this, ask, "Move Discarded Frames?", MessageBoxButtons.YesNo, MessageBoxIcon.Question)) != DialogResult.Yes) return;
            Cursor = Cursors.WaitCursor; HashSet<string> done; try { done = new HashSet<string>(_move(c, to), StringComparer.OrdinalIgnoreCase); } finally { Cursor = Cursors.Default; }
            int left = c.Count - done.Count; _all.RemoveAll(f => done.Contains(f.Path)); Filter(); _state.Text = done.Count + " frame(s) moved.";
            if (left > 0 && TestHook == null) NightBox.Show(this, left + " frame(s) could not be moved. They are still in the list, and the log shows why.", "Some Frames Were Left", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        private void SaveList()
        {
            using (var d = new SaveFileDialog { Title = "Save This List", Filter = "Spreadsheet (*.csv)|*.csv", FileName = "Frame_grades_" + DateTime.Now.ToString("yyyyMMdd_HHmm") + ".csv" })
            {
                if (Night.File(d, this) != DialogResult.OK) return; Func<string, string> q = s => "\"" + (s ?? "").Replace("\"", "\"\"") + "\""; var ci = CultureInfo.InvariantCulture; var sb = new StringBuilder("File,Filter,Score,Grade,FWHM px,FWHM arcsec,Roundness,Stars,Trails,Discard,Reason\r\n");
                foreach (var f in _view) sb.Append(string.Join(",", new[] { q(f.Path), q(Filt(f)), f.Score.ToString(), f.Word, f.Fwhm.ToString("0.00", ci), f.Scale > 0 ? (f.Fwhm * f.Scale).ToString("0.00", ci) : "", f.Round.ToString("0.00", ci), f.Sky == null ? "" : f.Sky.Stars.ToString(), f.Trails.Count.ToString(), f.Discard ? "yes" : "no", q(f.Reason) })).Append("\r\n");
                try { File.WriteAllText(d.FileName, sb.ToString(), new UTF8Encoding(true)); } catch (Exception ex) { NightBox.Show(this, ex.Message, "Could Not Save"); }
            }
        }
    }

    // ==================== Review Removed Files ====================

    // Remembers why each file was set aside and where it came from
    public class AsideRecord { public string From, Why, Target; public DateTime When; }
    public static class AsideLog
    {
        private static readonly object Gate = new object();
        public static readonly List<string> Last = new List<string>(); // files set aside by the last job
        private static string LogFile { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AstroTidy", "set-aside.jsonl"); } }

        public static void Add(string dest, string from, string why, string target)
        {
            lock (Gate)
            {
                Last.Add(dest);
                try
                {
                    Directory.CreateDirectory(Path.GetDirectoryName(LogFile));
                    File.AppendAllText(LogFile, new JavaScriptSerializer().Serialize(new Dictionary<string, object> { { "f", dest }, { "a", from }, { "w", why }, { "t", target }, { "d", DateTime.Now.ToString("s") } }) + "\n", new UTF8Encoding(false));
                }
                catch { }
            }
        }
        public static Dictionary<string, AsideRecord> Read()
        {
            var res = new Dictionary<string, AsideRecord>(StringComparer.OrdinalIgnoreCase); if (!File.Exists(LogFile)) return res; var js = new JavaScriptSerializer();
            foreach (string line in File.ReadAllLines(LogFile, Encoding.UTF8))
                try { var o = js.Deserialize<Dictionary<string, object>>(line); DateTime d; DateTime.TryParse((string)o["d"], CultureInfo.InvariantCulture, DateTimeStyles.None, out d); res[(string)o["f"]] = new AsideRecord { From = (string)o["a"], Why = (string)o["w"], Target = (string)o["t"], When = d }; } catch { }
            return res;
        }
    }

    public class RemovedItem
    {
        public string Path, From, Why, Target, Kind; public DateTime When; public long Size; public bool Check, Recent;
    }

    public class RemovedFilesDialog : AstroForm
    {
        private readonly List<RemovedItem> _all; private List<RemovedItem> _view = new List<RemovedItem>(); private readonly bool _bin;
        private readonly Func<List<RemovedItem>, List<RemovedItem>> _putBack; private readonly DataGridView _grid; private readonly ComboBox _show; private readonly TextBox _find, _info; private readonly Label _sum; private readonly PictureCanvas _pic; private readonly Button _send, _back;
        private int _sort = -1; private bool _asc = true, _closed, _working; private Bitmap _img; private string _want;
        public readonly CheckBox Auto; public Action<int, long> Recycled = (n, b) => { };
        public static Action<RemovedFilesDialog> TestHook; // used by automated tests
        public static bool? TestAnswer;
        private static readonly string[] Kinds = { "Duplicate", "Calibration", "PixInsight leftover", "Obstructed", "Damaged", "Rejected" };

        public RemovedFilesDialog(List<RemovedItem> items, bool bin, bool auto, Func<List<RemovedItem>, List<RemovedItem>> putBack, Action<string> open)
        {
            _all = items; _bin = bin; _putBack = putBack; bool recent = items.Any(i => i.Recent);
            Text = "Review Removed Files"; ClientSize = new Size(1240, 700); MinimumSize = new Size(1060, 520); StartPosition = FormStartPosition.CenterParent; Font = new Font("Segoe UI", 9.5f); ShowInTaskbar = false; MinimizeBox = false; KeyPreview = true;
            var top = new Label { Location = new Point(14, 10), Size = new Size(1212, 40), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false,
                Text = bin ? "These files were set aside. Nothing has been deleted. Check the ones you don't need, then send them to the Recycle Bin. Files you don't check stay where they are."
                           : "These files were set aside. Nothing has been deleted. This drive has no Recycle Bin, so AstroTidy won't delete them. Open the folder to delete them yourself." };
            var l1 = new Label { Text = "Show:", Location = new Point(14, 60), AutoSize = true }; _show = new ComboBox { Location = new Point(62, 56), Size = new Size(190, 26), DropDownStyle = ComboBoxStyle.DropDownList };
            _show.Items.AddRange(new object[] { "Everything", "From the last job", "Duplicates", "Calibration files", "PixInsight leftovers", "Obstructed frames", "Damaged files", "Rejected frames" }); _show.SelectedIndex = recent ? 1 : 0;
            var l2 = new Label { Text = "Search:", Location = new Point(268, 60), AutoSize = true }; _find = new TextBox { Location = new Point(326, 57), Size = new Size(190, 25) };
            var on = new Button { Text = "Check All Shown", Location = new Point(530, 55), Size = new Size(130, 28), Enabled = bin }; var off = new Button { Text = "Uncheck All Shown", Location = new Point(666, 55), Size = new Size(140, 28) };
            _grid = new DataGridView { Location = new Point(14, 92), Size = new Size(880, 520), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, VirtualMode = true, AllowUserToAddRows = false, AllowUserToDeleteRows = false, AllowUserToResizeRows = false, RowHeadersVisible = false, MultiSelect = true, SelectionMode = DataGridViewSelectionMode.FullRowSelect, BackgroundColor = Color.White, AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, ScrollBars = ScrollBars.Vertical, ShowCellToolTips = true };
            _grid.Columns.Add(new DataGridViewCheckBoxColumn { HeaderText = "", FillWeight = 26 });
            foreach (var c in new[] { Tuple.Create("File", 210), Tuple.Create("Target", 80), Tuple.Create("Why it was moved", 230), Tuple.Create("Came from", 190), Tuple.Create("Moved", 70), Tuple.Create("Size", 58) }) _grid.Columns.Add(new DataGridViewTextBoxColumn { HeaderText = c.Item1, FillWeight = c.Item2, ReadOnly = true, SortMode = DataGridViewColumnSortMode.Programmatic });
            _pic = new PictureCanvas { Location = new Point(904, 92), Size = new Size(322, 300), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            _info = new TextBox { Location = new Point(904, 400), Size = new Size(322, 212), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Right, Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, BackColor = Color.White };
            _sum = new Label { Location = new Point(14, 620), Size = new Size(840, 22), Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, UseMnemonic = false };
            Auto = new CheckBox { Text = "Open this window after a job sets files aside", Checked = auto, Size = new Size(330, 24), Location = new Point(896, 618), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            var folder = new Button { Text = "Open Folder", Location = new Point(14, 654), Size = new Size(110, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left }; _back = new Button { Text = "Put Checked Back", Location = new Point(130, 654), Size = new Size(140, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            _send = new Button { Text = "Send Checked to Recycle Bin...", Location = new Point(884, 654), Size = new Size(228, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Right, BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat }; var close = new Button { Text = "Close", Location = new Point(1118, 654), Size = new Size(108, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            _grid.CellValueNeeded += (s, e) => { if (e.RowIndex < _view.Count) e.Value = e.ColumnIndex == 0 ? (object)_view[e.RowIndex].Check : Cell(_view[e.RowIndex], e.ColumnIndex); };
            _grid.CellValuePushed += (s, e) => { if (e.ColumnIndex == 0 && e.RowIndex < _view.Count) { _view[e.RowIndex].Check = Convert.ToBoolean(e.Value); Totals(); } };
            _grid.CurrentCellDirtyStateChanged += (s, e) => { if (_grid.IsCurrentCellDirty) _grid.CommitEdit(DataGridViewDataErrorContexts.Commit); };
            _grid.CellToolTipTextNeeded += (s, e) => { if (e.RowIndex >= 0 && e.RowIndex < _view.Count && e.ColumnIndex > 0) e.ToolTipText = Cell(_view[e.RowIndex], e.ColumnIndex); };
            _grid.ColumnHeaderMouseClick += (s, e) => { if (e.ColumnIndex == 0) return; _asc = _sort != e.ColumnIndex || !_asc; _sort = e.ColumnIndex; Filter(); };
            _grid.SelectionChanged += (s, e) => Details(); _show.SelectedIndexChanged += (s, e) => Filter(); _find.TextChanged += (s, e) => Filter();
            on.Click += (s, e) => { foreach (var i in _view) i.Check = true; _grid.Invalidate(); Totals(); }; off.Click += (s, e) => { foreach (var i in _view) i.Check = false; _grid.Invalidate(); Totals(); };
            folder.Click += (s, e) => { var c = Cur; if (c != null) open(c.Path); }; close.Click += (s, e) => Close(); _send.Click += (s, e) => Send(); _back.Click += (s, e) => PutBack();
            FormClosing += (s, e) => { if (_working) e.Cancel = true; else _closed = true; }; Disposed += (s, e) => { _pic.Show(null, ""); if (_img != null) _img.Dispose(); };
            Shown += (s, e) => { _grid.Focus(); Details(); if (TestHook != null) TestHook(this); };
            Controls.AddRange(new Control[] { top, l1, _show, l2, _find, on, off, _grid, _pic, _info, _sum, Auto, folder, _back, _send, close }); Filter();
        }

        // Space checks or unchecks every selected line
        protected override bool ProcessCmdKey(ref Message msg, Keys k)
        {
            if (k == Keys.Escape && !_find.Focused) { Close(); return true; }
            if (k == Keys.Space && _grid.Focused)
            {
                var sel = _grid.SelectedRows.Cast<DataGridViewRow>().Where(r => r.Index < _view.Count).Select(r => _view[r.Index]).ToList(); if (sel.Count == 0) return true;
                bool v = !sel.All(i => i.Check); foreach (var i in sel) i.Check = v; _grid.Invalidate(); Totals(); return true;
            }
            return base.ProcessCmdKey(ref msg, k);
        }

        private RemovedItem Cur { get { int r = _grid.CurrentCell == null ? -1 : _grid.CurrentCell.RowIndex; return r >= 0 && r < _view.Count ? _view[r] : null; } }
        private static string Cell(RemovedItem i, int c) { return c == 1 ? Path.GetFileName(i.Path) : c == 2 ? i.Target : c == 3 ? i.Why : c == 4 ? (i.From == null ? "Not recorded" : Path.GetDirectoryName(i.From)) : c == 5 ? (i.When.Year > 2000 ? i.When.ToString("yyyy-MM-dd") : "") : MainForm.FormatBytes(i.Size); }
        private void Filter()
        {
            int k = _show.SelectedIndex; string f = _find.Text.Trim();
            var q = _all.Where(i => (k == 0 || (k == 1 && i.Recent) || (k > 1 && i.Kind == Kinds[k - 2])) && (f == "" || (i.Path + "|" + i.From + "|" + i.Why + "|" + i.Target).IndexOf(f, StringComparison.OrdinalIgnoreCase) >= 0));
            if (_sort == 6) q = _asc ? q.OrderBy(i => i.Size) : q.OrderByDescending(i => i.Size); else if (_sort > 0) q = _asc ? q.OrderBy(i => Cell(i, _sort), StringComparer.OrdinalIgnoreCase) : q.OrderByDescending(i => Cell(i, _sort), StringComparer.OrdinalIgnoreCase);
            _view = q.ToList(); _grid.RowCount = 0; _grid.RowCount = _view.Count; _grid.Invalidate(); Totals(); Details();
        }
        private void Totals()
        {
            var c = _all.Where(i => i.Check).ToList(); int hidden = c.Count - _view.Count(i => i.Check);
            _sum.Text = string.Format("Showing {0:N0} of {1:N0} file(s), {2}     Checked: {3:N0}, {4}{5}", _view.Count, _all.Count, MainForm.FormatBytes(_all.Sum(i => i.Size)), c.Count, MainForm.FormatBytes(c.Sum(i => i.Size)), hidden > 0 ? "  (" + hidden + " not shown in this list)" : "");
            _send.Enabled = _bin && c.Count > 0; _back.Enabled = c.Any(i => i.From != null);
        }
        private void Details()
        {
            var i = Cur; if (i == null) { _want = null; _info.Text = ""; _pic.Show(null, _all.Count == 0 ? "No files are set aside." : "Select a file to see it."); return; }
            _info.Text = "File:\r\n" + Path.GetFileName(i.Path) + "\r\n\r\nWhy it was moved:\r\n" + i.Why + "\r\n\r\nCame from:\r\n" + (i.From ?? "Not recorded") + "\r\n\r\nIs now in:\r\n" + Path.GetDirectoryName(i.Path); _info.SelectionStart = 0; _info.SelectionLength = 0;
            if (_want == i.Path) return; string p = _want = i.Path; string ext = Path.GetExtension(p).ToLowerInvariant();
            if (ext != ".fit" && ext != ".fits" && ext != ".fts" && ext != ".xisf") { _pic.Show(null, "No preview for this kind of file."); return; }
            _pic.Show(null, "Loading..."); bool red = Night.On;
            Task.Run(() =>
            {
                System.Threading.Thread.Sleep(150); if (_want != p) return; Bitmap b = null; try { b = QuickView.Render(p, 0, red); } catch { }
                try { BeginInvoke(new Action(() => { if (_closed || _want != p) { if (b != null) b.Dispose(); return; } _pic.Show(b, b == null ? "This file can't be shown." : ""); if (_img != null) _img.Dispose(); _img = b; })); } catch { if (b != null) b.Dispose(); }
            });
        }
        private DialogResult Ask(string t, string title) { return TestAnswer.HasValue ? (TestAnswer.Value ? DialogResult.Yes : DialogResult.No) : NightBox.Show(this, t, title, MessageBoxButtons.YesNo, MessageBoxIcon.Warning); }
        private void Done(HashSet<RemovedItem> gone) { _all.RemoveAll(i => gone.Contains(i)); _want = null; Filter(); }

        public void Send()
        {
            var c = _all.Where(i => i.Check).ToList(); if (c.Count == 0 || _working) return; long bytes = c.Sum(i => i.Size); int hidden = c.Count - _view.Count(i => i.Check);
            if (Ask("Are you sure you want to move " + c.Count.ToString("N0") + " file(s), " + MainForm.FormatBytes(bytes) + ", to the Recycle Bin?" + (hidden > 0 ? "\n\n" + hidden + " of them are not shown in the list right now." : "") + "\n\nAfter this, AstroTidy's Undo can't bring them back. You can still restore them from the Recycle Bin until it is emptied.", "Send to Recycle Bin?") != DialogResult.Yes) return;
            _working = true; foreach (Control x in Controls) if (x != _sum && x != _pic) x.Enabled = false; _want = null; _pic.Show(null, "Sending to the Recycle Bin...");
            var gone = new HashSet<RemovedItem>(); IntPtr owner = Handle; int n = 0;
            var t = new System.Threading.Thread(() =>
            {
                foreach (var i in c) { if (Recycler.Send(i.Path, owner)) gone.Add(i); int k = ++n; if (k % 10 == 0) try { BeginInvoke(new Action(() => { _sum.Text = k + " of " + c.Count; })); } catch { } }
                BeginInvoke(new Action(() =>
                {
                    _working = false; foreach (Control x in Controls) x.Enabled = true; Recycled(gone.Count, gone.Sum(i => i.Size)); Done(gone); _grid.Focus();
                    if (gone.Count < c.Count && TestHook == null) NightBox.Show(this, (c.Count - gone.Count) + " file(s) could not be sent to the Recycle Bin. They are still in the list.", "Some Files Were Left", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }));
            });
            t.SetApartmentState(System.Threading.ApartmentState.STA); t.IsBackground = true; t.Start();
        }
        public void PutBack()
        {
            var c = _all.Where(i => i.Check && i.From != null).ToList(); if (c.Count == 0 || _working) return;
            if (Ask("Put " + c.Count.ToString("N0") + " file(s) back where they came from?", "Put Files Back?") != DialogResult.Yes) return;
            var ok = _putBack(c); Done(new HashSet<RemovedItem>(ok));
            if (ok.Count < c.Count && TestHook == null) NightBox.Show(this, (c.Count - ok.Count) + " file(s) could not be put back. The log shows why.", "Some Files Were Left", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
    }

    // ==================== First launch: license and what's new ====================
    public class TextWindow : AstroForm
    {
        // accept: the user has to agree before the app can be used
        public TextWindow(string title, string intro, string body, bool accept)
        {
            Text = title; ClientSize = new Size(700, accept ? 580 : 560); FormBorderStyle = FormBorderStyle.FixedDialog; MaximizeBox = false; MinimizeBox = false; ShowInTaskbar = false;
            StartPosition = FormStartPosition.CenterParent; Font = new Font("Segoe UI", 9.5f);
            var top = new Label { Text = intro, Location = new Point(18, 14), Size = new Size(664, 40), UseMnemonic = false };
            var box = new TextBox { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Location = new Point(18, 58), Size = new Size(664, 440), BackColor = Color.White, Text = body.Replace("\r\n", "\n").Replace("\n", "\r\n"), TabStop = false };
            Shown += (s, e) => BeginInvoke(new Action(() => { box.SelectionStart = 0; box.SelectionLength = 0; box.ScrollToCaret(); }));
            Controls.AddRange(new Control[] { top, box });
            if (accept)
            {
                var agree = new CheckBox { Text = "I have read the license terms and I accept them", Location = new Point(18, 508), AutoSize = true };
                var yes = new Button { Text = "I Accept", Location = new Point(466, 536), Size = new Size(104, 32), Enabled = false, DialogResult = DialogResult.OK };
                var no = new Button { Text = "Decline", Location = new Point(578, 536), Size = new Size(104, 32), DialogResult = DialogResult.Cancel };
                agree.CheckedChanged += (s, e) => { yes.Enabled = agree.Checked; };
                AcceptButton = yes; CancelButton = no; Controls.AddRange(new Control[] { agree, yes, no }); ActiveControl = agree;
            }
            else
            {
                var ok = new Button { Text = "Got It", Location = new Point(578, 514), Size = new Size(104, 32), DialogResult = DialogResult.OK };
                AcceptButton = ok; CancelButton = ok; Controls.Add(ok); ActiveControl = ok;
            }
        }
    }

    public static class Launch
    {
        public const string Version = "1.2.1", Terms = "1";
        public static bool Skip; // used by automated tests

        public static bool ShowLicense(IWin32Window owner, bool accept)
        {
            using (var d = new TextWindow("AstroTidy License Agreement", accept ? "Please read these terms before you use AstroTidy. You only need to do this once." : "These are the terms you accepted for AstroTidy.", Summary + "\n\n" + License, accept))
                return d.ShowDialog(owner) == DialogResult.OK;
        }
        public static void ShowNews(IWin32Window owner)
        {
            using (var d = new TextWindow("What's New in AstroTidy v" + Version, "Thank you for using AstroTidy. Here is what is new and what was fixed in this version.", News, false)) d.ShowDialog(owner);
        }

        private const string Summary = @"IN SHORT

AstroTidy is free software, licensed under the GNU Affero General Public License, version 3 (AGPL-3.0).

- It comes with NO WARRANTY of any kind. You use it at your own risk.
- The author is NOT LIABLE for any loss or damage from using it, including lost, moved or damaged files.
- Always keep a backup of your images.

This short version is only a summary. The full license below is what applies.

________________________________________
";
        private const string License = @"                    GNU AFFERO GENERAL PUBLIC LICENSE
                       Version 3, 19 November 2007

 Copyright (C) 2007 Free Software Foundation, Inc. <https://fsf.org/>
 Everyone is permitted to copy and distribute verbatim copies
 of this license document, but changing it is not allowed.

                            Preamble

  The GNU Affero General Public License is a free, copyleft license for
software and other kinds of works, specifically designed to ensure
cooperation with the community in the case of network server software.

  The licenses for most software and other practical works are designed
to take away your freedom to share and change the works.  By contrast,
our General Public Licenses are intended to guarantee your freedom to
share and change all versions of a program--to make sure it remains free
software for all its users.

  When we speak of free software, we are referring to freedom, not
price.  Our General Public Licenses are designed to make sure that you
have the freedom to distribute copies of free software (and charge for
them if you wish), that you receive source code or can get it if you
want it, that you can change the software or use pieces of it in new
free programs, and that you know you can do these things.

  Developers that use our General Public Licenses protect your rights
with two steps: (1) assert copyright on the software, and (2) offer
you this License which gives you legal permission to copy, distribute
and/or modify the software.

  A secondary benefit of defending all users' freedom is that
improvements made in alternate versions of the program, if they
receive widespread use, become available for other developers to
incorporate.  Many developers of free software are heartened and
encouraged by the resulting cooperation.  However, in the case of
software used on network servers, this result may fail to come about.
The GNU General Public License permits making a modified version and
letting the public access it on a server without ever releasing its
source code to the public.

  The GNU Affero General Public License is designed specifically to
ensure that, in such cases, the modified source code becomes available
to the community.  It requires the operator of a network server to
provide the source code of the modified version running there to the
users of that server.  Therefore, public use of a modified version, on
a publicly accessible server, gives the public access to the source
code of the modified version.

  An older license, called the Affero General Public License and
published by Affero, was designed to accomplish similar goals.  This is
a different license, not a version of the Affero GPL, but Affero has
released a new version of the Affero GPL which permits relicensing under
this license.

  The precise terms and conditions for copying, distribution and
modification follow.

                       TERMS AND CONDITIONS

  0. Definitions.

  ""This License"" refers to version 3 of the GNU Affero General Public License.

  ""Copyright"" also means copyright-like laws that apply to other kinds of
works, such as semiconductor masks.

  ""The Program"" refers to any copyrightable work licensed under this
License.  Each licensee is addressed as ""you"".  ""Licensees"" and
""recipients"" may be individuals or organizations.

  To ""modify"" a work means to copy from or adapt all or part of the work
in a fashion requiring copyright permission, other than the making of an
exact copy.  The resulting work is called a ""modified version"" of the
earlier work or a work ""based on"" the earlier work.

  A ""covered work"" means either the unmodified Program or a work based
on the Program.

  To ""propagate"" a work means to do anything with it that, without
permission, would make you directly or secondarily liable for
infringement under applicable copyright law, except executing it on a
computer or modifying a private copy.  Propagation includes copying,
distribution (with or without modification), making available to the
public, and in some countries other activities as well.

  To ""convey"" a work means any kind of propagation that enables other
parties to make or receive copies.  Mere interaction with a user through
a computer network, with no transfer of a copy, is not conveying.

  An interactive user interface displays ""Appropriate Legal Notices""
to the extent that it includes a convenient and prominently visible
feature that (1) displays an appropriate copyright notice, and (2)
tells the user that there is no warranty for the work (except to the
extent that warranties are provided), that licensees may convey the
work under this License, and how to view a copy of this License.  If
the interface presents a list of user commands or options, such as a
menu, a prominent item in the list meets this criterion.

  1. Source Code.

  The ""source code"" for a work means the preferred form of the work
for making modifications to it.  ""Object code"" means any non-source
form of a work.

  A ""Standard Interface"" means an interface that either is an official
standard defined by a recognized standards body, or, in the case of
interfaces specified for a particular programming language, one that
is widely used among developers working in that language.

  The ""System Libraries"" of an executable work include anything, other
than the work as a whole, that (a) is included in the normal form of
packaging a Major Component, but which is not part of that Major
Component, and (b) serves only to enable use of the work with that
Major Component, or to implement a Standard Interface for which an
implementation is available to the public in source code form.  A
""Major Component"", in this context, means a major essential component
(kernel, window system, and so on) of the specific operating system
(if any) on which the executable work runs, or a compiler used to
produce the work, or an object code interpreter used to run it.

  The ""Corresponding Source"" for a work in object code form means all
the source code needed to generate, install, and (for an executable
work) run the object code and to modify the work, including scripts to
control those activities.  However, it does not include the work's
System Libraries, or general-purpose tools or generally available free
programs which are used unmodified in performing those activities but
which are not part of the work.  For example, Corresponding Source
includes interface definition files associated with source files for
the work, and the source code for shared libraries and dynamically
linked subprograms that the work is specifically designed to require,
such as by intimate data communication or control flow between those
subprograms and other parts of the work.

  The Corresponding Source need not include anything that users
can regenerate automatically from other parts of the Corresponding
Source.

  The Corresponding Source for a work in source code form is that
same work.

  2. Basic Permissions.

  All rights granted under this License are granted for the term of
copyright on the Program, and are irrevocable provided the stated
conditions are met.  This License explicitly affirms your unlimited
permission to run the unmodified Program.  The output from running a
covered work is covered by this License only if the output, given its
content, constitutes a covered work.  This License acknowledges your
rights of fair use or other equivalent, as provided by copyright law.

  You may make, run and propagate covered works that you do not
convey, without conditions so long as your license otherwise remains
in force.  You may convey covered works to others for the sole purpose
of having them make modifications exclusively for you, or provide you
with facilities for running those works, provided that you comply with
the terms of this License in conveying all material for which you do
not control copyright.  Those thus making or running the covered works
for you must do so exclusively on your behalf, under your direction
and control, on terms that prohibit them from making any copies of
your copyrighted material outside their relationship with you.

  Conveying under any other circumstances is permitted solely under
the conditions stated below.  Sublicensing is not allowed; section 10
makes it unnecessary.

  3. Protecting Users' Legal Rights From Anti-Circumvention Law.

  No covered work shall be deemed part of an effective technological
measure under any applicable law fulfilling obligations under article
11 of the WIPO copyright treaty adopted on 20 December 1996, or
similar laws prohibiting or restricting circumvention of such
measures.

  When you convey a covered work, you waive any legal power to forbid
circumvention of technological measures to the extent such circumvention
is effected by exercising rights under this License with respect to
the covered work, and you disclaim any intention to limit operation or
modification of the work as a means of enforcing, against the work's
users, your or third parties' legal rights to forbid circumvention of
technological measures.

  4. Conveying Verbatim Copies.

  You may convey verbatim copies of the Program's source code as you
receive it, in any medium, provided that you conspicuously and
appropriately publish on each copy an appropriate copyright notice;
keep intact all notices stating that this License and any
non-permissive terms added in accord with section 7 apply to the code;
keep intact all notices of the absence of any warranty; and give all
recipients a copy of this License along with the Program.

  You may charge any price or no price for each copy that you convey,
and you may offer support or warranty protection for a fee.

  5. Conveying Modified Source Versions.

  You may convey a work based on the Program, or the modifications to
produce it from the Program, in the form of source code under the
terms of section 4, provided that you also meet all of these conditions:

    a) The work must carry prominent notices stating that you modified
    it, and giving a relevant date.

    b) The work must carry prominent notices stating that it is
    released under this License and any conditions added under section
    7.  This requirement modifies the requirement in section 4 to
    ""keep intact all notices"".

    c) You must license the entire work, as a whole, under this
    License to anyone who comes into possession of a copy.  This
    License will therefore apply, along with any applicable section 7
    additional terms, to the whole of the work, and all its parts,
    regardless of how they are packaged.  This License gives no
    permission to license the work in any other way, but it does not
    invalidate such permission if you have separately received it.

    d) If the work has interactive user interfaces, each must display
    Appropriate Legal Notices; however, if the Program has interactive
    interfaces that do not display Appropriate Legal Notices, your
    work need not make them do so.

  A compilation of a covered work with other separate and independent
works, which are not by their nature extensions of the covered work,
and which are not combined with it such as to form a larger program,
in or on a volume of a storage or distribution medium, is called an
""aggregate"" if the compilation and its resulting copyright are not
used to limit the access or legal rights of the compilation's users
beyond what the individual works permit.  Inclusion of a covered work
in an aggregate does not cause this License to apply to the other
parts of the aggregate.

  6. Conveying Non-Source Forms.

  You may convey a covered work in object code form under the terms
of sections 4 and 5, provided that you also convey the
machine-readable Corresponding Source under the terms of this License,
in one of these ways:

    a) Convey the object code in, or embodied in, a physical product
    (including a physical distribution medium), accompanied by the
    Corresponding Source fixed on a durable physical medium
    customarily used for software interchange.

    b) Convey the object code in, or embodied in, a physical product
    (including a physical distribution medium), accompanied by a
    written offer, valid for at least three years and valid for as
    long as you offer spare parts or customer support for that product
    model, to give anyone who possesses the object code either (1) a
    copy of the Corresponding Source for all the software in the
    product that is covered by this License, on a durable physical
    medium customarily used for software interchange, for a price no
    more than your reasonable cost of physically performing this
    conveying of source, or (2) access to copy the
    Corresponding Source from a network server at no charge.

    c) Convey individual copies of the object code with a copy of the
    written offer to provide the Corresponding Source.  This
    alternative is allowed only occasionally and noncommercially, and
    only if you received the object code with such an offer, in accord
    with subsection 6b.

    d) Convey the object code by offering access from a designated
    place (gratis or for a charge), and offer equivalent access to the
    Corresponding Source in the same way through the same place at no
    further charge.  You need not require recipients to copy the
    Corresponding Source along with the object code.  If the place to
    copy the object code is a network server, the Corresponding Source
    may be on a different server (operated by you or a third party)
    that supports equivalent copying facilities, provided you maintain
    clear directions next to the object code saying where to find the
    Corresponding Source.  Regardless of what server hosts the
    Corresponding Source, you remain obligated to ensure that it is
    available for as long as needed to satisfy these requirements.

    e) Convey the object code using peer-to-peer transmission, provided
    you inform other peers where the object code and Corresponding
    Source of the work are being offered to the general public at no
    charge under subsection 6d.

  A separable portion of the object code, whose source code is excluded
from the Corresponding Source as a System Library, need not be
included in conveying the object code work.

  A ""User Product"" is either (1) a ""consumer product"", which means any
tangible personal property which is normally used for personal, family,
or household purposes, or (2) anything designed or sold for incorporation
into a dwelling.  In determining whether a product is a consumer product,
doubtful cases shall be resolved in favor of coverage.  For a particular
product received by a particular user, ""normally used"" refers to a
typical or common use of that class of product, regardless of the status
of the particular user or of the way in which the particular user
actually uses, or expects or is expected to use, the product.  A product
is a consumer product regardless of whether the product has substantial
commercial, industrial or non-consumer uses, unless such uses represent
the only significant mode of use of the product.

  ""Installation Information"" for a User Product means any methods,
procedures, authorization keys, or other information required to install
and execute modified versions of a covered work in that User Product from
a modified version of its Corresponding Source.  The information must
suffice to ensure that the continued functioning of the modified object
code is in no case prevented or interfered with solely because
modification has been made.

  If you convey an object code work under this section in, or with, or
specifically for use in, a User Product, and the conveying occurs as
part of a transaction in which the right of possession and use of the
User Product is transferred to the recipient in perpetuity or for a
fixed term (regardless of how the transaction is characterized), the
Corresponding Source conveyed under this section must be accompanied
by the Installation Information.  But this requirement does not apply
if neither you nor any third party retains the ability to install
modified object code on the User Product (for example, the work has
been installed in ROM).

  The requirement to provide Installation Information does not include a
requirement to continue to provide support service, warranty, or updates
for a work that has been modified or installed by the recipient, or for
the User Product in which it has been modified or installed.  Access to a
network may be denied when the modification itself materially and
adversely affects the operation of the network or violates the rules and
protocols for communication across the network.

  Corresponding Source conveyed, and Installation Information provided,
in accord with this section must be in a format that is publicly
documented (and with an implementation available to the public in
source code form), and must require no special password or key for
unpacking, reading or copying.

  7. Additional Terms.

  ""Additional permissions"" are terms that supplement the terms of this
License by making exceptions from one or more of its conditions.
Additional permissions that are applicable to the entire Program shall
be treated as though they were included in this License, to the extent
that they are valid under applicable law.  If additional permissions
apply only to part of the Program, that part may be used separately
under those permissions, but the entire Program remains governed by
this License without regard to the additional permissions.

  When you convey a copy of a covered work, you may at your option
remove any additional permissions from that copy, or from any part of
it.  (Additional permissions may be written to require their own
removal in certain cases when you modify the work.)  You may place
additional permissions on material, added by you to a covered work,
for which you have or can give appropriate copyright permission.

  Notwithstanding any other provision of this License, for material you
add to a covered work, you may (if authorized by the copyright holders of
that material) supplement the terms of this License with terms:

    a) Disclaiming warranty or limiting liability differently from the
    terms of sections 15 and 16 of this License; or

    b) Requiring preservation of specified reasonable legal notices or
    author attributions in that material or in the Appropriate Legal
    Notices displayed by works containing it; or

    c) Prohibiting misrepresentation of the origin of that material, or
    requiring that modified versions of such material be marked in
    reasonable ways as different from the original version; or

    d) Limiting the use for publicity purposes of names of licensors or
    authors of the material; or

    e) Declining to grant rights under trademark law for use of some
    trade names, trademarks, or service marks; or

    f) Requiring indemnification of licensors and authors of that
    material by anyone who conveys the material (or modified versions of
    it) with contractual assumptions of liability to the recipient, for
    any liability that these contractual assumptions directly impose on
    those licensors and authors.

  All other non-permissive additional terms are considered ""further
restrictions"" within the meaning of section 10.  If the Program as you
received it, or any part of it, contains a notice stating that it is
governed by this License along with a term that is a further
restriction, you may remove that term.  If a license document contains
a further restriction but permits relicensing or conveying under this
License, you may add to a covered work material governed by the terms
of that license document, provided that the further restriction does
not survive such relicensing or conveying.

  If you add terms to a covered work in accord with this section, you
must place, in the relevant source files, a statement of the
additional terms that apply to those files, or a notice indicating
where to find the applicable terms.

  Additional terms, permissive or non-permissive, may be stated in the
form of a separately written license, or stated as exceptions;
the above requirements apply either way.

  8. Termination.

  You may not propagate or modify a covered work except as expressly
provided under this License.  Any attempt otherwise to propagate or
modify it is void, and will automatically terminate your rights under
this License (including any patent licenses granted under the third
paragraph of section 11).

  However, if you cease all violation of this License, then your
license from a particular copyright holder is reinstated (a)
provisionally, unless and until the copyright holder explicitly and
finally terminates your license, and (b) permanently, if the copyright
holder fails to notify you of the violation by some reasonable means
prior to 60 days after the cessation.

  Moreover, your license from a particular copyright holder is
reinstated permanently if the copyright holder notifies you of the
violation by some reasonable means, this is the first time you have
received notice of violation of this License (for any work) from that
copyright holder, and you cure the violation prior to 30 days after
your receipt of the notice.

  Termination of your rights under this section does not terminate the
licenses of parties who have received copies or rights from you under
this License.  If your rights have been terminated and not permanently
reinstated, you do not qualify to receive new licenses for the same
material under section 10.

  9. Acceptance Not Required for Having Copies.

  You are not required to accept this License in order to receive or
run a copy of the Program.  Ancillary propagation of a covered work
occurring solely as a consequence of using peer-to-peer transmission
to receive a copy likewise does not require acceptance.  However,
nothing other than this License grants you permission to propagate or
modify any covered work.  These actions infringe copyright if you do
not accept this License.  Therefore, by modifying or propagating a
covered work, you indicate your acceptance of this License to do so.

  10. Automatic Licensing of Downstream Recipients.

  Each time you convey a covered work, the recipient automatically
receives a license from the original licensors, to run, modify and
propagate that work, subject to this License.  You are not responsible
for enforcing compliance by third parties with this License.

  An ""entity transaction"" is a transaction transferring control of an
organization, or substantially all assets of one, or subdividing an
organization, or merging organizations.  If propagation of a covered
work results from an entity transaction, each party to that
transaction who receives a copy of the work also receives whatever
licenses to the work the party's predecessor in interest had or could
give under the previous paragraph, plus a right to possession of the
Corresponding Source of the work from the predecessor in interest, if
the predecessor has it or can get it with reasonable efforts.

  You may not impose any further restrictions on the exercise of the
rights granted or affirmed under this License.  For example, you may
not impose a license fee, royalty, or other charge for exercise of
rights granted under this License, and you may not initiate litigation
(including a cross-claim or counterclaim in a lawsuit) alleging that
any patent claim is infringed by making, using, selling, offering for
sale, or importing the Program or any portion of it.

  11. Patents.

  A ""contributor"" is a copyright holder who authorizes use under this
License of the Program or a work on which the Program is based.  The
work thus licensed is called the contributor's ""contributor version"".

  A contributor's ""essential patent claims"" are all patent claims
owned or controlled by the contributor, whether already acquired or
hereafter acquired, that would be infringed by some manner, permitted
by this License, of making, using, or selling its contributor version,
but do not include claims that would be infringed only as a
consequence of further modification of the contributor version.  For
purposes of this definition, ""control"" includes the right to grant
patent sublicenses in a manner consistent with the requirements of
this License.

  Each contributor grants you a non-exclusive, worldwide, royalty-free
patent license under the contributor's essential patent claims, to
make, use, sell, offer for sale, import and otherwise run, modify and
propagate the contents of its contributor version.

  In the following three paragraphs, a ""patent license"" is any express
agreement or commitment, however denominated, not to enforce a patent
(such as an express permission to practice a patent or covenant not to
sue for patent infringement).  To ""grant"" such a patent license to a
party means to make such an agreement or commitment not to enforce a
patent against the party.

  If you convey a covered work, knowingly relying on a patent license,
and the Corresponding Source of the work is not available for anyone
to copy, free of charge and under the terms of this License, through a
publicly available network server or other readily accessible means,
then you must either (1) cause the Corresponding Source to be so
available, or (2) arrange to deprive yourself of the benefit of the
patent license for this particular work, or (3) arrange, in a manner
consistent with the requirements of this License, to extend the patent
license to downstream recipients.  ""Knowingly relying"" means you have
actual knowledge that, but for the patent license, your conveying the
covered work in a country, or your recipient's use of the covered work
in a country, would infringe one or more identifiable patents in that
country that you have reason to believe are valid.

  If, pursuant to or in connection with a single transaction or
arrangement, you convey, or propagate by procuring conveyance of, a
covered work, and grant a patent license to some of the parties
receiving the covered work authorizing them to use, propagate, modify
or convey a specific copy of the covered work, then the patent license
you grant is automatically extended to all recipients of the covered
work and works based on it.

  A patent license is ""discriminatory"" if it does not include within
the scope of its coverage, prohibits the exercise of, or is
conditioned on the non-exercise of one or more of the rights that are
specifically granted under this License.  You may not convey a covered
work if you are a party to an arrangement with a third party that is
in the business of distributing software, under which you make payment
to the third party based on the extent of your activity of conveying
the work, and under which the third party grants, to any of the
parties who would receive the covered work from you, a discriminatory
patent license (a) in connection with copies of the covered work
conveyed by you (or copies made from those copies), or (b) primarily
for and in connection with specific products or compilations that
contain the covered work, unless you entered into that arrangement,
or that patent license was granted, prior to 28 March 2007.

  Nothing in this License shall be construed as excluding or limiting
any implied license or other defenses to infringement that may
otherwise be available to you under applicable patent law.

  12. No Surrender of Others' Freedom.

  If conditions are imposed on you (whether by court order, agreement or
otherwise) that contradict the conditions of this License, they do not
excuse you from the conditions of this License.  If you cannot convey a
covered work so as to satisfy simultaneously your obligations under this
License and any other pertinent obligations, then as a consequence you may
not convey it at all.  For example, if you agree to terms that obligate you
to collect a royalty for further conveying from those to whom you convey
the Program, the only way you could satisfy both those terms and this
License would be to refrain entirely from conveying the Program.

  13. Remote Network Interaction; Use with the GNU General Public License.

  Notwithstanding any other provision of this License, if you modify the
Program, your modified version must prominently offer all users
interacting with it remotely through a computer network (if your version
supports such interaction) an opportunity to receive the Corresponding
Source of your version by providing access to the Corresponding Source
from a network server at no charge, through some standard or customary
means of facilitating copying of software.  This Corresponding Source
shall include the Corresponding Source for any work covered by version 3
of the GNU General Public License that is incorporated pursuant to the
following paragraph.

  Notwithstanding any other provision of this License, you have
permission to link or combine any covered work with a work licensed
under version 3 of the GNU General Public License into a single
combined work, and to convey the resulting work.  The terms of this
License will continue to apply to the part which is the covered work,
but the work with which it is combined will remain governed by version
3 of the GNU General Public License.

  14. Revised Versions of this License.

  The Free Software Foundation may publish revised and/or new versions of
the GNU Affero General Public License from time to time.  Such new versions
will be similar in spirit to the present version, but may differ in detail to
address new problems or concerns.

  Each version is given a distinguishing version number.  If the
Program specifies that a certain numbered version of the GNU Affero General
Public License ""or any later version"" applies to it, you have the
option of following the terms and conditions either of that numbered
version or of any later version published by the Free Software
Foundation.  If the Program does not specify a version number of the
GNU Affero General Public License, you may choose any version ever published
by the Free Software Foundation.

  If the Program specifies that a proxy can decide which future
versions of the GNU Affero General Public License can be used, that proxy's
public statement of acceptance of a version permanently authorizes you
to choose that version for the Program.

  Later license versions may give you additional or different
permissions.  However, no additional obligations are imposed on any
author or copyright holder as a result of your choosing to follow a
later version.

  15. Disclaimer of Warranty.

  THERE IS NO WARRANTY FOR THE PROGRAM, TO THE EXTENT PERMITTED BY
APPLICABLE LAW.  EXCEPT WHEN OTHERWISE STATED IN WRITING THE COPYRIGHT
HOLDERS AND/OR OTHER PARTIES PROVIDE THE PROGRAM ""AS IS"" WITHOUT WARRANTY
OF ANY KIND, EITHER EXPRESSED OR IMPLIED, INCLUDING, BUT NOT LIMITED TO,
THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
PURPOSE.  THE ENTIRE RISK AS TO THE QUALITY AND PERFORMANCE OF THE PROGRAM
IS WITH YOU.  SHOULD THE PROGRAM PROVE DEFECTIVE, YOU ASSUME THE COST OF
ALL NECESSARY SERVICING, REPAIR OR CORRECTION.

  16. Limitation of Liability.

  IN NO EVENT UNLESS REQUIRED BY APPLICABLE LAW OR AGREED TO IN WRITING
WILL ANY COPYRIGHT HOLDER, OR ANY OTHER PARTY WHO MODIFIES AND/OR CONVEYS
THE PROGRAM AS PERMITTED ABOVE, BE LIABLE TO YOU FOR DAMAGES, INCLUDING ANY
GENERAL, SPECIAL, INCIDENTAL OR CONSEQUENTIAL DAMAGES ARISING OUT OF THE
USE OR INABILITY TO USE THE PROGRAM (INCLUDING BUT NOT LIMITED TO LOSS OF
DATA OR DATA BEING RENDERED INACCURATE OR LOSSES SUSTAINED BY YOU OR THIRD
PARTIES OR A FAILURE OF THE PROGRAM TO OPERATE WITH ANY OTHER PROGRAMS),
EVEN IF SUCH HOLDER OR OTHER PARTY HAS BEEN ADVISED OF THE POSSIBILITY OF
SUCH DAMAGES.

  17. Interpretation of Sections 15 and 16.

  If the disclaimer of warranty and limitation of liability provided
above cannot be given local legal effect according to their terms,
reviewing courts shall apply local law that most closely approximates
an absolute waiver of all civil liability in connection with the
Program, unless a warranty or assumption of liability accompanies a
copy of the Program in return for a fee.

                     END OF TERMS AND CONDITIONS

            How to Apply These Terms to Your New Programs

  If you develop a new program, and you want it to be of the greatest
possible use to the public, the best way to achieve this is to make it
free software which everyone can redistribute and change under these terms.

  To do so, attach the following notices to the program.  It is safest
to attach them to the start of each source file to most effectively
state the exclusion of warranty; and each file should have at least
the ""copyright"" line and a pointer to where the full notice is found.

    <one line to give the program's name and a brief idea of what it does.>
    Copyright (C) <year>  <name of author>

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU Affero General Public License as published
    by the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU Affero General Public License for more details.

    You should have received a copy of the GNU Affero General Public License
    along with this program.  If not, see <https://www.gnu.org/licenses/>.

Also add information on how to contact you by electronic and paper mail.

  If your software can interact with users remotely through a computer
network, you should also make sure that it provides a way for users to
get its source.  For example, if your program is a web application, its
interface could display a ""Source"" link that leads users to an archive
of the code.  There are many ways you could offer source, and different
solutions will be better for different programs; see section 13 for the
specific requirements.

  You should also get your employer (if you work as a programmer) or school,
if any, to sign a ""copyright disclaimer"" for the program, if necessary.
For more information on this, and how to apply and follow the GNU AGPL, see
<https://www.gnu.org/licenses/>.";
        private const string News = @"NEW IN v1.2.1
-------------
- Flat Sorter: a new tab that sorts a folder of flats by date and filter.
  It tells one autorun from the next, and gives each its own ""Run"" folder.
- Drop darks, flats and biases: drag folders or files onto a row on the
  New Session Sorter tab. Every folder inside is searched, and you see how
  many files were found.
- Keep one original set of flats: when raw flats are set aside, one copy
  stays for the targets that share them. This is on to begin with.
- Filter IDs: choose your filter from a dropdown and its AstroBin ID is
  filled in. If it is not in the list, paste the address of its AstroBin
  page, and AstroTidy remembers it.


CHANGED IN v1.2.1
-----------------
- Same folders as AstroPull: flats are now sorted by filter and night,
  such as Flats\H\Night_1, with the same night number as the lights.
  Flats taken before noon count as the night before. Flats that are
  already sorted stay where they are until you use Review & Organize.


FIXED IN v1.2.1
---------------
- The New Session Sorter always uses the folder a target already has. It
  no longer makes a second one inside it.
- If there already is a second one, everything in it is moved to where it
  belongs, and the extra folder is removed.
- Folders that a sort has emptied are removed. Undo brings them back.
- Empty Night folders no longer use up night numbers.
- The lights box shows how many files were found in your folders.
- Night numbers no longer clash when a Night folder is missing.


FROM v1.2.0
-----------
This version is about keeping your files safe. You now see every change before it happens, and you can undo it later.


NEW
---
- Review window: lists every file, where it goes and why. Nothing happens until you click Make These Changes, and you can uncheck any file.
- Undo now works after you close AstroTidy. The last 30 jobs on each tab are remembered.
- Scan for Obstructions: a separate button that checks one target folder for frames with clouds, or with something blocking the view. You review the list first. The frames then go to an ""_Obstructed"" folder inside the target folder. Scan & Audit is not slowed down by it.
- Blink & Grade: shows your light frames one after another, stretched, and gives each one a score from 0 to 100 with the reasons. It measures star size (FWHM), roundness, clouds and sky brightness, and finds satellite and airplane trails. Check the frames to discard, then move them to a ""_Rejected"" folder in the object folder or to a folder you choose.
- Review Bad Frames: shows the frames that were set aside, one at a time and stretched. Press Space to switch between keep and discard. Kept frames go back into Frames, and discarded ones go to the Recycle Bin.
- Damaged image check: finds images that are cut off or scrambled (these show up as ghost images in a stack).
- Exposure time per filter for each target, such as ""Ha 4.2 h, OIII 1.5 h"".
- Red night mode for all windows and tooltips and the user guide, with an option to turn the whole screen red.
- Review Removed Files: opens after a clean-up and lists every file that was set aside, with a preview, why it was moved and where it came from. Check the ones you don't need to send them to the Recycle Bin, or put files back. It always asks if you are sure first.
- Dark flats are recognized and sorted into their own folder.
- More tooltips, and an updated user guide.
- License agreement and What's New windows on first launch. Both can be opened again from the user guide.


FIXED
-----
- Two different files with the same name no longer overwrite each other. The second one gets a new name.
- Raw .xisf images from N.I.N.A. and finished PixInsight images are no longer sent to the Recycle Bin.
- Dry run no longer changes anything. Before, it could move PixInsight projects and delete empty folders.
- Files that could not be moved are now listed with the reason. Before, some failures were not shown.
- Targets with words like ""Dark"" in their name, such as the Dark Shark Nebula, are no longer sorted as dark frames.
- Gain is now read correctly from ASIAIR images.
- Night numbers continue from the nights already in a project instead of starting again at Night_1.
- Light frames no longer end up in two separate folders. All frames now go under ""Frames"" in every layout.
- Bias frames go to the correct folder in Siril projects.
- The Siril script no longer debayers images from mono cameras.
- Large jobs no longer use temporary space on your C: drive.


CHANGED
-------
- Files are set aside in a folder called ""_AstroTidy Removed"" inside your archive folder. They stay there, and still use space, until you clear them.
- Duplicates are set aside only when they are identical, byte for byte.
- Raw calibration files are set aside only when a master really matches:
    - Flats: filter, camera angle and date
    - Darks: exposure, gain and temperature
    - Bias: gain and temperature If something can't be checked, AstroTidy asks you to decide.
- PixInsight working files (.xisf) are set aside only if you check a box, and only when the raw image they came from is still there.
- Siril layout: lights, darks, flats, biases, masters, process and the script are now inside ""Frames"". Set Siril's working folder to the Frames folder.
- Building a new version keeps your previous version as a backup.


KNOWN LIMITS
------------
- Siril projects put all filters in one ""lights"" folder. For mono cameras, sort and stack one filter at a time.
- Undo can't bring back files after you send them to the Recycle Bin.
- Scan for Obstructions needs at least 5 frames of the same target, filter and exposure. It can't judge frames when all of them are equally cloudy.";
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
        public bool HideRemovedReview { get; set; } public string AcceptedTerms { get; set; } public string NewsSeen { get; set; } public bool CleanXisf { get; set; } public bool DeepCheckNew { get; set; } public bool DeepCheckArchive { get; set; } public bool NightWholeScreen { get; set; }
        public string DefaultBase { get; set; }
        public string ArchiveRoot { get; set; }
        public double RotationTolerance { get; set; } public double DarkTempTol { get; set; }
        public int DateWindowDays { get; set; }
        public int GroupingModeIndex { get; set; }
        public bool FlattenPI { get; set; }
        public bool PruneEmptyFolders { get; set; }
        public bool EnableGlobalDelete { get; set; } public bool ExportAstroBinCsv { get; set; } public Dictionary<string, string> AstroBinFilterIds { get; set; } public Dictionary<string, string> AstroBinMyFilters { get; set; }
        public string IgnoreFolders { get; set; }
        public string FlatSource { get; set; } public string FlatDest { get; set; } public int FlatLayout { get; set; } public bool FlatSeparateRuns { get; set; } public int FlatPauseMinutes { get; set; } public bool FlatSubfolders { get; set; } public bool FlatCopy { get; set; } public bool FlatDryRun { get; set; }
        public bool KeepOneFlatSet { get; set; } public int KeepFlatsWhere { get; set; }

        public AppSettings()
        {
            CopyLights = false; Recurse = true; CopyDarksList = new List<bool> { true };
            FlatSeparateRuns = true; FlatPauseMinutes = 30; FlatSubfolders = true; KeepOneFlatSet = true;
            CopyFlats = true; CopyBiases = true; AutoMatchCal = true; DryRun = false; DeepCheckNew = true;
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
        public string MasterSoftware { get; set; } public double? SensorTemp { get; set; } public int? Gain { get; set; } public int Binning { get; set; } public string Creator { get; set; } public int Combined { get; set; } public bool IsColor { get; set; } public string Camera { get; set; }
    }

    public class ScannedFileItem
    {
        public string FullPath { get; set; }
        public long SizeBytes { get; set; }
        public AstroMetadata Meta { get; set; }
        public string Category { get; set; }
        public bool IsDuplicate { get; set; }
        public string TwinPath { get; set; }
        public string Problem { get; set; }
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
        public string ExposureSummary { get; set; }
        public string ProblemSummary { get; set; }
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
        public Label CountLabel { get; set; } public TextBox Box { get; set; }
        public CheckBox CopyCheckBox { get; set; }
        public Button RemoveButton { get; set; }
        public string[] Files { get; set; }
        public DarkSetRow() { Files = new string[0]; }
    }

    // ==================== Flat runs ====================
    // One flat frame, and the autorun it belongs to
    public class FlatShot
    {
        public ScannedFileItem File; public DateTime? Time; public bool HasClock; public int? Number;
        public string TwinPath; public FlatRun Run;
        public string Filter { get { return MainForm.FilterKey(File.Meta.Filter); } }
    }

    public class FlatRun
    {
        public List<FlatShot> Shots = new List<FlatShot>(); public DateTime? Day, Start; public int Number; // 0 = the time is not known
        public string DayName { get { return Day.HasValue ? Day.Value.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) : "No date"; } }
        public string RunName { get { return Number > 0 ? "Run " + Number : "Run unknown"; } }
    }

    // Tells one autorun from the next by the time each flat was taken, its frame number and its filter
    public static class FlatSets
    {
        public const string SharedName = "_Shared Flats";

        // The same picture has the same time, size and filter. Files are still compared byte by byte before one counts as a copy.
        public static string Key(ScannedFileItem f)
        {
            return (f.Meta.DateObs.HasValue ? f.Meta.DateObs.Value.ToUniversalTime().Ticks.ToString() : Path.GetFileName(f.FullPath).ToLowerInvariant()) + "|" + f.SizeBytes + "|" + MainForm.FilterKey(f.Meta.Filter);
        }

        public static string Folder(FlatRun run, string filter, bool filterFirst, bool separate)
        {
            string day = separate && run.Day.HasValue ? Path.Combine(run.DayName, run.RunName) : run.DayName;
            return filterFirst ? Path.Combine(filter, day) : Path.Combine(day, filter);
        }

        private static FlatShot Shot(ScannedFileItem f)
        {
            string name = Path.GetFileNameWithoutExtension(f.FullPath); var s = new FlatShot { File = f, Time = f.Meta.DateObs, HasClock = f.Meta.DateObs.HasValue };
            var num = Regex.Match(name, @"_(\d{3,5})(?:_\d{1,2})?$"); if (num.Success) s.Number = int.Parse(num.Groups[1].Value);
            // Without a date in the header only the day is known, unless the file name also holds the time
            if (s.HasClock && s.Time.Value.TimeOfDay == TimeSpan.FromHours(20))
            {
                var m = Regex.Match(name, @"(20\d{6})[-_T](\d{6})(?!\d)"); DateTime t;
                if (m.Success && DateTime.TryParseExact(m.Groups[1].Value + m.Groups[2].Value, "yyyyMMddHHmmss", CultureInfo.InvariantCulture, DateTimeStyles.None, out t)) s.Time = t; else s.HasClock = false;
            }
            return s;
        }

        public static List<FlatRun> Split(IEnumerable<ScannedFileItem> flats, double pauseMinutes, string placedRoot)
        {
            var runs = new List<FlatRun>(); var shots = flats.Select(f => Shot(f)).ToList();
            // An exact copy joins the run of the first one, so it is not mistaken for a new run
            foreach (var g in shots.GroupBy(s => Key(s.File)).Where(g => g.Count() > 1))
            {
                var firsts = new List<FlatShot>();
                foreach (var s in g.OrderBy(x => Placed(x.File.FullPath, placedRoot, null) > 0 ? 0 : 1).ThenBy(x => x.File.FullPath.Length).ThenBy(x => x.File.FullPath, StringComparer.OrdinalIgnoreCase))
                {
                    var twin = firsts.FirstOrDefault(x => Same(x.File.FullPath, s.File.FullPath));
                    if (twin != null) s.TwinPath = twin.File.FullPath; else firsts.Add(s);
                }
            }
            foreach (var cam in shots.Where(s => s.HasClock && s.TwinPath == null).GroupBy(s => (s.File.Meta.Camera ?? "").ToUpperInvariant()))
            {
                FlatRun run = null; FlatShot prev = null; var last = new Dictionary<string, FlatShot>(); var block = new Dictionary<string, int>();
                foreach (var s in cam.OrderBy(x => x.Time.Value).ThenBy(x => x.Number ?? 0).ThenBy(x => x.File.FullPath, StringComparer.OrdinalIgnoreCase))
                {
                    if (run == null || StartsNewRun(prev, s, last, block, pauseMinutes))
                    {
                        run = new FlatRun { Day = s.Time.Value.Date, Start = s.Time }; runs.Add(run); last.Clear(); block.Clear(); prev = null;
                    }
                    block[s.Filter] = prev != null && prev.Filter == s.Filter ? block[s.Filter] + 1 : 1;
                    last[s.Filter] = s; prev = s; s.Run = run; run.Shots.Add(s);
                }
            }
            foreach (var g in shots.Where(s => !s.HasClock && s.TwinPath == null).GroupBy(s => s.Time.HasValue ? (DateTime?)s.Time.Value.Date : null))
            {
                var run = new FlatRun { Day = g.Key }; foreach (var s in g) { s.Run = run; run.Shots.Add(s); } runs.Add(run);
            }
            foreach (var s in shots.Where(x => x.TwinPath != null)) { s.Run = shots.First(x => x.File.FullPath == s.TwinPath).Run; s.Run.Shots.Add(s); }

            // Runs that are already sorted keep their number, and new ones continue from there
            foreach (var day in runs.Where(r => r.Start.HasValue).GroupBy(r => r.Day))
            {
                var used = new HashSet<int>(); var list = day.OrderBy(r => r.Start).ToList();
                foreach (var r in list)
                {
                    int n = r.Shots.Select(s => Placed(s.File.FullPath, placedRoot, r.DayName)).Where(x => x > 0).GroupBy(x => x).OrderByDescending(x => x.Count()).Select(x => x.Key).FirstOrDefault();
                    if (n > 0 && used.Add(n)) r.Number = n;
                }
                int next = used.Count == 0 ? 1 : used.Max() + 1;
                foreach (var r in list.Where(x => x.Number == 0)) r.Number = next++;
            }
            return runs.OrderBy(r => r.Day ?? DateTime.MaxValue).ThenBy(r => r.Number).ToList();
        }

        private static bool StartsNewRun(FlatShot prev, FlatShot s, Dictionary<string, FlatShot> last, Dictionary<string, int> block, double pause)
        {
            if ((s.Time.Value - prev.Time.Value).TotalMinutes > pause) return true;
            if (s.File.Meta.RotationAngle.HasValue && prev.File.Meta.RotationAngle.HasValue && MainForm.AngularDiff(s.File.Meta.RotationAngle.Value, prev.File.Meta.RotationAngle.Value) > 1.0) return true;
            FlatShot before; if (!last.TryGetValue(s.Filter, out before)) return false;
            bool cameBack = prev.Filter != s.Filter && block[s.Filter] > 1;
            if (s.Number.HasValue && before.Number.HasValue) return s.Number.Value <= before.Number.Value || (cameBack && s.Number.Value != before.Number.Value + 1);
            return cameBack;
        }

        // The run number of a file that is already in a sorted folder, or 0
        private static int Placed(string path, string root, string day)
        {
            if (string.IsNullOrEmpty(root)) return 0;
            string p = Path.GetFullPath(path).Replace('/', '\\'), r = Path.GetFullPath(root).Replace('/', '\\').TrimEnd('\\') + "\\";
            if (!p.StartsWith(r, StringComparison.OrdinalIgnoreCase)) return 0;
            var m = Regex.Match("\\" + p.Substring(r.Length), @"\\(20\d\d-\d\d-\d\d)\\Run (\d{1,4})\\", RegexOptions.IgnoreCase);
            return m.Success && (day == null || m.Groups[1].Value == day) ? int.Parse(m.Groups[2].Value) : 0;
        }

        public static bool Same(string a, string b) { try { return SafeFiles.SameContent(a, b); } catch { return false; } }
    }

    // One line in the list on the Flat Sorter tab
    public class FlatSetRow
    {
        public string Day { get; set; } public string Run { get; set; } public string Filter { get; set; } public int Frames { get; set; }
        public string Exposure { get; set; } public string Gain { get; set; } public string Angle { get; set; } public string Taken { get; set; } public string Folder { get; set; } public string Note { get; set; }
    }

    public class MainForm : Form
    {
    private const string CurrentAppVersion = "1.2.1";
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

        // ---------- Night mode ----------
        private readonly Dictionary<Control, object[]> _day = new Dictionary<Control, object[]>();
        private readonly HashSet<Control> _framed = new HashSet<Control>();
        public readonly Dictionary<Form, NightTip> Tips = new Dictionary<Form, NightTip>();

        private void ApplyTheme()
        {
            Night.On = _darkMode; Night.SystemParts();
            if (btnDarkMode != null) btnDarkMode.Text = _darkMode ? "Day Mode" : "Night Mode";
            var open = new List<Form>(); foreach (Form f in Application.OpenForms) open.Add(f); if (!open.Contains(this)) open.Add(this);
            foreach (Form f in open) { ThemeWindow(f); f.Invalidate(true); }
            Night.WholeScreen = chkNightScreen != null && chkNightScreen.Checked; Night.Refresh();
            if (btnRun != null && !_darkMode) UpdateRunButtonAppearance();
            RefreshArrowButtons(); if (_pbNewHelp != null) { _pbNewHelp.Invalidate(); _pbArchHelp.Invalidate(); _pbFlatHelp.Invalidate(); }
            if (_guideForm != null && !_guideForm.IsDisposed) LoadGuide(null);
        }

        private void ThemeWindow(Form f)
        {
            Night.TitleBar(f);
            ThemeOne(f); ThemeTree(f);
        }

        public void PrepareWindow(Form f)
        {
            var tip = new NightTip(); string label = "";
            foreach (Control c in f.Controls.Cast<Control>().ToList())
            {
                var lb = c as Label; if (lb != null) { if (!lb.Text.Contains("&&")) lb.UseMnemonic = false; label = c.Text; }
                string t = _toolTip != null ? _toolTip.GetToolTip(c) : ""; if (string.IsNullOrEmpty(t)) t = DialogTip(c is Label || c is ButtonBase ? c.Text : label);
                if (!string.IsNullOrEmpty(t)) tip.Set(c, t);
            }
            Tips[f] = tip; f.Disposed += (s, e) => { Tips.Remove(f); tip.Dispose(); };
            f.Shown += (s, e) => { if (Night.On) foreach (Control c in f.Controls) { var tb = c as TextBox; if (tb != null) { tb.SelectionStart = 0; tb.SelectionLength = 0; } } };
            ThemeWindow(f);
            foreach (Control c in f.Controls) { var nc = c as NightCover; if (nc != null) tip.SetToolTip(nc, tip.GetToolTip(nc.Target)); }
        }

        private static string DialogTip(string text)
        {
            foreach (string raw in DialogTipText.Split('\n')) { string l = raw.Trim('\r'); int a = l.IndexOf('|'); if (a > 0 && (text ?? "").Replace("&&", "&").StartsWith(l.Substring(0, a), StringComparison.Ordinal)) return l.Substring(a + 1); }
            return null;
        }

        private void ThemeTree(Control parent)
        {
            foreach (Control c in parent.Controls.Cast<Control>().ToList())
            {
                if (c is NightCover || c is WebBrowser || "_nightArrows".Equals(c.Tag)) continue;
                ThemeOne(c);
                if (c.HasChildren && !(c is ComboBox) && !(c is NumericUpDown) && !(c is DataGridView)) ThemeTree(c);
            }
        }

        // The control's own color, or Empty when it simply follows its parent, so day mode restores exactly what was there
        private static Color Own(Control c, string name)
        {
            bool back = name == "BackColor"; Color v = back ? c.BackColor : c.ForeColor;
            return c.Parent != null && v == (back ? c.Parent.BackColor : c.Parent.ForeColor) ? Color.Empty : v;
        }

        private void ThemeOne(Control c)
        {
            bool dark = _darkMode; object[] o;
            if (!dark && !_day.ContainsKey(c)) return;
            if (dark && !_day.ContainsKey(c))
            {
                var b0 = c as Button; var t0 = c as TextBox; var n0 = c as NumericUpDown; var cb0 = c as ComboBox; var bb0 = c as ButtonBase;
                _day[c] = new object[] { Own(c, "BackColor"), Own(c, "ForeColor"), bb0 != null ? (object)bb0.FlatStyle : cb0 != null ? (object)cb0.FlatStyle : t0 != null ? (object)t0.BorderStyle : n0 != null ? (object)n0.BorderStyle : null, bb0 != null && bb0.UseVisualStyleBackColor, c.Height, c is TabPage && ((TabPage)c).UseVisualStyleBackColor };
                c.Disposed += (s, e) => { _day.Remove(c); _framed.Remove(c); };
            }
            o = _day[c];
            c.ForeColor = dark ? Night.Text : (Color)o[1];
            if (c is Form) { c.BackColor = dark ? Night.Back : (Color)o[0]; Frame(c, false); }
            else if (c is TabPage) { c.BackColor = dark ? Night.Box : (Color)o[0]; if (!dark) ((TabPage)c).UseVisualStyleBackColor = (bool)o[5]; Frame(c, false); }
            else if (c is GroupBox) { c.BackColor = dark ? Night.Box : (Color)o[0]; c.Paint -= NightGroupPaint; if (dark) c.Paint += NightGroupPaint; }
            else if (c is DataGridView) ThemeGrid((DataGridView)c, dark);
            else if (c is TextBox)
            {
                var t = (TextBox)c; t.BackColor = dark ? Night.Input : (Color)o[0]; if (dark && !t.Multiline) t.AutoSize = false; t.BorderStyle = dark ? BorderStyle.None : (BorderStyle)o[2];
                if (!t.Multiline) { if (dark) t.Height = (int)o[4]; else t.AutoSize = true; Cover(t); } else Night.ScrollBars(t); Frame(t, true);
            }
            else if (c is ComboBox)
            {
                var cb = (ComboBox)c; cb.BackColor = dark ? Night.Input : (Color)o[0]; cb.FlatStyle = dark ? FlatStyle.Flat : (FlatStyle)o[2]; cb.DrawItem -= NightComboDraw; cb.DrawMode = dark ? DrawMode.OwnerDrawFixed : DrawMode.Normal; if (dark) cb.DrawItem += NightComboDraw; Cover(cb);
            }
            else if (c is NumericUpDown)
            {
                var n = (NumericUpDown)c; n.BackColor = dark ? Night.Input : (Color)o[0]; n.BorderStyle = dark ? BorderStyle.None : (BorderStyle)o[2]; Frame(n, true); if (n.Controls.Count > 0) n.Controls[0].Visible = !dark; Arrows(n);
            }
            else if (c is Button)
            {
                var b = (Button)c; b.BackColor = dark ? (b == btnRun || b == btnScanArchive || b == btnExecuteArchive || b == btnFlatRun || ((Color)o[0]).B > 180 && ((Color)o[0]).R < 40 ? Color.FromArgb(100, 22, 22) : Night.Button) : (Color)o[0]; b.FlatStyle = dark ? FlatStyle.Flat : (FlatStyle)o[2]; if (!dark && (bool)o[3]) b.UseVisualStyleBackColor = true;
                if (!dark) { b.FlatAppearance.BorderColor = Color.Empty; b.FlatAppearance.MouseOverBackColor = Color.Empty; b.FlatAppearance.MouseDownBackColor = Color.Empty; }
                if (dark) { b.FlatAppearance.BorderColor = Night.Line; b.FlatAppearance.MouseOverBackColor = Night.Hot; b.FlatAppearance.MouseDownBackColor = Color.FromArgb(96, 24, 24); }
                b.Paint -= NightButtonPaint; if (dark) b.Paint += NightButtonPaint;
            }
            else if (c is CheckBox || c is RadioButton)
            {
                var b = (ButtonBase)c; b.FlatStyle = dark ? FlatStyle.Flat : (FlatStyle)o[2]; c.BackColor = dark ? (c.Parent is DataGridView ? Night.Button : c.Parent.BackColor) : (Color)o[0]; if (!dark && (bool)o[3]) b.UseVisualStyleBackColor = true; c.Paint -= NightCheckPaint; if (dark) c.Paint += NightCheckPaint;
            }
            else if (c is Label) { var bc = (Color)o[0]; bool panel = c == lblQueueSummary || c == lblStorageSummary || c == lblFlatSummary; c.BackColor = dark ? (panel ? Color.FromArgb(38, 10, 10) : Color.Transparent) : bc; }
            else if (c is PictureBox) { }
            else c.BackColor = dark ? Night.Back : (Color)o[0];
        }

        private void Frame(Control c, bool framed)
        {
            if (framed) _framed.Add(c);
            Control p = framed ? c.Parent : c;
            if (p != null && !(p is GroupBox)) { p.Paint -= NightFrames; if (_darkMode) p.Paint += NightFrames; }
        }
        private void NightFrames(object s, PaintEventArgs e)
        {
            if (!_darkMode) return;
            using (var pen = new Pen(Night.Line)) foreach (Control c in ((Control)s).Controls) if (c.Visible && _framed.Contains(c)) e.Graphics.DrawRectangle(pen, c.Left - 1, c.Top - 1, c.Width + 1, c.Height + 1);
        }
        private void NightGroupPaint(object s, PaintEventArgs e)
        {
            var g = (GroupBox)s; e.Graphics.Clear(g.BackColor); string t = g.Text.Replace("&&", "&"); Size sz = TextRenderer.MeasureText(t, g.Font);
            using (var pen = new Pen(Night.Line)) e.Graphics.DrawRectangle(pen, 0, sz.Height / 2, g.Width - 1, g.Height - sz.Height / 2 - 1);
            using (var br = new SolidBrush(g.BackColor)) e.Graphics.FillRectangle(br, 8, 0, sz.Width + 4, sz.Height);
            TextRenderer.DrawText(e.Graphics, t, g.Font, new Point(10, 0), Night.Text, TextFormatFlags.NoPrefix); NightFrames(s, e);
        }
        private void NightButtonPaint(object s, PaintEventArgs e)
        {
            var b = (Button)s; if (b.Enabled) return;
            using (var br = new SolidBrush(Color.FromArgb(26, 8, 8))) e.Graphics.FillRectangle(br, b.ClientRectangle);
            using (var p = new Pen(Color.FromArgb(70, 20, 20))) e.Graphics.DrawRectangle(p, 0, 0, b.Width - 1, b.Height - 1);
            TextRenderer.DrawText(e.Graphics, b.Text.Replace("&&", "&"), b.Font, b.ClientRectangle, Night.Dim, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }
        private void NightCheckPaint(object s, PaintEventArgs e)
        {
            var c = (Control)s; Color fg = c.Enabled ? Night.Text : Night.Dim; e.Graphics.Clear(c.BackColor); var cb = c as CheckBox; var rb = c as RadioButton; var box = new Rectangle(1, (c.Height - 13) / 2, 12, 12);
            using (var b = new SolidBrush(Night.Input)) using (var p = new Pen(fg))
            {
                if (cb != null) { e.Graphics.FillRectangle(b, box); e.Graphics.DrawRectangle(p, box); if (cb.Checked) NightTick(e.Graphics, box); }
                else { e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias; e.Graphics.FillEllipse(b, box); e.Graphics.DrawEllipse(p, box); if (rb.Checked) using (var d = new SolidBrush(Night.Bright)) e.Graphics.FillEllipse(d, box.X + 3, box.Y + 3, 6, 6); }
            }
            TextRenderer.DrawText(e.Graphics, c.Text.Replace("&&", "&"), c.Font, new Point(17, (c.Height - c.Font.Height) / 2), fg, TextFormatFlags.NoPrefix);
        }
        private static void NightTick(Graphics g, Rectangle b) { using (var p = new Pen(Night.Bright, 2f)) { g.DrawLine(p, b.X + 3, b.Y + 6, b.X + 5, b.Y + 9); g.DrawLine(p, b.X + 5, b.Y + 9, b.X + 10, b.Y + 3); } }
        private void NightComboDraw(object s, DrawItemEventArgs e)
        {
            var cb = (ComboBox)s; using (var b = new SolidBrush((e.State & DrawItemState.Selected) != 0 ? Night.Hot : Night.Input)) e.Graphics.FillRectangle(b, e.Bounds);
            if (e.Index >= 0) TextRenderer.DrawText(e.Graphics, cb.GetItemText(cb.Items[e.Index]), cb.Font, new Rectangle(e.Bounds.X + 2, e.Bounds.Y, e.Bounds.Width - 4, e.Bounds.Height), Night.Text, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }
        private void Arrows(NumericUpDown n)
        {
            Label l = n.Parent.Controls.OfType<Label>().FirstOrDefault(x => "_nightArrows".Equals(x.Tag) && x.Name == n.GetHashCode().ToString());
            if (l == null)
            {
                if (!_darkMode) return;
                l = new Label { Tag = "_nightArrows", Name = n.GetHashCode().ToString(), BackColor = Night.Button };
                Label k = l;
                k.Paint += (s, e) => { Night.Arrow(e.Graphics, new Rectangle(0, 0, k.Width, k.Height / 2), Night.Text, true); Night.Arrow(e.Graphics, new Rectangle(0, k.Height / 2, k.Width, k.Height / 2), Night.Text, false); };
                k.MouseDown += (s, e) => { if (!n.Enabled) return; n.Focus(); if (e.Y < k.Height / 2) n.UpButton(); else n.DownButton(); };
                n.LocationChanged += (s, e) => PlaceArrows(k, n); n.SizeChanged += (s, e) => PlaceArrows(k, n);
                n.Parent.Controls.Add(k);
            }
            l.Visible = _darkMode; PlaceArrows(l, n); l.BringToFront();
        }
        private static void PlaceArrows(Label l, NumericUpDown n) { l.Bounds = new Rectangle(n.Right - 17, n.Top, 17, n.Height); }
        private void Cover(Control target)
        {
            var cover = target.Parent.Controls.OfType<NightCover>().FirstOrDefault(x => x.Target == target);
            if (cover == null)
            {
                if (!_darkMode) return;
                cover = new NightCover(target); target.Parent.Controls.Add(cover);
                string t = _toolTip != null ? _toolTip.GetToolTip(target) : ""; if (!string.IsNullOrEmpty(t)) _toolTip.SetToolTip(cover, t);
            }
            cover.Place(); cover.Visible = _darkMode && (target is ComboBox || !target.Enabled); if (cover.Visible) cover.BringToFront();
        }

        private void ThemeGrid(DataGridView g, bool dark)
        {
            g.EnableHeadersVisualStyles = !dark; g.BackgroundColor = dark ? Night.Back : Color.White; g.GridColor = dark ? Color.FromArgb(60, 16, 16) : SystemColors.ControlDark; g.BorderStyle = dark ? BorderStyle.None : BorderStyle.FixedSingle; Frame(g, true);
            g.ColumnHeadersBorderStyle = dark ? DataGridViewHeaderBorderStyle.Single : DataGridViewHeaderBorderStyle.Raised;
            var h = g.ColumnHeadersDefaultCellStyle; h.BackColor = dark ? Night.Button : SystemColors.Control; h.ForeColor = dark ? Night.Text : SystemColors.WindowText; h.SelectionBackColor = dark ? Night.Button : SystemColors.Highlight; h.SelectionForeColor = dark ? Night.Text : SystemColors.HighlightText;
            var d = g.DefaultCellStyle; d.BackColor = dark ? Night.Input : SystemColors.Window; d.ForeColor = dark ? Night.Text : SystemColors.ControlText; d.SelectionBackColor = dark ? Night.Hot : SystemColors.Highlight; d.SelectionForeColor = dark ? Night.Bright : SystemColors.HighlightText;
            g.CellPainting -= NightGridCell; if (dark) g.CellPainting += NightGridCell;
            foreach (Control c in g.Controls) if (c is ScrollBar) Night.ScrollBars(c); else if (c is CheckBox) ThemeOne(c);
        }
        private void NightGridCell(object s, DataGridViewCellPaintingEventArgs e)
        {
            var g = (DataGridView)s; if (e.RowIndex < 0 || e.ColumnIndex < 0 || !(g.Columns[e.ColumnIndex] is DataGridViewCheckBoxColumn)) return;
            bool sel = (e.State & DataGridViewElementStates.Selected) != 0;
            using (var b = new SolidBrush(sel ? Night.Hot : e.CellStyle.BackColor)) e.Graphics.FillRectangle(b, e.CellBounds);
            using (var p = new Pen(g.GridColor)) { e.Graphics.DrawLine(p, e.CellBounds.Left, e.CellBounds.Bottom - 1, e.CellBounds.Right, e.CellBounds.Bottom - 1); e.Graphics.DrawLine(p, e.CellBounds.Right - 1, e.CellBounds.Top, e.CellBounds.Right - 1, e.CellBounds.Bottom); }
            var box = new Rectangle(e.CellBounds.X + (e.CellBounds.Width - 13) / 2, e.CellBounds.Y + (e.CellBounds.Height - 13) / 2, 12, 12);
            using (var p = new Pen(Night.Text)) e.Graphics.DrawRectangle(p, box); if (e.FormattedValue is bool && (bool)e.FormattedValue) NightTick(e.Graphics, box);
            e.Handled = true;
        }
        private CheckBox chkNightScreen;

        private const string DialogTipText = @"P: play|Keyboard shortcuts for this window.
Check frames that score|Type a score, then click Check to mark every shown frame below it.
Uncheck All|Takes the mark off every shown frame.
Play|Shows the frames in the list one after another. Shortcut: P.
Images per second|How fast the frames change.
Mark trails|Draws dashed lines beside satellite and airplane trails. Shortcut: T.
Move the discarded|Choose where the checked frames go. Nothing is deleted.
A ""_Rejected""|Moves them to a _Rejected folder directly inside the object folder, sorted by filter.
This folder:|Moves them to a folder that you choose.
Browse...|Chooses the folder for the discarded frames.
Execute:|Asks if you are sure, then moves the checked frames.
These files were|Select a line to see the image, the reason and the original folder. Space checks or unchecks the selected lines.
Check All Shown|Checks every file in the list. Files hidden by Show or Search are not changed.
Uncheck All Shown|Unchecks every file in the list.
Open this window after|Opens this window by itself when a clean-up or a scan has set files aside. You can always open it with the Review Removed Files button.
Put Checked Back|Moves the checked files back to the folder they came from. Undo can reverse it.
Send Checked to|Asks if you are sure, then moves the checked files to the Windows Recycle Bin.
Showing |How many files are listed and how many are checked.
Space: switch|Keyboard shortcuts for this window.
Previous|Shows the previous frame. Shortcut: Left arrow.
Next|Shows the next frame. Shortcut: Right arrow.
Keep (K)|Marks this frame to keep and goes to the next one. Frames that were set aside go back into Frames.
Discard (D)|Marks this frame for the Recycle Bin and goes to the next one.
No Choice (U)|Takes the mark off. The frame stays where it is.
Stretch:|Changes how strongly faint detail is brightened: STF, STF+ or STF++. Shortcut: S.
Zoom:|Switches between the whole image and full size. At full size, drag to look around. Shortcut: Z.
Keep All|Marks every frame in the list to keep.
Discard All|Marks every frame in the list for the Recycle Bin.
Other Folder...|Looks through the frames in another folder.
Apply My Choices...|Moves kept frames back and sends discarded ones to the Recycle Bin. It asks first.
I have read|Check this box to be able to continue.
I Accept|Accepts the license and opens AstroTidy.
Decline|Closes AstroTidy.
Got It|Closes this window. You can read it again in the user guide.
Please read these|Scroll down to read everything.
Thank you for|Scroll down to read everything.
Flat Rotation|How far the camera angle may differ between your lights and a master flat. A 180-degree flip counts as the same angle.
Flat Max Date|How many days apart your lights and a master flat may be.
Dark/Bias Sensor|How far the sensor temperature may differ between your lights and a master dark or bias.
Dark Exposure|How far the exposure time of a master dark may differ. 0% means it must be exactly the same.
Show this popup|Opens this window each time you organize with AutoCal on.
Don't show this popup|Skips this window next time. The gear button opens it again.
Apply & Continue|Saves these settings and continues.
Cancel|Closes this window without changing anything.
Close|Closes this window.
OK|Closes this window.
Yes|Answers yes to the question above.
No|Answers no to the question above.
Copy List|Copies the list, so you can paste it somewhere else.
The following files|Files without a filter name in their header or file name.
Map your|Choose your filter from the dropdown and its AstroBin ID is filled in. You can also type an ID, or paste the address of a filter page on AstroBin.
View NoFilter|Lists the files that have no filter name.
Detect from|Reads your archive and fills in the filter names it finds.
Save This List|Saves the lines shown here as a spreadsheet.
Save|Saves these filter IDs.
Show:|Shows only one kind of change.
Search:|Shows only lines that contain this text. It searches names, folders and reasons.
Check All|Checks every line that is shown now.
Uncheck All|Unchecks every line that is shown now. Unchecked files stay where they are.
This is what would happen|Each line is one file or folder. Hover over a line to see its full path.
Nothing has been changed|Each line is one file or folder. Hover over a line to see its full path.
Make These Changes|Carries out every checked line. You can undo it afterwards.
Move |How many files each action covers.
Open Folder|Opens the holding folder, so you can look at the files.
Send to Recycle Bin|Moves the holding folder to the Recycle Bin. AstroTidy's Undo can't bring the files back after that.
Check|Marks every shown frame that scores below this number. Nothing moves until you click Execute.
Measuring|How far the measuring is.
";

        protected override bool ProcessCmdKey(ref Message msg, Keys keyData) {
            if (keyData == Keys.F1) { ShowUserGuide("tab" + (tabMain.SelectedIndex + 1)); return true; }
            if (tabMain.SelectedTab == tabFlats && keyData == (Keys.Control | Keys.Z) && !txtFlatSource.Focused && !txtFlatDest.Focused) { if (btnFlatScan.Enabled && _flatUndoMgr.CanUndo) { Log(txtFlatLog, _flatUndoMgr.Undo()); ForgetFlatScan(); RefreshArrowButtons(); } return true; }
            if (tabMain.SelectedTab != tabFlats && keyData == (Keys.Control | Keys.Z)) { var m = tabMain.SelectedIndex == 0 ? _newUndoMgr : _archUndoMgr; if (m.CanUndo) { Log(tabMain.SelectedIndex == 0 ? txtLog : txtArchiveLog, m.Undo()); RefreshArrowButtons(); } return true; }
            if (tabMain.SelectedTab == tabFlats && keyData == (Keys.Control | Keys.Y) && !txtFlatSource.Focused && !txtFlatDest.Focused) { if (btnFlatScan.Enabled && _flatUndoMgr.CanRedo) { Log(txtFlatLog, _flatUndoMgr.Redo()); ForgetFlatScan(); RefreshArrowButtons(); } return true; }
            if (tabMain.SelectedTab != tabFlats && keyData == (Keys.Control | Keys.Y)) { var m = tabMain.SelectedIndex == 0 ? _newUndoMgr : _archUndoMgr; if (m.CanRedo) { Log(tabMain.SelectedIndex == 0 ? txtLog : txtArchiveLog, m.Redo()); RefreshArrowButtons(); } return true; }
            return base.ProcessCmdKey(ref msg, keyData);
        }
        private readonly string _settingsFile; private readonly string _startupFolder; private Button btnDarkMode;
        private bool _isLoadingSettings = false;
        private NightTip _toolTip;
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
                using (var brush = new SolidBrush(Night.On ? Color.FromArgb(110, 24, 24) : Color.FromArgb(0, 115, 220)))
                using (var ink = new SolidBrush(Night.On ? Night.Bright : Color.White))
                using (var sf = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center })
                using (var fnt = new Font("Segoe UI", 10.5f, FontStyle.Bold)) {
                    e.Graphics.FillEllipse(brush, 1, 1, 21, 21);
                    e.Graphics.DrawString("?", fnt, ink, new RectangleF(1, 1, 21, 22), sf);
                }
            };
            pb.Click += (s, e) => ShowUserGuide(anchor);
            return pb;
        }
        private readonly UndoRedoManager _newUndoMgr = new UndoRedoManager("sessions"), _archUndoMgr = new UndoRedoManager("archive");
        private void RefreshArrowButtons() {
            if (InvokeRequired) { Invoke(new Action(RefreshArrowButtons)); return; }
            if (_pbNewUndo != null) _pbNewUndo.Invalidate(); if (_pbNewRedo != null) _pbNewRedo.Invalidate();
            if (_pbArchUndo != null) _pbArchUndo.Invalidate(); if (_pbArchRedo != null) _pbArchRedo.Invalidate();
            if (_pbFlatUndo != null) _pbFlatUndo.Invalidate(); if (_pbFlatRedo != null) _pbFlatRedo.Invalidate();
        }
        private PictureBox CreateBlueArrowBox(bool isRedo, Func<bool> isEnabled, Action onClick) {
            var pb = new PictureBox { Size = new Size(26, 22), Cursor = Cursors.Hand, BackColor = Color.Transparent };
            pb.Paint += (s, e) => {
                e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                Color c = Night.On ? (isEnabled() ? Night.Bright : Color.FromArgb(84, 22, 22)) : isEnabled() ? Color.FromArgb(0, 115, 220) : Color.FromArgb(185, 195, 205);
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
        private NightBar progressBar;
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
            using (var dlg = new AstroForm { Text = "AutoCal Master Matching Tolerances", Size = new Size(430, 295), StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false, MinimizeBox = false, Font = new Font("Segoe UI", 9.5f) }) {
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
                    _toolTip.Set(nRot, "Maximum camera rotation angle difference (± degrees, 180° flip-aware) allowed for matching Master Flats.");
                    _toolTip.Set(nDay, "Maximum date gap (in days) between target Lights and donor Master Flats.");
                    _toolTip.Set(nTmp, "Maximum sensor temperature difference (± °C) allowed when matching Master Darks and Master Biases.");
                    _toolTip.Set(nExp, "Allowed exposure duration variance (± %) for scalable Master Darks (0% = exact exposure match only).");
                    _toolTip.Set(chkPop, "Control whether this tolerance window opens automatically before running Reorganization with AutoCal.");
                    _toolTip.Set(btnOk, "Save these AutoCal tolerances and proceed.");
                    _toolTip.Set(btnCan, "Cancel reorganization and return to the Archive Audit grid.");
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
        private NightBar pbArchive;
        private BindingList<TargetAuditRow> _auditRows = new BindingList<TargetAuditRow>();
        private CheckBox _hdrChkRun, _hdrChkDel;        public MainForm(string startupFolder = null)
        {
            Instance = this; _startupFolder = startupFolder; _settingsFile = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "settings.json");
            InitializeUI();
            LoadAppSettings();
        this.Shown += async (s, e) => { ApplyTheme(); if (!Welcome()) return; await CheckForUpdatesAsync(false); }; if (!string.IsNullOrWhiteSpace(_startupFolder) && Directory.Exists(_startupFolder)) { tabMain.SelectedIndex = 1; txtArchiveRoot.Text = _startupFolder; AddDroppedOrPickedPaths(new[] { _startupFolder }); }
        }

        private void InitializeUI()
        {
            Text = "AstroTidy v1.2.1";
            ClientSize = new Size(1444, 720);
            StartPosition = FormStartPosition.CenterScreen;
            MinimumSize = new Size(1340, 680);
            FormBorderStyle = FormBorderStyle.Sizable;
            MaximizeBox = true;
            AutoScaleMode = AutoScaleMode.None;
            AllowDrop = true;
            Font = new Font("Segoe UI", 9.5f);
            FormClosing += (s, e) => SaveAppSettings();

            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            tabMain = new NightTabs { Location = new Point(0, 0), Size = new Size(1444, 720), Dock = DockStyle.Fill };
            var tabNew = new TabPage("  New Session Sorter  ") { Size = new Size(1428, 666) };
            var tabArchive = new TabPage("  Legacy Archive Audit & Reorganizer  ") { Size = new Size(1428, 666) };
            tabMain.TabPages.Add(tabNew);
            tabMain.TabPages.Add(tabArchive);
            tabFlats = new TabPage("  Flat Sorter  ") { Size = new Size(1428, 666) }; tabMain.TabPages.Add(tabFlats);
            btnDarkMode = new Button { Text = "Night Mode", Size = new Size(96, 26), Padding = new Padding(0), TextAlign = ContentAlignment.MiddleCenter, Font = new Font("Segoe UI", 8.5f), Location = new Point(ClientSize.Width - 112, 1), Anchor = AnchorStyles.Top | AnchorStyles.Right, FlatStyle = FlatStyle.Flat }; btnDarkMode.Click += (s, e) => { _darkMode = !_darkMode; ApplyTheme(); SaveAppSettings(); }; Controls.Add(btnDarkMode); Controls.Add(tabMain); btnDarkMode.BringToFront();

            InitializeNewSessionTab(tabNew);
            InitializeArchiveTab(tabArchive);
            InitializeFlatTab(tabFlats);
            AttachFolderDrop(txtBaseDir, p => { _sessionDir = p; SaveAppSettings(); });
            AttachFolderDrop(txtDest, p => SaveAppSettings());
            AttachFolderDrop(txtArchiveRoot, p => SaveAppSettings()); AttachFolderDrop(txtFlatSource, async p => await ScanFlatsAsync()); AttachFolderDrop(txtFlatDest, p => SaveAppSettings());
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

            lblQueueSummary = new Label { UseMnemonic = false,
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
                Text = "Calibration Files / Masters: drag && drop folders/files onto a row, or use buttons (uncheck 'Copy' to move instead)",
                Location = new Point(20, 234), Size = new Size(1388, 175),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            btnAddDarkSet = new Button { Text = "+ Add Dark Set", Location = new Point(1253, 25), Size = new Size(120, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            btnFlats = new Button { Text = "Select Flats...", Size = new Size(135, 28) };
            lblFlatsCount = new Label { Text = "0 files selected", AutoSize = true, ForeColor = Color.FromArgb(0, 102, 204) }; txtFlatsBox = CalBox();
            chkCopyFlats = new CheckBox { Text = "Copy", AutoSize = true };
            btnBiases = new Button { Text = "Select Biases...", Size = new Size(135, 28) };
            lblBiasesCount = new Label { Text = "0 files selected", AutoSize = true, ForeColor = Color.FromArgb(0, 102, 204) }; txtBiasesBox = CalBox();
            chkCopyBiases = new CheckBox { Text = "Copy", AutoSize = true };
            btnClearCal = new Button { Text = "Clear All", Size = new Size(95, 28) };
            chkAutoMatchCal = new CheckBox { Text = "Match darks (exposure, gain, temperature) and flats (filter) to your lights. Temperature tolerance (±°C):", AutoSize = true };
            numDarkTempTol = new NumericUpDown { Size = new Size(54, 24), DecimalPlaces = 1, Increment = 0.5m, Minimum = 0.5m, Maximum = 15.0m, Value = 1.5m };
            grpCal.Controls.Add(numDarkTempTol);
            ShowCal(txtFlatsBox, lblFlatsCount, _flatFiles, "Flat", 0); ShowCal(txtBiasesBox, lblBiasesCount, _biasFiles, "Bias", 0);
            grpCal.AllowDrop = true; grpCal.DragEnter += HandleDragEnter; grpCal.DragDrop += HandleCalDrop;
            grpCal.Controls.AddRange(new Control[] { txtFlatsBox, txtBiasesBox, btnAddDarkSet, btnFlats, lblFlatsCount, chkCopyFlats, btnBiases, lblBiasesCount, chkCopyBiases, btnClearCal, chkAutoMatchCal });
            page.Controls.Add(grpCal);

            chkDryRun = new CheckBox { Text = "Dry run: show what would happen, change nothing", AutoSize = true };
            btnRun = new Button {
                Text = "Build Project Folders && Sort Files", TextAlign = ContentAlignment.MiddleCenter,
                Size = new Size(1388, 38), BackColor = Color.FromArgb(0, 120, 215),
                ForeColor = Color.White, UseVisualStyleBackColor = false,
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            progressBar = new NightBar { Size = new Size(1388, 16), Style = ProgressBarStyle.Continuous, Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            txtLog = new TextBox { Size = new Size(1388, 190), Multiline = true, ScrollBars = ScrollBars.Vertical, ReadOnly = true, Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            rbNewPI = new RadioButton { Text = "PixInsight Ready", Checked = true, AutoSize = true, Location = new Point(560, 123) }; rbNewSiril = new RadioButton { Text = "Siril Ready", AutoSize = true, Location = new Point(695, 123) }; chkNewAbCsv = new CheckBox { Text = "Export AstroBin CSV", AutoSize = true, Location = new Point(800, 123) }; var btnNewAbIds = new Button { Text = "Filter IDs...", Size = new Size(82, 24), Location = new Point(952, 120), Font = new Font("Segoe UI", 8.5f) }; btnNewAbIds.Click += (s, e) => ShowAstroBinFilterDialog(); chkNewAbCsv.CheckedChanged += (s, e) => { if (chkArchAbCsv != null) chkArchAbCsv.Checked = chkNewAbCsv.Checked; SaveAppSettings(); }; chkDeepNew = new CheckBox { Text = "Check every image for damage first", AutoSize = true, Checked = true }; page.Controls.AddRange(new Control[] { chkDeepNew, rbNewPI, rbNewSiril, chkNewAbCsv, btnNewAbIds, chkDryRun, btnRun, progressBar, txtLog });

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
            btnFlats.Click += (s, e) => { var f = SelectAstroFiles("Select Flat Frames / Masters", txtBaseDir.Text.Trim()); if (f.Length > 0) { _flatFiles = f; ShowCal(txtFlatsBox, lblFlatsCount, f, "Flat", 0); } };
            btnBiases.Click += (s, e) => { var f = SelectAstroFiles("Select Bias Frames / Master", txtBaseDir.Text.Trim()); if (f.Length > 0) { _biasFiles = f; ShowCal(txtBiasesBox, lblBiasesCount, f, "Bias", 0); } };
            btnClearCal.Click += (s, e) => { foreach (var r in _darkRows) { r.Files = new string[0]; ShowCal(r.Box, r.CountLabel, r.Files, "Dark", 0); } _flatFiles = new string[0]; _biasFiles = new string[0]; ShowCal(txtFlatsBox, lblFlatsCount, _flatFiles, "Flat", 0); ShowCal(txtBiasesBox, lblBiasesCount, _biasFiles, "Bias", 0); };
            btnRun.Click += async (s, e) => await RunOrganizerAsync();
        }        private void InitializeArchiveTab(TabPage page)
        {
            _pbArchUndo = CreateBlueArrowBox(false, () => _archUndoMgr.CanUndo, () => Log(txtArchiveLog, _archUndoMgr.Undo())); _pbArchUndo.Location = new Point(16, 7); _pbArchRedo = CreateBlueArrowBox(true, () => _archUndoMgr.CanRedo, () => Log(txtArchiveLog, _archUndoMgr.Redo())); _pbArchRedo.Location = new Point(46, 7); _pbArchHelp = CreateHelpCircleBox("tab2"); _pbArchHelp.Location = new Point(page.ClientSize.Width - 36, 6); page.Controls.AddRange(new Control[] { _pbArchUndo, _pbArchRedo, _pbArchHelp }); var lblArchRoot = new Label { Text = "Archive Root Folder (preserves existing target folder names):", Location = new Point(82, 12), AutoSize = true };
            txtArchiveRoot = new TextBox { Location = new Point(16, 33), Size = new Size(1178, 25), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            btnBrowseArchive = new Button { Text = "Browse...", Location = new Point(1202, 31), Size = new Size(95, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            btnScanArchive = new Button { Text = "Scan && Audit", Location = new Point(1303, 31), Size = new Size(125, 28), BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Anchor = AnchorStyles.Top | AnchorStyles.Right };

            var lblIgnore = new Label { Text = "Ignore Utility Folders (comma-separated):", Location = new Point(16, 66), AutoSize = true };
            btnBlink = new Button { Text = "Blink && Grade...", Location = new Point(1100, 62), Size = new Size(132, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right }; btnBlink.Click += async (s, e) => await PickAndBlinkAsync(); btnObstruct = new Button { Text = "Scan for Obstructions...", Location = new Point(1240, 62), Size = new Size(188, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right }; btnObstruct.Click += async (s, e) => await PickAndScanObstructionsAsync();
            txtIgnoreFolders = new TextBox { Location = new Point(290, 63), Size = new Size(940, 24), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };

            var grpRules = new GroupBox { Text = "Grouping, Cleanup && Safeguard Rules", Location = new Point(16, 93), Size = new Size(1412, 130), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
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
            btnPruneNow = new Button { Text = "Prune Empty Now", Location = new Point(745, 19), Size = new Size(125, 27) }; chkEnableGlobalDelete = new CheckBox { Text = "Set aside raw calibration files that a matching master replaces", Location = new Point(232, 50), AutoSize = true, ForeColor = Color.DarkRed };
            rbArchPI = new RadioButton { Text = "PixInsight Ready", Checked = true, AutoSize = true, Location = new Point(880, 21) }; rbArchSiril = new RadioButton { Text = "Siril Ready", AutoSize = true, Location = new Point(1015, 21) }; chkArchiveDryRun = new CheckBox { Text = "Dry run (change nothing)", Location = new Point(880, 50), AutoSize = true, ForeColor = Color.DarkGreen }; chkCleanXisf = new CheckBox { Text = "Also set aside PixInsight leftovers (.xisf) that can be made again from your raw images", Location = new Point(12, 76), AutoSize = true }; chkDeepArch = new CheckBox { Text = "Check every image for damage while scanning (much slower)", Location = new Point(620, 76), AutoSize = true };
            chkKeepFlats = new CheckBox { Text = "When setting aside raw flats, keep one original set for the targets that share it:", Location = new Point(12, 102), AutoSize = true, Checked = true };
            cmbKeepFlats = new ComboBox { Location = new Point(620, 99), Size = new Size(330, 26), DropDownStyle = ComboBoxStyle.DropDownList }; cmbKeepFlats.Items.AddRange(new object[] { "In a shared folder (" + FlatSets.SharedName + ")", "In the first target that uses it" }); cmbKeepFlats.SelectedIndex = 0;
            chkKeepFlats.CheckedChanged += (s, e) => { KeepFlatsEnabled(); if (_isLoadingSettings) return; SaveAppSettings(); if (_auditRows.Count > 0) { RefreshCleanupInfo(); dgvAudit.Refresh(); UpdateStorageSummaryLabel(); } }; cmbKeepFlats.SelectedIndexChanged += (s, e) => SaveAppSettings();
            grpRules.Controls.AddRange(new Control[] { chkKeepFlats, cmbKeepFlats, chkCleanXisf, chkDeepArch, lblGroup, cmbGroupMode, lblRot, numRotTol, lblDays, numDateDays, btnRecomputeGroups, btnPruneNow, chkFlattenPI, chkPruneEmpty, chkEnableGlobalDelete, rbArchPI, rbArchSiril, chkArchiveDryRun });

            lblStorageSummary = new Label { UseMnemonic = false,
                Text = "Storage Audit: Click 'Scan & Audit' to analyze targets, rotation epochs, duplicate frames, and reclaimable space.",
                Location = new Point(16, 229), Size = new Size(1412, 24), BackColor = Color.FromArgb(235, 243, 252),
                ForeColor = Color.FromArgb(15, 65, 125), TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(6, 0, 6, 0),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            dgvAudit = new DataGridView { ScrollBars = ScrollBars.Vertical,
                Location = new Point(16, 258), Size = new Size(1412, 273), AutoGenerateColumns = false, AllowUserToAddRows = false,
                AllowUserToDeleteRows = false, RowHeadersVisible = false, SelectionMode = DataGridViewSelectionMode.FullRowSelect,
                BackgroundColor = Color.White, AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, ColumnHeadersHeight = 28, ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.DisableResizing,
                Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right
            };

            btnSaveReport = new Button { Text = "Save Report...", Location = new Point(16, 538), Size = new Size(120, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            btnLoadSnapshot = new Button { Text = "Load Saved JSON...", Location = new Point(142, 538), Size = new Size(145, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
            btnRemoved = new Button { Text = "Review Removed Files...", Location = new Point(293, 538), Size = new Size(174, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left }; btnRemoved.Click += (s, e) => ShowRemovedFiles(new List<string>());
            btnReviewBad = new Button { Text = "Review Bad Frames...", Location = new Point(473, 538), Size = new Size(160, 32), Anchor = AnchorStyles.Bottom | AnchorStyles.Left }; btnReviewBad.Click += (s, e) => ShowReviewFrames();
            chkNightScreen = new CheckBox { Text = "Night: whole screen red", Location = new Point(ClientSize.Width - 300, 4), AutoSize = true, Anchor = AnchorStyles.Top | AnchorStyles.Right }; Controls.Add(chkNightScreen); chkNightScreen.BringToFront(); chkNightScreen.CheckedChanged += (s, e) => { SaveAppSettings(); Night.WholeScreen = chkNightScreen.Checked; };
            btnExecuteArchive = new Button { Text = "Review && Organize...", Location = new Point(1163, 538), Size = new Size(265, 32), BackColor = Color.FromArgb(46, 125, 50), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Enabled = false, Anchor = AnchorStyles.Bottom | AnchorStyles.Right };

            pbArchive = new NightBar { Location = new Point(16, 575), Size = new Size(1412, 14), Style = ProgressBarStyle.Continuous, Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            txtArchiveLog = new TextBox { Location = new Point(16, 594), Size = new Size(1412, 100), Multiline = true, ScrollBars = ScrollBars.Vertical, ReadOnly = true, Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };

            ConfigureAuditGridColumns();
                        chkAutoCal = new CheckBox { Text = "AutoCal", Location = new Point(1042, 544), AutoSize = true, Font = new Font("Segoe UI", 9.5f, FontStyle.Bold), ForeColor = Color.FromArgb(0, 102, 204) };
            btnAutoCalGear = new Button { Text = "⚙", Location = new Point(1124, 539), Size = new Size(32, 30), Font = new Font("Segoe UI", 11f) };
            chkArchAbCsv = new CheckBox { Text = "Export AstroBin CSV", Location = new Point(800, 544), AutoSize = true }; var btnArchAbIds = new Button { Text = "Filter IDs...", Size = new Size(82, 26), Location = new Point(952, 541), Font = new Font("Segoe UI", 8.5f) }; btnArchAbIds.Click += (s, e) => ShowAstroBinFilterDialog(); chkArchAbCsv.CheckedChanged += (s, e) => { if (chkNewAbCsv != null) chkNewAbCsv.Checked = chkArchAbCsv.Checked; SaveAppSettings(); }; page.Controls.AddRange(new Control[] { lblArchRoot, txtArchiveRoot, btnBrowseArchive, btnScanArchive, lblIgnore, txtIgnoreFolders, grpRules, lblStorageSummary, dgvAudit, btnSaveReport, btnLoadSnapshot, btnRemoved, btnReviewBad, btnObstruct, btnBlink, chkArchAbCsv, btnArchAbIds, chkAutoCal, btnAutoCalGear, btnExecuteArchive, pbArchive, txtArchiveLog });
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

                btnObstruct.Location = new Point(rightEdge - btnObstruct.Width, 62); btnBlink.Location = new Point(btnObstruct.Left - 6 - btnBlink.Width, 62); txtIgnoreFolders.Width = Math.Max(200, btnBlink.Left - 10 - txtIgnoreFolders.Left);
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
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "LightsSummary", HeaderText = "Lights", FillWeight = 56, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "ExposureSummary", HeaderText = "Exposure Time", FillWeight = 130, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "ProblemSummary", HeaderText = "Problems", FillWeight = 70, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "FlatsStatus", HeaderText = "Flats", FillWeight = 80, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "DarksStatus", HeaderText = "Darks", FillWeight = 80, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "BiasStatus", HeaderText = "Biases", FillWeight = 75, ReadOnly = true });
            var aside = new DataGridViewCheckBoxColumn { DataPropertyName = "DeleteMatchedRawCal", HeaderText = "         Set Aside", FillWeight = 92, SortMode = DataGridViewColumnSortMode.NotSortable }; dgvAudit.Columns.Add(aside);
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "ReclaimableDisplay", HeaderText = "Reclaimable", FillWeight = 88, ReadOnly = true });
            dgvAudit.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = "ActionPlan", HeaderText = "Reorg Plan", FillWeight = 95 });
            dgvAudit.DataSource = _auditRows;

            Color[] groupTints = new[] {
                Color.FromArgb(236, 245, 255),
                Color.FromArgb(240, 250, 240),
                Color.FromArgb(255, 248, 232),
                Color.FromArgb(245, 240, 255)
            };
            Color[] nightTints = { Color.FromArgb(30, 9, 9), Color.FromArgb(40, 11, 11) };
            dgvAudit.RowPrePaint += (s, e) => {
                if (e.RowIndex < 0 || e.RowIndex >= _auditRows.Count) return;
                string curGrp = _auditRows[e.RowIndex].FlatGroup ?? "";
                int grpIdx = 0;
                for (int i = 1; i <= e.RowIndex; i++)
                    if ((_auditRows[i].FlatGroup ?? "") != (_auditRows[i - 1].FlatGroup ?? "")) grpIdx++;
                dgvAudit.Rows[e.RowIndex].DefaultCellStyle.BackColor = Night.On ? nightTints[grpIdx % 2] : groupTints[grpIdx % groupTints.Length];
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
                var delCol = dgvAudit.Columns.Cast<DataGridViewColumn>().FirstOrDefault(c => c.DataPropertyName == "DeleteMatchedRawCal"); if (delCol == null) return;
                Rectangle r0 = dgvAudit.GetCellDisplayRectangle(0, -1, true);
                _hdrChkRun.Location = new Point(r0.Left + Math.Max(2, (r0.Width - _hdrChkRun.Width) / 2), r0.Top + Math.Max(2, (r0.Height - _hdrChkRun.Height) / 2));
                _hdrChkRun.Visible = r0.Width > 16;

                Rectangle r9 = dgvAudit.GetCellDisplayRectangle(delCol.Index, -1, true);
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
                            ? "No master in this archive matches the raw calibration files in '" + row.TargetFolder + "'. Flats must match in filter, camera angle and date. Darks must match in exposure, gain and temperature."
                            : "There is nothing to clean up: '" + row.TargetFolder + "' has no raw .fit calibration files (only Master calibration files exist).";
                        NightBox.Show(msg, "No Matching Master", MessageBoxButtons.OK, MessageBoxIcon.Information);
                    }
                }
            };

            btnBrowseArchive.Click += (s, e) => { string p = SelectExplorerFolder("Select Archive Root Folder", !string.IsNullOrWhiteSpace(txtArchiveRoot.Text) ? txtArchiveRoot.Text.Trim() : txtBaseDir.Text.Trim()); if (p != null) { txtArchiveRoot.Text = p; SaveAppSettings(); } };
            btnScanArchive.Click += async (s, e) => await ScanArchiveAsync();
            btnRecomputeGroups.Click += (s, e) => { RecomputeFlatGroups(); UpdateStorageSummaryLabel(); };
            btnPruneNow.Click += (s, e) => {
                PruneNow();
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
            chkPruneEmpty.CheckedChanged += (s, e) => SaveAppSettings(); chkDeepArch.CheckedChanged += (s, e) => SaveAppSettings(); chkDeepNew.CheckedChanged += (s, e) => SaveAppSettings();
            chkCleanXisf.CheckedChanged += (s, e) => { if (_isLoadingSettings) return; SaveAppSettings(); if (_auditRows.Count > 0) { RefreshCleanupInfo(); dgvAudit.Refresh(); UpdateStorageSummaryLabel(); } };
        }

        private void AddDarkSetRow(bool copyChecked, bool allowRemove)
        {
            var row = new DarkSetRow {
                SelectButton = new Button { Size = new Size(135, 28) },
                CountLabel = new Label { Text = "0 files selected", AutoSize = true, ForeColor = Color.FromArgb(0, 102, 204) }, Box = CalBox(),
                CopyCheckBox = new CheckBox { Text = "Copy", Checked = copyChecked, AutoSize = true }
            };
            row.SelectButton.Click += (s, e) => { int idx = _darkRows.IndexOf(row) + 1; var f = SelectAstroFiles(string.Format("Select Dark Frames / Master (Set {0})", idx), txtBaseDir.Text.Trim()); if (f.Length > 0) { row.Files = f; ShowCal(row.Box, row.CountLabel, f, "Dark", 0); } };
            row.CopyCheckBox.CheckedChanged += (s, e) => SaveAppSettings();
            grpCal.Controls.AddRange(new Control[] { row.SelectButton, row.Box, row.CountLabel, row.CopyCheckBox });
            if (allowRemove) {
                row.RemoveButton = new Button { Text = "X", Size = new Size(26, 26), ForeColor = Color.Firebrick };
                row.RemoveButton.Click += (s, e) => { RemoveDarkSetRow(row); SaveAppSettings(); };
                grpCal.Controls.Add(row.RemoveButton);
            }
            if (_toolTip != null) {
                _toolTip.Set(row.Box, "Drop folders or files here. Every folder inside is searched too. Only darks and master darks are added, and each drop adds to the list. Clear All empties it.");
                _toolTip.Set(row.SelectButton, "Select raw Dark frames or a Master Dark (.xisf / .fit) for this exposure set.");
                _toolTip.Set(row.CopyCheckBox, "Checked: Copy Darks. Unchecked: Move Darks when sorting the final target.");
                if (row.RemoveButton != null) _toolTip.Set(row.RemoveButton, "Remove this Dark frame set row.");
            }
            _darkRows.Add(row); ShowCal(row.Box, row.CountLabel, row.Files, "Dark", 0);
            RefreshCalibrationLayout(); if (_darkMode && !_isLoadingSettings) ThemeTree(grpCal);
        }        private void RemoveDarkSetRow(DarkSetRow row)
        {
            if (_darkRows.Count <= 1) return;
            foreach (var nc in grpCal.Controls.OfType<NightCover>().Where(x => x.Target == row.Box).ToList()) { grpCal.Controls.Remove(nc); nc.Dispose(); }
            grpCal.Controls.Remove(row.Box); row.Box.Dispose(); grpCal.Controls.Remove(row.SelectButton); grpCal.Controls.Remove(row.CountLabel); grpCal.Controls.Remove(row.CopyCheckBox);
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
                row.Box.Location = new Point(160, y + 1); row.CountLabel.Location = new Point(740, y + 5);
                row.CopyCheckBox.Location = new Point(1010, y + 3);
                if (row.RemoveButton != null) row.RemoveButton.Location = new Point(1075, y + 1);
                y += 35;
            }
            btnFlats.Location = new Point(15, y); txtFlatsBox.Location = new Point(160, y + 1); lblFlatsCount.Location = new Point(740, y + 5); chkCopyFlats.Location = new Point(1010, y + 3); y += 35;
            btnBiases.Location = new Point(15, y); txtBiasesBox.Location = new Point(160, y + 1); lblBiasesCount.Location = new Point(740, y + 5); chkCopyBiases.Location = new Point(1010, y + 3);
            btnClearCal.Location = new Point(grpCal.Width - 115, y); btnClearCal.Anchor = AnchorStyles.Top | AnchorStyles.Right; y += 39;
            chkAutoMatchCal.Location = new Point(15, y); numDarkTempTol.Location = new Point(chkAutoMatchCal.Right + 12, y - 2);
            grpCal.Size = new Size(grpCal.Width, y + 34);

            int belowCalY = grpCal.Bottom + 10;
            chkDryRun.Location = new Point(20, belowCalY); chkDeepNew.Location = new Point(660, belowCalY);
            btnRun.Location = new Point(20, belowCalY + 27);
            progressBar.Location = new Point(20, belowCalY + 72);
            txtLog.Location = new Point(20, belowCalY + 96);
            txtLog.Height = Math.Max(120, tabMain.TabPages[0].ClientSize.Height - txtLog.Top - 16);
        }

        private void KeepFlatsEnabled() { cmbKeepFlats.Enabled = chkKeepFlats.Checked; }

        private void SetupTooltips()
        {
            _toolTip = new NightTip();
            _toolTip.Set(chkKeepFlats, "Never sets aside the last copy of a raw flat. One original stays, so you can always make the master again. Only extra copies in the other targets are set aside.");
            _toolTip.Set(cmbKeepFlats, "Shared folder: moves the original set to _Shared Flats in your archive folder, sorted by date, run and filter. First target: leaves it in the first target that uses it.");
            _toolTip.Set(txtFlatSource, "The folder that holds your flats. You can drop a folder here."); _toolTip.Set(btnFlatBrowse, "Chooses the folder that holds your flats.");
            _toolTip.Set(btnFlatScan, "Reads the flats and shows which runs and filters it found. Nothing is moved.");
            _toolTip.Set(txtFlatDest, "Where the sorted folders are made. Leave it empty to make them inside the flats folder."); _toolTip.Set(btnFlatDest, "Chooses where the sorted flats go.");
            _toolTip.Set(cmbFlatLayout, "Date, then filter: 2026-12-28\\Run 1\\H. Filter, then date: H\\2026-12-28\\Run 1.");
            _toolTip.Set(chkFlatRuns, "Puts each autorun in its own Run folder. A new run starts when the frame numbers of a filter start again, after a long pause, or when the camera angle changes.");
            _toolTip.Set(numFlatPause, "If nothing was taken for this many minutes, the next flat starts a new run.");
            _toolTip.Set(chkFlatSub, "Also reads the folders inside the flats folder."); _toolTip.Set(chkFlatCopy, "Checked: copies the flats and keeps the originals. Unchecked: moves them.");
            _toolTip.Set(chkFlatDry, "Shows the full list of changes, but cannot change anything."); _toolTip.Set(lblFlatSummary, "Totals from the last scan."); _toolTip.Set(dgvFlats, "Each line is one filter of one run.");
            _toolTip.Set(btnFlatRun, "Shows the full list of changes. Nothing happens until you agree."); _toolTip.Set(pbFlats, "Progress of the current job."); _toolTip.Set(txtFlatLog, "What AstroTidy did, or would do. Problems are listed here too.");
            _toolTip.Set(chkCleanXisf, "Sets aside calibrated and registered .xisf files from PixInsight, but only when the raw image they were made from is still in the same target. Finished images are never touched.");
            _toolTip.Set(chkDeepArch, "Reads every raw image completely and finds scrambled ones, which show up as ghost images. Files that are cut off are always found, even without this.");
            _toolTip.Set(chkDeepNew, "Reads every light frame completely before sorting. Damaged ones are left where they are and listed in the log.");
            _toolTip.Set(btnObstruct, "Checks the light frames of one target folder for clouds, or for something blocking the view. You pick the folder and review the list before anything moves. This is separate from Scan & Audit.");
            _toolTip.Set(btnBlink, "Shows your light frames one after another, stretched, and grades each one by star size, star shape, clouds, trails and sky brightness. You choose which frames to move out.");
            _toolTip.Set(btnReviewBad, "Shows the frames that were set aside as cloudy, blocked or damaged, one at a time and stretched. You choose which to keep and which go to the Recycle Bin.");
            _toolTip.Set(btnRemoved, "Shows every file that was set aside, why it was moved and where it came from. You choose which ones to put back or send to the Recycle Bin.");
            _toolTip.Set(chkNightScreen, "In night mode, turns everything on the screen red, including other programs. It goes back to normal when you turn this off or close AstroTidy.");
            _toolTip.Set(btnDarkMode, "Switches between normal colors and dim red, which protects your night vision.");
            _toolTip.Set(txtLog, "What AstroTidy did, or would do. Problems are listed here too."); _toolTip.Set(txtArchiveLog, "What AstroTidy did, or would do. Problems are listed here too.");
            _toolTip.Set(progressBar, "Progress of the current job."); _toolTip.Set(pbArchive, "Progress of the current job."); _toolTip.Set(lblStorageSummary, "Totals from the last scan.");
            foreach (var pg in new[] { tabMain.TabPages[0], tabMain.TabPages[1] }) foreach (Control c in pg.Controls.Cast<Control>().Concat(grpCal.Controls.Cast<Control>())) if (c is Button && c.Text.StartsWith("Filter IDs")) _toolTip.Set(c, "Links your filter names to AstroBin's filter numbers.");
            _toolTip.Set(txtBaseDir, "Saved default startup directory opened first when browsing for Lights. Supports drag & drop.");
            _toolTip.Set(btnBaseDir, "Browse in File Explorer to choose your default startup directory.");
            _toolTip.Set(txtLights, "Queue of Light frame folders or files to sort. Drag & drop folders/files directly here.");
            _toolTip.Set(btnLightsFolder, "Add an entire folder of Light frames to the sorting queue.");
            _toolTip.Set(btnLightsFiles, "Add individual Light frame files to the sorting queue.");
            _toolTip.Set(btnLightsClear, "Clear all queued Light folders and files.");
            _toolTip.Set(chkCopyLights, "Checked: Copy Lights and keep originals. Unchecked: Move Lights.");
            _toolTip.Set(chkRecurse, "Include all nested subfolders when scanning queued Light folders.");
            _toolTip.Set(txtDest, "The folder that holds your targets, or one target folder. If a target already has a folder, that folder is used. You can drop a folder here.");
            _toolTip.Set(btnDest, "Browse in File Explorer to choose the Destination folder.");
            _toolTip.Set(btnAddDarkSet, "Add another Dark frame set for multiple exposure lengths.");
            _toolTip.Set(txtFlatsBox, "Drop folders or files here. Every folder inside is searched too. Only flats and master flats are added, and each drop adds to the list. Clear All empties it."); _toolTip.Set(txtBiasesBox, "Drop folders or files here. Every folder inside is searched too. Only biases and master biases are added, and each drop adds to the list. Clear All empties it.");
            foreach (var dr in _darkRows) _toolTip.Set(dr.Box, "Drop folders or files here. Every folder inside is searched too. Only darks and master darks are added, and each drop adds to the list. Clear All empties it.");
            _toolTip.Set(btnFlats, "Select raw Flat frames or Master Flats (.xisf / .fit).");
            _toolTip.Set(chkCopyFlats, "Checked: Copy Flats. Unchecked: Move Flats on the final target.");
            _toolTip.Set(btnBiases, "Select raw Bias frames or Master Bias (.xisf / .fit).");
            _toolTip.Set(chkCopyBiases, "Checked: Copy Biases. Unchecked: Move Biases on the final target.");
            _toolTip.Set(btnClearCal, "Clear all selected Dark, Flat, and Bias calibration files.");
            _toolTip.Set(chkAutoMatchCal, "Auto-match Darks by exposure and Flats by filter to each target's Lights.");
            _toolTip.Set(chkDryRun, "Shows the full list of changes, but changes nothing at all.");
            _toolTip.Set(btnRun, "Works out where every file goes and shows you the full list. Nothing happens until you agree.");
            _toolTip.Set(txtArchiveRoot, "Root folder containing existing target folders (e.g., X:\\Astrophotography\\C8_Subs). Supports drag & drop.");
            _toolTip.Set(btnBrowseArchive, "Browse in File Explorer to choose your Archive Root folder.");
            _toolTip.Set(btnScanArchive, "Read-only scan: analyzes headers, detects raw vs. Master calibration files, and calculates reclaimable space.");
            _toolTip.Set(txtIgnoreFolders, "Comma-separated folder names in your Archive Root to skip.");
            _toolTip.Set(cmbGroupMode, "Choose how targets are grouped to share Master Flats.");
            _toolTip.Set(numRotTol, "Maximum camera rotation angle difference (degrees) before starting a new Flat group.");
            _toolTip.Set(numDateDays, "Maximum gap in days between sessions when grouping by Date Window.");
            _toolTip.Set(btnRecomputeGroups, "Recalculate Flat Groups using the current grouping mode and tolerances.");
            
            _toolTip.Set(chkPruneEmpty, "Delete leftover empty subfolders while protecting Stacked and .pxiproject bundles.");
            _toolTip.Set(chkEnableGlobalDelete, "Sets aside raw flats, darks and biases only when a master really matches them: flats by filter, angle and date, darks by exposure, gain and temperature. You can review every file first.");
                        _toolTip.Set(_pbNewUndo, "Undoes the last sort. This still works after you close and reopen AstroTidy (Ctrl+Z).");
            _toolTip.Set(_pbNewRedo, "Redo previously undone New Session sorting batch.");
            _toolTip.Set(_pbArchUndo, "Undoes the last reorganization, including files that were set aside. This still works after you close and reopen AstroTidy (Ctrl+Z).");
            _toolTip.Set(_pbArchRedo, "Redo previously undone Archive reorganization batch."); _toolTip.Set(_pbNewHelp, "Open Complete AstroTidy User Guide (New Session Sorter)."); _toolTip.Set(_pbArchHelp, "Open Complete AstroTidy User Guide (Legacy Archive & AutoCal).");
            _toolTip.Set(rbNewPI, "PixInsight Ready: Creates Stacked and Frames\\Lights\\<Filter>\\<Exposure> folders.");
            _toolTip.Set(rbNewSiril, "Siril Ready: Puts lights, flats, darks, biases, masters, process and Siril_Preprocess.ssf inside the Frames folder. In Siril, set the working folder to Frames.");
            _toolTip.Set(lblQueueSummary, "Live header summary showing detected Targets, Filters, Exposure times, Sensor Temp, and Gain.");
            _toolTip.Set(numDarkTempTol, "Maximum sensor temperature difference (± °C) allowed when auto-matching Darks to Lights.");
            _toolTip.Set(btnPruneNow, "Counts the empty folders and asks before removing them. Undo puts them back.");
            _toolTip.Set(rbArchPI, "PixInsight Ready: Organizes archive targets into Stacked and Frames\\Lights\\<Filter>\\<Exposure>.");
            _toolTip.Set(rbArchSiril, "Siril Ready: Puts lights, flats, darks, biases, masters, process and Siril_Preprocess.ssf inside the Frames folder. In Siril, set the working folder to Frames.");
            _toolTip.Set(chkArchiveDryRun, "Shows the full list of changes, but changes nothing at all.");
            _toolTip.Set(btnSaveReport, "Save the audit report as a Color-Coded Excel spreadsheet (.xls), CSV, formatted TXT/Markdown, or reloadable JSON.");
            _toolTip.Set(btnLoadSnapshot, "Reload a saved JSON audit snapshot without re-scanning your drive.");
            _toolTip.Set(btnExecuteArchive, "Works out every change and shows you the full list. Nothing happens until you agree."); if (chkNewAbCsv != null) _toolTip.Set(chkNewAbCsv, "Automatically saves astrobin_acquisitions.csv in each sorted object folder for AstroBin Import from CSV."); if (chkArchAbCsv != null) _toolTip.Set(chkArchAbCsv, "Automatically saves astrobin_acquisitions.csv in each reorganized target folder for AstroBin Import from CSV."); _toolTip.Set(chkAutoCal, "AutoCal: Automatically copies matching Master Flats, Darks & Biases from other projects/Masters folders into targets missing Masters."); _toolTip.Set(btnAutoCalGear, "Configure AutoCal tolerances and popup settings.");
        }        private void UpdateRunButtonAppearance()
        {
            btnRun.Text = chkDryRun.Checked ? "Preview Only (Dry Run)" : "Review && Sort Files...";
            if (!Night.On) btnRun.BackColor = chkDryRun.Checked ? Color.FromArgb(46, 125, 50) : Color.FromArgb(0, 120, 215);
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
        private void HandleDragDrop(object sender, DragEventArgs e) { var d = e.Data.GetData(DataFormats.FileDrop) as string[]; if (d == null || d.Length == 0 || !grpCal.Enabled) return; if (tabMain.SelectedTab != tabFlats) { AddDroppedOrPickedPaths(d); return; } string p = Directory.Exists(d[0]) ? d[0] : Path.GetDirectoryName(d[0]); if (btnFlatScan.Enabled && Directory.Exists(p)) { txtFlatSource.Text = p; BeginInvoke(new Action(async () => await ScanFlatsAsync())); } }

        // ---------- Dropping darks, flats and biases ----------
        private TextBox txtFlatsBox, txtBiasesBox;
        private static TextBox CalBox() { return new TextBox { Size = new Size(565, 25), ReadOnly = true, TabStop = false }; }

        // Says in one line which folders were chosen and how many files are in them
        private static string Describe(List<string> folders, int single, int found)
        {
            var parts = new List<string>();
            if (folders.Count == 1) parts.Add(folders[0]); else if (folders.Count > 1) parts.Add(folders.Count + " folders: " + string.Join(", ", folders.Take(6).Select(f => Path.GetFileName(f.TrimEnd('\\', '/')))) + (folders.Count > 6 ? ", ..." : ""));
            if (single > 0) parts.Add(single.ToString("N0") + (folders.Count > 0 ? " single" : "") + " file(s)");
            return string.Join(" + ", parts) + (folders.Count > 0 ? "   (" + found.ToString("N0") + " files found)" : "");
        }

        private static void ShowCal(TextBox box, Label count, string[] files, string kind, int skipped)
        {
            var dirs = files.Select(f => Path.GetDirectoryName(f)).Distinct(StringComparer.OrdinalIgnoreCase).OrderBy(d => d, StringComparer.OrdinalIgnoreCase).ToList();
            box.Text = files.Length == 0 ? "Drop " + (kind == "Bias" ? "biases" : kind.ToLowerInvariant() + "s") + " here (folders or files)" : Describe(dirs, 0, files.Length); box.SelectionStart = 0;
            count.Text = files.Length == 0 && skipped == 0 ? "0 files selected" : files.Length.ToString("N0") + " " + kind + " file(s) selected" + (skipped > 0 ? ", " + skipped.ToString("N0") + " skipped" : "");
        }

        // The row under the mouse gets the files
        private async void HandleCalDrop(object sender, DragEventArgs e)
        {
            var d = e.Data.GetData(DataFormats.FileDrop) as string[]; if (d == null || d.Length == 0) return;
            await AddCalibrationAsync(d, Math.Max(0, (grpCal.PointToClient(new Point(e.X, e.Y)).Y - 21) / 35));
        }

        private async Task AddCalibrationAsync(string[] paths, int index)
        {
            if (!grpCal.Enabled || !btnRun.Enabled) return;
            var row = index < _darkRows.Count ? _darkRows[index] : null; string kind = row != null ? "Dark" : index == _darkRows.Count ? "Flat" : "Bias";
            var box = row != null ? row.Box : kind == "Flat" ? txtFlatsBox : txtBiasesBox; var count = row != null ? row.CountLabel : kind == "Flat" ? lblFlatsCount : lblBiasesCount;
            var have = row != null ? row.Files : kind == "Flat" ? _flatFiles : _biasFiles;
            grpCal.Enabled = btnRun.Enabled = false; count.Text = "Looking for " + kind.ToLowerInvariant() + " files...";
            var all = new List<string>(have); int skipped = 0; var why = new Dictionary<string, int>();
            try
            {
                await Task.Run(() => {
                    var seen = new HashSet<string>(have, StringComparer.OrdinalIgnoreCase); var found = new List<string>();
                    foreach (string p in paths) if (Directory.Exists(p)) found.AddRange(EnumerateSafeAstroFiles(p).Select(f => f.FullName)); else if (File.Exists(p) && IsAstroFile(p)) found.Add(p);
                    foreach (string f in found.OrderBy(x => x, StringComparer.OrdinalIgnoreCase))
                    {
                        if (!seen.Add(f)) continue;
                        string cat = ClassifyFileCategory(f, GetAstroMetadata(f)); if (cat == "Raw" + kind || cat == "Master" + kind) { all.Add(f); continue; }
                        string n = cat.EndsWith("DarkFlat") ? "dark flats" : cat.EndsWith("Light") ? "lights" : cat.EndsWith("Flat") ? "flats" : cat.EndsWith("Dark") ? "darks" : cat.EndsWith("Bias") ? "biases" : "processed or other images"; int c; why.TryGetValue(n, out c); why[n] = c + 1; skipped++;
                    }
                });
            }
            catch (Exception ex) { Log(txtLog, "Could not read everything that was dropped: " + ex.Message); }
            finally { grpCal.Enabled = btnRun.Enabled = true; }
            int added = all.Count - have.Length; if (row != null) row.Files = all.ToArray(); else if (kind == "Flat") _flatFiles = all.ToArray(); else _biasFiles = all.ToArray();
            ShowCal(box, count, all.ToArray(), kind, skipped);
            Log(txtLog, kind + (row != null && _darkRows.Count > 1 ? " set " + (index + 1) : "") + ": added " + added.ToString("N0") + " file(s), " + all.Count.ToString("N0") + " in total." + (skipped > 0 ? " Skipped " + string.Join(", ", why.Select(w => w.Value.ToString("N0") + " " + w.Key)) + "." : "") + (added == 0 && skipped == 0 ? " Nothing new was found." : ""));
        }

        private void AddDroppedOrPickedPaths(IEnumerable<string> paths)
        {
            var validExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".fit", ".fits", ".fts", ".xisf" };
            string firstParent = null;
            foreach (string rawPath in paths)
            {
                if (Directory.Exists(rawPath)) { if (!_lightFolders.Contains(rawPath)) _lightFolders.Add(rawPath); if (firstParent == null) firstParent = Path.GetDirectoryName(rawPath) ?? rawPath; }
                else if (File.Exists(rawPath) && validExts.Contains(Path.GetExtension(rawPath))) { if (!_lightFilesList.Contains(rawPath)) _lightFilesList.Add(rawPath); if (firstParent == null) firstParent = Path.GetDirectoryName(rawPath) ?? ""; }
            }
            if (!string.IsNullOrWhiteSpace(firstParent)) { _sessionDir = firstParent; if (string.IsNullOrWhiteSpace(txtDest.Text)) txtDest.Text = TargetFolderOf(firstParent) ?? firstParent; }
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
            chkFlattenPI.Checked = true; chkPruneEmpty.Checked = s.PruneEmptyFolders; chkEnableGlobalDelete.Checked = s.EnableGlobalDelete; if (chkNewAbCsv != null) chkNewAbCsv.Checked = s.ExportAstroBinCsv; if (chkArchAbCsv != null) chkArchAbCsv.Checked = s.ExportAstroBinCsv; if (s.AstroBinFilterIds != null) _abFilterIds = new Dictionary<string, string>(s.AstroBinFilterIds, StringComparer.OrdinalIgnoreCase); if (s.AstroBinMyFilters != null) _abCustom = new Dictionary<string, string>(s.AstroBinMyFilters);
            if (s.CopyDarksList != null && s.CopyDarksList.Count > 0)
            {
                while (_darkRows.Count > 1) RemoveDarkSetRow(_darkRows[_darkRows.Count - 1]);
                _darkRows[0].CopyCheckBox.Checked = s.CopyDarksList[0];
                for (int i = 1; i < s.CopyDarksList.Count; i++) AddDarkSetRow(s.CopyDarksList[i], true);
            }
            txtFlatSource.Text = s.FlatSource ?? ""; txtFlatDest.Text = s.FlatDest ?? ""; cmbFlatLayout.SelectedIndex = s.FlatLayout == 1 ? 1 : 0; chkFlatRuns.Checked = s.FlatSeparateRuns; if (s.FlatPauseMinutes >= 1 && s.FlatPauseMinutes <= 720) numFlatPause.Value = s.FlatPauseMinutes; chkFlatSub.Checked = s.FlatSubfolders; chkFlatCopy.Checked = s.FlatCopy; chkFlatDry.Checked = s.FlatDryRun;
            chkKeepFlats.Checked = s.KeepOneFlatSet; cmbKeepFlats.SelectedIndex = s.KeepFlatsWhere == 1 ? 1 : 0; KeepFlatsEnabled();
            UpdateRunButtonAppearance();
            if (s.UseSirilNew && rbNewSiril != null) rbNewSiril.Checked = true;
            if (s.UseSirilArchive && rbArchSiril != null) rbArchSiril.Checked = true;
            if (chkArchiveDryRun != null) chkArchiveDryRun.Checked = s.ArchiveDryRun; _showRemovedAfter = !s.HideRemovedReview; _acceptedTerms = s.AcceptedTerms ?? ""; _newsSeen = s.NewsSeen ?? ""; chkCleanXisf.Checked = s.CleanXisf; chkDeepNew.Checked = s.DeepCheckNew; chkDeepArch.Checked = s.DeepCheckArchive; chkNightScreen.Checked = s.NightWholeScreen; _darkMode = s.DarkMode; ApplyTheme(); if (chkAutoCal != null) chkAutoCal.Checked = s.AutoCalEnabled; _acShowPopup = s.AutoCalShowPopup; if (s.AutoCalRotTol > 0) _acRotTol = s.AutoCalRotTol; if (s.AutoCalMaxDays > 0) _acMaxDays = s.AutoCalMaxDays; if (s.AutoCalTempTol > 0) _acTempTol = s.AutoCalTempTol; _acExpPct = s.AutoCalExpTolPct;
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
                    ArchiveDryRun = chkArchiveDryRun != null && chkArchiveDryRun.Checked, DarkMode = _darkMode, HideRemovedReview = !_showRemovedAfter, AcceptedTerms = _acceptedTerms, NewsSeen = _newsSeen, CleanXisf = chkCleanXisf.Checked, DeepCheckNew = chkDeepNew.Checked, DeepCheckArchive = chkDeepArch.Checked, NightWholeScreen = chkNightScreen.Checked, AutoCalEnabled = chkAutoCal != null && chkAutoCal.Checked, AutoCalShowPopup = _acShowPopup, AutoCalRotTol = _acRotTol, AutoCalMaxDays = _acMaxDays, AutoCalTempTol = _acTempTol, AutoCalExpTolPct = _acExpPct,
                    ActiveTabIndex = tabMain != null ? tabMain.SelectedIndex : 0,
                    WinWidth = ClientSize.Width, WinHeight = ClientSize.Height,
                    DefaultBase = txtBaseDir.Text.Trim(), ArchiveRoot = txtArchiveRoot.Text.Trim(),
                    RotationTolerance = (double)numRotTol.Value, DarkTempTol = (double)numDarkTempTol.Value, DateWindowDays = (int)numDateDays.Value,
                    GroupingModeIndex = cmbGroupMode.SelectedIndex, FlattenPI = chkFlattenPI.Checked,
                    PruneEmptyFolders = chkPruneEmpty.Checked, EnableGlobalDelete = chkEnableGlobalDelete.Checked, ExportAstroBinCsv = chkNewAbCsv != null && chkNewAbCsv.Checked, AstroBinFilterIds = new Dictionary<string, string>(_abFilterIds), AstroBinMyFilters = new Dictionary<string, string>(_abCustom),
                    FlatSource = txtFlatSource.Text.Trim(), FlatDest = txtFlatDest.Text.Trim(), FlatLayout = cmbFlatLayout.SelectedIndex, FlatSeparateRuns = chkFlatRuns.Checked, FlatPauseMinutes = (int)numFlatPause.Value, FlatSubfolders = chkFlatSub.Checked, FlatCopy = chkFlatCopy.Checked, FlatDryRun = chkFlatDry.Checked,
                    KeepOneFlatSet = chkKeepFlats.Checked, KeepFlatsWhere = cmbKeepFlats.SelectedIndex,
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
                if (Night.File(dialog) == DialogResult.OK)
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
                if (Night.File(dialog) == DialogResult.OK) return dialog.FileNames;
            }
            return new string[0];
        }

        public static MainForm Instance;

        public static string FilterKey(string f)
        {
            string u = Regex.Replace(f ?? "", @"[\s\-_]", "").ToUpperInvariant();
            if (u == "R" || u == "RED") return "R"; if (u == "G" || u == "GREEN") return "G"; if (u == "B" || u == "BLUE") return "B";
            if (u == "L" || u == "LUM" || u == "LUMINANCE") return "L"; if (u == "H" || u == "HA" || u == "HALPHA") return "H";
            if (u == "O" || u == "O3" || u == "OIII") return "O"; if (u == "S" || u == "S2" || u == "SII") return "S";
            return u;
        }

        private static AstroMetadata GetAstroMetadata(string filePath)
        {
            string baseName = Path.GetFileNameWithoutExtension(filePath), lowerName = baseName.ToLowerInvariant(), lowerPath = filePath.Replace('/', '\\').ToLowerInvariant();
            bool isXisf = Path.GetExtension(filePath).Equals(".xisf", StringComparison.OrdinalIgnoreCase);
            var h = HeaderInfo.Read(filePath);
            string obj = h.Text("OBJECT", "OBJNAME", "TARGET", "TARGNAME"), filter = h.Text("FILTER", "FILTER1", "FILTNAME", "INSFLNAM"), imgType = h.Text("IMAGETYP", "FRAMETYP"), dateStr = h.Text("DATE-OBS", "DATE_OBS");
            double? expSec = h.Number("EXPTIME", "EXPOSURE"), rot = h.Number("ANGLE", "ROTATANG", "POSANG", "ROTATOR", "CROTA2", "SKYPA", "OBJCTROT"), temp = h.Number("CCD-TEMP", "SET-TEMP", "CCDTEMP"), gain = h.Number("GAIN"), bin = h.Number("XBINNING", "BINNING", "CCDXBIN"), comb = h.Number("NCOMBINE", "STACKCNT");
            int nCombine = comb.HasValue && comb.Value >= 1 ? (int)comb.Value : 1;

            DateTime? date = null; DateTime dt;
            if (!string.IsNullOrWhiteSpace(dateStr) && DateTime.TryParse(dateStr, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out dt)) date = dt;
            if (!date.HasValue) { var m = Regex.Match(baseName, @"(20\d{2})[-_]?(\d{2})[-_]?(\d{2})"); if (m.Success && DateTime.TryParseExact(m.Groups[1].Value + m.Groups[2].Value + m.Groups[3].Value, "yyyyMMdd", CultureInfo.InvariantCulture, DateTimeStyles.None, out dt)) date = dt.AddHours(20); }
            if (!rot.HasValue) { double a; var m = Regex.Match(baseName, @"(?:^|[_\-\s])(\d+(?:\.\d+)?)deg(?:$|[_\-\s])", RegexOptions.IgnoreCase); if (m.Success && double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out a)) rot = a; }
            if (rot.HasValue) rot = Math.Round(((rot.Value % 360) + 360) % 360, 2);

            string sw = (h.Text("SWCREATE", "CREATOR", "PROGRAM") ?? "") + " " + h.Creator;
            bool isMaster = (imgType ?? "").ToLowerInvariant().Contains("master")
                || Regex.IsMatch(lowerName, @"^(master[-_ ]?(darkflat|flatdark|flat|dark|bias|offset|light)|pp_(flat|dark|bias)_stacked|(flat|dark|bias)_stacked|mf-|md-|mb-|bpm-|ln_reference_light)")
                || (nCombine > 1 && lowerPath.Contains(@"\master"));
            string soft = !isMaster ? "" : (isXisf || sw.ToLowerInvariant().Contains("pixinsight") ? "PixInsight" : (lowerName.Contains("_stacked") ? "Siril" : (Regex.IsMatch(lowerName, @"^(mf-|md-|mb-|bpm-)") ? "APP" : (lowerName.Contains("masteroffset") ? "DSS" : "Master"))));

            if (string.IsNullOrWhiteSpace(filter)) { var m = Regex.Match(baseName, @"(?:^|[_\-\s])(?:FILTER[-_])?(Ha|H-alpha|OIII|O3|SII|S2|Lum|Luminance|Red|Green|Blue|UVIR|IRCut|DualBand|H|O|S|L|R|G|B)(?:$|[_\-\s])", RegexOptions.IgnoreCase); filter = m.Success ? m.Groups[1].Value : "NoFilter"; }
            if (!expSec.HasValue) { double v; var m = Regex.Match(baseName, @"(?:^|[_\-\s])(?:EXPOSURE[-_])?(\d+(?:\.\d+)?)s(?:$|[_\-\s])", RegexOptions.IgnoreCase); if (m.Success && double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v)) expSec = v; }
            string exp = expSec.HasValue ? Math.Round(expSec.Value, 4).ToString("0.####", CultureInfo.InvariantCulture) + "s" : "UnknownExp";
            if (string.IsNullOrWhiteSpace(obj)) obj = "Unknown_Object";
            return new AstroMetadata {
                ObjectName = Clean(obj), Filter = Clean(filter), Exposure = exp, ImageType = imgType ?? "", DateObs = date, RotationAngle = rot, IsMaster = isMaster, MasterSoftware = soft,
                SensorTemp = temp.HasValue ? Math.Round(temp.Value, 1) : (double?)null, Gain = gain.HasValue ? (int)Math.Round(gain.Value) : (int?)null,
                Binning = bin.HasValue && bin.Value >= 1 && bin.Value <= 8 ? (int)Math.Round(bin.Value) : 1, Creator = h.Creator, Combined = nCombine, IsColor = !string.IsNullOrWhiteSpace(h.Text("BAYERPAT", "COLORTYP")), Camera = h.Text("INSTRUME") ?? ""
            };
        }

        // A name that Windows accepts as a folder: no forbidden characters, and no dot or space at the end
        private static string Clean(string s) { s = Regex.Replace(s, @"[\\/:*?""<>|\x00-\x1f]", "_").Trim().TrimEnd('.', ' '); return s == "" ? "Unnamed" : s; }

        // The header decides what a file is. The name and folder are used only when the header doesn't say.
        private static string ClassifyFileCategory(string fullPath, AstroMetadata meta)
        {
            string name = Path.GetFileNameWithoutExtension(fullPath).ToLowerInvariant(), path = fullPath.Replace('/', '\\').ToLowerInvariant(), it = (meta.ImageType ?? "").ToLowerInvariant();
            if (Regex.IsMatch(name, @"^(masterlight|ln_reference_light|composed|starless|rgb_stars|integration|stacked_|livestack)")) return "Processed";
            if (!meta.IsMaster && meta.Combined > 1) return "Processed";
            bool xisf = Path.GetExtension(fullPath).Equals(".xisf", StringComparison.OrdinalIgnoreCase);
            if (xisf && !meta.IsMaster && (meta.Creator ?? "").IndexOf("N.I.N.A", StringComparison.OrdinalIgnoreCase) < 0) return "Processed";
            Func<string, string> kind = t => {
                bool f = t.Contains("flat"), d = t.Contains("dark");
                if (f && d) return "DarkFlat"; if (f) return "Flat"; if (d) return "Dark"; if (t.Contains("bias") || t.Contains("offset") || t.Contains("zero")) return "Bias";
                if (t.Contains("light") || t.Contains("object") || t.Contains("science")) return "Light"; if (t.Contains("snap")) return "Other"; return null;
            };
            string k = kind(it);
            if (k == null) { var m = Regex.Match(name, @"(?:^|[_\-\s])(?:master[-_ ]?|pp_)?(darkflat|flatdark|flat|dark|bias|offset|light)s?(?=$|[_\-\s\d])"); if (m.Success) k = kind(m.Groups[1].Value); }
            if (k == null && Regex.IsMatch(name, @"^mf-")) k = "Flat"; if (k == null && Regex.IsMatch(name, @"^(md-|bpm-)")) k = "Dark"; if (k == null && name.StartsWith("mb-")) k = "Bias";
            if (k == null) k = Regex.IsMatch(path, @"\\(dark ?flats?|flat ?darks?)\\") ? "DarkFlat" : Regex.IsMatch(path, @"\\flats?\\") ? "Flat" : Regex.IsMatch(path, @"\\darks?\\") ? "Dark" : Regex.IsMatch(path, @"\\(bias|biases|offsets?)\\") ? "Bias" : "Light";
            if (k == "Other") return "Other";
            if (k == "Light" && meta.IsMaster) return "Processed";
            return (meta.IsMaster ? "Master" : "Raw") + k;
        }

        private static string ExposureTotals(IEnumerable<ScannedFileItem> files)
        {
            var parts = files.Where(f => f.Category == "RawLight" && !f.IsDuplicate && f.Problem == null).GroupBy(f => FilterKey(f.Meta.Filter))
                .Select(g => { double s = g.Sum(f => Math.Max(0, ParseExpSeconds(f.Meta.Exposure))); string n = g.Key == "H" ? "Ha" : g.Key == "O" ? "OIII" : g.Key == "S" ? "SII" : g.Key == "NOFILTER" ? "No filter" : g.Key; return Tuple.Create(n, s, g.Count()); })
                .Where(x => x.Item2 > 0).OrderByDescending(x => x.Item2).Select(x => x.Item1 + " " + (x.Item2 >= 3600 ? (x.Item2 / 3600).ToString("0.0") + " h" : (x.Item2 / 60).ToString("0") + " min"));
            return string.Join(", ", parts);
        }

        private static readonly Regex PixSuffix = new Regex(@"^(.+?)(?:_(?:c|cc|cfa|d|r|a|n|nb|lps|b|drz|cal|reg|ln))+$", RegexOptions.IgnoreCase);
        private static bool CanBeRebuilt(ScannedFileItem f, HashSet<string> rawStems)
        {
            if (f.Category != "Processed" || !Path.GetExtension(f.FullPath).Equals(".xisf", StringComparison.OrdinalIgnoreCase)) return false;
            var m = PixSuffix.Match(Path.GetFileNameWithoutExtension(f.FullPath));
            return m.Success && rawStems.Contains(m.Groups[1].Value);
        }

        private static TargetAuditRow AnalyzeSingleTargetFolder(string targetDir, bool deep)
        {
            var row = new TargetAuditRow { TargetFolder = Path.GetFileName(targetDir), FullPath = targetDir, HasPIFolder = Directory.GetDirectories(targetDir).Any(d => Path.GetFileName(d).Equals("PI", StringComparison.OrdinalIgnoreCase)) };
            var all = EnumerateSafeAstroFiles(targetDir).ToList();
            var items = new ScannedFileItem[all.Count];
            Parallel.For(0, all.Count, new ParallelOptions { MaxDegreeOfParallelism = deep ? 2 : 6 }, i => {
                var fi = all[i]; var meta = GetAstroMetadata(fi.FullName); string cat = ClassifyFileCategory(fi.FullName, meta);
                items[i] = new ScannedFileItem { FullPath = fi.FullName, SizeBytes = fi.Length, Meta = meta, Category = cat, Problem = cat.StartsWith("Raw") ? ImageCheck.Problem(fi.FullName, deep) : null };
            });
            var seen = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var it in items.OrderBy(x => x.FullPath, StringComparer.OrdinalIgnoreCase)) {
                if (it.Category.StartsWith("Raw")) { string sig = GetDuplicateSignature(it.FullPath, it.Meta), twin; if (seen.TryGetValue(sig, out twin)) { it.IsDuplicate = true; it.TwinPath = twin; } else seen[sig] = it.FullPath; }
                row.TotalSizeBytes += it.SizeBytes; if (it.IsDuplicate) row.DuplicateBytes += it.SizeBytes; row.Files.Add(it);
            }
            var lights = row.Files.Where(f => f.Category == "RawLight").ToList();
            var dates = lights.Where(l => l.Meta.DateObs.HasValue).Select(l => l.Meta.DateObs.Value).OrderBy(d => d).ToList();
            if (dates.Count > 0) { row.MinDate = dates.First(); row.MaxDate = dates.Last(); row.DateRange = row.MinDate.Value.Date == row.MaxDate.Value.Date ? row.MinDate.Value.ToString("yyyy-MM-dd") : string.Format("{0:yyyy-MM-dd} to {1:yyyy-MM-dd}", row.MinDate.Value, row.MaxDate.Value); }
            else row.DateRange = "No Date Header";
            var angles = lights.Where(l => l.Meta.RotationAngle.HasValue).Select(l => Math.Round(l.Meta.RotationAngle.Value % 180.0, 2)).OrderBy(a => a).ToList();
            if (angles.Count > 0) { row.MedianAngle = angles[angles.Count / 2]; row.RotationSummary = string.Format("{0:0.0}° / {1:0.0}°", row.MedianAngle.Value, row.MedianAngle.Value + 180.0); } else row.RotationSummary = "N/A";
            row.LightsSummary = lights.Count + " raw"; row.ExposureSummary = ExposureTotals(row.Files);
            int bad = row.Files.Count(f => f.Problem != null); row.ProblemSummary = bad > 0 ? bad + " damaged" : "";
            var stems = new HashSet<string>(row.Files.Where(f => f.Category == "RawLight").Select(f => Path.GetFileNameWithoutExtension(f.FullPath)), StringComparer.OrdinalIgnoreCase);
            row.IntermediateXisfBytes = row.Files.Where(f => CanBeRebuilt(f, stems)).Sum(f => f.SizeBytes);
            var actions = new List<string>(); if (row.HasPIFolder) actions.Add("Flatten PI"); if (row.DuplicateBytes > 0) actions.Add("Dedupe"); actions.Add("Sort Frames"); row.ActionPlan = string.Join(" + ", actions);
            return row;
        }

        // Works out which raw calibration frames have a master that really matches them
        private void RefreshCleanupInfo()
        {
            double rot = (double)numRotTol.Value; int days = (int)numDateDays.Value; var firsts = new HashSet<string>();
            foreach (var r in _auditRows)
            {
                long bytes = 0;
                Func<string, bool> any = kind => {
                    bool found = false; var masters = MastersFor(r, kind, _auditRows.ToList());
                    foreach (var f in r.Files.Where(x => x.Category == "Raw" + kind && x.Problem == null)) { int l; string n; CalMatch.Best(f, masters, rot, days, _acTempTol, out l, out n); if (l > 0) found = true; if (l == 2 && !f.IsDuplicate && !(kind == "Flat" && chkKeepFlats.Checked && firsts.Add(FlatSets.Key(f)))) bytes += f.SizeBytes; }
                    return found;
                };
                r.CanDeleteFlats = any("Flat"); r.CanDeleteDarks = any("Dark"); r.CanDeleteBiases = any("Bias");
                r.ReclaimableRawCalBytes = bytes;
                Func<string, bool, string> st = (kind, can) => { var raw = r.Files.Count(f => f.Category == "Raw" + kind); var ms = r.Files.Where(f => f.Category == "Master" + kind).ToList(); return ms.Count == 0 && can ? raw + " .fit (Grp Mst)" : FormatCalStatus(raw, ms); };
                r.FlatsStatus = st("Flat", r.CanDeleteFlats); r.DarksStatus = st("Dark", r.CanDeleteDarks); r.BiasStatus = st("Bias", r.CanDeleteBiases);
                r.ReclaimableDisplay = FormatBytes(r.DuplicateBytes + (chkCleanXisf.Checked ? r.IntermediateXisfBytes : 0) + bytes);
            }
        }

        private static List<ScannedFileItem> MastersFor(TargetAuditRow row, string kind, List<TargetAuditRow> rows)
        {
            var own = row.Files.Where(f => f.Category == "Master" + kind);
            // Flats belong to one camera angle, so only the same flat group may share them. Darks and biases can come from any target.
            var others = rows.Where(x => x != row && (kind != "Flat" || (x.FlatGroup ?? "") == (row.FlatGroup ?? ""))).SelectMany(x => x.Files).Where(f => f.Category == "Master" + kind);
            return own.Concat(others).ToList();
        }

        private class PlanOptions { public bool KeepFlats, ShareFlats, Siril, AutoCal, CleanXisf; public double RotTol, TempTol, AcRot, AcTemp, AcExp; public int Days, AcDays; public string Root; public HashSet<string> Ignore; public List<TargetAuditRow> AllRows; public Action<string> Say; }

        private List<PlanItem> BuildArchivePlan(List<TargetAuditRow> selected, PlanOptions o)
        {
            var plan = new List<PlanItem>(); var names = new NameBook(); string stamp = DateTime.Now.ToString("yyyy-MM-dd HHmmss");
            FlatKeeper keeper = null; if (o.KeepFlats && selected.Any(x => x.DeleteMatchedRawCal)) { o.Say("Looking for flats that targets share..."); keeper = new FlatKeeper(selected, o.AllRows, o.Root, o.ShareFlats); }
            var donors = o.AutoCal ? CollectDonorMasters(o.Root, o.Ignore, o.AllRows) : new List<ScannedFileItem>();
            int done = 0;
            foreach (var row in selected)
            {
                o.Say(string.Format("Planning ({0}/{1}): {2}...", ++done, selected.Count, row.TargetFolder));
                string root = row.FullPath, frames = Path.Combine(root, "Frames"), stacked = Path.Combine(root, "Stacked"), masterDir = o.Siril ? Path.Combine(frames, "masters") : Path.Combine(frames, "Master_Cal");
                string hold = Path.Combine(Path.GetDirectoryName(root.TrimEnd('\\', '/')), SafeFiles.HoldingName, stamp, row.TargetFolder);
                if (!Directory.Exists(root)) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = root, Target = row.TargetFolder, Why = "This folder is no longer there. Scan again." }); continue; }
                var planned = new HashSet<string>(StringComparer.OrdinalIgnoreCase); var copied = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

                Action<ScannedFileItem, string, PlanKind, string, bool, bool> add = (f, dest, kind, why, doIt, decide) => {
                    planned.Add(f.FullPath);
                    if (kind == PlanKind.Move && SafeFiles.SamePath(f.FullPath, dest)) return;
                    if (kind == PlanKind.Move && File.Exists(dest) && SafeFiles.SameContent(f.FullPath, dest)) { kind = PlanKind.Remove; why = "Exact copy of a file that is already in the right place"; dest = Path.Combine(hold, "Duplicates", Path.GetFileName(f.FullPath)); }
                    string free = names.Reserve(dest);
                    if (!SafeFiles.SamePath(free, dest) && kind != PlanKind.Remove) why += ". Renamed, because a different file already has that name";
                    plan.Add(new PlanItem { Do = doIt, Decide = decide, Kind = kind, Source = f.FullPath, Dest = free, Target = row.TargetFolder, Why = why, SizeBytes = f.SizeBytes });
                };
                Action<ScannedFileItem, string> copyMaster = (m, why) => {
                    string dest = Path.Combine(masterDir, Path.GetFileName(m.FullPath));
                    if (!copied.Add(m.FullPath) || (File.Exists(dest) && SafeFiles.SameContent(m.FullPath, dest))) return;
                    plan.Add(new PlanItem { Do = true, Kind = PlanKind.Copy, Source = m.FullPath, Dest = names.Reserve(dest), Target = row.TargetFolder, Why = why, SizeBytes = m.SizeBytes });
                };

                var stems = new HashSet<string>(row.Files.Where(f => f.Category == "RawLight" && f.Problem == null && File.Exists(f.FullPath)).Select(f => Path.GetFileNameWithoutExtension(f.FullPath)), StringComparer.OrdinalIgnoreCase);
                var nights = new Dictionary<string, Dictionary<DateTime, string>>(StringComparer.OrdinalIgnoreCase);
                string piPrefix = Path.Combine(root, "PI") + Path.DirectorySeparatorChar;
                // Files that are already where they belong keep their names
                foreach (var f in row.Files.OrderBy(x => x.Meta.DateObs ?? DateTime.MaxValue).ThenBy(x => x.FullPath, StringComparer.OrdinalIgnoreCase))
                {
                    if (!File.Exists(f.FullPath)) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = f.FullPath, Target = row.TargetFolder, Why = "This file is no longer there. Scan again." }); continue; }
                    string fn = Path.GetFileName(f.FullPath); var mt = f.Meta;
                    if (f.Problem != null) { add(f, Path.Combine(root, SafeFiles.DamagedName, fn), PlanKind.Move, "Damaged: " + f.Problem, true, false); continue; }
                    if (f.IsDuplicate && f.TwinPath != null && File.Exists(f.TwinPath) && SafeFiles.SameContent(f.FullPath, f.TwinPath)) { add(f, Path.Combine(hold, "Duplicates", fn), PlanKind.Remove, "Exact copy of " + f.TwinPath.Substring(Math.Min(f.TwinPath.Length, root.Length)).TrimStart('\\', '/'), true, false); continue; }
                    string kind = f.Category.StartsWith("Raw") ? f.Category.Substring(3) : "";
                    if (row.DeleteMatchedRawCal && (kind == "Flat" || kind == "Dark" || kind == "Bias"))
                    {
                        int lv; string miss; var m = CalMatch.Best(f, MastersFor(row, kind, o.AllRows).Where(x => File.Exists(x.FullPath)), o.RotTol, o.Days, o.TempTol, out lv, out miss);
                        string twin = kind == "Flat" && keeper != null && lv > 0 ? keeper.Twin(f) : null;
                        if (lv > 0 && kind == "Flat" && keeper != null && twin == null)
                        {
                            keeper.Keep(f);
                            if (lv == 2 && keeper.Shared)
                            {
                                if (!row.Files.Contains(m)) copyMaster(m, "Master that replaces this target's raw flat files");
                                add(f, keeper.Place(f), PlanKind.Move, "Original flat, kept in the shared folder. " + Path.GetFileName(m.FullPath) + " replaces it here", true, false); continue;
                            }
                        }
                        else if (lv > 0)
                        {
                            string mn = Path.GetFileName(m.FullPath);
                            if (lv == 2 && !row.Files.Contains(m)) copyMaster(m, "Master that replaces this target's raw " + kind.ToLowerInvariant() + " files");
                            add(f, Path.Combine(hold, kind == "Bias" ? "Biases" : kind + "s", fn), PlanKind.Remove, lv == 2 ? "Replaced by " + mn + (kind == "Flat" ? " (same filter, angle and date)" + (twin != null ? ". The original set keeps an exact copy" : "") : kind == "Dark" ? " (same exposure, gain and temperature)" : " (same gain and temperature)") : "May be replaced by " + mn + ", but the " + miss + " could not be checked. Check the box to set it aside", lv == 2, lv == 1);
                            continue;
                        }
                    }
                    if (f.Category == "RawLight") add(f, Path.Combine(o.Siril ? Path.Combine(frames, "lights") : Path.Combine(frames, "Lights", mt.Filter, GetNoonToNoonNightFolder(mt, nights, FilterKey(mt.Filter)), mt.Exposure), fn), PlanKind.Move, "Light frame", true, false);
                    else if (f.Category == "RawFlat") add(f, Path.Combine(o.Siril ? Path.Combine(frames, "flats") : Path.Combine(frames, "Flats", mt.Filter, GetNoonToNoonNightFolder(mt, nights, FilterKey(mt.Filter))), fn), PlanKind.Move, keeper != null && row.DeleteMatchedRawCal ? "Flat frame, kept as an original" : "Flat frame", true, false);
                    else if (f.Category == "RawDarkFlat") add(f, Path.Combine(o.Siril ? Path.Combine(frames, "darkflats") : Path.Combine(frames, "DarkFlats", mt.Exposure), fn), PlanKind.Move, "Dark flat frame", true, false);
                    else if (f.Category == "RawDark") add(f, Path.Combine(o.Siril ? Path.Combine(frames, "darks") : Path.Combine(frames, "Darks", mt.Exposure), fn), PlanKind.Move, "Dark frame", true, false);
                    else if (f.Category == "RawBias") add(f, Path.Combine(o.Siril ? Path.Combine(frames, "biases") : Path.Combine(frames, "Biases"), fn), PlanKind.Move, "Bias frame", true, false);
                    else if (f.Category.StartsWith("Master")) add(f, Path.Combine(masterDir, fn), PlanKind.Move, "Master calibration file", true, false);
                    else if (Regex.IsMatch(fn, @"^(masterLight|LN_Reference_Light)", RegexOptions.IgnoreCase)) add(f, Path.Combine(stacked, fn), PlanKind.Move, "Stacked image", true, false);
                    else if (o.CleanXisf && CanBeRebuilt(f, stems)) add(f, Path.Combine(hold, "PixInsight leftovers", fn), PlanKind.Remove, "PixInsight working file. It can be made again from the raw image, which is kept", true, false);
                    // Every other processed or finished image stays exactly where it is
                }

                if (o.AutoCal) PlanAutoCal(row, o, donors, copyMaster);

                string pi = Directory.GetDirectories(root).FirstOrDefault(d => Path.GetFileName(d).Equals("PI", StringComparison.OrdinalIgnoreCase));
                var projects = Directory.GetDirectories(root).Where(d => d.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)).ToList();
                Action<string, string, string> loose = (src, dest, why) => { if (planned.Add(src)) plan.Add(new PlanItem { Do = true, Kind = PlanKind.Move, Source = src, Dest = names.Reserve(dest), Target = row.TargetFolder, Why = why, SizeBytes = new FileInfo(src).Length }); };
                if (pi != null)
                {
                    foreach (string sub in Directory.GetDirectories(pi))
                        if (sub.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)) projects.Add(sub);
                        else if (Path.GetFileName(sub).StartsWith("Stacked", StringComparison.OrdinalIgnoreCase)) foreach (string x in Directory.GetFiles(sub, "*", System.IO.SearchOption.AllDirectories)) if (x.IndexOf(".pxiproject", StringComparison.OrdinalIgnoreCase) < 0) loose(x, Path.Combine(root, x.Substring(pi.Length).TrimStart('\\', '/')), "Taken out of the PI folder");
                    foreach (string x in Directory.GetFiles(pi)) loose(x, Path.Combine(root, Path.GetFileName(x)), "Taken out of the PI folder");
                }
                foreach (string d in projects) plan.Add(new PlanItem { Do = true, Kind = PlanKind.Folder, Source = d, Dest = names.Reserve(Path.Combine(root, "PI_Projects", Path.GetFileName(d))), Target = row.TargetFolder, Why = "PixInsight project, moved as a whole" });
            }
            return plan;
        }

        private void PlanAutoCal(TargetAuditRow row, PlanOptions o, List<ScannedFileItem> donors, Action<ScannedFileItem, string> copyMaster)
        {
            var lights = row.Files.Where(x => x.Category == "RawLight").ToList(); if (lights.Count == 0) return;
            var haveF = new HashSet<string>(row.Files.Where(x => x.Category == "MasterFlat").Select(m => FilterKey(m.Meta.Filter)));
            foreach (string nf in lights.Select(l => FilterKey(l.Meta.Filter)).Where(x => x != "NOFILTER").Distinct())
            {
                if (haveF.Contains(nf)) continue;
                var b = donors.Where(m => m.Category == "MasterFlat" && FilterKey(m.Meta.Filter) == nf)
                    .Where(m => !row.MedianAngle.HasValue || !m.Meta.RotationAngle.HasValue || AngularDiff(row.MedianAngle.Value, m.Meta.RotationAngle.Value) <= o.AcRot)
                    .Where(m => !row.MinDate.HasValue || !m.Meta.DateObs.HasValue || Math.Abs((row.MinDate.Value - m.Meta.DateObs.Value).TotalDays) <= o.AcDays)
                    .OrderBy(m => row.MinDate.HasValue && m.Meta.DateObs.HasValue ? Math.Abs((row.MinDate.Value - m.Meta.DateObs.Value).TotalDays) : 9999.0).FirstOrDefault();
                if (b != null) copyMaster(b, "AutoCal: this target has no master flat for filter " + nf); else o.Say("  [AutoCal] " + row.TargetFolder + ": no matching master flat for filter " + nf);
            }
            var haveD = new HashSet<string>(row.Files.Where(x => x.Category == "MasterDark").Select(m => m.Meta.Exposure));
            double? t = lights.Select(l => l.Meta.SensorTemp).FirstOrDefault(x => x.HasValue); int? g = lights.Select(l => l.Meta.Gain).FirstOrDefault(x => x.HasValue);
            foreach (string ne in lights.Select(l => l.Meta.Exposure).Distinct())
            {
                if (haveD.Contains(ne)) continue; double sec = ParseExpSeconds(ne);
                var b = donors.Where(m => m.Category == "MasterDark").Where(m => { double ds = ParseExpSeconds(m.Meta.Exposure); return (m.Meta.Exposure == ne || (sec > 0 && ds > 0 && Math.Abs(ds - sec) / sec * 100.0 <= o.AcExp)) && (!t.HasValue || !m.Meta.SensorTemp.HasValue || Math.Abs(t.Value - m.Meta.SensorTemp.Value) <= o.AcTemp) && (!g.HasValue || !m.Meta.Gain.HasValue || g.Value == m.Meta.Gain.Value); })
                    .OrderBy(m => Math.Abs(ParseExpSeconds(m.Meta.Exposure) - sec)).FirstOrDefault();
                if (b != null) copyMaster(b, "AutoCal: this target has no master dark for " + ne); else o.Say("  [AutoCal] " + row.TargetFolder + ": no matching master dark for " + ne);
            }
            if (!row.Files.Any(x => x.Category == "MasterBias")) { var b = donors.FirstOrDefault(m => m.Category == "MasterBias" && (!g.HasValue || !m.Meta.Gain.HasValue || g.Value == m.Meta.Gain.Value)); if (b != null) copyMaster(b, "AutoCal: this target has no master bias"); }
        }

        private static List<ScannedFileItem> CollectDonorMasters(string archiveRoot, HashSet<string> ignore, List<TargetAuditRow> rows)
        {
            var pool = rows.SelectMany(r => r.Files).Where(f => f.Category.StartsWith("Master") && File.Exists(f.FullPath)).ToList();
            if (Directory.Exists(archiveRoot))
                foreach (string dir in Directory.GetDirectories(archiveRoot).Where(d => ignore.Contains(Path.GetFileName(d))))
                    foreach (var fi in EnumerateSafeAstroFiles(dir)) { var m = GetAstroMetadata(fi.FullName); string c = ClassifyFileCategory(fi.FullName, m); if (c.StartsWith("Master")) pool.Add(new ScannedFileItem { FullPath = fi.FullName, SizeBytes = fi.Length, Meta = m, Category = c }); }
            return pool;
        }

        // Continues the night numbers that are already in the project. Lights and flats of one filter share them, as in AstroPull.
        // Empty Night folders don't count. When moves is given, nights after an empty one move up, and moves lists the folders that change.
        private static void SeedNights(string root, string filter, Dictionary<string, Dictionary<DateTime, string>> map, string key, List<Tuple<string, string>> moves = null)
        {
            if (map.ContainsKey(key)) return;
            var d = new Dictionary<DateTime, string>(); map[key] = d;
            var found = new[] { "Lights", "Flats" }.Select(kind => Path.Combine(root, "Frames", kind, filter)).Where(x => Directory.Exists(x)).SelectMany(x => Directory.GetDirectories(x, "Night_*"))
                .Select(n => new { Path = n, No = NightNumber(Path.GetFileName(n)) }).Where(n => n.No > 0)
                .Select(n => new { n.Path, n.No, Full = Directory.EnumerateFiles(n.Path, "*", System.IO.SearchOption.AllDirectories).Any() }).ToList();
            var full = new HashSet<int>(found.Where(x => x.Full).Select(x => x.No)); var empty = new HashSet<int>(found.Where(x => !full.Contains(x.No)).Select(x => x.No));
            foreach (var x in found.Where(x => x.Full).OrderBy(x => x.No).ToList())
            {
                int no = moves == null ? x.No : x.No - empty.Count(e => e < x.No); string label = "Night_" + no;
                if (no != x.No) moves.Add(Tuple.Create(x.Path, Path.Combine(Path.GetDirectoryName(x.Path), label)));
                // The night of a folder is the one most of its files are from, so a stray file can't change it
                var day = EnumerateSafeAstroFiles(x.Path).Select(f => GetAstroMetadata(f.FullName).DateObs).Where(o => o.HasValue).GroupBy(o => o.Value.AddHours(-12).Date).OrderByDescending(g => g.Count()).ThenBy(g => g.Key).Select(g => (DateTime?)g.Key).FirstOrDefault();
                bool taken = d.ContainsValue(label);
                if (day.HasValue && !d.ContainsKey(day.Value) && !taken) d[day.Value] = label;
                else if (!taken) d[DateTime.MinValue.AddDays(no)] = label; // keeps the number from being used for another night
            }
        }

        // Copies of a target folder inside its own Frames folder
        private static List<string> ExtraTargets(string root)
        {
            string frames = Path.Combine(root, "Frames"); if (!Directory.Exists(frames)) return new List<string>();
            return Directory.GetDirectories(frames).Where(d => NameKey(Path.GetFileName(d)) == NameKey(Path.GetFileName(root))).ToList();
        }
        private static bool Inside(string path, string dir) { return path.StartsWith(dir.TrimEnd('\\', '/') + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase); }
        private static int NightNumber(string name) { var m = Regex.Match(name ?? "", @"^Night_(\d{1,5})$", RegexOptions.IgnoreCase); return m.Success ? int.Parse(m.Groups[1].Value) : 0; }

        private List<PlanItem> BuildSessionPlan(List<FileInfo> lights, string dest, bool copyL, bool siril, bool autoM, double tempTol, bool deep, List<Tuple<string[], bool>> darkSets, string[] flats, bool copyF, string[] biases, bool copyB, Action<string> say, out List<string> roots)
        {
            var plan = new List<PlanItem>(); var names = new NameBook(); _destSigCache.Clear(); lock (_rootCache) _rootCache.Clear();
            var renamed = new List<Tuple<string, string>>(); var info = new Dictionary<string, List<AstroMetadata>>(StringComparer.OrdinalIgnoreCase); var nights = new Dictionary<string, Dictionary<DateTime, string>>(StringComparer.OrdinalIgnoreCase);
            Action<string, string, bool, string, string> put = (src, to, copy, target, why) => {
                long size = new FileInfo(src).Length;
                if (SafeFiles.SamePath(src, to)) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = src, Target = target, Why = "Already in the right place", SizeBytes = size }); return; }
                if (File.Exists(to) && SafeFiles.SameContent(src, to)) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = src, Target = target, Why = "An identical file is already in the project", SizeBytes = size }); return; }
                string free = names.Reserve(to);
                plan.Add(new PlanItem { Do = true, Kind = copy ? PlanKind.Copy : PlanKind.Move, Source = src, Dest = free, Target = target, Why = why + (SafeFiles.SamePath(free, to) ? "" : ". Renamed, because a different file already has that name"), SizeBytes = size });
            };
            int n = 0;
            foreach (var x in lights.Select(f => new { F = f, M = GetAstroMetadata(f.FullName) }).OrderBy(x => x.M.DateObs ?? DateTime.MaxValue).ThenBy(x => x.F.Name))
            {
                if (++n % 10 == 0) say(string.Format("Checking {0} of {1}...", n, lights.Count));
                string cat = ClassifyFileCategory(x.F.FullName, x.M), src = x.F.FullName;
                if (cat != "RawLight") { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = src, Target = x.M.ObjectName, Why = cat.StartsWith("Raw") || cat.StartsWith("Master") ? "This is a calibration file. Add it under Calibration Files" : "This is not a raw light frame", SizeBytes = x.F.Length }); continue; }
                string bad = ImageCheck.Problem(src, deep);
                if (bad != null) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = src, Target = x.M.ObjectName, Why = "Damaged: " + bad, SizeBytes = x.F.Length }); continue; }
                string root = GetObjectProjectRoot(dest, x.M.ObjectName), lightsDir = Path.Combine(root, "Frames", "Lights", x.M.Filter), key = root + "|" + FilterKey(x.M.Filter);
                if (!info.ContainsKey(root)) info[root] = new List<AstroMetadata>(); info[root].Add(x.M);
                if (!siril) SeedNights(root, x.M.Filter, nights, key, renamed);
                string dir = siril ? Path.Combine(root, "Frames", "lights") : Path.Combine(lightsDir, GetNoonToNoonNightFolder(x.M, nights, key), x.M.Exposure);
                string sig = GetDuplicateSignature(src, x.M); var sigs = GetDestSignatures(dir);
                if (!SafeFiles.SamePath(Path.Combine(dir, x.F.Name), src) && !sigs.Add(sig)) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = src, Target = x.M.ObjectName, Why = "This image is already in the project", SizeBytes = x.F.Length }); continue; }
                put(src, Path.Combine(dir, x.F.Name), copyL && !Inside(src, root), x.M.ObjectName, "Light frame, " + x.M.Filter + ", " + x.M.Exposure);
            }
            roots = info.Keys.ToList(); var rootList = roots;

            Action<string, string, bool, Func<AstroMetadata, List<AstroMetadata>, string>, Func<AstroMetadata, string, string>> cal = (file, label, copy, mismatch, sub) => {
                if (!File.Exists(file)) return; var m = GetAstroMetadata(file); string last = null, why = "No light frames were queued";
                var fits = rootList.Where(rt => { string w = autoM ? mismatch(m, info[rt]) : null; if (w != null) why = w; return w == null; }).ToList();
                if (fits.Count == 0) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = file, Target = "", Why = label + " not used: " + why, SizeBytes = new FileInfo(file).Length }); return; }
                last = fits[fits.Count - 1];
                // Every project gets a copy, and only the last one gets the original when moving was chosen
                foreach (string rt in fits)
                {
                    // A flat that is already somewhere under this filter is not added a second time
                    string had = label == "Flat" && !siril ? Path.Combine(rt, "Frames", "Flats", m.Filter) : null;
                    if (had != null && Directory.Exists(had) && Directory.EnumerateFiles(had, Path.GetFileName(file), System.IO.SearchOption.AllDirectories).Any(x => !SafeFiles.SamePath(x, file) && FlatSets.Same(x, file))) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = file, Target = Path.GetFileName(rt), Why = "An identical file is already in the project", SizeBytes = new FileInfo(file).Length }); continue; }
                    put(file, Path.Combine(rt, sub(m, rt), Path.GetFileName(file)), copy || rt != last, Path.GetFileName(rt), label);
                }
            };
            Func<AstroMetadata, List<AstroMetadata>, string> gt = (m, ls) => m.Gain.HasValue && ls.Any(l => l.Gain.HasValue) && !ls.Any(l => l.Gain == m.Gain) ? "gain " + m.Gain + " does not match" : m.SensorTemp.HasValue && ls.Any(l => l.SensorTemp.HasValue) && !ls.Any(l => l.SensorTemp.HasValue && Math.Abs(l.SensorTemp.Value - m.SensorTemp.Value) <= tempTol) ? "temperature " + m.SensorTemp + "°C does not match" : null;
            foreach (var set in darkSets) foreach (string d in set.Item1) cal(d, "Dark", set.Item2, (m, ls) => !ls.Any(l => l.Exposure == m.Exposure) ? "no lights with exposure " + m.Exposure : gt(m, ls), (m, rt) => siril ? Path.Combine("Frames", m.IsMaster ? "masters" : "darks") : Path.Combine("Frames", "Darks", m.Exposure));
            foreach (string f in flats.Where(File.Exists).Select(x => new { P = x, D = GetAstroMetadata(x).DateObs ?? DateTime.MaxValue }).OrderBy(x => x.D).ThenBy(x => x.P, StringComparer.OrdinalIgnoreCase).Select(x => x.P)) cal(f, "Flat", copyF, (m, ls) => !ls.Any(l => FilterKey(l.Filter) == FilterKey(m.Filter)) ? "no lights with filter " + m.Filter : null, (m, rt) => {
                if (siril) return Path.Combine("Frames", m.IsMaster ? "masters" : "flats"); if (m.IsMaster) return Path.Combine("Frames", "Flats", m.Filter);
                string key = rt + "|" + FilterKey(m.Filter); SeedNights(rt, m.Filter, nights, key, renamed); return Path.Combine("Frames", "Flats", m.Filter, GetNoonToNoonNightFolder(m, nights, key));
            });
            foreach (string b in biases) cal(b, "Bias", copyB, (m, ls) => null, (m, rt) => siril ? Path.Combine("Frames", m.IsMaster ? "masters" : "biases") : Path.Combine("Frames", "Biases"));
            // An extra copy of the target inside its own Frames folder: everything in it goes where it belongs
            string stamp = DateTime.Now.ToString("yyyy-MM-dd HHmmss");
            foreach (string rt in rootList) foreach (string extra in ExtraTargets(rt))
            {
                string leaf = Path.GetFileName(rt), hold = Path.Combine(Path.GetDirectoryName(rt) ?? rt, SafeFiles.HoldingName, stamp, leaf, "Duplicates");
                var moving = new HashSet<string>(plan.Where(p => p.Do && p.Kind == PlanKind.Move).Select(p => p.Source), StringComparer.OrdinalIgnoreCase);
                foreach (string f in Directory.GetFiles(extra, "*", System.IO.SearchOption.AllDirectories).OrderBy(x => x, StringComparer.OrdinalIgnoreCase))
                {
                    if (moving.Contains(f) || Path.GetFileName(f).Equals("astrobin_acquisitions.csv", StringComparison.OrdinalIgnoreCase)) continue;
                    if (plan.Any(p => p.Source.Equals(f, StringComparison.OrdinalIgnoreCase) && (p.Kind == PlanKind.Copy || (p.Why ?? "").StartsWith("Damaged")))) continue;
                    plan.RemoveAll(p => p.Kind == PlanKind.Skip && p.Source.Equals(f, StringComparison.OrdinalIgnoreCase));
                    string to = Path.Combine(rt, f.Substring(extra.Length).TrimStart('\\', '/')); long size = new FileInfo(f).Length;
                    if (!siril && IsAstroFile(f))
                    {
                        var m = GetAstroMetadata(f); string cat = ClassifyFileCategory(f, m), key = rt + "|" + FilterKey(m.Filter);
                        if (cat == "RawLight" || cat == "RawFlat")
                        {
                            SeedNights(rt, m.Filter, nights, key, renamed); string night = GetNoonToNoonNightFolder(m, nights, key);
                            to = cat == "RawFlat" ? Path.Combine(rt, "Frames", "Flats", m.Filter, night, Path.GetFileName(f)) : Path.Combine(rt, "Frames", "Lights", m.Filter, night, m.Exposure, Path.GetFileName(f));
                        }
                    }
                    if (File.Exists(to) && FlatSets.Same(f, to)) plan.Add(new PlanItem { Do = true, Kind = PlanKind.Remove, Source = f, Dest = names.Reserve(Path.Combine(hold, Path.GetFileName(f))), Target = leaf, Why = "Exact copy of a file that is already in the right place", SizeBytes = size });
                    else put(f, to, false, leaf, "Taken out of an extra " + leaf + " folder inside Frames");
                }
            }
            // Nights that move up because an earlier Night folder was empty: take the files that were not queued along
            var handled = new HashSet<string>(plan.Where(p => p.Do && p.Kind == PlanKind.Move).Select(p => p.Source), StringComparer.OrdinalIgnoreCase);
            foreach (var mv in renamed) foreach (string f in Directory.GetFiles(mv.Item1, "*", System.IO.SearchOption.AllDirectories))
            {
                if (!handled.Add(f)) continue;
                plan.RemoveAll(p => p.Kind == PlanKind.Skip && p.Source.Equals(f, StringComparison.OrdinalIgnoreCase));
                put(f, Path.Combine(mv.Item2, f.Substring(mv.Item1.Length).TrimStart('\\', '/')), false, Path.GetFileName(rootList.FirstOrDefault(x => Inside(f, x)) ?? ""), "Becomes " + Path.GetFileName(mv.Item2) + ", because an earlier Night folder is empty");
            }
            return plan;
        }

        // Carries out the checked lines. Never overwrites, records every step for Undo, and reports every failure.
        private static int ExecutePlan(List<PlanItem> plan, UndoRedoManager undo, Action<string> log, Action<int> progress, out int ok)
        {
            int failed = 0, i = 0; ok = 0; AsideLog.Last.Clear();
            Action<string> ensure = null;
            ensure = d => { if (Directory.Exists(d)) return; string p = Path.GetDirectoryName(d); if (!string.IsNullOrEmpty(p)) ensure(p); Directory.CreateDirectory(d); undo.Add(OpType.MakeFolder, null, d); };
            foreach (var it in plan.Where(x => x.Do && x.Kind != PlanKind.Skip).OrderBy(x => (int)x.Kind))
            {
                try
                {
                    if (it.Kind == PlanKind.Folder)
                    {
                        if (!Directory.Exists(it.Source)) throw new IOException("the folder is no longer there");
                        if (Directory.Exists(it.Dest) || File.Exists(it.Dest)) throw new IOException("something with that name is already there");
                        ensure(Path.GetDirectoryName(it.Dest)); Directory.Move(it.Source, it.Dest); undo.Add(OpType.MoveFolder, it.Source, it.Dest);
                    }
                    else
                    {
                        if (!File.Exists(it.Source)) throw new IOException("the file is no longer there");
                        ensure(Path.GetDirectoryName(it.Dest));
                        if (it.Kind == PlanKind.Copy) { SafeFiles.Copy(it.Source, it.Dest, false); undo.Add(OpType.CopyFile, it.Source, it.Dest); }
                        else
                        {
                            SafeFiles.Move(it.Source, it.Dest); undo.Add(OpType.MoveFile, it.Source, it.Dest);
                            if (it.Kind == PlanKind.Remove || InFolder(it.Dest, SkyCheck.FolderName) || InFolder(it.Dest, SkyCheck.RejectedName) || InFolder(it.Dest, SafeFiles.DamagedName)) AsideLog.Add(it.Dest, it.Source, (it.Why ?? "").Replace(". Check the box to set it aside", "").Replace(". Check the box to move it", ""), it.Target);
                        }
                    }
                    ok++;
                }
                catch (Exception ex) { failed++; log("  [FAILED] " + it.Source + ": " + ex.Message); }
                if (++i % 5 == 0) progress(i);
            }
            progress(i);
            return failed;
        }

        private static int PruneEmptyDirectories(string rootDir, UndoRedoManager undo, bool countOnly = false)
        {
            int n = 0; var junk = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "thumbs.db", "desktop.ini", ".ds_store" };
            foreach (string dir in Directory.GetDirectories(rootDir))
            {
                string name = Path.GetFileName(dir);
                if (name.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase) || (File.GetAttributes(dir) & FileAttributes.ReparsePoint) != 0) continue;
                int inner = PruneEmptyDirectories(dir, undo, countOnly); n += inner;
                if (name.Equals("Stacked", StringComparison.OrdinalIgnoreCase)) continue;
                var files = Directory.GetFiles(dir); int subs = Directory.GetDirectories(dir).Length;
                bool empty = files.All(f => junk.Contains(Path.GetFileName(f))) && (subs == 0 || (countOnly && Directory.GetDirectories(dir).All(d => WouldPrune(d, junk))));
                if (!empty) continue;
                if (countOnly) { n++; continue; }
                try { foreach (string j in files) { File.SetAttributes(j, FileAttributes.Normal); File.Delete(j); } new DirectoryInfo(dir).Attributes = FileAttributes.Normal; Directory.Delete(dir, false); undo.Add(OpType.RemoveFolder, dir, null); n++; } catch { }
            }
            return n;
        }
        private static bool WouldPrune(string dir, HashSet<string> junk)
        {
            string name = Path.GetFileName(dir);
            if (name.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase) || name.Equals("Stacked", StringComparison.OrdinalIgnoreCase)) return false;
            return Directory.GetFiles(dir).All(f => junk.Contains(Path.GetFileName(f))) && Directory.GetDirectories(dir).All(d => WouldPrune(d, junk));
        }

        private bool EnoughSpace(List<PlanItem> plan)
        {
            foreach (var g in plan.Where(p => p.Do && p.Dest != null && (p.Kind == PlanKind.Copy || !SafeFiles.SameDrive(p.Source, p.Dest))).GroupBy(p => Path.GetPathRoot(Path.GetFullPath(p.Dest)), StringComparer.OrdinalIgnoreCase))
            {
                try { var di = new DriveInfo(g.Key); long need = g.Sum(p => p.SizeBytes); if (di.AvailableFreeSpace < need + 104857600) { NightBox.Show(this, "There isn't enough free space on " + g.Key + ".\n\nNeeded: " + FormatBytes(need) + "\nFree: " + FormatBytes(di.AvailableFreeSpace) + "\n\nNothing has been changed.", "Not Enough Space", MessageBoxButtons.OK, MessageBoxIcon.Warning); return false; } }
                catch (ArgumentException) { } // network folder: Windows does not report its free space this way
            }
            return true;
        }

        // Shows the plan, and returns true only when the user agreed to it
        private bool Review(List<PlanItem> plan, bool dry, string root)
        {
            if (AutoAnswer != null) return AutoAnswer(plan) && !dry;
            using (var d = new ReviewDialog(plan, dry, root)) return d.ShowDialog(this) == DialogResult.OK && !dry;
        }
        public Func<List<PlanItem>, bool> AutoAnswer; // used by automated tests

        private async Task RunOrganizerAsync()
        {
            SaveAppSettings(); string dest = txtDest.Text.Trim();
            if ((_lightFolders.Count == 0 && _lightFilesList.Count == 0) || string.IsNullOrWhiteSpace(dest)) { NightBox.Show("Select Lights and a Destination Folder.", "Missing Input", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
            txtLog.Clear(); var lights = GetQueuedLightItems(); if (lights.Count == 0) { Log(txtLog, "No .fit/.fits/.fts/.xisf files found."); return; }
            btnRun.Enabled = false; progressBar.Value = 0;
            try
            {
                bool dry = chkDryRun.Checked, siril = rbNewSiril.Checked, copyL = chkCopyLights.Checked, autoM = chkAutoMatchCal.Checked, cf = chkCopyFlats.Checked, cb = chkCopyBiases.Checked, deep = chkDeepNew.Checked, csv = chkNewAbCsv.Checked; double tol = (double)numDarkTempTol.Value;
                var sets = _darkRows.Select(r => Tuple.Create(r.Files, r.CopyCheckBox.Checked)).ToList(); var flats = _flatFiles; var biases = _biasFiles;
                List<string> roots = null; string before = lblQueueSummary.Text; var queued = _lightFolders.Where(x => Directory.Exists(x)).Select(x => Path.GetFullPath(x)).ToList();
                Log(txtLog, "Working out what goes where. Nothing is being changed yet...");
                var plan = await Task.Run(() => BuildSessionPlan(lights, dest, copyL, siril, autoM, tol, deep, sets, flats, cf, biases, cb, s => BeginInvoke(new Action(() => lblQueueSummary.Text = s)), out roots));
                lblQueueSummary.Text = before;
                foreach (var p in plan.Where(x => x.Kind == PlanKind.Skip)) Log(txtLog, "  [LEFT] " + Path.GetFileName(p.Source) + ": " + p.Why);
                if (plan.Count > 0 && plan.All(p => p.Kind == PlanKind.Skip && p.Why == "Already in the right place")) { Log(txtLog, "Every file is already in the right place."); if (AutoAnswer == null) NightBox.Show(this, "Every file is already in the right place. There is nothing to change.", "Nothing to Do", MessageBoxButtons.OK, MessageBoxIcon.Information); return; }
                foreach (string rt in roots) Log(txtLog, "  [TARGET] " + (Directory.Exists(rt) ? "Using the existing folder " : "New folder ") + rt);
                if (!Review(plan, dry, dest)) { Log(txtLog, dry ? "Dry run finished. Nothing was changed." : "Cancelled. Nothing was changed."); return; }
                if (!EnoughSpace(plan)) return;
                int ok = 0, failed = 0; progressBar.Maximum = Math.Max(1, plan.Count(p => p.Do));
                _newUndoMgr.Begin("Sort " + plan.Count(p => p.Do) + " file(s)");
                try
                {
                    await Task.Run(() => {
                        failed = ExecutePlan(plan, _newUndoMgr, s => Log(txtLog, s), v => BeginInvoke(new Action(() => progressBar.Value = v)), out ok);
                        try { CleanAfterSort(plan, roots, queued, _newUndoMgr, s => Log(txtLog, s)); } catch (Exception ex) { Log(txtLog, "  Some empty folders could not be removed: " + ex.Message); }
                        foreach (string rt in roots.Where(Directory.Exists))
                        {
                            string work = Path.Combine(rt, siril ? Path.Combine("Frames", "process") : "Stacked"); if (!Directory.Exists(work)) { Directory.CreateDirectory(work); _newUndoMgr.Add(OpType.MakeFolder, null, work); }
                            try { if (siril) { GenerateSirilScript(Path.Combine(rt, "Frames")); Log(txtLog, "  [SIRIL] Wrote Siril_Preprocess.ssf in " + Path.GetFileName(rt) + "\\Frames"); } if (csv) { WriteAstroBinCsvForFolder(rt); Log(txtLog, "  [AstroBin CSV] Saved astrobin_acquisitions.csv in " + Path.GetFileName(rt)); } }
                            catch (Exception ex) { failed++; Log(txtLog, "  [FAILED] " + rt + ": " + ex.Message); }
                        }
                    });
                }
                finally { _newUndoMgr.End(); RefreshArrowButtons(); }
                Finish(txtLog, ok, failed, plan.Count(p => p.Do && p.Kind == PlanKind.Remove && !File.Exists(p.Source)));
            }
            catch (Exception ex) { Log(txtLog, "Stopped: " + ex.Message); NightBox.Show(this, "Something went wrong, so AstroTidy stopped:\n\n" + ex.Message + "\n\nUse Undo to put back anything that was already moved.", "Stopped", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
            finally { btnRun.Enabled = true; }
        }

        private void Finish(TextBox log, int ok, int failed, int aside)
        {
            Log(log, string.Format("Done: {0:N0} file(s) handled, {1:N0} failed{2}.", ok, failed, aside > 0 ? ", " + aside.ToString("N0") + " of them set aside" : ""));
            if (aside > 0) Log(log, "The files that were set aside are in the \"" + SafeFiles.HoldingName + "\" folder. Click Review Removed Files to look at them, put them back or send them to the Recycle Bin.");
            if (failed > 0 && AutoAnswer == null) NightBox.Show(this, failed + " item(s) could not be changed and are still where they were.\n\nThe log lists each one and the reason.", "Finished With Problems", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }

        private async Task ExecuteArchiveReorganizationAsync()
        {
            dgvAudit.EndEdit();
            var selected = _auditRows.Where(r => r.Include).OrderBy(r => r.MinDate ?? DateTime.MaxValue).ThenBy(r => r.TargetFolder).ToList();
            if (selected.Count == 0) { NightBox.Show("No target rows checked.", "Nothing Selected", MessageBoxButtons.OK, MessageBoxIcon.Information); return; }
            if (chkAutoCal.Checked && AutoAnswer == null && !ShowAutoCalDialog(false)) return;
            btnExecuteArchive.Enabled = btnScanArchive.Enabled = false; pbArchive.Value = 0; bool rescan = false;
            string summary = lblStorageSummary.Text;
            try
            {
                bool dry = chkArchiveDryRun.Checked, siril = rbArchSiril.Checked, prune = chkPruneEmpty.Checked, csv = chkArchAbCsv.Checked; string root = txtArchiveRoot.Text.Trim();
                var o = new PlanOptions { KeepFlats = chkKeepFlats.Checked, ShareFlats = cmbKeepFlats.SelectedIndex == 0, Siril = siril, AutoCal = chkAutoCal.Checked, CleanXisf = chkCleanXisf.Checked, RotTol = (double)numRotTol.Value, Days = (int)numDateDays.Value, TempTol = _acTempTol, AcRot = _acRotTol, AcTemp = _acTempTol, AcExp = _acExpPct, AcDays = _acMaxDays, Root = root, Ignore = IgnoreSet(), AllRows = _auditRows.ToList(),
                    Say = s => BeginInvoke(new Action(() => { if (s.StartsWith("  ")) Log(txtArchiveLog, s); else lblStorageSummary.Text = s; })) };
                Log(txtArchiveLog, "Working out what goes where. Nothing is being changed yet...");
                var plan = await Task.Run(() => BuildArchivePlan(selected, o));
                lblStorageSummary.Text = summary;
                if (plan.Count == 0 && AutoAnswer == null) { NightBox.Show(this, "Everything is already in the right place. There is nothing to change.", "Nothing to Do", MessageBoxButtons.OK, MessageBoxIcon.Information); return; }
                if (!Review(plan, dry, root)) { Log(txtArchiveLog, dry ? "Dry run finished. Nothing was changed." : "Cancelled. Nothing was changed."); return; }
                if (!EnoughSpace(plan)) return;
                int ok = 0, failed = 0; pbArchive.Maximum = Math.Max(1, plan.Count(p => p.Do)); rescan = true;
                _archUndoMgr.Begin("Reorganize " + selected.Count + " target(s)");
                try
                {
                    await Task.Run(() => {
                        failed = ExecutePlan(plan, _archUndoMgr, s => Log(txtArchiveLog, s), v => BeginInvoke(new Action(() => pbArchive.Value = v)), out ok);
                        foreach (var row in selected.Where(r => Directory.Exists(r.FullPath)))
                        {
                            try
                            {
                                if (prune) { int n = PruneEmptyDirectories(row.FullPath, _archUndoMgr); if (n > 0) Log(txtArchiveLog, "  Removed " + n + " empty folder(s) from " + row.TargetFolder); }
                                if (siril) GenerateSirilScript(Path.Combine(row.FullPath, "Frames")); if (csv) { WriteAstroBinCsvForFolder(row.FullPath); Log(txtArchiveLog, "  [AstroBin CSV] Saved astrobin_acquisitions.csv in " + row.TargetFolder); }
                                DateTime? stampDate = row.MinDate ?? row.MaxDate;
                                if (stampDate.HasValue) { foreach (string d in Directory.GetDirectories(row.FullPath, "*", System.IO.SearchOption.AllDirectories).OrderByDescending(x => x.Length)) ForceFolderTimestamp(d, stampDate.Value); ForceFolderTimestamp(row.FullPath, stampDate.Value); }
                            }
                            catch (Exception ex) { failed++; Log(txtArchiveLog, "  [FAILED] " + row.TargetFolder + ": " + ex.Message); }
                        }
                        if (Directory.Exists(root)) foreach (string d in Directory.GetDirectories(root)) if (o.Ignore.Contains(Path.GetFileName(d)) || Path.GetFileName(d) == SafeFiles.HoldingName || Path.GetFileName(d) == FlatSets.SharedName) ForceFolderTimestamp(d, new DateTime(2000, 1, 1));
                    });
                }
                finally { _archUndoMgr.End(); RefreshArrowButtons(); }
                Finish(txtArchiveLog, ok, failed, plan.Count(p => p.Do && p.Kind == PlanKind.Remove && !File.Exists(p.Source)));
            }
            catch (Exception ex) { Log(txtArchiveLog, "Stopped: " + ex.Message); if (AutoAnswer == null) NightBox.Show(this, "Something went wrong, so AstroTidy stopped:\n\n" + ex.Message + "\n\nUse Undo to put back anything that was already moved.", "Stopped", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
            finally
            {
                btnScanArchive.Enabled = true;
                if (rescan) { _auditRows.Clear(); lblStorageSummary.Text = "Click 'Scan & Audit' to see the new layout."; } else btnExecuteArchive.Enabled = _auditRows.Count > 0;
            }
            if (rescan) OfferRemovedReview();
        }

        private HashSet<string> IgnoreSet() { return new HashSet<string>(txtIgnoreFolders.Text.Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(x => x.Trim()), StringComparer.OrdinalIgnoreCase); }

        private void PruneNow()
        {
            string r = txtArchiveRoot.Text.Trim(); if (!Directory.Exists(r)) return; var ign = IgnoreSet();
            var dirs = Directory.GetDirectories(r).Where(d => !ign.Contains(Path.GetFileName(d)) && Path.GetFileName(d) != SafeFiles.HoldingName && !d.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)).ToList();
            int n = dirs.Sum(d => PruneEmptyDirectories(d, null, true));
            if (n == 0) { NightBox.Show(this, "There are no empty folders to remove.", "Nothing to Remove"); return; }
            if (NightBox.Show(this, "Remove " + n + " empty folder(s)?\n\nOnly folders without any files are removed. Undo puts them back.", "Remove Empty Folders", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;
            _archUndoMgr.Begin("Remove empty folders"); int done = 0;
            try { foreach (string d in dirs) done += PruneEmptyDirectories(d, _archUndoMgr); } finally { _archUndoMgr.End(); RefreshArrowButtons(); }
            Log(txtArchiveLog, "Removed " + done + " empty folder(s).");
        }

        private bool _showRemovedAfter = true;

        private static bool InFolder(string file, string name) { return (file.Replace('/', '\\')).IndexOf("\\" + name + "\\", StringComparison.OrdinalIgnoreCase) >= 0; }

        private List<RemovedItem> FindRemoved(string root, IEnumerable<string> last)
        {
            var known = AsideLog.Read(); var from = _archUndoMgr.Origins(); var recent = new HashSet<string>(last.Where(File.Exists), StringComparer.OrdinalIgnoreCase); var files = new HashSet<string>(recent, StringComparer.OrdinalIgnoreCase);
            string hold = root == "" ? "" : Path.Combine(root, SafeFiles.HoldingName);
            if (hold != "" && Directory.Exists(hold)) files.UnionWith(Directory.GetFiles(hold, "*", System.IO.SearchOption.AllDirectories)); files.UnionWith(FindBadFrames(root));
            var res = new List<RemovedItem>();
            foreach (string p in files)
            {
                var it = new RemovedItem { Path = p, Recent = recent.Contains(p) }; try { it.Size = new FileInfo(p).Length; } catch { continue; }
                it.Kind = InFolder(p, SkyCheck.RejectedName) ? "Rejected" : InFolder(p, SkyCheck.FolderName) ? "Obstructed" : InFolder(p, SafeFiles.DamagedName) || InFolder(p, "_Corrupt_Truncated") ? "Damaged" : InFolder(p, "Duplicates") ? "Duplicate" : InFolder(p, "PixInsight leftovers") ? "PixInsight leftover" : "Calibration";
                AsideRecord k; if (known.TryGetValue(p, out k)) { it.From = k.From; it.Why = k.Why; it.Target = k.Target; it.When = k.When; }
                else
                {
                    // Set aside by AstroPull, or before AstroTidy kept these details
                    string o; if (from.TryGetValue(p, out o)) it.From = o;
                    it.Why = it.Kind == "Rejected" ? "You chose to discard it in Blink & Grade" : it.Kind == "Obstructed" ? "Clouds, or something blocking the view" : it.Kind == "Damaged" ? "Damaged image" : it.Kind == "Duplicate" ? "Exact copy of another file" : it.Kind == "PixInsight leftover" ? "PixInsight working file" : "Raw calibration file replaced by a master";
                    string bad = RootOfBadFrame(p); if (bad != null) it.Target = Path.GetFileName(bad);
                    else { var parts = p.Substring(hold.Length).Split(new[] { '\\', '/' }, StringSplitOptions.RemoveEmptyEntries); DateTime d; if (parts.Length > 2) it.Target = parts[1]; if (parts.Length > 0 && DateTime.TryParseExact(parts[0], "yyyy-MM-dd HHmmss", CultureInfo.InvariantCulture, DateTimeStyles.None, out d)) it.When = d; }
                }
                res.Add(it);
            }
            return res.OrderByDescending(i => i.When.Date).ThenBy(i => i.Target).ThenBy(i => i.Kind).ThenBy(i => i.Path, StringComparer.OrdinalIgnoreCase).ToList();
        }

        private void ShowRemovedFiles(List<string> last)
        {
            string root = txtArchiveRoot.Text.Trim(); if (!Directory.Exists(root)) root = "";
            List<RemovedItem> items; Cursor = Cursors.WaitCursor; try { items = FindRemoved(root, last); } finally { Cursor = Cursors.Default; }
            if (items.Count == 0) { NightBox.Show(this, root == "" ? "Choose your Archive Root Folder first." : "No files are set aside in this archive folder.", "Review Removed Files"); return; }
            bool bin = Recycler.HasBin(items[0].Path);
            using (var d = new RemovedFilesDialog(items, bin, _showRemovedAfter, PutBackRemoved, p => { try { Process.Start("explorer.exe", "/select,\"" + p + "\""); } catch { } }))
            {
                d.Recycled = (n, b) => Log(txtArchiveLog, string.Format("Sent {0:N0} removed file(s) to the Recycle Bin ({1}).", n, FormatBytes(b)));
                d.ShowDialog(this); _showRemovedAfter = d.Auto.Checked; SaveAppSettings();
            }
            ClearEmptyAside(root, items.Concat(new RemovedItem[0]).Select(i => i.Path).Concat(last));
        }

        private List<RemovedItem> PutBackRemoved(List<RemovedItem> items)
        {
            var done = new List<RemovedItem>(); var names = new NameBook(); Action<string> ensure = null; _archUndoMgr.Begin("Put removed files back");
            ensure = d => { if (Directory.Exists(d)) return; string p = Path.GetDirectoryName(d); if (!string.IsNullOrEmpty(p)) ensure(p); Directory.CreateDirectory(d); _archUndoMgr.Add(OpType.MakeFolder, null, d); };
            try
            {
                foreach (var i in items)
                    try { string to = names.Reserve(i.From); ensure(Path.GetDirectoryName(to)); SafeFiles.Move(i.Path, to); _archUndoMgr.Add(OpType.MoveFile, i.Path, to); done.Add(i); }
                    catch (Exception ex) { Log(txtArchiveLog, "  [FAILED] " + i.Path + ": " + ex.Message); }
            }
            finally { _archUndoMgr.End(); RefreshArrowButtons(); }
            Log(txtArchiveLog, "Put " + done.Count + " removed file(s) back where they came from.");
            if (done.Count > 0 && _auditRows.Count > 0) { _auditRows.Clear(); btnExecuteArchive.Enabled = false; lblStorageSummary.Text = "Click 'Scan & Audit' to see the new layout."; }
            return done;
        }

        // Removes folders that held set-aside files and are now empty. Only ever inside the set-aside folders.
        private static void ClearEmptyAside(string root, IEnumerable<string> files)
        {
            foreach (string f in files)
                for (string d = Path.GetDirectoryName(f); !string.IsNullOrEmpty(d); d = Path.GetDirectoryName(d))
                {
                    string n = Path.GetFileName(d); bool top = n == SafeFiles.HoldingName || n == SkyCheck.FolderName || n == SkyCheck.RejectedName || n == SafeFiles.DamagedName;
                    if (!top && !InFolder(d, SafeFiles.HoldingName) && !InFolder(d, SkyCheck.FolderName) && !InFolder(d, SkyCheck.RejectedName) && !InFolder(d, SafeFiles.DamagedName)) break;
                    try { if (Directory.Exists(d)) { if (Directory.EnumerateFileSystemEntries(d).Any()) break; Directory.Delete(d, false); } } catch { break; }
                    if (top) break;
                }
        }

        private void OfferRemovedReview()
        {
            var last = AsideLog.Last.Where(File.Exists).ToList(); AsideLog.Last.Clear();
            if (last.Count > 0 && _showRemovedAfter && (AutoAnswer == null || RemovedFilesDialog.TestHook != null)) ShowRemovedFiles(last);
        }

        private CheckBox chkCleanXisf, chkDeepArch, chkDeepNew; private Button btnRemoved;
        // ---------- Clouds and obstructions: a scan of its own, so Scan & Audit stays fast ----------
        private Button btnObstruct; private System.Threading.CancellationTokenSource _skyStop; private string _acceptedTerms = "", _newsSeen = "";

        private async Task PickAndScanObstructionsAsync()
        {
            if (_skyStop != null) { _skyStop.Cancel(); btnObstruct.Enabled = false; return; }
            string start = txtArchiveRoot.Text.Trim(); if (start == "") start = txtBaseDir.Text.Trim();
            string dir = SelectExplorerFolder("Select the Target Folder to Scan for Obstructions", start);
            if (dir != null) await ScanObstructionsAsync(dir);
        }

        private async Task ScanObstructionsAsync(string dir)
        {
            bool moved = false; string before = lblStorageSummary.Text; bool exec = btnExecuteArchive.Enabled;
            btnScanArchive.Enabled = btnExecuteArchive.Enabled = false; btnObstruct.Text = "Stop Scan"; pbArchive.Value = 0;
            _skyStop = new System.Threading.CancellationTokenSource(); var stop = _skyStop.Token; int done = 0, total = 0;
            var timer = new System.Windows.Forms.Timer { Interval = 200 };
            timer.Tick += (s, e) => { lblStorageSummary.Text = total == 0 ? "Looking for light frames..." : string.Format("Checking for clouds and obstructions: {0:N0} of {1:N0} light frames", done, total); pbArchive.Maximum = Math.Max(1, total); pbArchive.Value = Math.Min(pbArchive.Maximum, done); };
            timer.Start(); Log(txtArchiveLog, "Scanning for clouds and obstructions in " + dir + ". Nothing is being changed yet...");
            try
            {
                var log = new List<string>(); int clear = 0;
                var plan = await Task.Run(() =>
                {
                    var lights = EnumerateSafeAstroFiles(dir).Select(f => f.FullName).Where(f => !stop.IsCancellationRequested && ClassifyFileCategory(f, GetAstroMetadata(f)) == "RawLight").ToList();
                    total = lights.Count; var sky = new FrameSky[total]; var bad = new string[total];
                    Parallel.For(0, total, new ParallelOptions { MaxDegreeOfParallelism = 2 }, i =>
                    {
                        if (stop.IsCancellationRequested) return;
                        try { sky[i] = SkyCheck.Measure(lights[i]); if (sky[i] == null) bad[i] = "This file could not be read"; } catch (Exception ex) { bad[i] = "This file could not be read: " + ex.Message; }
                        System.Threading.Interlocked.Increment(ref done);
                    });
                    var p = new List<PlanItem>(); if (stop.IsCancellationRequested) return null;
                    var names = new NameBook(); Func<string, long> size = f => new FileInfo(f).Length;
                    for (int i = 0; i < total; i++) if (bad[i] != null) p.Add(new PlanItem { Kind = PlanKind.Skip, Source = lights[i], Target = Path.GetFileName(SkyCheck.TargetRoot(lights[i], dir)), Why = bad[i], SizeBytes = size(lights[i]) });
                    foreach (var g in SkyCheck.Groups(sky.Where(x => x != null)))
                    {
                        string what = (g[0].Target == "" ? "Unknown target" : g[0].Target) + ", " + (g[0].Filter == "" ? "no filter" : g[0].Filter), note;
                        if (!SkyCheck.Judge(g, 1, out note)) { log.Add("  " + what + ": not checked, " + note + "."); foreach (var f in g) p.Add(new PlanItem { Kind = PlanKind.Skip, Source = f.Path, Target = g[0].Target, Why = "Not checked: " + note, SizeBytes = size(f.Path) }); continue; }
                        var sure = new HashSet<FrameSky>(g.Where(f => f.Bad)); var why = sure.ToDictionary(f => f, f => f.Reason);
                        SkyCheck.Judge(g, 2, out note); int maybe = 0;
                        foreach (var f in g)
                        {
                            bool s = sure.Contains(f); if (!s && !f.Bad) { clear++; continue; } if (!s) maybe++;
                            string root = SkyCheck.TargetRoot(f.Path, dir);
                            p.Add(new PlanItem { Do = s, Decide = !s, Kind = PlanKind.Move, Source = f.Path, Dest = names.Reserve(Path.Combine(root, SkyCheck.FolderName, SkyCheck.FilterFolder(f.Filter), Path.GetFileName(f.Path))), Target = Path.GetFileName(root), Why = s ? why[f] : "Maybe: " + f.Reason + ". Check the box to move it", SizeBytes = size(f.Path) });
                        }
                        log.Add(string.Format("  {0}: {1} frame(s), {2} obstructed{3}.", what, g.Count, sure.Count, maybe > 0 ? ", " + maybe + " to look at" : ""));
                    }
                    return p.OrderBy(x => x.Kind == PlanKind.Skip).ThenBy(x => x.Decide).ToList();
                });
                timer.Stop(); lblStorageSummary.Text = before; pbArchive.Value = 0;
                if (plan == null) { Log(txtArchiveLog, "The scan was stopped. Nothing was changed."); return; }
                foreach (string l in log) Log(txtArchiveLog, l);
                if (total == 0) { Log(txtArchiveLog, "No raw light frames were found in this folder."); if (AutoAnswer == null) NightBox.Show(this, "No raw light frames were found in this folder.", "Nothing to Check"); return; }
                if (!plan.Any(x => x.Kind == PlanKind.Move))
                {
                    string msg = clear > 0 ? "No clouds or obstructions were found in " + clear + " light frame(s)." : "These frames could not be compared.";
                    if (plan.Count > 0) msg += "\n\n" + plan.Count + " frame(s) could not be checked. The log shows why."; Log(txtArchiveLog, msg.Replace("\n\n", " "));
                    if (AutoAnswer == null) NightBox.Show(this, msg, "Scan Finished"); return;
                }
                bool dry = chkArchiveDryRun.Checked;
                if (!Review(plan, dry, Path.GetDirectoryName(dir.TrimEnd('\\', '/')))) { Log(txtArchiveLog, dry ? "Dry run finished. Nothing was changed." : "Cancelled. Nothing was changed."); return; }
                int ok = 0, failed = 0; pbArchive.Maximum = Math.Max(1, plan.Count(x => x.Do));
                _archUndoMgr.Begin("Set aside obstructed frames");
                try { await Task.Run(() => { failed = ExecutePlan(plan, _archUndoMgr, s => Log(txtArchiveLog, s), v => BeginInvoke(new Action(() => pbArchive.Value = v)), out ok); }); }
                finally { _archUndoMgr.End(); RefreshArrowButtons(); }
                if (ok > 0) { moved = true; exec = false; _auditRows.Clear(); lblStorageSummary.Text = "Click 'Scan & Audit' to see the new layout."; }
                Finish(txtArchiveLog, ok, failed, 0); Log(txtArchiveLog, "Obstructed frames are in the \"" + SkyCheck.FolderName + "\" folder inside the target folder. Undo puts them back.");
            }
            catch (Exception ex) { Log(txtArchiveLog, "Stopped: " + ex.Message); if (AutoAnswer == null) NightBox.Show(this, "Something went wrong, so the scan stopped:\n\n" + ex.Message, "Stopped", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
            finally { timer.Dispose(); _skyStop.Dispose(); _skyStop = null; if (lblStorageSummary.Text.StartsWith("Checking") || lblStorageSummary.Text.StartsWith("Looking")) lblStorageSummary.Text = before; btnObstruct.Text = "Scan for Obstructions..."; btnObstruct.Enabled = true; btnScanArchive.Enabled = true; btnExecuteArchive.Enabled = exec; }
            if (moved) OfferRemovedReview();
        }

        // License and what's new, once. Returns false when the license was declined.
        private bool Welcome()
        {
            if (Launch.Skip) return true;
            if (_acceptedTerms != Launch.Terms) { if (!Launch.ShowLicense(this, true)) { Close(); return false; } _acceptedTerms = Launch.Terms; SaveAppSettings(); }
            if (_newsSeen != Launch.Version) { Launch.ShowNews(this); _newsSeen = Launch.Version; SaveAppSettings(); }
            return true;
        }

        // ---------- Review Bad Frames ----------
        private Button btnReviewBad;
        private static bool IsAstroFile(string f) { string e = Path.GetExtension(f).ToLowerInvariant(); return e == ".fit" || e == ".fits" || e == ".fts" || e == ".xisf"; }
        private static readonly string[] BadFolders = { SkyCheck.FolderName, SkyCheck.RejectedName, SafeFiles.DamagedName, "_Corrupt_Truncated" };
        private static List<string> FilesUnder(string d) { var l = new List<string>(); var st = new Stack<string>(); st.Push(d); while (st.Count > 0) { string c = st.Pop(); try { l.AddRange(Directory.GetFiles(c).Where(IsAstroFile)); foreach (string s in Directory.GetDirectories(c)) st.Push(s); } catch { } } l.Sort(StringComparer.OrdinalIgnoreCase); return l; }
        private static List<string> FindBadFrames(string root)
        {
            var res = new List<string>(); if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root)) return res;
            var dirs = new List<string> { root };
            try { foreach (string a in Directory.GetDirectories(root)) { if (Path.GetFileName(a).StartsWith("_")) continue; dirs.Add(a); foreach (string b in Directory.GetDirectories(a)) if (!Path.GetFileName(b).StartsWith("_")) dirs.Add(b); } } catch { }
            foreach (string d in dirs) foreach (string n in BadFolders) { string p = Path.Combine(d, n); if (Directory.Exists(p)) res.AddRange(FilesUnder(p)); }
            return res;
        }
        private static string RootOfBadFrame(string file)
        {
            for (string d = Path.GetDirectoryName(file); !string.IsNullOrEmpty(d); d = Path.GetDirectoryName(d)) if (BadFolders.Contains(Path.GetFileName(d), StringComparer.OrdinalIgnoreCase)) return Path.GetDirectoryName(d);
            return null;
        }

        private void ShowReviewFrames()
        {
            var files = FindBadFrames(txtArchiveRoot.Text.Trim());
            Func<List<string>> pick = () => { string d = SelectExplorerFolder("Select a Folder of Frames to Review", txtArchiveRoot.Text.Trim()); return d == null ? null : FilesUnder(d); };
            if (files.Count == 0)
            {
                if (NightBox.Show(this, "No bad frames have been set aside in your archive folder.\n\nDo you want to choose a folder of frames to look through?", "Review Bad Frames", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;
                files = pick(); if (files == null) return;
                if (files.Count == 0) { NightBox.Show(this, "There are no FITS or XISF images in that folder.", "Review Bad Frames"); return; }
            }
            using (var d = new ReviewFramesDialog(files, 0, RootOfBadFrame, ApplyFrameChoices, pick)) d.ShowDialog(this);
        }

        private List<string> ApplyFrameChoices(List<string> keep, List<string> drop)
        {
            var done = new List<string>(); int back = 0, bin = 0; var names = new NameBook(); var nights = new Dictionary<string, Dictionary<DateTime, string>>(StringComparer.OrdinalIgnoreCase); bool siril = rbArchSiril.Checked;
            Action<string> ensure = null;
            _archUndoMgr.Begin("Move reviewed frames back");
            ensure = d => { if (Directory.Exists(d)) return; string p = Path.GetDirectoryName(d); if (!string.IsNullOrEmpty(p)) ensure(p); Directory.CreateDirectory(d); _archUndoMgr.Add(OpType.MakeFolder, null, d); };
            try
            {
                foreach (string f in keep)
                {
                    string root = RootOfBadFrame(f); if (root == null) { done.Add(f); continue; }
                    try
                    {
                        var m = GetAstroMetadata(f); string cat = ClassifyFileCategory(f, m), dir;
                        if (cat == "RawFlat" && siril) dir = Path.Combine(root, "Frames", "flats");
                        else if (cat == "RawFlat") { string key = root + "|" + FilterKey(m.Filter); SeedNights(root, m.Filter, nights, key); dir = Path.Combine(root, "Frames", "Flats", m.Filter, GetNoonToNoonNightFolder(m, nights, key)); }
                        else if (cat == "RawDark") dir = siril ? Path.Combine(root, "Frames", "darks") : Path.Combine(root, "Frames", "Darks", m.Exposure);
                        else if (cat == "RawDarkFlat") dir = siril ? Path.Combine(root, "Frames", "darkflats") : Path.Combine(root, "Frames", "DarkFlats", m.Exposure);
                        else if (cat == "RawBias") dir = Path.Combine(root, "Frames", siril ? "biases" : "Biases");
                        else if (siril) dir = Path.Combine(root, "Frames", "lights");
                        else { string ld = Path.Combine(root, "Frames", "Lights", m.Filter), key = root + "|" + FilterKey(m.Filter); SeedNights(root, m.Filter, nights, key); dir = Path.Combine(ld, GetNoonToNoonNightFolder(m, nights, key), m.Exposure); }
                        string to = names.Reserve(Path.Combine(dir, Path.GetFileName(f)));
                        ensure(dir); SafeFiles.Move(f, to); _archUndoMgr.Add(OpType.MoveFile, f, to); done.Add(f); back++;
                    }
                    catch (Exception ex) { Log(txtArchiveLog, "  [FAILED] " + f + ": " + ex.Message); }
                }
            }
            finally { _archUndoMgr.End(); RefreshArrowButtons(); }
            foreach (string f in drop) { if (Recycler.Send(f, Handle)) { done.Add(f); bin++; } else Log(txtArchiveLog, "  [FAILED] Could not send to the Recycle Bin: " + f); }
            Log(txtArchiveLog, string.Format("Review Bad Frames: {0} moved back into Frames, {1} sent to the Recycle Bin.", back, bin));
            if (back > 0 && _auditRows.Count > 0) { _auditRows.Clear(); btnExecuteArchive.Enabled = false; lblStorageSummary.Text = "Click 'Scan & Audit' to see the new layout."; }
            return done;
        }

        // ---------- Flat Sorter ----------
        private TabPage tabFlats; private TextBox txtFlatSource, txtFlatDest, txtFlatLog; private ComboBox cmbFlatLayout; private NumericUpDown numFlatPause;
        private CheckBox chkFlatRuns, chkFlatCopy, chkFlatDry, chkFlatSub, chkKeepFlats; private ComboBox cmbKeepFlats;
        private Button btnFlatBrowse, btnFlatDest, btnFlatScan, btnFlatRun; private Label lblFlatSummary; private DataGridView dgvFlats; private NightBar pbFlats;
        private PictureBox _pbFlatUndo, _pbFlatRedo, _pbFlatHelp;
        private readonly UndoRedoManager _flatUndoMgr = new UndoRedoManager("flats");
        private List<ScannedFileItem> _flatScan = new List<ScannedFileItem>(); private string _flatScanned = "";

        private void InitializeFlatTab(TabPage page)
        {
            _pbFlatUndo = CreateBlueArrowBox(false, () => _flatUndoMgr.CanUndo, () => { Log(txtFlatLog, _flatUndoMgr.Undo()); ForgetFlatScan(); }); _pbFlatUndo.Location = new Point(16, 7);
            _pbFlatRedo = CreateBlueArrowBox(true, () => _flatUndoMgr.CanRedo, () => { Log(txtFlatLog, _flatUndoMgr.Redo()); ForgetFlatScan(); }); _pbFlatRedo.Location = new Point(46, 7);
            _pbFlatHelp = CreateHelpCircleBox("tab3"); _pbFlatHelp.Location = new Point(page.ClientSize.Width - 36, 6);
            var l1 = new Label { Text = "Flats Folder (drop a folder anywhere on this tab, or use Browse):", Location = new Point(82, 12), AutoSize = true };
            txtFlatSource = new TextBox { Location = new Point(16, 33), Size = new Size(1178, 25), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            btnFlatBrowse = new Button { Text = "Browse...", Location = new Point(1202, 31), Size = new Size(95, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            btnFlatScan = new Button { Text = "Scan Flats", Location = new Point(1303, 31), Size = new Size(125, 28), BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Anchor = AnchorStyles.Top | AnchorStyles.Right };
            var l2 = new Label { Text = "Sort Into (leave empty to sort inside the flats folder):", Location = new Point(16, 66), AutoSize = true };
            txtFlatDest = new TextBox { Location = new Point(16, 87), Size = new Size(1178, 25), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            btnFlatDest = new Button { Text = "Browse...", Location = new Point(1202, 85), Size = new Size(95, 28), Anchor = AnchorStyles.Top | AnchorStyles.Right };
            var l3 = new Label { Text = "Folders:", Location = new Point(16, 127), AutoSize = true };
            cmbFlatLayout = new ComboBox { Location = new Point(76, 123), Size = new Size(190, 26), DropDownStyle = ComboBoxStyle.DropDownList };
            cmbFlatLayout.Items.AddRange(new object[] { "Date, then filter", "Filter, then date" }); cmbFlatLayout.SelectedIndex = 0;
            chkFlatRuns = new CheckBox { Text = "Separate each autorun", Location = new Point(290, 126), AutoSize = true, Checked = true };
            var l4 = new Label { Text = "A pause this long also starts a new run (minutes):", Location = new Point(470, 127), AutoSize = true };
            numFlatPause = new NumericUpDown { Location = new Point(790, 124), Size = new Size(60, 25), Minimum = 1, Maximum = 720, Value = 30 };
            chkFlatSub = new CheckBox { Text = "Include subfolders", Location = new Point(880, 126), AutoSize = true, Checked = true };
            chkFlatCopy = new CheckBox { Text = "Copy (keep originals)", Location = new Point(1030, 126), AutoSize = true };
            chkFlatDry = new CheckBox { Text = "Dry run", Location = new Point(1200, 126), AutoSize = true, ForeColor = Color.DarkGreen };
            lblFlatSummary = new Label { UseMnemonic = false, Text = FlatHint, Location = new Point(16, 158), Size = new Size(1412, 24), BackColor = Color.FromArgb(235, 243, 252), ForeColor = Color.FromArgb(15, 65, 125), TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(6, 0, 6, 0), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
            dgvFlats = new DataGridView { Location = new Point(16, 188), Size = new Size(1412, 343), AutoGenerateColumns = false, ReadOnly = true, AllowUserToAddRows = false, AllowUserToDeleteRows = false, AllowUserToResizeRows = false, RowHeadersVisible = false, SelectionMode = DataGridViewSelectionMode.FullRowSelect, BackgroundColor = Color.White, AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, ColumnHeadersHeight = 28, ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.DisableResizing, Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            foreach (var c in new[] { Tuple.Create("Day", "Date", 70), Tuple.Create("Run", "Run", 60), Tuple.Create("Filter", "Filter", 60), Tuple.Create("Frames", "Frames", 50), Tuple.Create("Exposure", "Exposure", 80), Tuple.Create("Gain", "Gain", 45), Tuple.Create("Angle", "Angle", 50), Tuple.Create("Taken", "Taken", 110), Tuple.Create("Folder", "Goes to", 170), Tuple.Create("Note", "Note", 220) })
                dgvFlats.Columns.Add(new DataGridViewTextBoxColumn { DataPropertyName = c.Item1, HeaderText = c.Item2, FillWeight = c.Item3, SortMode = DataGridViewColumnSortMode.NotSortable });
            btnFlatRun = new Button { Text = "Review && Sort Flats...", Location = new Point(1163, 538), Size = new Size(265, 32), BackColor = Color.FromArgb(46, 125, 50), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Enabled = false, Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            pbFlats = new NightBar { Location = new Point(16, 575), Size = new Size(1412, 14), Style = ProgressBarStyle.Continuous, Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            txtFlatLog = new TextBox { Location = new Point(16, 594), Size = new Size(1412, 100), Multiline = true, ScrollBars = ScrollBars.Vertical, ReadOnly = true, Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
            page.Controls.AddRange(new Control[] { _pbFlatUndo, _pbFlatRedo, _pbFlatHelp, l1, txtFlatSource, btnFlatBrowse, btnFlatScan, l2, txtFlatDest, btnFlatDest, l3, cmbFlatLayout, chkFlatRuns, l4, numFlatPause, chkFlatSub, chkFlatCopy, chkFlatDry, lblFlatSummary, dgvFlats, btnFlatRun, pbFlats, txtFlatLog });

            btnFlatBrowse.Click += (s, e) => { string p = SelectExplorerFolder("Select the Folder With Your Flats", FirstFolder(txtFlatSource.Text, txtBaseDir.Text)); if (p != null) txtFlatSource.Text = p; };
            btnFlatDest.Click += (s, e) => { string p = SelectExplorerFolder("Select Where the Sorted Flats Go", FirstFolder(txtFlatDest.Text, txtFlatSource.Text)); if (p != null) txtFlatDest.Text = p; };
            btnFlatScan.Click += async (s, e) => await ScanFlatsAsync();
            btnFlatRun.Click += async (s, e) => await SortFlatsAsync();
            txtFlatSource.TextChanged += (s, e) => { ForgetFlatScan(); SaveAppSettings(); };
            chkFlatSub.CheckedChanged += (s, e) => { ForgetFlatScan(); SaveAppSettings(); };
            txtFlatDest.TextChanged += (s, e) => { ShowFlatSets(); SaveAppSettings(); };
            cmbFlatLayout.SelectedIndexChanged += (s, e) => { ShowFlatSets(); SaveAppSettings(); };
            chkFlatRuns.CheckedChanged += (s, e) => { numFlatPause.Enabled = chkFlatRuns.Checked; ShowFlatSets(); SaveAppSettings(); };
            numFlatPause.ValueChanged += (s, e) => { ShowFlatSets(); SaveAppSettings(); };
            foreach (var c in new[] { chkFlatCopy, chkFlatDry }) c.CheckedChanged += (s, e) => SaveAppSettings();
        }
        private const string FlatHint = "Choose a folder of flats and click 'Scan Flats'. This only reads your files.";
        private static string FirstFolder(params string[] list) { foreach (string f in list) if (!string.IsNullOrWhiteSpace(f) && Directory.Exists(f.Trim())) return f.Trim(); return ""; }
        private string FlatDest() { string d = txtFlatDest.Text.Trim(); return d == "" ? _flatScanned : d; }
        private void ForgetFlatScan() { _flatScan = new List<ScannedFileItem>(); _flatScanned = ""; dgvFlats.DataSource = null; btnFlatRun.Enabled = false; lblFlatSummary.Text = FlatHint; }

        private async Task ScanFlatsAsync()
        {
            string dir = txtFlatSource.Text.Trim(); SaveAppSettings();
            if (dir == "" || !Directory.Exists(dir)) { NightBox.Show(this, "Choose the folder that holds your flats first.", "Flat Sorter", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
            dir = Path.GetFullPath(dir); ForgetFlatScan(); FlatBusy(true); bool sub = chkFlatSub.Checked; txtFlatLog.Clear(); lblFlatSummary.Text = "Reading the flats...";
            try
            {
                var found = await Task.Run(() => ReadFlats(EnumerateSafeAstroFiles(dir).Where(f => sub || SafeFiles.SamePath(f.DirectoryName, dir)).ToList(), n => BeginInvoke(new Action(() => lblFlatSummary.Text = "Reading the flats... " + n.ToString("N0")))));
                _flatScan = found; _flatScanned = dir; ShowFlatSets();
                foreach (var g in found.Where(f => FlatSkip(f, dir) != null).GroupBy(f => FlatSkip(f, dir))) Log(txtFlatLog, "  [LEFT] " + g.Count().ToString("N0") + " file(s): " + g.Key);
            }
            catch (Exception ex) { ForgetFlatScan(); NightBox.Show(this, ex.Message, "Could Not Read the Flats", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
            finally { FlatBusy(false); }
        }
        private void FlatBusy(bool busy) { foreach (Control c in new Control[] { btnFlatScan, btnFlatBrowse, btnFlatDest, txtFlatSource, txtFlatDest, cmbFlatLayout, chkFlatRuns, chkFlatSub, chkFlatCopy, chkFlatDry, _pbFlatUndo, _pbFlatRedo }) c.Enabled = !busy; numFlatPause.Enabled = !busy && chkFlatRuns.Checked; btnFlatRun.Enabled = !busy && dgvFlats.Rows.Count > 0; }

        private static List<ScannedFileItem> ReadFlats(List<FileInfo> files, Action<int> say)
        {
            var l = new List<ScannedFileItem>(); int n = 0;
            foreach (var f in files) { var m = GetAstroMetadata(f.FullName); var i = new ScannedFileItem { FullPath = f.FullName, SizeBytes = f.Length, Meta = m, Category = ClassifyFileCategory(f.FullName, m) }; if (i.Category == "RawFlat") i.Problem = ImageCheck.Problem(f.FullName, false); l.Add(i); if (say != null && ++n % 25 == 0) say(n); }
            return l;
        }

        // Why a file is left alone, or null when it is a flat to sort
        private static string FlatSkip(ScannedFileItem f, string source)
        {
            if (f.Category == "MasterFlat") return "Master flat, not a raw flat"; if (f.Category == "RawDarkFlat") return "Dark flat, not a flat"; if (f.Category != "RawFlat") return "Not a raw flat";
            if (f.Problem != null) return "Damaged: " + f.Problem;
            if (InFolder(f.FullPath.Substring(Math.Min(f.FullPath.Length, source.TrimEnd('\\', '/').Length)), "Frames")) return "Belongs to a target that is already sorted";
            return null;
        }

        // Works out the runs. Flats already sorted into the destination are looked at too, so run numbers continue from there.
        private static List<FlatRun> FindFlatRuns(List<ScannedFileItem> scan, string source, string dest, bool filterFirst, bool separate, double pause)
        {
            var flats = scan.Where(f => FlatSkip(f, source) == null && File.Exists(f.FullPath)).ToList(); if (!separate) pause = double.MaxValue;
            var runs = FlatSets.Split(flats, pause, dest); if (SafeFiles.SamePath(source, dest) || !Directory.Exists(dest)) return separate ? runs : Joined(runs);
            var have = new HashSet<string>(scan.Select(f => f.FullPath), StringComparer.OrdinalIgnoreCase); var more = new List<FileInfo>();
            foreach (string day in runs.Where(r => r.Day.HasValue).Select(r => r.DayName).Distinct())
                foreach (string d in filterFirst ? Directory.GetDirectories(dest).Select(x => Path.Combine(x, day)) : new[] { Path.Combine(dest, day) }) if (Directory.Exists(d)) more.AddRange(EnumerateSafeAstroFiles(d).Where(f => !have.Contains(f.FullName)));
            if (more.Count > 0) runs = FlatSets.Split(flats.Concat(ReadFlats(more, null).Where(f => f.Category == "RawFlat" && f.Problem == null)), pause, dest);
            return separate ? runs : Joined(runs);
        }
        private static List<FlatRun> Joined(List<FlatRun> runs)
        {
            return runs.GroupBy(r => r.DayName).Select(g => { var j = new FlatRun { Day = g.First().Day, Start = g.Min(r => r.Start), Number = 0 }; foreach (var s in g.SelectMany(r => r.Shots)) { s.Run = j; j.Shots.Add(s); } return j; }).ToList();
        }

        private void ShowFlatSets()
        {
            if (_flatScanned == "" || _isLoadingSettings) return;
            bool ff = cmbFlatLayout.SelectedIndex == 1, sep = chkFlatRuns.Checked; var rows = new List<FlatSetRow>(); var mine = new HashSet<string>(_flatScan.Select(f => f.FullPath), StringComparer.OrdinalIgnoreCase); int runCount = 0;
            List<FlatRun> runs; try { runs = FindFlatRuns(_flatScan, _flatScanned, FlatDest(), ff, sep, (double)numFlatPause.Value); } catch (Exception ex) { lblFlatSummary.Text = "Could not read the destination: " + ex.Message; dgvFlats.DataSource = null; btnFlatRun.Enabled = false; return; }
            foreach (var run in runs)
            {
                var sets = run.Shots.Where(s => mine.Contains(s.File.FullPath)).GroupBy(s => s.File.Meta.Filter, StringComparer.OrdinalIgnoreCase).OrderBy(g => g.Min(s => s.Time ?? DateTime.MaxValue)).ToList(); if (sets.Count == 0) continue; runCount++;
                Func<string, int> count = f => run.Shots.Count(s => s.TwinPath == null && string.Equals(s.File.Meta.Filter, f, StringComparison.OrdinalIgnoreCase)); int usual = sets.Max(g => count(g.Key));
                foreach (var g in sets)
                {
                    var m = g.Select(s => s.File.Meta).ToList(); var t = g.Where(s => s.HasClock).Select(s => s.Time.Value).OrderBy(x => x).ToList(); int twins = g.Count(s => s.TwinPath != null); var note = new List<string>();
                    if (count(g.Key) < usual) note.Add("Only " + count(g.Key) + " frames. Another filter in this " + (sep ? "run" : "folder") + " has " + usual);
                    if (twins > 0) note.Add(twins + " exact copies will be left where they are");
                    if (g.Key == "NoFilter") note.Add("No filter name found"); if (!run.Start.HasValue) note.Add(run.Day.HasValue ? "The time is missing, so the run is not known" : "The date is missing");
                    rows.Add(new FlatSetRow { Day = run.DayName, Run = sep && run.Day.HasValue ? run.RunName : "", Filter = g.Key, Frames = g.Count(), Exposure = string.Join(", ", m.Select(x => x.Exposure).Distinct()), Gain = string.Join(", ", m.Where(x => x.Gain.HasValue).Select(x => x.Gain.Value).Distinct()), Angle = string.Join(", ", m.Where(x => x.RotationAngle.HasValue).Select(x => x.RotationAngle.Value.ToString("0.#") + "\u00B0").Distinct()), Taken = t.Count == 0 ? "" : t[0].ToString("HH:mm:ss") + " - " + t[t.Count - 1].ToString("HH:mm:ss"), Folder = FlatSets.Folder(run, g.Key, ff, sep), Note = string.Join(". ", note) });
                }
            }
            dgvFlats.DataSource = rows; btnFlatRun.Enabled = rows.Count > 0; int days = rows.Select(r => r.Day).Distinct().Count();
            lblFlatSummary.Text = rows.Count == 0 ? "No raw flats were found in this folder." : string.Format("{0:N0} flats  |  {1} date(s)  |  {2}{3} filter(s): {4}", rows.Sum(r => r.Frames), days, sep ? runCount + " run(s)  |  " : "", rows.Select(r => r.Filter).Distinct(StringComparer.OrdinalIgnoreCase).Count(), string.Join(", ", rows.Select(r => r.Filter).Distinct(StringComparer.OrdinalIgnoreCase)));
        }

        private static List<PlanItem> BuildFlatPlan(List<ScannedFileItem> scan, string source, string dest, bool filterFirst, bool separate, double pause, bool copy)
        {
            var plan = new List<PlanItem>(); var names = new NameBook(); var mine = new HashSet<string>(scan.Select(f => f.FullPath), StringComparer.OrdinalIgnoreCase);
            foreach (var run in FindFlatRuns(scan, source, dest, filterFirst, separate, pause))
                foreach (var s in run.Shots.Where(x => mine.Contains(x.File.FullPath)).OrderBy(x => x.Time ?? DateTime.MaxValue).ThenBy(x => x.File.FullPath, StringComparer.OrdinalIgnoreCase))
                {
                    var f = s.File; string set = run.DayName + (separate && run.Day.HasValue ? ", " + run.RunName : ""), to = Path.Combine(dest, FlatSets.Folder(run, f.Meta.Filter, filterFirst, separate), Path.GetFileName(f.FullPath));
                    if (s.TwinPath != null) { plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = f.FullPath, Target = set, Why = "Exact copy of " + s.TwinPath, SizeBytes = f.SizeBytes }); continue; }
                    if (SafeFiles.SamePath(f.FullPath, to)) { names.Hold(to); plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = f.FullPath, Target = set, Why = "Already in the right place", SizeBytes = f.SizeBytes }); continue; }
                    string free = names.Reserve(to);
                    plan.Add(new PlanItem { Do = true, Kind = copy ? PlanKind.Copy : PlanKind.Move, Source = f.FullPath, Dest = free, Target = set, Why = "Flat, filter " + f.Meta.Filter + (s.HasClock ? ", taken " + s.Time.Value.ToString("yyyy-MM-dd HH:mm:ss") : "") + (SafeFiles.SamePath(free, to) ? "" : ". Renamed, because a different file already has that name"), SizeBytes = f.SizeBytes });
                }
            foreach (var f in scan) { string why = !File.Exists(f.FullPath) ? "This file is no longer there. Scan again." : FlatSkip(f, source); if (why != null) plan.Add(new PlanItem { Kind = PlanKind.Skip, Source = f.FullPath, Target = "", Why = why, SizeBytes = f.SizeBytes }); }
            return plan;
        }

        private async Task SortFlatsAsync()
        {
            SaveAppSettings(); if (_flatScanned == "") return; string source = _flatScanned, dest = Path.GetFullPath(FlatDest()); var scan = _flatScan;
            bool ff = cmbFlatLayout.SelectedIndex == 1, sep = chkFlatRuns.Checked, copy = chkFlatCopy.Checked, dry = chkFlatDry.Checked; double pause = (double)numFlatPause.Value; bool changed = false;
            FlatBusy(true); pbFlats.Value = 0;
            try
            {
                var plan = await Task.Run(() => BuildFlatPlan(scan, source, dest, ff, sep, pause, copy));
                if (!plan.Any(p => p.Do)) { Log(txtFlatLog, "Every flat is already in the right place."); if (AutoAnswer == null) NightBox.Show(this, "Every flat is already in the right place. There is nothing to change.", "Nothing to Do", MessageBoxButtons.OK, MessageBoxIcon.Information); return; }
                if (!Review(plan, dry, dest)) { Log(txtFlatLog, dry ? "Dry run finished. Nothing was changed." : "Cancelled. Nothing was changed."); return; }
                if (!EnoughSpace(plan)) return;
                int ok = 0, failed = 0; pbFlats.Maximum = Math.Max(1, plan.Count(p => p.Do)); changed = true;
                _flatUndoMgr.Begin("Sort " + plan.Count(p => p.Do) + " flat(s)");
                try
                {
                    await Task.Run(() => {
                        failed = ExecutePlan(plan, _flatUndoMgr, s => Log(txtFlatLog, s), v => BeginInvoke(new Action(() => pbFlats.Value = v)), out ok);
                        if (!copy) foreach (string d in plan.Where(p => p.Do).Select(p => Path.GetDirectoryName(p.Source)).Distinct(StringComparer.OrdinalIgnoreCase).OrderByDescending(x => x.Length)) RemoveIfEmpty(d, source, _flatUndoMgr);
                    });
                }
                finally { _flatUndoMgr.End(); RefreshArrowButtons(); }
                Finish(txtFlatLog, ok, failed, 0); if (ok > 0) Log(txtFlatLog, "The sorted flats are in " + dest);
            }
            catch (Exception ex) { Log(txtFlatLog, "Stopped: " + ex.Message); if (AutoAnswer == null) NightBox.Show(this, "Something went wrong, so AstroTidy stopped:\n\n" + ex.Message + "\n\nUse Undo to put back anything that was already moved.", "Stopped", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
            finally { if (changed) { ForgetFlatScan(); lblFlatSummary.Text = "Click 'Scan Flats' to see the new layout."; } FlatBusy(false); }
        }
        // Removes folders that the sort has just emptied, but never the flats folder itself
        private static void RemoveIfEmpty(string dir, string top, UndoRedoManager undo)
        {
            string t = top.TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
            while (dir != null && dir.StartsWith(t, StringComparison.OrdinalIgnoreCase) && dir.Length > t.Length)
            {
                try { if (!Directory.Exists(dir) || Directory.EnumerateFileSystemEntries(dir).Any()) return; Directory.Delete(dir, false); undo.Add(OpType.RemoveFolder, dir, null); } catch { return; }
                dir = Path.GetDirectoryName(dir);
            }
        }

        // ---------- One original set of flats for targets that share them ----------
        private class FlatKeeper
        {
            private readonly Dictionary<string, List<string>> _kept = new Dictionary<string, List<string>>(); private readonly Dictionary<string, string> _place = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase); public readonly bool Shared;
            public FlatKeeper(List<TargetAuditRow> selected, List<TargetAuditRow> all, string root, bool shared)
            {
                Shared = shared; string dir = Path.Combine(root, FlatSets.SharedName);
                var there = Directory.Exists(dir) ? ReadFlats(EnumerateSafeAstroFiles(dir).ToList(), null).Where(f => f.Category == "RawFlat" && f.Problem == null).ToList() : new List<ScannedFileItem>();
                foreach (var f in there) Keep(f);
                if (shared)
                {
                    var raw = selected.Where(r => r.DeleteMatchedRawCal).SelectMany(r => r.Files).Where(f => f.Category == "RawFlat" && f.Problem == null && File.Exists(f.FullPath));
                    foreach (var run in FlatSets.Split(there.Concat(raw), 30, dir)) foreach (var s in run.Shots) _place[s.File.FullPath] = Path.Combine(dir, FlatSets.Folder(run, s.File.Meta.Filter, false, true), Path.GetFileName(s.File.FullPath));
                }
                // Flats in targets that are not being cleaned up stay where they are, so they already are the original set
                else foreach (var r in all.Where(r => !selected.Contains(r) || !r.DeleteMatchedRawCal)) foreach (var f in r.Files.Where(x => x.Category == "RawFlat" && x.Problem == null && !x.IsDuplicate && File.Exists(x.FullPath))) Keep(f);
            }
            public void Keep(ScannedFileItem f) { List<string> l; string k = FlatSets.Key(f); if (!_kept.TryGetValue(k, out l)) _kept[k] = l = new List<string>(); l.Add(f.FullPath); }
            public string Twin(ScannedFileItem f) { List<string> l; return _kept.TryGetValue(FlatSets.Key(f), out l) ? l.FirstOrDefault(p => !SafeFiles.SamePath(p, f.FullPath) && FlatSets.Same(p, f.FullPath)) : null; }
            public string Place(ScannedFileItem f) { return _place[f.FullPath]; }
        }

        // ---------- Blink & Grade ----------
        private Button btnBlink;
        private async Task PickAndBlinkAsync()
        {
            string start = txtArchiveRoot.Text.Trim(); if (start == "") start = txtBaseDir.Text.Trim();
            string dir = SelectExplorerFolder("Select a Folder of Light Frames to Blink and Grade", start); if (dir != null) await BlinkAsync(dir);
        }
        private async Task BlinkAsync(string dir)
        {
            btnBlink.Enabled = false; List<string> files; string before = lblStorageSummary.Text; lblStorageSummary.Text = "Looking for light frames...";
            try
            {
                files = await Task.Run(() => (RootOfBadFrame(dir + Path.DirectorySeparatorChar + "x") != null ? FilesUnder(dir) : EnumerateSafeAstroFiles(dir).Select(f => f.FullName))
                    .Select(f => { var m = GetAstroMetadata(f); return Tuple.Create(f, ClassifyFileCategory(f, m), m.DateObs ?? DateTime.MaxValue); }).Where(x => x.Item2 == "RawLight").OrderBy(x => x.Item3).ThenBy(x => x.Item1, StringComparer.OrdinalIgnoreCase).Select(x => x.Item1).ToList());
            }
            catch (Exception ex) { NightBox.Show(this, ex.Message, "Blink & Grade"); return; }
            finally { btnBlink.Enabled = true; lblStorageSummary.Text = before; }
            if (files.Count == 0) { NightBox.Show(this, "No raw light frames were found in this folder.", "Blink & Grade"); return; }
            Grader.Damage = p => ImageCheck.Problem(p, true);
            using (var d = new BlinkDialog(files, Path.GetFileName(dir.TrimEnd('\\', '/')), (c, to) => MoveDiscarded(c, to, dir), (t, s) => SelectExplorerFolder(t, s))) d.ShowDialog(this);
        }
        private List<string> MoveDiscarded(List<FrameGrade> frames, string folder, string chosen)
        {
            if (chkArchiveDryRun.Checked) { Log(txtArchiveLog, "Blink & Grade: Dry run is on, so " + frames.Count + " frame(s) were not moved."); if (AutoAnswer == null) NightBox.Show(this, "Dry run is on, so nothing will be moved.\n\nUncheck Dry run on the archive tab to move frames.", "Blink & Grade"); return new List<string>(); }
            var names = new NameBook(); var plan = new List<PlanItem>();
            foreach (var g in frames)
            {
                string root = RootOfBadFrame(g.Path) ?? SkyCheck.TargetRoot(g.Path, chosen), dir = folder ?? Path.Combine(root, SkyCheck.RejectedName, SkyCheck.FilterFolder(g.Sky == null ? "" : g.Sky.Filter)), to = Path.Combine(dir, Path.GetFileName(g.Path));
                if (SafeFiles.SamePath(to, g.Path)) { Log(txtArchiveLog, "  Already in that folder: " + g.Path); continue; }
                plan.Add(new PlanItem { Do = true, Kind = PlanKind.Move, Source = g.Path, Dest = names.Reserve(to), Target = Path.GetFileName(root), Why = "Discarded in Blink & Grade" + (g.Score < 0 ? "" : ", score " + g.Score + ": " + g.Reason), SizeBytes = new FileInfo(g.Path).Length });
            }
            if (plan.Count == 0 || !EnoughSpace(plan)) return new List<string>();
            int ok = 0, failed = 0; _archUndoMgr.Begin("Move frames discarded in Blink & Grade");
            try { failed = ExecutePlan(plan, _archUndoMgr, s => Log(txtArchiveLog, s), v => { }, out ok); } finally { _archUndoMgr.End(); RefreshArrowButtons(); AsideLog.Last.Clear(); }
            Log(txtArchiveLog, "Blink & Grade: " + ok + " frame(s) moved" + (failed > 0 ? ", " + failed + " failed" : "") + ". Undo puts them back.");
            if (ok > 0 && _auditRows.Count > 0) { _auditRows.Clear(); btnExecuteArchive.Enabled = false; lblStorageSummary.Text = "Click 'Scan & Audit' to see the new layout."; }
            return plan.Where(p => !File.Exists(p.Source)).Select(p => p.Source).ToList();
        }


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
            txtLights.Text = Describe(_lightFolders, _lightFilesList.Count, items.Count) + (items.Count == 0 && !chkRecurse.Checked && _lightFolders.Count > 0 ? "  Check Include subfolders to look deeper." : "");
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

        private static string NameKey(string s) { return Regex.Replace(s ?? "", @"[\s_]+", "").ToLowerInvariant(); }
        private static readonly HashSet<string> TargetParts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "Frames", "Lights", "Flats", "Darks", "Biases", "DarkFlats", "Master_Cal", "Stacked", "PI" };
        private static readonly Dictionary<string, string> _rootCache = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        // The target folder that a path is in: the one that holds Frames. If targets are nested, it is the outer one.
        private static string TargetFolderOf(string path)
        {
            string found = null, d = path;
            while (!string.IsNullOrEmpty(d))
            {
                string up = Path.GetDirectoryName(d); if (string.IsNullOrEmpty(up)) break;
                if (Path.GetFileName(d).Equals("Frames", StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(Path.GetDirectoryName(up))) found = up;
                d = up;
            }
            return found ?? (Directory.Exists(Path.Combine(path, "Frames")) ? path : null);
        }

        // Where a target belongs. An existing folder for it is always used, so a second one is never made inside it.
        private static string GetObjectProjectRoot(string baseDest, string objName)
        {
            string clean = baseDest.Trim().TrimEnd('\\', '/'), key = clean + "|" + objName, root;
            if (clean.EndsWith(":")) clean += "\\";
            lock (_rootCache) { if (_rootCache.TryGetValue(key, out root)) return root; }
            root = FindProjectRoot(clean, objName);
            lock (_rootCache) _rootCache[key] = root;
            return root;
        }
        private static string FindProjectRoot(string dest, string objName)
        {
            string want = NameKey(objName), below = null;
            for (string d = dest; !string.IsNullOrEmpty(d); below = Path.GetFileName(d), d = Path.GetDirectoryName(d))
            {
                if (NameKey(Path.GetFileName(d)) != want || (below != null && !TargetParts.Contains(below))) continue;
                while (true)
                {
                    string up = Path.GetDirectoryName(d), up2 = string.IsNullOrEmpty(up) ? null : Path.GetDirectoryName(up);
                    if (string.IsNullOrEmpty(up2) || !Path.GetFileName(up).Equals("Frames", StringComparison.OrdinalIgnoreCase) || NameKey(Path.GetFileName(up2)) != want) return d;
                    d = up2;
                }
            }
            // The folder can have another name, such as Bubble for NGC 7635. It is used only when it already holds lights of this object.
            string other = TargetFolderOf(dest);
            if (other != null)
            {
                foreach (string l in new[] { Path.Combine(other, "Frames", "Lights"), Path.Combine(other, "Lights") })
                    if (Directory.Exists(l) && EnumerateSafeAstroFiles(l).Take(20).Any(f => NameKey(GetAstroMetadata(f.FullName).ObjectName) == want)) return other;
                dest = Path.GetDirectoryName(other) ?? other;
            }
            string exact = Path.Combine(dest, objName); if (Directory.Exists(exact) || !Directory.Exists(dest)) return exact;
            try { return Directory.GetDirectories(dest).FirstOrDefault(d => NameKey(Path.GetFileName(d)) == want) ?? exact; } catch { return exact; }
        }

        // After a sort: removes the folders it has emptied, and an empty copy of the target inside its own Frames folder
        private static void CleanAfterSort(List<PlanItem> plan, List<string> roots, List<string> queued, UndoRedoManager undo, Action<string> say)
        {
            Func<string, string, bool> inside = (p, d) => p.StartsWith(d.TrimEnd('\\', '/') + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
            foreach (string d in plan.Where(p => p.Do && p.Kind == PlanKind.Move && !File.Exists(p.Source)).Select(p => Path.GetDirectoryName(p.Source)).Distinct(StringComparer.OrdinalIgnoreCase).OrderByDescending(x => x.Length))
            {
                string top = roots.FirstOrDefault(x => inside(d, x)) ?? queued.FirstOrDefault(x => inside(d, x)); if (top != null) RemoveIfEmpty(d, top, undo);
            }
            Action<string> drop = d => { try { if (Directory.Exists(d) && !Directory.EnumerateFileSystemEntries(d).Any()) { Directory.Delete(d, false); undo.Add(OpType.RemoveFolder, d, null); } } catch { } };
            foreach (string root in roots)
            {
                foreach (string extra in ExtraTargets(root))
                {
                    // Only the old AstroBin list is left. A new one is made for the target.
                    var left = Directory.GetFiles(extra, "*", System.IO.SearchOption.AllDirectories); string csv = Path.Combine(root, "astrobin_acquisitions.csv");
                    if (left.Length == 1 && Path.GetFileName(left[0]).Equals("astrobin_acquisitions.csv", StringComparison.OrdinalIgnoreCase))
                    {
                        if (!File.Exists(csv)) { File.Move(left[0], csv); undo.Add(OpType.MoveFile, left[0], csv); left = new string[0]; }
                        else if (Recycler.Send(left[0], IntPtr.Zero)) left = new string[0];
                    }
                    if (left.Length > 0) { say("  [LEFT] " + extra + " still holds " + left.Length + " file(s), so it was not removed."); continue; }
                    foreach (string d in Directory.GetDirectories(extra, "*", System.IO.SearchOption.AllDirectories).OrderByDescending(x => x.Length).Concat(new[] { extra })) drop(d);
                }
                // Empty Night folders from earlier sorts
                foreach (string kind in new[] { "Lights", "Flats" })
                {
                    string dir = Path.Combine(root, "Frames", kind); if (!Directory.Exists(dir)) continue;
                    foreach (string n in Directory.GetDirectories(dir).SelectMany(x => Directory.GetDirectories(x, "Night_*")).Where(x => NightNumber(Path.GetFileName(x)) > 0 && !Directory.EnumerateFiles(x, "*", System.IO.SearchOption.AllDirectories).Any()).ToList())
                        foreach (string d in Directory.GetDirectories(n, "*", System.IO.SearchOption.AllDirectories).OrderByDescending(x => x.Length).Concat(new[] { n })) drop(d);
                }
            }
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
            using (var dlg = new AstroForm { Text = "Files Detected with 'NoFilter' (" + noFilterPaths.Count + ")", Size = new Size(760, 440), MinimumSize = new Size(520, 300), StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.Sizable, Font = new Font("Segoe UI", 9.5f) }) {
                var lbl = new Label { Text = "The following files did not contain a recognizable FILTER keyword in their header or filename:", Location = new Point(14, 12), Size = new Size(715, 22), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
                var box = new TextBox { Location = new Point(14, 38), Size = new Size(716, 312), Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Both, WordWrap = false, Font = new Font("Consolas", 9f), Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right, Text = noFilterPaths.Count > 0 ? string.Join(Environment.NewLine, noFilterPaths) : "No 'NoFilter' files currently cached." };
                var btnCopy = new Button { Text = "Copy List to Clipboard", Location = new Point(14, 360), Size = new Size(165, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
                btnCopy.Click += (s, e) => { if (noFilterPaths.Count > 0) Clipboard.SetText(box.Text); };
                var btnClose = new Button { Text = "Close", DialogResult = DialogResult.OK, Location = new Point(650, 360), Size = new Size(80, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
                dlg.Controls.AddRange(new Control[] { lbl, box, btnCopy, btnClose });
                dlg.ShowDialog(this);
            }
        }
        // Filters for the dropdown: kind, AstroBin equipment ID, name as AstroBin writes it. Add a line to add a filter.
        private const string AbCatalogText = @"HA|1385|ZWO H-alpha 7nm
OIII|1381|ZWO O-III 7nm
SII|1389|ZWO S-II 7nm
LUM|1365|ZWO Luminance
RED|1369|ZWO Red
GREEN|1373|ZWO Green
BLUE|1377|ZWO Blue
HA|1955|ZWO H-alpha 7nm 1.25""
OIII|2707|ZWO O-III 7nm 1.25""
SII|2260|ZWO S-II 7nm 1.25""
LUM|1958|ZWO Luminance 1.25""
RED|1956|ZWO Red 1.25""
GREEN|1954|ZWO Green 1.25""
BLUE|1957|ZWO Blue 1.25""
LUM|5651|ZWO Luminance 31 mm
LUM|5652|ZWO Luminance 36 mm
OIII|2624|ZWO O-III 7nm 36mm
MULTI|1393|ZWO Duo-Band
MULTI|5644|ZWO Duo-Band 1.25""
MULTI|2216|ZWO Duo-Band 2""
LUM|1395|ZWO UV IR CUT
LUM|5661|ZWO UV IR CUT 1.25""
SII|35|Antlia 3nm Narrowband Sulfur II
SII|4394|Antlia 3nm Narrowband Sulfur II 1.25""
SII|2609|Antlia 3nm Narrowband Sulfur II 2""
SII|4396|Antlia 3nm Narrowband Sulfur II 36 mm
HA|2611|Antlia 3nm Narrowband H-alpha 2""
HA|4387|Antlia 3nm Narrowband H-alpha 31 mm
HA|4388|Antlia 3nm Narrowband H-alpha 36 mm
HA|46|Antlia 3.5nm Narrowband H-alpha
HA|4375|Antlia 3.5nm Narrowband H-alpha 36 mm
HA|14818|Antlia H-alpha 7nm 36 mm
GREEN|4049|Antlia V-Pro G 36mm
MULTI|26995|Antlia ALP-T Dualband 3nm Ha & OIII 2""
HA|4500|Astrodon H-alpha 3nm 50x50 mm
OIII|119|Astrodon OIII 3nm
OIII|4504|Astrodon OIII 3nm 36 mm
SII|113|Astrodon SII 3nm
OTHER|7657|Astrodon NII 3nm
HA|4663|Astronomik H-alpha CCD 6nm 2""
OIII|2256|Astronomik OIII CCD 6nm 1.25""
OIII|4748|Astronomik OIII CCD 12nm 50 mm
RED|4887|Astronomik Type 2c Red 2""
GREEN|263|Astronomik Deep-Sky Green
LUM|277|Astronomik L-1 Luminance UV/IR Block
LUM|292|Astronomik L-2 Luminance UV/IR Block
LUM|3037|Astronomik L-3 Luminance UV/IR Block 1.25""
LUM|4729|Astronomik L-3 Luminance UV/IR Block 2""
HA|822|Baader H-alpha Ultra-Narrowband 3.5nm (CMOS-Optimized)
HA|4261|Baader H-alpha Ultra-Narrowband 3.5nm (CMOS-Optimized) 50.4 mm
HA|5017|Baader H-alpha 6.5nm (CMOS-Optimized) 2""
HA|5024|Baader H-alpha 7nm 2""
OIII|5068|Baader O-III 6.5nm (CMOS-Optimized) 1.25""
OIII|5069|Baader O-III 6.5nm (CMOS-Optimized) 2""
SII|5118|Baader S-II 6.5nm (CMOS-Optimized) 2""
LUM|2411|Baader UV/IR Cut / Luminance 2""
RED|5110|Baader Red (CMOS-Optimized) 2""
RED|5112|Baader Red (CMOS-Optimized) 50 mm
GREEN|5006|Baader Green (CMOS-Optimized) 2""
GREEN|5009|Baader Green (CMOS-Optimized) 50 mm
BLUE|738|Baader Blue (CMOS-Optimized)
BLUE|4987|Baader Blue (CMOS-Optimized) 1.25""
BLUE|4988|Baader Blue (CMOS-Optimized) 2""
BLUE|4989|Baader Blue (CMOS-Optimized) 31 mm
BLUE|2628|Baader Blue (CMOS-Optimized) 36 mm
HA|5237|Chroma H-alpha 3nm Bandpass 36 mm
HA|5238|Chroma H-alpha 3nm Bandpass 50 mm
HA|5239|Chroma H-alpha 3nm Bandpass 50x50 mm
OIII|955|Chroma OIII 3nm Bandpass
OIII|5287|Chroma OIII 3nm Bandpass 1.25""
OIII|4160|Chroma OIII 3nm Bandpass 2""
OIII|5289|Chroma OIII 3nm Bandpass 36 mm
MULTI|1208|Optolong L-eNhance
MULTI|2621|Optolong L-eNhance 2""
MULTI|2619|Optolong L-eXtreme 1.25""
MULTI|2618|Optolong L-eXtreme 2""
MULTI|6634|Optolong L-Ultimate 2""
MULTI|1211|Optolong L-Pro
MULTI|5501|Optolong L-Pro 1.25""
MULTI|2148|Optolong L-Pro 2""
HA|5497|Optolong H-Alpha 7nm 36 mm
OIII|5514|Optolong OIII 6.5nm 1.25""
LUM|5532|Optolong UV/IR cut 2""
MULTI|39040|SVBony SV220 3nm H-alpha & OIII 2""
RED|5613|SVBony Red 2""";
        private const string AbChoose = "(choose your filter)", AbOther = "(not in this list: type or paste its ID)";
        private static readonly List<string[]> AbCatalog = AbCatalogText.Replace("\r", "").Split('\n').Select(l => l.Split('|')).Where(p => p.Length == 3).ToList();
        private Dictionary<string, string> _abCustom = new Dictionary<string, string>(); // filters the user added: ID, name

        // Turns "4049", or the address of a filter's AstroBin page, into the ID. Adds the name when the address has one.
        private static string ParseAstroBinId(string text, out string name) {
            name = ""; string s = (text ?? "").Trim();
            var m = Regex.Match(s, @"/filter/(\d+)(?:/([^/?#\s]+))?", RegexOptions.IgnoreCase); if (!m.Success) return s;
            if (m.Groups[2].Success) name = Regex.Replace(Uri.UnescapeDataString(m.Groups[2].Value).Replace('-', ' ').Replace('|', ' '), @"\b[a-z]", x => x.Value.ToUpperInvariant()).Trim();
            return m.Groups[1].Value;
        }
        // Filters of the same kind come first (all Ha filters for "H"), then multiband, then the rest
        private static List<string> OrderFilterNames(string fitsName, List<string[]> all) {
            string kind = CanonicalFilterKey(fitsName);
            return all.OrderBy(p => p[0] == kind ? 0 : p[0] == "MINE" ? 1 : p[0] == "MULTI" ? 2 : 3).Select(p => p[2]).ToList();
        }

        private void ShowAstroBinFilterDialog() {
            var noFilterFiles = new List<string>();
            using (var dlg = new AstroForm { Text = "AstroBin Numeric Filter IDs", Size = new Size(760, 450), MinimumSize = new Size(600, 340), StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.Sizable, Font = new Font("Segoe UI", 9.5f) }) {
                var lblHelp = new Label { Text = "Map your filter names to AstroBin: choose your filter from the dropdown and its ID is filled in. Not in the list? Open the filter's page on AstroBin, copy the address and paste it in the ID column.", Location = new Point(16, 12), Size = new Size(712, 40), Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right };
                var grid = new DataGridView { Location = new Point(16, 56), Size = new Size(712, 296), AllowUserToAddRows = true, AllowUserToDeleteRows = true, RowHeadersVisible = false, AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, BackgroundColor = Color.White, Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right };
                grid.Columns.Add("FitsFilter", "FITS Filter Name"); grid.Columns.Add("AstroBinId", "AstroBin ID");
                // The ID stays in column 1, so everything else that reads this table works as before. The dropdown is only shown between the two.
                var custom = new Dictionary<string, string>(_abCustom);
                Func<List<string[]>> allFilters = () => custom.Where(kv => !AbCatalog.Any(p => p[1] == kv.Key)).Select(kv => new[] { "MINE", kv.Key, kv.Value + " [" + kv.Key + "]" }).Concat(AbCatalog).ToList();
                var pick = new DataGridViewComboBoxColumn { Name = "Pick", HeaderText = "Your Filter (choose from the list)", DropDownWidth = 430, MaxDropDownItems = 18, FlatStyle = Night.On ? FlatStyle.Flat : FlatStyle.Standard, SortMode = DataGridViewColumnSortMode.NotSortable };
                grid.Columns.Add(pick); grid.Columns[1].DisplayIndex = 2; grid.Columns[0].FillWeight = 24; pick.FillWeight = 58; grid.Columns[1].FillWeight = 18;
                bool syncing = false;
                // Fills a row's dropdown and shows the filter that belongs to its ID
                Action<DataGridViewRow> syncRow = r => {
                    bool was = syncing; syncing = true;
                    try {
                        var all = allFilters(); var cell = (DataGridViewComboBoxCell)r.Cells[2]; string id = (r.Cells[1].Value ?? "").ToString().Trim();
                        var hit = all.FirstOrDefault(p => p[1] == id);
                        cell.Value = null; cell.Items.Clear(); cell.Items.Add(AbChoose); cell.Items.AddRange(OrderFilterNames((r.Cells[0].Value ?? "").ToString(), all).Cast<object>().ToArray()); cell.Items.Add(AbOther);
                        cell.Value = hit != null ? hit[2] : id.Length > 0 ? AbOther : AbChoose;
                    } finally { syncing = was; }
                };
                pick.Items.Add(AbChoose); pick.Items.AddRange(allFilters().Select(p => (object)p[2]).ToArray()); pick.Items.Add(AbOther);
                grid.DataError += (s, e) => { e.ThrowException = false; };
                grid.EditingControlShowing += (s, e) => { var cb = e.Control as ComboBox; if (cb == null) return; cb.DrawItem -= NightComboDraw; if (!Night.On) return; cb.DrawItem += NightComboDraw; if (cb.DrawMode == DrawMode.OwnerDrawFixed) return; bool was = syncing; syncing = true; int keep = cb.SelectedIndex; cb.DrawMode = DrawMode.OwnerDrawFixed; if (cb.SelectedIndex != keep) cb.SelectedIndex = keep; syncing = was; };
                grid.CellClick += (s, e) => { if (e.RowIndex < 0 || e.ColumnIndex != 2) return; int row = e.RowIndex;
                    grid.BeginInvoke(new Action(() => { if (grid.IsDisposed || grid.CurrentCell == null || grid.CurrentCell.ColumnIndex != 2 || grid.CurrentCell.RowIndex != row) return; grid.BeginEdit(true); var cb = grid.EditingControl as ComboBox; if (cb != null) cb.DroppedDown = true; })); };
                grid.CurrentCellDirtyStateChanged += (s, e) => { if (!syncing && grid.IsCurrentCellDirty && grid.CurrentCell != null && grid.CurrentCell.ColumnIndex == 2) grid.CommitEdit(DataGridViewDataErrorContexts.Commit); };
                grid.CellValueChanged += (s, e) => {
                    if (syncing || e.RowIndex < 0) return; var r = grid.Rows[e.RowIndex]; syncing = true;
                    try {
                        if (e.ColumnIndex == 2) {
                            string picked = (r.Cells[2].Value ?? "").ToString(); var hit = allFilters().FirstOrDefault(p => p[2] == picked);
                            if (hit != null) {
                                r.Cells[1].Value = hit[1];
                                string n = hit[0] == "HA" ? "Ha" : hit[0] == "LUM" ? "Lum" : hit[0] == "OIII" || hit[0] == "SII" ? hit[0] : hit[0] == "RED" ? "Red" : hit[0] == "GREEN" ? "Green" : hit[0] == "BLUE" ? "Blue" : "";
                                if (n.Length > 0 && string.IsNullOrWhiteSpace((r.Cells[0].Value ?? "").ToString())) r.Cells[0].Value = n;
                            }
                            else if (picked.Length == 0) syncRow(r);
                            else if (picked == AbChoose) r.Cells[1].Value = "";
                            else if (picked == AbOther) {
                                string old = (r.Cells[1].Value ?? "").ToString().Trim(); if (allFilters().Any(p => p[1] == old)) r.Cells[1].Value = "";
                                grid.BeginInvoke(new Action(() => { if (r.Index >= 0 && !grid.IsDisposed) { grid.CurrentCell = r.Cells[1]; grid.BeginEdit(true); } }));
                            }
                        }
                        else {
                            if (e.ColumnIndex == 1) {
                                string name, id = ParseAstroBinId((r.Cells[1].Value ?? "").ToString(), out name); r.Cells[1].Value = id;
                                if (name.Length > 0 && !AbCatalog.Any(p => p[1] == id)) { custom[id] = name; foreach (DataGridViewRow o in grid.Rows) if (!o.IsNewRow && o != r) syncRow(o); }
                            }
                            syncRow(r);
                        }
                    } finally { syncing = false; }
                };
                var btnNoFlt = new Button { Text = "View NoFilter (0)", Location = new Point(196, 364), Size = new Size(125, 30), Enabled = false, Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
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
                    foreach (DataGridViewRow gr in grid.Rows) if (!gr.IsNewRow) syncRow(gr);
                    btnNoFlt.Text = "View NoFilter (" + noFilterFiles.Count + ")"; btnNoFlt.Enabled = noFilterFiles.Count > 0;
                };
                var initialDetected = new List<string>();
                foreach (var r in _auditRows) foreach (var f in r.Files.Where(x => x.Category == "RawLight")) { string fn = (f.Meta.Filter ?? "").Trim(); if (!string.IsNullOrWhiteSpace(fn)) { initialDetected.Add(fn); if (fn.Equals("NoFilter", StringComparison.OrdinalIgnoreCase)) noFilterFiles.Add(f.FullPath); } }
                populateGrid(initialDetected, false);
                var btnScan = new Button { Text = "Detect from FITS Headers", Location = new Point(16, 364), Size = new Size(174, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Left };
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
                var btnOk = new Button { Text = "Save", DialogResult = DialogResult.OK, Location = new Point(560, 364), Size = new Size(80, 30), BackColor = Color.FromArgb(0, 120, 215), ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
                var btnCancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, Location = new Point(648, 364), Size = new Size(80, 30), Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
                dlg.Controls.AddRange(new Control[] { lblHelp, grid, btnScan, btnNoFlt, btnOk, btnCancel });
                dlg.AcceptButton = btnOk; dlg.CancelButton = btnCancel;
                btnOk.Click += (s, e) => grid.EndEdit();
                if (dlg.ShowDialog(this) == DialogResult.OK) {
                    var updated = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                    foreach (DataGridViewRow r in grid.Rows) { if (r.IsNewRow) continue; string k = (r.Cells[0].Value ?? "").ToString().Trim(); string v = (r.Cells[1].Value ?? "").ToString().Trim(); if (!string.IsNullOrWhiteSpace(k) && !string.IsNullOrWhiteSpace(v)) updated[k] = v; }
                    _abFilterIds = updated; _abCustom = custom; SaveAppSettings();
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
                label = "Night_" + (map.Values.Select(v => NightNumber(v)).DefaultIfEmpty(0).Max() + 1);
                map[sessionDay] = label;
            }
            return label;
        }

        private void Log(TextBox box, string msg) { if (box.InvokeRequired) box.Invoke(new Action(() => box.AppendText(msg + Environment.NewLine))); else box.AppendText(msg + Environment.NewLine); }

        private static void GenerateSirilScript(string objRoot) {
            bool hasBias = Directory.Exists(Path.Combine(objRoot, "biases")) && Directory.EnumerateFiles(Path.Combine(objRoot, "biases")).Any();
            bool hasDark = Directory.Exists(Path.Combine(objRoot, "darks")) && Directory.EnumerateFiles(Path.Combine(objRoot, "darks")).Any();
            bool hasFlat = Directory.Exists(Path.Combine(objRoot, "flats")) && Directory.EnumerateFiles(Path.Combine(objRoot, "flats")).Any();
            string ld = Path.Combine(objRoot, "lights"); if (!Directory.Exists(ld)) return;
            var first = EnumerateSafeAstroFiles(ld).FirstOrDefault(); if (first == null) return;
            bool color = GetAstroMetadata(first.FullName).IsColor;
            Directory.CreateDirectory(Path.Combine(objRoot, "process"));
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
            string calCmd = "calibrate light" + (hasDark ? " -dark=../masters/dark_stacked" : "") + (hasFlat ? " -flat=../masters/pp_flat_stacked" : "") + (hasDark ? " -cc=dark" : "") + (color ? " -cfa -equalize_cfa -debayer" : "");
            sb.AppendLine(calCmd);
            sb.AppendLine("register pp_light\r\nstack r_pp_light rej 3 3 -norm=addscale -output_norm" + (color ? " -rgb_equal" : "") + " -out=../result");
            sb.AppendLine("cd ..\r\nclose");
            Directory.CreateDirectory(Path.Combine(objRoot, "masters"));
            File.WriteAllText(Path.Combine(objRoot, "Siril_Preprocess.ssf"), sb.ToString(), Encoding.ASCII);
        }

        private static IEnumerable<FileInfo> EnumerateSafeAstroFiles(string rootDir)
        {
            var validExts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".fit", ".fits", ".fts", ".xisf" };
            var stack = new Stack<string>(); stack.Push(rootDir);
            while (stack.Count > 0) {
                string current = stack.Pop();
                string cn = Path.GetFileName(current) ?? "";
                if (current != rootDir && (cn.EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase) || cn == SafeFiles.HoldingName || cn == SafeFiles.DamagedName || cn == SkyCheck.FolderName || cn == SkyCheck.RejectedName || cn.Equals("process", StringComparison.OrdinalIgnoreCase))) continue;
                if (current != rootDir) try { if ((File.GetAttributes(current) & FileAttributes.ReparsePoint) != 0) continue; } catch { continue; }
                string[] subDirs = new string[0], files = new string[0];
                try { subDirs = Directory.GetDirectories(current); } catch { }
                try { files = Directory.GetFiles(current); } catch { }
                foreach (string d in subDirs) stack.Push(d);
                foreach (string f in files) if (validExts.Contains(Path.GetExtension(f))) yield return new FileInfo(f);
            }
        }

        private async Task ScanArchiveAsync()
        {
            SaveAppSettings(); string root = txtArchiveRoot.Text.Trim();
            if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root)) { NightBox.Show("Select a valid Archive Root Folder first.", "Invalid Folder", MessageBoxButtons.OK, MessageBoxIcon.Warning); return; }
            btnScanArchive.Enabled = false; btnExecuteArchive.Enabled = false; txtArchiveLog.Clear(); _auditRows.Clear();

            var ignoreSet = new HashSet<string>(txtIgnoreFolders.Text.Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries).Select(x => x.Trim()), StringComparer.OrdinalIgnoreCase);
            var targetDirs = Directory.GetDirectories(root).Where(d => !ignoreSet.Contains(Path.GetFileName(d)) && Path.GetFileName(d) != SafeFiles.HoldingName && Path.GetFileName(d) != FlatSets.SharedName && !Path.GetFileName(d).EndsWith(".pxiproject", StringComparison.OrdinalIgnoreCase)).OrderBy(d => Path.GetFileName(d)).ToList();

            var swScan = Stopwatch.StartNew();
            bool deep = chkDeepArch.Checked;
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
                    rows.Add(AnalyzeSingleTargetFolder(dir, deep));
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
            foreach (var bad in _auditRows.SelectMany(x => x.Files).Where(f => f.Problem != null)) Log(txtArchiveLog, "  [DAMAGED] " + bad.FullPath + ": " + bad.Problem);
            string hrs = ExposureTotals(_auditRows.SelectMany(x => x.Files)); if (hrs != "") Log(txtArchiveLog, "Total exposure time: " + hrs);
            Log(txtArchiveLog, string.Format("Audit complete in {0} ({1:N0} files scanned across {2} targets).", elapsedStr, totalFiles, _auditRows.Count));
            btnScanArchive.Enabled = true; btnExecuteArchive.Enabled = _auditRows.Count > 0;
        }
        private static string FormatCalStatus(int rawCount, List<ScannedFileItem> masters)
        {
            if (masters.Count > 0 && rawCount > 0) return string.Format("{0} .fit + {1} Mst", rawCount, masters.Count);
            if (masters.Count > 0) return string.Format("Only {0} ({1})", masters.Select(m => m.Meta.MasterSoftware).FirstOrDefault(s => !string.IsNullOrEmpty(s)) ?? "Master", masters.Count);
            return rawCount > 0 ? string.Format("Only .fit ({0})", rawCount) : "None";
        }

        public static double AngularDiff(double a, double b) { double d = Math.Abs((a % 180.0) - (b % 180.0)); return d > 90.0 ? 180.0 - d : d; }        private void RecomputeFlatGroups()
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
            RefreshCleanupInfo();
            var sorted = _auditRows.OrderBy(r => r.FlatGroup).ThenBy(r => r.MinDate ?? DateTime.MaxValue).ThenBy(r => r.TargetFolder).ToList();
            _auditRows.Clear();
            foreach (var item in sorted) _auditRows.Add(item);
            dgvAudit.Refresh();
        }

        private void UpdateStorageSummaryLabel()
        {
            long tot = _auditRows.Sum(r => r.TotalSizeBytes), dup = _auditRows.Sum(r => r.DuplicateBytes), xisf = _auditRows.Sum(r => r.IntermediateXisfBytes), elig = _auditRows.Sum(r => r.ReclaimableRawCalBytes), sel = _auditRows.Where(r => r.DeleteMatchedRawCal).Sum(r => r.ReclaimableRawCalBytes);
            lblStorageSummary.Text = string.Format("Scanned: {0} ({1} targets)  |  Duplicates: {2}  |  PixInsight leftovers: {3}  |  Verified .fit: {4}  |  Total Cleanup: {5}", FormatBytes(tot), _auditRows.Count, FormatBytes(dup), FormatBytes(xisf), FormatBytes(elig), FormatBytes(dup + (chkCleanXisf.Checked ? xisf : 0) + sel));
        }

        public static string FormatBytes(long b) { if (b <= 0) return "0 MB"; double gb = b / 1073741824.0; return gb >= 1.0 ? gb.ToString("0.00") + " GB" : (b / 1048576.0).ToString("0.0") + " MB"; }
        private static string CsvEsc(string s) { return "\"" + (s ?? "").Replace("\"", "\"\"") + "\""; }

        private void ExportAuditReport()
        {
            if (_auditRows.Count == 0) { NightBox.Show("Run 'Scan & Audit' first.", "No Data", MessageBoxButtons.OK, MessageBoxIcon.Information); return; }
            using (var dlg = new SaveFileDialog { Title = "Save Archive Audit Report", Filter = "Color-Coded Excel Spreadsheet (*.xls)|*.xls|CSV Spreadsheet (*.csv)|*.csv|Formatted Text (*.txt)|*.txt|Markdown (*.md)|*.md|JSON Snapshot (*.json)|*.json", FileName = "Astro_Archive_Audit_" + DateTime.Now.ToString("yyyyMMdd_HHmm") }) {
                if (!string.IsNullOrWhiteSpace(txtArchiveRoot.Text) && Directory.Exists(txtArchiveRoot.Text)) dlg.InitialDirectory = txtArchiveRoot.Text;
                if (Night.File(dlg) != DialogResult.OK) return;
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
                    sb.AppendLine("<table><thead><tr><th>Run</th><th>Target Folder</th><th>Flat Group</th><th>Date Range</th><th>Rotation</th><th>Lights</th><th>Exposure Time</th><th>Problems</th><th>Flats</th><th>Darks</th><th>Biases</th><th>Del .fit</th><th>Reclaimable</th><th>Reorg Plan</th></tr></thead><tbody>");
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
                            System.Net.WebUtility.HtmlEncode(r.LightsSummary + "|" + (r.ExposureSummary ?? "") + "|" + (r.ProblemSummary ?? "")).Replace("|", "</td><td>"),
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
                    var sb = new StringBuilder(); sb.AppendLine("Include,TargetFolder,FlatGroup,DateRange,Rotation,Lights,ExposureTime,Problems,Flats,Darks,Biases,DeleteRawFit,DuplicateSize,MasterMatchedCalSize,ActionPlan");
                    foreach (var r in _auditRows) sb.AppendLine(string.Join(",", new[] { r.Include.ToString(), CsvEsc(r.TargetFolder), CsvEsc(r.FlatGroup), CsvEsc(r.DateRange), CsvEsc(r.RotationSummary), CsvEsc(r.LightsSummary), CsvEsc(r.ExposureSummary), CsvEsc(r.ProblemSummary), CsvEsc(r.FlatsStatus), CsvEsc(r.DarksStatus), CsvEsc(r.BiasStatus), r.DeleteMatchedRawCal.ToString(), CsvEsc(FormatBytes(r.DuplicateBytes)), CsvEsc(FormatBytes(r.ReclaimableRawCalBytes)), CsvEsc(r.ActionPlan) }));
                    File.WriteAllText(dlg.FileName, sb.ToString(), Encoding.UTF8);
                } else {
                    var sb = new StringBuilder(); sb.AppendLine("# ASTROPHOTOGRAPHY ARCHIVE AUDIT (" + DateTime.Now.ToString("yyyy-MM-dd HH:mm") + ")\n" + lblStorageSummary.Text + "\n" + new string('=', 75));
                    foreach (var g in _auditRows.GroupBy(r => r.FlatGroup)) { sb.AppendLine("\n## " + g.Key); foreach (var r in g) sb.AppendLine(string.Format("  - {0} | {1} | Rot: {2} | {3} | Flats: {4} | Darks: {5} | Bias: {6} | Reclaim: {7}", r.TargetFolder, r.DateRange, r.RotationSummary, r.LightsSummary + (string.IsNullOrEmpty(r.ExposureSummary) ? "" : " (" + r.ExposureSummary + ")") + (string.IsNullOrEmpty(r.ProblemSummary) ? "" : ", " + r.ProblemSummary), r.FlatsStatus, r.DarksStatus, r.BiasStatus, r.ReclaimableDisplay)); }
                    File.WriteAllText(dlg.FileName, sb.ToString(), Encoding.UTF8);
                }
                Log(txtArchiveLog, "Report saved: " + dlg.FileName);
            }
        }

        private void LoadAuditSnapshot()
        {
            using (var dlg = new OpenFileDialog { Title = "Load Saved Audit Snapshot (.json)", Filter = "JSON Snapshot (*.json)|*.json" }) {
                if (Night.File(dlg) != DialogResult.OK) return;
                try { var list = new JavaScriptSerializer { MaxJsonLength = Int32.MaxValue }.Deserialize<List<TargetAuditRow>>(File.ReadAllText(dlg.FileName, Encoding.UTF8)); if (list != null) { _auditRows.Clear(); foreach (var i in list) _auditRows.Add(i); RecomputeFlatGroups(); UpdateStorageSummaryLabel(); btnExecuteArchive.Enabled = _auditRows.Count > 0; Log(txtArchiveLog, "Loaded: " + dlg.FileName); } }
                catch (Exception ex) { NightBox.Show("Load error: " + ex.Message, "Error", MessageBoxButtons.OK, MessageBoxIcon.Error); }
            }
        }
        private void ShowUserGuide(string sectionAnchor) {
            if (_guideForm != null && !_guideForm.IsDisposed) {
                _guideForm.BringToFront();
                LoadGuide(sectionAnchor);
                return;
            }
            _guideForm = new AstroForm {
                Text = "AstroTidy v1.2.1   User Guide",
                Size = new Size(1060, 740), MinimumSize = new Size(760, 520),
                StartPosition = FormStartPosition.CenterScreen, ShowIcon = true
            };
            try { _guideForm.Icon = this.Icon; } catch { }
            _guideForm.BackColor = Night.On ? Night.Back : Color.White;
            _guideBrowser = new WebBrowser { Dock = DockStyle.Fill, IsWebBrowserContextMenuEnabled = true, WebBrowserShortcutsEnabled = true, Visible = false };
            _guideForm.Controls.Add(_guideBrowser);
            _guideBrowser.DocumentCompleted += (s, e) => { try { if (!string.IsNullOrEmpty(_guideAnchor)) { var el = _guideBrowser.Document.GetElementById(_guideAnchor); if (el != null) el.ScrollIntoView(true); } } catch { } _guideAnchor = null; _guideBrowser.Visible = true; };
            LoadGuide(sectionAnchor);
            _guideForm.Show(this);
        }
        private WebBrowser _guideBrowser; private string _guideAnchor;
        private void LoadGuide(string anchor) { _guideAnchor = anchor; _guideForm.BackColor = Night.On ? Night.Back : Color.White; _guideBrowser.Visible = false; _guideBrowser.DocumentText = BuildGuideHtml(Night.On); }

        private static string BuildGuideHtml(bool night) {
            string css = !night ? "" : @"
html{scrollbar-base-color:#2a0909;scrollbar-face-color:#5a1616;scrollbar-track-color:#150505;scrollbar-arrow-color:#e03838;scrollbar-shadow-color:#2a0909;scrollbar-3dlight-color:#2a0909;scrollbar-highlight-color:#2a0909;scrollbar-darkshadow-color:#150505;}
body{color:#d23434;background:#0e0404;}
#nav{background:#180606;color:#c83232;scrollbar-face-color:#5a1616;scrollbar-track-color:#150505;scrollbar-arrow-color:#e03838;}
#nav h2,#nav a:hover{color:#ee4242;} #nav .sub{color:#962626;border-bottom-color:#3c1010;} #nav a{color:#c83232;} #nav a:hover{background:#3c1010;} #nav .sec{color:#962626;}
h1,h2,h3,b,th{color:#ee4242;} h1{border-bottom-color:#8c2222;} h2{border-bottom-color:#4c1414;}
.card,.warn,.tip{background:#1a0707;border-color:#4c1414;border-left-color:#b02c2c;} .warn{border-left-color:#ee4242;} .tip{border-left-color:#8c2222;}
code{background:#2a0b0b;border-color:#4c1414;color:#e03838;} table{background:#160606;} th,td{border-color:#4c1414;} th{background:#2a0b0b;} a{color:#ee4242;}
::selection{background:#6e1c1c;color:#ee4242;}";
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
" + css + @"</style></head><body>
<div id='nav'>
<h2>AstroTidy v1.2.1</h2><div class='sub'>Complete Reference Guide<br>Press <b>Ctrl+F</b> anytime to search</div>
<div class='sec'>Getting Started</div>
<a href='#overview'>1. Overview &amp; Formats</a>
<a href='#topbar'>2. Undo &amp; Night Mode</a>
<div class='sec'>Tab 1: New Session Sorter</div>
<a href='#tab1'>3. Session Sorter Overview</a>
<a href='#t1-queue'>4. Lights Queue &amp; Live Summary</a>
<a href='#t1-modes'>5. PixInsight vs. Siril Layouts</a>
<a href='#t1-cal'>6. Multi-Dark &amp; Temp/Gain Match</a>
<div class='sec'>Tab 2: Archive Reorganizer</div>
<a href='#tab2'>7. Scan &amp; Audit Engine</a>
<a href='#t2-groups'>8. Flat Grouping &amp; Flip Math</a>
<a href='#t2-safeguards'>9. Cleaning Up Safely</a>
<a href='#t2-autocal'>10. AutoCal Master Harvester</a>
<a href='#t2-reports'>11. Reports &amp; Folder Dates</a>
<a href='#t2-sky'>12. Scan for Obstructions</a>
<a href='#t2-astrobin'>13. AstroBin CSV Exporter</a>
<div class='sec'>Tab 3: Flat Sorter</div>
<a href='#tab3'>14. Sorting Flats</a>
<div class='sec'>Reference</div>
<a href='#news'>What's New</a>
<a href='#license'>License</a>
<a href='#faq'>15. Troubleshooting &amp; FAQ</a>
</div><div id='main'><h1>AstroTidy User Guide</h1>
<p><b>AstroTidy</b> is a native Windows FITS &amp; XISF astrophotography project organizer designed to sort incoming imaging sessions and audit, deduplicate, calibrate, and standardize multi-year deep-sky archives for <b>PixInsight (WBPP)</b> and <b>Siril</b>.</p>

<h2 id='overview'>1. Overview</h2>
<p>AstroTidy sorts new imaging sessions and cleans up older folders, ready for <b>PixInsight (WBPP)</b> or <b>Siril</b>. It works with <code>.fit</code>, <code>.fits</code>, <code>.fts</code> and <code>.xisf</code> files.</p>
<div class='card'><b>How it keeps your files safe</b><ul>
<li>You see every planned change in a list, and nothing happens until you agree.</li>
<li>A file is never overwritten. If a different file already has the same name, the new one gets a number added, such as <code>_2</code>.</li>
<li>Files are never deleted. Extra files go to a holding folder called <code>_AstroTidy Removed</code>, and you decide when to clear it.</li>
<li>Finished and processed images stay where they are.</li>
<li>Anything that could not be moved is listed with the reason.</li></ul></div>
<p>What a file is comes from its header. Its name and folder are used only when the header does not say.</p>

<h2 id='topbar'>2. Undo, Redo and Night Mode</h2>
<ul><li><b>Undo and Redo:</b> Use the arrows at the top left of each tab, or <code>Ctrl+Z</code> and <code>Ctrl+Y</code>. The last 30 jobs on each tab are remembered, even after you close AstroTidy.</li>
<li><b>What Undo can't do:</b> It can't bring back files that you sent to the Recycle Bin or changed yourself. It tells you about each file it could not put back.</li>
<li><b>Night Mode:</b> The button at the top right turns the app dim red. <b>Night: whole screen red</b>, on the archive tab, also covers other programs.</li>
<li><b>Settings</b> are saved automatically.</li></ul>

<h2 id='tab1'>3. Tab 1: New Session Sorter</h2>
<p>Use this after an imaging night to sort new files into target folders.</p><ol>
<li>Drop your session folder on the window, or use <b>+ Folder</b>.</li><li>Choose a <b>Destination Folder</b>.</li><li>Add darks, flats and biases if you want them sorted too.</li>
<li>Click <b>Review &amp; Sort Files</b>, look through the list, and click <b>Make These Changes</b>.</li></ol>
<ul><li><b>Copy or move:</b> Checked boxes copy your files. Unchecked boxes move them. When a calibration file is used by several targets, each one gets a copy and only the last one gets the original.</li>
<li><b>Images you already have</b> are left alone and listed as already in the project.</li>
<li><b>Night numbers</b> continue from the nights that are already in the project.</li>
<li><b>Existing target folders</b> are always used. This also works if you choose a folder inside the target, such as <code>Frames</code>, or if the name is spelled <code>M1</code> instead of <code>M 1</code>.</li>
<li><b>Folders that the sort has emptied</b> are removed. Undo brings them back.</li>
<li><b>Check every image for damage first</b> finds files that are cut off or scrambled. They are left where they are and listed in the log.</li>
<li><b>Dry run</b> shows the same list, but cannot change anything.</li></ul>

<h2 id='t1-queue'>4. Lights Queue &amp; Live Queue Summary</h2>
<p>Drag and drop one or more session folders (or individual files) anywhere onto the window or queue box. AstroTidy immediately scans headers in the background and populates the <b>Live Queue Summary</b> banner with detected <b>Targets</b>, <b>Filters</b>, <b>Exposure Lengths</b>, <b>Sensor Temperature (°C)</b>, and <b>Gain</b>.</p>

<h2 id='t1-modes'>5. PixInsight Ready vs. Siril Ready Layouts</h2>
<table><tr><th>Frame Type</th><th>PixInsight Ready Structure</th><th>Siril Ready Structure</th></tr>
<tr><td>Light Frames</td><td><code>&lt;Target&gt;\Frames\Lights\&lt;Filter&gt;\Night_1\&lt;Exp&gt;\</code></td><td><code>&lt;Target&gt;\Frames\lights\</code></td></tr>
<tr><td>Flat Frames</td><td><code>&lt;Target&gt;\Frames\Flats\&lt;Filter&gt;\Night_1\</code></td><td><code>&lt;Target&gt;\Frames\flats\</code></td></tr>
<tr><td>Dark Frames</td><td><code>&lt;Target&gt;\Frames\Darks\&lt;Exp&gt;\</code></td><td><code>&lt;Target&gt;\Frames\darks\</code></td></tr>
<tr><td>Bias Frames</td><td><code>&lt;Target&gt;\Frames\Biases\</code></td><td><code>&lt;Target&gt;\Frames\biases\</code></td></tr>
<tr><td>Working / Stacks</td><td><code>&lt;Target&gt;\Stacked\</code></td><td><code>&lt;Target&gt;\Frames\process\</code>, <code>masters\</code>, + <code>Siril_Preprocess.ssf</code></td></tr></table>
<p>In both layouts, all frames are under <code>Frames</code>. Light frames from a separate <code>Lights</code> folder are moved there when you organize the target. For Siril, set the working folder to <code>Frames</code>.</p>
<div class='tip'><b>Automatic Siril Script:</b> When <i>Siril Ready</i> is active, AstroTidy generates a tailored <code>Siril_Preprocess.ssf</code> script inside each target's <code>Frames</code> folder, based on which calibration folders exist.</div>

<p>Flats get the same night number as the lights from that night. Flats taken before noon count as the night before. <b>AstroPull uses the same folders</b>, so you can use both apps on one target.</p>
<h2 id='t1-cal'>6. Multi-Dark Sets &amp; Temperature/Gain Matching</h2>
<p>Drop folders or files onto the darks, flats or biases row. Every folder inside is searched, and only files of that kind are added. The log lists what was skipped. Each drop adds to the row, the <b>Select</b> buttons replace what is in it, and <b>Clear All</b> empties every row.</p>
<p>Click <b>+ Add Dark Set</b> to queue multiple exposure libraries at once (e.g., 120s, 300s, 600s). When <b>Auto-match Darks</b> is enabled, each Dark is checked against the target's Lights for:</p>
<ol><li><b>Exact Exposure Match</b> (<code>EXPTIME</code>)</li><li><b>Sensor Temperature</b> (<code>CCD-TEMP</code> / <code>SET-TEMP</code> within your adjustable <code>±°C</code> tolerance)</li><li><b>Camera Gain</b> (<code>GAIN</code> / <code>EGAIN</code>)</li></ol>
<h2 id='tab2'>7. Tab 2: Archive Audit and Reorganizer</h2>
<ol><li>Choose your <b>Archive Root Folder</b>, the folder that holds your target folders.</li><li>Click <b>Scan &amp; Audit</b>. This only reads your files.</li><li>Check the targets you want to organize.</li><li>Click <b>Review &amp; Organize</b>, look through the list, and click <b>Make These Changes</b>.</li></ol>
<ul><li><b>Exposure Time</b> shows how much light you have per filter, such as <i>Ha 4.2 h, OIII 1.5 h</i>. Duplicates and damaged images are not counted.</li>
<li><b>Problems</b> shows how many images are damaged. They are moved to a <code>_Damaged</code> folder in the target, so they do not end up in your stack.</li>
<li><b>Ignore Utility Folders</b> are skipped. After a run, their date is set to the year 2000, so they sort to the bottom in File Explorer.</li>
<li><b>Prune Empty Now</b> removes folders that have no files in them. It asks first, and you can undo it.</li></ul>

<h2 id='t2-groups'>8. Flat Grouping Modes &amp; 180° Meridian Flip Math</h2>
<p>AstroTidy groups targets that can safely share Master Flats using modulo-180° camera angle math (so a 180° meridian flip on the same optical train is recognized as the same orientation):</p>
<ul>
<li><b>Rotation Angle + Chronological Date:</b> Splits into a new Epoch whenever camera rotation shifts beyond <i>Rot. Tol (°)</i>.</li>
<li><b>Rotation Angle Only / Date Window Only / Individual Target:</b> Alternative grouping rules; click <b>Re-Group</b> to recalculate instantly without re-scanning disk, or double-click any <i>Flat Group</i> cell to edit it manually.</li>
</ul>

<h2 id='t2-safeguards'>9. Cleaning Up Safely</h2>
<p>Three kinds of files can be set aside. Each one is listed in the review window with the reason.</p>
<table><tr><th>Kind</th><th>When it is set aside</th></tr>
<tr><td>Duplicates</td><td>Only when the file is identical to another one, byte for byte.</td></tr>
<tr><td>Raw calibration files</td><td>Only when you check the box, and a master matches. Flats must match in filter, camera angle and date. Darks must match in exposure, gain and temperature. Biases must match in gain and temperature. If a header leaves something out, the file is listed under <b>Needs your decision</b> and stays unchecked.</td></tr>
<tr><td>PixInsight leftovers</td><td>Only when you check the box, and the raw image they were made from is still in the same target. These are files with endings such as <code>_c</code> or <code>_c_r</code>.</td></tr></table>
<div class='card'><b>Keep one original set of flats:</b> When several targets share the same flats, one copy of every raw flat is kept, and only the extra copies are set aside. Choose <b>In a shared folder</b> to collect the originals in <code>_Shared Flats</code> inside your archive folder, sorted by date, run and filter. Choose <b>In the first target that uses it</b> to leave them there. If this is off, all raw flats that a master replaces are set aside.</div>
<div class='card'><b>The holding folder:</b> Files that are set aside go to <code>_AstroTidy Removed</code> inside your archive folder. They still take up space there until you clear them.</div>
<h3 id='removed'>Review Removed Files</h3>
<p>This window opens after a clean-up that has set files aside. You can also open it with <b>Review Removed Files</b> on the archive tab. It lists duplicates, calibration files, PixInsight leftovers, obstructed frames, damaged files, and frames you discarded in Blink &amp; Grade.</p><ol>
<li>Click a line to see the image, why it was moved and the folder it came from.</li>
<li>Check the files you do not need. Nothing is checked at first. <code>Space</code> checks or unchecks the lines you have selected.</li>
<li>Click <b>Send Checked to Recycle Bin</b> and confirm. Files you did not check stay where they are.</li></ol>
<ul><li><b>Put Checked Back</b> moves files back to the folder they came from.</li>
<li><b>Show</b> and <b>Search</b> help you find files, such as only the duplicates or only the last job.</li>
<li><b>Came from</b> says <i>Not recorded</i> for files that AstroPull moved. Use <b>Review Bad Frames</b> to put those back.</li>
<li>Drives without a Recycle Bin, such as network or USB drives, are never touched. Open the folder and delete the files yourself.</li>
<li>To stop the window from opening by itself, uncheck <b>Open this window after a job sets files aside</b>.</li></ul>

<h2 id='t2-autocal'>10. AutoCal Master Harvester &amp; Tolerance Popup</h2>
<p>Check <b>AutoCal</b> next to <i>Review &amp; Organize</i> to automatically copy missing Master Flats, Master Darks, and Master Biases from other projects or utility folders (<code>Masters</code>, <code>Flats</code>, <code>Darks</code>, <code>Biases</code>) into any target lacking Masters.</p>
<ul>
<li><b>Tolerance Popup &amp; ⚙ Settings:</b> Clicking Review &amp; Organize with AutoCal checked opens the tolerance dialog (Flat Rotation <code>±°</code>, Flat Max Date Gap <code>days</code>, Dark/Bias Temp <code>±°C</code>, and Dark Exposure Variance <code>±%</code>). Check <i>Don't show this popup again</i> to run silently, or click the <b>⚙</b> button anytime to adjust tolerances or re-enable the popup.</li>
</ul>

<h2 id='t2-reports'>11. Reports and Folder Dates</h2>
<ul><li><b>Save Report:</b> Saves the audit as a spreadsheet, text file or JSON file. A JSON file can be loaded again later without a new scan.</li>
<li><b>PixInsight projects</b> are moved as a whole into <code>PI_Projects</code>, and files inside a <code>PI</code> folder are taken out of it.</li>
<li><b>Folder dates:</b> After a run, each target folder's date is set to its first imaging night, so File Explorer can sort targets by date.</li></ul>

<h2 id='t2-sky'>12. Scan for Obstructions</h2>
<p>Finds light frames with clouds, or with something blocking the view, such as a tree, a roof or the edge of a dome. It runs on its own, so <b>Scan &amp; Audit</b> stays fast.</p><ol>
<li>On the archive tab, click <b>Scan for Obstructions</b>.</li><li>Open the target folder you want to check, such as <code>M 1</code>, and click <b>Open</b>.</li><li>Look through the list and click <b>Make These Changes</b>.</li></ol>
<ul><li><b>Where they go:</b> Into <code>_Obstructed</code> inside the target folder, sorted by filter. Undo puts them back.</li>
<li><b>How it works:</b> It measures the stars and compares each frame with the others of the same target, filter, exposure and camera. A bright moon alone does not count as clouds.</li>
<li><b>Needs your decision:</b> Frames that could have thin clouds are listed but not checked. Good frames taken low in the sky can be among them.</li>
<li><b>Stopping:</b> While it runs, the button says <b>Stop Scan</b>.</li></ul>
<div class='card warn'><b>What it can't do:</b> It needs at least 5 frames to compare. If all of them are equally cloudy, it can't tell. Frames that are badly out of focus can be listed too, because their stars look dim.</div>

<h3 id='blink'>Blink &amp; Grade</h3>
<p>Click <b>Blink &amp; Grade</b> to look through a night quickly and find the frames that hurt your stack. Pick a folder, and each light frame is stretched, measured and given a score from 0 to 100, with the reasons.</p><ol>
<li>Click <b>Play</b> to blink through the frames. You can start while it is still measuring.</li>
<li>Check the frames you want to <b>discard</b>. To mark many at once, type a score and click <b>Check</b>.</li>
<li>Choose where they go: a <code>_Rejected</code> folder inside the object folder, or a folder of your own.</li>
<li>Click <b>Execute</b> and confirm. Nothing is deleted, and the other frames stay where they are.</li></ol>
<table><tr><th>Key</th><th>What it does</th></tr><tr><td><code>P</code></td><td>Play or pause</td></tr><tr><td><code>Left</code> / <code>Right</code></td><td>Previous or next frame</td></tr><tr><td><code>Space</code></td><td>Discard or keep this frame</td></tr><tr><td><code>D</code> / <code>K</code></td><td>Discard or keep, then go to the next frame</td></tr><tr><td><code>Z</code> / <code>T</code></td><td>Zoom / mark trails</td></tr></table>
<table><tr><th>What is measured</th><th>What it tells you</th></tr>
<tr><td>FWHM</td><td>The size of the stars, in arcseconds, or in pixels when the header has no focal length or pixel size. Smaller is sharper.</td></tr>
<tr><td>Round</td><td>1.00 is a perfectly round star. Below about 0.85, stars look stretched, from guiding, wind, tilt or focus.</td></tr>
<tr><td>Stars</td><td>How many stars are visible. Clouds, or something blocking the view, make this drop.</td></tr>
<tr><td>Trails</td><td>Long lines from satellites and airplanes. A single steady line is called a satellite. Two lines side by side, or evenly spaced flashes, are called an airplane.</td></tr></table>
<ul><li><b>Grades:</b> Excellent is 85 or more, Good is 70 to 84, Fair is 50 to 69, and Poor is below 50.</li>
<li><b>Fair comparison:</b> Star size, clouds and sky brightness are compared only with frames of the same target, filter, exposure and camera, and need at least 5 of them.</li>
<li><b>Satellite trails cost only a few points</b>, because stacking software usually removes them.</li>
<li><b>Damaged files</b> always score 0.</li>
<li><b>Changed your mind?</b> Undo puts the frames back. <b>Review Bad Frames</b> and <b>Review Removed Files</b> also list the frames in <code>_Rejected</code>.</li>
<li><b>Dry run:</b> When it is on, you can look and grade, but nothing is moved.</li></ul>
<div class='card warn'><b>The score is a guide, not a rule.</b> Very faint trails can be missed, and a satellite can be mistaken for an airplane. Look at a frame before you discard it.</div>

<h3 id='review'>Review Bad Frames</h3>
<p>Click <b>Review Bad Frames</b> to look at the frames that were set aside. Each one is stretched like the live preview. Mark what you want, then click <b>Apply My Choices</b>. Nothing changes before that.</p>
<table><tr><th>Key</th><th>What it does</th></tr>
<tr><td><code>Space</code></td><td>Switches between Keep and Discard</td></tr>
<tr><td><code>K</code> / <code>D</code></td><td>Keep or Discard, then go to the next frame</td></tr>
<tr><td><code>U</code></td><td>No choice. The frame stays where it is</td></tr>
<tr><td><code>Left</code> / <code>Right</code></td><td>Previous or next frame</td></tr>
<tr><td><code>S</code> / <code>Z</code></td><td>Change the stretch / zoom in or out</td></tr></table>
<ul><li><b>Keep</b> moves the frame back into <code>Frames</code>.</li><li><b>Discard</b> sends it to the Windows Recycle Bin, where you can still restore it. Drives without a Recycle Bin, such as network or USB drives, are never touched.</li><li>Undo puts kept frames back in the set-aside folder. It can&#39;t restore frames from the Recycle Bin.</li></ul>

<h2 id='t2-astrobin'>13. AstroBin CSV Exporter</h2><p>Check <b>Export AstroBin CSV</b> on either tab to drop a ready-to-paste <code>astrobin_acquisitions.csv</code> file directly into each target's root folder (<code>date,filter,number,duration,binning,gain,sensorCooling,darks,flats,bias</code>). Click <b>Filter IDs</b> to link your filter names to their AstroBin numbers. Choose your filter from the dropdown and its number is filled in. If it is not in the list, open its page on AstroBin and paste the address in the ID column. AstroTidy then remembers it.</p><h2 id='tab3'>14. Tab 3: Flat Sorter</h2>
<p>Use this for a folder of flats that is not part of a session yet.</p><ol>
<li>Drop the folder on the tab, or choose it and click <b>Scan Flats</b>. This only reads your files.</li>
<li>Check the list. Each line is one filter of one run.</li>
<li>Click <b>Review &amp; Sort Flats</b>, look through the list, and click <b>Make These Changes</b>.</li></ol>
<table><tr><th>Folders</th><th>Result</th></tr><tr><td>Date, then filter</td><td><code>2026-12-28\Run 1\H</code></td></tr><tr><td>Filter, then date</td><td><code>H\2026-12-28\Run 1</code></td></tr></table>
<ul><li><b>Separate each autorun:</b> A new run starts when the frame numbers of a filter start again, when AstroTidy sees a pause longer than the one you set, or when the camera angle changes by more than 1 degree. Each camera is counted separately.</li>
<li><b>Run numbers</b> continue from the runs that are already sorted for that date.</li>
<li><b>The date</b> is the day the run started, on your computer's clock.</li>
<li><b>Masters, dark flats, damaged files and exact copies</b> stay where they are. So do flats inside a <code>Frames</code> folder, because they belong to a sorted target.</li></ul><h2 id='faq'>15. Troubleshooting &amp; FAQ</h2>
<ul>
<li><b>A target shows ""No Date Header"" or ""N/A"" rotation:</b> Older capture software may omit <code>DATE-OBS</code> or <code>ANGLE</code>; AstroTidy falls back to parsing dates (<code>YYYYMMDD</code>) and angles (<code>123deg</code>) from filenames.</li>
<li><b>Want to test safely first?</b> Check <b>Dry run</b> on either tab. You see the full list, and nothing can be changed.</li>
</ul><h2 id='news'>What's New in v1.2.1</h2><pre style='white-space:pre-wrap'>NEW IN v1.2.1
-------------
- Flat Sorter: a new tab that sorts a folder of flats by date and filter.
  It tells one autorun from the next, and gives each its own &quot;Run&quot; folder.
- Drop darks, flats and biases: drag folders or files onto a row on the
  New Session Sorter tab. Every folder inside is searched, and you see how
  many files were found.
- Keep one original set of flats: when raw flats are set aside, one copy
  stays for the targets that share them. This is on to begin with.
- Filter IDs: choose your filter from a dropdown and its AstroBin ID is
  filled in. If it is not in the list, paste the address of its AstroBin
  page, and AstroTidy remembers it.


CHANGED IN v1.2.1
-----------------
- Same folders as AstroPull: flats are now sorted by filter and night,
  such as Flats\H\Night_1, with the same night number as the lights.
  Flats taken before noon count as the night before. Flats that are
  already sorted stay where they are until you use Review &amp; Organize.


FIXED IN v1.2.1
---------------
- The New Session Sorter always uses the folder a target already has. It
  no longer makes a second one inside it.
- If there already is a second one, everything in it is moved to where it
  belongs, and the extra folder is removed.
- Folders that a sort has emptied are removed. Undo brings them back.
- Empty Night folders no longer use up night numbers.
- The lights box shows how many files were found in your folders.
- Night numbers no longer clash when a Night folder is missing.


FROM v1.2.0
-----------
This version is about keeping your files safe. You now see every change
before it happens, and you can undo it later.


NEW
---
- Review window: lists every file, where it goes and why. Nothing happens
  until you click Make These Changes, and you can uncheck any file.
- Undo now works after you close AstroTidy. The last 30 jobs on each tab
  are remembered.
- Scan for Obstructions: a separate button that checks one target folder for
  frames with clouds, or with something blocking the view. You review the
  list first. The frames then go to an &quot;_Obstructed&quot; folder inside the
  target folder. Scan &amp; Audit is not slowed down by it.
- Blink &amp; Grade: shows your light frames one after another, stretched, and
  gives each one a score from 0 to 100 with the reasons. It measures star
  size (FWHM), roundness, clouds and sky brightness, and finds satellite and
  airplane trails. Check the frames to discard, then move them to a
  &quot;_Rejected&quot; folder in the object folder or to a folder you choose.
- Review Bad Frames: shows the frames that were set aside, one at a time and
  stretched. Press Space to switch between keep and discard. Kept frames go
  back into Frames, and discarded ones go to the Recycle Bin.
- Damaged image check: finds images that are cut off or scrambled (these
  show up as ghost images in a stack).
- Exposure time per filter for each target, such as &quot;Ha 4.2 h, OIII 1.5 h&quot;.
- Red night mode for all windows and tooltips and the user guide, with an
  option to turn the whole screen red.
- Review Removed Files: opens after a clean-up and lists every file that was
  set aside, with a preview, why it was moved and where it came from. Check
  the ones you don&#39;t need to send them to the Recycle Bin, or put files back.
  It always asks if you are sure first.
- Dark flats are recognized and sorted into their own folder.
- More tooltips, and an updated user guide.
- License agreement and What&#39;s New windows on first launch. Both can be
  opened again from the user guide.


FIXED
-----
- Two different files with the same name no longer overwrite each other.
  The second one gets a new name.
- Raw .xisf images from N.I.N.A. and finished PixInsight images are no
  longer sent to the Recycle Bin.
- Dry run no longer changes anything. Before, it could move PixInsight
  projects and delete empty folders.
- Files that could not be moved are now listed with the reason. Before,
  some failures were not shown.
- Targets with words like &quot;Dark&quot; in their name, such as the Dark Shark
  Nebula, are no longer sorted as dark frames.
- Gain is now read correctly from ASIAIR images.
- Night numbers continue from the nights already in a project instead of
  starting again at Night_1.
- Light frames no longer end up in two separate folders. All frames now go
  under &quot;Frames&quot; in every layout.
- Bias frames go to the correct folder in Siril projects.
- The Siril script no longer debayers images from mono cameras.
- Large jobs no longer use temporary space on your C: drive.


CHANGED
-------
- Files are set aside in a folder called &quot;_AstroTidy Removed&quot; inside your
  archive folder. They stay there, and still use space, until you clear
  them.
- Duplicates are set aside only when they are identical, byte for byte.
- Raw calibration files are set aside only when a master really matches:
    - Flats: filter, camera angle and date
    - Darks: exposure, gain and temperature
    - Bias: gain and temperature
  If something can&#39;t be checked, AstroTidy asks you to decide.
- PixInsight working files (.xisf) are set aside only if you check a box,
  and only when the raw image they came from is still there.
- Siril layout: lights, darks, flats, biases, masters, process and the
  script are now inside &quot;Frames&quot;. Set Siril&#39;s working folder to the Frames
  folder.
- Building a new version keeps your previous version as a backup.


KNOWN LIMITS
------------
- Siril projects put all filters in one &quot;lights&quot; folder. For mono cameras,
  sort and stack one filter at a time.
- Undo can&#39;t bring back files after you send them to the Recycle Bin.
- Scan for Obstructions needs at least 5 frames of the same target, filter
  and exposure. It can&#39;t judge frames when all of them are equally cloudy.</pre>
<h2 id='license'>License</h2><p>AstroTidy is free software, licensed under the GNU Affero General Public License, version 3. It comes with no warranty of any kind, and the author is not liable for any loss or damage from using it. The full license follows.</p><pre style='white-space:pre-wrap'>                    GNU AFFERO GENERAL PUBLIC LICENSE
                       Version 3, 19 November 2007

 Copyright (C) 2007 Free Software Foundation, Inc. &lt;https://fsf.org/&gt;
 Everyone is permitted to copy and distribute verbatim copies
 of this license document, but changing it is not allowed.

                            Preamble

  The GNU Affero General Public License is a free, copyleft license for
software and other kinds of works, specifically designed to ensure
cooperation with the community in the case of network server software.

  The licenses for most software and other practical works are designed
to take away your freedom to share and change the works.  By contrast,
our General Public Licenses are intended to guarantee your freedom to
share and change all versions of a program--to make sure it remains free
software for all its users.

  When we speak of free software, we are referring to freedom, not
price.  Our General Public Licenses are designed to make sure that you
have the freedom to distribute copies of free software (and charge for
them if you wish), that you receive source code or can get it if you
want it, that you can change the software or use pieces of it in new
free programs, and that you know you can do these things.

  Developers that use our General Public Licenses protect your rights
with two steps: (1) assert copyright on the software, and (2) offer
you this License which gives you legal permission to copy, distribute
and/or modify the software.

  A secondary benefit of defending all users&#39; freedom is that
improvements made in alternate versions of the program, if they
receive widespread use, become available for other developers to
incorporate.  Many developers of free software are heartened and
encouraged by the resulting cooperation.  However, in the case of
software used on network servers, this result may fail to come about.
The GNU General Public License permits making a modified version and
letting the public access it on a server without ever releasing its
source code to the public.

  The GNU Affero General Public License is designed specifically to
ensure that, in such cases, the modified source code becomes available
to the community.  It requires the operator of a network server to
provide the source code of the modified version running there to the
users of that server.  Therefore, public use of a modified version, on
a publicly accessible server, gives the public access to the source
code of the modified version.

  An older license, called the Affero General Public License and
published by Affero, was designed to accomplish similar goals.  This is
a different license, not a version of the Affero GPL, but Affero has
released a new version of the Affero GPL which permits relicensing under
this license.

  The precise terms and conditions for copying, distribution and
modification follow.

                       TERMS AND CONDITIONS

  0. Definitions.

  &quot;This License&quot; refers to version 3 of the GNU Affero General Public License.

  &quot;Copyright&quot; also means copyright-like laws that apply to other kinds of
works, such as semiconductor masks.

  &quot;The Program&quot; refers to any copyrightable work licensed under this
License.  Each licensee is addressed as &quot;you&quot;.  &quot;Licensees&quot; and
&quot;recipients&quot; may be individuals or organizations.

  To &quot;modify&quot; a work means to copy from or adapt all or part of the work
in a fashion requiring copyright permission, other than the making of an
exact copy.  The resulting work is called a &quot;modified version&quot; of the
earlier work or a work &quot;based on&quot; the earlier work.

  A &quot;covered work&quot; means either the unmodified Program or a work based
on the Program.

  To &quot;propagate&quot; a work means to do anything with it that, without
permission, would make you directly or secondarily liable for
infringement under applicable copyright law, except executing it on a
computer or modifying a private copy.  Propagation includes copying,
distribution (with or without modification), making available to the
public, and in some countries other activities as well.

  To &quot;convey&quot; a work means any kind of propagation that enables other
parties to make or receive copies.  Mere interaction with a user through
a computer network, with no transfer of a copy, is not conveying.

  An interactive user interface displays &quot;Appropriate Legal Notices&quot;
to the extent that it includes a convenient and prominently visible
feature that (1) displays an appropriate copyright notice, and (2)
tells the user that there is no warranty for the work (except to the
extent that warranties are provided), that licensees may convey the
work under this License, and how to view a copy of this License.  If
the interface presents a list of user commands or options, such as a
menu, a prominent item in the list meets this criterion.

  1. Source Code.

  The &quot;source code&quot; for a work means the preferred form of the work
for making modifications to it.  &quot;Object code&quot; means any non-source
form of a work.

  A &quot;Standard Interface&quot; means an interface that either is an official
standard defined by a recognized standards body, or, in the case of
interfaces specified for a particular programming language, one that
is widely used among developers working in that language.

  The &quot;System Libraries&quot; of an executable work include anything, other
than the work as a whole, that (a) is included in the normal form of
packaging a Major Component, but which is not part of that Major
Component, and (b) serves only to enable use of the work with that
Major Component, or to implement a Standard Interface for which an
implementation is available to the public in source code form.  A
&quot;Major Component&quot;, in this context, means a major essential component
(kernel, window system, and so on) of the specific operating system
(if any) on which the executable work runs, or a compiler used to
produce the work, or an object code interpreter used to run it.

  The &quot;Corresponding Source&quot; for a work in object code form means all
the source code needed to generate, install, and (for an executable
work) run the object code and to modify the work, including scripts to
control those activities.  However, it does not include the work&#39;s
System Libraries, or general-purpose tools or generally available free
programs which are used unmodified in performing those activities but
which are not part of the work.  For example, Corresponding Source
includes interface definition files associated with source files for
the work, and the source code for shared libraries and dynamically
linked subprograms that the work is specifically designed to require,
such as by intimate data communication or control flow between those
subprograms and other parts of the work.

  The Corresponding Source need not include anything that users
can regenerate automatically from other parts of the Corresponding
Source.

  The Corresponding Source for a work in source code form is that
same work.

  2. Basic Permissions.

  All rights granted under this License are granted for the term of
copyright on the Program, and are irrevocable provided the stated
conditions are met.  This License explicitly affirms your unlimited
permission to run the unmodified Program.  The output from running a
covered work is covered by this License only if the output, given its
content, constitutes a covered work.  This License acknowledges your
rights of fair use or other equivalent, as provided by copyright law.

  You may make, run and propagate covered works that you do not
convey, without conditions so long as your license otherwise remains
in force.  You may convey covered works to others for the sole purpose
of having them make modifications exclusively for you, or provide you
with facilities for running those works, provided that you comply with
the terms of this License in conveying all material for which you do
not control copyright.  Those thus making or running the covered works
for you must do so exclusively on your behalf, under your direction
and control, on terms that prohibit them from making any copies of
your copyrighted material outside their relationship with you.

  Conveying under any other circumstances is permitted solely under
the conditions stated below.  Sublicensing is not allowed; section 10
makes it unnecessary.

  3. Protecting Users&#39; Legal Rights From Anti-Circumvention Law.

  No covered work shall be deemed part of an effective technological
measure under any applicable law fulfilling obligations under article
11 of the WIPO copyright treaty adopted on 20 December 1996, or
similar laws prohibiting or restricting circumvention of such
measures.

  When you convey a covered work, you waive any legal power to forbid
circumvention of technological measures to the extent such circumvention
is effected by exercising rights under this License with respect to
the covered work, and you disclaim any intention to limit operation or
modification of the work as a means of enforcing, against the work&#39;s
users, your or third parties&#39; legal rights to forbid circumvention of
technological measures.

  4. Conveying Verbatim Copies.

  You may convey verbatim copies of the Program&#39;s source code as you
receive it, in any medium, provided that you conspicuously and
appropriately publish on each copy an appropriate copyright notice;
keep intact all notices stating that this License and any
non-permissive terms added in accord with section 7 apply to the code;
keep intact all notices of the absence of any warranty; and give all
recipients a copy of this License along with the Program.

  You may charge any price or no price for each copy that you convey,
and you may offer support or warranty protection for a fee.

  5. Conveying Modified Source Versions.

  You may convey a work based on the Program, or the modifications to
produce it from the Program, in the form of source code under the
terms of section 4, provided that you also meet all of these conditions:

    a) The work must carry prominent notices stating that you modified
    it, and giving a relevant date.

    b) The work must carry prominent notices stating that it is
    released under this License and any conditions added under section
    7.  This requirement modifies the requirement in section 4 to
    &quot;keep intact all notices&quot;.

    c) You must license the entire work, as a whole, under this
    License to anyone who comes into possession of a copy.  This
    License will therefore apply, along with any applicable section 7
    additional terms, to the whole of the work, and all its parts,
    regardless of how they are packaged.  This License gives no
    permission to license the work in any other way, but it does not
    invalidate such permission if you have separately received it.

    d) If the work has interactive user interfaces, each must display
    Appropriate Legal Notices; however, if the Program has interactive
    interfaces that do not display Appropriate Legal Notices, your
    work need not make them do so.

  A compilation of a covered work with other separate and independent
works, which are not by their nature extensions of the covered work,
and which are not combined with it such as to form a larger program,
in or on a volume of a storage or distribution medium, is called an
&quot;aggregate&quot; if the compilation and its resulting copyright are not
used to limit the access or legal rights of the compilation&#39;s users
beyond what the individual works permit.  Inclusion of a covered work
in an aggregate does not cause this License to apply to the other
parts of the aggregate.

  6. Conveying Non-Source Forms.

  You may convey a covered work in object code form under the terms
of sections 4 and 5, provided that you also convey the
machine-readable Corresponding Source under the terms of this License,
in one of these ways:

    a) Convey the object code in, or embodied in, a physical product
    (including a physical distribution medium), accompanied by the
    Corresponding Source fixed on a durable physical medium
    customarily used for software interchange.

    b) Convey the object code in, or embodied in, a physical product
    (including a physical distribution medium), accompanied by a
    written offer, valid for at least three years and valid for as
    long as you offer spare parts or customer support for that product
    model, to give anyone who possesses the object code either (1) a
    copy of the Corresponding Source for all the software in the
    product that is covered by this License, on a durable physical
    medium customarily used for software interchange, for a price no
    more than your reasonable cost of physically performing this
    conveying of source, or (2) access to copy the
    Corresponding Source from a network server at no charge.

    c) Convey individual copies of the object code with a copy of the
    written offer to provide the Corresponding Source.  This
    alternative is allowed only occasionally and noncommercially, and
    only if you received the object code with such an offer, in accord
    with subsection 6b.

    d) Convey the object code by offering access from a designated
    place (gratis or for a charge), and offer equivalent access to the
    Corresponding Source in the same way through the same place at no
    further charge.  You need not require recipients to copy the
    Corresponding Source along with the object code.  If the place to
    copy the object code is a network server, the Corresponding Source
    may be on a different server (operated by you or a third party)
    that supports equivalent copying facilities, provided you maintain
    clear directions next to the object code saying where to find the
    Corresponding Source.  Regardless of what server hosts the
    Corresponding Source, you remain obligated to ensure that it is
    available for as long as needed to satisfy these requirements.

    e) Convey the object code using peer-to-peer transmission, provided
    you inform other peers where the object code and Corresponding
    Source of the work are being offered to the general public at no
    charge under subsection 6d.

  A separable portion of the object code, whose source code is excluded
from the Corresponding Source as a System Library, need not be
included in conveying the object code work.

  A &quot;User Product&quot; is either (1) a &quot;consumer product&quot;, which means any
tangible personal property which is normally used for personal, family,
or household purposes, or (2) anything designed or sold for incorporation
into a dwelling.  In determining whether a product is a consumer product,
doubtful cases shall be resolved in favor of coverage.  For a particular
product received by a particular user, &quot;normally used&quot; refers to a
typical or common use of that class of product, regardless of the status
of the particular user or of the way in which the particular user
actually uses, or expects or is expected to use, the product.  A product
is a consumer product regardless of whether the product has substantial
commercial, industrial or non-consumer uses, unless such uses represent
the only significant mode of use of the product.

  &quot;Installation Information&quot; for a User Product means any methods,
procedures, authorization keys, or other information required to install
and execute modified versions of a covered work in that User Product from
a modified version of its Corresponding Source.  The information must
suffice to ensure that the continued functioning of the modified object
code is in no case prevented or interfered with solely because
modification has been made.

  If you convey an object code work under this section in, or with, or
specifically for use in, a User Product, and the conveying occurs as
part of a transaction in which the right of possession and use of the
User Product is transferred to the recipient in perpetuity or for a
fixed term (regardless of how the transaction is characterized), the
Corresponding Source conveyed under this section must be accompanied
by the Installation Information.  But this requirement does not apply
if neither you nor any third party retains the ability to install
modified object code on the User Product (for example, the work has
been installed in ROM).

  The requirement to provide Installation Information does not include a
requirement to continue to provide support service, warranty, or updates
for a work that has been modified or installed by the recipient, or for
the User Product in which it has been modified or installed.  Access to a
network may be denied when the modification itself materially and
adversely affects the operation of the network or violates the rules and
protocols for communication across the network.

  Corresponding Source conveyed, and Installation Information provided,
in accord with this section must be in a format that is publicly
documented (and with an implementation available to the public in
source code form), and must require no special password or key for
unpacking, reading or copying.

  7. Additional Terms.

  &quot;Additional permissions&quot; are terms that supplement the terms of this
License by making exceptions from one or more of its conditions.
Additional permissions that are applicable to the entire Program shall
be treated as though they were included in this License, to the extent
that they are valid under applicable law.  If additional permissions
apply only to part of the Program, that part may be used separately
under those permissions, but the entire Program remains governed by
this License without regard to the additional permissions.

  When you convey a copy of a covered work, you may at your option
remove any additional permissions from that copy, or from any part of
it.  (Additional permissions may be written to require their own
removal in certain cases when you modify the work.)  You may place
additional permissions on material, added by you to a covered work,
for which you have or can give appropriate copyright permission.

  Notwithstanding any other provision of this License, for material you
add to a covered work, you may (if authorized by the copyright holders of
that material) supplement the terms of this License with terms:

    a) Disclaiming warranty or limiting liability differently from the
    terms of sections 15 and 16 of this License; or

    b) Requiring preservation of specified reasonable legal notices or
    author attributions in that material or in the Appropriate Legal
    Notices displayed by works containing it; or

    c) Prohibiting misrepresentation of the origin of that material, or
    requiring that modified versions of such material be marked in
    reasonable ways as different from the original version; or

    d) Limiting the use for publicity purposes of names of licensors or
    authors of the material; or

    e) Declining to grant rights under trademark law for use of some
    trade names, trademarks, or service marks; or

    f) Requiring indemnification of licensors and authors of that
    material by anyone who conveys the material (or modified versions of
    it) with contractual assumptions of liability to the recipient, for
    any liability that these contractual assumptions directly impose on
    those licensors and authors.

  All other non-permissive additional terms are considered &quot;further
restrictions&quot; within the meaning of section 10.  If the Program as you
received it, or any part of it, contains a notice stating that it is
governed by this License along with a term that is a further
restriction, you may remove that term.  If a license document contains
a further restriction but permits relicensing or conveying under this
License, you may add to a covered work material governed by the terms
of that license document, provided that the further restriction does
not survive such relicensing or conveying.

  If you add terms to a covered work in accord with this section, you
must place, in the relevant source files, a statement of the
additional terms that apply to those files, or a notice indicating
where to find the applicable terms.

  Additional terms, permissive or non-permissive, may be stated in the
form of a separately written license, or stated as exceptions;
the above requirements apply either way.

  8. Termination.

  You may not propagate or modify a covered work except as expressly
provided under this License.  Any attempt otherwise to propagate or
modify it is void, and will automatically terminate your rights under
this License (including any patent licenses granted under the third
paragraph of section 11).

  However, if you cease all violation of this License, then your
license from a particular copyright holder is reinstated (a)
provisionally, unless and until the copyright holder explicitly and
finally terminates your license, and (b) permanently, if the copyright
holder fails to notify you of the violation by some reasonable means
prior to 60 days after the cessation.

  Moreover, your license from a particular copyright holder is
reinstated permanently if the copyright holder notifies you of the
violation by some reasonable means, this is the first time you have
received notice of violation of this License (for any work) from that
copyright holder, and you cure the violation prior to 30 days after
your receipt of the notice.

  Termination of your rights under this section does not terminate the
licenses of parties who have received copies or rights from you under
this License.  If your rights have been terminated and not permanently
reinstated, you do not qualify to receive new licenses for the same
material under section 10.

  9. Acceptance Not Required for Having Copies.

  You are not required to accept this License in order to receive or
run a copy of the Program.  Ancillary propagation of a covered work
occurring solely as a consequence of using peer-to-peer transmission
to receive a copy likewise does not require acceptance.  However,
nothing other than this License grants you permission to propagate or
modify any covered work.  These actions infringe copyright if you do
not accept this License.  Therefore, by modifying or propagating a
covered work, you indicate your acceptance of this License to do so.

  10. Automatic Licensing of Downstream Recipients.

  Each time you convey a covered work, the recipient automatically
receives a license from the original licensors, to run, modify and
propagate that work, subject to this License.  You are not responsible
for enforcing compliance by third parties with this License.

  An &quot;entity transaction&quot; is a transaction transferring control of an
organization, or substantially all assets of one, or subdividing an
organization, or merging organizations.  If propagation of a covered
work results from an entity transaction, each party to that
transaction who receives a copy of the work also receives whatever
licenses to the work the party&#39;s predecessor in interest had or could
give under the previous paragraph, plus a right to possession of the
Corresponding Source of the work from the predecessor in interest, if
the predecessor has it or can get it with reasonable efforts.

  You may not impose any further restrictions on the exercise of the
rights granted or affirmed under this License.  For example, you may
not impose a license fee, royalty, or other charge for exercise of
rights granted under this License, and you may not initiate litigation
(including a cross-claim or counterclaim in a lawsuit) alleging that
any patent claim is infringed by making, using, selling, offering for
sale, or importing the Program or any portion of it.

  11. Patents.

  A &quot;contributor&quot; is a copyright holder who authorizes use under this
License of the Program or a work on which the Program is based.  The
work thus licensed is called the contributor&#39;s &quot;contributor version&quot;.

  A contributor&#39;s &quot;essential patent claims&quot; are all patent claims
owned or controlled by the contributor, whether already acquired or
hereafter acquired, that would be infringed by some manner, permitted
by this License, of making, using, or selling its contributor version,
but do not include claims that would be infringed only as a
consequence of further modification of the contributor version.  For
purposes of this definition, &quot;control&quot; includes the right to grant
patent sublicenses in a manner consistent with the requirements of
this License.

  Each contributor grants you a non-exclusive, worldwide, royalty-free
patent license under the contributor&#39;s essential patent claims, to
make, use, sell, offer for sale, import and otherwise run, modify and
propagate the contents of its contributor version.

  In the following three paragraphs, a &quot;patent license&quot; is any express
agreement or commitment, however denominated, not to enforce a patent
(such as an express permission to practice a patent or covenant not to
sue for patent infringement).  To &quot;grant&quot; such a patent license to a
party means to make such an agreement or commitment not to enforce a
patent against the party.

  If you convey a covered work, knowingly relying on a patent license,
and the Corresponding Source of the work is not available for anyone
to copy, free of charge and under the terms of this License, through a
publicly available network server or other readily accessible means,
then you must either (1) cause the Corresponding Source to be so
available, or (2) arrange to deprive yourself of the benefit of the
patent license for this particular work, or (3) arrange, in a manner
consistent with the requirements of this License, to extend the patent
license to downstream recipients.  &quot;Knowingly relying&quot; means you have
actual knowledge that, but for the patent license, your conveying the
covered work in a country, or your recipient&#39;s use of the covered work
in a country, would infringe one or more identifiable patents in that
country that you have reason to believe are valid.

  If, pursuant to or in connection with a single transaction or
arrangement, you convey, or propagate by procuring conveyance of, a
covered work, and grant a patent license to some of the parties
receiving the covered work authorizing them to use, propagate, modify
or convey a specific copy of the covered work, then the patent license
you grant is automatically extended to all recipients of the covered
work and works based on it.

  A patent license is &quot;discriminatory&quot; if it does not include within
the scope of its coverage, prohibits the exercise of, or is
conditioned on the non-exercise of one or more of the rights that are
specifically granted under this License.  You may not convey a covered
work if you are a party to an arrangement with a third party that is
in the business of distributing software, under which you make payment
to the third party based on the extent of your activity of conveying
the work, and under which the third party grants, to any of the
parties who would receive the covered work from you, a discriminatory
patent license (a) in connection with copies of the covered work
conveyed by you (or copies made from those copies), or (b) primarily
for and in connection with specific products or compilations that
contain the covered work, unless you entered into that arrangement,
or that patent license was granted, prior to 28 March 2007.

  Nothing in this License shall be construed as excluding or limiting
any implied license or other defenses to infringement that may
otherwise be available to you under applicable patent law.

  12. No Surrender of Others&#39; Freedom.

  If conditions are imposed on you (whether by court order, agreement or
otherwise) that contradict the conditions of this License, they do not
excuse you from the conditions of this License.  If you cannot convey a
covered work so as to satisfy simultaneously your obligations under this
License and any other pertinent obligations, then as a consequence you may
not convey it at all.  For example, if you agree to terms that obligate you
to collect a royalty for further conveying from those to whom you convey
the Program, the only way you could satisfy both those terms and this
License would be to refrain entirely from conveying the Program.

  13. Remote Network Interaction; Use with the GNU General Public License.

  Notwithstanding any other provision of this License, if you modify the
Program, your modified version must prominently offer all users
interacting with it remotely through a computer network (if your version
supports such interaction) an opportunity to receive the Corresponding
Source of your version by providing access to the Corresponding Source
from a network server at no charge, through some standard or customary
means of facilitating copying of software.  This Corresponding Source
shall include the Corresponding Source for any work covered by version 3
of the GNU General Public License that is incorporated pursuant to the
following paragraph.

  Notwithstanding any other provision of this License, you have
permission to link or combine any covered work with a work licensed
under version 3 of the GNU General Public License into a single
combined work, and to convey the resulting work.  The terms of this
License will continue to apply to the part which is the covered work,
but the work with which it is combined will remain governed by version
3 of the GNU General Public License.

  14. Revised Versions of this License.

  The Free Software Foundation may publish revised and/or new versions of
the GNU Affero General Public License from time to time.  Such new versions
will be similar in spirit to the present version, but may differ in detail to
address new problems or concerns.

  Each version is given a distinguishing version number.  If the
Program specifies that a certain numbered version of the GNU Affero General
Public License &quot;or any later version&quot; applies to it, you have the
option of following the terms and conditions either of that numbered
version or of any later version published by the Free Software
Foundation.  If the Program does not specify a version number of the
GNU Affero General Public License, you may choose any version ever published
by the Free Software Foundation.

  If the Program specifies that a proxy can decide which future
versions of the GNU Affero General Public License can be used, that proxy&#39;s
public statement of acceptance of a version permanently authorizes you
to choose that version for the Program.

  Later license versions may give you additional or different
permissions.  However, no additional obligations are imposed on any
author or copyright holder as a result of your choosing to follow a
later version.

  15. Disclaimer of Warranty.

  THERE IS NO WARRANTY FOR THE PROGRAM, TO THE EXTENT PERMITTED BY
APPLICABLE LAW.  EXCEPT WHEN OTHERWISE STATED IN WRITING THE COPYRIGHT
HOLDERS AND/OR OTHER PARTIES PROVIDE THE PROGRAM &quot;AS IS&quot; WITHOUT WARRANTY
OF ANY KIND, EITHER EXPRESSED OR IMPLIED, INCLUDING, BUT NOT LIMITED TO,
THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
PURPOSE.  THE ENTIRE RISK AS TO THE QUALITY AND PERFORMANCE OF THE PROGRAM
IS WITH YOU.  SHOULD THE PROGRAM PROVE DEFECTIVE, YOU ASSUME THE COST OF
ALL NECESSARY SERVICING, REPAIR OR CORRECTION.

  16. Limitation of Liability.

  IN NO EVENT UNLESS REQUIRED BY APPLICABLE LAW OR AGREED TO IN WRITING
WILL ANY COPYRIGHT HOLDER, OR ANY OTHER PARTY WHO MODIFIES AND/OR CONVEYS
THE PROGRAM AS PERMITTED ABOVE, BE LIABLE TO YOU FOR DAMAGES, INCLUDING ANY
GENERAL, SPECIAL, INCIDENTAL OR CONSEQUENTIAL DAMAGES ARISING OUT OF THE
USE OR INABILITY TO USE THE PROGRAM (INCLUDING BUT NOT LIMITED TO LOSS OF
DATA OR DATA BEING RENDERED INACCURATE OR LOSSES SUSTAINED BY YOU OR THIRD
PARTIES OR A FAILURE OF THE PROGRAM TO OPERATE WITH ANY OTHER PROGRAMS),
EVEN IF SUCH HOLDER OR OTHER PARTY HAS BEEN ADVISED OF THE POSSIBILITY OF
SUCH DAMAGES.

  17. Interpretation of Sections 15 and 16.

  If the disclaimer of warranty and limitation of liability provided
above cannot be given local legal effect according to their terms,
reviewing courts shall apply local law that most closely approximates
an absolute waiver of all civil liability in connection with the
Program, unless a warranty or assumption of liability accompanies a
copy of the Program in return for a fee.

                     END OF TERMS AND CONDITIONS

            How to Apply These Terms to Your New Programs

  If you develop a new program, and you want it to be of the greatest
possible use to the public, the best way to achieve this is to make it
free software which everyone can redistribute and change under these terms.

  To do so, attach the following notices to the program.  It is safest
to attach them to the start of each source file to most effectively
state the exclusion of warranty; and each file should have at least
the &quot;copyright&quot; line and a pointer to where the full notice is found.

    &lt;one line to give the program&#39;s name and a brief idea of what it does.&gt;
    Copyright (C) &lt;year&gt;  &lt;name of author&gt;

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU Affero General Public License as published
    by the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU Affero General Public License for more details.

    You should have received a copy of the GNU Affero General Public License
    along with this program.  If not, see &lt;https://www.gnu.org/licenses/&gt;.

Also add information on how to contact you by electronic and paper mail.

  If your software can interact with users remotely through a computer
network, you should also make sure that it provides a way for users to
get its source.  For example, if your program is a web application, its
interface could display a &quot;Source&quot; link that leads users to an archive
of the code.  There are many ways you could offer source, and different
solutions will be better for different programs; see section 13 for the
specific requirements.

  You should also get your employer (if you work as a programmer) or school,
if any, to sign a &quot;copyright disclaimer&quot; for the program, if necessary.
For more information on this, and how to apply and follow the GNU AGPL, see
&lt;https://www.gnu.org/licenses/&gt;.
</pre>
</div></body></html>";
        }
        private static double ParseExpSeconds(string expStr) {
            if (string.IsNullOrWhiteSpace(expStr)) return -1;
            double v; return double.TryParse(expStr.TrimEnd('s', 'S'), NumberStyles.Float, CultureInfo.InvariantCulture, out v) ? v : -1;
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
                if (NightBox.Show(msg, "AstroTidy Update Available", MessageBoxButtons.YesNo, MessageBoxIcon.Information) == DialogResult.Yes) {
                    await DownloadAndInstallUpdateAsync(info.url);
                }
            } else if (manualCheck) {
                NightBox.Show("You are running the latest version (v" + CurrentAppVersion + ").", "Up to Date", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
        } catch {
            if (manualCheck)
                NightBox.Show("Could not reach update server. Check your internet connection.", "Update Check Failed", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
    }

    private async Task DownloadAndInstallUpdateAsync(string downloadUrl) {
        try {
            string tempExe = Path.Combine(Path.GetTempPath(), "AstroTidy_update.exe");
            string targetExe = Application.ExecutablePath;
            string updaterBat = Path.Combine(Path.GetTempPath(), "astrotidy_swap.bat");

            using (var progForm = new AstroForm { Text = "Downloading Update...", Size = new Size(360, 110), StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog, ControlBox = false }) {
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

            byte[] mz = new byte[2]; using (var fs = File.OpenRead(tempExe)) fs.Read(mz, 0, 2);
            if (new FileInfo(tempExe).Length < 100000 || mz[0] != 0x4D || mz[1] != 0x5A) { File.Delete(tempExe); NightBox.Show("The downloaded file was not a valid program, so nothing was updated.", "Update Error", MessageBoxButtons.OK, MessageBoxIcon.Error); return; }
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
            NightBox.Show("Update failed: " + ex.Message, "Update Error", MessageBoxButtons.OK, MessageBoxIcon.Error);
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
$Backup = Join-Path $AppDir "AstroTidy_previous_version.exe"
if (Test-Path -LiteralPath $ExePath) {
    try { Copy-Item -LiteralPath $ExePath -Destination $Backup -Force -ErrorAction Stop; Remove-Item -LiteralPath $ExePath -Force -ErrorAction Stop }
    catch { Write-Host "AstroTidy is still open. Close it, then run this file again." -ForegroundColor Yellow; Remove-Item -LiteralPath $CsPath -Force -ErrorAction SilentlyContinue; Pause; exit 1 }
}
& $CscPath /nologo /optimize+ /target:winexe /win32icon:"$IcoPath" /out:"$ExePath" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll /reference:Microsoft.VisualBasic.dll "$CsPath"
if (Test-Path -LiteralPath $ExePath) {
    Remove-Item -LiteralPath $CsPath -Force -ErrorAction SilentlyContinue
    $Wsh = New-Object -ComObject WScript.Shell
    foreach ($D in (@([Environment]::GetFolderPath("Desktop"), "$env:USERPROFILE\OneDrive\Desktop") | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $D) { $Sc = $Wsh.CreateShortcut((Join-Path $D "AstroTidy.lnk")); $Sc.TargetPath = $ExePath; $Sc.WorkingDirectory = $AppDir; $Sc.IconLocation = "$IcoPath,0"; $Sc.Save() }
    }
    Start-Process -FilePath $ExePath -WorkingDirectory $AppDir
} else { if (Test-Path -LiteralPath $Backup) { Copy-Item -LiteralPath $Backup -Destination $ExePath -Force }; Write-Host "The build failed. Your previous version was put back." -ForegroundColor Red; Pause; exit 1 }
