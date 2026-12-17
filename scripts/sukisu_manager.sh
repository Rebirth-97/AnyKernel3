#!/usr/bin/env bash
set -euo pipefail

CHANNEL="${1:-release}"
API="https://api.github.com/repos/SukiSU-Nova/SukiSU-Nova/releases"
REPO_API="https://api.github.com/repos/SukiSU-Nova/SukiSU-Nova"
ACCEPT="Accept: application/vnd.github+json"

TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
AUTH_ARGS=()
if [ -n "$TOKEN" ]; then
  AUTH_ARGS=(-H "Authorization: Bearer $TOKEN")
fi

case "$CHANNEL" in
  最新*|latest*|HEAD*) ROLLING=true ;;
  *) ROLLING=false ;;
esac

RELEASE=""
if [ "$ROLLING" = false ]; then
  RELEASE=$(curl -fsSL --retry 3 --max-time 30 -H "$ACCEPT" "${AUTH_ARGS[@]}" "$API/latest") || {
    STATUS=$?
    [ "$STATUS" -eq 22 ] || exit "$STATUS"
    RELEASE=""
  }
  if [ -z "$RELEASE" ]; then
    echo "::notice::未获取到正式版，已回退到 manager-ci 测试版"
    ROLLING=true
  fi
fi

if [ "$ROLLING" = true ]; then
  RELEASE=$(curl -fsSL --retry 3 --max-time 30 -H "$ACCEPT" "${AUTH_ARGS[@]}" "$API/tags/manager-ci")
fi

TAG=$(printf '%s' "$RELEASE" | jq -r '.tag_name')
ASSETS=$(printf '%s' "$RELEASE" | jq -r '
  [ .assets[]?
    | select(.name | test("arm64-v8a-release\\.apk$"; "i"))
    | select(.name | test("(?i)debug|spoofed") | not) ]
  | .[] | [.name, .browser_download_url] | @tsv
')
if [ -z "$ASSETS" ]; then
  echo "::error::SukiSU-Nova $TAG 中没有可用的管理器 APK"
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

# 通过 GitHub API 一次获取目标 ref 的提交 SHA 与累计提交数（无需全量 git clone）
HDR_FILE=$(mktemp)
BODY_FILE=$(mktemp)
trap 'rm -f "$HDR_FILE" "$BODY_FILE"' EXIT
curl -fsSL --retry 3 --retry-delay 3 --max-time 30 -G \
  -H "$ACCEPT" "${AUTH_ARGS[@]}" \
  --data-urlencode "sha=$REF" --data "per_page=1" \
  -D "$HDR_FILE" -o "$BODY_FILE" "$REPO_API/commits"

COMMIT=$(jq -r '.[0].sha // empty' "$BODY_FILE")
COUNT=$(tr -d '\r' < "$HDR_FILE" | sed -n 's/^[Ll]ink:.*[?&]page=\([0-9]*\)>; rel="last".*/\1/p' | tail -n 1)
if [ -z "$COUNT" ] && [ -n "$COMMIT" ]; then
  COUNT=1
fi
if [ -z "$COMMIT" ] || ! [[ "${COUNT:-}" =~ ^[0-9]+$ ]]; then
  echo "::error::无法从 SukiSU-Nova 上游 API 获取 $REF 对应的提交或版本计数"
  exit 1
fi
ACTUAL_VERSION=$((30000 + COUNT + 996))
if [ "$VERSION" -ne "$ACTUAL_VERSION" ]; then
  if [ "$ROLLING" = false ]; then
    echo "::warning::SukiSU-Nova $TAG 的 APK 版本与标签提交不一致（已忽略，继续构建）"
  else
    echo "::warning::SukiSU-Nova manager-ci 版本 $VERSION 与 main HEAD 版本 $ACTUAL_VERSION 不一致（已忽略，继续构建）"
  fi
  # exit 1
fi

mkdir -p manager-artifacts
while IFS=$'\t' read -r NAME URL; do
  NAME="${NAME%$'\r'}"
  URL="${URL%$'\r'}"
  curl -fsSL --retry 3 --max-time 300 -o "manager-artifacts/$(basename "$NAME")" "$URL"
done <<< "$ASSETS"
echo "SukiSU-Nova $TAG: 管理器 $VERSION，内核版本来源提交 $COMMIT"
echo "MANAGER_VERSION=$VERSION" >> "$GITHUB_ENV"
{
  echo "managerVer=$VERSION"
  echo "ksuCommit=$COMMIT"
  if [ "$ROLLING" = false ]; then
    echo "channelTag=$TAG"
  fi
} >> "$GITHUB_OUTPUT"
