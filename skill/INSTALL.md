# 安装 WristMemo「同步到 Mac」（写给 AI 助手）

用户把这个仓库的链接发给你，是想让你在这台 Mac 上装好三样东西：

1. 一个很小的后台接收服务（`wristmemo serve`，登录后自动启动）：等用户的 iPhone 把 WristMemo 的文字记录推过来，写进一个文件夹。
2. 一个命令行程序 `wristmemo`：查询这些记录。
3. 一份技能说明（`SKILL.md`）：让你以后能直接读用户的记录。

只同步文字，原始录音不离开手机。数据只在局域网里加密传输，不经过任何服务器。全程不需要任何 API Key 或账号，不要向用户要。

请按顺序做完，每一步用用户的语言简短说明你在做什么。除了下面写明要问用户的地方，不要把步骤丢给用户自己敲命令。

## 0. 拿到仓库

克隆到一个临时位置，装完可以删：

```sh
gh repo clone Ericgood/wristmemo-sync "<临时目录>/wristmemo-sync"
cd "<临时目录>/wristmemo-sync"
```

仓库是公开的，没有 `gh` 时用 `git clone https://github.com/Ericgood/wristmemo-sync` 也可以。如果你已经在这个仓库的目录里，直接用当前目录。

## 1. 检查环境（只读）

```sh
sh skill/scripts/bootstrap.sh check
```

- 需要 macOS 13 或更新，以及 Xcode 命令行工具里的 Swift。
- 提示缺少 Swift 时，运行 `xcode-select --install`，告诉用户系统会弹出安装窗口、需要他点确认，装完再检查一次。
- 这一步不下载、不安装任何东西。

## 2. 建议一个记录文件夹，让用户点头

不要让用户自己想放哪。先运行：

```sh
sh skill/scripts/bootstrap.sh suggest-library
```

它会看这台 Mac 的实际情况（有没有开 iCloud「桌面与文稿」同步、默认位置是否已被占用、是否已经装过），给出一个建议位置和理由。然后用一句话告诉用户，例如：

> 我打算把记录放在 `~/WristMemo`：这个位置不会被云盘上传，后台写入也不会弹系统确认框，一年大约几十 MB。可以吗？想放别处告诉我。

- 用户说好、说「你定」或者没有意见：就用建议的位置。
- 用户指定了别的位置：按用户的来。安装时返回的 `warnings` 会告诉你这个位置有没有问题（见下一步），照实转告。
- 用户对文件位置有自己的规矩（比如不希望在主目录下新建文件夹）：按用户的规矩选，并说明你选了哪里。

## 3. 安装

```sh
sh skill/scripts/bootstrap.sh install --library "<用户选的文件夹>"
```

- 会从源码编译（通常十几秒，慢的机器一两分钟）、把程序装到 `~/Library/Application Support/WristMemo/bin/wristmemo`、把后台服务登记为登录后自动启动（写一个 `~/Library/LaunchAgents/io.github.ericgood.wristmemo.sync.plist`）。
- 输出分三段，各有标题：
  - 【设置】：里面的 `warnings` 不为空（`cloud_folder`、`protected_folder`、`existing_folder`）时，把对应的 `hints` 原样告诉用户，并确认是否继续用这个位置。
  - 【后台服务】：`running` 为 `true` 说明服务起来了。
  - 【当前状态】：`service.running` 为 `true` 就是装好了。**这时 `service.listening` 是 `false`，属于正常**：还没有配对手机时不开端口，配对时才开。
- 用户的 Mac 开了系统防火墙时，可能弹出「是否允许 wristmemo 接受传入网络连接」，请用户点「允许」。

之后的命令都用这个程序。你的每条命令如果是在新的 shell 里运行，变量要每次重新定义，或者直接写全路径：

```sh
WM="$HOME/Library/Application Support/WristMemo/bin/wristmemo"
```

## 4. 把技能装进当前软件

把 `skill/SKILL.md` 装到你所在软件的**用户级**技能目录，让它在任何项目里都能用：

```sh
sh skill/scripts/bootstrap.sh install-skill "$HOME/.claude/skills"     # Claude Code
sh skill/scripts/bootstrap.sh install-skill "$HOME/.agents/skills"     # Codex
```

- 你是哪个软件就装哪个；用户两个都用就两个都装。
- 其他软件装到它自己支持的技能位置。
- `install-skill` 做的事只是把 `skill/SKILL.md` 复制成 `<目录>/wristmemo/SKILL.md`。用户对技能的安装位置另有约定时（例如统一放在某个目录再做链接），按用户的约定放这一个文件，并确认软件能发现它；拿不准就问用户。
- 装完如果当前会话没有发现新技能，告诉用户重开一个会话即可。

## 5. 配对手机

```sh
"$WM" pair --wait 100
```

