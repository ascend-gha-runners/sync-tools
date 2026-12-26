#!/usr/bin/env bash
# sync-tools 指标导出与推送（backlog#3626 业务-03）。
#
# 指标契约（labels 仅固定枚举 workflow，低基数；Pushgateway group job=ci_sync_tools）：
#   ci_sync_tools_pending_jobs
#       gauge，本仓库所有未完成 workflow run 中处于 queued/waiting/requested/pending
#       的 job 数（尚未开始执行的排队 job；in_progress job 不计）。
#       兜底：run 本身仍处于 queued/waiting/requested/pending 且一个 job 都未生成
#       （典型是 concurrency 排队中的 run），计 1 个 pending。
#   ci_sync_tools_last_success_timestamp_seconds{workflow="<file>.yml"}
#       gauge，各受跟踪同步 workflow 最近一次成功 run 的完成时间（updated_at，Unix 秒）。
#       受跟踪 workflow 固定为：
#         sync-images.yml, sync-hk-fast.yml, sync-models-datasets.yml,
#         model-library.yml, sync-readmes.yml
#       该 workflow 从未成功过时不输出该 series（不伪造 0），stderr 打 WARN。
#
# 数据源：GitHub Actions REST API（GITHUB_TOKEN / GH_TOKEN，需要 actions: read）。
#   - 取不到数据（API 非 200/超时/非 JSON）一律 exit 1，不推送陈旧/伪造值；
#   - 推送失败（非 2xx，重试 3 次仍失败）exit 1；
#   - PUSHGATEWAY_URL 未配置（GitHub secrets 尚未落地）时仅把指标文本打到 stdout 并
#     ::warning，exit 0，避免 PR 合入后 workflow 立即变红；配置 secrets 后自动生效。
#
# 使用：
#   GH_TOKEN=... GITHUB_REPOSITORY=ascend-gha-runners/sync-tools \
#   PUSHGATEWAY_URL=... [PUSHGATEWAY_USER=... PUSHGATEWAY_PASSWORD=...] \
#     bash .github/scripts/push-sync-tools-metrics.sh
#   本地演练可用 GITHUB_API_URL 指向 mock API（默认 https://api.github.com）。

set -euo pipefail

REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
GH_TOKEN="${GH_TOKEN:?GH_TOKEN is required}"
API_BASE="${GITHUB_API_URL:-https://api.github.com}"
API_BASE="${API_BASE%/}"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

SYNC_WORKFLOWS=(
  sync-images.yml
  sync-hk-fast.yml
  sync-models-datasets.yml
  model-library.yml
  sync-readmes.yml
)
ACTIVE_STATUSES=(queued in_progress waiting requested pending)
PENDING_JOB_STATUSES='["queued","waiting","requested","pending"]'

gh_get() {
  local url="$1" out="$2" code
  code="$(curl -sS -o "$out" -w '%{http_code}' \
    --connect-timeout 10 -m 30 --retry 3 --retry-delay 2 \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "User-Agent: sync-tools-metrics" \
    "$url")" || code=000
  if [ "$code" != "200" ]; then
    echo "ERROR: GitHub API GET ${url} http=${code}" >&2
    if [ -s "$out" ]; then
      head -c 500 "$out" >&2
      echo >&2
    fi
    return 1
  fi
  if ! jq -e . "$out" >/dev/null 2>&1; then
    echo "ERROR: GitHub API GET ${url} returned invalid JSON" >&2
    return 1
  fi
}

# 1) 汇总未完成 run（按状态分页；同一 run 可能命中多个 status 查询，按 id 去重）。
: > "$WORKDIR/runs.ndjson"
for st in "${ACTIVE_STATUSES[@]}"; do
  page=1
  while [ "$page" -le 10 ]; do
    out="$WORKDIR/runs-${st}-${page}.json"
    gh_get "${API_BASE}/repos/${REPO}/actions/runs?status=${st}&per_page=100&page=${page}" "$out" || exit 1
    jq -c '.workflow_runs[]? | {id: .id, status: .status}' "$out" >> "$WORKDIR/runs.ndjson"
    count="$(jq '.workflow_runs | length' "$out")"
    if [ "$count" -lt 100 ]; then
      break
    fi
    if [ "$page" -eq 10 ]; then
      echo "WARN: runs status=${st} 超过 1000 条，已截断" >&2
    fi
    page=$((page + 1))
  done
done
jq -s 'unique_by(.id)' "$WORKDIR/runs.ndjson" > "$WORKDIR/active-runs.json"

