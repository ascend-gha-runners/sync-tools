# 业务对照表：runner 标签 → 集群 → 共享盘

由 `.github/scripts/gen-runner-map.py` 从 ascend-ci-deployment 生成，证据链：**chart 注册的 scaleSetLabels 标签**（二维 key：repo×label，chart 目录名/releaseName 作别名打通）> **`argocd/runner-values` 参数化 runner（labelPrefix/sharedLabelPrefix × tiers）** > **chart nodeSelector 硬落点** > **karmada propagation 组成员** > **argocd dest**；**Buildkite 池（agent-stack-k8s chart）例外**：以 `config.queue` 为路由键，落点 = argocd dest ∪ liqo NamespaceOffloading providers，不做 karmada 推断。org 级 0 卡下载池（如 wlcb002 a5-0、sh002-sglang）在脚本 `ORG_POOL`/集群注册表里登记。盘位在 `model-library/clusters.json` 的 node_cache。业务只需要看这张表 + 各集群台账 `<cluster>.json`。

## 集群盘位

| 集群 | 节点 cache 别名/claim | 真实 export | 写入口 |
|--|--|--|--|
| aiframe | `vllm-ascend-az5` | `c461cb6e:/` | hb3-ecs 113.46.1.251:/opt/vllm-ci |
| cn12-001 | `vllm-ascend-az5` | `37cbefa6:/ascend-ci-share` | cn12-ecs 113.46.27.144:/mnt/sfs_turbo |
| gy003 | `ascend-ci-share-nv-action-vllm-benchmarks` | `b46afb97:/ascend-ci-share-nv-action-vllm-benchmarks` | （无同步机，集群内CPU下载池；⚠️ 同 share b46afb97 有兄弟 export `ascend-ci-share-vllm-ascend-ci-dev-vllm-ascend`，认盘以 /proc/mounts 为准） |
| gy004 | `ascend-ci-share` | `1b51fb58:/ascend-ci-share-pkking-sglang` | guiyang-ecs 101.245.82.28:/mnt/sfs_turbo2 |
| gy005 | `vllm-ascend-az5` | `b46afb97:/ascend-ci-share-nv-action-vllm-benchmarks` | guiyang-ecs 101.245.82.28:/mnt/sfs_turbo |
| hk001 | `pvc:ascend-ci-share-nv-action-vllm-benchmarks` | `24dd126e:/ascend-ci-share-nv-action-vllm-benchmarks` | hk-ecs 159.138.152.35:/opt/vllm-ci |
| mind3 | `vllm-ascend-az5` | `cc8060b8:/` | mind3-ecs 113.46.31.157:/mnt/sfs_turbo |
| gy001 | `ascend-gha-runners-gy001-nvbench` | `b9bf4a57:/ascend-ci-share-nv-action-vllm-benchmarks` | （无同步机，集群内CPU下载池） |
| wlcb001 | `pvc:vllm-ascend-hk-001` | `fef36441:/ascend-ci-share-nv-action-vllm-benchmarks` | （无同步机，集群内CPU下载池） |
| wlcb002 | `hostPath:/mnt/weight` | NFS export `/Weight`（280T；4 台 950DT worker 全共享，前端 IP 按节点不同 .1/.7/.8） | （无同步机，集群内 0 卡下载池） |
| sh001 | `hostPath:/mnt/weight` | suzblue.server:/weight（210T NFS，全集群共享） | （无同步机，集群内CPU下载池） |
| sh002 | `pvc:vllm-ascend-share-pvc-test` | `179.130.11.2:/mnt/docker/home/share/ascend-ci-share-vllm-ascend-test`（vllm-ascend/config-sh-002 静态 PV） | （无同步机，集群内CPU下载池） |
| sh002-sglang | `pvc:ascend-sglang-share-pvc-sync` | `179.130.11.2:/mnt/docker/home/share/ascend-ci-share-sglang`（与 Ascend/sglang、sgl-project/sglang A5 runner 同盘） | （无同步机，集群内 0 卡下载池 `linux-amd64-a5-0-sh002-sglang`） |

## 无同步机集群：集群内 0 卡下载池（aX-0，不占卡）

gy001/wlcb001/wlcb002/gy003/sh001/sh002/sh002-sglang 没有同步 ECS，路由到这些集群的请求由 **ascend-gha-runners org 级 CPU-only ARC runner** 在集群内执行（`clusters.json` 中 `mode:"arc"`，workflow `download-arc` job 跑 sync-tools 容器；下载池不声明 NPU 资源、不走 npu-scheduler/volcano 卡队列，只占落点节点 cpu/mem——原卡池通道会整份扣卡，实测 wlcb001 下载因此排队 ~13min，2026-11-18 切换，见 ascend-ci-deployment ADR-0022）：

