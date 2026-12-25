#!/usr/bin/env bash
# 默认离线测试。传入 stable|main 和核心路径时, 对同一组配置运行真实能力探测。
# shellcheck disable=SC2329
set -eu
cd "$(dirname "$0")/.."
. lib/00-common.sh
. lib/20-xray-core.sh
. lib/30-geo.sh
. lib/50-nodes.sh
. lib/52-outbounds.sh
TMP=$(mktemp -d)
trap 'rm -rf "${TMP:?}"' EXIT
CONFIG_DIR=$TMP/confs
mkdir "$CONFIG_DIR"
file=$CONFIG_DIR/test.json
reject() { if "$@" >/dev/null 2>&1; then echo "应拒绝: $*" >&2; exit 1; fi; }
check_config() {
    printf '%s\n' "$2" > "$file"
    if [[ $1 == all || $1 == "$flavor" ]]; then
        _xray_preflight "$XRAY_BIN" v26.11.9
    else
        reject _xray_preflight "$XRAY_BIN" v26.11.9
    fi
    [[ $(cat "$file") == "$2" ]]
}
exercise() {
    check_config all '{"version":{"min":"26.10.31","max":""},"outbounds":[{"protocol":"freedom"},{"protocol":"blackhole"}],"dns":{"servers":["8.8.8.8",{"address":"tcp+local://example.org"}]}}'
    check_config all '{"outbounds":[{"protocol":"vless","settings":{"address":"example.org","id":"test"}},{"protocol":"dns","settings":{"servers":[]}}]}'
    check_config stable '{"outbounds":[{"protocol":"vmess","settings":{"vnext":[]}}]}'
    check_config stable '{"outbounds":[{"protocol":"vless","mux":{"enabled":true}}]}'
    check_config all '{"outbounds":[{"protocol":"vless","mux":{"enabled":false,"concurrency":8}}]}'
    check_config main '{"outbounds":[{"protocol":"freedom","settings":{"finalRules":[{"action":"block","reply":{"type":"http"}}]}}]}'
    for protocol in http socks shadowsocks trojan; do
        check_config stable "{\"outbounds\":[{\"protocol\":\"$protocol\",\"settings\":{\"servers\":[]}}]}"
    done
    check_config main '{"outbounds":[{"protocol":"vless","settings":{"multiplex":{"maxInnerConns":8}}}]}'
    check_config main '{"dns":{"servers":[{"address":"UDP+LOCAL://1.1.1.1"}]}}'
    check_config main '{"dns":{"servers":["udp://[::1]:53"]}}'
    check_config main '{"outbounds":[{"protocol":"direct","settings":{"firewall":[{"action":"block"}]}}]}'
    check_config all '{"outbounds":[{"protocol":"freedom","settings":{"proxyProtocol":1,"finalRules":[{"action":"block","blockDelay":1}]}}]}'
    check_config none '{"version":{"min":"26.12.1"}}'
    check_config none '{"version":{"min":"26.11.9.1"}}'
    check_config all '{"version":{"min":"26.11.9.0","max":"26.11.9"}}'
    check_config none '{"version":{"max":"26.11.8"}}'
    check_config none '{"outbounds":[{"protocol":"freedom","settings":{"finalRules":[{"action":"allow","blockDelay":1}]}}]}'
    _xray_preflight "$XRAY_BIN" v26.10.31
    check_config all '{"outbounds":[{"protocol":"freedom","settings":{"finalRules":[{"action":"block","delay":1}]}}]}'
    reject _xray_preflight "$XRAY_BIN" v26.10.31
    check_config none '{bad json'
}
if [[ $# == 2 ]]; then
    flavor=$1 XRAY_BIN=$2
    [[ -x $XRAY_BIN && ( $flavor == stable || $flavor == main ) ]]
    mkdir "$TMP/foreign"
    printf '{bad json' > "$TMP/foreign/broken.json"
    export XRAY_LOCATION_CONFDIR="$TMP/foreign"
    exercise
    check_config stable '{"inbounds":[{"streamSettings":{"finalmask":{"quicParams":{"brutalUp":"512kbps"}}}}]}'
    check_config all '{"outbounds":[{"streamSettings":{"finalmask":{"quicParams":{"brutalDown":"524288bps"}}},"protocol":"hysteria"}]}'
    link='hysteria2://pass@hy.example.com:443?sni=hy.example.com&up=0.5&down=0.5'
    _outbound_parse_batch "${link//0.5/0.524288}"
    if [[ $flavor == main ]]; then
        reject _outbound_parse_batch "$link"
        [[ $_OB_ERR == *524.288* ]]
        _xray_supports decimal_brutal
    else
        reject _xray_supports decimal_brutal
        _outbound_parse_batch "$link"
    fi
    # 跑实际菜单、双锁、备份及分片事务。用核心配置检查代替服务重启。
    DEPLOY_DIR=$TMP STATE_DIR=$TMP/state BACKUP_DIR=$TMP/backup NODES_DIR=$TMP/nodes
    CONFIG_DIR=$DEPLOY_DIR/integration
    mkdir -p "$CONFIG_DIR" "$STATE_DIR" "$NODES_DIR"
    _deploy_lock_root() { printf '%s' "$TMP/locks"; }
    _reset_journal_path() { printf '%s' "$TMP/reset"; }
    _restart_xray_verified() { "$XRAY_BIN" run -test -confdir "$CONFIG_DIR" </dev/null >/dev/null 2>&1; }
    _config_write_merged '{"outbounds":[{"protocol":"freedom","tag":"direct"}]}'
    if [[ $flavor == main ]]; then
        _firewall_menu <<< $'1\n2\n\n443\ntcp\ny\n0' >/dev/null
        _dns_set_servers <<< $'5\nudp://1.1.1.1,::1\nn\ny' >/dev/null
        _config_jq -e '.dns.servers == ["udp://1.1.1.1","udp+local://[::1]"] and
            .outbounds[0].settings.firewall == [{action:"block",port:"443",network:"tcp"}]' >/dev/null
        before=$(_config_merged)
        reject _outbound_commit '[{"tag":"stale","protocol":"hysteria","streamSettings":{"finalmask":{"quicParams":{"brutalUp":"512kbps"}}}}]'
        [[ $before == "$(_config_merged)" ]]
        cp -r "$BACKUP_DIR/confs.lastbak" "$TMP/known-good"
        reject _mutate_config --require-capability firewall 'error("过期快照")'
        diff -r "$TMP/known-good" "$BACKUP_DIR/confs.lastbak"
        reject _mutate_config --require-capability firewall '.outbounds[0].settings.firewall = [{action:"invalid"}]'
        [[ $before == "$(_config_merged)" ]]
    else
        reject _firewall_menu <<< $'1\n2\n\n443\ntcp\ny\n0'
        reject _dns_set_servers <<< $'5\nudp+local://1.1.1.1'
        [[ ! -e $BACKUP_DIR ]]
        _dns_set_servers <<< '1' >/dev/null
        _config_jq -e '.dns.servers == ["1.1.1.1"] and (.outbounds[0] | has("settings") | not)' >/dev/null
    fi
elif [[ $# == 0 ]]; then
    reject _xray_supports firewall /bin/false
    reject _xray_supports udp_dns /bin/true
    XRAY_BIN=/bin/false
    reject _hy2_bandwidth_base
    reject _hy2_brutal_rate_valid 512kbps
    reject _outbound_parse_batch 'hy2://pass@hy.example.com:443?upmbps=0.5&downmbps=0.5'
    _outbound_parse_batch 'hy2://pass@hy.example.com:443?sni=hy.example.com'
    XRAY_BIN=$TMP/mock
    _xray_supports() {
        case "$1" in
            legacy_mux|legacy_nested) [[ $flavor == stable ]] ;;
            multiplex|firewall|udp_dns) [[ $flavor == main ]] ;;
            *) return 1 ;;
        esac
    }
    for target in v26.12.22 v26.12.21; do
        printf '%s
' '{"outbounds":[{"protocol":"blackhole"}]}' > "$file"
        _xray_preflight "$XRAY_BIN" "$target"
        [[ $(cat "$file") == '{"outbounds":[{"protocol":"blackhole"}]}' ]]
    done
    _xray_supports() {
        case "$1" in
            legacy_mux|legacy_nested) [[ $flavor == stable ]] ;;
            multiplex|firewall|udp_dns) [[ $flavor == main ]] ;;
            *) return 1 ;;
        esac
    }
    for flavor in stable main; do exercise; done
    # 即便菜单此前允许, 在锁内发现核心已换回稳定版也不得进入写入。
    _with_config_lock() { local config_lock=yes; "$@"; }
    _with_core_lock() { [[ $config_lock == yes ]]; local flavor=stable; "$@"; }
    _txn_allow_config_write() { touch "$TMP/barrier"; }
    _backup_config() { touch "$TMP/write"; return 1; }
    echo '{}' > "$file"
    reject _mutate_config --require-capability firewall '.'
    reject _mutate_config --require-capability udp_dns '.'
    [[ -e $TMP/barrier && ! -e $TMP/write ]]
    _ensure_dirs() { :; }
    _xray_core_txn_recover_locked() { :; }
    _xray_core_txn_pending() { return 1; }
    _xray_core_journal_write() { touch "$TMP/journal"; return 1; }
    printf '#!/bin/sh\necho "Xray 26.10.31 (test)"\n' > "$TMP/xray"
    chmod +x "$TMP/xray"
    reject _install_or_switch_xray_locked preview "$TMP" v26.11.9
    [[ ! -e $TMP/journal ]]
    printf '#!/bin/sh\necho "Xray 26.11.9 (test)"\n' > "$TMP/xray"
    echo '{"outbounds":[{"protocol":"vless","settings":{"vnext":[]}}]}' > "$file"
    reject _install_or_switch_xray_locked preview "$TMP" v26.11.9
    [[ ! -e $TMP/journal ]]
else
    exit 2
fi
printf 'PASS - 核心切换兼容性与写入保护 (%s)\n' "${1:-离线}"
