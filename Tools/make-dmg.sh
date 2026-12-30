#!/usr/bin/env bash
#
# ============================================================
# 带安装引导界面的 dmg 打包器（与具体应用无关，所有 Box* 项目共用）
#
#   ./Tools/make-dmg.sh <已签名的 .app> <输出 .dmg> [卷名]
#
# 产出的 dmg 打开后是**引导界面**，不是一个裸文件夹：
#   640×400 的窗口，浅色渐变底图，顶部一句「将 XXX 拖到“应用程序”文件夹」，
#   中间虚线箭头把 app 图标指向 Applications，底部写着被 Gatekeeper 拦下时
#   该去哪儿点「仍要打开」。
#
# 组成：
#   1. Tools/dmg-background.swift 画底图（标题里的名字从 app 的
#      CFBundleDisplayName 取，取不到才退到文件名）；
#   2. hdiutil 造一个**可读写**的 UDRW 中间镜像，挂载后写 .DS_Store
#      （窗口尺寸、背景图、图标位置，Tools/dmg_layout.py 直接写文件，
#      不需要访达、不需要任何授权）；
#   3. 卸载后转 UDZO 压缩，再把成品挂起来校验一遍。
#
# 🔴 为什么不直接 `hdiutil create -srcfolder … -format UDZO`
#   那是"一步到位"，但 UDZO 是只读压缩镜像，挂上去之后写不了
#   .DS_Store。必须先 UDRW（可写）→ 写版式 → 再转 UDZO。
#
# 🔴 位置是硬约定：底图里箭头的两端 = 这里给 .DS_Store 的 icon position。
#   底图那边的常量在 dmg-background.swift 顶部（iconLeft / iconRight），
#   这边是 ICON_LEFT_X 等；改一边必须同步改另一边，否则箭头指着空气。
#
# 环境变量：
#   DMG_SKIP_LAYOUT=1   跳过 Finder 排版（排查"是不是排版把 dmg 搞坏了"用）
# ============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $# -lt 2 ]]; then
    echo "用法：$0 <已签名的 .app> <输出 .dmg> [卷名]" >&2
    exit 2
fi

APP_SOURCE="$1"
DMG_OUTPUT="$2"

if [[ ! -d "$APP_SOURCE" ]]; then
    echo "✗ 找不到 app：$APP_SOURCE" >&2
    exit 1
fi

APP_NAME="$(basename "$APP_SOURCE")"
VOLUME_NAME="${3:-${APP_NAME%.app}}"
BG_SCRIPT="$SCRIPT_DIR/dmg-background.swift"

# 窗口几何：这三组数必须和 dmg-background.swift 顶部的常量对上。
WINDOW_W=640
WINDOW_H=400
# 窗口左上角。WINDOW_TOP 在底图渲染后按屏幕高度算（见下面的说明）。
WINDOW_LEFT="${DMG_WINDOW_LEFT:-200}"
WINDOW_TOP="${DMG_WINDOW_TOP:-}"
# 距屏幕顶部的距离（点），只用来换算 WINDOW_TOP。
WINDOW_MARGIN_TOP=160
# Finder 的 bounds 含标题栏，内容区要凑够 WINDOW_H 得把它加上。
TITLEBAR_H=28
ICON_LEFT_X=168
ICON_LEFT_Y=214
ICON_RIGHT_X=472
ICON_RIGHT_Y=214
# 图标边长（点）。用户 1.0.42 要求「图标小一点」，128 → 100；
# 底图里箭头的端点是按这个值算的，改它要同步改 dmg-background.swift 的 iconSide。
ICON_SIZE=100

# 标题里显示的名字：优先 CFBundleDisplayName（「轻程」这种），
# 没有才用 CFBundleName，再没有就用文件名去掉 .app。
INFO_PLIST="$APP_SOURCE/Contents/Info.plist"
DISPLAY_NAME=""
if [[ -f "$INFO_PLIST" ]]; then
    DISPLAY_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$INFO_PLIST" 2>/dev/null || true)"
    [[ -z "$DISPLAY_NAME" ]] && DISPLAY_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$INFO_PLIST" 2>/dev/null || true)"
fi
[[ -z "$DISPLAY_NAME" ]] && DISPLAY_NAME="${APP_NAME%.app}"

