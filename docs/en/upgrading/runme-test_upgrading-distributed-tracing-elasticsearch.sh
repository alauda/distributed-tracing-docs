#!/usr/bin/env bash
# 在独立测试集群上使用 release-2.1 安装脚本创建升级基线。
: "${FRAMEWORK_ROOT:?请通过 docs-runme-tests/run.sh 运行}"
source "$FRAMEWORK_ROOT/projects/tracing/upgrade.sh"

test_upgrading_distributed_tracing_elasticsearch() {
    tracing_upgrade elasticsearch
}
