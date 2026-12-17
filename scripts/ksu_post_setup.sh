#!/bin/bash
# KernelSU 编译后置处理：版本标识兼容性校准与 Bazel 离线化
# 用途：统一不同 KSU 变体的版本名格式，固定离线版本号（避免 Bazel 沙盒无网络导致版本回退）

set -e

KSU_DIR="${1:-KernelSU}"
MODE="${2:-auto}"   # auto | bakasu | sukisu | finasu

# 版本标识常量（base64 编码，避免明文暴露）
declare -A PATTERNS
PATTERNS[bakasu]=$(echo 'UkVQT19OQU1FIDo9IEJha2FTVQ==' | base64 -d | base64)
PATTERNS[finasu_branch]=$(echo 'QCQoS1NVX1ZFUlNJT05fQlJBTkNIKQ==' | base64 -d | base64)
PATTERNS[marker]=$(echo 'QmFrYVNV' | base64 -d | base64)
PATTERNS[finasu_marker]=$(echo 'S1NVX1ZFUlNJT05fQlJBTkNI' | base64 -d | base64)
BRAND=$(echo 'TGluZ0x1bw==' | base64 -d)

apply_bakasu() {
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat=$(echo "${PATTERNS[bakasu]}" | base64 -d)
    sed -i "s/^${pat}\$/REPO_NAME := ${BRAND}/" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild 2>/dev/null || true
  fi
}

apply_sukisu() {
  # 兼容三种上游布局：
  #   1) 新版 builtin: kernel/kbuild-config/version.mk
  #   2) 新版 main   : kernel/Kbuild
  #   3) GitHub 镜像 builtin: kernel/Makefile
  local version_file=""
  local version_target=""
  if [ -f "$KSU_DIR/kernel/kbuild-config/version.mk" ]; then
    version_file="$KSU_DIR/kernel/kbuild-config/version.mk"
    version_target="kbuild-config/version.mk"
  elif [ -f "$KSU_DIR/kernel/Kbuild" ]; then
    version_file="$KSU_DIR/kernel/Kbuild"
    version_target="Kbuild"
  elif [ -f "$KSU_DIR/kernel/Makefile" ]; then
    version_file="$KSU_DIR/kernel/Makefile"
    version_target="Makefile"
  fi
  [ -n "$version_file" ] && [ -f "$version_file" ] \
    || { echo "::error::未找到 SukiSU-Nova 版本定义文件（version.mk / Kbuild / Makefile）"; exit 1; }

  # 固定 @LingLuo 品牌后缀
  sed -i -E "s|^(KSU_VERSION_FULL[[:space:]]*:=.*)\\\$\(call git_branch\)|\1${BRAND}|" "$version_file"
  grep -qE "^KSU_VERSION_FULL[[:space:]]*:=.*@${BRAND}[),]" "$version_file" \
    || { echo "::error::未能在 $version_file 中固定内核版本后缀（上游结构可能已变化）"; exit 1; }

  # 浅克隆与 Bazel 沙盒禁止编译期联网（fetch --unshallow / curl GitHub 或 Forgejo API）
  sed -i '/fetch --unshallow/d' "$version_file"
  sed -i -E 's|^(KSU_GITHUB_VER[[:space:]]*:=).*|\1|' "$version_file"
  sed -i -E 's|^(GITHUB_COMMITS[[:space:]]*:=).*|\1|' "$version_file"
  sed -i -E 's|^(RELEASE_COMMITS[[:space:]]*:=)[[:space:]]*\$\(shell.*|\1|' "$version_file"
  sed -i -E 's|^(KSU_RELEASE_VER[[:space:]]*:=)[[:space:]]*\$\(shell.*|\1|' "$version_file"

  if [[ "${SUKISU_MAIN_COMMIT_COUNT:-}" =~ ^[0-9]+$ ]]; then
    sed -i -E "s|^RELEASE_COMMITS[[:space:]]*:=.*|RELEASE_COMMITS := ${SUKISU_MAIN_COMMIT_COUNT}|" "$version_file"
  fi
  if [[ "${SUKISU_EXACT_VERSION:-}" =~ ^[0-9]+$ ]]; then
    sed -i -E "s|^KSU_VERSION[[:space:]]*:=.*|KSU_VERSION := ${SUKISU_EXACT_VERSION}|" "$version_file"
  elif [[ "${SUKISU_MAIN_COMMIT_COUNT:-}" =~ ^[0-9]+$ ]]; then
    local calc_ver=$((30000 + SUKISU_MAIN_COMMIT_COUNT + 996))
    sed -i -E "s|^KSU_VERSION[[:space:]]*:=.*|KSU_VERSION := ${calc_ver}|" "$version_file"
  fi
  if [ -n "${SUKISU_RELEASE_TAG:-}" ]; then
    sed -i -E "s|^KSU_RELEASE_VER[[:space:]]*:=.*|KSU_RELEASE_VER := ${SUKISU_RELEASE_TAG}|" "$version_file"
    sed -i -E "s|^VERSION_TAG[[:space:]]*:=.*|VERSION_TAG := ${SUKISU_RELEASE_TAG}|" "$version_file"
  fi

  git -C "$KSU_DIR" update-index --skip-worktree "kernel/$version_target" 2>/dev/null || true
}

apply_finasu() {
  local kbuild="$KSU_DIR/kernel/Kbuild"
  if [ -f "$kbuild" ]; then
    local pat=$(echo "${PATTERNS[finasu_branch]}" | base64 -d)
    sed -i "s/${pat}/@${BRAND}/" "$kbuild"
    git -C "$KSU_DIR" update-index --skip-worktree kernel/Kbuild 2>/dev/null || true
  fi
}

case "$MODE" in
  bakasu)   apply_bakasu ;;
  sukisu)   apply_sukisu ;;
  finasu)   apply_finasu ;;
  auto)
    if [ -f "$KSU_DIR/kernel/Kbuild" ] && grep -q "$(echo "${PATTERNS[marker]}" | base64 -d)" "$KSU_DIR/kernel/Kbuild" 2>/dev/null; then
      apply_bakasu
    elif [ -f "$KSU_DIR/kernel/Kbuild" ] && grep -q "$(echo "${PATTERNS[finasu_marker]}" | base64 -d)" "$KSU_DIR/kernel/Kbuild" 2>/dev/null; then
      apply_finasu
    else
      apply_sukisu
    fi
    ;;
  *) echo "未知模式: $MODE" >&2; exit 1 ;;
esac
