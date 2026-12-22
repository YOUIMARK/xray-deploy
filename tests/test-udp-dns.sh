#!/usr/bin/env bash
# 离线模拟核心能力与写入事务, 用实际 jq 过滤器校验最终配置。
# shellcheck disable=SC2329
set -eu
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$ROOT/lib/00-common.sh"
. "$ROOT/lib/30-geo.sh"

_config_edit_preflight() { :; }
_dns_summary() { printf 'localhost|'; }
_xray_supports() { [[ "$1" == udp_dns && "$available" == 1 ]]; }
_mutate_config() {
    path=plain
    if [[ $1 == --require-capability ]]; then
        path=checked
        [[ $2 == udp_dns && $locked == 1 ]] || return 1
        shift 2
    fi
    result=$(jq -c "$@" <<< '{"dns":{"queryStrategy":"UseIP","servers":["localhost"]}}')
}

check() {
    local available=$1 locked=$2 input=$3 expected_path=$4 expected=$5
    local path=none result='' rc=0
    _dns_set_servers <<< "$input" >/dev/null 2>&1 || rc=$?
    if [[ "$path" != "$expected_path" || "$rc" != "${6:-0}" || "$result" != "$expected" ]]; then
        printf 'FAIL %q: path=%s rc=%s result=%s\n' "$input" "$path" "$rc" "$result" >&2
        exit 1
    fi
}

check 0 0 1 plain '{"dns":{"queryStrategy":"UseIP","servers":["1.1.1.1"]}}'
check 0 0 $'5\n8.8.8.8,https://example.org/dns-query,tcp://1.1.1.1,quic://dns.example\ny\nn\ny' plain \
    '{"dns":{"queryStrategy":"UseIP","servers":["8.8.8.8","https+local://example.org/dns-query","tcp://1.1.1.1","quic+local://dns.example"]}}'
check 0 0 $'5\nudp://1.1.1.1' none '' 1
check 0 0 $'5\n8.8.8.8,UDP+LOCAL://1.1.1.1' none '' 1
check 1 1 $'2\ny' checked '{"dns":{"queryStrategy":"UseIP","servers":["udp+local://8.8.8.8"]}}'
check 1 1 $'1\n' plain '{"dns":{"queryStrategy":"UseIP","servers":["1.1.1.1"]}}'
check 1 1 $'5\nudp://dns.example:5353\nn' checked '{"dns":{"queryStrategy":"UseIP","servers":["udp://dns.example:5353"]}}'
check 1 1 $'5\n::1， udp://[::1]:5353,udp+local://dns.example,8.8.8.8\ny\nY\nn' checked \
    '{"dns":{"queryStrategy":"UseIP","servers":["udp+local://[::1]","udp+local://[::1]:5353","udp+local://dns.example","8.8.8.8"]}}'
check 1 1 $'5\nudp://1.1.1.1' none ''
check 1 0 $'5\nudp+local://1.1.1.1' checked '' 1
for invalid in 'udp://' 'udp://::1' 'udp://[::1]:0' 'udp+local://1.2.3.999' 'udp://dns.example:65536' 'udp://dns.example/query'; do
    check 1 1 $'5\n'"$invalid" none '' 1
done
printf 'PASS - UDP DNS (16)\n'