# 2) 统计 pending jobs。
PENDING_TOTAL=0
while IFS= read -r run; do
  [ -n "$run" ] || continue
  RUN_ID="$(jq -r '.id' <<<"$run")"
  RUN_STATUS="$(jq -r '.status' <<<"$run")"
  run_pending=0
  run_jobs_total=0
  page=1
  while [ "$page" -le 10 ]; do
    out="$WORKDIR/jobs-${RUN_ID}-${page}.json"
    gh_get "${API_BASE}/repos/${REPO}/actions/runs/${RUN_ID}/jobs?per_page=100&page=${page}" "$out" || exit 1
    n="$(jq '.jobs | length' "$out")"
    p="$(jq --argjson pending "$PENDING_JOB_STATUSES" \
      '[.jobs[]? | select(.status as $s | $pending | index($s))] | length' "$out")"
    run_pending=$((run_pending + p))
    run_jobs_total=$((run_jobs_total + n))
    if [ "$n" -lt 100 ]; then
      break
    fi
    if [ "$page" -eq 10 ]; then
      echo "WARN: run ${RUN_ID} jobs 超过 1000 条，已截断" >&2
    fi
    page=$((page + 1))
  done
  case "$RUN_STATUS" in
    queued|waiting|requested|pending)
      if [ "$run_jobs_total" -eq 0 ]; then
        run_pending=$((run_pending + 1))
      fi
      ;;
  esac
  PENDING_TOTAL=$((PENDING_TOTAL + run_pending))
done < <(jq -c '.[]' "$WORKDIR/active-runs.json")

# 3) 各受跟踪 workflow 最近一次成功 run 的完成时间。
METRICS_FILE="$WORKDIR/metrics.prom"
{
  echo "# HELP ci_sync_tools_pending_jobs Number of queued/pending (not yet started) GitHub Actions jobs in sync-tools."
  echo "# TYPE ci_sync_tools_pending_jobs gauge"
  echo "ci_sync_tools_pending_jobs ${PENDING_TOTAL}"
  echo "# HELP ci_sync_tools_last_success_timestamp_seconds Unix timestamp of the last successful run of each tracked sync workflow."
  echo "# TYPE ci_sync_tools_last_success_timestamp_seconds gauge"
  for wf in "${SYNC_WORKFLOWS[@]}"; do
    out="$WORKDIR/wf-${wf}.json"
    gh_get "${API_BASE}/repos/${REPO}/actions/workflows/${wf}/runs?status=success&per_page=1" "$out" || exit 1
    ts="$(jq -r '.workflow_runs[0].updated_at // empty' "$out")"
    if [ -z "$ts" ]; then
      echo "WARN: workflow ${wf} 无成功 run，跳过其 last_success series" >&2
      continue
    fi
    epoch="$(date -u -d "$ts" +%s)"
    echo "ci_sync_tools_last_success_timestamp_seconds{workflow=\"${wf}\"} ${epoch}"
  done
} > "$METRICS_FILE"

# 4) 推送 Pushgateway（group job=ci_sync_tools，PUT 全量替换）。
if [ -z "${PUSHGATEWAY_URL:-}" ]; then
  echo "::warning title=sync-tools metrics::PUSHGATEWAY_URL secret not configured; metrics not pushed"
  cat "$METRICS_FILE"
  exit 0
fi

PUSH_URL="${PUSHGATEWAY_URL%/}/metrics/job/ci_sync_tools"
AUTH_ARGS=()
if [ -n "${PUSHGATEWAY_USER:-}" ]; then
  AUTH_ARGS=(-u "${PUSHGATEWAY_USER}:${PUSHGATEWAY_PASSWORD:-}")
fi
PUSH_OK=0
for i in 1 2 3; do
  code="$(curl -sS -o "$WORKDIR/push.out" -w '%{http_code}' -X PUT \
    --connect-timeout 5 -m 15 --retry 3 --retry-delay 2 --retry-all-errors \
    "${AUTH_ARGS[@]}" \
    -H "Content-Type: text/plain; version=0.0.4; charset=utf-8" \
    --data-binary @"$METRICS_FILE" "$PUSH_URL")" || code=000
  if [ "$code" -ge 200 ] && [ "$code" -lt 300 ]; then
    PUSH_OK=1
    break
  fi
  echo "push attempt ${i} failed http=${code}" >&2
  sleep 5
done
if [ "$PUSH_OK" != 1 ]; then
  echo "ERROR: push to pushgateway failed (${PUSH_URL})" >&2
  exit 1
fi
echo "pushed sync-tools metrics to ${PUSH_URL}"
