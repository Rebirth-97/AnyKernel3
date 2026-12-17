#!/usr/bin/env bash
# SukiSU-Nova builtin 分支 seccomp 过滤模式与内核 API 兼容补丁（兼容新旧两种目录布局）
#
# 支持两种上游布局：
#   A. 新版布局（Forgejo 重构后）：kernel/hook/setuid_hook.c + kernel/core/unity.h
#   B. GitHub 镜像布局（重构前）：kernel/hook/lsm_hook.c + kernel/ksu_main.c（或 ksu.c）
#      额外包含：
#      - 6.8+ security_add_hooks 的 struct lsm_id 签名适配
#      - bazel -Werror,-Wimplicit-fallthrough 注释式 fall-through 修正
#      - 6.12+ include/linux/lsm_count.h 静态调用槽位预留（避免 panic("Too many LSMs registered")）
#
# 用法: apply.sh [KernelSU 目录]（调用方工作目录需为 $KERNEL_ROOT）

set -eo pipefail

KSU_DIR="${1:-KernelSU}"

fail() {
  echo "::error::$1"
  exit 1
}

[ -d "$KSU_DIR" ] || fail "未找到 KernelSU 目录: $KSU_DIR"

COMPAT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETUID_FILE="$KSU_DIR/kernel/hook/setuid_hook.c"
UNITY_FILE="$KSU_DIR/kernel/core/unity.h"
LSM_FILE="$KSU_DIR/kernel/hook/lsm_hook.c"

# ---- 1. 6.8+ struct lsm_id 兼容（仅旧版 lsm_hook.c 布局需要） ----
if [ -f "$LSM_FILE" ] && grep -q 'security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), "ksu");' "$LSM_FILE"; then
  if grep -q 'ksu_lsm_id' "$LSM_FILE"; then
    echo "lsm_hook.c 已包含 lsm_id 兼容代码，跳过"
  else
    echo "应用 lsm_id 兼容补丁 (6.8+ security_add_hooks 新签名)..."
    python3 - "$LSM_FILE" <<'PYEOF'
import sys
from pathlib import Path

p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = '''void __init ksu_lsm_hook_init(void)
{
#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 11, 0)
    security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), "ksu");'''
new = '''#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 8, 0)
static struct lsm_id ksu_lsm_id = {
    .name = "ksu",
    .id = 0x004b5355, /* "KSU", outside the upstream LSM_ID range 100-113 */
};
#endif

void __init ksu_lsm_hook_init(void)
{
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 8, 0)
    security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), &ksu_lsm_id);
#elif LINUX_VERSION_CODE >= KERNEL_VERSION(4, 11, 0)
    security_add_hooks(ksu_hooks, ARRAY_SIZE(ksu_hooks), "ksu");'''
if old not in s:
    sys.exit("::error::lsm_hook.c 未匹配到 ksu_lsm_hook_init 锚点")
p.write_text(s.replace(old, new, 1), encoding="utf-8")
PYEOF
    grep -q 'struct lsm_id ksu_lsm_id' "$LSM_FILE" || fail "lsm_id 兼容补丁应用后校验失败"
    echo "lsm_hook.c: 6.8+ 已切换为 struct lsm_id 注册"
  fi
fi

# ---- 2. Seccomp 过滤模式（新旧两种布局自动识别） ----
if [ -f "$SETUID_FILE" ] && grep -q 'ksu_seccomp_allow_cache' "$SETUID_FILE"; then
  echo "setuid_hook.c 已包含 seccomp 过滤模式逻辑，跳过"
elif [ -f "$LSM_FILE" ] && grep -q 'ksu_seccomp_allow_cache' "$LSM_FILE"; then
  echo "lsm_hook.c 已包含 seccomp 过滤模式逻辑，跳过"
elif [ -f "$SETUID_FILE" ] && [ -f "$UNITY_FILE" ]; then
  [ -d "$KSU_DIR/kernel/infra" ] || fail "未找到 $KSU_DIR/kernel/infra 目录"
  cp "$COMPAT_DIR/seccomp_cache.h" "$KSU_DIR/kernel/infra/seccomp_cache.h" || fail "seccomp_cache.h 分发失败"
  cp "$COMPAT_DIR/seccomp_cache.c" "$KSU_DIR/kernel/infra/seccomp_cache.c" || fail "seccomp_cache.c 分发失败"
  python3 "$COMPAT_DIR/patch_setuid_hook.py" "$KSU_DIR" \
    || fail "seccomp 过滤模式补丁应用失败 (setuid_hook.c)"
  grep -q 'ksu_seccomp_allow_cache' "$SETUID_FILE" || fail "seccomp 过滤模式校验失败 (setuid_hook.c)"
  grep -q '#include "infra/seccomp_cache.c"' "$UNITY_FILE" || fail "seccomp 过滤模式校验失败 (core/unity.h)"
  echo "seccomp 过滤模式已启用（新版 setuid_hook.c + unity.h 布局）"
