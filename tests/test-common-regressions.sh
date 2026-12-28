#!/usr/bin/env bash
# 配置目录拆分、恢复与变更回滚回归。
# shellcheck disable=SC2329,SC2034
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/xray-common-regressions.XXXXXX") || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
command -v jq >/dev/null 2>&1 || { printf 'FAIL - jq is required\n' >&2; exit 1; }

. "${XRAY_COMMON_TEST_SOURCE:-$ROOT/lib/00-common.sh}"
. "$ROOT/lib/20-xray-core.sh"
. "$ROOT/lib/30-geo.sh"
. "$ROOT/lib/50-nodes.sh"

eval "$(declare -f _xray_supports | sed '1s/^_xray_supports/_real_xray_supports/')"

_fsync_path() { :; }
_deploy_lock_root() { printf '%s' "$TMP/locks"; }
mkdir -p "$TMP/locks"

PASS=0
FAIL=0
check() {
    local name="$1"
    shift
    if "$@"; then
        PASS=$((PASS + 1))
        printf '  ok - %s\n' "$name"
    else
        FAIL=$((FAIL + 1))
        printf '  FAIL - %s\n' "$name"
    fi
}

setup_case() {
    local name="$1"
    DEPLOY_DIR="$TMP/$name"
    CONFIG_DIR="$DEPLOY_DIR/confs"
    BACKUP_DIR="$DEPLOY_DIR/backups"
    ASSET_DIR="$DEPLOY_DIR/assets"
    STATE_DIR="$DEPLOY_DIR/state"
    NODES_DIR="$DEPLOY_DIR/nodes"
    LOG_DIR="$DEPLOY_DIR/logs"
    CERT_DIR="$DEPLOY_DIR/certs"
    BIN_DIR="$DEPLOY_DIR/bin"
    XRAY_BIN="$BIN_DIR/xray"
    rm -rf "${TMP:?}/$name"
    mkdir -p "$CONFIG_DIR" "$BACKUP_DIR/confs.lastbak"
    printf '{"version":{"min":"%s","max":""}}' "$XRAY_CORE_MIN_VERSION" > "$CONFIG_DIR/15_version.json"
}

producer_failure() (
    printf '{"log":{"loglevel":"warning"}}' > "$CONFIG_DIR/02_log.json"
    printf '{"inbounds":[]}' > "$CONFIG_DIR/07_inbounds.json"
    cp "$CONFIG_DIR/02_log.json" "$TMP/original-log"
    cp "$CONFIG_DIR/07_inbounds.json" "$TMP/original-inbounds"
    jq() {
        if [ "${1:-}" = -j ]; then
            printf 'log\0{"loglevel":"error"}\0'
            return 1
        fi
        command jq "$@"
    }
    ! _config_write_merged '{"version":{"min":"26.4.25","max":""},"log":{"loglevel":"error"}}' &&
        cmp -s "$CONFIG_DIR/02_log.json" "$TMP/original-log" &&
        cmp -s "$CONFIG_DIR/07_inbounds.json" "$TMP/original-inbounds"
)
setup_case producer
check 'split producer failure preserves live fragments' producer_failure

# 同一组新增、替换、删除操作，在每一次 rename 前注入失败。
# _config_write_merged 和 _restore_config 都必须保留完整原件并支持重试。
partial_commit() (
    local mode="$1" fail_at n=0 candidate='{"log":{"loglevel":"error"},"dns":{},"stats":{}}'
    local expected="$TMP/$mode-before" source="$BACKUP_DIR/confs.lastbak"
    printf '{"log":{"loglevel":"warning"}}' > "$CONFIG_DIR/02_log.json"
    printf '{"inbounds":[]}' > "$CONFIG_DIR/07_inbounds.json"
    printf '保留额外文件' > "$CONFIG_DIR/local.jsonc"
    cp -r "$CONFIG_DIR" "$expected" || return 1
    _config_write_merged "$candidate" "$source" || return 1
    mv() {
        n=$((n+1))
        if (( n == fail_at )); then
            touch "$TMP/injected"
            return 1
        fi
        command mv "$@"
    }
    publish() {
        if [ "$mode" = write ]; then _config_write_merged "$candidate"; else _restore_config; fi
    }
    for fail_at in 1 2 3 4 5; do
        rm -f "$TMP/injected"
        if publish >/dev/null 2>&1 || [ ! -f "$TMP/injected" ]; then return 1; fi
        diff -r "$expected" "$CONFIG_DIR" || return 1
    done
    fail_at=0
    publish >/dev/null 2>&1 || return 1
    [ -f "$CONFIG_DIR/local.jsonc" ] && [ "$(_config_jq -c .)" = "$candidate" ]
)
for mode in write restore; do
    setup_case "partial-$mode"
    check "$mode 每次替换失败都还原整个目录且可重试" partial_commit "$mode"
done

invalid_restore() (
    local content="$1"
    printf '{"log":{"loglevel":"debug"}}' > "$CONFIG_DIR/02_log.json"
    cp "$CONFIG_DIR/02_log.json" "$TMP/live-before"
    printf '%s' "$content" > "$BACKUP_DIR/confs.lastbak/02_log.json"
    ! _restore_config >/dev/null 2>&1 &&
        cmp -s "$CONFIG_DIR/02_log.json" "$TMP/live-before"
)
case_no=0
for content in '{broken' '[]' '' '   ' '{}{}' 'false' 'null'; do
    case_no=$((case_no + 1))
    setup_case "invalid-$case_no"
    check "invalid backup is rejected: [$content]" invalid_restore "$content"
done

missing_backup_dir() (
    printf '{"log":{"loglevel":"debug"}}' > "$CONFIG_DIR/02_log.json"
    cp "$CONFIG_DIR/02_log.json" "$TMP/missing-live"
    rm -rf "$BACKUP_DIR/confs.lastbak"
    ! _restore_config >/dev/null 2>&1 &&
        cmp -s "$CONFIG_DIR/02_log.json" "$TMP/missing-live"
)
setup_case missing-backup
check 'missing lastbak fails closed' missing_backup_dir

