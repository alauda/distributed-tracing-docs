#!/usr/bin/env bash
# 离线验证每轮必须覆盖全部副本和指定的服务集合。
set -euo pipefail
unset FRAMEWORK_ROOT
source "$(dirname "$0")/../docs/en/installing/_spm-ha-common.sh"
export SPM_HA_REPLICAS=2
__SPM_HA_SUFFIX_RE=''
log_info() { :; }
log_warn() { :; }
log_error() { :; }
retried=false
sleep() { retried=true; }

kubectl() {
    if [ "$scenario" = missing_pod ]; then echo pod1; else echo 'pod1 pod2'; fi
}
_spm_ha_pod_services() {
    case "$scenario:$1" in
        partial:pod2) return 0 ;;
        duplicate:pod2) echo spm-ha-svc-0 ;;
        wrong_id:pod2) echo spm-ha-svc-2 ;;
        unreadable:pod2) return 1 ;;
        unreadable:pod1|missing_pod:pod1) printf 'spm-ha-svc-0\nspm-ha-svc-1\n' ;;
        delayed:pod2) if [ "$retried" = true ]; then echo spm-ha-svc-1; fi ;;
        *:pod1) echo spm-ha-svc-0 ;;
        *:pod2) echo spm-ha-svc-1 ;;
    esac
}

log_success() { :; }
for scenario in complete delayed; do
    _spm_ha_verify_single_writer 2 || exit 1
done
for scenario in partial duplicate wrong_id unreadable missing_pod; do
    if _spm_ha_verify_single_writer 2; then
        echo "不应通过 $scenario" >&2
        exit 1
    fi
done
echo "SPM 多副本单写入者校验通过"
