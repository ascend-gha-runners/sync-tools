#!/usr/bin/env python3
"""Render a PR body for a model-requests/requests.json entry."""

import argparse
import json
import os
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
LIB_DIR = REPO_ROOT / "model-library"

HF_WARNING = (
    "> ⚠️ HuggingFace 下载慢且不稳定（国内网络、匿名限流、镜像跳转都可能导致超时/503/失败，"
    "必要时需重跑 job 续传）；如有等价 ModelScope 版本，优先选 ModelScope。"
)


def load_json(path, default):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except Exception:
        return default


def longest_match(label, mapping):
    keys = [k for k in (mapping or {}) if label == k or label.startswith(k + "-")]
    if not keys:
        return None
    return sorted(keys, key=len, reverse=True)[0]


def resolve_clusters(repo, label):
    runner_map = load_json(LIB_DIR / "runner-map.json", {})
    groups = load_json(LIB_DIR / "groups.json", {})
    clusters = load_json(LIB_DIR / "clusters.json", {})
    by_repo = (runner_map.get("map_by_repo") or {}).get(repo) or {}
    names = []
    via = "none"

    key = longest_match(label, by_repo)
    if key is not None:
        names = by_repo[key]
        via = "runner-map[repo]"
    elif repo and by_repo:
        via = "repo-miss"
    else:
        key = longest_match(label, runner_map.get("map"))
        if key is not None:
            names = runner_map["map"][key]
            via = "runner-map"
        else:
            machine = None
            for pattern, rule_machine in groups.get("label_rules", []):
                if re.search(pattern, label):
                    machine = rule_machine
                    break
            if machine:
                names = by_repo.get(machine) or (groups.get("groups") or {}).get(machine) or []
                via = "groups"

    registered = [n for n in names if (clusters.get(n) or {}).get("runner")]
    return registered, via, clusters


def guess_machine(label, clusters, resolved):
    for token, name in (("800i", "a3-800i"), ("800t", "a3-800t"), ("310p", "310p")):
        if token in label:
            return name
    match = re.search(r"(?:^|-)(a[235])(?:-|$)", label)
    if match:
        return match.group(1)
    for name in resolved:
        machine = (clusters.get(name) or {}).get("machine")
        if machine:
            return machine
    return "未识别（见 model-library/RUNNERS.md）"


def http_json(url, timeout=20):
    headers = {"User-Agent": "sync-tools-render-pr-body"}
    token = os.environ.get("HF_TOKEN")
    if token and "huggingface" in url:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def fetch_size(platform, kind, org, name, revision):
    if platform == "huggingface":
        endpoint = (os.environ.get("HF_ENDPOINT") or "https://huggingface.co").rstrip("/")
        repo_id = urllib.parse.quote(org, safe="") + "/" + urllib.parse.quote(name, safe="")
        query = "blobs=true"
        if revision:
            query += "&revision=" + urllib.parse.quote(revision, safe="")
        try:
            data = http_json(f"{endpoint}/api/models/{repo_id}?{query}")
            sizes = [
                item.get("size")
                for item in data.get("siblings") or []
                if isinstance(item.get("size"), int)
            ]
            return sum(sizes) if sizes else None
        except Exception:
            return None

    if platform == "modelscope":
        api_kind = "datasets" if kind == "数据集" else "models"
        repo_id = urllib.parse.quote(org, safe="") + "/" + urllib.parse.quote(name, safe="")
        try:
            data = http_json(f"https://modelscope.cn/api/v1/{api_kind}/{repo_id}")
            payload = data.get("Data") or {}
            size = payload.get("StorageSize")
            return size if isinstance(size, int) and size > 0 else None
        except Exception:
            return None

    return None


def human_size(num):
    if num is None:
        return "未知"
    value = float(num)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if value < 1024 or unit == "TiB":
            if unit == "B":
                return f"{int(value)} B"
            return f"{value:.2f} {unit}"
        value /= 1024
    return f"{value:.2f} TiB"


def platform_label(platform):
    return {
        "huggingface": "HuggingFace",
        "modelscope": "ModelScope",
    }.get((platform or "").lower(), platform or "未知")


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("requests_json", help="path to model-requests/requests.json")
    parser.add_argument("--index", type=int, default=-1, help="entry index (default: -1, last)")
    parser.add_argument("--offline", action="store_true", help="skip network size lookups")
    args = parser.parse_args()

    requests = json.loads(Path(args.requests_json).read_text(encoding="utf-8"))
    if not isinstance(requests, list) or not requests:
        raise SystemExit("requests.json must be a non-empty JSON array")
    try:
        entry = requests[args.index]
    except IndexError:
        raise SystemExit(f"index {args.index} out of range (len={len(requests)})")

    repo = entry.get("repo") or ""
    label = entry.get("runner_label") or ""
    resolved, via, clusters = resolve_clusters(repo, label)
    if entry.get("clusters"):
        resolved = list(entry["clusters"])
        via = "request.clusters"
    machine = guess_machine(label, clusters, resolved)

    rows = []
    total = 0
    unknown = 0
    source_counts = {}
    for kind, items, name_key in (
        ("模型", entry.get("models") or [], "model_name"),
        ("数据集", entry.get("datasets") or [], "dataset_name"),
    ):
        for item in items:
            platform = (item.get("platform") or "").lower()
            org = item.get("organization") or ""
            name = item.get(name_key) or ""
            revision = item.get("revision") or ""
            size = None if args.offline else fetch_size(platform, kind, org, name, revision)
            if size is None:
                unknown += 1
            else:
                total += size
            display = platform_label(platform)
            source_counts[display] = source_counts.get(display, 0) + 1
            rows.append((kind, f"{org}/{name}", display, human_size(size), revision))

    sources = " / ".join(f"{k} ×{v}" for k, v in source_counts.items()) or "无"
    cluster_text = ", ".join(resolved) if resolved else "未解析（请核对 runner_label 或显式填 clusters）"

    lines = [
        "## 模型下载请求",
        "",
        f"- **项目**：`{repo}`",
        f"- **runner 标签**：`{label}`",
        f"- **机型 / 落盘集群**：{machine} / {cluster_text}（路由来源：{via}）",
        f"- **下载来源**：{sources}",
        f"- **总大小**：约 {human_size(total if total else None)}"
        + (f"（{unknown} 项大小未知，需人工补齐）" if unknown else ""),
        f"- **条目数**：{len(entry.get('models') or [])} 个模型 / {len(entry.get('datasets') or [])} 个数据集",
        "",
        "### 模型清单",
        "",
        "| # | 名称 | 类型 | 来源 | 大小 |",
        "|---|---|---|---|---|",
    ]
    for idx, (kind, full_name, display, size_text, revision) in enumerate(rows, 1):
        name_cell = f"`{full_name}`" + (f" @ `{revision}`" if revision else "")
        lines.append(f"| {idx} | {name_cell} | {kind} | {display} | {size_text} |")
    lines.extend(["", HF_WARNING, ""])
    sys.stdout.write("\n".join(lines))


if __name__ == "__main__":
    main()
