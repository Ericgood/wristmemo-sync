# WristMemo 同步到 Mac

把 iPhone 上 WristMemo 的文字记录（全天录音的转写，加上 AI 生成的每小时摘要和每日回顾）自动同步到你自己 Mac 上的一个文件夹，让 Claude Code、Codex 这类 AI 助手像调用技能一样直接读。

- 只同步文字，原始录音不离开手机。
- 手机和 Mac 在局域网里直连加密（每对设备一把密钥），不经过任何服务器，不需要账号和 API Key。
- 配对用二维码：Mac 浏览器显示，iPhone 在 App 里扫。

这个仓库是 Mac 端：一个很小的后台接收服务、命令行 `wristmemo`、给 AI 助手的技能和安装说明。iPhone 端需要带「同步到 Mac」功能的 WristMemo（设置里能看到这一项）。

## 安装

在 Mac 上对 Claude Code 或 Codex 说：

> 请按 https://github.com/Ericgood/wristmemo-sync 里 `skill/INSTALL.md` 的步骤，帮我装好 WristMemo 同步。

它会检查环境、建议一个记录文件夹、从源码编译并登记后台服务、把技能装进当前软件，然后在浏览器里打开二维码页面。拿起 iPhone：WristMemo → 设置 → 同步到 Mac → 扫一扫，确认电脑名后点「同步」。

需要 macOS 13 或更新，以及 Xcode 命令行工具（没有的话助手会引导安装）。

## 之后怎么用

手机和 Mac 在同一个 Wi-Fi 下会自动同步，打开手机上的 WristMemo 会立刻同步。然后直接问你的 AI 助手：

- 「我上周是怎么定发布安排的？给我原话。」
- 「把这周的每日回顾整理成一份周报。」
- 「昨天下午三点到五点我在干什么？」

也可以自己用命令行：

```sh
WM="$HOME/Library/Application Support/WristMemo/bin/wristmemo"
"$WM" status                       # 配对、文字覆盖日期和手机上次上报的待转写段数、最新录音时间
"$WM" search 发布 安排              # 搜索
"$WM" day 2026-11-09               # 某一天的概览
"$WM" day 2026-11-09 --hour 15     # 某一小时的原文
```

记录是普通文件：`<你选的文件夹>/days/年/月/日期.md` 和同名的 `.json`，Finder 里可以直接翻。自己的笔记放 `notes/`，同步不会碰它。

## 目录

| 位置 | 内容 |
|---|---|
| `skill/INSTALL.md` | 写给 AI 助手的安装步骤 |
| `skill/SKILL.md` | 技能：什么时候用、怎么查、要守的规矩 |
| `skill/scripts/bootstrap.sh` | `check` / `suggest-library` / `install` / `update` / `install-skill` / `uninstall` |
| `Tools/wristmemo/` | Mac 命令行和后台接收服务 |
| `Packages/SyncKit/` | 手机和 Mac 共用的同步协议（配对、加密传输、清单、文件库） |

## 隐私与安全

- 传输：TLS 1.2，`ECDHE-PSK` + ChaCha20-Poly1305，双方靠配对时交换的密钥互相认证，有前向保密，不回退明文。
- 二维码里的密钥只用一次，配对成功后换成手机生成的长期密钥；每台手机一把，可以单独解绑。
- 手机只连局域网地址；配对前会显示电脑名让你确认。
- 配对页面只监听 `127.0.0.1`，配对密钥不会出现在命令行输出里，所以 AI 助手和它背后的云端模型看不到。
- Mac 上的记录是明文文件，文件夹权限只给本人。不要把它放进公开仓库或云盘同步目录。
- 你让 AI 助手读记录时，被读出来的片段会进入那个 AI 服务。

## 卸载

```sh
sh skill/scripts/bootstrap.sh uninstall
```

停掉后台服务，删除程序、设置和配对密钥；记录文件夹保留。

## 开发

```sh
swift test --package-path Packages/SyncKit
swift test --package-path Tools/wristmemo
```

## 许可证

AGPL-3.0，见 [LICENSE](LICENSE)。
