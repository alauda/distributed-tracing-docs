#!/usr/bin/env bash
#
# 更新 docs/en/ MDX 文档中的 Jaeger 版本引用。
# 用法：./hack/update-jaeger-version.sh <旧版本> <新版本>
# 示例：./hack/update-jaeger-version.sh 2.23.0 2.24.0
#
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "用法：$0 <旧版本> <新版本>"
  echo "示例：$0 2.23.0 2.24.0"
  exit 1
fi

# 兼容带 v 和不带 v 的版本参数，并统一为不带 v 的格式。
OLD_VERSION="${1#v}"
NEW_VERSION="${2#v}"
VERSION_PATTERN='^[0-9]+\.[0-9]+\.[0-9]+$'

if [[ ! "$OLD_VERSION" =~ $VERSION_PATTERN || ! "$NEW_VERSION" =~ $VERSION_PATTERN ]]; then
  echo "错误：版本号必须使用 x.y.z 或 vx.y.z 格式。" >&2
  exit 1
fi

if [[ "$OLD_VERSION" == "$NEW_VERSION" ]]; then
  echo "错误：旧版本和新版本不能相同。" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOCS_DIR="$REPO_ROOT/docs/en"

if [[ ! -d "$DOCS_DIR" ]]; then
  echo "错误：未找到文档目录 $DOCS_DIR" >&2
  exit 1
fi

if ! command -v perl >/dev/null 2>&1; then
  echo "错误：更新文档需要 perl。" >&2
  exit 1
fi

OLD_LINK_PREFIX="https://github.com/alauda-mesh/jaeger/tree/v${OLD_VERSION}/"
NEW_LINK_PREFIX="https://github.com/alauda-mesh/jaeger/tree/v${NEW_VERSION}/"

echo "正在更新 Jaeger 版本：$OLD_VERSION -> $NEW_VERSION"

# 仅更新指定 Jaeger 仓库 tree 链接中的版本，不修改其他版本说明。
link_file_count=0
while IFS= read -r -d '' file; do
  if grep -Fq -- "$OLD_LINK_PREFIX" "$file"; then
    OLD_LINK_PREFIX="$OLD_LINK_PREFIX" NEW_LINK_PREFIX="$NEW_LINK_PREFIX" \
      perl -pi -e 's{\Q$ENV{OLD_LINK_PREFIX}\E}{$ENV{NEW_LINK_PREFIX}}g' "$file"
    echo "  已更新链接：${file#"$REPO_ROOT/"}"
    link_file_count=$((link_file_count + 1))
  fi
done < <(find "$DOCS_DIR" -type f -name '*.mdx' -print0)

echo "更新完成：已更新 $link_file_count 个文件中的链接。"
