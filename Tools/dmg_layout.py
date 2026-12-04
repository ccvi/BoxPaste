#!/usr/bin/env python3
# -*- coding: utf-8 -*-
#
# ============================================================
# 往已挂载的 dmg 里写访达窗口版式（.DS_Store）
#
#   python3 Tools/dmg_layout.py <挂载点> <app 文件名> [选项]
#
#   选项：
#     --bounds L,T,W,H     窗口位置与**内容区**尺寸（点），默认 200,160,640,400
#     --left X,Y           app 图标位置（内容区坐标，原点左上），默认 168,214
#     --right X,Y          Applications 图标位置，默认 472,214
#     --icon-size N        图标边长（点），默认 128
#     --text-size N        图标文字字号，默认 12
#     --background PATH    背景图（相对卷根），默认 .background/bg.png
#
# 🔴 为什么不用 osascript 让访达去设
#   create-dmg / dmgbuild 之外的老做法都是「挂载后让 Finder 摆图标」。
#   它要「自动化」权限（系统设置 → 隐私与安全性 → 自动化 → 允许终端控制访达），
#   在受限环境（沙箱里的 agent、CI）**根本发不出 Apple Event**，一律 -10004。
#   于是同一条打包命令，在有权限的终端里出引导版式、在没权限的环境里出裸
#   dmg —— 这种"看环境变行为"的构建最难查。所以这里直接按 .DS_Store 的
#   二进制格式写文件，不需要任何权限，也不挑环境。
#
#   这不等于自己造格式：.DS_Store 的 Buddy 分配器与别名记录分别由
#   Tools/_vendor 里的 ds_store / mac_alias 实现（MIT，见 LICENSE.*），
#   跟 dmgbuild 用的是同一套。这里只负责填哪些键。
#
# 🔴 背景图必须是**别名**（alias）而不是路径
#   访达存背景图时存的是 HFS 别名记录，内含卷名 + 相对路径。所以：
#     · 背景图必须真的在卷里（.background/bg.png），且写入时卷已挂载；
#     · 卷名要和打包时一致，改名后背景会退化成灰底。
# ============================================================

import argparse
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "_vendor"))

from ds_store import DSStore          # noqa: E402
from mac_alias import Alias          # noqa: E402


def check(mount):
    """读回 .DS_Store，确认版式真的在里面。

    为什么不能只检查"文件存在且够大"：写失败时也会留下一个几百字节的
    半成品，光看大小分辨不出来。这里用同一套库解析一遍，逐项确认
    窗口尺寸、背景图别名、两个图标位置都在。
    """
    path = os.path.join(mount, ".DS_Store")
    if not os.path.exists(path):
        print("✗ 卷里没有 .DS_Store")
        return 1

    problems = []
    try:
        with DSStore.open(path, "r") as store:
            root = store["."]
            try:
                bounds = root["bwsp"]["WindowBounds"]
            except KeyError:
                bounds = None
                problems.append("缺窗口尺寸 bwsp")
            try:
                icvp = root["icvp"]
            except KeyError:
                icvp = {}
                problems.append("缺图标视图设置 icvp")

            alias = icvp.get("backgroundImageAlias")
            if not alias:
                problems.append("缺背景图别名（打开会看到灰底）")

            # 图标位置：逐个条目找 Iloc。名字大小写与是否带扩展名都由
            # 库自己处理，这里只数个数、不猜键名。
            positions = [entry.value for entry in store
                         if entry.code == b"Iloc" or entry.code == "Iloc"]
            if len(positions) != 2:
                problems.append("图标位置 %d 个（应为 2）" % len(positions))
    except Exception as error:                       # noqa: BLE001
        print("✗ .DS_Store 解析失败：%s" % error)
        return 1

    if problems:
        print("✗ 版式不完整：%s" % "；".join(problems))
        return 1

    print("版式：%s，图标 %d 个，背景图别名 %d 字节"
          % (bounds, len(positions), len(alias)))
    return 0


