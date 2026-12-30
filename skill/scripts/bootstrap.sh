#!/bin/sh
# WristMemo「同步到 Mac」的安装脚本。由 AI 助手按 skill/INSTALL.md 调用，也可以手动运行。
#
#   sh bootstrap.sh check                              只读检查，什么都不装、不下载
#   sh bootstrap.sh suggest-library                    只读：建议把记录放在哪个文件夹，并说明理由
#   sh bootstrap.sh install --library <文件夹> [--port 端口] [--sign-identity <证书名>]
#   sh bootstrap.sh update                             重新编译并替换程序，保留设置和配对
#   sh bootstrap.sh install-skill <技能目录>            把技能说明复制到 <技能目录>/wristmemo/
#   sh bootstrap.sh uninstall                          停掉后台服务并删除程序、设置和配对（记录文件夹保留）
#
# 环境变量 WRISTMEMO_HOME 可以改安装位置（默认 ~/Library/Application Support/WristMemo），演练和测试用。
set -eu

SKILL_DIR=$(cd "$(dirname "$0")/.." && pwd -P)
REPO_DIR=$(cd "$SKILL_DIR/.." && pwd)
PACKAGE_DIR="$REPO_DIR/Tools/wristmemo"
HOME_DIR=${WRISTMEMO_HOME:-"$HOME/Library/Application Support/WristMemo"}
BIN="$HOME_DIR/bin/wristmemo"
IDENTIFIER="io.github.ericgood.wristmemo"

say() { printf '%s\n' "$*"; }
fail() { printf '错误：%s\n' "$*" >&2; exit 1; }

check() {
    problems=0
    [ "$(uname -s)" = "Darwin" ] || { say "不支持：只能装在 Mac 上（当前是 $(uname -s)）"; problems=1; }
    version=$(sw_vers -productVersion 2>/dev/null || echo 0)
    major=${version%%.*}
    if [ "${major:-0}" -ge 13 ] 2>/dev/null; then
        say "macOS ${version}：可以"
    else
        say "不支持：需要 macOS 13 或更新（当前 ${version}）"; problems=1
    fi
    if xcrun --find swift >/dev/null 2>&1; then
        say "Swift 工具链：$(xcrun swift --version 2>&1 | head -1)"
    else
        say "缺少 Swift 工具链：请运行 xcode-select --install 安装 Xcode 命令行工具（会弹出系统安装窗口，需要用户确认），装完再检查一次"
        problems=1
    fi
    [ -f "$PACKAGE_DIR/Package.swift" ] || { say "找不到 ${PACKAGE_DIR}：请在完整的仓库里运行这个脚本"; problems=1; }
    if [ -x "$BIN" ]; then
        say "已安装的版本：$("$BIN" version 2>/dev/null || echo 未知)（位置：${BIN}）"
    else
        say "尚未安装（将安装到：${HOME_DIR}）"
    fi
    [ "$problems" -eq 0 ] || exit 1
    say "检查通过，可以安装。"
}

# 这个位置能不能直接用：还不存在、是空的，或者已经是我们的记录文件夹。
library_is_free() {
    [ ! -e "$1" ] && return 0
    [ -d "$1" ] || return 1
    [ -f "$1/manifest.json" ] && grep -q '"owner" : "wristmemo"' "$1/manifest.json" 2>/dev/null && return 0
    [ -z "$(ls -A "$1" 2>/dev/null | grep -v -e '^\.DS_Store$' -e '^\.wristmemo$' -e '^notes$')" ]
}

# 建议记录文件夹。原则：不在云盘同步目录里（文字不会被再传到云端），不在受系统保护的位置（后台写入不弹确认框），不占用已有内容的文件夹。
suggest_library() {
    if [ -x "$BIN" ] && [ -f "$HOME_DIR/config.json" ]; then
        current=$(sed -n 's/.*"libraryPath" : "\(.*\)".*/\1/p' "$HOME_DIR/config.json" | head -1)
        if [ -n "$current" ]; then
            say "建议：$current"
            say "理由：这台 Mac 已经装过，沿用现在的记录文件夹。"
            return 0
        fi
    fi
    suggestion=""
    for candidate in "$HOME/WristMemo" "$HOME/WristMemo-Records" "$HOME/WristMemo-$(date +%Y%m%d)"; do
        if library_is_free "$candidate"; then suggestion=$candidate; break; fi
    done
    [ -n "$suggestion" ] || fail "没找到合适的默认位置，请让用户指定一个空文件夹"
    say "建议：$suggestion"
    if [ -e "$suggestion" ]; then state="已经存在，可以直接用"; else state="现在还不存在，安装时会新建"; fi
    say "理由：在主目录下，后台服务写入时系统不会弹确认框；不在任何云盘同步目录里，记录的文字不会被再传到云端；${state}。只存文字，一年大约几十 MB。"
    icloud=""
    [ -e "$HOME/Library/Mobile Documents/com~apple~CloudDocs/Documents" ] && icloud="这台 Mac 开着 iCloud「桌面与文稿」同步，"
    say "不建议：「文稿」「桌面」「下载」里的位置（${icloud}放进去文字会上云，或者后台写入要点系统确认框）；iCloud 云盘、Dropbox 等同步目录；已经有别的内容的文件夹。"
    say "用户想放别处也可以：只要是一个专门的空文件夹。以后想换位置，运行 wristmemo setup --library <新位置>。"
}

