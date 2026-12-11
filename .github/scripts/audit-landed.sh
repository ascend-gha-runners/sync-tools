#!/bin/bash
# Audit-only mode for push (post-merge) runs: verify entries from the
# prepared /tmp/models.json + /tmp/datasets.json actually exist in this
# cluster's shared cache. NEVER re-downloads (re-download on merge would
# block the per-runner serial queue for large models).
# Env expected: MODELSCOPE_CACHE, HF_HOME (set by the workflow job).
# Exit 1 if anything is missing; job summary lists every entry.
set -uo pipefail
fail=0
rows=""
check() { # $1 kind, $2 json file
  local kind=$1 file=$2
  [ -f "$file" ] || return 0
  while IFS= read -r e; do
    local org name plat found="" sz=0 p
    org=$(echo "$e" | jq -r '.organization')
    name=$(echo "$e" | jq -r '.model_name // .dataset_name // "?"')
    plat=$(echo "$e" | jq -r '.platform')
    if [ "$plat" = "modelscope" ]; then
      local san=${name//./___}
      if [ "$kind" = dataset ]; then
        for p in "$MODELSCOPE_CACHE/hub/datasets/$org/$san" "$MODELSCOPE_CACHE/datasets/$org/$san" "$MODELSCOPE_CACHE/$org/$san"; do
          [ -d "$p" ] && found=$p && break
        done
      else
        for p in "$MODELSCOPE_CACHE/hub/models/$org/$san" "$MODELSCOPE_CACHE/models/$org/$san" "$MODELSCOPE_CACHE/models/${org}--${name}/snapshots"; do
          [ -d "$p" ] && found=$p && break
        done
      fi
    else
      if [ "$kind" = dataset ]; then
        p="$HF_HOME/hub/datasets--${org}--${name}"
      else
        p="$HF_HOME/hub/models--${org}--${name}"
      fi
      [ -d "$p" ] && found=$p
      # xet 指针壳检测：blobs 出现 sha256--* 指针文件即判未落盘（流水线契约
      # HF_HUB_DISABLE_XET=1，正常缓存不应有；gy003 实测 13M 假壳骗过大小阈值）
      if [ -n "$found" ] && find "$found/blobs" -maxdepth 1 -name 'sha256--*' 2>/dev/null | grep -q .; then
        found=""
        rows="${rows}| ${kind} | ${org}/${name} | ❌ xet 指针壳（blobs 含 sha256-- 指针，需 DISABLE_XET 重下）|\n"
      fi
    fi
    # -L：huggingface_hub >=1.x 把实体 blobs 放在 hub/blobs/xx/，模型目录里的
    # blobs 只是指向它的相对软链；不 dereference 会只数到几十 KB 的链接本身，
    # 把完好的模型误判成未落盘（wlcb002 2026-12-11 实测）。
    [ -n "$found" ] && sz=$(du -sbL "$found" 2>/dev/null | cut -f1)
    # 数据集不能套用模型的 1MB 大小闸：aime2025 只有 12KB jsonl、
    # GSM8K_prefix90_in32768_bs128_qwen_prefix 只有 107KB，都是合法数据。
    # 魔搭是扁平文件布局，改为排除 README/.gitattributes/.mdl/.msc/.mv 等
    # 元数据后仍有内容才算落盘（空壳目录才会红）；HF 缓存布局保持 1MB 不变。
    local min=1000000
    if [ -n "$found" ] && [ "$kind" = dataset ] && [ "$plat" = "modelscope" ]; then
      sz=$(find "$found" -type f \
             ! -name 'README*' ! -name '.git*' \
             ! -name '.mdl' ! -name '.msc' ! -name '.mv' \
             -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')
      min=1
    fi
    if [ -n "$found" ] && [ "${sz:-0}" -ge "$min" ]; then
      rows="${rows}| ${kind} | ${org}/${name} | ✅ ${sz} B |\n"
    else
      rows="${rows}| ${kind} | ${org}/${name} | ❌ 未落盘（请用 model library dispatch 补下） |\n"
      fail=1
    fi
  done < <(jq -c '.[]' "$file")
}
check model /tmp/models.json
check dataset /tmp/datasets.json

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "#### 台账审计（merge 后核对，不重新下载）"
    echo
    echo "| type | repo | result |"
    echo "|--|--|--|"
    printf '%b' "$rows"
  } >> "$GITHUB_STEP_SUMMARY"
fi
[ "$fail" = 0 ] && echo "audit: all entries present"
exit $fail
