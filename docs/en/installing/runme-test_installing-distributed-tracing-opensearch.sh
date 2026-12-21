#!/usr/bin/env bash
# Alauda Container Platform Distributed Tracing 安装文档测试脚本（OpenSearch 后端）
# 对应文档: docs/en/installing/installing-distributed-tracing-opensearch.mdx
# 覆盖范围: 「Installing the Alauda Container Platform Distributed Tracing Operator」（仅 CLI 安装方案）、
#           「Granting the ... Operator Permission to Create RBAC Resources」、
#           「Deploying Jaeger」（含 ISM policy 与 jaeger-es-rollover init）、
#           「Deploying the OpenTelemetry Collector」「Verification」「(Optional) SPM」章节。
#
# 与 Elasticsearch 版的差异：
#   - OpenSearch 无 ACP 自动获取（不引入 _tracing_load_acp_es_config）。默认自动安装：
#     TRACING_INSTALL_OPENSEARCH=true（默认）且 PKG_ACP_STORAGE_OPERATOR_URL /
#     PKG_TOPOLVM_OPERATOR_URL 齐全时，步骤 0 自动安装 TopoLVM + OpenSearch 并用实际
#     安装结果覆盖 TRACING_OPENSEARCH_*（见 projects/tracing/opensearch.sh）；
#     不满足时降级用手动 TRACING_OPENSEARCH_ENDPOINT/USER/PASS，两者皆缺则 SKIPPED。
#   - 生命周期管理走 OpenSearch ISM：先建 ISM policy，再跑 jaeger-es-rollover init，
#     Jaeger 侧使用 rotation.auto_rollover（不再部署 jaeger-es-index-cleaner CronJob）。
#
# 多集群:   ./run.sh --project tracing --file installing-distributed-tracing-opensearch
#           --cluster <name> 可指定安装目标集群（多集群网格的每个集群都要装一套调用链）；
#           配合 TRACING_JAEGER_ES_INDEX_PREFIX 让各集群共用一套调用链索引（步骤 5.1）；
#           注意 OpenSearch 自动安装是每个集群各建一套实例，共用索引需改为
#           TRACING_INSTALL_OPENSEARCH=false + 手动 TRACING_OPENSEARCH_* 指向同一实例。
# 附加验证: TRACING_VERIFY_TRACE_QUERY=true 时，步骤 19.1 走 ACP 的 Service 代理查
#           Jaeger v3 Query API，断言调用链真能查到（默认关闭；两篇安装文档共用
#           docs-runme-tests/projects/tracing/trace-query.sh）。先按服务名 jaeger 查
#           一次，跑过 telemetrygen 时再按 telemetrygen.<命名空间> 查一次（transform/service-ns 加的后缀）；SPM 章节重新部署
#           telemetrygen 之后（步骤 27.1）再验一次。

set -e

: "${FRAMEWORK_ROOT:?该脚本需经 docs-runme-tests/run.sh 运行}"

# 加载框架函数库
source "$FRAMEWORK_ROOT/framework/common.sh"
source "$FRAMEWORK_ROOT/framework/verify.sh"
# tracing 项目钩子：提供 telemetrygen 镜像解析公共函数 tracing_telemetrygen_image，
# 以及 Tracing Operator 共享安装函数 tracing_install_operator（均与 ES 版共用）。
# run.sh 引擎对 --project tracing 已自动 source 本文件，这里显式声明依赖、便于独立运行与阅读。
source "$FRAMEWORK_ROOT/projects/tracing/project.sh"

# 在 opentelemetry-docs 仓库内执行命令的小封装（OTel Operator 为跨仓库前置依赖，
# 其 install-otel:* 代码块位于 opentelemetry-docs）。
# $OTEL_REPO_ROOT 由 run.sh 引擎按 repos.conf 注入。
_in_otel_repo() {
    pushd "$OTEL_REPO_ROOT" >/dev/null
    "$@"
    local rc=$?
    popd >/dev/null
    return $rc
}

# 严格执行多命令代码块：首条失败即中断（runme run 只回传最后一条命令的返回码）
_run_strict() {
    local content
    content=$(runme print "$1") || {
        log_error "无法获取代码块内容: $1"
        return 1
    }
    bash -ec "$content"
}