def main():
    parser = argparse.ArgumentParser(description="写 / 校验 dmg 的访达窗口版式")
    parser.add_argument("mount_point", help="已挂载的 dmg 卷根目录")
    parser.add_argument("app_name", nargs="?", help="卷里的 .app 文件名（带 .app）")
    parser.add_argument("--check", action="store_true", help="只校验，不写入")
    parser.add_argument("--bounds", default="200,160,640,400")
    parser.add_argument("--left", default="168,214")
    parser.add_argument("--right", default="472,214")
    parser.add_argument("--icon-size", type=float, default=128.0)
    parser.add_argument("--text-size", type=float, default=12.0)
    parser.add_argument("--background", default=".background/bg.png")
    args = parser.parse_args()

    mount = os.path.abspath(args.mount_point)
    if not os.path.isdir(mount):
        sys.exit("✗ 挂载点不存在：%s" % mount)
    if args.check:
        sys.exit(check(mount))
    if not args.app_name:
        sys.exit("✗ 写入模式要给 app 文件名（带 .app）")
    if not os.path.exists(os.path.join(mount, args.app_name)):
        sys.exit("✗ 卷里没有 %s（名字要对得上，包括 .app 后缀）" % args.app_name)

    try:
        bounds = [int(float(v)) for v in args.bounds.split(",")]
        left = [int(float(v)) for v in args.left.split(",")]
        right = [int(float(v)) for v in args.right.split(",")]
    except ValueError:
        sys.exit("✗ 坐标要写成 x,y 或 L,T,W,H")
    if len(bounds) != 4:
        sys.exit("✗ --bounds 要 4 个数")

    background_path = os.path.join(mount, args.background)
    if not os.path.exists(background_path):
        sys.exit("✗ 背景图不在卷里：%s" % background_path)

    # 别名要在**挂载状态**下生成，它记的是"这个卷上的这个文件"。
    background_alias = Alias.for_file(background_path).to_bytes()

    # 窗口 bounds：Finder 的 bounds 含标题栏，这里收到的是"内容区尺寸"，
    # 标题栏高度由调用方在 --bounds 里已经加好，脚本不再猜。
    window_bounds = "{{%d, %d}, {%d, %d}}" % (bounds[0], bounds[1], bounds[2], bounds[3])

    with DSStore.open(os.path.join(mount, ".DS_Store"), "w+") as store:
        # 窗口级设置：图标视图、隐藏工具条/状态栏/侧栏/路径栏 ——
        # 留一条工具条会把引导图往下顶，箭头就对不上图标了。
        store["."]["bwsp"] = {
            "WindowBounds": window_bounds,
            "ShowSidebar": False,
            "ShowStatusBar": False,
            "ShowTabView": False,
            "ShowToolbar": False,
            "ShowPathbar": False,
            "SidebarWidth": 0,
        }
        # 图标视图设置：背景图（type 2 = 图片）、图标大小、文字大小、
        # 不自动排列（对齐会覆盖下面的 Iloc 位置）。
        store["."]["icvp"] = {
            "viewOptionsVersion": 1,
            "backgroundType": 2,
            "backgroundColorRed": 1.0,
            "backgroundColorGreen": 1.0,
            "backgroundColorBlue": 1.0,
            "backgroundImageAlias": background_alias,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "gridSpacing": 100.0,
            "arrangeBy": "none",
            "showIconPreview": False,
            "showItemInfo": False,
            "labelOnBottom": True,
            "textSize": float(args.text_size),
            "iconSize": float(args.icon_size),
            "scrollPositionX": 0.0,
            "scrollPositionY": 0.0,
        }

        # 逐个图标的位置。position 是**图标中心**的口径（不含下方文字），
        # 与 dmg-background.swift 里的 iconLeft / iconRight 同义。
        store[args.app_name]["Iloc"] = (left[0], left[1])
        store["Applications"]["Iloc"] = (right[0], right[1])

    size = os.path.getsize(os.path.join(mount, ".DS_Store"))
    print("版式：%s（.DS_Store %d 字节）" % (window_bounds, size))


if __name__ == "__main__":
    main()
