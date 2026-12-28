#!/bin/bash
# 落位断言：缓存根必须物理落在 node_cache.export 声明的盘/目录上（写端==读端）。
# 背景：#132 的 hk001 job 全绿但数据落 nv-sync-tools（同 share 的兄弟 export），
# 业务读 nvbench 为空——caches(写端)与 node_cache(读端)分裂时旧 audit 查自己必然绿。
# Env: MODELSCOPE_CACHE, HF_HOME, NODE_CACHE_EXPORT 支持两种盘型：
#   "<share-id>:<export-dir>"   SFS/SFSTurbo（按 share-id + 目录路径段校验）
#   "nfs:<export-dir>"          NFS（只校验挂载 source 的 export 路径；同一 NFS
#                               服务可能有多个前端 IP，如 wlcb002 的 .1/.7/.8）
#   "<nfs-host>:<export-dir>"   NFS 固定前端（精确校验 df source）
# 其他形式（sh001 hostPath 描述 / TODO 占位）→ 跳过；sh002 两盘（sh002 / sh002-sglang）
# 已补 <nfs-host>:<export> 契约，按 NFS 固定前端精确校验。
set -uo pipefail
exp="${NODE_CACHE_EXPORT:-}"
if [ -z "$exp" ] || [[ "$exp" != *:* ]]; then
  echo "assert-landing-mount: no '<share-id|nfs>:<dir>' export contract for this cluster, skip"; exit 0
fi
sid="${exp%%:*}"; dir="${exp#*:}"
# 区分盘型：nfs 通配 / IPv4 固定 NFS -> NFS；uuid/短 hex -> SFS share-id；其他描述文本 -> 跳过
if [ "$sid" = nfs ]; then
  kind=nfs-wild
elif [[ "$sid" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
  kind=nfs
else
  case "$sid" in
    *[!0-9a-fA-F-]*|"") echo "assert-landing-mount: export sid '$sid' not share-id/nfs form, skip"; exit 0;;
    *) kind=sfs;;
  esac
fi

fail=0
for v in "${MODELSCOPE_CACHE:-}" "${HF_HOME:-}"; do
  [ -n "$v" ] || continue
  [ -d "$v" ] || { echo "assert-landing-mount: cache root $v not a directory yet"; continue; }
  src=$(df -P "$v" 2>/dev/null | awk 'NR==2{print $1}')
  echo "cache root: $v  <- $src"
  same_share=0
  under_export=0
  if [ "$kind" = nfs-wild ]; then
    # NFS 多前端：src 形如 172.27.1.7:/Weight，只比较 export 路径；同一服务
    # 的多个前端 IP 内容相同，按 IP 精确匹配会在部分 worker 上误判。
    [ "${src##*:}" = "$dir" ] && same_share=1 && under_export=1
  elif [ "$kind" = nfs ]; then
    # NFS 固定前端：df 的 source 就是 <host>:<export>，必须精确等于契约
    [ "$src" = "$exp" ] && same_share=1 && under_export=1
  else
    case "$src" in *"$sid"*) same_share=1;; esac
    # 整 share 挂载（host）：靠目录路径段命中；export 直挂（arc）：靠 mount source 命中
    case "$src" in *"$dir"*) under_export=1;; esac
    case "$v" in *"$dir"/*) under_export=1;; esac
  fi
  if [ "$same_share" = 1 ] && [ "$under_export" = 1 ]; then
    echo "  ✓ on $exp"
  else
    echo "  ✗ MISMATCH: expected $exp (kind=$kind same_share=$same_share under_export=$under_export)"
    fail=1
  fi
done
if [ "$fail" != 0 ]; then
  echo "::error::落位断言失败：写端 caches 与业务读端 node_cache.export ('$exp') 不同盘/目录——下载即使全绿业务也读不到（见上方 cache root 行）"
  exit 1
fi
echo "assert-landing-mount: all cache roots match $exp"