# ISM policy 的两个辅助函数（清理遗留 policy、等待 ISM 接管写索引）已抽到
# docs-runme-tests/projects/tracing/opensearch.sh，与 OpenSearch 升级文档测试共用：
#   tracing_reset_ism_policy / tracing_verify_ism_attached

# 部署 telemetrygen 生成测试 trace。
# 取出文档代码块后按需改写再执行（镜像替换与测试时长两处改动合并于此函数）：
#   - 测试时长：第一次由 TRACING_TELEMETRYGEN_TEST_DURATION_1 控制（默认 30s），
#     第二次由 TRACING_TELEMETRYGEN_TEST_DURATION_2 控制（默认 130s），覆盖文档默认的 150s
#   - 镜像：由 tracing_telemetrygen_image（projects/tracing/project.sh）解析有效镜像，
#     USE_MESH_V2_TEST_SUITE_PLUGIN=true 时改写到 mesh-v2-test-suite 集群插件镜像仓库
_deploy_telemetrygen() {
    local duration="$1"
    local content
    content=$(runme print install-tracing-opensearch:deploy-telemetrygen 2>/dev/null)
    if [ -z "$content" ]; then
        log_error "无法获取代码块内容: install-tracing-opensearch:deploy-telemetrygen"
        return 1
    fi

    # 改写测试时长（文档默认 150s）
    log_info "telemetrygen 测试时长: $duration"
    content="${content//--duration=150s/--duration=$duration}"

    # 改写镜像：启用 mesh-v2-test-suite 集群插件时改用其内网镜像仓库
    # （镜像解析见 projects/tracing/project.sh:tracing_telemetrygen_image，三脚本共用）
    local image
    image=$(tracing_telemetrygen_image) || return 1
    content="${content//$TRACING_TELEMETRYGEN_DEFAULT_IMAGE/$image}"

    eval "$content"
}

# 调用链查询验证的守卫封装（步骤 19.1 与 SPM 步骤 27.1 共用）。
# 用法: _verify_trace_query [<服务名>]
# 真正的断言逻辑在 docs-runme-tests/projects/tracing/trace-query.sh，两篇安装文档共用；
# 这里只负责兼容「框架尚未带上该模块」的情况——两个仓库的改动可能不同时落地
# （lynx/docs-refs.tsv 里 tracing 指向的是会移动的分支），那时不应让整篇文档测试挂掉，
# 但开关已打开却做不了验证属于配置错误，必须报错而不是静默跳过。
_verify_trace_query() {
    if declare -f verify_jaeger_trace_query > /dev/null 2>&1; then
        verify_jaeger_trace_query "$@" || return 1
    elif [ "${TRACING_VERIFY_TRACE_QUERY:-false}" = "true" ]; then
        log_error "当前 docs-runme-tests 框架缺少 verify_jaeger_trace_query（projects/tracing/trace-query.sh），无法执行调用链查询验证"
        return 1
    else
        log_info "当前 docs-runme-tests 框架不含 verify_jaeger_trace_query，跳过调用链查询验证"
    fi
    return 0
}

