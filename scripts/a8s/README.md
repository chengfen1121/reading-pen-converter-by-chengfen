# A8S 官方制包库对照

当前 macOS App 和 `penconvert convert-bnl-to-a8s` 使用 `Sources/PenCore/NOBV3.swift` 原生生成游戏包。下列命令用于生成官方对照样本，也适用于 v0.4.0 的制包组件。

`GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -o a8s-writer.exe scripts/a8s/a8s_writer.go`

`a8s-writer.exe <Windows 临时目录绝对路径> <十进制封面点读码>`

临时目录使用短 ASCII 路径。目录内包含 `oids.tsv`（普通点位）、`games.tsv`（###V5 游戏表）、`audio/` 和从本机官方工具取得的 x64 `libnobV3.dll`。生成文件为同目录的 `result.nob`，调用前应为空。作者库会验证输出。应用应在生成成功后将产物移入用户选定的目录。

macOS 可在已有 Wine 下运行 x64 帮助程序。临时目录在系统的 `/private/tmp` 下时，可用 `Z:\private\tmp\...` 传给帮助程序。本机已验证的 DLL 源于 `research/updater-latest-extracted/win32-x86-64/libnobV3.dll`，SHA-256 为 `56bb665e5931398281d126c402db3a568c7e72abbffadfcff6ac736f22fd9037`。官方 Windows 软件的路径因安装位置而异。

## 游戏表和播放验证

游戏类型列（从零起算第 6 列）填写 `1`。子类型（第 7 列）为 `1` 时自动出题，第 9 列填 `1` 或 `2`，分别按顺序或随机出题。**带纸面题目选择码的题组用子类型 `2`，第 9 列填 `0`，每道题的选择码填第 30 列，同时登记在普通点位表。** 官方播放库收到游戏入口先播放开场，收到选择码再播放对应题干，答对后等待下一次选题。本机使用两段合成题目测试了先选择第二题、回答错误、答对、切换到第一题和完成退出，返回音频与输入的 MP3 哈希逐条匹配。未设置游戏入口为普通音频路由，以免作者库报重复码。

可在同一 NOB 中写多个游戏，各自填写不同的游戏进入码。两组各两题的合成测试同时验证了低位公共入口和书内高位入口。作者库通过之后，播放库分别回放了入口、答错、答对进入下一题和游戏结束。
