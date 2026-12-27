#!/usr/bin/env bash
# SPM 多副本（高可用）验证公共逻辑。
#
# 被 runme-test_spm-ha-elasticsearch.sh / runme-test_spm-ha-opensearch.sh 复用。
# 多副本验证与存储后端（ES/OS）无关，故两者共享同一套逻辑，仅入口测试函数名不同。
#
# 设计要点：本脚本**不修改、也不依赖任何 mdx runme 代码块**。它在「已按安装文档启用 SPM
# （新方案：前置 otel 用 load_balancing(routing_key=service) → Jaeger 内跑 span_metrics）」的
# 环境之上，直接通过 kubectl 扩容、部署多 service telemetrygen、并逐个 Jaeger 副本校验
# 「单写入者」：每个 service 只被一个 Jaeger 副本聚合 spanmetrics，指标不碎片、不重复。
#
# 参见手册：distributed-tracing-docs/.helper/ops/spanmetrics-ha-verification.md

# 复用 tracing 项目公共函数 tracing_telemetrygen_image（telemetrygen 镜像解析）。
# 经 docs-runme-tests/run.sh 运行时，引擎对 --project tracing 已自动 source 该文件；
# 此处在直接 source 本文件的场景下补充加载，FRAMEWORK_ROOT 未注入时跳过。
[ -n "${FRAMEWORK_ROOT:-}" ] && [ -f "$FRAMEWORK_ROOT/projects/tracing/project.sh" ] \
    && source "$FRAMEWORK_ROOT/projects/tracing/project.sh"

# ── 可调参数（均带默认值，与安装文档默认一致）─────────────────────────────────
JAEGER_NS="${JAEGER_NS:-jaeger-system}"               # Jaeger 命名空间
JAEGER_INSTANCE_NAME="${JAEGER_INSTANCE_NAME:-jaeger}" # Jaeger 实例名
SPM_HA_REPLICAS="${SPM_HA_REPLICAS:-2}"               # 扩容目标副本数
SPM_HA_SVC_COUNT="${SPM_HA_SVC_COUNT:-6}"             # 测试 service 数量
SPM_HA_TG_DURATION="${SPM_HA_TG_DURATION:-30s}"       # 每个 telemetrygen 发送时长

# 前置检查：确认当前为新方案 SPM 拓扑。
# otel 实例不存在视为「环境未安装」→ 由调用方 skip；存在但配置不符 → 失败。
_spm_ha_precheck() {
    local rk connectors
    # 先查新名 load_balancing（collector v0.158.0+ 正式名），查不到再回退旧别名 loadbalancing
    rk=$(kubectl -n "$JAEGER_NS" get opentelemetrycollector otel \
        -o jsonpath='{.spec.config.exporters.load_balancing.routing_key}' 2>/dev/null)
    [ -z "$rk" ] && rk=$(kubectl -n "$JAEGER_NS" get opentelemetrycollector otel \
        -o jsonpath='{.spec.config.exporters.loadbalancing.routing_key}' 2>/dev/null)
    connectors=$(kubectl -n "$JAEGER_NS" get opentelemetrycollector "$JAEGER_INSTANCE_NAME" \
        -o jsonpath='{.spec.config.connectors}' 2>/dev/null)

    if [ "$rk" != "service" ]; then
        log_error "前置 otel 未配置 load_balancing(routing_key=service)，当前值: '${rk}'"
        return 1
    fi
    # glob 同时兼容新名 span_metrics（Jaeger v2.20.0+ 正式名）与旧别名 spanmetrics
    case "$connectors" in
        *span*metrics*) ;;
        *) log_error "Jaeger 实例 '${JAEGER_INSTANCE_NAME}' 未配置 span_metrics connector"; return 1 ;;
    esac
    log_success "前置检查通过：otel load_balancing(routing_key=service) + jaeger span_metrics"
    return 0
}

# 扩容 otel 与 jaeger 到指定副本数（修改 CR 的 spec.replicas，由 Operator 同步到 Deployment）
_spm_ha_scale() {
    local n="$1"
    log_info "扩容 otel 与 ${JAEGER_INSTANCE_NAME} 到 ${n} 副本"
    kubectl -n "$JAEGER_NS" patch opentelemetrycollector otel \
        --type=merge -p "{\"spec\":{\"replicas\":${n}}}" || return 1
    kubectl -n "$JAEGER_NS" patch opentelemetrycollector "$JAEGER_INSTANCE_NAME" \
        --type=merge -p "{\"spec\":{\"replicas\":${n}}}" || return 1
    log_info "等待两个 Deployment 滚动完成"
    kubectl -n "$JAEGER_NS" rollout status deployment/otel-collector --timeout=180s || return 1
    kubectl -n "$JAEGER_NS" rollout status "deployment/${JAEGER_INSTANCE_NAME}-collector" --timeout=180s || return 1
    return 0
}