- 这条命令会在用户的浏览器里打开一个本机页面，上面是二维码。然后告诉用户：**在 iPhone 上打开 WristMemo →「设置」→「同步到 Mac」→「扫一扫」，对准屏幕上的二维码。** 手机和 Mac 要在同一个 Wi-Fi。
- 用户第一次使用时，iPhone 会问是否允许 WristMemo 使用相机和「本地网络」，都要点允许。
- `--wait 100` 是最多等 100 秒就返回（不写时也是 100）。返回的 `state`：
  - `done`：配对和第一次同步都完成了，进入下一步。
  - `paired`：已配对，第一次同步还在传（`receivedFiles` / `totalFiles` 是进度）。过一会儿运行 `"$WM" status` 看结果。
  - `sync_failed`：已经配对成功，但第一次同步没有传完。请用户打开手机上的 WristMemo，它会自动接着传；不用重新配对。
  - `waiting`：用户还没扫，`secondsLeft` 是二维码剩余的有效秒数。再运行一次同样的命令接着等：二维码不会变，也不会再开一个页面。用户把页面关掉了就加 `--reopen`。
  - `expired`：过了 5 分钟。再运行一次会生成新的二维码并重新打开页面。
- 用户扫码后，手机上会弹出「同步到这台 Mac？」并显示这台电脑的名字，要点「同步」。
- **不要**加 `--no-open`，**不要**尝试自己读取配对页面、`pending.json` 或把二维码内容、页面地址写进对话：配对密钥不应该进入你的上下文。
- 用户的手机上找不到「同步到 Mac」，说明 App 版本太旧，需要更新到带这个功能的版本。

## 6. 验证并汇报

```sh
"$WM" status
"$WM" days
```

确认 `devices` 里有用户的手机。查看对应设备的 `phoneStatus`。若 `reported` 为真，向用户说明快照接收时间 `reportedAt`、待转写段数 `pendingCount` 和最新录音开始时间 `latestRecordingAt`（没有录音时省略）。若未上报或字段缺失，说明手机状态未知。即使 `library.days` 为 0，也可能已有录音在等转写。有文字的情况下再挑记录里应该有的一个词试一次 `"$WM" search <词>`（可以问用户最近聊过什么）。然后向用户汇报：

- 已配对的设备名、同步了多少天（从哪天到哪天）、记录文件夹的位置；
- 以后可以直接问你「我上周怎么说的……」这类问题；
- 手机回到这个 Wi-Fi 会自动同步，打开手机上的 WristMemo 会立刻同步。

## 7. 建议用户做一次（可选，让「到家就同步」更可靠）

iPhone 上打开「快捷指令」→「自动化」→ 新建个人自动化 →「无线局域网」→ 选家里或办公室的 Wi-Fi →「立即运行」→ 添加操作，搜索「WristMemo」，选「同步到电脑」。设一次永久有效。

## 8. 收尾

克隆到临时目录的仓库可以删掉。程序、设置都在 `~/Library/Application Support/WristMemo/`，记录在用户选的文件夹里。

## 排查

先运行 `"$WM" doctor`，它会逐项用中文说明哪里不对（还没配对时「已配对设备」一项不通过是正常的）。下表里的英文代码出现在命令返回的 `error` 字段，或 `status` 的 `service.error` 字段里。

| 现象 | 处理 |
|---|---|
| 命令返回 `"error": "service_not_running"`，或 `status` 里 `service.running` 为 `false` | `"$WM" service install` |
| `status` 里 `service.error` 为 `port_in_use`（`doctor` 里「监听端口」不通过） | `"$WM" setup --port 47322`（或别的空闲端口），再 `"$WM" pair` 重新配对 |
| 手机扫码后提示连不上 | 手机和 Mac 同一个 Wi-Fi、不是访客网络（有些路由器开了「AP 隔离」，设备之间互相看不见）；iPhone「设置 → 隐私与安全性 → 本地网络」里打开 WristMemo；Mac 开了防火墙时允许 wristmemo |
| 配对成功但没有记录 | 用 `"$WM" status` 看手机快照和文字覆盖日期，不能只凭 Mac 没有文字判断手机没有录音 |
| 日志 | `~/Library/Application Support/WristMemo/logs/serve.log`（只有事件和数量，没有记录内容） |

## 升级

拿到新版仓库后：

```sh
sh skill/scripts/bootstrap.sh update
sh skill/scripts/bootstrap.sh install-skill "<同上的技能目录>"
```

设置和配对都保留，不用重新扫码。Mac 端 0.2.0 起支持手机状态快照。两端都升级后，在手机上点一次「立即同步」即可上报，文字没有变化也能更新状态。

## 卸载

```sh
sh skill/scripts/bootstrap.sh uninstall
```

停掉后台服务，删除程序、设置和配对密钥；**记录文件夹保留**。技能目录里的 `wristmemo/` 另外删除。想连记录一起删，要用户明确说了再删。
