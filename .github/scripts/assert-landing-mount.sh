#!/bin/bash
# 落位断言：缓存根必须物理落在 node_cache.export 声明的盘/目录上（写端==读端）。
# 背景：#132 的 hk001 job 全绿但数据落 nv-sync-tools（同 share 的兄弟 export），
# 业务读 nvbench 为空——caches(写端)与 node_cache(读端)分裂时旧 audit 查自己必然绿。
# Env: MODELSCOPE_CACHE, HF_HOME, NODE_CACHE_EXPORT 支持两种盘型：
#   "<share-id>:<export-dir>"   SFS/SFSTurbo（按 share-id + 目录路径段校验）
#   "<nfs-host>:<export-dir>"   NFS（按 df 的挂载 source 精确校验，如 172.27.1.1:/Weight）
# 其他形式（sh001 hostPath 描述 / sh002 静态 PV / TODO 占位）→ 跳过。
set -uo pipefail
exp="${NODE_CACHE_EXPORT:-}"
if [ -z "$exp" ] || [[ "$exp" != *:* ]]; then
  echo "assert-landing-mount: no '<share-id|nfs-host>:<dir>' export contract for this cluster, skip"; exit 0
fi
sid="${exp%%:*}"; dir="${exp#*:}"
# 区分盘型：IPv4 -> NFS；uuid/短 hex -> SFS share-id；其他描述文本 -> 跳过
if [[ "$sid" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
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
  if [ "$kind" = nfs ]; then
    # NFS：df 的 source 就是 <host>:<export>，必须精确等于契约（hostPath 下若
    # 节点本地盘冒名顶替会显示 /dev/...，这里直接判红）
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
