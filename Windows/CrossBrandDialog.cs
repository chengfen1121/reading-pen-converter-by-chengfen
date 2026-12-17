using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Windows.Forms;

namespace ReadingPenConverter;

internal sealed record TargetFormat(string ID, string Extension, string Label)
{
    public static readonly TargetFormat[] Choices = [
        new("", "", "请选择目标格式"),
        new("penpkg", "penpkg", "点读中间包 (.penpkg)"),
        new("bnl", "bnl", "毛毛虫 BNL"),
        new("babybus-g3", "bnf", "宝宝巴士 G3（BNF v11）"),
        new("gmv", "gmv", "宝宝巴士 GMV（需 GMV 模板）"),
        new("bnf", "bnf", "通用 BNF v11"),
        new("bnf-v10", "bnf", "BNF v10（低位码）"),
        new("nob", "nob", "小蝌蚪 A8S 普通点读 NOB"),
        new("a8s-game", "nob", "小蝌蚪 A8S 保留游戏与听写 NOB"),
        new("nod", "nod", "开放 NOD"),
        new("t6nod", "nod", "小蝌蚪 T6 NOD"),
        new("bxl", "bxl", "小猴 BXL"),
        new("piyo-bnl", "bnl", "小猴 BNL"),
        new("dab", "dab", "小达人 DAB v2"),
        new("dab-v3", "dab", "小达人 DAB v3（双音轨）"),
        new("dar", "dar", "小达人 DAR"),
        new("das", "das", "小达人 DAS"),
        new("unb", "unb", "小达人 UNB"),
    ];

    public static string InputFilter => "点读包|" + string.Join(";", Choices
        .Where(f => f.Extension.Length > 0).Select(f => "*." + f.Extension).Distinct()) + "|所有文件|*.*";
    public bool HasBookID => ID is "penpkg" or "nod" or "t6nod" or "gmv" or "babybus-g3";
    public bool HasCover => ID is "penpkg" or "nob" or "nod" or "dab" or "dab-v3" or "das";
    public bool IsGame => ID == "a8s-game";
    public bool IsPiyo => ID is "bxl" or "piyo-bnl";
    public bool HasTemplate => IsPiyo || ID is "bnf" or "bnl" or "dar" or "das" or "unb" or "bnf-v10" or "t6nod" or "gmv";
    public string TemplateTitle => ID switch
    {
        "dar" or "das" => "目标笔已安装模板",
        "unb" => "普通 UNB v2 模板",
        _ when IsPiyo => "小猴 Ver03 模板",
        _ => "目标模板"
    };
    public string TemplateFilter => IsPiyo ? "小猴模板 (*.bnl;*.bxl)|*.bnl;*.bxl" : PackageFilter(Extension);
    public static string PackageFilter(string ext) => $"点读包 (*.{ext})|*.{ext}";
    public string? BundledTemplate
    {
        get
        {
            if (ID is not ("bnf" or "bnl")) return null;
            string file = Path.Combine(AppContext.BaseDirectory, "Resources", $"target.{Extension}");
            return File.Exists(file) ? file : null;
        }
    }

    public bool NeedsTemplate(IEnumerable<SourceFile> sources)
    {
        if (!HasTemplate || BundledTemplate != null) return false;
        if (!IsPiyo && ID is not ("dar" or "das" or "unb")) return true;
        foreach (var source in sources)
        {
            if (source.Identification is not { } info) continue;
            var native = info.Format == "penpkg" ? info.ReusableTemplate : info.Format;
            if (IsPiyo ? native is not ("bxl" or "piyo-bnl") : native != ID) return true;
        }
        return false;
    }

    public override string ToString() => Label;
}

internal sealed record ConversionOptions(string Template = "", string SourceTemplate = "", string Mapping = "",
    string Cover = "", string BookID = "", bool AllowLossy = false)
{
    public List<string> Arguments(TargetFormat target, string folder)
    {
        List<string> args = ["convert-selected", target.ID, folder];
        if (target.IsGame) return args;
        void Add(string flag, string? value)
        {
            if (string.IsNullOrEmpty(value)) return;
            args.Add(flag);
            args.Add(value);
        }
        if (target.HasTemplate) Add("--template", Template.Length > 0 ? Template : target.BundledTemplate);
        Add("--source-template", SourceTemplate);
        Add("--oid-map", Mapping);
        if (target.HasCover) Add("--cover", Cover);
        if (target.HasBookID) Add("--book-id", BookID);
        if (target.ID != "penpkg" && AllowLossy) args.Add("--allow-lossy");
        return args;
    }
}

// Optional overrides only. Picking a source or changing an option never starts a conversion.
internal sealed class CrossBrandDialog : Form
{
    private readonly TableLayoutPanel fields = new()
    {
        Dock = DockStyle.Top, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, ColumnCount = 3,
    };
    public ConversionOptions Options { get; private set; }

