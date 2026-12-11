#!/bin/bash
# 扫盘：枚举共享盘上实际落位的 models/datasets，输出台账格式 JSON。
# Usage: scan-landed-ledger.sh <cluster> [out-file]      (out 默认 stdout)
#
# Env（与写端/业务端同视角）:
#   HF_HOME            默认 $HOME/.cache/huggingface（hub 在其下）
#   MODELSCOPE_CACHE   默认 $HOME/.cache/modelscope
# arc job 由 workflow 注入 clusters.json 的 caches 路径；host job 走
# /etc/profile.d/model-tools*.sh（同 download-json-models.sh 的视角）。
#
# 规则：
#  - 只收实体目录（find 默认不追软链）：原名软链不会与转义目录重复计数；
#  - 目录内无任何 >1MB 文件即视为 stub/xet 壳跳过（#151 gy001 的 8K 空壳、#138 的
#    13M 指针壳都挡得住；du 全量遍历在 NFS 上太慢，改 find -size +1M 早退）;
#  - 含 *.incomplete（hf_hub 断点续传残留）= 下载未完成，跳过——扫盘语义是
#    "在盘"，不能把半截多文件模型记成已落（请求 PR 的 download checks 才是完整性权威）。
#  - modelscope 目录名 "___" 反解析回 "."；反解析名与目录名不同时只收反解析名
#    （台账按原名记，unique_by 去重）；
#  - 新 SDK 布局 <org>--<name>/snapshots/<rev> 也识别；
#  - 额外记录 local_revision / local_revision_kind / local_updated_at，供
#    docs 模型库页与上游 API 对比"盘上版本是否最新"（可选字段，老台账兼容）；
#  - 输出 schema 与 model-library/<cluster>.json 兼容，供 ledger diff。
set -uo pipefail
cluster="${1:?usage: scan-landed-ledger.sh <cluster> [out]}"
out="${2:-/dev/stdout}"
HF_ROOT="${HF_HOME:-$HOME/.cache/huggingface}/hub"
MS_ROOT="${MODELSCOPE_CACHE:-$HOME/.cache/modelscope}"
MIN=1000000

hf_scan() {  # $1=models|datasets
  local kind="$1" dir base key org name rev upd snap
  find "$HF_ROOT" -maxdepth 1 -type d -name "${kind}--*" 2>/dev/null | while IFS= read -r dir; do
    base=$(basename "$dir")
    key=${base#${kind}--}
    org=${key%%--*}; name=${key#*--}
    { [ -z "$org" ] || [ "$org" = "$key" ] || [ -z "$name" ]; } && continue
    find "$dir" -name "*.incomplete" -print -quit 2>/dev/null | grep -q . && continue
    # -L：hub >=1.x 的实体 blob 在 hub/blobs/xx/，模型目录里是软链；不追软链
    # 会把这类模型当成空壳跳过，台账漏记（wlcb002 2026-12-11 实测）。
    find -L "$dir" -type f -size +1M -print -quit 2>/dev/null | grep -q . || continue
    # Version snapshot for the upstream-latest comparison:
    #   refs/main holds the commit the model was resolved at (authoritative);
    #   fall back to the newest snapshots/<rev> directory when the ref is absent.
    rev=""; upd=""
    if [ -f "$dir/refs/main" ]; then
      rev=$(tr -d '[:space:]' < "$dir/refs/main" 2>/dev/null || true)
      upd=$(stat -c %Y "$dir/refs/main" 2>/dev/null || true)
    fi
    case "$rev" in
      *[!0-9a-fA-F]*|"") rev="" ;;
      *) [ "${#rev}" -eq 40 ] || rev="" ;;
    esac
    if [ -z "$rev" ] && [ -d "$dir/snapshots" ]; then
      snap=$(find "$dir/snapshots" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' 2>/dev/null | sort -n | tail -1)
      if [ -n "$snap" ]; then
        rev=${snap#* }
        [ -z "$upd" ] && upd=$(stat -c %Y "$dir/snapshots/$rev" 2>/dev/null || true)
        # Snapshot names are normally 40-hex, but validate before claiming
        # local_revision_kind=commit (a stray dir name must not be compared
        # against the upstream sha).
        case "$rev" in
          *[!0-9a-fA-F]*|"") rev="" ;;
          *) [ "${#rev}" -eq 40 ] || rev="" ;;
        esac
      fi
    fi
    [ -n "$upd" ] || upd=$(stat -c %Y "$dir" 2>/dev/null || echo 0)
    if [ "$kind" = models ]; then
      jq -cn --arg o "$org" --arg n "$name" --arg rev "$rev" --argjson upd "${upd:-0}" \
        '{platform:"huggingface",organization:$o,model_name:$n}
         + (if $rev != "" then {local_revision:$rev,local_revision_kind:"commit"} else {} end)
         + (if $upd > 0 then {local_updated_at:$upd} else {} end)'
    else
      jq -cn --arg o "$org" --arg n "$name" \
        '{platform:"huggingface",organization:$o,dataset_name:$n}'
    fi
  done
}

