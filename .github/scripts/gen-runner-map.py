#!/usr/bin/env python3
"""Generate model-library/runner-map.json — purely from ascend-ci-deployment code:

  1. runner chart values.yaml  -> nodeSelector liqo.io/remote-cluster-id=X (硬落点)
     or hostname=X (钉节点)
  2. karmada  manifests/arc-fedsched/prod-cp-*/propagation-policies.yaml clusterNames
     (a2 / a3-800i / a3-800t / a3-n / a5 五组成员)
  3. argocd Application destinations (chart 部署的 host 集群，无 selector 时落本地)
     argocd app 的 helm.releaseName 与 chart 目录名（带 -<host集群> 后缀）是两个 key，
     用 ALIAS 打通：releaseName 形式的 label 优先继承目录名形式的 nodeSelector 硬落点，
     避免 liqo 卸载部署被误记成 host 集群（二维匹配：每 (repo,label) 独立解析，
     全局 map 仅作跨 repo 并集兜底）
  4. cluster_disks 读 model-library/clusters.json 的 node_cache
   5. agent-stack-k8s (Buildkite) charts：queue 名作为路由键（业务请求的
      runner_label 即队列名），落点 = argocd dest + liqo NamespaceOffloading
      providers，不做 karmada 机型推断（Buildkite 池不经 ARC/karmada）
Output runner-map.json:
  map:            label -> [clusters]                (全局并集)
  map_by_repo:    repo -> {label -> [clusters]}
  cluster_disks:  cluster -> {alias, export, write}  (业务可读：盘在哪、谁能写)
"""
import yaml, glob, os, re, json, collections, argparse

ap = argparse.ArgumentParser(); ap.add_argument("--acd", default=".")
a = ap.parse_args(); ACD = a.acd

CN = {"aiframework": "aiframe", "mind-third-ci": "mind3", "openmerlin-guiyang-004": "gy004",
      "openmerlin-guiyang-005": "gy005", "openmerlin-guiyang-001": "gy001", "gy-001": "gy001",
      "gy-004": "gy004", "gy-005": "gy005", "ascend-hk-001": "hk001", "cn12-001": "cn12-001",
      "wlcb-001": "wlcb001", "wlcb-002": "wlcb002",
      "ascend-infra-wlcb-cluster-002": "wlcb002", "sz-lab": "szlab", "gluster": None,
      "sh-001": "sh001", "sh-002": "sh002"}
def norm(c): return CN.get(c, c)
PLACEMENT = {  # karmada 组 -> 成员（去掉 karc 控制面），来源 prod-cp-*/propagation-policies.yaml
}
for f in glob.glob(f"{ACD}/manifests/arc-fedsched/prod-cp-*/propagation-policies.yaml"):
    grp = os.path.basename(os.path.dirname(f)).replace("prod-cp-", "")
    txt = open(f).read()
    members = set()
    for m in re.finditer(r"clusterNames:\s*\n((?:\s+-\s+\S+\n)+)", txt):
        for line in m.group(1).splitlines():
            c = line.strip("- ").strip()
            if c and c != "karc":
                members.add(c)
    PLACEMENT[grp] = sorted({norm(m) for m in members if norm(m)})


# ---- 1a: 910B3 档位可用集群（来自 federation-*.yaml；缺省继承顶层 members）----
FED910B3 = set()
for f in sorted(glob.glob(f"{ACD}/manifests/arc-fedsched/prod-host/federation-*.yaml")):
    try: d = yaml.safe_load(open(f, encoding="utf-8")) or {}
    except Exception: continue
    top = d.get("members") or []
    for ss in (d.get("scaleSets") or []):
        chips = (ss.get("nodeSelector") or {}).get("node.kubernetes.io/npu.chip.name")
        clist = [chips] if isinstance(chips, str) else (chips or [])
        if clist != ["910B3"]: continue
        raw = ss.get("members") if "members" in ss else top
        for m in raw:
            name = m.get("name") if isinstance(m, dict) else m
            c = norm(str(name or ""))
            if c and c != "karc": FED910B3.add(c)


# ---- 1: chart selectors + registered runner labels ----
SEL = {}     # (repo, chart 目录名) -> 硬落点 clusters（nodeSelector）
DIRSET = collections.defaultdict(set)           # repo -> {chart 目录名}
LBLDIR = collections.defaultdict(set)           # (repo, scaleSetLabel / Buildkite queue) -> {chart 目录名}
QKEYS = set()                                   # (repo, key)：agent-stack-k8s（Buildkite）chart，
                                                #   落点只走证据链（dest+queue / liqo 卸载），不做 karmada 推断