| 集群 | 下载 runner 标签（runs-on） | job pod `/root/.cache` ← | 真实落点 |
|--|--|--|--|
| gy001 | `linux-amd64-cpu-2-gy001` | PVC `ascend-gha-runners-gy001-nvbench`（ADR-0028） | `b9bf4a57:/ascend-ci-share-nv-action-vllm-benchmarks` |
| wlcb001 | `linux-aarch64-a2-0-wlcb001` | PVC `vllm-ascend-hk-001` | `fef36441:/ascend-ci-share-nv-action-vllm-benchmarks` |
| wlcb002 | `linux-aarch64-a5-0-wlcb002` | hostPath `/mnt/weight` | NFS export `/Weight`（280T；4 台 950DT worker 全共享，前端 IP 按节点不同 .1/.7/.8，一次下载全集群可读；runner 不申请 NPU） |
| gy003 | `linux-amd64-cpu-2-gy003` | hostPath `/mnt/sfs-local/ascend-ci-share-nv-action-vllm-benchmarks` | `b46afb97:/ascend-ci-share-nv-action-vllm-benchmarks`（与 vllm-omni Buildkite `ascend-310p` queue 同盘，2026-11-27 实测跨节点写读互通） |
| sh001 | `linux-aarch64-a5-0-sh001` | hostPath `/mnt/weight` | suzblue.server:/weight（210T NFS 共享，2026-11-27 实测 a5-01/02/03 内容一致；一次下载全集群可读） |
| sh002 | `linux-amd64-a5-0-sh002` | PVC `vllm-ascend-share-pvc-test` | `179.130.11.2:/mnt/docker/home/share/ascend-ci-share-vllm-ascend-test`（vllm-ascend/config-sh-002 静态 PV） |
| sh002-sglang | `linux-amd64-a5-0-sh002-sglang` | PVC `ascend-sglang-share-pvc-sync` | `179.130.11.2:/mnt/docker/home/share/ascend-ci-share-sglang`（Ascend/sglang / sgl-project/sglang A5 runner 读端同盘；sh-002 按仓库分目录导出，vllm 测试盘不含 sglang 缓存） |

- 下载写在 job pod 的 `/root/.cache/huggingface`（=`<盘>/huggingface/hub/…`），与业务 job 容器视角一致，**不需要**再经同步机中转。
- 这些集群均为非 HK 区：endpoint 固定 `hf-mirror.com`，且全局禁 xet（同裸机规则）。
- 需 token 的模型不走流水线：开 issue 联系维护者（见 README"需要 token 的模型"）。
- ⚠️ sh-002 单集群多盘：NFS server `179.130.11.2` 按仓库/namespace 分目录导出，A5 业务 runner 的 `/root/.cache` 各自挂独立 export；`sh002`（`vllm-ascend-share-pvc-test`）只对应 vllm-ascend 测试盘，sglang 系 A5 必须走 `sh002-sglang`（`ascend-ci-share-sglang`），否则下载成功但业务不可见（2026-12-26 PR#238 事故）。

## 仓库 × 机型族 → 落点集群