# Deployment 就绪时，各 OTel 的 DNS 解析结果可能还停留在扩容前。
# 等每个副本都发现全部 Jaeger 后端再发流量，避免同一服务在采样期间重新分片。
_spm_ha_backends_ready() {
    local expected="$1" pods pod metrics count seen=0
    pods=$(kubectl -n "$JAEGER_NS" get pod -l app.kubernetes.io/name=otel-collector \
        --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}') || return 1
    for pod in $pods; do
        metrics=$(kubectl get --request-timeout=10s \
            --raw "/api/v1/namespaces/${JAEGER_NS}/pods/${pod}:8888/proxy/metrics") || return 1
        count=$(awk '/^(otelcol_)?loadbalancer_num_backends\{.*resolver="dns"/ {print $2}' <<< "$metrics")
        log_info "OTel ${pod} 发现的 Jaeger 后端数: ${count:-未知}/${expected}"
        [ "$count" = "$expected" ] || return 1
        seen=$((seen + 1))
    done
    [ "$seen" -eq "$expected" ]
}

_spm_ha_wait_backends() {
    local attempt
    for attempt in $(seq 1 24); do
        _spm_ha_backends_ready "$1" && return 0
        if [ "$attempt" -lt 24 ]; then sleep 5; fi
    done
    log_error "等待 $1 个 OTel 副本各自发现 $1 个 Jaeger 后端超时"
    return 1
}

# 部署 count 个不同 service 的 telemetrygen，统一发往前置 otel，并等待发送完成
_spm_ha_deploy_telemetrygen() {
    local count="$1" image i
    # 解析 telemetrygen 有效镜像（公共函数见 docs-runme-tests/projects/tracing/project.sh）
    image=$(tracing_telemetrygen_image) || { log_error "解析 telemetrygen 镜像失败"; return 1; }
    log_info "部署 ${count} 个 telemetrygen（service: spm-ha-svc-0..$((count - 1))，镜像: ${image}）"
    for i in $(seq 0 $((count - 1))); do
        kubectl -n "$JAEGER_NS" delete pod "tg-svc-$i" --ignore-not-found >/dev/null 2>&1
        kubectl apply -f - >/dev/null <<EOF || return 1
apiVersion: v1
kind: Pod
metadata:
  name: tg-svc-$i
  namespace: ${JAEGER_NS}
spec:
  restartPolicy: Never
  containers:
    - name: telemetrygen
      image: ${image}
      args:
        - traces
        - --otlp-endpoint=otel-collector.${JAEGER_NS}.svc.cluster.local:4317
        - --otlp-insecure
        - --duration=${SPM_HA_TG_DURATION}
        - --rate=10
        - --service=spm-ha-svc-$i
        - --workers=1
EOF
    done
    log_info "等待全部 telemetrygen 发送完成"
    for i in $(seq 0 $((count - 1))); do
        kubectl -n "$JAEGER_NS" wait --for=jsonpath='{.status.phase}'=Succeeded \
            "pod/tg-svc-$i" --timeout=120s >/dev/null 2>&1 || {
            log_error "telemetrygen tg-svc-$i 未在预期时间内完成"
            return 1
        }
    done
    log_success "${count} 个 service 的测试流量发送完成"
    return 0
}

# 识别 service 名后缀：前置 otel 的 traces pipeline 含 transform/service-ns 时，service 被改名为
# <service>.<JAEGER_NS>（load_balancing 也按改名后的名字分流），否则保持原名。
# 输出供 grep -E 使用的后缀正则（可能为空）。
_spm_ha_svc_suffix_re() {
    local procs
    procs=$(kubectl -n "$JAEGER_NS" get opentelemetrycollector otel \
        -o jsonpath='{.spec.config.service.pipelines.traces.processors}' 2>/dev/null)
    case "$procs" in
        *transform/service-ns*) printf '\\.%s' "${JAEGER_NS//./\\.}" ;;
    esac
}

# 读取单个 Jaeger pod 的 :8889 指标，输出其聚合的 spm-ha-svc-N 列表（每行一个，去重）。
# 走 apiserver 的 pods/proxy 同步读取，不用 port-forward：后者要在固定时间窗内起监听，
# 执行机慢时读空（ACP-58952）。读取失败返回非 0，由调用方记录。
# 只认带预期后缀的名字：未带后缀的（k8s_attributes 尚未识别新 Pod 时的个别 span）是另一个
# 路由 key，不计入，避免误判跨副本重复。
_spm_ha_pod_services() {
    local pod="$1" suffix_re="$2" out
    out=$(kubectl get --request-timeout=20s \
        --raw "/api/v1/namespaces/${JAEGER_NS}/pods/${pod}:8889/proxy/metrics" 2>/dev/null) || return 1
    printf '%s' "$out" | grep -oE "service_name=\"spm-ha-svc-[0-9]+${suffix_re}\"" \
        | sed -E 's/.*"(spm-ha-svc-[0-9]+)[^"]*"/\1/' | sort -u
    return 0
}