RV = collections.defaultdict(set)               # (repo, label) -> 集群：argocd/runner-values 参数化 runner
ORG_POOL = {
    # org 级 0 卡下载池（在集群内手工/既有部署，未进 per-repo chart）。这些标签
    # 注册在 ascend-gha-runners org 上，所有仓库都可用；sync-tools 是模型下载的
    # 消费方，显式挂到它的二维表里（lib-resolve 对已知 repo 不做跨仓库回落）。
    "linux-aarch64-a5-0-wlcb002": ["wlcb002"],
    "linux-amd64-a5-0-sh002": ["sh002"],
    "linux-amd64-a5-0-sh002-sglang": ["sh002-sglang"],
}
for f in sorted(glob.glob(f"{ACD}/projects/*/*/linux-*/values.yaml") + glob.glob(f"{ACD}/other/*/*/linux-*/values.yaml")):
    rel = os.path.relpath(f, ACD).split("/")
    repo, lbl = "/".join(rel[1:3]), rel[3]
    DIRSET[repo].add(lbl)
    try: v = yaml.safe_load(open(f))
    except Exception: continue
    found = []
    def deep(x):
        if isinstance(x, dict):
            ns = x.get("nodeSelector")
            if isinstance(ns, dict):
                for k, val in ns.items():
                    if "remote-cluster-id" in k: found.append(norm(str(val)))
                    elif "hostname" in k: found.append(f"host:{val}")
            for y in x.values(): deep(y)
        elif isinstance(x, list):
            for y in x: deep(y)
    deep(v)
    if found:
        SEL[(repo, lbl)] = [x for x in dict.fromkeys(found) if x]
    # 二维锚点：chart 实际注册的 runner 标签（runs-on 用的就是它），
    # 而非 releaseName/目录名；同一标签多 chart 时并集
    sset = (v or {}).get("gha-runner-scale-set") or {}
    for lab in sset.get("scaleSetLabels") or []:
        if isinstance(lab, str) and lab.startswith("linux-"):
            LBLDIR[(repo, lab)].add(lbl)
    # agent-stack-k8s（Buildkite）chart：queue 名即业务侧的路由键（相当于 runs-on），
    # 与 chart 目录名互为锚点；这类 chart 没有 scaleSetLabels，落点 = argocd dest
    # 集群 + liqo namespace 卸载 providers，不做 karmada 组成员推断。
    ak = (v or {}).get("agent-stack-k8s") or {}
    queue = (ak.get("config") or {}).get("queue") or ""
    if queue:
        LBLDIR[(repo, queue)].add(lbl)
        QKEYS.add((repo, queue))
        QKEYS.add((repo, lbl))

# ---- 1b: 参数化 runner（arc-prod-runners appset + repo-chart） ----
# argocd/runner-values/<clusterLabel>--<org>--<repo>.yaml 只写仓库个性化字段；
#   labelPrefix + tiers       -> scaleSetLabels <labelPrefix>-<tier>
#   sharedLabelPrefix + tiers -> 共享业务标签 <sharedLabelPrefix>-<tier>（可跨集群）
#   clusterLabel              -> 集群定位标签
# 与 chart 扫描结果取并集：同一标签可能同时落在多个集群（如 nv-action 的
# sharedLabelPrefix=linux-aarch64-a5 在 sh001 与 wlcb002 都接单，下载两侧都要有）。
for f in sorted(glob.glob(f"{ACD}/argocd/runner-values/*.yaml")):
    try: d = yaml.safe_load(open(f)) or {}
    except Exception: continue
    org, repo_name = str(d.get("org") or ""), str(d.get("repo") or "")
    cl = norm(str(d.get("clusterLabel") or d.get("cluster") or ""))
    if not org or not repo_name or not cl: continue
    repo = f"{org}/{repo_name}"
    labels = {str(d["clusterLabel"])} if d.get("clusterLabel") else set()
    prefix, shared = d.get("labelPrefix") or "", d.get("sharedLabelPrefix") or ""
    # repo-chart 还会给每个 tier 追加 extraLabelPrefixes-<tier>，并全局追加
    # extraLabels / tierExtraLabels（如 0 卡的 linux-a5-0、迁移期 linux-a5-wlcb-*）。
    # 漏解析这些字段会让已部署的 scaleSetLabels 在二维表里变成 repo-miss。
    extra_prefixes = [str(p) for p in (d.get("extraLabelPrefixes") or []) if p]
    for tier, tval in (d.get("tiers") or {}).items():
        if prefix: labels.add(f"{prefix}-{tier}")
        if shared: labels.add(f"{shared}-{tier}")
        for extra_prefix in extra_prefixes:
            labels.add(f"{extra_prefix}-{tier}")
        # sh-002 等迁移到 runner-values 的集群在 tier 里显式写 scaleSetLabels
        # （如 linux-amd64-a5-4 / sh-002），实际注册标签以该字段为准。
        for lab in ((tval or {}).get("scaleSetLabels") or []):
            if isinstance(lab, str) and lab.startswith("linux-"):
                labels.add(lab)
    for lab in (d.get("extraLabels") or []):
        if isinstance(lab, str) and lab.startswith("linux-"):
            labels.add(lab)
    for extra in (d.get("tierExtraLabels") or {}).values():
        for lab in (extra or []):
            if isinstance(lab, str) and lab.startswith("linux-"):
                labels.add(lab)
    for lab in labels:
        RV[(repo, lab)].add(cl)