- **Ascend/Ascend-CI**: `310p`→{gy003}, `a2`→{gy001,hk001,wlcb001}, `a5`→{sh002}
- **Ascend/cann-container-image**: `cpu`→{cn12-001}
- **Ascend/docs**: `a2`→{gy001,hk001,wlcb001}, `a3`→{cn12-001}
- **Ascend/pytorch**: `a3-800i`→{aiframe,cn12-001,mind3}, `a5`→{sh002}, `cpu`→{gy005}
- **Ascend/ray-ascend**: `a3`→{gy005}
- **Ascend/sglang**: `a2b3`→{gy001,hk001,wlcb001}, `a3`→{cn12-001}, `a3-800i`→{aiframe,cn12-001,mind3}, `a3-800t`→{gy004}, `a5`→{sh002-sglang}, `cpu`→{gy004}
- **GanDing/Rlinf**: `a2`→{gy001,hk001,wlcb001}, `cpu`→{hk001}
- **TecJesh/triton-ascend**: `a3`→{cn12-001}
- **UsernameFull/transformers-ci**: `a2`→{gy001,hk001,wlcb001}
- **XPU-Forces/mojo_opset**: `a2b3`→{gy001,hk001,wlcb001}, `a3-800i`→{aiframe,cn12-001,mind3}
- **alibaba/ROLL**: `a3-800i`→{aiframe,cn12-001,mind3}
- **areal-project/AReaL**: `a3-800i`→{aiframe,cn12-001,mind3}
- **ascend-gha-runners/pytorch**: `cpu`→{aiframe}
- **ascend-gha-runners/sgl-kernel-npu**: `a2`→{gy001,hk001,wlcb001}, `a3`→{cn12-001,gy004}, `npu`→{gy004}
- **ascend-gha-runners/sglang_public**: `a3-0-sgl`→{cn12-001}, `a3-16-sgl`→{cn12-001}, `a3-2-sgl`→{cn12-001}, `a3-4-sgl`→{cn12-001}, `a3-8-sgl`→{cn12-001}
- **ascend-gha-runners/sync-tools**: `sglang-a2`→{gy001,hk001,wlcb001}, `sglang-a3`→{gy004}, `verl-a3`→{mind3}, `vllm-a2`→{gy001,hk001,wlcb001}, `vllm-a3`→{gy005}, `a5-0-wlcb002`→{wlcb002}
- **ascend-gha-runners/test**: `a2-test-fed`→{gy001,hk001,wlcb001}
- **ascend-gha-runners/vllm-ascend**: `a2`→{gy001,hk001,wlcb001}, `a3`→{gy005}, `a3-test`→{gy005}, `a5`→{sh002}
- **fla-org/flash-linear-attention**: `a2`→{gy001,hk001,wlcb001}, `a5-fed`→{sh001,sh002}
- **gaoyuanyuanqiqi/TorchTurbo**: `a3-800i`→{aiframe,cn12-001,mind3}
- **hiyouga/LLaMA-Factory**: `a2`→{gy001,hk001,wlcb001}
- **modelscope/ms-swift**: `a2`→{gy001,hk001,wlcb001}
- **mooncake-ai-test/mooncake**: `a2-mooncake-fed`→{gy001,hk001,wlcb001}, `a3`→{gy004}, `a3-800i-mooncake-fed`→{aiframe,cn12-001,mind3}, `a5-mooncake-fed`→{sh001,sh002}
- **nv-action/vllm-benchmarks**: `310p`→{gy003}, `910b`→{gy001,hk001,wlcb001}, `a2`→{gy001,hk001,wlcb001}, `a2b1`→{gy001}, `a2b3`→{gy001,hk001,wlcb001}, `a2b3-v-half`→{gy001,hk001,wlcb001}, `a2b3-v-quarter`→{gy001,hk001,wlcb001}, `a2b4`→{gy001}, `a3`→{cn12-001}, `a3-800i`→{aiframe,cn12-001,mind3}, `a3-800t`→{gy005}, `a5`→{sh001,wlcb002}, `a5-wlcb002`→{wlcb002}, `nightly-a5`→{sh001}, `cpu`→{gy005}, `cpu-16-hk`→{hk001}, `cpu-2-hk`→{hk001}, `cpu-32-hk`→{hk001}, `cpu-4-hk`→{hk001}, `cpu-8-hk`→{hk001}, `nightly-310p`→{gy003}, `nightly-a2b3`→{gy001,hk001,wlcb001}, `nightly-a3`→{gy005}
- **pt-ecosystem/flash-linear-attention**: `a2`→{gy001,hk001,wlcb001}
- **sgl-project/sgl-kernel-npu**: `a2`→{gy001,hk001,wlcb001}, `a3`→{cn12-001}, `a3-800i`→{aiframe,cn12-001,mind3}, `a3-800t`→{gy004}, `a5`→{sh002}
- **sgl-project/sglang**: `a2`→{gy001,hk001,wlcb001}, `a3`→{cn12-001,gy004}, `a3-800t`→{gy004}, `a3-800t-test`→{gy004}, `a3-test`→{cn12-001}, `a5`→{sh002-sglang}, `cpu`→{gy004}
- **sgl-project/sglang-omni**: `a2`→{gy001,hk001,wlcb001}
- **tile-ai/tilelang**: `a5`→{sh002}
- **tile-ai/tilelang-mlir-ascend**: `a3-800i`→{aiframe,cn12-001,mind3}, `a5`→{sh002}
- **triton-lang/triton-ascend**: `a2b1`→{gy001}, `a3-800i`→{aiframe,cn12-001,mind3}, `a5`→{sh002}, `cpu`→{gy005}, `cpu-16-hk`→{hk001}, `cpu-2-hk`→{hk001}, `cpu-4-buildkit`→{cn12-001}, `cpu-4-hk`→{hk001}, `cpu-8-hk`→{hk001}
- **vllm-ascend-ci-dev/vllm-ascend**: `310p`→{gy003}, `a2`→{gy001,hk001,wlcb001}, `a3`→{gy005}, `a5`→{sh001}
- **vllm-ascend/main2main-automator**: `a2b3`→{gy001,hk001,wlcb001}
- **vllm-ascend/vllm-ascend-kimi-k3**: `a2b3`→{gy001,hk001,wlcb001}, `a3`→{gy005}, `cpu-2-hk`→{hk001}, `cpu-8-hk`→{hk001}
- **vllm-ascend/vllm-ascend-recipes**: `a2b4`→{gy001}, `a3-800i`→{aiframe,cn12-001,mind3}, `a5`→{sh001}
- **vllm-project/vime**: **Buildkite**——请求 `runner_label` 填 queue：`ascend-a3`→{cn12-001}, `ascend-a5`→{wlcb002}（与 vllm-omni 共用 `ascend-a5` 队列；sh-001 A5 已于 2026-12-25 迁 wlcb-002，见 ascend-ci-deployment ADR-0078）
- **vllm-project/vllm-ascend**: `310p`→{gy003}, `910b`→{gy001,hk001,szlab,wlcb001}, `a2`→{gy001,hk001,wlcb001}, `a2b1`→{gy001}, `a2b1b3`→{gy001,hk001,wlcb001}, `a2b1b3-test`→{gy001,hk001,wlcb001}, `a2b3`→{gy001,hk001,wlcb001}, `a2b4`→{gy001}, `a3`→{cn12-001}, `a3-800i`→{aiframe,cn12-001,mind3}, `a3-800i-test`→{aiframe,cn12-001,mind3}, `a3-800t`→{gy005}, `a3-800t-fed`→{gy004,gy005}, `a3-800t-test`→{gy005}, `a5`→{wlcb002}, `a5-wlcb002`→{wlcb002}, `a5-fed`→{wlcb002}, `a5-950dt-fed`→{wlcb002}, `linux-a5`→{wlcb002}, `a3-test-16-gy005`→{gy005}, `cpu`→{cn12-001,gy005}, `cpu-16-hk`→{hk001}, `cpu-2-hk`→{hk001}, `cpu-32-hk`→{hk001}, `cpu-4-hk`→{hk001}, `cpu-8-hk`→{hk001}, `nightly-a3`→{gy005}
- **vllm-project/vllm-omni**: **Buildkite（agent-stack-k8s，2026-11 起）**——请求 `runner_label` 直接填 queue：`ascend-a2b3`→{hk001}, `ascend-a3`→{cn12-001}, `ascend-a3-offload`/`ascend-a3-offload-test`→{cn12-001,aiframe,mind3}（liqo NamespaceOffloading `vllm-project-vllm-omni` LocalAndRemote）, `ascend-310p`→{gy003}, `ascend-a5`→{wlcb002}；GHA 时代的目录标签（`linux-aarch64-*`）键仍在 map 中且与 queue 同落点（a2b3 已按实测修正为仅 hk001）
- **volcengine/uni-agent**: `a2`→{gy001,hk001,wlcb001}
- **volcengine/verl**: `a2`→{gy001,hk001,wlcb001}, `a3-800i`→{aiframe,cn12-001,mind3}, `a3-800i-16-memclean`→{aiframe,cn12-001,mind3}, `a3-800i-test`→{aiframe,cn12-001,mind3}
- **volcengine/verl-SpeCo**: `a2`→{gy001,hk001,wlcb001}
- **volcengine/verl-omni**: `a2b4`→{gy001}
- **xuedinge233/triton-ascend**: `cpu`→{gy005}