# 同名卷已经挂着时先劝退：Finder 会拿到旧那个，排版全写到错的地方。
if [[ -d "/Volumes/$VOLUME_NAME" ]]; then
    echo "✗ /Volumes/$VOLUME_NAME 已存在（可能是上次没卸载的 dmg）" >&2
    echo "  先 hdiutil detach \"/Volumes/$VOLUME_NAME\" 再重试" >&2
    exit 1
fi

STAGE_DIR="$(mktemp -d)"
TEMP_DMG="$(mktemp -u).dmg"          # -u：只要名字，hdiutil 自己建文件
MOUNT_POINT="$(mktemp -d)"
VERIFY_POINT="$(mktemp -d)"

cleanup() {
    hdiutil detach "$MOUNT_POINT" > /dev/null 2>&1 || true
    hdiutil detach "$VERIFY_POINT" > /dev/null 2>&1 || true
    rm -rf "$STAGE_DIR" "$MOUNT_POINT" "$VERIFY_POINT" "$TEMP_DMG"
}
trap cleanup EXIT

echo "▶ 打包 dmg（带安装引导）…"

# ── 1. 暂存目录 ─────────────────────────────────────────────
# 只有三样：签好名的 app、指向 /Applications 的软链接、底图。
# 多点东西（比如 README）就会把引导版式挤乱。
ditto "$APP_SOURCE" "$STAGE_DIR/$APP_NAME"
ln -s /Applications "$STAGE_DIR/Applications"
mkdir -p "$STAGE_DIR/.background"

if ! BG_OUTPUT="$(swift "$BG_SCRIPT" "$STAGE_DIR/.background/bg.png" "$DISPLAY_NAME" 2>&1)"; then
    echo "✗ 底图生成失败：$BG_SCRIPT" >&2
    printf '%s\n' "$BG_OUTPUT" >&2
    exit 1
fi
printf '  %s\n' "$(printf '%s\n' "$BG_OUTPUT" | head -1)"

# 🔴 .DS_Store 里窗口的 y 是**左下角为原点**（实测：传 600，窗口出现在
# 距顶 79 点处，而 1107-600-428=79）。所以"距顶 160 点"要换算成
# 屏幕高度 - 160 - 窗口总高。屏幕高度由底图脚本带出来（它本来就 link 了
# AppKit），拿不到就按 1107 兜底 —— 定位只是观感，算错也不影响安装。
if [[ -z "$WINDOW_TOP" ]]; then
    SCREEN_H="$(printf '%s\n' "$BG_OUTPUT" | sed -n 's/^SCREEN_H=//p' | head -1)"
    [[ -z "$SCREEN_H" ]] && SCREEN_H=1107
    WINDOW_TOP=$(( SCREEN_H - WINDOW_MARGIN_TOP - WINDOW_H - TITLEBAR_H ))
    [[ "$WINDOW_TOP" -lt 0 ]] && WINDOW_TOP=40
fi
# 让 .background 连「显示隐藏文件」都看不见（设不了就算了，不影响功能）
if command -v SetFile > /dev/null 2>&1; then
    SetFile -a V "$STAGE_DIR/.background" 2>/dev/null || true
fi

# ── 2. 可写中间镜像 ─────────────────────────────────────────
# HFS+ 而不是 APFS：.DS_Store 的背景图别名在 HFS+ 上最稳，
# 换成 APFS 某些系统版本会退化成灰底。
rm -f "$TEMP_DMG"
if ! hdiutil create -volname "$VOLUME_NAME" -srcfolder "$STAGE_DIR" \
     -fs HFS+ -format UDRW -ov "$TEMP_DMG" > /dev/null; then
    echo "✗ 可写镜像创建失败" >&2
    exit 1
fi

if ! hdiutil attach -readwrite -noverify -noautoopen \
     -mountpoint "$MOUNT_POINT" "$TEMP_DMG" > /dev/null; then
    echo "✗ 挂载失败：$TEMP_DMG" >&2
    exit 1
fi