# ---- 2: fed groups by label pattern ----
def fed_clusters(lbl):
    l = lbl.lower()
    if "800i" in l: g = "a3-800i"
    elif "800t" in l: g = "a3-800t"
    elif re.search(r"-a5\b|-a5-|-a5$", l): g = "a5"
    elif re.search(r"a2b|910b|-a2|-cpu", l): g = "a2"
    elif re.search(r"a3-n|ascend-910c", l): g = "a3-n"
    elif "a3" in l: g = "a3-800i"
    else: return []
    return PLACEMENT.get(g, [])

# ---- 2b: liqo namespace 卸载（consumer ns -> provider 集群），Buildkite 池的
# job pod 经 NamespaceOffloading 溢出到 provider，落点盘要算上 provider ----
OFFLOAD = collections.defaultdict(set)
for f in glob.glob(f"{ACD}/manifests/liqo/consumer-*/**/namespace-offloading.yaml", recursive=True):
    rel = os.path.relpath(f, ACD).split(os.sep)
    if len(rel) < 5 or not rel[2].startswith("consumer-"): continue
    cons = norm(rel[2][len("consumer-"):])
    try: doc = yaml.safe_load(open(f))
    except Exception: continue
    for d in (doc if isinstance(doc, list) else [doc]):
        if not isinstance(d, dict) or d.get("kind") != "NamespaceOffloading": continue
        ns = (d.get("metadata") or {}).get("namespace") or rel[3]
        spec = d.get("spec") or {}
        for t in ((spec.get("clusterSelector") or {}).get("nodeSelectorTerms") or []):
            for m in (t.get("matchExpressions") or []):
                if "remote-cluster-id" in (m.get("key") or ""):
                    for v in (m.get("values") or []):
                        if norm(str(v)): OFFLOAD[(cons, ns)].add(norm(str(v)))

# ---- 3: argocd hosts per (repo,label) ----
HOSTS = collections.defaultdict(set)
APPNS = collections.defaultdict(set)  # (repo, releaseName/目录名) -> {(dest 集群, dest ns)}
ALIAS = {}  # (repo, releaseName) -> chart 目录名（两者不同时才有）
DEST = {"ascend-cn12-001-cluster": "cn12-001", "ascend-hk-001-cluster": "hk001",
        "openmerlin-guiyang-003-cluster": "gy003", "openmerlin-guiyang-004-cluster": "gy004",
        "openmerlin-guiyang-005-cluster": "gy005", "ascend-aiframework": "aiframe",
        "ascend-mind-third-ci": "mind3", "ascend-infra-guiyang-cluster-001": "gy001",
        "ascend-infra-wlcb-cluster-001": "wlcb001",
        "ascend-infra-wlcb-cluster-002": "wlcb002",
        "openmerlin-sh-001-cluster": "sh001", "openmerlin-sh-002-cluster": "sh002"}