elif [ -f "$LSM_FILE" ] && grep -q 'handle_zygote_setresuid' "$LSM_FILE"; then
  [ -d "$KSU_DIR/kernel/infra" ] || fail "未找到 $KSU_DIR/kernel/infra 目录"
  cp "$COMPAT_DIR/seccomp_cache.h" "$KSU_DIR/kernel/infra/seccomp_cache.h" || fail "seccomp_cache.h 分发失败"
  cp "$COMPAT_DIR/seccomp_cache.c" "$KSU_DIR/kernel/infra/seccomp_cache.c" || fail "seccomp_cache.c 分发失败"
  python3 "$COMPAT_DIR/patch_setuid_hook.py" "$KSU_DIR" \
    || fail "seccomp 过滤模式补丁应用失败 (lsm_hook.c)"
  grep -q 'ksu_seccomp_allow_cache' "$LSM_FILE" || fail "seccomp 过滤模式校验失败 (lsm_hook.c)"
  KSU_AGG=""
  for cand in kernel/ksu_main.c kernel/ksu.c; do
    if [ -f "$KSU_DIR/$cand" ]; then
      KSU_AGG="$KSU_DIR/$cand"
      break
    fi
  done
  if [ -z "$KSU_AGG" ] || ! grep -q '#include "infra/seccomp_cache.c"' "$KSU_AGG"; then
    fail "seccomp 过滤模式校验失败 (ksu_main.c/ksu.c)"
  fi
  echo "seccomp 过滤模式已启用（GitHub 镜像 lsm_hook.c + $(basename "$KSU_AGG") 布局）"
else
  echo "未检测到 builtin 裸 disable_seccomp 路径（main 分支已内置过滤模式），跳过 seccomp 过滤模式补丁"
fi

# ---- 3. clang fall-through 注解修正（bazel -Werror,-Wimplicit-fallthrough 兼容） ----
if grep -rqF '/* fall through */' "$KSU_DIR/kernel" 2>/dev/null; then
  echo "修正 SukiSU-Nova 源码的注释式 fall-through（bazel -Werror 兼容）..."
  python3 - "$KSU_DIR" <<'PYEOF'
import pathlib
import sys

root = pathlib.Path(sys.argv[1]) / "kernel"
for path in sorted(root.rglob("*.c")):
    text = path.read_text(encoding="utf-8", errors="surrogateescape")
    if "/* fall through */" not in text:
        continue
    path.write_text(
        text.replace("/* fall through */", "fallthrough;"),
        encoding="utf-8",
        errors="surrogateescape",
    )
    print(f"  {path}")
PYEOF
  if grep -rqF '/* fall through */' "$KSU_DIR/kernel" 2>/dev/null; then
    fail "fall-through 注解修正后仍有残留"
  fi
  echo "fall-through 注解修正完成"
fi

# ---- 4. 6.12+ LSM 静态调用槽位预留（仅当驱动调用 security_add_hooks 时需要） ----
LSM_ROOT="${KERNEL_ROOT:-.}"
LSM_COUNT_FILE="$LSM_ROOT/common/include/linux/lsm_count.h"
LSM_PANIC_GUARD="$LSM_ROOT/common/security/security.c"
if [ -f "$LSM_COUNT_FILE" ] && [ -f "$LSM_PANIC_GUARD" ] && [ -f "$LSM_FILE" ] \
  && grep -qs 'Too many LSMs registered' "$LSM_PANIC_GUARD" \
  && grep -qs 'security_add_hooks(ksu_hooks' "$LSM_FILE"; then
  if ! grep -q 'KSU_ENABLED' "$LSM_COUNT_FILE" || ! grep -q 'BBG_ENABLED' "$LSM_COUNT_FILE"; then
    echo "为 KSU / BBG 预留 6.12+ LSM static call 槽位..."
    python3 "$COMPAT_DIR/reserve_lsm_slot.py" "$LSM_COUNT_FILE" \
      || fail "lsm_count.h 增加 KSU/BBG 槽位失败"
  fi
  python3 "$COMPAT_DIR/reserve_lsm_slot.py" --verify "$LSM_COUNT_FILE" \
    || fail "lsm_count.h 中的 KSU 槽位未包含在 MAX_LSM_COUNT 内"
fi
