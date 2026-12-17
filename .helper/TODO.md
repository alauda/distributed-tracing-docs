# 待办

## Jaeger 升级到 2.23.0 后：Jaeger 配置的 prometheus exporter 改用 resource_constant_labels

- 背景：collector-contrib v0.162 起 `resource_to_telemetry_conversion` 已弃用，等价写法为 `resource_constant_labels: {included: ["*"]}`（v0.160 起支持）。OTel Collector 的配置已在 #87 改完；Jaeger 当前为 v2.20.0（contrib v0.155），还不支持新字段，暂不改。
- 条件：jaeger-cluster-plugin 中的 Jaeger 升到 2.23.0（contrib v0.162）及以上。
- 要改的位置（均为 Jaeger 的配置）：
  - `docs/en/installing/installing-distributed-tracing-opensearch.mdx`：`jaeger-spm-patch.yaml`
  - `docs/en/installing/installing-distributed-tracing-elasticsearch.mdx`：`jaeger-spm-patch.yaml`
  - `docs/en/multi-tenant-tracing/installing-multi-tenant-tracing-opensearch.mdx`：`jaeger-spm-patch.yaml`
  - `docs/en/configuration/spm.mdx`：Jaeger 配置示例
- 验证：Jaeger 启动日志中不再出现 `resource_to_telemetry_conversion is deprecated`，Monitor 页签仍有 SPM 数据。

## Jaeger 升级到 2.23.0 后：v2.2 文档适配

- 条件：同上，jaeger-cluster-plugin 中的 Jaeger 升到 2.23.0。调研报告：`my-foam/area/observe/jaeger/ACP-4.5/research/reports/Jaeger 升级与 OCP 调用链对标.md` 第 3.7 节。
- 多租户（v2.2 首发，不考虑兼容）：
  - `docs/en/multi-tenant-tracing/installing-multi-tenant-tracing-opensearch.mdx`：验证命令里的 `/api/services`、`/api/traces?service=` 在 v2.21 已被上游删除，改为 `/api/v3/services`、`/api/v3/trace-summaries`。
  - `docs/en/multi-tenant-tracing/filtering-and-configuration.mdx`：网关从 `/api/traces` 响应取 namespace 的描述，按网关适配结果更新。
- 升级文档（ES / OpenSearch）：
  - 升级前预检：5 个废弃 ES 键、顶层 `tags_as_fields`、只写 name 的 authenticator，用 `--dry-run=server` 验证。
  - OpenSearch 多个前缀共用一个集群时，重跑 `es-rollover init`（v2.22 #9684：dependencies/sampling 的 legacy `_template` `index_patterns` 加上前缀）；单前缀和 ES 8.x 不需要。
- release notes v2.2：Jaeger/UI v2.23.0；UI 默认 OTel 术语、Trace JSON 与下载改为 OTLP、All Services 搜索。
- `docs/en/architecture.mdx` 等处 `alauda-mesh/jaeger/tree/v2.20.0` 链接改为 v2.23.0；描述与截图按新术语更新。
- 验证：`yarn lint` 通过；多租户 runme 测试通过。