for app in glob.glob(f"{ACD}/argocd/clusters/*/*.yaml"):
    for d in (yaml.safe_load_all(open(app)) or []):
        if not isinstance(d, dict) or d.get("kind") != "Application": continue
        sp = d.get("spec", {})
        dst = norm(DEST.get((sp.get("destination") or {}).get("name", ""), ""))
        if not dst: continue
        srcs = ([sp.get("source")] if sp.get("source") else []) + (sp.get("sources") or [])
        for src in srcs:
            path = (src or {}).get("path") or ""
            p = path.split("/")
            if len(p) < 4 or p[0] not in ("projects", "other"): continue  # path 本身是相对路径
            lbl = (src.get("helm") or {}).get("releaseName") or os.path.basename(path)
            if lbl.startswith("linux-"):
                repo = "/".join(p[1:3])
                ns = (sp.get("destination") or {}).get("namespace") or ""
                HOSTS[(repo, lbl)].add(dst)
                APPNS[(repo, lbl)].add((dst, ns))
                dir_lbl = os.path.basename(path.rstrip("/"))
                if dir_lbl.startswith("linux-"):
                    HOSTS[(repo, dir_lbl)].add(dst)
                    APPNS[(repo, dir_lbl)].add((dst, ns))
                    if dir_lbl != lbl:
                        # 同一部署的 releaseName 与目录名别名，供无 scaleSetLabels 时打通
                        ALIAS.setdefault((repo, lbl), dir_lbl)

# ---- 4: cluster disk table ----
# sh-002 单集群多共享盘：NFS 179.130.11.2 按仓库/namespace 分目录导出。
# Ascend/sglang 与 sgl-project/sglang 的 A5 runner 实际 /root/.cache 为
# ascend-ci-share-sglang，与 org 0 卡下载池默认 vllm-ascend-share-pvc-test 不同盘；
# 路由到专用盘键 sh002-sglang（下载池 linux-amd64-a5-0-sh002-sglang 挂同一 export）。
SH002_DISK_OVERRIDES = {
    "ascend/sglang": "sh002-sglang",
    "sgl-project/sglang": "sh002-sglang",
}
CLUSTER_FIX = {"ascend-cn12-001-cluster": "cn12-001", "openmerlin-guiyang-003-cluster": "gy003",
               "openmerlin-guiyang-004-cluster": "gy004", "openmerlin-guiyang-005-cluster": "gy005",
               "ascend-mind-third-ci": "mind3", "aiframework": "aiframe",
               "ascend-infra-wlcb-cluster-001": "wlcb001", "ascend-hk-001-cluster": "hk001",
               "ascend-infra-guiyang-cluster-001": "gy001"}
# disk table lives in model-library/clusters.json -> node_cache (single source)
disk = {c: v["node_cache"] for c, v in json.load(open(os.path.join(
    os.path.dirname(__file__), "..", "..", "model-library", "clusters.json"))).items()
    if v.get("node_cache")}

# ---- assemble ----
def landing(r, lbl):
    """二维定位：(repo,label) -> {目录名 / releaseName 别名 / scaleSetLabels 反查}
    锚定的 chart 集合；返回 (liqo 硬落点, 是否 hostname 钉节点, 相关 host 集群,
    runner-values 声明的集群)"""
    dirs = set()
    if lbl in DIRSET.get(r, set()): dirs.add(lbl)
    if ALIAS.get((r, lbl)): dirs.add(ALIAS[(r, lbl)])
    dirs |= LBLDIR.get((r, lbl), set())
    sel, pinned = [], False
    for d in sorted(dirs):
        for c in SEL.get((r, d), []):
            if c.startswith("host:"): pinned = True
            else: sel.append(c)
    hosts = set(HOSTS.get((r, lbl), ()))
    for d in dirs: hosts |= HOSTS.get((r, d), set())
    rv = sorted(RV.get((r, lbl), ()))
    return list(dict.fromkeys(sel)), pinned, hosts, rv