# 编译并把程序放到位。临时的编译目录用完就删。
build_and_place() {
    xcrun --find swift >/dev/null 2>&1 || fail "缺少 Swift 工具链，先运行：sh $0 check"
    BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/wristmemo-build.XXXXXX")
    trap 'rm -rf "$BUILD_DIR"' EXIT
    say "正在编译（约一两分钟）…"
    xcrun swift build -c release --package-path "$PACKAGE_DIR" --scratch-path "$BUILD_DIR" >"$BUILD_DIR/build.log" 2>&1 || {
        tail -30 "$BUILD_DIR/build.log" >&2
        fail "编译失败，上面是最后 30 行输出"
    }
    built="$BUILD_DIR/release/wristmemo"
    [ -x "$built" ] || fail "编译完成但没找到程序：$built"
    mkdir -p "$HOME_DIR/bin"
    chmod 700 "$HOME_DIR" "$HOME_DIR/bin"
    cp "$built" "$BIN.new"
    # 默认用临时签名。有开发者证书并且想让系统把每次升级都认作同一个程序时，用 --sign-identity 指定
    codesign --force --sign "${SIGN_IDENTITY:--}" --identifier "$IDENTIFIER" "$BIN.new" >/dev/null 2>&1 \
        || fail "签名失败（证书名：${SIGN_IDENTITY:-临时签名}）"
    mv -f "$BIN.new" "$BIN"
    rm -rf "$BUILD_DIR"
    trap - EXIT
    say "程序已安装：${BIN}（版本 $("$BIN" version)）"
}

install() {
    LIBRARY=""
    PORT=""
    SIGN_IDENTITY=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --library) LIBRARY=${2:-}; shift 2 ;;
            --port) PORT=${2:-}; shift 2 ;;
            --sign-identity) SIGN_IDENTITY=${2:-}; shift 2 ;;
            *) fail "不认识的参数：$1" ;;
        esac
    done
    if [ -z "$LIBRARY" ] && [ ! -f "$HOME_DIR/config.json" ]; then
        fail "第一次安装要指定记录文件夹：sh $0 install --library <文件夹>"
    fi
    build_and_place
    say "【设置】（warnings 不为空时，把对应的 hints 告诉用户）"
    if [ -n "$LIBRARY" ] && [ -n "$PORT" ]; then
        "$BIN" setup --library "$LIBRARY" --port "$PORT"
    elif [ -n "$LIBRARY" ]; then
        "$BIN" setup --library "$LIBRARY"
    elif [ -n "$PORT" ]; then
        "$BIN" setup --port "$PORT"
    fi
    say "【后台服务】登记为登录后自动启动（~/Library/LaunchAgents/ 下的一个 plist）"
    "$BIN" service install
    say "【当前状态】service.running 为 true 就是装好了；还没配对手机时 listening 是 false，属于正常"
    "$BIN" status
}

update() {
    SIGN_IDENTITY=""
    [ "${1:-}" = "--sign-identity" ] && SIGN_IDENTITY=${2:-}
    [ -f "$HOME_DIR/config.json" ] || fail "还没安装过，请用 install"
    build_and_place
    "$BIN" service install
    "$BIN" status
}

install_skill() {
    target=${1:-}
    [ -n "$target" ] || fail "用法：sh $0 install-skill <技能目录>，例如 ~/.claude/skills 或 ~/.agents/skills"
    mkdir -p "$target/wristmemo"
    cp "$SKILL_DIR/SKILL.md" "$target/wristmemo/SKILL.md"
    say "技能已安装：$target/wristmemo/SKILL.md"
}

uninstall() {
    # 只删我们自己放进去的东西，不整目录清空：里面万一有别的文件，原样留下
    if [ ! -e "$BIN" ] && [ ! -e "$HOME_DIR/config.json" ]; then
        say "没有发现安装（${HOME_DIR}），无需卸载。"
        return 0
    fi
    case "$HOME_DIR" in
        /*) ;;
        *) fail "安装位置必须是绝对路径（当前：${HOME_DIR}），为安全起见不删除" ;;
    esac
    library=""
    if [ -x "$BIN" ]; then
        library=$("$BIN" status 2>/dev/null | sed -n 's/.*"path" : "\(.*\)".*/\1/p' | head -1)
        "$BIN" service uninstall >/dev/null 2>&1 || true
    fi
    rm -f "$HOME_DIR/config.json" "$HOME_DIR/pairs.json" "$HOME_DIR/pending.json" "$HOME_DIR/state.json" \
        "$HOME_DIR/bin/wristmemo" "$HOME_DIR/bin/wristmemo.new" "$HOME_DIR/logs/serve.log"
    rmdir "$HOME_DIR/bin" "$HOME_DIR/logs" 2>/dev/null || true
    if rmdir "$HOME_DIR" 2>/dev/null; then
        say "已卸载：后台服务已停止，程序、设置和配对密钥已删除。"
    else
        say "已卸载：后台服务已停止，程序、设置和配对密钥已删除。$HOME_DIR 里还有别的文件，没有动。"
    fi
    [ -z "$library" ] || say "记录文件夹原样保留：$library"
    say "技能目录里的 wristmemo/ 需要另外删除（~/.claude/skills/wristmemo、~/.agents/skills/wristmemo）。"
}

command=${1:-}
[ $# -gt 0 ] && shift
case "$command" in
    check) check ;;
    suggest-library) suggest_library ;;
    install) install "$@" ;;
    update) update "$@" ;;
    install-skill) install_skill "$@" ;;
    uninstall) uninstall ;;
    *) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
