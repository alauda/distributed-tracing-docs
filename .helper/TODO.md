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