# ── 3. 写窗口版式（.DS_Store）────────────────────────────────
# 不用 osascript 让访达去摆：那要「自动化」权限，沙箱/CI 里发不出 Apple
# Event（-10004），同一条命令会按环境出两种产物。这里直接就着已挂载的卷
# 写 .DS_Store（Tools/dmg_layout.py，格式实现 vendored 在 _vendor/）。
LAYOUT_OUTPUT=""
if [[ "${DMG_SKIP_LAYOUT:-0}" != "1" ]]; then
    if ! LAYOUT_OUTPUT="$(python3 "$SCRIPT_DIR/dmg_layout.py" "$MOUNT_POINT" "$APP_NAME" \
            --bounds "$WINDOW_LEFT,$WINDOW_TOP,$WINDOW_W,$((WINDOW_H + TITLEBAR_H))" \
            --left "$ICON_LEFT_X,$ICON_LEFT_Y" \
            --right "$ICON_RIGHT_X,$ICON_RIGHT_Y" \
            --icon-size "$ICON_SIZE" 2>&1)"; then
        echo "  ⚠ 版式写入失败，这次出的是朴素 dmg（两个图标，没有引导界面）" >&2
        echo "    $(printf '%s' "$LAYOUT_OUTPUT" | tr '\n' ' ')" >&2
        LAYOUT_OUTPUT=""
    else
        echo "  ✓ $LAYOUT_OUTPUT"
        LAYOUT_OUTPUT=""
    fi
fi

sleep 1
sync
hdiutil detach "$MOUNT_POINT" > /dev/null 2>&1 || true

# ── 4. 转只读压缩 ───────────────────────────────────────────
rm -f "$DMG_OUTPUT"
if ! hdiutil convert "$TEMP_DMG" -format UDZO -imagekey zlib-level=9 \
     -o "$DMG_OUTPUT" > /dev/null; then
    echo "✗ 压缩失败：$DMG_OUTPUT" >&2
    exit 1
fi

# ── 5. 校验 ─────────────────────────────────────────────────
# 两件事必须验：
#   a) dmg 里那份 app 的 cdhash 与源一致 —— 否则「验过的」和「发出去的」是两份；
#   b) .DS_Store 里确实记下了图标位置 —— 排版失败时它不会生成，
#      光看"没报错"是发现不了的。
APP_CDHASH="$(codesign -dvvv "$APP_SOURCE" 2>&1 | awk -F= '/^CDHash=/ && !seen {print $2; seen=1}')"
SIZE_TEXT="$(du -h "$DMG_OUTPUT" | awk '{print $1}' | tr -d ' ')"

if hdiutil attach -nobrowse -readonly -mountpoint "$VERIFY_POINT" "$DMG_OUTPUT" > /dev/null 2>&1; then
    DMG_CDHASH="$(codesign -dvvv "$VERIFY_POINT/$APP_NAME" 2>&1 | awk -F= '/^CDHash=/ && !seen {print $2; seen=1}')"
    # 版式校验走同一套库读回来，比"文件存在且够大"可靠：
    # 写坏的时候也会留下一个几百字节的半成品。
    LAYOUT_TEXT="$(python3 "$SCRIPT_DIR/dmg_layout.py" "$VERIFY_POINT" --check 2>&1)" && LAYOUT_OK=1 || LAYOUT_OK=0
    hdiutil detach "$VERIFY_POINT" > /dev/null 2>&1 || true

    if [[ -n "$APP_CDHASH" && "$APP_CDHASH" != "$DMG_CDHASH" ]]; then
        echo "✗ dmg 里的 app 与源不一致：源=${APP_CDHASH} / dmg=${DMG_CDHASH:-?}" >&2
        exit 1
    fi
    echo "  ✓ ${DMG_OUTPUT}（${SIZE_TEXT}）"
    echo "  ✓ cdhash ${DMG_CDHASH:-?}"
    if [[ "$LAYOUT_OK" == "1" ]]; then
        echo "  ✓ 引导版式：${LAYOUT_TEXT}"
    else
        echo "  ⚠ dmg 里没有版式信息：双击打开只会看到两个图标" >&2
        echo "    ${LAYOUT_TEXT}" >&2
    fi
else
    echo "  ⚠ 挂载校验失败（不影响使用，但没验到里面那份）" >&2
    echo "  ✓ ${DMG_OUTPUT}（${SIZE_TEXT}）"
fi
