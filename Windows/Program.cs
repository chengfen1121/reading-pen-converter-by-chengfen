using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace ReadingPenConverter;

internal static class Program
{
    [STAThread]
    private static void Main(string[] paths)
    {
        ApplicationConfiguration.Initialize();
        Application.Run(new MainWindow(paths));
    }
}

internal sealed class MainWindow : Form
{
    private readonly Button pickFiles = ButtonFor("添加点读包…");
    private readonly Button pickFolder = ButtonFor("添加文件夹…");
    private readonly Button remove = ButtonFor("移除选中");
    private readonly Button clear = ButtonFor("清空");
    private readonly Button advanced = ButtonFor("转换选项…");
    private readonly Button browse = ButtonFor("选择目录…");
    private readonly Button pickTemplate = ButtonFor("选择模板…");
    private readonly Button openOutput = ButtonFor("打开输出目录");
    private readonly Button start = ButtonFor("开始转换");
    private readonly Label templateTitle = Caption("目标模板");
    private readonly TextBox template = PathField("请选择模板");
    private readonly TextBox destination = PathField("请选择转换结果和日志的存放目录");
    private readonly ComboBox target = new()
    {
        Dock = DockStyle.Fill, DropDownStyle = ComboBoxStyle.DropDownList, AccessibleName = "目标格式",
    };
    private readonly Label empty = new()
    {
        Text = "将点读包或文件夹拖到这里\n\n自动识别机型和版本，支持同时添加多个文件",
        Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleCenter, BackColor = SystemColors.Window,
        ForeColor = SystemColors.WindowText, BorderStyle = BorderStyle.FixedSingle,
    };
    private readonly ListView books = new()
    {
        Dock = DockStyle.Fill, View = View.Details, FullRowSelect = true, HideSelection = false,
        ShowItemToolTips = true, AccessibleName = "点读包和识别结果", Visible = false,
    };
    private readonly TextBox log = new()
    {
        Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Dock = DockStyle.Fill,
        BackColor = SystemColors.Window, AccessibleName = "转换日志", MaxLength = 0,
    };
    private readonly ProgressBar progress = new()
    {
        Dock = DockStyle.Fill, AccessibleName = "转换进度", Height = 12, Visible = false,
    };
    private readonly Label status = new()
    {
        Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleLeft, AutoEllipsis = true,
        AccessibleName = "转换结果", UseMnemonic = false,
    };
    private readonly TableLayoutPanel settings = new()
    {
        AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Dock = DockStyle.Top,
        ColumnCount = 3, RowCount = 3, Margin = new Padding(0, 8, 0, 6),
    };
    private readonly Dictionary<string, ListViewItem> rows = new(StringComparer.OrdinalIgnoreCase);
    private ConversionOptions options = new();
    private bool busy;
    private bool finished;
    private TargetFormat Target => (TargetFormat)target.SelectedItem!;
    private IEnumerable<SourceFile> Sources => rows.Values.Select(row => (SourceFile)row.Tag!);

    public MainWindow(string[] paths)
    {
        SuspendLayout();
        Text = "点读包转换";
        Icon = System.Drawing.Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new Size(830, 585);
        MinimumSize = new Size(640, 490);
        StartPosition = FormStartPosition.CenterScreen;
        KeyPreview = true;

        foreach (string name in new[] { "点读包", "机型", "格式和版本", "识别信息", "状态" })
            books.Columns.Add(name);
        books.Resize += (_, _) => SizeColumns();
        books.SelectedIndexChanged += (_, _) => remove.Enabled = !busy && books.SelectedItems.Count > 0;
        books.KeyDown += (_, e) =>
        {
            if (busy) return;
            if (e.KeyCode == Keys.Delete) RemoveSelected();
            if (e.Control && e.KeyCode == Keys.A)
            {
                foreach (ListViewItem row in books.Items) row.Selected = true;
                e.SuppressKeyPress = true;
            }
        };
        var queue = new Panel { Dock = DockStyle.Fill };
        queue.Controls.AddRange([books, empty]);
        target.Items.AddRange(TargetFormat.Choices);
        target.SelectedIndex = 0;
        settings.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        settings.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        settings.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        void Setting(int index, Label label, Control field, Button action)
        {
            settings.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            field.AccessibleName = label.Text;
            settings.Controls.Add(label, 0, index);
            settings.Controls.Add(field, 1, index);
            settings.Controls.Add(action, 2, index);
        }
        Setting(0, Caption("目标格式"), target, advanced);
        Setting(1, templateTitle, template, pickTemplate);
        Setting(2, Caption("存放目录"), destination, browse);

        var footer = new TableLayoutPanel
        {
            AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Dock = DockStyle.Top, ColumnCount = 3, Margin = Padding.Empty,
        };
        footer.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        footer.Controls.Add(status, 0, 0);
        footer.Controls.Add(openOutput, 1, 0);
        footer.Controls.Add(start, 2, 0);
        var toolbar = new FlowLayoutPanel
        {
            AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, Dock = DockStyle.Top, Margin = Padding.Empty,
        };
        toolbar.Controls.AddRange([pickFiles, pickFolder, remove, clear]);
        var layout = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, Padding = new Padding(14), ColumnCount = 1, RowCount = 7,
        };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        for (int row = 0; row < layout.RowCount; row++)
            layout.RowStyles.Add(row switch
            {
                1 => new RowStyle(SizeType.Percent, 60),
                4 => new RowStyle(SizeType.Percent, 40),
                _ => new RowStyle(SizeType.AutoSize),
            });
        layout.Controls.Add(toolbar, 0, 0);
        layout.Controls.Add(queue, 0, 1);
        layout.Controls.Add(settings, 0, 2);
        layout.Controls.Add(Caption("转换日志"), 0, 3);
        layout.Controls.Add(log, 0, 4);
        layout.Controls.Add(progress, 0, 5);
        layout.Controls.Add(footer, 0, 6);
        Controls.Add(layout);

