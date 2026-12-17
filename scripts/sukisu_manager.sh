#!/usr/bin/env bash
set -euo pipefail

CHANNEL="${1:-release}"
# 上游安装包已迁移至 Codeberg；源码仓库在自建 Forgejo（海外 GitHub Runner 可能 TLS 握手失败，需兜底）
API="https://codeberg.org/api/v1/repos/zako_nya/SukiSU/releases"
REPO_API="https://git.zako.shirkneko.top:20004/api/v1/repos/shirkneko/SukiSU"
GH_REPO="https://github.com/SukiSU-Nova/SukiSU-Nova.git"
ACCEPT="Accept: application/json"

case "$CHANNEL" in
  最新*|latest*|HEAD*) ROLLING=true ;;
  *) ROLLING=false ;;
esac

RELEASE=""
if [ "$ROLLING" = false ]; then
  RELEASE=$(curl -fsSL --retry 2 --max-time 20 -H "$ACCEPT" "$API/latest" 2>/dev/null) || RELEASE=""
  if [ -z "$RELEASE" ]; then
    echo "::notice::Codeberg 未发布正式版 Release，已自动切换到 manager-ci 最新官方构建"
    ROLLING=true
  fi
fi

if [ "$ROLLING" = true ]; then
  RELEASE=$(curl -fsSL --retry 3 --max-time 30 -H "$ACCEPT" "$API/tags/manager-ci")
fi

TAG=$(printf '%s' "$RELEASE" | jq -r '.tag_name')
BODY=$(printf '%s' "$RELEASE" | jq -r '.body // ""')
ASSETS=$(printf '%s' "$RELEASE" | jq -r '
  [ .assets[]?
    | select(.name | test("arm64-v8a-release\\.apk$"; "i"))
    | select(.name | test("(?i)debug|spoofed") | not) ]
  | .[] | [.name, .browser_download_url] | @tsv
')
if [ -z "$ASSETS" ]; then
  echo "::error::SukiSU-Nova $TAG 中没有可用的 arm64-v8a 管理器 APK"
  exit 1
fi

IFS=$'\t' read -r APK_NAME _ <<< "$(printf '%s\n' "$ASSETS" | head -n 1)"
APK_NAME="${APK_NAME%$'\r'}"
if [[ "$APK_NAME" =~ _([0-9]+)(-(arm64-v8a|armeabi-v7a|armv7|riscv64|x86_64|x86|universal))?-release\.apk$ ]]; then
  VERSION="${BASH_REMATCH[1]}"
else
  echo "::error::无法从 SukiSU-Nova APK 文件名解析版本: $APK_NAME"
  exit 1
fi

REF="main"
if [ "$ROLLING" = false ]; then
  REF="$TAG"
fi

# 1) 优先从 Codeberg Release 说明中提取构建对应的 Commit SHA（例如 `- Commit: \`936ec8d0...\``）
COMMIT=$(printf '%s\n' "$BODY" | grep -oE '[0-9a-f]{40}' | head -n 1 || true)

# 2) 尝试查询上游 Forgejo API（非致命：GitHub Actions 海外节点连接自建 20004 端口可能 TLS EOF）
HDR_FILE=$(mktemp)
BODY_FILE=$(mktemp)
trap 'rm -f "$HDR_FILE" "$BODY_FILE"' EXIT
if curl -fsSL --connect-timeout 8 --max-time 15 -G \
    --data-urlencode "sha=$REF" --data "limit=1" \
    -D "$HDR_FILE" -o "$BODY_FILE" "$REPO_API/commits" 2>/dev/null; then
  API_COMMIT=$(jq -r '.[0].sha // empty' "$BODY_FILE" 2>/dev/null || true)
  COUNT=$(tr -d '\r' < "$HDR_FILE" | sed -n 's/^[Xx]-[Tt]otal-[Cc]ount:[[:space:]]*\([0-9]*\).*/\1/p' | tail -n 1)
  if [ -n "$API_COMMIT" ]; then
    COMMIT="$API_COMMIT"
  fi
  if [[ "${COUNT:-}" =~ ^[0-9]+$ ]]; then
    ACTUAL_VERSION=$((30000 + COUNT + 996))
    if [ "$VERSION" -ne "$ACTUAL_VERSION" ]; then
      echo "::notice::SukiSU-Nova APK 版本 ($VERSION) 与 Forgejo HEAD 计算值 ($ACTUAL_VERSION) 不同，内核将严格对齐 APK 版本 $VERSION"
    fi
  fi
else
  echo "::notice::自建 Forgejo ($REPO_API) 在当前网络不可达，使用 Codeberg Release 元数据对齐版本 ($VERSION)"
fi

# 3) 兜底：若仍未拿到 Commit SHA，取 GitHub 镜像 builtin 分支 HEAD
if [ -z "$COMMIT" ]; then
  COMMIT=$(git ls-remote "$GH_REPO" refs/heads/builtin 2>/dev/null | awk '{print $1}' | head -n 1 || true)
fi

mkdir -p manager-artifacts
while IFS=$'\t' read -r NAME URL; do
  NAME="${NAME%$'\r'}"
  URL="${URL%$'\r'}"
  curl -fsSL --retry 3 --max-time 300 -o "manager-artifacts/$(basename "$NAME")" "$URL"
done <<< "$ASSETS"

echo "SukiSU-Nova $TAG: 管理器版本 $VERSION，参考提交 ${COMMIT:-未知}"
echo "MANAGER_VERSION=$VERSION" >> "$GITHUB_ENV"
{
  echo "managerVer=$VERSION"
  echo "ksuCommit=$COMMIT"
  if [ "$ROLLING" = false ]; then
    echo "channelTag=$TAG"
  fi
} >> "$GITHUB_OUTPUT"
