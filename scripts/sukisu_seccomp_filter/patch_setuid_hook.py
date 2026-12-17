#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SukiSU-Nova builtin 分支 seccomp 过滤模式改造脚本（兼容新旧双目录布局）。

支持两种布局：
  A. 新版布局（Forgejo 重构后）:
     kernel/hook/setuid_hook.c (Tab 缩进) + kernel/core/unity.h
  B. GitHub 镜像布局（重构前）:
     kernel/hook/lsm_hook.c (空格缩进) + kernel/ksu_main.c (或 kernel/ksu.c)
"""

import re
import sys
from pathlib import Path

CACHE_BLOCK_TAB = (
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)\n"
    "\t\tif (current->seccomp.mode == SECCOMP_MODE_FILTER && current->seccomp.filter) {\n"
    "\t\t\tspin_lock_irq(&current->sighand->siglock);\n"
    "\t\t\tksu_seccomp_allow_cache(current->seccomp.filter, __NR_reboot);\n"
    "\t\t\tspin_unlock_irq(&current->sighand->siglock);\n"
    "\t\t}\n"
    "#else\n"
    "\t\tdisable_seccomp();\n"
    "#endif"
)

CACHE_BLOCK_SPACE = (
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)\n"
    "        if (current->seccomp.mode == SECCOMP_MODE_FILTER && current->seccomp.filter) {\n"
    "            spin_lock_irq(&current->sighand->siglock);\n"
    "            ksu_seccomp_allow_cache(current->seccomp.filter, __NR_reboot);\n"
    "            spin_unlock_irq(&current->sighand->siglock);\n"
    "        }\n"
    "#else\n"
    "        disable_seccomp();\n"
    "#endif"
)

SETUID_RULES = [
    (re.compile(
        r'(if \(likely\(ksu_is_manager_appid_valid\(\)\) && unlikely\(is_uid_manager\(ruid\)\)\) \{\n)'
        r'\t\tdisable_seccomp\(\);'),
     2, "SUSFS 管理器分支"),
    (re.compile(
        r'(if \(ksu_is_allow_uid_for_current\(ruid\)\) \{\n)'
        r'\t\tdisable_seccomp\(\);'),
     2, "SUSFS 授权应用分支"),
]

SETUID_LABEL = (
    re.compile(
        r'(kill_seccomp:\n)'
        r'\tdisable_seccomp\(\);\n'
        r'(\tset_thread_flag\(TIF_KSU_MANAGED\);)'),
    1, "非 SUSFS 路径汇聚标签",
)

LSM_RULES = [
    (re.compile(
        r'(if \(likely\(ksu_is_manager_appid_valid\(\)\) && unlikely\(is_uid_manager\(ruid\)\)\) \{\n)'
        r'[ \t]+disable_seccomp\(\);'),
     2, "SUSFS 管理器分支"),
    (re.compile(
        r'(if \(ksu_is_allow_uid_for_current\(ruid\)\) \{\n)'
        r'[ \t]+disable_seccomp\(\);'),
     2, "SUSFS 授权应用分支"),
    (re.compile(
        r'(if \(unlikely\(is_uid_manager\(new_uid\)\)\) \{\n)'
        r'[ \t]+disable_seccomp\(\);'),
     1, "非 SUSFS 管理器分支"),
    (re.compile(
        r'(if \(ksu_is_allow_uid_for_current\(new_uid\)\) \{\n)'
        r'[ \t]+disable_seccomp\(\);'),
     1, "非 SUSFS 授权应用分支"),
]

UNITY_HEADER_ANCHOR = re.compile(r'(#include "infra/event_queue\.h"\n)')
UNITY_SOURCE_ANCHOR = re.compile(r'(#include "infra/event_queue\.c"\n)')
SECCOMP_HEADER = '#include "infra/seccomp_cache.h"\n'
SECCOMP_SOURCE = '#include "infra/seccomp_cache.c"\n'


def patch_setuid_hook(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    if "ksu_seccomp_allow_cache" in text:
        print(f"{path.name}: 已包含 seccomp 过滤模式逻辑，跳过")
        return

    total = 0
    for pattern, expected, name in SETUID_RULES:
        text, n = pattern.subn(lambda m: m.group(1) + CACHE_BLOCK_TAB, text)
        if n != expected:
            sys.exit(f"::error::setuid_hook.c {name} 命中 {n} 处 (预期 {expected})，"
                     f"SukiSU-Nova builtin 上游代码可能已变化，请更新补丁")
        total += n

    label_pattern = SETUID_LABEL[0]
    text, n = label_pattern.subn(lambda m: m.group(1) + CACHE_BLOCK_TAB + "\n" + m.group(2), text)
    if n != 1:
        sys.exit(f"::error::setuid_hook.c 非 SUSFS 路径汇聚标签命中 {n} 处 (预期 1)，"
                 f"SukiSU-Nova builtin 上游代码可能已变化，请更新补丁")
    total += 1

    if SECCOMP_HEADER not in text:
        text = SECCOMP_HEADER + text
    path.write_text(text, encoding="utf-8")
    print(f"setuid_hook.c: 已改写 {total} 处 disable_seccomp() 调用点为过滤模式")


def patch_unity(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    changed = False
    if SECCOMP_HEADER not in text:
        text, n = UNITY_HEADER_ANCHOR.subn(lambda m: m.group(1) + SECCOMP_HEADER, text)
        if n != 1:
            sys.exit("::error::unity.h 未找到 infra/event_queue.h 头文件锚点")
        changed = True
    if SECCOMP_SOURCE not in text:
        text, n = UNITY_SOURCE_ANCHOR.subn(lambda m: m.group(1) + SECCOMP_SOURCE, text)
        if n != 1:
            sys.exit("::error::unity.h 未找到 infra/event_queue.c 源文件锚点")
        changed = True
    path.write_text(text, encoding="utf-8")
    if changed:
        print("unity.h: 已接入 infra/seccomp_cache.{h,c}（先于 hook/setuid_hook.c 编译）")


def patch_lsm_hook(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    if "ksu_seccomp_allow_cache" in text:
        print(f"{path.name}: 已包含 seccomp 过滤模式逻辑，跳过")
        return

    total = 0
    for pattern, expected, name in LSM_RULES:
        text, n = pattern.subn(lambda m: m.group(1) + CACHE_BLOCK_SPACE, text)
        if n != expected:
            sys.exit(f"::error::lsm_hook.c {name} 命中 {n} 处 (预期 {expected})，"
                     f"SukiSU-Nova builtin 上游代码可能已变化，请更新补丁")
        total += n

    if '#include "infra/seccomp_cache.h"' not in text:
        text = '#include "infra/seccomp_cache.h"\n\n' + text
    path.write_text(text, encoding="utf-8")
    print(f"lsm_hook.c: 已改写 {total} 处 disable_seccomp() 调用点为过滤模式")


def patch_ksu_aggregate(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    changed = False
    if SECCOMP_HEADER not in text and UNITY_HEADER_ANCHOR.search(text):
        text, n = UNITY_HEADER_ANCHOR.subn(lambda m: m.group(1) + SECCOMP_HEADER, text)
        if n == 1:
            changed = True
    if SECCOMP_SOURCE not in text:
        text, n = UNITY_SOURCE_ANCHOR.subn(lambda m: m.group(1) + SECCOMP_SOURCE, text)
        if n != 1:
            sys.exit(f"::error::{path.name} 未找到 infra/event_queue.c 聚合锚点")
        changed = True
    path.write_text(text, encoding="utf-8")
    if changed:
        print(f"{path.name}: 已接入 infra/seccomp_cache 聚合编译")


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(f"用法: {sys.argv[0]} <KernelSU 目录>")
    kdir = Path(sys.argv[1])
    setuid = kdir / "kernel" / "hook" / "setuid_hook.c"
    unity = kdir / "kernel" / "core" / "unity.h"
    lsm = kdir / "kernel" / "hook" / "lsm_hook.c"

    if setuid.is_file() and unity.is_file():
        patch_unity(unity)
        patch_setuid_hook(setuid)
        return

    agg = None
    for name in ("ksu_main.c", "ksu.c"):
        cand = kdir / "kernel" / name
        if cand.is_file():
            agg = cand
            break

    if lsm.is_file() and agg is not None:
        patch_ksu_aggregate(agg)
        patch_lsm_hook(lsm)
        return

    sys.exit(f"::error::未找到 setuid_hook.c/unity.h 或 lsm_hook.c/ksu_main.c，SukiSU-Nova 目录结构无法识别")


if __name__ == "__main__":
    main()
