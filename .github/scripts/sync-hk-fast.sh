set -euo pipefail
# 快同步单 lane 脚本：只同步 CURRENT_SRC → CURRENT_DEST 这一对中、属于本
# lane 的 tag（由 config/fast-sync.json 定义，即 #148 的两条 HK 同步；cann
# 拆成 910b-ubuntu 专线 lane + 其余 tag 的 rest lane）。核心语义对齐
# sync-images.sh 的不变式：
#   - digest 比对（多架构比较子 manifest digest 集合，content-addressed 跨
#     registry 稳定），内容未变不重推；
#   - inspect 失败分类：rc 3 = tag 确认不存在；rc 4 = 重试后仍失败；
#   - 单 tag 失败记事件不中断整轮，汇总时决定退出码（下一分钟整轮重跑自愈）。
#
# 已知未移植的主脚本分支（刻意，正确性由「下一分钟整轮重跑 + digest 比对」
# 兜底自愈）：copy exit 2 之后的 dest live verify（#155/#80 教训：防假成功
# 写缓存——本脚本不写缓存，假成功的 tag 会在下一轮 digest 比对中现形并
# 重试）；rc=5 鉴权 / rc=6 限速的立即失败分类（本范围无 docker.io，无配额
# 语义）。因此「语义对齐」不含这两处，改口径时留意。
#
# 与 sync-images.sh 的差异（刻意，主链路零改动）：
#   - 只有一个 dest：job 已按 lane 拆分，没有 dest 串行循环；
#   - 没有 324 tag 的 pre-pass：worker 直接 inspect 自己的 tag，新 tag 在
#     list-tags 之后几秒内就开始复制（SLA 路径尽量薄）；
#   - 双架构并行复制：多架构镜像的子 manifest 各起一个 skopeo 流并行复制
#     （拉取侧每连接 ~6.3MB/s 限速、流数线性扩展——实测 run 47296364196，
#     单流独享也只有 ~6.0，2 流聚合 13、5 流聚合 31.6），再 --all 组装
#     （已存在 blob 跳过，秒级）。dest 会存在固定名 temp tag
#     （_fastsync_arch_N，blob 载体，每轮覆盖不累积）；
#   - LANE_TAG_FILTER / LANE_TAG_EXCLUDE 圈定本 lane 的 tag 范围（来自
#     fast-sync.json；filter 为空时回落 image-sync.json 该 src 的 filter，
#     口径与主链路一致）；
#   - 不走 actions/cache：这两条没有 docker.io dest（缓存对非 docker.io
#     dest 无意义），还省掉 ~1500 run/天的缓存写入对其他 src digest 缓存
#     的 LRU 冲击。