    public CrossBrandDialog(TargetFormat target, ConversionOptions initial, bool hasGMV, int count)
    {
        Options = initial;
        Text = "转换选项";
        ShowInTaskbar = false;
        MinimizeBox = false;
        MaximizeBox = false;
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        StartPosition = FormStartPosition.CenterParent;
        ClientSize = new Size(580, 300);
        MinimumSize = new Size(480, 200);
        Padding = new Padding(14);

        fields.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        fields.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        fields.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        var template = PathField(initial.Template, target.BundledTemplate != null ? "使用内置模板" : "使用原包或选择目标模板");
        var sourceTemplate = PathField(initial.SourceTemplate, "自动读取源包");
        var mapping = PathField(initial.Mapping, "使用原点读码");
        var cover = new TextBox { Dock = DockStyle.Fill, Text = initial.Cover, PlaceholderText = "沿用源包" };
        var bookID = new TextBox { Dock = DockStyle.Fill, Text = initial.BookID,
            PlaceholderText = target.ID == "babybus-g3" ? "留空逐本自动分配" : "沿用源包" };
        var allowLossy = new CheckBox { Text = "允许降级并在报告中列出", AutoSize = true, Checked = initial.AllowLossy };
        if (target.HasTemplate) AddFileRow(target.TemplateTitle, template, target.TemplateFilter);
        if (hasGMV) AddFileRow("源 GMV 模板", sourceTemplate, TargetFormat.PackageFilter("gmv"));
        AddFileRow("点读码映射", mapping, "JSON (*.json)|*.json");
        if (target.HasCover) AddRow("封面点读码", cover);
        if (target.HasBookID) AddRow("本地书号", bookID);
        if (target.ID != "penpkg") AddRow("", allowLossy);

        var apply = new Button { AutoSize = true, Text = "确定" };
        var cancel = new Button { AutoSize = true, Text = "取消", DialogResult = DialogResult.Cancel };
        var buttons = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill, AutoSize = true, FlowDirection = FlowDirection.RightToLeft, WrapContents = false,
        };
        buttons.Controls.AddRange([apply, cancel]);
        var notice = new Label
        {
            AutoSize = true, Dock = DockStyle.Fill, Padding = new Padding(0, 0, 0, 8),
            Text = target.ID == "babybus-g3" ? "批量转换请留空书号。保留文件名末尾的 _114_书号.bnf，复制到笔上时只需 .bnf 文件。"
                : count > 1 ? $"选项将用于这 {count} 个文件，请确认码表和书号适用于整批。" : target.Label,
        };
        var scroll = new Panel { Dock = DockStyle.Fill, AutoScroll = true, Margin = Padding.Empty };
        scroll.Controls.Add(fields);
        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 3 };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.Controls.Add(notice, 0, 0);
        layout.Controls.Add(scroll, 0, 1);
        layout.Controls.Add(buttons, 0, 2);
        Controls.Add(layout);
        AcceptButton = apply;
        CancelButton = cancel;
        apply.Click += (_, _) =>
        {
            if (!ValidNumber(cover) || !ValidNumber(bookID)) return;
            Options = new(template.Text, sourceTemplate.Text, mapping.Text, cover.Text.Trim(), bookID.Text.Trim(), allowLossy.Checked);
            DialogResult = DialogResult.OK;
        };
    }

    private bool ValidNumber(TextBox field)
    {
        var value = field.Text.Trim();
        if (value.Length == 0 || (uint.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out var n) && n > 0))
            return true;
        MessageBox.Show(this, field.AccessibleName + "必须是 1 到 4294967295 之间的整数。", Text,
                        MessageBoxButtons.OK, MessageBoxIcon.Warning);
        field.Focus();
        return false;
    }

    private static TextBox PathField(string path, string placeholder) =>
        new() { ReadOnly = true, Dock = DockStyle.Fill, Text = path, PlaceholderText = placeholder };

    private void AddRow(string title, Control field, Control? actions = null)
    {
        int index = fields.RowCount++;
        fields.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        var label = new Label { Text = title, AutoSize = true, Anchor = AnchorStyles.Left };
        if (title.Length > 0) field.AccessibleName = title;
        fields.Controls.Add(label, 0, index);
        fields.Controls.Add(field, 1, index);
        if (actions != null) fields.Controls.Add(actions, 2, index);
        else fields.SetColumnSpan(field, 2);
    }

    private void AddFileRow(string title, TextBox field, string filter)
    {
        var buttons = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = Padding.Empty };
        var select = new Button { Text = "选择…", AccessibleName = "选择" + title, AutoSize = true };
        select.Click += (_, _) =>
        {
            using var open = new OpenFileDialog { Title = "选择" + title, Filter = filter };
            if (open.ShowDialog(this) == DialogResult.OK) field.Text = open.FileName;
        };
        var clear = new Button { Text = "清除", AccessibleName = "清除" + title, AutoSize = true, Visible = field.TextLength > 0 };
        clear.Click += (_, _) => field.Clear();
        field.TextChanged += (_, _) => clear.Visible = field.TextLength > 0;
        buttons.Controls.AddRange([select, clear]);
        AddRow(title, field, buttons);
    }
}
