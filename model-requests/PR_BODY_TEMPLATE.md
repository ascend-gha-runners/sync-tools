<!-- AI 提 model-requests/requests.json PR 时按本模板填写 PR body；可用 python3 .github/scripts/render-request-pr-body.py model-requests/requests.json 生成 -->

## 模型下载请求

- **项目**：`<repo>`
- **runner 标签**：`<runner_label>`
- **机型 / 落盘集群**：`<机型，如 A5 950PR>` / `<由标签解析的集群，如 sh002-sglang>`
- **下载来源**：HuggingFace ×`<N>` / ModelScope ×`<M>`
- **总大小**：约 `<总大小>`

### 模型清单

| # | 名称 | 类型 | 来源 | 大小 |
|---|---|---|---|---|
| 1 | `org/name` | 模型 | HuggingFace / ModelScope | `X.XX GiB` |

> ⚠️ HuggingFace 下载慢且不稳定（国内网络、匿名限流、镜像跳转都可能导致超时/503/失败，必要时需重跑 job 续传）；如有等价 ModelScope 版本，优先选 ModelScope。