## 模型在容器里的最终路径

流水线只负责"写到哪块盘"；业务 job 容器里能不能看到，由该仓库自己的 job 模板决定（ascend-ci-deployment）。规则一共三层：

1. **容器内挂载点**：几乎所有 job 模板把 cache 卷整盘挂到 `/root/.cache`（个别 ARC runner，如 `triton-lang/triton-ascend` 的部分模板，是 `/home/runner/.cache`）。
2. **SDK 目录布局**（相对容器挂载点）：
   - huggingface：`huggingface/hub/models--<org>--<model>/snapshots/<revision>/`（`HF_HOME=<挂载点>/huggingface` 时；CI 里 `HF_HUB_OFFLINE=1` 直接离线读）
   - datasets：`huggingface/datasets/`
   - modelscope（1.37 布局）：`modelscope/hub/models/<org>/<model>/`
3. **`/root/.cache` 对应哪块物理盘**：看 configmap 里 volume 是 hostPath `/mnt/sfs-local/<alias>` 还是 PVC `claimName`，alias→真实盘查 `argocd/clusters/<c>/sfs-local-provisioner.yaml`（share-id + `everest.io/path`）。**不同盘的同名目录互不等价**——HK 区 `ascend-ci-share` 在 `24dd126e` 和 `d5b643e2` 上各有一个。