        pickFiles.Click += async (_, _) => await ChooseFilesAsync();
        pickFolder.Click += async (_, _) =>
        {
            string? path = ChooseFolder("选择包含点读包的文件夹", false);
            if (path != null) await IdentifyAsync([path]);
        };
        remove.Click += (_, _) => RemoveSelected();
        clear.Click += (_, _) =>
        {
            rows.Clear();
            books.Items.Clear();
            ResetSelection();
        };
        target.SelectedIndexChanged += (_, _) =>
        {
            options = new();
            ResetResult();
        };
        browse.Click += (_, _) =>
        {
            if (ChooseFolder("选择转换结果和日志的存放目录", true) is not { } path) return;
            destination.Text = path;
            ResetResult();
        };
        pickTemplate.Click += (_, _) =>
        {
            using var dialog = new OpenFileDialog { Title = "选择" + Target.TemplateTitle, Filter = Target.TemplateFilter };
            if (dialog.ShowDialog(this) != DialogResult.OK) return;
            options = options with { Template = dialog.FileName };
            ResetResult();
        };
        advanced.Click += (_, _) =>
        {
            using var dialog = new CrossBrandDialog(Target, options, Sources.Any(s => s.Identification?.Format == "gmv"), rows.Count);
            if (dialog.ShowDialog(this) != DialogResult.OK || dialog.Options == options) return;
            options = dialog.Options;
            ResetResult();
        };
        start.Click += async (_, _) => await ConvertAsync();
        openOutput.Click += (_, _) => ShowOutputFolder();
        KeyDown += async (_, e) =>
        {
            if (busy || !e.Control || e.KeyCode != Keys.O) return;
            e.SuppressKeyPress = true;
            await ChooseFilesAsync();
        };
        FormClosing += (_, e) => { if (busy && e.CloseReason == CloseReason.UserClosing) e.Cancel = true; };
        EnableDrop(this);
        RefreshFields();
        ResumeLayout(true);
        Shown += async (_, _) => { if (paths.Length > 0) await IdentifyAsync(paths); };
    }

    private static Button ButtonFor(string title) => new()
    {
        Text = title, AutoSize = true, Padding = new Padding(6, 3, 6, 3), UseVisualStyleBackColor = true,
    };
    private static Label Caption(string title) => new() { AutoSize = true, Text = title, Anchor = AnchorStyles.Left };
    private static TextBox PathField(string placeholder) =>
        new() { Dock = DockStyle.Fill, ReadOnly = true, PlaceholderText = placeholder };

    private void SizeColumns()
    {
        int width = books.ClientSize.Width - SystemInformation.VerticalScrollBarWidth;
        int D(int px) => LogicalToDeviceUnits(px);
        books.Columns[1].Width = D(94);
        books.Columns[2].Width = D(154);
        books.Columns[4].Width = D(86);
        int flexible = width - D(334);
        books.Columns[0].Width = Math.Max(D(128), flexible / 2);
        books.Columns[3].Width = Math.Max(D(142), flexible - books.Columns[0].Width);
    }

    private async Task ChooseFilesAsync()
    {
        using var dialog = new OpenFileDialog { Title = "选择点读包", Filter = TargetFormat.InputFilter, Multiselect = true };
        if (dialog.ShowDialog(this) == DialogResult.OK) await IdentifyAsync(dialog.FileNames);
    }

    private string? ChooseFolder(string title, bool canCreate)
    {
        using var dialog = new FolderBrowserDialog
        {
            Description = title, UseDescriptionForTitle = true, ShowNewFolderButton = canCreate,
        };
        return dialog.ShowDialog(this) == DialogResult.OK ? dialog.SelectedPath : null;
    }

    private void ShowOutputFolder()
    {
        try
        {
            if (!Directory.Exists(destination.Text)) throw new DirectoryNotFoundException("存放目录已不存在。");
            Process.Start(new ProcessStartInfo(destination.Text) { UseShellExecute = true })?.Dispose();
        }
        catch (Exception error) when (error is Win32Exception or IOException or InvalidOperationException)
        {
            AppendLog(error.Message);
        }
    }

    private void EnableDrop(Control control)
    {
        control.AllowDrop = true;
        control.DragEnter += (_, e) =>
        {
            bool accepted = !busy && e.AllowedEffect.HasFlag(DragDropEffects.Copy) && e.Data?.GetDataPresent(DataFormats.FileDrop) == true;
            e.Effect = accepted ? DragDropEffects.Copy : DragDropEffects.None;
            Highlight(accepted);
        };
        control.DragLeave += (_, _) => Highlight(false);
        control.DragDrop += async (_, e) =>
        {
            Highlight(false);
            if (!busy && e.Data?.GetData(DataFormats.FileDrop) is string[] paths) await IdentifyAsync(paths);
        };
        foreach (Control child in control.Controls) EnableDrop(child);
    }

    private void Highlight(bool active)
    {
        empty.BackColor = books.BackColor = active ? SystemColors.Highlight : SystemColors.Window;
        empty.ForeColor = books.ForeColor = active ? SystemColors.HighlightText : SystemColors.WindowText;
    }

    private void RemoveSelected()
    {
        if (books.SelectedItems.Count == 0) return;
        foreach (var row in books.SelectedItems.Cast<ListViewItem>().ToArray())
        {
            rows.Remove(((SourceFile)row.Tag!).Path);
            books.Items.Remove(row);
        }
        if (rows.Count == 0) ResetSelection();
        else
        {
            if (!Sources.Any(s => s.Identification?.Format == "gmv"))
                options = options with { SourceTemplate = "" };
            ResetResult();
            ShowIdentificationNotes();
        }
    }

    private void ResetSelection()
    {
        options = new();
        destination.Clear();
        target.SelectedIndex = 0;
        ResetResult();
        ShowIdentificationNotes();
    }

    private void ShowIdentificationNotes()
    {
        log.Clear();
        foreach (var file in Sources.Where(s => s.Identification == null))
            AppendLog($"{Path.GetFileName(file.Path)} · {file.Error}");
        if (Sources.Any(s => s.Identification?.RequiresGameExport == true))
            AppendLog("若要保留支持的游戏与听写，请选择「小蝌蚪 A8S 保留游戏与听写 NOB」。");
    }

    private void ResetResult()
    {
        if (finished)
        {
            foreach (var row in rows.Values)
            {
                var source = (SourceFile)row.Tag!;
                row.SubItems[4].Text = source.Identification == null ? "识别失败" : "已识别";
                row.ToolTipText = source.Path + Environment.NewLine + row.SubItems[3].Text;
            }
            ShowIdentificationNotes();
        }
        finished = false;
        RefreshFields();
    }

    private void RefreshFields()
    {
        bool hasSource = Sources.Any(s => s.Identification != null);
        bool selected = Target.ID.Length > 0;
        bool required = selected && Target.NeedsTemplate(Sources);
        books.Visible = rows.Count > 0;
        empty.Visible = rows.Count == 0;
        pickFiles.Enabled = pickFolder.Enabled = !busy;
        clear.Enabled = !busy && rows.Count > 0;
        remove.Enabled = !busy && books.SelectedItems.Count > 0;
        settings.Enabled = !busy && hasSource;
        templateTitle.Text = template.AccessibleName = Target.TemplateTitle;
        templateTitle.Visible = template.Visible = pickTemplate.Visible = required;
        template.Text = options.Template;
        advanced.Enabled = selected && !Target.IsGame;
        advanced.Text = options == new ConversionOptions() ? "转换选项…" : "选项已设置…";
        openOutput.Visible = !busy && finished && Directory.Exists(destination.Text);
        progress.Visible = busy;
        start.Enabled = !busy && hasSource && selected && destination.TextLength > 0 &&
            (!required || options.Template.Length > 0);
        if (busy || finished) return;
        status.Text = rows.Count == 0 ? "请添加点读包或文件夹"
            : !hasSource ? "未识别到可转换的点读包"
            : !selected ? $"已识别 {Sources.Count(s => s.Identification != null)} / {rows.Count} 个，请选择目标格式"
            : Target.ID == "gmv" && options.Template.Length == 0 ? "GMV 需要 .gmv 模板和书号。G3 请选「宝宝巴士 G3（BNF v11）」。"
            : required && options.Template.Length == 0 ? "请选择" + Target.TemplateTitle
            : destination.TextLength == 0 ? "请选择存放目录"
            : Target.ID == "babybus-g3" ? "G3 使用 .bnf，无需模板。书号留空可逐本自动分配。"
            : $"准备转换 {rows.Count} 个文件";
    }

    private void AppendLog(string message)
    {
        // The converter persists the complete log. Bound the size of the live text box for large folders.
        if (log.TextLength > 120000)
        {
            log.Select(0, log.TextLength - 80000);
            log.SelectedText = "";
        }
        log.AppendText(message + Environment.NewLine);
        log.SelectionStart = log.TextLength;
        log.ScrollToCaret();
    }

    private async Task IdentifyAsync(string[] paths)
    {
        if (busy || paths.Length == 0) return;
        string priorStatus = status.Text;
        busy = true;
        progress.Style = ProgressBarStyle.Marquee;
        status.Text = "正在识别机型和版本…";
        RefreshFields();
        try
        {
            SourceFile[] identified = await ConverterClient.IdentifyAsync(paths);
            if (identified.Length == 0)
            {
                AppendLog("未找到支持的点读包。");
                return;
            }
            books.BeginUpdate();
            try
            {
                foreach (var source in identified)
                {
                    if (!rows.TryGetValue(source.Path, out var row))
                    {
                        row = new ListViewItem([Path.GetFileName(source.Path), "", "", "", ""]);
                        rows.Add(source.Path, row);
                        books.Items.Add(row);
                    }
                    var info = source.Identification;
                    row.Tag = source;
                    row.SubItems[1].Text = info?.Device ?? "未识别";
                    row.SubItems[2].Text = info?.Version ?? "—";
                    row.SubItems[3].Text = info?.Detail ?? source.Error ?? "无法识别点读包";
                    row.SubItems[4].Text = info == null ? "识别失败" : "已识别";
                    row.ToolTipText = source.Path + Environment.NewLine + row.SubItems[3].Text;
                }
            }
            finally { books.EndUpdate(); }
            ResetSelection();
        }
        catch (Exception error)
        {
            AppendLog("识别未完成。" + error.Message);
        }
        finally
        {
            busy = false;
            if (finished) status.Text = priorStatus;
            RefreshFields();
        }
    }

    // This method has a single entry point: the user's explicit Start action.
    private async Task ConvertAsync()
    {
        if (busy || !start.Enabled) return;
        var paths = Sources.Select(s => s.Path).ToArray();
        var arguments = options.Arguments(Target, destination.Text);
        busy = true;
        finished = false;
        progress.Style = ProgressBarStyle.Continuous;
        progress.Value = 0;
        progress.Maximum = paths.Length;
        log.Clear();
        status.Text = $"正在转换 {paths.Length} 个文件…";
        foreach (var row in rows.Values) row.SubItems[4].Text = "等待中";
        RefreshFields();
        try
        {
            var result = await ConverterClient.ConvertAsync(arguments, paths, HandleEvent);
            status.Text = $"转换结束 · 成功 {result.Succeeded} 个 · 失败 {result.Failed} 个";
            if (result.Isolated)
            {
                const string reminder = "标为「单独安装」的包请分开安装";
                status.Text += " · " + reminder;
                if (!result.Message.Contains(reminder)) AppendLog(reminder);
            }
            if (!string.IsNullOrEmpty(result.LogPath)) AppendLog("日志文件 · " + result.LogPath);
        }
        catch (Exception error)
        {
            status.Text = "转换未完成，请查看日志。";
            AppendLog(error.Message);
        }
        finally
        {
            foreach (var row in rows.Values)
                if (row.SubItems[4].Text is "等待中" or "转换中") row.SubItems[4].Text = "未完成";
            busy = false;
            finished = true;
            RefreshFields();
        }
    }

    private void HandleEvent(ConversionEvent entry)
    {
        AppendLog(entry.Message);
        progress.Value = Math.Clamp(entry.Succeeded + entry.Failed, 0, progress.Maximum);
        if (entry.Kind == "summary") return;
        status.Text = $"正在转换 {entry.Index} / {entry.Total} · 成功 {entry.Succeeded} 个 · 失败 {entry.Failed} 个";
        if (entry.Source == null || !rows.TryGetValue(entry.Source, out var row)) return;
        row.SubItems[4].Text = entry.Kind switch
        {
            "success" => entry.Isolated ? "单独安装" : "成功",
            "failure" => "失败",
            _ => "转换中",
        };
        if (entry.Kind is "success" or "failure")
            row.ToolTipText = entry.Source + Environment.NewLine + entry.Message;
    }
}
