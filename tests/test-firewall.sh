#!/usr/bin/env bash
# 离线跑真实菜单和事务 jq, 不调用系统服务或写入实际配置。
# shellcheck disable=SC1091,SC2329
set -eu
cd "$(dirname "$0")/.."
. lib/00-common.sh
. lib/30-geo.sh

base='{"outbounds":[{"protocol":"blackhole"},{"protocol":"freedom","tag":"direct","settings":{"domainStrategy":"AsIs"}},{"protocol":"direct","tag":"other"}],"routing":{"rules":[]}}'
config=$base
supported=yes
writes=0
_config_edit_preflight() { :; }
_config_jq() { jq "$@" <<< "$config"; }
_xray_supports() { [[ "$1" == firewall && "$supported" == yes ]]; }
_mutate_config() {
    local next
    [[ $1 == --require-capability ]] && _xray_supports "$2" || return 1
    shift 2
    next=$(_config_jq -c "$@") || return 1
    config=$next
    writes=$((writes + 1))
}
menu() { _firewall_menu <<< "$1" >/dev/null; }
verify() { _config_jq -e "$1" >/dev/null || { echo "FAIL: $1" >&2; exit 1; }; }
reject() { if "$@" >/dev/null 2>&1; then echo "FAIL: $1 应拒绝" >&2; exit 1; fi; }
snapshot() { _config_jq -c "${FIREWALL_VIEW_JQ}fw_view[0]"; }

supported=no
reject menu $'1\n2\n\n443\ntcp\ny\n0'
supported=yes
menu $'1\n1\n2\n\n443\ntcp\nn\n0'
[[ $writes == 0 ]]
menu $'1\n2\n\n80-443\ntcp\ny\n3\n1.1.1.1\n443\ntcp\ny\n0'
verify '.outbounds[1].settings.firewall == [{action:"block",port:"80-443",network:"tcp"},{action:"allow",ip:["1.1.1.1"],port:"443",network:"tcp"}]'
_firewall_menu <<< $'1\n0' | grep -F '"action":"allow"' >/dev/null
menu $'1\n5\n2\n1\ny\n6\n2\nwarning\ny\n0'
verify '.outbounds[1].settings.firewall | .[0].action == "allow" and .[1].logLevel == "warning"'
[[ $writes == 4 ]]
old=$(snapshot)
reject _firewall_edit "$old" 6 <<< $'1\ninfo\ny'
reject _firewall_edit "$old" 6 <<< $'2\nwarn\ny'
reject _firewall_edit "$old" 5 <<< $'1\n3\ny'
reject _firewall_edit "$old" 4 <<< $'999999999999999999999\ny'
supported=no
reject _firewall_edit "$old" 7 <<< y
supported=yes
[[ $writes == 4 ]]
menu $'1\n5\n1\n2\ny\n4\n2\ny\n0'
verify '.outbounds[1].settings.firewall | length == 1 and .[0].logLevel == "warning"'
reject _firewall_commit "$old" '[]'
menu $'1\n7\ny\n0'
verify ". == $base"
menu $'2\n2\nfc00::/7\n\nudp\ny\n0'
verify '.outbounds[2].settings.firewall == [{action:"block",ip:["fc00::/7"],network:"udp"}]'
menu $'2\n4\n1\ny\n0'
verify '.outbounds[2].settings | has("firewall") | not'

for ip in '' 0.0.0.0/0 8.0.0.0/6 127.0.0.1 169.254.169.254 192.52.193.1 ::/0 ::ffff:127.0.0.1 fc00::/7 2001:db8::1 '!1.1.1.1' geoip:cn; do
    reject _firewall_add allow <<< "$ip"$'\n443\ntcp'
done
for ip in 2001:4:112::/48 2001:4:112::1 2001:4:112:1::/64; do
    _firewall_add allow <<< "$ip"$'\n443\ntcp' >/dev/null
done
for ip in 2001:4:111::/48 2001:4:113::/48 2001:4:112::/47; do
    reject _firewall_add allow <<< "$ip"$'\n443\ntcp'
done
_firewall_add allow <<< $'2606:4700::/32\n\n' >/dev/null
for port in 0 65536 90-80 01 1-2-3; do
    reject _firewall_add block <<< $'\n'"$port"$'\ntcp'
done
reject _firewall_add block <<< $'\n\n'
reject _firewall_add block <<< $'\n80\nsctp'
config=$(jq -c '.outbounds[1].settings.finalRules = [{action:"block",ip:["203.0.113.8"]}]' <<< "$base")
reject _firewall_edit "$(snapshot)" 2 <<< $'\n443\ntcp\ny'
menu $'1\n7\ny\n0'
verify ". == $base"
config=$(_config_jq -c '.outbounds[1].streamSettings.sockopt.dialerProxy = "other"')
reject _firewall_edit "$(snapshot)" 2 <<< $'\n443\ntcp\ny'
config=$(jq -c '.outbounds += [{protocol:"vless",settings:{reverse:{tag:"rev"}}}]' <<< "$base")
reject _firewall_edit "$(snapshot)" 3 <<< $'1.1.1.1\n443\ntcp\ny'
config=$(jq -c '.outbounds[1].settings.firewall = [{action:"block"},{action:"allow"}]' <<< "$base")
reject _firewall_edit "$(snapshot)" 4 <<< $'1\ny'
reject _firewall_edit "$(snapshot)" 5 <<< $'2\n1\ny'
menu $'1\n4\n2\ny\n0'
verify '.outbounds[1].settings.firewall == [{action:"block"}]'
config=$(jq -c --arg tag "$XRAY_BLOCK_TAG" '.outbounds[1].tag = $tag | .outbounds[1].settings.firewall = [{action:"block",ip:["203.0.113.8"]}]' <<< "$base")
before_guard=$config
guard_writes=$writes
reject _firewall_edit "$(snapshot)" 2 <<< $'\n443\ntcp\ny'
reject _firewall_edit "$(snapshot)" 7 <<< y
[[ $config == "$before_guard" && $writes == "$guard_writes" ]]
config=$(jq -c '.outbounds[1].settings.finalRules = [{action:"block"}]' <<< "$base")
before_guard=$config
reject _firewall_edit "$(snapshot)" 7 <<< y
[[ $config == "$before_guard" ]]
config=$(jq -c '.outbounds[1].settings.firewall = [] | .outbounds[1].settings.finalRules = [{action:"block"}]' <<< "$base")
_firewall_edit "$(snapshot)" 7 <<< y >/dev/null
verify '.outbounds[1].settings == {domainStrategy:"AsIs"}'
config=$(jq -c '.outbounds[1].settings.firewall = [{action:"block",ip:["203.0.113.8"]},{action:"block"}]' <<< "$base")
menu $'1\n4\n1\ny\n0'
verify '.outbounds[1].settings.firewall == [{action:"block"}]'

echo 'PASS - Freedom Firewall 菜单、能力检查、默认策略、并发保护及规则变更'