### 各集群容器视角 ← 真实盘（证据：sfs-local-provisioner.yaml 全量解析）

| 集群 | 容器 `/root/.cache` = | 该集群别名盘分布 | 同步机默认写入口一致？ |
|--|--|--|--|
| cn12-001 | `37cbefa6:/ascend-ci-share` | 14 个别名全同盘 ✓ | ✓ `cn12-ecs:/mnt/sfs_turbo/ascend-ci-share` |
| aiframe | `c461cb6e:/` | 9 个别名全同盘 ✓ | ✓ `hb3-ecs:/opt/vllm-ci` |
| mind3 | `cc8060b8:/` | 统一，仅 `verl-hb003`→`a8317f79:/ascend-ci-share` 例外 | ✓ `mind3-ecs:/mnt/sfs_turbo` |
| gy004 | `1b51fb58:/ascend-ci-share-pkking-sglang` | 单盘 ✓ | ✓ `guiyang-ecs:/mnt/sfs_turbo2/ascend-ci-share-pkking-sglang` |
| gy005 | `b46afb97:/ascend-ci-share-nv-action-vllm-benchmarks` | 3 个别名全同盘 ✓ | ✓ `guiyang-ecs:/mnt/sfs_turbo/ascend-ci-share-nv-action-vllm-benchmarks` |
| gy001 | `b9bf4a57:/ascend-ci-share-nv-action-vllm-benchmarks` | 下载池 11-24 起落 b9bf4a57（ADR-0028）；原生业务池 `vllm-project-gy001` 仍在 d561f410，两盘不自动一致 | 无同步机（线下交付 ARC） |
| **hk001** | **一分为三**，见下表 | ⚠️ 唯一分裂集群 | 默认只写 `24dd126e:/ascend-ci-share`，覆盖不了 uni-agent 系 |

### hk001 的三块分盘（给 uni-agent 们下模型前必读）

| 容器 `/root/.cache` ← | 真实位置 | 同步机写路径 | 谁在用 |
|--|--|--|--|
| `24dd126e:/ascend-ci-share` | 盘 24dd126e | hk-ecs `/opt/vllm-ci/ascend-ci-share`（**流水线默认**） | fla-org/flash-linear-attention（alias `fla-org-flash-linear-attention-a2-hk-001`，bindFrom `ganding-rlinf-a2-hk-001`） |
| `d5b643e2:/ascend-ci-share` | 盘 d5b643e2 | hk-ecs `/mnt/d5b643e2/ascend-ci-share` | volcengine/uni-agent（`verl-uni-agent-hk001`）、volcengine/verl-SpeCo（`verl-verl-speco-hk001`）、hiyouga/LLaMA-Factory 与 modelscope/ms-swift（`hk001-v1`） |
| `24dd126e:/ascend-ci-share-nv-action-vllm-benchmarks` | 盘 24dd126e | hk-ecs `/opt/vllm-ci/ascend-ci-share-nv-action-vllm-benchmarks` | nv-action/vllm-benchmarks 系（alias `ascend-ci-share-nv-action-vllm-benchmarks`） |

### 实例（#103：uni-agent 要 Qwen/Qwen3-0.6B）

| 视角 | 路径 |
|--|--|
| 容器内 | `/root/.cache/huggingface/hub/models--Qwen--Qwen3-0.6B/snapshots/c1899de289a04d12100db370d81485cdf75e47ca/model.safetensors` |
| 共享盘 | `d5b643e2:/ascend-ci-share/huggingface/hub/models--Qwen--Qwen3-0.6B/…`（**不是** 24dd126e 上的同名目录） |
| 同步机 | hk-ecs `159.138.152.35:/mnt/d5b643e2/ascend-ci-share/huggingface/hub/…` |

### 新仓库自查两连

```bash
# ① 该 repo job 模板里 /root/.cache 挂的是哪个卷（hostPath alias 或 PVC）
grep -B8 -A4 "mountPath: /root/.cache" <ci-deployment>/projects/<org>/<repo>/**/*configmap*.yaml
# ② alias → 真实盘（share-id + export）
grep -A14 "name: <alias>:" <ci-deployment>/argocd/clusters/<cluster>/sfs-local-provisioner.yaml | grep -E "share-id|everest.io/path|bindFrom"
```

> 待办：`gen-runner-map.py` 把上面两层自动进 `runner-map.json`（repo→cache 卷→写路径），下载 job 按 repo 选盘后，本节的"同步机默认写入口一致？"列将全部为 ✓。