repos = {r for r, _ in HOSTS} | {r for r, _ in SEL} | {r for r, _ in LBLDIR} | {r for r, _ in RV}
map_by_repo, gmap = {}, collections.defaultdict(set)
for repo in sorted(repos):
    labels = {}
    keys = ({l for (r, l) in HOSTS if r == repo}
            | {l for (r, l) in SEL if r == repo}
            | {l for (r, l) in LBLDIR if r == repo}
            | {l for (r, l) in RV if r == repo})
    for lbl in sorted(keys):
        sel, pinned, hosts, rv = landing(repo, lbl)
        if (repo, lbl) in QKEYS:
            # Buildkite 池（agent-stack-k8s）：queue/目录名 → 落点 = argocd dest
            # ∪ liqo namespace 卸载 providers。Buildkite 不经过 ARC/karmada，
            # 机型名联邦推断一律不适用（教训同 PR#145：多路由=多下一份白占盘）。
            provs = set(hosts)
            dirs = set(LBLDIR.get((repo, lbl), set()))
            if ALIAS.get((repo, lbl)): dirs.add(ALIAS[(repo, lbl)])
            for d in dirs | {lbl}:
                for (c, n) in APPNS.get((repo, d), ()):
                    provs |= OFFLOAD.get((c, n), set())
            cl = sel or sorted(provs)
        elif sel:
            # chart nodeSelector 硬落点（liqo 跨集群卸载）优先级最高；
            # 不再误并入 host∪karmada（教训：vllm-ascend 800t-* 托管 cn12、
            # 实际落点 gy005，旧逻辑给 cn12-001/gy004 各多下一份模型，见 PR#145）
            cl = sel
        elif pinned:
            cl = sorted(hosts)          # hostname 钉节点 -> 落 host 集群
        elif rv:
            # 仓库级 runner-values 显式声明：以声明的集群为准，不再按标签里的
            # 机型名做 karmada 联邦推断（否则 -a5-wlcb002-* 会被误并进整个 a5 联邦）
            cl = sorted(set(hosts) | set(rv))
        else:
            base = sorted(hosts)
            grp = "a3-800i" if "800i" in lbl else "a3-800t" if "800t" in lbl \
                  else "a2" if re.search(r"a2b|910b|-a2", lbl) else \
                  "a5" if re.search(r"-a5\b|-a5-|-a5$", lbl) else None
            if "fed" in lbl and grp:
                cl = fed_clusters(lbl) or base
            elif grp and base and grp != "a5":
                # karmada 组成员并入 host（800i: cn12+ aiframe+mind3；a2: hk001+gy001+wlcb001）
                cl = sorted(set(base) | {c for c in fed_clusters(lbl) if c})
            elif grp and not base:
                # 无 host 证据 = chart 部署在 karmada CP（或 fed 别名的裸标签）-> 组落点
                cl = fed_clusters(lbl)
            else:
                cl = base   # a5 分池（sh001/sh002 各挂各的），有 host 时不隐式跨联邦
        if rv:
            # runner-values 是仓库级显式声明：与 chart 证据取并集（共享标签可能
            # 同时注册在 sh001 与 wlcb002，两个集群都要有缓存）
            cl = sorted(set(cl) | set(rv))
        if lbl.startswith("linux-") and "-a2b3" in lbl.lower() and not sel and not pinned and FED910B3:
            # gy-001 无 910B3，a2b3 档位不得落到无 910B3 的 a2 成员
            cl = [c for c in cl if c not in PLACEMENT.get("a2", []) or c in FED910B3]
        if repo.lower() in SH002_DISK_OVERRIDES:
            alt = SH002_DISK_OVERRIDES[repo.lower()]
            cl = [alt if c == "sh002" else c for c in cl]
        if not cl: continue
        labels[lbl] = sorted(set(cl))
        for c in cl: gmap[lbl].add(c)
    if labels: map_by_repo[repo] = labels

# org 级 0 卡下载池（不在 per-repo chart 里）：挂到模型下载消费方 sync-tools 的
# 二维表，避免 lib-resolve 因 repo 命中但 label 缺失而 repo-miss。
for lab, cls in ORG_POOL.items():
    map_by_repo.setdefault("ascend-gha-runners/sync-tools", {})[lab] = sorted(cls)
    for c in cls: gmap[lab].add(c)
map_by_repo = {k: dict(sorted(map_by_repo[k].items())) for k in sorted(map_by_repo)}

out = {"_generated_by": "gen-runner-map.py (chart nodeSelector + karmada placement + argocd dest + runner-values + agent-stack-k8s buildkite queues + liqo offload + org pools)",
       "map": {k: sorted(v) for k, v in sorted(gmap.items())},
       "map_by_repo": map_by_repo,
       "cluster_disks": {c: disk[c] for c in sorted(disk)}}
print(json.dumps(out, ensure_ascii=False, indent=1))