# SPM (Service Performance Monitoring) 章节测试，覆盖 install-tracing-opensearch-spm:* 代码块。
# 由 test_installing_distributed_tracing_opensearch 在 TRACING_TEST_SPM=true 时调用。
_test_spm() {
    log_header "Service Performance Monitoring (SPM) 测试"

    # 步骤 20: 拉取 monitoring 端点与凭据
    log_info "步骤 20: 拉取 monitoring 配置"
    eval "$(runme print install-tracing-opensearch-spm:get-monitoring-config)" || {
        log_error "拉取 monitoring 配置失败"
        return 1
    }

    # 步骤 21: 创建 monitoring 凭据 Secret
    log_info "步骤 21: 创建 monitoring 凭据 Secret"
    runme run install-tracing-opensearch-spm:create-monitoring-secret || {
        log_error "创建 monitoring 凭据 Secret 失败"
        return 1
    }

    # 步骤 22: Patch OpenTelemetry Collector 改用 load_balancing 按 service 路由到 Jaeger（spanmetrics 已移至 Jaeger）
    log_info "步骤 22: Patch OpenTelemetry Collector 配置 load_balancing 按 service 路由"
    runme run install-tracing-opensearch-spm:patch-otel-collector || {
        log_error "Patch OpenTelemetry Collector 失败"
        return 1
    }

    # 步骤 23: 等待 OpenTelemetry Collector 重启就绪
    log_info "步骤 23: 等待 OpenTelemetry Collector 重启就绪"
    runme run install-tracing-opensearch-spm:wait-otel-collector-rollout || {
        log_error "等待 OpenTelemetry Collector 重启失败"
        return 1
    }

    # 步骤 24: 生成 jaeger-spm-patch.yaml 到 /tmp
    log_info "步骤 24: 生成 /tmp/jaeger-spm-patch.yaml"
    runme print install-tracing-opensearch-spm:jaeger-spm-patch-yaml > /tmp/jaeger-spm-patch.yaml || {
        log_error "生成 jaeger-spm-patch.yaml 失败"
        return 1
    }

    # 步骤 25: 应用 SPM patch（需在 /tmp 目录下执行）
    log_info "步骤 25: 应用 jaeger-spm-patch.yaml"
    kubectl_apply_runme_block "install-tracing-opensearch-spm:apply-jaeger-patch" "/tmp/" || {
        log_error "应用 jaeger-spm-patch.yaml 失败"
        return 1
    }

    # 步骤 26: 等待 Jaeger 重启就绪
    log_info "步骤 26: 等待 Jaeger 重启就绪"
    runme run install-tracing-opensearch-spm:wait-jaeger-rollout || {
        log_error "等待 Jaeger 重启失败"
        return 1
    }

    # 步骤 27: 重新部署 telemetrygen 验证 SPM 指标（文档 Verification 要求）
    # --skip-telemetrygen 时跳过：SPM 配置路径已由步骤 20-26 覆盖。
    if [ "${SKIP_TELEMETRYGEN:-false}" = "true" ]; then
        log_warn "SKIP_TELEMETRYGEN=true，跳过步骤 27 SPM telemetrygen 验证"
    else
        log_info "步骤 27: 重新部署 telemetrygen 验证 SPM"
        _deploy_telemetrygen "${TRACING_TELEMETRYGEN_TEST_DURATION_2:-130s}" || {
            log_error "SPM telemetrygen 验证失败"
            return 1
        }

        # 步骤 27.1: 这批 telemetrygen 的调用链同样要能查到（默认关闭，
        # TRACING_VERIFY_TRACE_QUERY=true 时执行）。
        # 这一步比步骤 19.1 更值得做：SPM 章节把 Jaeger 重启过一次（步骤 26），
        # 还把 OTel Collector 改成 load_balancing 按 service 路由（步骤 22），
        # 两处都可能把 span 的写入通路弄坏——而 SPM 自身的 spanmetrics 指标走的是
        # monitoring 存储，指标正常并不能说明调用链还写得进存储、查得出来。
        log_info "步骤 27.1: 验证 SPM 阶段 telemetrygen 的调用链可查询"
        _verify_trace_query "telemetrygen.${JAEGER_NS}" || return 1
    fi

    # 输出 Jaeger UI 访问地址
    log_info "Jaeger UI 访问地址: ${PLATFORM_URL}${JAEGER_BASEPATH}"

    log_success "SPM 测试完成"
    return 0
}

