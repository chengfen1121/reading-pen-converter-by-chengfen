<p align="center">
  <img src="assets/AppIcon.png" width="128" alt="一起笑的小猴、小男孩、公交车、小蝌蚪和毛毛虫">
</p>

# 点读包转换

在 macOS 和 Windows 上离线转换点读包。把书拖进窗口，选好输出格式和存放目录，点击**开始转换**。应用会自动识别源包、校验点读码和音频，并显示每本书的转换结果。

[下载正式版](https://github.com/Thregren/reading-pen-converter/releases/latest) · [支持的格式](#支持的格式) · [常见问题](#常见问题) · [命令行](#命令行) · [从源码构建](#从源码构建)

## 下载与安装

| 系统 | 下载 | 完整解压后打开 |
| --- | --- | --- |
| macOS 14 及以上，Apple 芯片或 Intel | [macOS 通用版](https://github.com/Thregren/reading-pen-converter/releases/latest/download/ReadingPenConverter-macOS-universal.zip) | `点读包转换.app` |
| Windows，Intel 或 AMD 64 位 | [Windows x64](https://github.com/Thregren/reading-pen-converter/releases/latest/download/ReadingPenConverter-windows-x64.zip) | `ReadingPenConverter.exe` |
| Windows on Arm | [Windows ARM64](https://github.com/Thregren/reading-pen-converter/releases/latest/download/ReadingPenConverter-windows-arm64.zip) | `ReadingPenConverter.exe` |

Windows 版请保留程序旁的运行库和 `Resources` 文件夹。macOS 版使用本地临时签名，尚未经过 Apple 公证。可用发布页的 [SHA256SUMS.txt](https://github.com/Thregren/reading-pen-converter/releases/latest/download/SHA256SUMS.txt) 校验下载文件。

## 第一次转换

1. **拖入一本书、多本书或整个文件夹。** 压缩包请先解压。也可以在窗口中选择文件，Mac 支持 `⌘O`。应用只做识别，展示机型、包版本和点位信息。确认列表后可移除不需要的文件。
2. **选择输出格式。** 按目标笔选择品牌、格式和版本。宝宝巴士 G3 可直接转换，毛毛虫 BNL 和通用 BNF v11 在正式版内置模板。需要其他模板时，窗口会提示选择。
3. **选择存放目录，点击「开始转换」。** 窗口实时显示处理进度、回读结果和错误。个别文件失败时，其余文件继续。结束后可查看成功数、失败数并打开存放目录。

### 毛毛虫转宝宝巴士 G3

1. 添加毛毛虫 `.bnl` 原书或文件夹，选择 **「宝宝巴士 G3（BNF v11）」**。书号留空，普通点读无需模板、码表或「允许降级」。
2. 选择一个存放目录，点击「开始转换」。每本书会输出一个 `.bnf` 文件，程序自动避开同一目录中已识别的 G3 书号。
3. 保留文件名末尾的 `_114_书号.bnf`。先把一本复制到笔中原有可用点读包所在的位置，检查选书及前、中、后几页的点读。报告和日志留在电脑上即可。

这项功能从 0.9.1 开始提供。已根据 7 个可用 G3 样包核对普通单段点读，检查了 5 本毛毛虫书的 2,397 个点位和完整 MP3。软件验证不能代替 G3 对纸面点阵、选书和播放的实测。多段列表与轮换等行为仍需单独验证。只有已确认目标使用 `.gmv` 时才选择「宝宝巴士 GMV」。

### 毛毛虫转小猴皮皮

拖入原书后选择「小猴皮皮 BNL」或「小猴皮皮 BXL」，选择兼容的小猴 Ver03 原包作模板，再选目录并开始。两个品牌都使用 `.bnl`，软件会读包头来区分。无需手动改扩展名。

每个输出包旁有一份 `.conversion.json` 报告，记录点位数、音频数和行为变化。每批另有一份 `转换记录-*.log`，包含各文件的处理阶段、输出路径和失败原因。日志可能含本地路径，分享前请检查。

### 批量转换与同名文件

- 拖入文件夹时，递归扫描支持的扩展名，跳过隐藏文件和符号链接。每批共用一个目标格式、一组转换选项和一个存放目录。
- 普通输出名为「原书名-转换」，重名时追加序号。A8S NOB 使用开书码命名，已有同名文件时请换目录。程序不会覆盖已有点读包和报告。
- 写出毛毛虫 BNL 或 BNF 时会检查同目录的注册码段，合订本中的空码也可能占用范围。遇到明确冲突，或无法核对同目录已有的 BNF 时，桌面应用和 `convert-selected` 会把已通过校验的新包放入「单独安装」子目录，在日志和报告中注明原因。**标记的包请分开安装。** 目录检查无法覆盖笔中其他位置和设备缓存。指定输出文件的 `convert-as` 仍会拒绝保存到无法排除冲突的位置。
- macOS 关闭最后一个窗口后应用退出。写入期间请等待完成。书籍音频导出、检查报告和毛毛虫原包重建在文件行的更多操作菜单中，固件音频提取在「工具」菜单中。

## 支持的格式

识别结果中的版本指点读包的文件布局。多款笔共用的 BNF 包头未必含有品牌信息，无法确认的机型会显示「机型未确定」。选择目标前，请先核对笔能使用的格式和版本。

| 品牌或格式 | 支持的内容 | 写出条件 |
| --- | --- | --- |
| 毛毛虫 BNL | v103 模式 2 的正文、音频和播放列表 | 已核验的 The Journey 原始模板头，正式版内置 |
| 宝宝巴士 G3（BNF v11） | 普通点读、低于 100000 的正文码及稀疏码段 | 内置 G3 头部，无需外部模板。书号可留空 |
| 通用 BNF v11 | 顺序、轮换及已识别的随机播放 | 单组模板，正式版内置。正文码至少为 100000 |
| BNF v10 | 低位码布局的普通音频点 | 原生 v10 模板，正文码 1–99997，顺序播放 |
| 小猴皮皮 BNL / BXL | Ver03 普通音频、空码和错序目录，保留原生数据 | 原包可切换 BNL / BXL。重建正文需 Ver03 模板，每码一段 MP3 |
| 小蝌蚪 A8S NOB | V3 普通点读、封面、轮换、部分旧版短索引包 | 开书码。保留毛毛虫互动时另选「保留游戏与听写」 |
| 小蝌蚪 T6 NOD | V1 普通内容，每码最多四段主音轨 | 同机型 NOD 模板和可用书号 |
| 开放 NOD | 实验性 V1 开书模式，每码一段音频 | 已知封面码和本地书号 |
| 宝宝巴士 GMV | 01.00.00 模式 0 和 1 的普通音频点 | 同机型 GMV 模板和可用书号。读取时也可指定源模板 |
| 小达人 DAB v2 / v3 | 正文、封面、v3 双音轨轮换 | 已知封面码，正文码 1–56000，v2 单轨，v3 双槽 |
| 小达人 DAR / DAS | 已安装的 DAB v2/v3 或 UNB v2 布局 | 目标笔的同格式安装包作模板，正文码位须匹配 |
| 小达人普通 UNB v2 | 正文、单音轨或双音轨轮换 | 原厂普通 v2 模板，可重建稀疏码表 |
| 通用中间包 `.penpkg` | 点读码、音频、顺序、封面、书号和部分原生数据 | 无需模板，可直接保存并重复导出 |

## 跨品牌转换

每条转换路径都先把源书读入 `.penpkg` 使用的中间模型，再由目标写入器制包并回读校验。一次转换在内存中完成。想把同一本书转给多支笔，可先导出一份「点读中间包」，以后拖入这份文件，按目标笔分别导出。

**同一个纸面位置可能被不同品牌读成不同编号。** 默认沿用包里的数值码。若两支笔实测的编号不同，可在「转换选项」导入 JSON 码表。下例将原书的两个码分别换成目标笔实测的码。封面码也应填写转换后的编号。

```json
{
  "40000001": 51001,
  "40000002": 25001
}
```

程序会检查重复编号、音频引用和目标格式限制。默认拦截已知的行为损失。接受把轮换改成顺序、拼接多段音频或省略未支持的互动时，可勾选「允许降级」。变化会记录在报告里。文件通过回读后，仍需在目标笔上核对选书、纸面点读和实际播放。

### 小猴皮皮

- 合订本可保留不连续码和空位，不会强行重排书上的编号。支持最多 65535 个有效点位，从最小码到最大码含首尾最多 100 万个位置。
- 一个码有多段音频时，可允许降级后按顺序拼接。若同一点混有单声道和双声道，且采样率一致，Mac 可在转换选项启用 FFmpeg 统一声道。仅相关单声道片段会重新编码，报告列出受影响的点读码。该功能默认关闭，需要带 libmp3lame 的 `/opt/homebrew/bin/ffmpeg` 或 `/usr/local/bin/ffmpeg`。普通转换无需安装 FFmpeg。
- 从小猴原包导出的中间包会保留原生正文。点位和音频未改动时，可直接写回 BNL 或 BXL。v0.8.0 留下的仅含原包且未设置书号或修订号的中间包，会重新尝试解析正文。

### 小达人

DAB 是供麦芽客户端安装的制包文件。写出 v3 时，单音轨点位会向两个槽写入同一段录音。原书码值超出小达人范围时，请导入目标笔实测码表。

- **DAR、DAS** 会沿用模板的开书设置、安装槽位、引导音频和无码封面。可先用 `inspect-package` 查看模板点位，逐一对应源书正文。DAB 布局的 DAS 可替换已映射的封面音频。上笔前请备份原槽位。
- **普通 UNB v2** 可重建 1–65535 的稀疏码表，最多 50000 条音频描述。采用默认开书码的模板要求最小正文码为 25001。输出沿用模板的无码封面。
- **原包恢复**　从 DAR、DAS 或 UNB 导出的中间包若包含原生数据，可选回原格式并留空模板。程序核对正文和属性后，按原字节恢复。修改过的中间包需要兼容模板重新制包。

### 小蝌蚪 A8S

普通点读选择「A8S 普通点读 NOB」。毛毛虫普通书没有已知封面、游戏目录或未迁移行为时，程序会选择映射后最小的顺序播放点作为开书码，并在日志和报告中注明。手动指定的有效封面码优先。

要保留互动，请选「A8S 保留游戏与听写 NOB」。支持原始毛毛虫 BNL 或带有完整游戏目录的中间包。导出时会核对游戏数据摘要、点位及音频。支持的拼音听写会按原记录留出书写时间。识字与答题游戏会保留已识别的入口、答题码和反馈音。

双语题库可能生成两个提问版本。安装时保留数字文件名，每次只装一个版本。个别提示、重复答题计数、课评及原机系统控制可能不同，具体请看转换报告。

## 常见问题

| 现象 | 处理方式 |
| --- | --- |
| 拖入后没有自动转换 | 检查输出格式和存放目录是否已选，按提示补充必需的模板，然后点击「开始转换」 |
| 宝宝巴士 G3 提示缺少 GMV 模板、书号或正文码太小 | 选择「宝宝巴士 G3（BNF v11）」。没有该选项请更新到 0.9.1 或更高版本 |
| 文件显示「机型未确定」 | 查看已识别的格式和版本。共享布局通常可以继续转换 |
| 找不到开书码或书号 | 在「转换选项」填写目标笔实测的封面码或未占用的书号 |
| 小猴包提示需要连续点读码 | 使用 v0.9.0 或更新版本，确认有效点位数和码值跨度在上表范围内 |
| 出现截断的 MP3 | 毛毛虫导入器会尝试从同书完整录音中匹配并按帧恢复。无法可靠恢复时，请按日志检查原包 |
| 回读通过但点纸面没反应 | 核对选书入口、数字文件名、目标笔实测码和已安装书的码段冲突 |

## 命令行

从源码目录使用 `swift run penconvert`。也可以运行本地构建产生的 `dist/penconvert`，或 Windows 版目录中的 `penconvert.exe`。

```sh
# 查看支持的目标与源包信息
swift run penconvert formats
swift run penconvert identify "绘本目录" "另一本.bnf"
swift run penconvert inspect-package "源书.nob"

# 按所选目标批量导出到已有目录
swift run penconvert convert-selected penpkg "输出目录" -- "第一本.bnf" "第二本.bnl"
swift run penconvert convert-selected bnl "输出目录" --template "毛毛虫模板.bnl" -- "中间书.penpkg"
swift run penconvert convert-selected babybus-g3 "输出目录" -- "毛毛虫的点读包"
swift run penconvert convert-selected a8s-game "输出目录" -- "游戏书.penpkg"

# 指定单个输出文件
swift run penconvert convert-as "小猴原书.bnl" penpkg "中间书.penpkg" --source-format piyo-bnl
swift run penconvert convert-as "中间书.penpkg" bxl "目标书.bxl" --template "小猴模板.bxl"
swift run penconvert convert-as "中间书.penpkg" t6nod "目标书.nod" \
  --template "T6模板.nod" --book-id 201 --oid-map "实测码表.json"
swift run penconvert convert-as "中间书.penpkg" dab "智能教材.dab" \
  --oid-map "实测码表.json" --cover 51001
swift run penconvert convert-as "中间书.penpkg" das "目标书.das" \
  --template "已安装模板.das" --oid-map "实测码表.json"
```

命令行需要模板时请用 `--template` 指定。允许简化播放行为用 `--allow-lossy`，Mac 上为小猴统一混合声道需再加 `--normalize-channels`。不同格式的源模板、目标模板和实测码表请分别提供。

- `identify` 只读识别并返回 JSON 数组。`convert-selected` 每行输出一条 JSON 事件，最后的 `summary` 包含成功数、失败数、输出路径和日志路径。批量调用请检查 `failed`。出现 `isolated: true` 表示有包需要分开安装。
- 批量路径很长时，可把 UTF-8 JSON 路径数组写入标准输入。先用 `identify --paths-stdin` 展开目录，再向 `convert-selected 目标 目录 --paths-stdin` 传入已确认的文件列表。
- `convert-as` 使用指定的文件名。发生注册码冲突会停止写入，便于脚本自行安排目录。

### 从 MP3 制作点读书

把以下内容保存为 `清单.json`，音频路径相对于清单所在目录。运行 `swift run penconvert make-package 清单.json 自制书.penpkg`，再将中间包拖进主窗口选择目标格式。

```json
{
  "title": "我的第一本点读书",
  "coverOIDs": [40000001],
  "points": [
    {"oid": 40000001, "files": ["封面.mp3"]},
    {"oid": 40000002, "files": ["第一句.mp3", "第二句.mp3"], "playback": "ordered"}
  ]
}
```

## 从源码构建

**macOS** 需要 Swift 6、Python 3 和经过验证的 BNF v11 单组模板与毛毛虫 BNL 模式 2 模板。源码仓库不包含原厂模板。打包脚本会生成 Apple 芯片和 Intel 通用版应用、ZIP 和命令行工具。

```sh
swift test
PENCONVERT_TEMPLATE_BNF="/path/to/target.bnf" \
PENCONVERT_TEMPLATE_BNL="/path/to/target.bnl" ./scripts/build.sh
```

**Windows** 需要匹配目标架构的 Swift 工具链、Visual Studio C++ 构建工具和 .NET 10 SDK。输出在 `dist/windows/`。

```powershell
./scripts/build-windows.ps1 -Architecture x64 -TemplateBnf 'C:\templates\target.bnf' -TemplateBnl 'C:\templates\target.bnl'
```

解析器、中间模型、目标写入器和转换会话在 [PenCore](Sources/PenCore)。[Mac 界面](Sources/PenMac) 直接使用同一核心，[Windows 界面](Windows) 通过 [命令行工具](Sources/PenCLI) 读取识别结果和实时事件。[回归测试](Tests/PenCoreTests) 覆盖各格式读写、码表、冲突、音频与日志。

## 参考项目

感谢公开点读包格式研究的作者。相关项目包括 [PIYO-PEN-General](https://github.com/Shermanxwz/PIYO-PEN-General)、[babybus-g4-pen-reverse](https://github.com/604640310fsx-pixel/babybus-g4-pen-reverse)、[xkd-nod-tools](https://github.com/mawag/xkd-nod-tools)、[reading-pen-maker](https://github.com/jadechoulu/reading-pen-maker)、[talking-pen-toolkit](https://github.com/kings0527/talking-pen-toolkit) 和 [xiaodaren-mac](https://github.com/54philos/xiaodaren-mac)。MP3 校验使用 [minimp3](Sources/CMP3Decoder/UPSTREAM.md)。