get_creds() {
  local c=""
  case "$1" in
    swr.cn-north-12.*)
      if [ -n "${SWR_NORTH12_USER:-}" ] && [ -n "${SWR_NORTH12_SECRET:-}" ]; then
        c="${SWR_NORTH12_USER}:${SWR_NORTH12_SECRET}"
      fi ;;
    swr.ap-southeast-1.*)
      if [ -n "${SWR_HK_USER:-}" ] && [ -n "${SWR_HK_SECRET:-}" ]; then
        c="${SWR_HK_USER}:${SWR_HK_SECRET}"
      fi ;;
    quay.io/*)
      if [ -n "${QUAY_ASCEND_USER:-}" ] && [ -n "${QUAY_ASCEND_PWD:-}" ]; then
        c="${QUAY_ASCEND_USER}:${QUAY_ASCEND_PWD}"
      fi ;;
  esac
  printf '%s' "$c"
}

# 与 sync-images.sh 的 get_manifest_id 同口径。
# 返回码：0=成功（stdout 为 manifest id）；3=tag 确认不存在；4=重试后仍失败。
manifest_id() {
  local img="$1"; shift
  local raw err msg id attempt=1
  while [ "$attempt" -le 3 ]; do
    err=$(mktemp)
    if raw=$(skopeo --command-timeout 60s inspect --raw "$@" "docker://$img" 2>"$err"); then
      id=$(printf '%s' "$raw" | jq -r 'if .manifests then [.manifests[].digest] | sort | join(",") else .config.digest // empty end' 2>/dev/null || true)
      rm -f "$err"
      if [ -n "$id" ]; then
        LAST_RAW="$raw"   # 调用方可复用原始 manifest（如双架构拆分），省一次 inspect
        printf '%s' "$id"
        return 0
      fi
      msg="manifest 解析后 digest 为空"
    else
      msg=$(tr '\n' ' ' < "$err")
    fi
    rm -f "$err"
    if printf '%s' "$msg" | grep -qiE 'manifest unknown|name unknown'; then
      return 3
    fi
    attempt=$((attempt + 1))
    if [ "$attempt" -le 3 ]; then sleep 3; fi
  done
  echo "::warning title=Inspect failed::3 次重试后放弃 $img: $msg" >&2
  return 4
}

# 单 tag worker：src digest vs dest digest，一致跳过；dest 缺失或不同才 copy。
worker() {
  local tag="$1" s_id="" s_rc=0 d_id="" d_rc=0
  local -a si=() di=() cp_src=() cp_dst=()
  if [ -n "$SRC_CREDS" ]; then
    si=(--creds "$SRC_CREDS"); cp_src=(--src-creds "$SRC_CREDS")
  else
    si=(--no-creds); cp_src=(--src-no-creds)
  fi
  if [ -n "$DEST_CREDS" ]; then
    di=(--creds "$DEST_CREDS"); cp_dst=(--dest-creds "$DEST_CREDS")
  else
    di=(--no-creds); cp_dst=(--dest-no-creds)
  fi

  s_id=$(manifest_id "$SRC:$tag" "${si[@]}") || s_rc=$?
  s_raw="${LAST_RAW:-}"   # manifest_id 成功时留下的原始 manifest，双架构拆分复用
  if [ "$s_rc" -eq 3 ]; then
    printf 'skipped\t%s\n' "$tag" >> "$EVENTS"
    return 0
  fi
  if [ "$s_rc" -ne 0 ]; then
    printf 'src_inspect_failed\t%s\n' "$tag" >> "$EVENTS"
    return 0
  fi

  d_id=$(manifest_id "$DEST:$tag" "${di[@]}") || d_rc=$?
  if [ "$d_rc" -eq 0 ] && [ "$s_id" = "$d_id" ]; then
    printf 'skipped\t%s\n' "$tag" >> "$EVENTS"
    return 0
  fi
  if [ "$d_rc" -ne 0 ] && [ "$d_rc" -ne 3 ]; then
    printf 'dest_inspect_failed\t%s\n' "$tag" >> "$EVENTS"
    return 0
  fi

  # d_rc=3（dest 无此 tag）或 digest 不同（源真变了）→ copy
  echo "Syncing $tag..."

  # 双架构并行复制：实测（run 47296364196）拉取侧是「每连接 ~6.3MB/s」限速
  # （单流独享也只有 ~6.0，流数线性扩展聚合），单流复制 9.18GB 双架构镜像
  # 要 ~24min。源是 manifest list 时改为：子 manifest 各起一个 skopeo 并行
  # 复制到 dest 固定 temp tag（blob 载体），全部完成后 --all 组装真实 tag
  # （已存在 blob 跳过、只重推 manifest/index，秒级；真实 SWR 验证 #194：
  # warm path 子复制/组装均 7s、源端 RX=0）。
  # 真实 tag 的写入是原子的：旧版本/不存在 → 完整正确的多架构 index，不会
  # 出现半成品状态。temp tag（_fastsync_arch_N，固定名、每轮覆盖、不累积）
  # 只作为 blob 载体存在；并发 worker 竞争同名 temp tag 无害——组装按内容
  # 重推 manifest，正确性不依赖 temp tag 的最终指向。
  # 任一子复制失败 → 打印失败子复制日志尾部 → 回退单流 --all（正确性优先）。
  # 子 manifest 数超过 DUALARCH_MAX_SUBS（默认 5，带宽实测线性扩展的边界）
  # 时放弃并行、直接单流：buildx 产物可能带 attestation 子 manifest，数量
  # 不可控，超界场景未实测不冒进。
  RAW="$s_raw"
  if [ -z "$RAW" ]; then
    RAW=$(skopeo --command-timeout 60s --retry-times 3 inspect --raw "${si[@]}" "docker://$SRC:$tag" 2>/dev/null || true)
  fi
  SUBDIGESTS=$(printf '%s' "$RAW" | jq -r 'if .manifests then [.manifests[].digest] | join(" ") else empty end' 2>/dev/null || true)
  SUBN=$(printf '%s\n' "$SUBDIGESTS" | wc -w)
  MAXSUBS="${DUALARCH_MAX_SUBS:-5}"

  if [ "$SUBN" -ge 2 ] && [ "$SUBN" -le "$MAXSUBS" ]; then
    echo "  dual-arch parallel: $SUBN sub-manifests"
    i=0; subjobs=""
    for d in $SUBDIGESTS; do
      i=$((i + 1))
      sublog="/tmp/fs-sub-$$-$i.log"
      skopeo copy --retry-times 3 --retry-delay 5s \
        "${cp_src[@]}" "${cp_dst[@]}" \
        "docker://$SRC@$d" "docker://$DEST:_fastsync_arch_$i" >"$sublog" 2>&1 &
      subjobs="$subjobs $!:$sublog"
    done
    fail=0; failed_logs=""
    for pl in $subjobs; do
      p=${pl%%:*}; lg=${pl#*:}
      if ! wait "$p"; then
        fail=1
        failed_logs="$failed_logs $lg"
      fi
    done
    if [ "$fail" -eq 0 ]; then
      rm -f /tmp/fs-sub-$$-*.log
      if skopeo copy --all \
        --retry-times 3 \
        --retry-delay 5s \
        "${cp_src[@]}" \
        "${cp_dst[@]}" \
        "docker://$SRC:$tag" "docker://$DEST:$tag"; then
        printf 'synced\t%s\n' "$tag" >> "$EVENTS"
        echo "✅ Synced $tag (dual-arch parallel + assemble)"
      else
        printf 'copy_failed\t%s\n' "$tag" >> "$EVENTS"
        echo "❌ Failed $tag (assemble)"
      fi
    else
      echo "  dual-arch partial failure, fallback to single-stream --all"
      for lg in $failed_logs; do
        echo "  --- failed sub-copy $(basename "$lg") tail ---"
        tail -5 "$lg" 2>/dev/null || true
      done
      rm -f /tmp/fs-sub-$$-*.log
      if skopeo copy --all \
        --retry-times 3 \
        --retry-delay 5s \
        "${cp_src[@]}" \
        "${cp_dst[@]}" \
        "docker://$SRC:$tag" "docker://$DEST:$tag"; then
        printf 'synced\t%s\n' "$tag" >> "$EVENTS"
        echo "✅ Synced $tag (fallback single-stream)"
      else
        printf 'copy_failed\t%s\n' "$tag" >> "$EVENTS"
        echo "❌ Failed $tag"
      fi
    fi
  elif skopeo copy --all \
    --retry-times 3 \
    --retry-delay 5s \
    "${cp_src[@]}" \
    "${cp_dst[@]}" \
    "docker://$SRC:$tag" "docker://$DEST:$tag"; then
    printf 'synced\t%s\n' "$tag" >> "$EVENTS"
    echo "✅ Synced $tag"
  else
    printf 'copy_failed\t%s\n' "$tag" >> "$EVENTS"
    echo "❌ Failed $tag"
  fi
}

SRC="$CURRENT_SRC"
DEST="$CURRENT_DEST"
CONFIG=".github/workflows/config/image-sync.json"

# pair 必须存在于 image-sync.json（防 fast-sync.json 与主配置漂移后孤立同步）
if ! jq -e --arg s "$SRC" --arg d "$DEST" 'any(.src == $s and .dest == $d)' "$CONFIG" > /dev/null; then
  echo "::error title=Unknown pair::$SRC → $DEST 不在 $CONFIG 中（fast-sync.json 与 image-sync.json 漂移？）"
  exit 1
fi

# tag 范围：LANE_TAG_FILTER 圈定（空则回落 image-sync.json 中该 (src,dest)
# 条目自己的 filter——pair 已精确锁定，比主脚本「该 src 第一个条目」的口径
# 更贴合本 lane；当前两条 cann 条目均无 filter，两种口径无实际差异），
# LANE_TAG_EXCLUDE 再剔除（rest lane 用；-i 与 jq test($f; "i") 的大小写
# 口径对齐，避免大小写变体 tag 同时进两个 lane 双份同步）
if [ -n "${LANE_TAG_FILTER:-}" ]; then
  TAG_FILTER="$LANE_TAG_FILTER"
else
  TAG_FILTER=$(jq -r --arg src "$SRC" --arg dest "$DEST" \
    'first(.[] | select(.src == $src and .dest == $dest) | .tag_filter // empty)' "$CONFIG")
fi

SRC_CREDS=$(get_creds "$SRC")
DEST_CREDS=$(get_creds "$DEST")
EVENTS=$(mktemp)
export SRC DEST SRC_CREDS DEST_CREDS EVENTS
export -f worker manifest_id

# 列 tag（list-tags 失败必须硬失败：不能把「查不到」当「没有」）
if [ -n "$SRC_CREDS" ]; then
  LT=(--creds "$SRC_CREDS")
else
  LT=(--no-creds)
fi
if ! TAGS_RAW=$(skopeo --command-timeout 60s list-tags --retry-times 3 "${LT[@]}" "docker://$SRC"); then
  echo "::error title=List tags failed::$SRC（本轮失败，下一分钟重试）"
  exit 1
fi
if [ -n "$TAG_FILTER" ]; then
  TAGS=$(printf '%s' "$TAGS_RAW" | jq -r --arg f "$TAG_FILTER" '.Tags[] | select(test($f; "i"))')
else
  TAGS=$(printf '%s' "$TAGS_RAW" | jq -r '.Tags[]')
fi
TAGS=$(printf '%s\n' "$TAGS" | sed '/^$/d' | sort -u)
if [ -n "${LANE_TAG_EXCLUDE:-}" ]; then
  TAGS=$(printf '%s\n' "$TAGS" | grep -Eiv "$LANE_TAG_EXCLUDE" || true)
fi

if [ -z "$TAGS" ]; then
  echo "No tags found for $SRC (filter=${TAG_FILTER:-none})"
  exit 0
fi

TAG_COUNT=$(printf '%s\n' "$TAGS" | wc -l)
echo "Fast sync $SRC → $DEST (lane ${LANE_NAME:-default})：$TAG_COUNT 个 tag（filter=${TAG_FILTER:-无} exclude=${LANE_TAG_EXCLUDE:-无}）"

P="${TAG_PARALLELISM:-8}"
printf '%s\n' "$TAGS" | xargs -P "$P" -n 1 bash -c 'worker "$1"' _ || true

SYNCED=$(awk -F'\t' '$1=="synced"' "$EVENTS" | wc -l)
SKIPPED=$(awk -F'\t' '$1=="skipped"' "$EVENTS" | wc -l)
S_IFAIL=$(awk -F'\t' '$1=="src_inspect_failed"' "$EVENTS" | wc -l)
D_IFAIL=$(awk -F'\t' '$1=="dest_inspect_failed"' "$EVENTS" | wc -l)
FAILED=$(awk -F'\t' '$1=="copy_failed"' "$EVENTS" | wc -l)
echo "Done [$SRC → $DEST]: $SYNCED synced, $SKIPPED skipped, $((S_IFAIL + D_IFAIL)) inspect-failed, $FAILED copy-failed"

if [ "$((FAILED + S_IFAIL + D_IFAIL))" -ne 0 ]; then
  echo "失败明细（最多 20 条）："
  awk -F'\t' '$1!="skipped" && $1!="synced"' "$EVENTS" | head -20 || true
  exit 1
fi