# 测试函数：分布式调用链安装（OpenSearch）
test_installing_distributed_tracing_opensearch() {
    log_info "=========================================="
    log_info "开始 Alauda Container Platform Distributed Tracing 安装测试 (OpenSearch)"
    log_info "=========================================="

    # 步骤 0: OpenSearch 存储后端准备
    # 优先自动安装（前置步骤）：TRACING_INSTALL_OPENSEARCH=true（默认）且 TopoLVM 插件包
    # 地址齐全时，自动安装 TopoLVM + OpenSearch，并用实际安装结果覆盖 TRACING_OPENSEARCH_*；
    # 否则降级用手动 TRACING_OPENSEARCH_*；两者皆不可用则跳过（与旧行为一致）。
    if tracing_opensearch_auto_install_enabled; then
        log_info "步骤 0: 自动安装 OpenSearch 存储后端（TRACING_INSTALL_OPENSEARCH=${TRACING_INSTALL_OPENSEARCH}）"
        tracing_ensure_opensearch || {
            log_error "OpenSearch 存储后端自动安装失败"
            return 1
        }
    elif [ -n "${TRACING_OPENSEARCH_ENDPOINT:-}" ] && [ -n "${TRACING_OPENSEARCH_USER:-}" ] && [ -n "${TRACING_OPENSEARCH_PASS:-}" ]; then
        if [ "${TRACING_INSTALL_OPENSEARCH:-true}" = "true" ]; then
            log_warn "TRACING_INSTALL_OPENSEARCH=true 但未设置 PKG_ACP_STORAGE_OPERATOR_URL / PKG_TOPOLVM_OPERATOR_URL，降级使用手动 OpenSearch 配置"
        fi
        log_info "步骤 0: 使用手动 OpenSearch 配置: endpoint=${TRACING_OPENSEARCH_ENDPOINT}"
    else
        skip_test_env "OpenSearch 存储后端不可用：自动安装未启用（TRACING_INSTALL_OPENSEARCH=true 且 PKG_ACP_STORAGE_OPERATOR_URL / PKG_TOPOLVM_OPERATOR_URL 齐全才生效），且未设置手动 TRACING_OPENSEARCH_ENDPOINT / USER / PASS，跳过 OpenSearch 调用链安装测试"
        return 0
    fi

    log_info "安装并核对 Distributed Tracing Operator"
    tracing_install_operator || return 1

    # 步骤 1.1-1.2: 授权 Operator 创建 RBAC 资源；Operator 已在运行时按文档重启
    local operator_ns="opentelemetry-operator2"
    local operator_running=false
    if kubectl get pod -n "$operator_ns" -l app.kubernetes.io/name=opentelemetry-operator \
        -o name 2>/dev/null | grep -q .; then
        operator_running=true
    fi

    log_info "步骤 1.1: 授权 OTel Operator 创建 RBAC 资源"
    runme run install-tracing-opensearch:create-operator-rbac-clusterrole || {
        log_error "创建 ClusterRole generate-processors-rbac 失败"
        return 1
    }
    runme run install-tracing-opensearch:create-operator-rbac-clusterrolebinding || {
        log_error "创建 ClusterRoleBinding generate-processors-rbac 失败"
        return 1
    }

    if [ "$operator_running" = true ]; then
        log_info "步骤 1.2: Operator 已在运行，重启以加载新权限"
        runme run install-tracing-opensearch:restart-operator || {
            log_error "重启 OTel Operator 失败"
            return 1
        }
        kubectl rollout status deployment -n "$operator_ns" \
            -l app.kubernetes.io/name=opentelemetry-operator --timeout=180s || {
            log_error "等待 OTel Operator 重启就绪失败"
            return 1
        }
        retry_command "kubectl wait pod -n ${operator_ns} -l app.kubernetes.io/name=opentelemetry-operator --for=condition=Ready --timeout=60s" 6 10 || {
            log_error "等待 OTel Operator Pod 就绪失败"
            return 1
        }
    else
        log_info "步骤 1.2: Operator 尚未安装，按文档跳过重启"
    fi

    # 步骤 2: 安装 Alauda Container Platform Application Observability Operator（跨仓库前置依赖）
    log_info "步骤 2: 安装 OpenTelemetry v2 Operator"
    if [ -z "${OTEL_REPO_ROOT:-}" ]; then
        log_error "OTEL_REPO_ROOT 未注入，无法定位 opentelemetry-docs 安装 OTel Operator"
        return 1
    fi
    _in_otel_repo install_operator \
        "opentelemetry-operator2" \
        "opentelemetry-operator2" \
        "$PKG_OPENTELEMETRY_OPERATOR2_URL" \
        "install-otel" || {
        log_error "OTel Operator 安装失败"
        return 1
    }
    # 重装时旧租约可能仍有效，Pod Ready 后还要等新 leader。
    source "$OTEL_REPO_ROOT/docs/en/installing/_otel-operator-common.sh" || return 1
    otel_wait_operator_ready || return 1

    # 步骤 3: 注入 OpenSearch 连接环境变量（替代文档步骤 1 的占位符）
    log_info "步骤 3: 设置 OpenSearch 连接环境变量"
    export OPENSEARCH_ENDPOINT="$TRACING_OPENSEARCH_ENDPOINT"
    export OPENSEARCH_USER="$TRACING_OPENSEARCH_USER"
    export OPENSEARCH_PASS="$TRACING_OPENSEARCH_PASS"

    # 步骤 4: 拉取平台配置与 Jaeger 镜像
    log_info "步骤 4: 拉取平台配置"
    eval "$(runme print install-tracing-opensearch:get-platform-config)" || {
        log_error "拉取平台配置失败"
        return 1
    }

    local rollover_image
    rollover_image=$(tracing_block config-tracing-opensearch:rollover-image) || return 1
    if [ "$rollover_image" != "$JAEGER_ES_ROLLOVER_IMAGE" ]; then
        log_error "存储配置与安装文档的 rollover 镜像不一致"
        return 1
    fi

    # 步骤 5: 设置 Jaeger 默认环境变量
    log_info "步骤 5: 设置 Jaeger 默认环境变量"
    eval "$(runme print install-tracing-opensearch:set-jaeger-defaults)" || {
        log_error "设置 Jaeger 默认环境变量失败"
        return 1
    }

    # 步骤 5.1: 索引前缀覆盖（默认沿用文档的 acp-${CLUSTER_NAME}）
    # 多集群服务网格里每个集群都要装一套调用链，但调用链索引要共用一套，否则同一条
    # 跨集群链路会被拆进各集群自己的索引里，查不到完整调用链。设置
    # TRACING_JAEGER_ES_INDEX_PREFIX 即可让两个集群写同一套索引；留空或不设时保持
    # 文档默认值（按集群名分库），单集群场景行为不变。
    if [ -n "${TRACING_JAEGER_ES_INDEX_PREFIX:-}" ]; then
        export JAEGER_ES_INDEX_PREFIX="$TRACING_JAEGER_ES_INDEX_PREFIX"
        log_info "索引前缀改用 TRACING_JAEGER_ES_INDEX_PREFIX: ${JAEGER_ES_INDEX_PREFIX}"
    else
        log_info "索引前缀沿用文档默认值: ${JAEGER_ES_INDEX_PREFIX}"
    fi

    # 步骤 6: 创建 Jaeger 命名空间与 OpenSearch 凭据 Secret
    log_info "步骤 6: 创建命名空间与 OpenSearch 凭据 Secret"
    runme run install-tracing-opensearch:create-jaeger-ns-and-opensearch-secret || {
        log_error "创建命名空间与 OpenSearch Secret 失败"
        return 1
    }

    # 步骤 6.1: 验证 OpenSearch Secret
    log_info "步骤 6.1: 验证 OpenSearch Secret"
    runme run install-tracing-opensearch:verify-opensearch-secret || {
        log_error "验证 OpenSearch Secret 失败"
        return 1
    }

    # 步骤 7: 创建 ISM Policy（文档要求 policy 必须先于 rollover init 存在：
    # OpenSearch 靠 policy 自带的 ism_template 匹配新建索引来挂载，没有 ES 那种
    # 索引模板里的 index.lifecycle.name）
    log_info "步骤 7: 创建 ISM Policy"
    tracing_reset_ism_policy
    runme run install-tracing-opensearch:create-ism-policy || {
        log_error "创建 ISM Policy 失败"
        return 1
    }

    # 步骤 7.1: 验证 ISM Policy
    log_info "步骤 7.1: 验证 ISM Policy"
    runme run install-tracing-opensearch:verify-ism-policy || {
        log_error "验证 ISM Policy 失败"
        return 1
    }

    # 步骤 8: 创建 jaeger-es-rollover-init Job
    log_info "步骤 8: 创建 rollover-init Job"
    runme run install-tracing-opensearch:create-rollover-init-job || {
        log_error "创建 rollover-init Job 失败"
        return 1
    }

    # 步骤 8.1: 等待 Job 完成并验证索引模板/别名
    log_info "步骤 8.1: 等待 rollover-init Job 完成并验证"
    runme run install-tracing-opensearch:verify-rollover-init || {
        log_error "验证 rollover-init 失败"
        return 1
    }

    # 步骤 8.2: 验证 ISM 已接管写索引（文档 verify-ism-attached 只打印，断言在此）
    log_info "步骤 8.2: 验证 ISM 已接管 span 写索引"
    runme run install-tracing-opensearch:verify-ism-attached || {
        log_error "查询 ISM explain 失败"
        return 1
    }
    tracing_verify_ism_attached || return 1

    # 步骤 9: 清理 rollover-init Job
    log_info "步骤 9: 清理 rollover-init Job"
    runme run install-tracing-opensearch:delete-rollover-init-job || {
        log_error "清理 rollover-init Job 失败"
        return 1
    }

    # 步骤 10: 创建 OAuth2 Proxy Secret
    log_info "步骤 10: 创建 OAuth2 Proxy Secret"
    runme run install-tracing-opensearch:create-oauth2-proxy-secret || {
        log_error "创建 OAuth2 Proxy Secret 失败"
        return 1
    }

    # 步骤 11: 生成 jaeger.yaml 到 /tmp（envsubst apply 依赖 cwd 中存在该文件）
    log_info "步骤 11: 生成 /tmp/jaeger.yaml"
    runme print install-tracing-opensearch:jaeger-yaml > /tmp/jaeger.yaml || {
        log_error "生成 jaeger.yaml 失败"
        return 1
    }

    # 步骤 12: envsubst 渲染并 apply（需在 /tmp 目录下执行）
    log_info "步骤 12: 渲染并应用 jaeger.yaml"
    kubectl_apply_runme_block "install-tracing-opensearch:apply-jaeger" "/tmp/" || {
        log_error "应用 jaeger.yaml 失败"
        return 1
    }

    # 步骤 12.1: 等待 OpenTelemetryCollector 状态副本数收敛
    log_info "步骤 12.1: 等待 OpenTelemetryCollector status.scale.statusReplicas=1/1"
    kubectl wait "opentelemetrycollector/${JAEGER_INSTANCE_NAME}" \
        -n "${JAEGER_NS}" \
        --for=jsonpath='{.status.scale.statusReplicas}'=1/1 \
        --timeout=180s || {
        log_error "等待 OpenTelemetryCollector status.scale.statusReplicas=1/1 失败"
        return 1
    }

    # 步骤 13: 等待 Jaeger collector deployment 就绪
    log_info "步骤 13: 等待 Jaeger collector 就绪"
    runme run install-tracing-opensearch:wait-jaeger-rollout || {
        log_error "等待 Jaeger collector 就绪失败"
        return 1
    }

    # 步骤 14: 给命名空间打 cpaas.io/project 标签
    log_info "步骤 14: 标记 Jaeger 命名空间"
    runme run install-tracing-opensearch:label-jaeger-ns || {
        log_error "标记命名空间失败"
        return 1
    }

    # 步骤 15: 创建 Jaeger Ingress
    log_info "步骤 15: 创建 Jaeger Ingress"
    runme run install-tracing-opensearch:create-jaeger-ingress || {
        log_error "创建 Jaeger Ingress 失败"
        return 1
    }

    # 步骤 15.1: 等待 Ingress LoadBalancer 就绪
    log_info "步骤 15.1: 等待 Jaeger Ingress 就绪"
    runme run install-tracing-opensearch:wait-jaeger-ingress || {
        log_error "等待 Jaeger Ingress 就绪失败"
        return 1
    }

    # 步骤 16: 打印 Jaeger UI URL
    log_info "步骤 16: 打印 Jaeger UI URL"
    runme run install-tracing-opensearch:print-jaeger-url || {
        log_error "打印 Jaeger UI URL 失败"
        return 1
    }

    # 步骤 17: 生成 otel-collector.yaml 到 /tmp
    log_info "步骤 17: 生成 /tmp/otel-collector.yaml"
    runme print install-tracing-opensearch:otel-collector-yaml > /tmp/otel-collector.yaml || {
        log_error "生成 otel-collector.yaml 失败"
        return 1
    }

    # 步骤 17.1: envsubst 渲染并 apply（需在 /tmp 目录下执行）
    log_info "步骤 17.1: 渲染并应用 otel-collector.yaml"
    kubectl_apply_runme_block "install-tracing-opensearch:apply-otel-collector" "/tmp/" || {
        log_error "应用 otel-collector.yaml 失败"
        return 1
    }

    # 步骤 17.2: 等待 otel OpenTelemetryCollector 状态副本数收敛
    log_info "步骤 17.2: 等待 otel OpenTelemetryCollector status.scale.statusReplicas=1/1"
    kubectl wait "opentelemetrycollector/otel" \
        -n "${JAEGER_NS}" \
        --for=jsonpath='{.status.scale.statusReplicas}'=1/1 \
        --timeout=180s || {
        log_error "等待 otel OpenTelemetryCollector status.scale.statusReplicas=1/1 失败"
        return 1
    }

    # 步骤 18: 等待 otel collector deployment 就绪
    log_info "步骤 18: 等待 OpenTelemetry Collector 就绪"
    runme run install-tracing-opensearch:wait-otel-collector-rollout || {
        log_error "等待 OpenTelemetry Collector 就绪失败"
        return 1
    }

    # 步骤 18.1: 校验 Operator 已为 Collector 创建 RBAC（k8s_attributes 依赖）
    log_info "步骤 18.1: 校验 Collector 的 ClusterRole 与 ClusterRoleBinding"
    local rbac_output
    rbac_output=$(_run_strict install-tracing-opensearch:verify-otel-collector-rbac 2>&1) || {
        log_error "Collector 的 RBAC 资源不存在"
        log_error "输出: $rbac_output"
        return 1
    }
    if ! __cmp_lines "$rbac_output" "$(cat <<EOF
+ otel-${JAEGER_NS}-cluster-role
+ otel-${JAEGER_NS}-collector
EOF
)"; then
        log_error "Collector 的 RBAC 校验失败"
        log_error "实际输出: $rbac_output"
        return 1
    fi
    log_success "Collector 的 RBAC 校验通过"

    # 步骤 19: 部署 telemetrygen 生成测试 trace（内含 wait/delete）
    # --skip-telemetrygen 时跳过：用于 mesh 等仅需安装调用链组件、由
    # 业务流量产生 trace 而不依赖 telemetrygen 验证的编排场景。
    if [ "${SKIP_TELEMETRYGEN:-false}" = "true" ]; then
        log_warn "SKIP_TELEMETRYGEN=true，跳过步骤 19 telemetrygen 端到端验证"
    else
        log_info "步骤 19: 部署 telemetrygen 生成测试 trace"
        _deploy_telemetrygen "${TRACING_TELEMETRYGEN_TEST_DURATION_1:-30s}" || {
            log_error "telemetrygen 端到端验证失败"
            return 1
        }
    fi

    # 步骤 19.1: 调用链查询验证（默认关闭，TRACING_VERIFY_TRACE_QUERY=true 时执行）
    #
    # 上面的步骤只能证明「装起来了」：集群插件就绪、Jaeger 与 OTel Collector 的
    # Deployment 滚动完成、Ingress 拿到地址。但 jaeger.yaml 里最容易配错的
    # jaeger_storage（存储地址 / 索引前缀 / 凭据）与 jaeger_query 的 base_path，
    # 以及 rollover / ISM 建出来的读别名，配错时上面这些照样全绿，
    # 只有真查一次 Jaeger Query API 才会暴露。
    # 具体断言（services → operations → trace-summaries，整轮重试直到查到足够的调用链）
    # 见 docs-runme-tests/projects/tracing/trace-query.sh，两篇安装文档共用同一套逻辑。
    # SPM 的 spanmetrics 指标不在本验证范围内（走的是 monitoring 存储），但 SPM 章节
    # 重新部署的那批 telemetrygen 会在步骤 27.1 再验一次调用链。
    #
    # 查两次，覆盖两条不同的通路：
    #   - 服务 jaeger：Jaeger 自身的调用链，跳过 telemetrygen 时也一定有，用它保证
    #     无论怎么编排都至少验一次「写得进、查得出」；
    #   - 服务 telemetrygen.<命名空间>：只在真跑过 telemetrygen 时查，走的是业务侧 span 经
    #     OTel Collector → Jaeger → 存储的完整通路——正是文档 Verification 里
    #     「在 Service 下拉框选 telemetrygen 再 Find Traces」那一步的自动化。
    _verify_trace_query || return 1
    if [ "${SKIP_TELEMETRYGEN:-false}" != "true" ]; then
        _verify_trace_query "telemetrygen.${JAEGER_NS}" || return 1
    fi

    # 步骤 20-27:（可选）Service Performance Monitoring (SPM) 章节
    # SPM 需 ACP monitoring，默认跳过；设置 TRACING_TEST_SPM=true 启用。
    if [ "${TRACING_TEST_SPM:-true}" = "true" ]; then
        _test_spm || return 1
    else
        log_warn "跳过 SPM 章节测试（未设置 TRACING_TEST_SPM=true）"
    fi

    log_success "=========================================="
    retry_command 'tracing_verify_images oauth2-proxy "$JOAUTH2_PROXY_IMAGE"' 30 5 || return 1
    log_success "Alauda Container Platform Distributed Tracing 安装测试 (OpenSearch) 完成，所有验证通过！"
    log_success "=========================================="
    return 0
}