# 单次收集逐副本 service 并校验。
# 返回: 0=完整通过(读取全部副本，服务集合完整且无重复)；2=无重复但不完整；1=发现跨副本重复(失败)
_spm_ha_collect_once() {
    local count="$1" pods pod services all="" dup expected read_ok=0 replicas=0
    pods=$(kubectl -n "$JAEGER_NS" get pod -l app.kubernetes.io/name=jaeger-collector \
        --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}') || return 2
    for pod in $pods; do
        replicas=$((replicas + 1))
        if services=$(_spm_ha_pod_services "$pod" "$__SPM_HA_SUFFIX_RE"); then
            read_ok=$((read_ok + 1))
            log_info "  副本 ${pod} 聚合 service: [${services//$'\n'/ }]"
            all+="$services"$'\n'
        else
            log_warn "  副本 ${pod} 的 :8889 指标读取失败（pods/proxy）"
        fi
    done

    all=$(printf '%s' "$all" | sed '/^$/d' | sort)
    dup=$(printf '%s\n' "$all" | uniq -d)
    if [ -n "$dup" ]; then
        log_error "以下 service 同时出现在多个 Jaeger 副本（违反单写入者，指标会碎片化/重复）:"
        printf '%s\n' "$dup" | while read -r s; do [ -n "$s" ] && log_error "    - $s"; done
        return 1
    fi
    if [ "$replicas" -ne "$SPM_HA_REPLICAS" ] || [ "$read_ok" -ne "$replicas" ]; then
        log_warn "预期 ${SPM_HA_REPLICAS} 个 Jaeger 副本，运行中 ${replicas} 个，读到指标 ${read_ok} 个"
        return 2
    fi
    expected=$(seq 0 $((count - 1)) | sed 's/^/spm-ha-svc-/' | sort)
    [ "$all" = "$expected" ] && return 0
    log_warn "本轮采集到的服务为 [${all//$'\n'/ }]"
    return 2
}

# 校验单写入者（带重试，容忍 spanmetrics flush 延迟）
_spm_ha_verify_single_writer() {
    local count="$1" attempt rc
    for attempt in $(seq 1 8); do
        log_info "校验单写入者（第 ${attempt} 次；目标 ${count} 个 service 各落唯一副本）"
        rc=0
        _spm_ha_collect_once "$count" || rc=$?
        if [ "$rc" -eq 0 ]; then
            log_success "单写入者验证通过：${count} 个 service 各自仅被一个 Jaeger 副本聚合，指标无碎片、无重复"
            return 0
        fi
        if [ "$rc" -eq 1 ]; then
            log_error "单写入者验证失败：存在跨副本重复的 service"
            return 1
        fi
        if [ "$attempt" -lt 8 ]; then
            log_warn "副本或服务指标不完整，等待 10 秒后重试"
            sleep 10
        fi
    done
    log_error "单写入者验证超时，未在同一轮从全部副本核对完整的 ${count} 个服务"
    return 1
}

# 主验证流程（backend 仅用于日志）
_spm_ha_run() {
    local backend="$1"
    log_header "SPM 多副本（HA）验证 [${backend}] —— 目标副本数 ${SPM_HA_REPLICAS}、service 数 ${SPM_HA_SVC_COUNT}"

    if ! kubectl -n "$JAEGER_NS" get opentelemetrycollector otel >/dev/null 2>&1; then
        skip_test_env "未检测到 ${JAEGER_NS}/otel，环境未安装 SPM，跳过多副本验证"
        return 0
    fi
    _spm_ha_precheck || return 1
    __SPM_HA_SUFFIX_RE="$(_spm_ha_svc_suffix_re)"
    if [ -n "$__SPM_HA_SUFFIX_RE" ]; then
        log_info "otel 含 transform/service-ns，Jaeger 中的 service 名为 spm-ha-svc-N.${JAEGER_NS}"
    fi
    _spm_ha_scale "$SPM_HA_REPLICAS" || { log_error "扩容失败"; return 1; }
    _spm_ha_wait_backends "$SPM_HA_REPLICAS" || return 1
    _spm_ha_deploy_telemetrygen "$SPM_HA_SVC_COUNT" || return 1
    _spm_ha_verify_single_writer "$SPM_HA_SVC_COUNT" || return 1

    log_success "SPM 多副本验证完成 [${backend}]：扩到 ${SPM_HA_REPLICAS} 副本后 span-metrics 指标正确"
    return 0
}

# 清理：删除 telemetrygen pod，并缩容回单副本
_spm_ha_cleanup() {
    local i
    for i in $(seq 0 $((SPM_HA_SVC_COUNT - 1))); do
        kubectl -n "$JAEGER_NS" delete pod "tg-svc-$i" --ignore-not-found >/dev/null 2>&1
    done
    kubectl -n "$JAEGER_NS" patch opentelemetrycollector otel \
        --type=merge -p '{"spec":{"replicas":1}}' >/dev/null 2>&1
    kubectl -n "$JAEGER_NS" patch opentelemetrycollector "$JAEGER_INSTANCE_NAME" \
        --type=merge -p '{"spec":{"replicas":1}}' >/dev/null 2>&1
    log_success "已删除 telemetrygen 并缩容回单副本"
    return 0
}