ms_flat_scan() {  # $1=容器目录(<org>/<name> 两层) $2=model|dataset
  local base="$1" t="$2" orgdir org mdir san name sz f e upd rev kind
  [ -d "$base" ] || return 0
  for orgdir in "$base"/*/; do
    [ -d "$orgdir" ] || continue
    org=$(basename "$orgdir")
    case "$org" in hub|models|datasets|tmp|*--*) continue ;; esac   # 容器名/新布局目录不是 org
    for mdir in "$orgdir"*/; do
      [ -d "$mdir" ] && [ ! -L "${mdir%/}" ] || continue
      san=$(basename "$mdir")
      case "$san" in snapshots|blobs|.no_exist|*.lock|tmp) continue ;; esac
      find "$mdir" -name "*.incomplete" -print -quit 2>/dev/null | grep -q . && continue
    find "$mdir" -type f -size +1M -print -quit 2>/dev/null | grep -q . || continue
      name=${san//___/.}
      # ModelScope legacy layout has no checkout commit. .msc/.mv are written
      # at download time; their mtime is the best local "as of" timestamp.
      upd=0
      for f in "$mdir/.msc" "$mdir/.mv"; do
        [ -f "$f" ] || continue
        e=$(stat -c %Y "$f" 2>/dev/null || echo 0)
        [ "$e" -gt "$upd" ] && upd=$e
      done
      [ "$upd" -gt 0 ] || upd=$(stat -c %Y "$mdir" 2>/dev/null || echo 0)
      # .mv carries the downloaded branch/tag (e.g. "Revision:master,...").
      rev=""
      [ -f "$mdir/.mv" ] && rev=$(sed -n 's/^Revision:\([^,]*\).*/\1/p' "$mdir/.mv" 2>/dev/null | head -1)
      [ -n "$rev" ] || rev=master
      case "$rev" in
        *[!0-9a-fA-F]*|"") kind="branch" ;;
        *) [ "${#rev}" -eq 40 ] && kind="commit" || kind="branch" ;;
      esac
      if [ "$t" = model ]; then
        jq -cn --arg o "$org" --arg n "$name" --arg rev "$rev" --arg kind "$kind" --argjson upd "${upd:-0}" \
          '{platform:"modelscope",organization:$o,model_name:$n,local_revision:$rev,local_revision_kind:$kind}
           + (if $upd > 0 then {local_updated_at:$upd} else {} end)'
      else
        jq -cn --arg o "$org" --arg n "$name" '{platform:"modelscope",organization:$o,dataset_name:$n}'
      fi
    done
  done
}

ms_new_scan() {  # 新 SDK 布局：<base>/<org>--<name>/snapshots/<rev>
  local base="$1" t="$2" d b org name sz rev upd kind
  [ -d "$base" ] || return 0
  for d in "$base"/*--*/; do
    b=$(basename "$d")
    case "$b" in *--*) ;; *) continue ;; esac
    [ -d "$d/snapshots" ] || continue
    org=${b%%--*}; name=${b#*--}
    find "$d" -name "*.incomplete" -print -quit 2>/dev/null | grep -q . && continue
    find "$d" -type f -size +1M -print -quit 2>/dev/null | grep -q . || continue
    # snapshots/<rev> is usually the branch name ("master") here; keep it as a
    # branch marker and compare via the local download timestamp.  Pick the
    # newest snapshot by mtime, matching hf_scan's fallback (not find order).
    rev=$(find "$d/snapshots" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' 2>/dev/null | sort -n | tail -1)
    rev=${rev#* }
    [ -n "$rev" ] || rev=master
    upd=$(stat -c %Y "$d/snapshots/$rev" 2>/dev/null || stat -c %Y "$d" 2>/dev/null || echo 0)
    case "$rev" in
      *[!0-9a-fA-F]*|"") kind="branch" ;;
      *) [ "${#rev}" -eq 40 ] && kind="commit" || kind="branch" ;;
    esac
    if [ "$t" = model ]; then
      jq -cn --arg o "$org" --arg n "$name" --arg rev "$rev" --arg kind "$kind" --argjson upd "${upd:-0}" \
        '{platform:"modelscope",organization:$o,model_name:$n,local_revision:$rev,local_revision_kind:$kind}
         + (if $upd > 0 then {local_updated_at:$upd} else {} end)'
    else
      jq -cn --arg o "$org" --arg n "$name" '{platform:"modelscope",organization:$o,dataset_name:$n}'
    fi
  done
}

models=$( { hf_scan models
            ms_flat_scan "$MS_ROOT/hub/models" model
            ms_flat_scan "$MS_ROOT/models" model
            ms_new_scan "$MS_ROOT/models" model; } | jq -sc 'unique_by(.platform+"/"+.organization+"/"+.model_name)')
datasets=$( { hf_scan datasets
              ms_flat_scan "$MS_ROOT/hub/datasets" dataset
              ms_flat_scan "$MS_ROOT/datasets" dataset
              ms_new_scan "$MS_ROOT/datasets" dataset; } | jq -sc 'unique_by(.platform+"/"+.organization+"/"+.dataset_name)')

jq -cn --arg c "$cluster" --argjson m "$models" --argjson d "$datasets" \
  '{cluster:$c, models:$m, datasets:$d, scanned_at:(now|todate)}' > "$out"
echo "scan-landed-ledger: $cluster models=$(jq '.models|length' "$out") datasets=$(jq '.datasets|length' "$out")" >&2