valid_roundtrip() (
    _config_write_merged '{"version":{"min":"26.4.25","max":""},"log":{"loglevel":"warning"},"customTop":{"text":"a\nb"},"inbounds":[]}' || return 1
    cp "$CONFIG_DIR"/*.json "$BACKUP_DIR/confs.lastbak/" || return 1
    _config_write_merged '{"version":{"min":"26.4.25","max":""},"log":{"loglevel":"debug"},"dns":{"servers":[]}}' || return 1
    _restore_config >/dev/null 2>&1 || return 1
    _config_jq -e '.log.loglevel == "warning" and .customTop.text == "a\nb" and .inbounds == [] and (has("dns") | not)' >/dev/null
)
setup_case roundtrip
check 'valid backup restores fields and removes stale fragments' valid_roundtrip

config_layout_and_init() (
    rm -f "$CONFIG_DIR/15_version.json"
    _config_present && return 1
    _init_config_if_empty >/dev/null 2>&1 || return 1
    _config_jq -e --arg v "$XRAY_CORE_MIN_VERSION" '.version == {min:$v,max:""}' >/dev/null 2>&1 || return 1

    rm -f "$CONFIG_DIR"/*.json
    _init_config_if_empty >/dev/null 2>&1 || return 1
    _config_jq -e --arg v "$XRAY_CORE_MIN_VERSION" '
        .version == {min:$v,max:""}
        and (.inbounds | type == "array")
        and (.outbounds | type == "array")' >/dev/null 2>&1 || return 1

    rm -f "$CONFIG_DIR"/*.json
    printf '%s' '{"log":{"loglevel":"debug"}}' > "$CONFIG_DIR/02_log.json"
    cp "$CONFIG_DIR/02_log.json" "$TMP/init-missing-version"
    _init_config_if_empty >/dev/null 2>&1 || return 1
    cmp -s "$CONFIG_DIR/02_log.json" "$TMP/init-missing-version" || return 1
    [ "$(find "$CONFIG_DIR" -maxdepth 1 -type f | wc -l)" -eq 1 ] || return 1
    _config_write_merged '{"log":{"loglevel":"info"}}' || return 1
    _config_jq -e '.log.loglevel == "info" and (has("version") | not)' >/dev/null 2>&1
)
setup_case init
check 'init writes the current minimum version and leaves existing config usable' config_layout_and_init

version_preserved_by_mutations() (
    mkdir -p "$BACKUP_DIR" "$STATE_DIR" "$ASSET_DIR" "$NODES_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$TMP/fake-xray"
    chmod +x "$TMP/fake-xray"
    XRAY_BIN="$TMP/fake-xray"
    printf 'geo' > "$ASSET_DIR/geosite.dat"
    printf 'geo' > "$ASSET_DIR/geoip.dat"
    _state_set() { :; }
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 0; }
    _backup_config() { return 0; }
    _restart_xray_verified() { return 0; }
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" \
        '{version:{min:$v,max:""},log:{loglevel:"warning"},routing:{rules:[]},inbounds:[],outbounds:[]}')" || return 1
    _dns_apply '.dns = {"servers":["1.1.1.1"]}' || return 1
    _mutate_config '.routing.rules = [{"inboundTag":["node-a"],"outboundTag":"direct"}]' || return 1
    _geo_set_auto_update on || return 1
    _commit_inbound '{"tag":"node-a","protocol":"freedom"}' || return 1
    _config_jq -e --arg v "$XRAY_CORE_MIN_VERSION" '
        .version == {min:$v,max:""}
        and (.geodata.cron | length > 0)
        and any(.inbounds[]?; .tag == "node-a")' >/dev/null 2>&1
)
setup_case mutations
check 'DNS, routing, Geo and node mutations preserve the version fragment' version_preserved_by_mutations

# DNS 设置页与并行查询子页共用圆点状态文案。
dns_menu_parallel_state() (
    clear() { :; }
    local out
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" \
        '{version:{min:$v,max:""},dns:{servers:["1.1.1.1"],queryStrategy:"UseIP",enableParallelQuery:true}}')" || return 1
    out=$(printf '0\n' | _dns_menu 2>&1) || return 1
    printf '%s' "$out" | grep -q '并行查询:.*● 已启用' || return 1
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" \
        '{version:{min:$v,max:""},dns:{servers:["1.1.1.1"],queryStrategy:"UseIP",enableParallelQuery:false}}')" || return 1
    out=$(printf '0\n' | _dns_menu 2>&1) || return 1
    printf '%s' "$out" | grep -q '并行查询:.*○ 已关闭'
)
setup_case dns-menu-parallel
check 'DNS menu shows parallel query with dot state' dns_menu_parallel_state

geo_name_checks() {
    _geo_extra_name_has_dat geoip-full.dat &&
        _geo_extra_name_has_dat GEOIP.DAT &&
        ! _geo_extra_name_has_dat geoip-full &&
        _geo_extra_url_gz 'https://example.com/geoip-full.dat.gz?x=1' &&
        ! _geo_extra_url_gz 'https://example.com/geoip-full.dat'
}
setup_case geo-names
check 'custom geodata names require .dat and reject .gz sources' geo_name_checks

route_token_checks() {
    _route_domain_token_valid example.com &&
        _route_domain_token_valid geosite:cn &&
        _route_domain_token_valid 'regexp:^ads\.example$' &&
        _route_domain_token_valid ext:my.dat:cn &&
        ! _route_domain_token_valid geoip:cn &&
        ! _route_domain_token_valid 'https://example.com' &&
        ! _route_domain_token_valid 'a b' &&
        _route_ip_token_valid 10.0.0.0/8 &&
        _route_ip_token_valid 2001:db8::/32 &&
        _route_ip_token_valid geoip:private &&
        _route_ip_token_valid '!geoip:cn' &&
        _route_ip_token_valid '!10.0.0.0/8' &&
        _route_ip_token_valid '!2001:db8::/32' &&
        ! _route_ip_token_valid '!' &&
        ! _route_ip_token_valid 10.0.0.0/33 &&
        ! _route_ip_token_valid 10.0.0.0/ &&
        ! _route_ip_token_valid 2001:db8::/ &&
        ! _route_ip_token_valid 999.1.1.1 &&
        _route_protocol_token_valid http &&
        _route_protocol_token_valid tls &&
        _route_protocol_token_valid quic &&
        _route_protocol_token_valid bittorrent &&
        ! _route_protocol_token_valid ssh &&
        ! _route_protocol_token_valid unknown &&
        ! _route_protocol_token_valid TLS &&
        ! _route_protocol_token_valid 'a/b'
}
check 'route rule tokens reject malformed domain/IP/protocol values' route_token_checks

route_rule_filters() (
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        routing:{rules:[
            {inboundTag:["node-a"],outboundTag:"direct"},
            {domain:["geosite:cn"],outboundTag:"block"}
        ]}}')" || return 1
    local out=""
    out=$(jq --argjson rule '{"domain":["openai.com"],"outboundTag":"direct"}' --arg pos head "$ROUTE_ADD_RULE_JQ" \
        "$CONFIG_DIR/05_routing.json") || return 1
    [ "$(printf '%s' "$out" | jq -r '.routing.rules | length')" = "3" ] || return 1
    [ "$(printf '%s' "$out" | jq -r '.routing.rules[0].inboundTag[0]')" = "node-a" ] || return 1
    [ "$(printf '%s' "$out" | jq -r '.routing.rules[1].domain[0]')" = "openai.com" ] || return 1
    out=$(jq --argjson rule '{"domain":["geosite:cn"],"outboundTag":"block"}' "$ROUTE_DELETE_RULE_JQ" \
        "$CONFIG_DIR/05_routing.json") || return 1
    [ "$(printf '%s' "$out" | jq -r '.routing.rules | length')" = "1" ] || return 1
    ! jq --argjson rule '{"domain":["no-such-rule"],"outboundTag":"block"}' "$ROUTE_DELETE_RULE_JQ" \
        "$CONFIG_DIR/05_routing.json" >/dev/null 2>&1
)
setup_case route-filters
check 'route add inserts after node rules and delete matches by content' route_rule_filters

route_warp_dedup() (
    local log="$DEPLOY_DIR/events"
    _config_edit_preflight() { :; }
    _backup_config() { echo backup >> "$log"; }
    _restart_xray_verified() { echo restart >> "$log"; }
    _config_write_merged '{"outbounds":[{"tag":"warp","protocol":"wireguard"},{"tag":"direct","protocol":"freedom"}],
        "routing":{"rules":[
            {"inboundTag":["a"],"domain":["a.example"],"outboundTag":"warp"},
            {"domain":["b.example"],"outboundTag":"direct"},
            {"domain":["c.example"],"port":"443","outboundTag":"warp"},
            {"domain":["example.com"],"outboundTag":"warp","type":"field"},
            {"domain":"one.example","outboundTag":"warp"},
            {"ip":"192.0.2.3, 192.0.2.4","outboundTag":"warp"},
            {"ip":["192.0.2.1"],"outboundTag":"warp"}
        ]}}' || return 1
    cp "$CONFIG_DIR/05_routing.json" "$DEPLOY_DIR/before" || return 1
    _route_add_rule_flow <<< $'1\nexample.com,example.com,one.example\n1\n1\ny' > "$DEPLOY_DIR/output" 2>&1 || return 1
    grep -q '跳过写入' "$DEPLOY_DIR/output" && [ ! -e "$log" ] || return 1
    _route_add_rule_flow <<< $'2\n192.0.2.4,192.0.2.3\n1\n1\ny' > "$DEPLOY_DIR/output" 2>&1 || return 1
    grep -q '跳过写入' "$DEPLOY_DIR/output" && [ ! -e "$log" ] || return 1
    cmp -s "$CONFIG_DIR/05_routing.json" "$DEPLOY_DIR/before" || return 1
    _route_add_rule_flow <<< $'1\nc.example,example.com,b.example,a.example,c.example\n1\n1\ny' >/dev/null 2>&1 || return 1
    _config_jq -e '.routing.rules[-1].domain == ["c.example","b.example","a.example"]' >/dev/null || return 1
    _route_add_rule_flow <<< $'2\n192.0.2.1,192.0.2.2,192.0.2.2\n1\n1\ny' >/dev/null 2>&1 || return 1
    _config_jq -e '.routing.rules[-1].ip == ["192.0.2.2"]' >/dev/null || return 1
    _route_add_rule_flow <<< $'1\nexample.com,example.com\n1\n2\ny' >/dev/null 2>&1 || return 1
    _config_jq -e '.routing.rules[1].domain == ["example.com"]' >/dev/null || return 1
    [ "$(grep -c restart "$log")" = 3 ]
)
setup_case route-warp-dedup
check 'WARP 末尾追加仅补缺失值，保留顺序、条件差异和前插优先级' route_warp_dedup

route_inbound_ownership() (
    mkdir -p "$BIN_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" --arg u "$ROUTE_USER_RULE_TAG" '{
        version:{min:$v,max:""},
        inbounds:[{tag:"node-a"},{tag:"node-b"},{tag:"reality-tunnel-node.8d0a47c5a6eaf33d"}],
        outbounds:[{tag:"proxy",protocol:"vless"}],
        routing:{rules:[
            {inboundTag:["node-a"],outboundTag:"direct"},
            {inboundTag:["node-a"],outboundTag:"block",ruleTag:$u},
            {inboundTag:["node-a"],outboundTag:"block",ruleTag:($u+"-1")}
        ]}}')" || return 1
    local out="$TMP/route-ownership-args"
    _mutate_config() { printf '%s\n' "$*" > "$out"; return 0; }
    # 未标记的节点规则继续拒绝删除。
    rm -f "$out"
    _route_delete_rule_flow >/dev/null 2>&1 <<< $'1\ny\n' && return 1
    [ ! -e "$out" ] || return 1
    # 带用户标记的 inboundTag 规则可删除。
    _route_delete_rule_flow >/dev/null 2>&1 <<< $'2\ny\n' || return 1
    grep -q '"ruleTag":"xd-user-rule"' "$out" || return 1
    _route_delete_rule_flow >/dev/null 2>&1 <<< $'3\ny\n' || return 1
    grep -q '"ruleTag":"xd-user-rule-1"' "$out" || return 1
    [ "$(_route_rules_stats)" = "3 0 1 0" ] || return 1
    _config_jq -r --arg ut "$ROUTE_USER_RULE_RE" "$ROUTE_RULE_LIST_JQ" > "$out" || return 1
    [ "$(grep -c 用户规则 "$out")" = 2 ] || return 1
    if _config_jq --argjson rule '{"ruleTag":"xd-user-rule-1"}' --arg pos end "$ROUTE_ADD_RULE_JQ" >/dev/null 2>&1; then return 1; fi
    # 添加向导跳过已占用的编号; node-a 有兜底 block, 改用 node-b。
    rm -f "$out"
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n2\n1\n1\ny\n' || return 1
    grep -q '"inboundTag":\["node-b"\]' "$out" &&
        grep -q '"ruleTag":"xd-user-rule-2"' "$out"
)
setup_case route-ownership
check 'user inbound rules are tagged and deletable, node rules stay protected' route_inbound_ownership

# Reality tunnel 的兜底 block 规则会吞掉该 inbound 的后续规则; 向导必须拒绝,
# 而没有兜底规则的入站仍可正常添加用户规则。
route_inbound_shadow() (
    mkdir -p "$BIN_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        inbounds:[{tag:"a-tunnel"},{tag:"b-reality"}],
        outbounds:[{tag:"proxy",protocol:"vless"}],
        routing:{rules:[
            {inboundTag:["a-tunnel"],domain:["example.com"],outboundTag:"direct"},
            {inboundTag:["a-tunnel"],outboundTag:"block"}
        ]}}')" || return 1
    local captured="$TMP/route-shadow-args"
    _mutate_config() { printf '%s\n' "$*" > "$captured"; return 0; }
    rm -f "$captured"
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n1\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n2\n1\n1\ny\n' || return 1
    grep -q '"inboundTag":\["b-reality"\]' "$captured" &&
        grep -q '"ruleTag":"xd-user-rule-1"' "$captured"
)
setup_case route-shadow
check 'shadowed node inbound rejects inbound rules, open inbound still works' route_inbound_shadow

# network 覆盖 tcp+udp、webhook 通知字段都不能让兜底规则漏判。
route_inbound_shadow_variants() (
    mkdir -p "$BIN_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        inbounds:[{tag:"a-net"},{tag:"b-hook"},{tag:"c-open"}],
        outbounds:[{tag:"proxy",protocol:"vless"}],
        routing:{rules:[
            {inboundTag:["a-net"],network:"tcp,udp",outboundTag:"block"},
            {inboundTag:["b-hook"],outboundTag:"block",webhook:{url:"https://example.test/hook"}}
        ]}}')" || return 1
    local captured="$TMP/route-shadow-variants-args"
    _mutate_config() { printf '%s\n' "$*" > "$captured"; return 0; }
    rm -f "$captured"
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n1\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n2\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n3\n1\n1\ny\n' || return 1
    grep -q '"inboundTag":\["c-open"\]' "$captured"
)
setup_case route-shadow-variants
check 'network tcp+udp and webhook do not hide block fallbacks' route_inbound_shadow_variants

# port/sourcePort/localPort 覆盖 1-65535 同样是全量兜底; 只覆盖部分端口不算。
route_inbound_shadow_ports() (
    mkdir -p "$BIN_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        inbounds:[{tag:"a-port"},{tag:"b-sport"},{tag:"c-lport"},{tag:"d-part"}],
        outbounds:[{tag:"proxy",protocol:"vless"}],
        routing:{rules:[
            {inboundTag:["a-port"],port:"1-65535",outboundTag:"block"},
            {inboundTag:["b-sport"],sourcePort:"1-65535",outboundTag:"block"},
            {inboundTag:["c-lport"],localPort:"1-65535",outboundTag:"block"},
            {inboundTag:["d-part"],port:"1-65534",outboundTag:"block"}
        ]}}')" || return 1
    local captured="$TMP/route-shadow-ports-args"
    _mutate_config() { printf '%s\n' "$*" > "$captured"; return 0; }
    rm -f "$captured"
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n1\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n2\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n3\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n4\n1\n1\ny\n' || return 1
    grep -q '"inboundTag":\["d-part"\]' "$captured"
)
setup_case route-shadow-ports
check 'full port ranges hide block fallbacks, partial ranges do not' route_inbound_shadow_ports

# sourceIP/source/localIP 双栈全范围同样是兜底; 仅 IPv4 全范围不算。
route_inbound_shadow_ips() (
    mkdir -p "$BIN_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        inbounds:[{tag:"a-src"},{tag:"b-local"},{tag:"c-v4"},{tag:"d-alias"},{tag:"e-str"}],
        outbounds:[{tag:"proxy",protocol:"vless"}],
        routing:{rules:[
            {inboundTag:["a-src"],sourceIP:["0.0.0.0/0","::/0"],outboundTag:"block"},
            {inboundTag:["b-local"],localIP:["0.0.0.0/0","::/0"],outboundTag:"block"},
            {inboundTag:["c-v4"],sourceIP:["0.0.0.0/0"],outboundTag:"block"},
            {inboundTag:["d-alias"],source:["0.0.0.0/0","::/0"],outboundTag:"block"},
            {inboundTag:["e-str"],sourceIP:"0.0.0.0/0,::/0",outboundTag:"block"}
        ]}}')" || return 1
    local captured="$TMP/route-shadow-ips-args"
    _mutate_config() { printf '%s\n' "$*" > "$captured"; return 0; }
    rm -f "$captured"
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n1\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n2\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n4\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n5\n1\n1\ny\n' && return 1
    [ ! -e "$captured" ] || return 1
    _route_add_rule_flow >/dev/null 2>&1 <<< $'3\n3\n1\n1\ny\n' || return 1
    grep -q '"inboundTag":\["c-v4"\]' "$captured"
)
setup_case route-shadow-ips
check 'dual-stack sourceIP/localIP hide block fallbacks, IPv4-only does not' route_inbound_shadow_ips

# 精简路由时同一事务下调连接缓冲; 已有更小值不得被抬高。
route_slim_buffer() (
    mkdir -p "$BIN_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 0; }
    _backup_config() { return 0; }
    _restart_xray_verified() { return 0; }
    uname() { printf 'x86_64\n'; }

    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        inbounds:[{tag:"node-a"}],
        routing:{domainStrategy:"IPIfNonMatch",rules:[
            {inboundTag:["node-a"],outboundTag:"direct"},
            {domain:["geosite:private"],outboundTag:"block"},
            {ip:["geoip:cn"],outboundTag:"block"}
        ]}}')" || return 1
    _route_slim_geo_rules || return 1
    _config_jq -e --argjson low "$XRAY_LOWMEM_BUFFER_KB" --arg tag "$XRAY_PRIVATE_BLOCK_RULE_TAG" '
        (.policy.levels["0"].bufferSize == $low)
        # 固定 v2fly/geoip 29cda5e 的 text/private.txt，离线核对精简后的完整规则。
        and ([.routing.rules[] | select(.ruleTag? == $tag)] == [{
            ruleTag:$tag, outboundTag:"block", ip:[
                "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
                "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
                "192.88.99.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24",
                "203.0.113.0/24", "224.0.0.0/3", "::/127", "fc00::/7", "fe80::/10", "ff00::/8"
            ]
        }])
        and (([.routing.rules[] | select(.domain? != null or .ip? != null)] | length) == 1)
        and (([.routing.rules[] | select(.inboundTag? != null)] | length) == 1)' >/dev/null || return 1

    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        policy:{levels:{"0":{bufferSize:64}}},
        routing:{domainStrategy:"IPIfNonMatch",rules:[
            {domain:["geosite:private"],outboundTag:"block"}
        ]}}')" || return 1
    _route_buffer_kb() { printf '512'; }
    _route_slim_geo_rules || return 1
    _config_jq -e '.policy.levels["0"].bufferSize == 64' >/dev/null

    # ARM64 默认 4KB, 低于目标值, 不能被精简流程反向抬高。
    uname() { printf 'aarch64\n'; }
    [ "$(_route_buffer_default_kb)" = 4 ] || return 1
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        routing:{domainStrategy:"IPIfNonMatch",rules:[
            {domain:["geosite:private"],outboundTag:"block"}
        ]}}')" || return 1
    _route_slim_geo_rules || return 1
    _config_jq -e '(.policy? // null) == null' >/dev/null
)
setup_case route-slim-buffer
check 'slim routing adjusts the per-connection buffer' route_slim_buffer

# 恢复默认保留节点规则; 带用户标记的 inboundTag 规则属于自定义规则, 必须一并丢弃。
# 小内存缓冲 256KB 属于脚本注入值, 恢复时应清掉; 同层其它 policy 字段保留。
route_restore_defaults() (
    mkdir -p "$BIN_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" --arg u "$ROUTE_USER_RULE_TAG" '{
        version:{min:$v,max:""},
        inbounds:[{tag:"node-a"}],
        policy:{levels:{"0":{bufferSize:256,connIdle:300}}},
        routing:{domainStrategy:"AsIs",rules:[
            {inboundTag:["node-a"],outboundTag:"direct"},
            {inboundTag:["node-a"],outboundTag:"block",ruleTag:$u},
            {inboundTag:["node-a"],outboundTag:"block",ruleTag:($u+"-1")},
            {domain:["custom.example"],outboundTag:"direct"}
        ]}}')" || return 1
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 0; }
    _backup_config() { return 0; }
    _restart_xray_verified() { return 0; }
    _route_restore_default_rules || return 1
    _config_jq -e --arg u "$ROUTE_USER_RULE_TAG" --argjson n "$(printf '%s' "$XRAY_DEFAULT_ROUTING_RULES_JSON" | jq 'length')" '
        (.routing.domainStrategy == "IPIfNonMatch")
        and (([.routing.rules[] | select(.inboundTag? != null)] | length) == 1)
        and (([.routing.rules[] | select((.ruleTag? // "") == $u)] | length) == 0)
        and ((.routing.rules | length) == (1 + $n))
        and (.policy.levels["0"].bufferSize == null)
        and (.policy.levels["0"].connIdle == 300)' >/dev/null
)
setup_case route-restore
check 'restore defaults drops user inbound rules and keeps node rules' route_restore_defaults

# Xray 的 port/sourcePort 可为数字, network/protocol 可为标量; 列表与删除须能处理。
route_scalar_fields() (
    mkdir -p "$BIN_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        routing:{domainStrategy:"AsIs",rules:[
            {network:"tcp",outboundTag:"direct"},
            {port:443,outboundTag:"direct"},
            {sourcePort:"1000-2000",outboundTag:"direct"},
            {protocol:"tls",outboundTag:"direct"}
        ]}}')" || return 1
    local view="$TMP/route-scalar-view" captured="$TMP/route-scalar-delete"
    _config_jq -r --arg ut "$ROUTE_USER_RULE_RE" "$ROUTE_RULE_LIST_JQ" > "$view" || return 1
    grep -q 'network=tcp' "$view" &&
        grep -q 'port=443' "$view" &&
        grep -q 'sourcePort=1000-2000' "$view" &&
        grep -q 'protocol=tls' "$view" || return 1
    _mutate_config() { printf '%s\n' "$*" > "$captured"; return 0; }
    _route_delete_rule_flow >/dev/null 2>&1 <<< $'2\ny\n' || return 1
    grep -q '"port":443' "$captured"
)
setup_case route-scalar
check 'scalar network/port/sourcePort fields render and delete' route_scalar_fields

geo_ext_reference_count() (
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        dns:{servers:[{address:"1.1.1.1",domains:"geosite:google"}],hosts:{"ext:my.dat:cn":"1.2.3.4"}},
        routing:{rules:[
            {domain:["ext:my.dat:cn","geosite:cn"],outboundTag:"block"},
            {ip:"geoip:private",outboundTag:"block"}
        ]}}')" || return 1
    [ "$(_geo_ref_count "ext:my.dat:")" = "2" ] &&
        [ "$(_geo_ref_count "geosite:")" = "2" ] &&
        [ "$(_geo_ref_count "geoip:")" = "1" ]
)
setup_case geo-refs
check 'Geo reference counts cover routing, DNS and hosts' geo_ext_reference_count

# busybox 的 crontab -l 是没有 crontab 文件时输出 can't open ... ENOENT, 不是 no crontab;
# 只有"确实没有"才算空态, 权限错误必须继续 fail-closed。
crontab_empty_state() (
    crontab() {
        case "${1:-}" in
            -l) printf "crontab: can't open 'root': No such file or directory\n" >&2; return 1 ;;
            *) return 0 ;;
        esac
    }
    local out
    out=$(_crontab_read 2>/dev/null) || return 1
    [ -z "$out" ] || return 1
    # crontabs 目录缺失时 busybox 报 can't cd to, 同样属于"确实没有"。
    crontab() {
        printf "crontab: can't cd to /var/spool/cron/crontabs: No such file or directory\n" >&2
        return 1
    }
    out=$(_crontab_read 2>/dev/null) || return 1
    [ -z "$out" ]
)
check 'busybox missing crontab is treated as empty state' crontab_empty_state

crontab_permission_still_fails() (
    crontab() { printf "crontab: can't open 'root': Permission denied\n" >&2; return 1; }
    ! _crontab_read >/dev/null 2>&1 || return 1
    # busybox 在 crontabs 目录不可读时走 can't cd to, 同样不能当空态。
    crontab() { printf "crontab: can't cd to /var/spool/cron/crontabs: Permission denied\n" >&2; return 1; }
    ! _crontab_read >/dev/null 2>&1
)
check 'busybox permission denied still fails closed' crontab_permission_still_fails

# 空 lastbak 必须在调用 jq 前判空: 无匹配 glob 会把 pattern 当片段送去校验, 报错也会指错文件。
restore_empty_lastbak() (
    rm -rf "$BACKUP_DIR/confs.lastbak"
    mkdir -p "$BACKUP_DIR/confs.lastbak"
    rm -f "$TMP/jq-called"
    jq() { : > "$TMP/jq-called"; return 1; }
    _restore_config >/dev/null 2>&1 && return 1
    [ ! -e "$TMP/jq-called" ]
)
setup_case restore-empty
check 'empty lastbak fails before invoking jq on stdin' restore_empty_lastbak

# Xray 的 StringList 同时接受数组与逗号串; 标量 Geo 引用必须计入统计与精简范围。
geo_scalar_reference() (
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" '{
        version:{min:$v,max:""},
        dns:{servers:[{address:"1.1.1.1",domains:"geosite:google"}]},
        routing:{rules:[
            {type:"field",domain:"geosite:cn",outboundTag:"block"},
            {type:"field",ip:["geoip:private"],outboundTag:"block"},
            {type:"field",domain:["example.com"],inboundTag:["node-a"],outboundTag:"direct"}
        ]}}')" || return 1
    local stats
    stats=$(_route_rules_stats) || return 1
    [ "$(printf '%s' "$stats" | cut -d' ' -f1)" = "3" ] || return 1
    [ "$(printf '%s' "$stats" | cut -d' ' -f2)" = "2" ] || return 1
    [ "$(printf '%s' "$stats" | cut -d' ' -f3)" = "1" ] || return 1
    [ "$(_route_dns_geo_count)" = "1" ]
)
setup_case geo-scalar
check 'scalar StringList Geo references are counted' geo_scalar_reference

block_outbound_initialization() (
    local mode="$1"
    rm -f "$CONFIG_DIR"/*.json
    mkdir -p "$BIN_DIR"
    if [ "$mode" = missing ]; then
        rm -f "$XRAY_BIN"
    else
        cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
input=$(cat)
case "$input" in
    *'"logLevel":"xd-probe"'*)
        printf 'unknown firewall.logLevel: xd-probe\n' >&2
        exit 23 ;;
esac
exit 0
EOF
        chmod +x "$XRAY_BIN"
    fi
    _init_config_if_empty >/dev/null 2>&1 || return 1
    if [ "$mode" = missing ]; then
        _config_jq -e --arg tag "$XRAY_BLOCK_TAG" '
            [.outbounds[] | select(.tag == $tag)] == [{protocol:"blackhole", tag:$tag}]' >/dev/null
    else
        _config_jq -e --arg tag "$XRAY_BLOCK_TAG" --argjson rule "$XRAY_BLOCK_FIREWALL_RULE_JSON" '
            [.outbounds[] | select(.tag == $tag)] ==
            [{protocol:"freedom", tag:$tag, settings:{firewall:[$rule]}}]' >/dev/null
    fi
)
setup_case block-init-missing
check 'missing core initializes the block outbound as blackhole' block_outbound_initialization missing
setup_case block-init-supported
check 'strict firewall probe initializes canonical freedom block' block_outbound_initialization supported

block_initialization_probe_stays_locked() (
    rm -f "$CONFIG_DIR"/*.json
    mkdir -p "$BIN_DIR"
    cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
input=$(cat)
case "$input" in
    *'"logLevel":"xd-probe"'*)
        printf 'unknown firewall.logLevel: xd-probe\n' >&2
        exit 23 ;;
esac
exit 0
EOF
    chmod +x "$XRAY_BIN"
    local trace="$TMP/init-lock-order"
    : > "$trace"
    _with_config_lock() { printf 'lock\n' >> "$trace"; "$@"; }
    _with_core_lock() {
        printf 'core-lock\n' >> "$trace"
        XRAY_DEPLOY_CORE_LOCK_HELD=1 "$@"
    }
    _xray_supports() {
        printf 'probe:%s\n' "$1" >> "$trace"
        _real_xray_supports "$@"
    }
    _init_config_if_empty >/dev/null 2>&1 || return 1
    first=$(cat "$trace")
    rm -f "$CONFIG_DIR"/*.json
    : > "$trace"
    XRAY_DEPLOY_CORE_LOCK_HELD=1 _init_config_if_empty >/dev/null 2>&1 || return 1
    [ "$first" = $'lock\ncore-lock\nprobe:block_firewall' ] &&
        [ "$(cat "$trace")" = probe:block_firewall ] &&
        _config_jq -e --arg tag "$XRAY_BLOCK_TAG" --argjson rule "$XRAY_BLOCK_FIREWALL_RULE_JSON" '
            [.outbounds[] | select(.tag == $tag)] ==
            [{protocol:"freedom", tag:$tag, settings:{firewall:[$rule]}}]' >/dev/null
)
setup_case block-init-lock-order
check 'block probe happens inside the config lock during initialization' block_initialization_probe_stays_locked


blackhole_migration_cases() (
    mkdir -p "$BIN_DIR" "$STATE_DIR" "$NODES_DIR"
    cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
input=$(cat)
case "$input" in
    *'"logLevel":"xd-probe"'*)
        printf 'unknown firewall.logLevel: xd-probe\n' >&2
        exit 23 ;;
    *'"action":"xd-probe"'*)
        printf 'unknown action: xd-probe\n' >&2
        exit 23 ;;
esac
exit 0
EOF
    chmod +x "$XRAY_BIN"
    rm -f "$TMP/blackhole-restarts"
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 0; }
    _backup_config() { return 0; }
    _restart_xray_verified() { printf 'x\n' >> "$TMP/blackhole-restarts"; return 0; }
    _reset_journal_path() { printf '%s' "$TMP/no-reset-journal"; }
    local source="$TMP/blackhole-source.json" before
    jq -n --arg tag "$XRAY_BLOCK_TAG" --arg custom 'Y3VzdG9tIHJlc3BvbnNl' '{
      outbounds:[
        {protocol:"blackhole", tag:"none-reply"},
        {protocol:"blackhole", tag:"http-reply", settings:{response:{type:"HTTP"}}},
        {protocol:"BlackHole", tag:"custom-reply", settings:{response:{type:"custom", customResponseData:$custom}},
         streamSettings:{sockopt:{dialerProxy:"escape"}}, sendThrough:"203.0.113.8",
         proxySettings:{tag:"escape"}, mux:{enabled:true}, secret:"drop-me"},
        {protocol:"freedom", tag:$tag, settings:{domainStrategy:"AsIs",
          finalRules:[{action:"block", ip:["203.0.113.8"]}]}},
        {protocol:"freedom", tag:"conditional", settings:{firewall:[{action:"block", ip:["203.0.113.9"]}]}}
      ]}' > "$source" || return 1
    _config_write_merged "$(cat "$source")" || return 1
    _auto_migrate_blackhole_outbounds >/dev/null 2>&1 || return 1
    [ "$(grep -c . "$TMP/blackhole-restarts" 2>/dev/null || true)" -eq 1 ] || return 1
    _config_jq -e --arg tag "$XRAY_BLOCK_TAG" --argjson canon "$XRAY_BLOCK_FIREWALL_RULE_JSON" --arg custom 'Y3VzdG9tIHJlc3BvbnNl' '
      .outbounds == [
        {protocol:"freedom", tag:"none-reply", settings:{firewall:[$canon]}},
        {protocol:"freedom", tag:"http-reply", settings:{firewall:[$canon + {reply:{type:"http"}}]}},
        {protocol:"freedom", tag:"custom-reply", settings:{firewall:[$canon + {reply:{type:"custom", customResponseData:$custom}}]}},
        {protocol:"freedom", tag:$tag, settings:{domainStrategy:"AsIs", firewall:[$canon]}},
        {protocol:"freedom", tag:"conditional", settings:{firewall:[{action:"block", ip:["203.0.113.9"]}]}}
      ]' >/dev/null || return 1
    before=$(_config_merged) || return 1
    _auto_migrate_blackhole_outbounds >/dev/null 2>&1 || return 1
    [ "$(grep -c . "$TMP/blackhole-restarts" 2>/dev/null || true)" -eq 1 ] && [ "$before" = "$(_config_merged)" ]
)
setup_case blackhole-migration
check 'blackhole migration maps replies and is idempotent' blackhole_migration_cases

blackhole_migration_keeps_unsupported() (
    mkdir -p "$BIN_DIR" "$STATE_DIR" "$NODES_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod +x "$XRAY_BIN"
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 0; }
    _backup_config() { return 0; }
    _restart_xray_verified() { return 1; }
    _reset_journal_path() { printf '%s' "$TMP/no-reset-journal"; }
    local source="$TMP/blackhole-unsupported.json"
    jq -n '{outbounds:[{protocol:"blackhole", tag:"legacy", settings:{response:{type:"none"}}}]}' > "$source"
    _config_write_merged "$(cat "$source")" || return 1
    _auto_migrate_blackhole_outbounds >/dev/null 2>&1 || return 1
    _config_jq -e --slurpfile expected "$source" '. == $expected[0]' >/dev/null
)
setup_case blackhole-unsupported
check 'unsupported core keeps blackhole unchanged' blackhole_migration_keeps_unsupported

blackhole_migration_rejects_bad_response() (
    mkdir -p "$BIN_DIR" "$STATE_DIR" "$NODES_DIR"
    cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
input=$(cat)
case "$input" in
    *'"logLevel":"xd-probe"'*)
        printf 'unknown firewall.logLevel: xd-probe\n' >&2
        exit 23 ;;
    *'"action":"xd-probe"'*)
        printf 'unknown action: xd-probe\n' >&2
        exit 23 ;;
esac
exit 0
EOF
    chmod +x "$XRAY_BIN"
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 0; }
    _backup_config() { touch "$TMP/bad-response-backup"; return 0; }
    _restart_xray_verified() { touch "$TMP/bad-response-restart"; return 0; }
    _restore_config() { touch "$TMP/bad-response-restore"; return 0; }
    _reset_journal_path() { printf '%s' "$TMP/no-reset-journal"; }
    local source="$TMP/blackhole-bad.json"
    jq -n '{outbounds:[{protocol:"blackhole", settings:{response:{type:"custom", customResponseData:"%%%"}}}]}' > "$source"
    _config_write_merged "$(cat "$source")" || return 1
    ! _auto_migrate_blackhole_outbounds >/dev/null 2>&1 || return 1
    [ ! -e "$TMP/bad-response-backup" ] &&
        [ ! -e "$TMP/bad-response-restart" ] &&
        [ ! -e "$TMP/bad-response-restore" ] &&
        _config_jq -e --slurpfile expected "$source" '. == $expected[0]' >/dev/null
)
setup_case blackhole-bad-response
check 'invalid blackhole response makes no change' blackhole_migration_rejects_bad_response

blackhole_migration_respects_transaction() (
    mkdir -p "$BIN_DIR" "$STATE_DIR" "$NODES_DIR"
    cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
case "$(cat)" in
    *'"logLevel":"xd-probe"'*)
        printf 'unknown firewall.logLevel: xd-probe\n' >&2
        exit 23 ;;
esac
exit 0
EOF
    chmod +x "$XRAY_BIN"
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 1; }
    _backup_config() { touch "$TMP/txn-backup"; return 0; }
    _restart_xray_verified() { touch "$TMP/txn-restart"; return 0; }
    _restore_config() { touch "$TMP/txn-restore"; return 0; }
    _reset_journal_path() { printf '%s' "$TMP/no-reset-journal"; }
    local source="$TMP/blackhole-txn.json"
    jq -n '{outbounds:[{protocol:"blackhole", tag:"legacy"}]}' > "$source"
    _config_write_merged "$(cat "$source")" || return 1
    ! _auto_migrate_blackhole_outbounds >/dev/null 2>&1 || return 1
    [ ! -e "$TMP/txn-backup" ] &&
        [ ! -e "$TMP/txn-restart" ] &&
        [ ! -e "$TMP/txn-restore" ] &&
        _config_jq -e --slurpfile expected "$source" '. == $expected[0]' >/dev/null
)
setup_case blackhole-transaction
check 'open transaction refuses blackhole migration' blackhole_migration_respects_transaction

blackhole_migration_probe_stays_locked() (
    mkdir -p "$BIN_DIR" "$STATE_DIR" "$NODES_DIR"
    cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
input=$(cat)
case "$input" in
    *'"logLevel":"xd-probe"'*)
        printf 'unknown firewall.logLevel: xd-probe\n' >&2
        exit 23 ;;
    *'"action":"xd-probe"'*)
        printf 'unknown action: xd-probe\n' >&2
        exit 23 ;;
esac
exit 0
EOF
    chmod +x "$XRAY_BIN"
    local trace="$TMP/migration-lock-order"
    : > "$trace"
    _with_config_lock() { printf 'lock\n' >> "$trace"; "$@"; }
    _with_core_lock() {
        printf 'core-lock\n' >> "$trace"
        XRAY_DEPLOY_CORE_LOCK_HELD=1 "$@"
    }
    _txn_allow_config_write() { return 0; }
    _backup_config() { return 0; }
    _restart_xray_verified() { printf 'restart\n' >> "$trace"; return 0; }
    _reset_journal_path() { printf '%s' "$TMP/no-reset-journal"; }
    _xray_supports() {
        printf 'probe:%s\n' "$1" >> "$trace"
        _real_xray_supports "$@"
    }
    _config_write_merged "$(jq -n '{outbounds:[{protocol:"blackhole", tag:"legacy"}]}')" || return 1
    _auto_migrate_blackhole_outbounds >/dev/null 2>&1 || return 1
    [ "$(cat "$trace")" = $'lock\ncore-lock\nprobe:block_firewall\nlock\ncore-lock\nrestart' ] &&
        _config_jq -e --argjson rule "$XRAY_BLOCK_FIREWALL_RULE_JSON" '
            .outbounds == [{protocol:"freedom", tag:"legacy", settings:{firewall:[$rule]}}]' >/dev/null
)
setup_case blackhole-lock-order
check 'blackhole migration probes only after acquiring the config lock' blackhole_migration_probe_stays_locked


blackhole_basic_firewall_repairs_block() (
    mkdir -p "$BIN_DIR" "$STATE_DIR" "$NODES_DIR"
    cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
input=$(cat)
case "$input" in
    *'"action":"xd-probe"'*)
        printf 'unknown action: xd-probe\n' >&2
        exit 23 ;;
esac
printf 'Configuration OK.\n'
exit 0
EOF
    chmod +x "$XRAY_BIN"
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 0; }
    _backup_config() { return 0; }
    _restart_xray_verified() { return 0; }
    _reset_journal_path() { printf '%s' "$TMP/no-reset-journal"; }
    _config_write_merged "$(jq -n --arg tag "$XRAY_BLOCK_TAG" '{
      outbounds:[
        {protocol:"blackhole", tag:"legacy"},
        {protocol:"freedom", tag:$tag, settings:{finalRules:[{action:"block", port:"443"}]}}
      ]}')" || return 1
    _auto_migrate_blackhole_outbounds >/dev/null 2>&1 || return 1
    _config_jq -e --arg tag "$XRAY_BLOCK_TAG" '
      .outbounds == [
        {protocol:"blackhole", tag:"legacy"},
        {protocol:"freedom", tag:$tag, settings:{firewall:[{action:"block"}]}}
      ]' >/dev/null
)
setup_case blackhole-basic-repair
check 'basic firewall support repairs block without migrating blackhole' blackhole_basic_firewall_repairs_block

route_slim_firewall_geo() (
    mkdir -p "$BIN_DIR" "$STATE_DIR" "$NODES_DIR"
    cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
input=$(cat)
case "$input" in
    *'"logLevel":"xd-probe"'*)
        printf 'unknown firewall.logLevel: xd-probe\n' >&2
        exit 23 ;;
    *'"action":"xd-probe"'*)
        printf 'unknown action: xd-probe\n' >&2
        exit 23 ;;
esac
exit 0
EOF
    chmod +x "$XRAY_BIN"
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 0; }
    _backup_config() { return 0; }
    _restart_xray_verified() { return 0; }
    _reset_journal_path() { printf '%s' "$TMP/no-reset-journal"; }
    uname() { printf 'x86_64\n'; }
    _config_write_merged "$(jq -nc --arg v "$XRAY_CORE_MIN_VERSION" --arg tag "$XRAY_BLOCK_TAG" '{
      version:{min:$v,max:""},
      routing:{domainStrategy:"IPIfNonMatch",rules:[
        {domain:["example.com"], outboundTag:"direct"}
      ]},
      outbounds:[
        {protocol:"freedom", tag:$tag, settings:{
          firewall:[
            {action:"block", ip:["geoip:cn","203.0.113.8"]},
            {action:"block", ip:["203.0.113.9"]}
          ],
          finalRules:[
            {action:"block", ip:"ext:custom.dat:private"},
            {action:"block", port:"853"}
          ]}},
        {protocol:"freedom", tag:"shadowed", settings:{
          firewall:[],
          finalRules:[{action:"block", ip:["geoip:private"]}]
        }}
      ]}')" || return 1
    local stats
    stats=$(_route_rules_stats) || return 1
    [ "$stats" = "1 0 0 0" ] || return 1
    [ "$(_route_firewall_geo_count)" = 3 ] || return 1
    [ "$(_geo_ref_count geoip:)" = 2 ] || return 1
    [ "$(_geo_ref_count ext:custom.dat:)" = 1 ] || return 1
    _route_slim_geo_rules >/dev/null 2>&1 || return 1
    _config_jq -e --arg tag "$XRAY_BLOCK_TAG" --argjson canon "$XRAY_BLOCK_FIREWALL_RULE_JSON" '
      (.routing.rules | length) == 2
      and .outbounds[0].settings.firewall == [$canon, {action:"block", ip:["203.0.113.9"]}]
      and (.outbounds[0].settings | has("finalRules") | not)
      and .outbounds[1].settings.firewall == []
      and (.outbounds[1].settings | has("finalRules") | not)' >/dev/null || return 1
    [ "$(_route_firewall_geo_count)" = 0 ] &&
        [ "$(_geo_ref_count geoip:)" = 0 ] &&
        [ "$(_geo_ref_count ext:custom.dat:)" = 0 ]
)
setup_case route-slim-firewall
check 'slim routing removes firewall Geo and repairs canonical block' route_slim_firewall_geo

printf 'common regressions passed %s, failed %s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
