#!/usr/bin/env bash
# 离线回归。读取真实文档代码块，集群操作全部由本地函数模拟。
set -eo pipefail
cd "$(dirname "$0")/../.."
FRAMEWORK_ROOT=${FRAMEWORK_ROOT:-$PWD/../docs-runme-tests}
source docs/en/uninstalling/runme-test_uninstalling-distributed-tracing.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
: > "$work/actions"
runme() {
    [[ "$1" == print ]] || return 1
    command runme "$@"
}
kubectl() {
    case "$*" in
        "get namespace jaeger-system") return 0 ;;
        "get opentelemetrycollectors.opentelemetry.io -A -o json")
            echo query >> "$work/actions"
            [[ "$data" != denied ]] || return 1
            printf '%s\r\n' "$data" ;;
        *) return 1 ;;
    esac
}
_delete_and_verify() { echo "$2" >> "$work/actions"; }
_in_otel_repo() { echo crds >> "$work/actions"; }
SKIP_CLUSTER_PLUGIN=true
SKIP_OPERATOR_AND_CRDS=false
TRACING_SKIP_PROCESSOR_RBAC=false
OTEL_REPO_ROOT=$PWD
for data in denied '{}' '{"items":[{"metadata":{"namespace":"demo","name":"otel","finalizers":["cleanup"]}}]}'; do
    if test_uninstalling_distributed_tracing 2>"$work/errors"; then exit 1; fi
done
grep -F 'demo/otel finalizers=["cleanup"]' "$work/errors"
[[ $(grep -c '^query$' "$work/actions") == 3 ]]
if grep -Eq 'rbac|subscription|crds' "$work/actions"; then exit 1; fi
: > "$work/actions"
SKIP_OPERATOR_AND_CRDS=true
test_uninstalling_distributed_tracing
if grep -Eq 'query|rbac|subscription|crds' "$work/actions"; then exit 1; fi
SKIP_OPERATOR_AND_CRDS=false
data='{"items":[]}'
test_uninstalling_distributed_tracing
tail -4 "$work/actions" | diff -u - <(printf '%s\n' query uninstall-tracing:delete-operator-rbac uninstall-tracing:delete-otel-subscription crds)
