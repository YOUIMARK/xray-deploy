#!/usr/bin/env bash
# 性质/故障注入回归: 配置往返、路径安全、单文件原子写、节点批量行、链接改写。
# shellcheck disable=SC2329,SC2034
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/xray-invariants.XXXXXX") || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
command -v jq >/dev/null 2>&1 || { printf 'FAIL - jq is required\n' >&2; exit 1; }

. "$ROOT/lib/00-common.sh"
. "$ROOT/lib/20-xray-core.sh"
. "$ROOT/lib/30-geo.sh"
. "$ROOT/lib/50-nodes.sh"
. "$ROOT/lib/90-menu.sh"

_deploy_lock_root() { printf '%s' "$TMP/locks"; }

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
    STATE_DIR="$DEPLOY_DIR/state"
    ASSET_DIR="$DEPLOY_DIR/assets"
    NODES_DIR="$DEPLOY_DIR/nodes"
    LOG_DIR="$DEPLOY_DIR/logs"
    CERT_DIR="$DEPLOY_DIR/certs"
    BIN_DIR="$DEPLOY_DIR/bin"
    XRAY_BIN="$BIN_DIR/xray"
    HY2_IPTABLES_DIR="$DEPLOY_DIR/iptables" HY2_INITD_DIR="$DEPLOY_DIR/init" HY2_CONF_DIR="$DEPLOY_DIR/conf"
    rm -rf "${TMP:?}/$name"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR" "$BACKUP_DIR"
    printf '{"version":{"min":"26.4.25","max":""}}' > "$CONFIG_DIR/15_version.json"
}

config_roundtrip() (
    local payload='{"version":{"min":"26.4.25","max":""},"log":{"loglevel":"warning"},"inbounds":[{"tag":"a","port":443}],"customTop":{"nested":[1,true,null,"中文"]}}'
    _config_write_merged "$payload" || return 1
    local first second stamp file="$CONFIG_DIR/02_log.json"
    first=$(_config_merged | jq -S -c .) || return 1
    second=$(printf '%s' "$payload" | jq -S -c .) || return 1
    [ "$first" = "$second" ] && _backup_config || return 1
    stamp=$(stat -c '%i %y' "$file")
    chmod 644 "$file"
    _config_write_merged "$payload" || return 1
    [ "$(stat -c '%i %y %a' "$file")" = "$stamp 600" ] || return 1
    chmod 644 "$file"
    _restore_config 2>/dev/null || return 1
    [ "$(stat -c '%i %y %a' "$file")" = "$stamp 600" ] && [ "$(_config_merged | jq -S -c .)" = "$first" ]
)

config_path_traversal_rejected() (
    local before after
    before=$(find "$CONFIG_DIR" -type f -exec sha256sum {} + | sort)
    ! _config_write_merged '{"version":{"min":"26.4.25","max":"9.9"},"zz/../../evil":1}' 2>/dev/null || return 1
    after=$(find "$CONFIG_DIR" -type f -exec sha256sum {} + | sort)
    [ "$before" = "$after" ] || return 1
    [ ! -e "$TMP/evil.json" ] || return 1
    [ ! -e "$CONFIG_DIR/99_zz" ]
)

config_rejects_stream_without_writing() (
    local input
    cp -r "$CONFIG_DIR" "$TMP/rejected-before" || return 1
    for input in '{"log":{}}{"dns":{}}' '[1] {"log":{}}' '{"bad\n":1}'; do
        if _config_write_merged "$input" 2>/dev/null; then
            printf '意外接受配置: %s\n' "$input"
            return 1
        fi
    done
    diff -r "$TMP/rejected-before" "$CONFIG_DIR"
)

auto_tag_batch_is_stable() (
    local tagged before after
    _txn_allow_config_write() { return 0; }
    _config_write_merged '{"inbounds":[
        {"tag":"manual-443"},{"tag":"manual-443-3"},
        {"port":443},{"port":"443"},{"listen":"/var/run/Node.socket,0660"},
        {"listen":"/var/run/NODE.socket/"},{"listen":"/"},{"tag":""}
    ],"routing":{"rules":[{"inboundTag":["manual-443"]}]}}' || return 1
    before=$(_config_merged) || return 1
    _auto_tag_tagless_inbounds_write >/dev/null || return 1
    after=$(_config_merged) || return 1
    tagged=$(jq -c '.inbounds | map(.tag)' <<< "$after") || return 1
    [ "$tagged" = '["manual-443","manual-443-3","manual-443-2","manual-443-4","manual-node-socket","manual-node-socket-2","manual-sock-6","manual-7"]' ] || return 1
    jq -ne --argjson before "$before" --argjson after "$after" '
        ($before | del(.inbounds[].tag)) == ($after | del(.inbounds[].tag))
        and ($after.inbounds | map(.tag) | length == (unique | length))
    ' >/dev/null || return 1
    _config_write_merged() { return 1; }
    _auto_tag_tagless_inbounds_write >/dev/null || return 1
    [ "$(_config_merged)" = "$after" ]
)

atomic_write_keeps_old_on_invalid_json() (
    local target="$TMP/atomic.json" before
    _atomic_write_json "$target" '{"a":1}' || return 1
    before=$(sha256sum "$target" | awk '{print $1}')
    ! _atomic_write_json "$target" '{' 2>/dev/null || return 1
    [ "$(sha256sum "$target" | awk '{print $1}')" = "$before" ] || return 1
    ! find "$TMP" -maxdepth 1 -name 'atomic.json.*' | grep -q .
)

link_at_split_uses_last_at() {
    before_at=""; after_at=""; host_part=""
    _link_at_split 'socks5://user:p@ss@example.com:1080#tag' || return 1
    [ "$before_at" = 'socks5://user:p@ss' ] || return 1
    [ "$after_at" = 'example.com:1080#tag' ] || return 1
    [ "$host_part" = 'example.com' ]
}

node_rows_batch_and_fallback() (
    local i proto out rc count
    for i in $(seq 1 60); do
        case $((i % 3)) in
            0) proto="vless-tcp-reality-vision" ;;
            *) proto="hysteria2" ;;
        esac
        jq -cn --arg id "id$i" --arg name "节点 $i" --arg proto "$proto" --argjson port "$((10000 + i))" \
            '{id:$id,name:$name,protocol:$proto,port:$port,listen:"::",link_addr:"example.com",
              preferred_port:"443",preferred_addr:"cdn.example.com",auth:"pw",
              congestion:"bbr",brutal_up:"",brutal_down:"",obfs_type:"",hop_ranges:"",sni:"example.com"}' \
            > "$NODES_DIR/n$i.json" || return 1
    done
    count=$(_node_rows | awk 'END { print NR }')
    [ "$count" -eq 60 ] || return 1
    [ "$(_node_rows hysteria2 | awk 'END { print NR }')" -eq 40 ] || return 1
    [ "$(_node_rows reality | awk 'END { print NR }')" -eq 20 ] || return 1
    _node_rows | while IFS=$'\x1f' read -r tag node_id name proto port listen link_addr \
        pref_port pref_addr auth cc up down obfs hop sni end; do
        [ "$end" = "END" ] || exit 1
        [ -n "$tag" ] && [ -n "$node_id" ] && [ -n "$name" ] || exit 1
    done || return 1
    # 损坏文件排在全部有效文件之后: 批量 jq 会先输出有效节点再失败,
    # 回退若重复输出, 这里的行数会从 61 变成 121。
    printf '{' > "$NODES_DIR/zbad.json"
    out=$(_node_rows 2>/dev/null)
    rc=$?
    [ "$rc" -ne 0 ] || return 1
    [ "$(printf '%s\n' "$out" | awk 'END { print NR }')" -eq 61 ] || return 1
    [ "$(printf '%s\n' "$out" | cut -d$'\x1f' -f1 | sort -u | awk 'END { print NR }')" -eq 61 ] || return 1
    # 协议过滤时损坏文件无法归类, 必须按旧行为跳过, 不能伪造一个 Hy2 节点。
    [ "$(_node_rows hysteria2 2>/dev/null | awk 'END { print NR }')" -eq 40 ]
)

view_nodes_uses_single_jq_pass() (
    local i real_jq count
    rm -rf "$NODES_DIR"
    mkdir -p "$NODES_DIR" "$TMP/shim"
    for i in $(seq 1 100); do
        printf '{"id":"id%d","name":"节点 %d","protocol":"hysteria2","port":%d,"listen":"::","link_addr":"example.com","preferred_port":"443","preferred_addr":"cdn.example.com","auth":"pw","congestion":"bbr","brutal_up":"","brutal_down":"","obfs_type":"","hop_ranges":"","sni":"example.com"}' \
            "$i" "$i" "$((10000 + i))" > "$NODES_DIR/n$i.json" || return 1
    done
    real_jq=$(command -v jq) || return 1
    cat > "$TMP/shim/jq" <<EOF
#!/usr/bin/env bash
printf 'x\n' >> "$TMP/jq-count"
exec "$real_jq" "\$@"
EOF
    chmod +x "$TMP/shim/jq" || return 1
    : > "$TMP/jq-count"
    clear() { :; }
    _press_any_key() { :; }
    PATH="$TMP/shim:$PATH"
    printf '0\n' | _view_nodes >/dev/null 2>&1 || return 1
    count=$(wc -l < "$TMP/jq-count")
    # 100 个节点: 批量读取只允许 1 次 jq; 旧实现是每节点 5-6 次。
    [ "$count" -le 2 ]
)

node_lookup_is_batched() (
    local i count=0
    for ((i=1; i<=100; i++)); do
        printf '{"id":"id%d","name":"节点 %d","tunnel_tag":"tun%d"}' "$i" "$i" "$i" > "$NODES_DIR/n$i.json"
    done
    echo '{"inbounds":[{"tag":"n1"},{"tag":"tun99"},{"tag":"extra"}]}' > "$CONFIG_DIR/in.json"
    _adopt_single_inbound() { printf '%s\n' "$1" >> "$TMP/adopted"; }
    jq() { printf x >> "$TMP/lookup-count"; command jq "$@"; }
    _ensure_unique_name "节点 100" 2>/dev/null && return 1
    _ensure_unique_name "节点 1000" || return 1
    _node_id_taken id100 || return 1
    _node_id_taken id1000 && return 1
    _port_in_hop_ranges 443 && return 1
    _auto_adopt_orphans_locked 2>/dev/null || return 1
    [ "$(cat "$TMP/adopted")" = extra ] || return 1
    count=$(wc -c < "$TMP/lookup-count")
    [ "$count" -le 8 ] || return 1
    # 第一个文件损坏时仍识别其文件名，后续完好文件继续参与查重和隧道匹配。
    : > "$NODES_DIR/n1.json"
    : > "$TMP/adopted"
    _ensure_unique_name "节点 100" 2>/dev/null && return 1
    _ensure_unique_name "全新名称" 2>/dev/null && return 1
    _node_id_taken id100 2>/dev/null || return 1
    _node_id_taken id-not-present 2>/dev/null || return 1
    _auto_adopt_orphans_locked 2>/dev/null || return 1
    [ "$(cat "$TMP/adopted")" = extra ]
)

masq_desc_rows_are_batched() (
    _config_write_merged '{"inbounds":[
        {"tag":"h1","streamSettings":{"hysteriaSettings":{"masquerade":{}}}},
        {"tag":"h2","streamSettings":{"hysteriaSettings":{"masquerade":{"type":"string","content":"hello"}}}},
        {"tag":"v1","protocol":"vless","settings":{}}
    ]}' || return 1
    local out
    out=$(_hy2_masq_desc_rows h1 h2) || return 1
    [ "$(printf '%s\n' "$out" | awk 'END { print NR }')" -eq 2 ] || return 1
    [[ "$out" == *$'h1\x1f默认 404 页面\x1fEND'* ]] || return 1
    [[ "$out" == *$'h2\x1f固定字符串: 5 字符, HTTP 200\x1fEND'* ]]
)

backup_restore_uses_old_if_last_missing() (
    _backup_config || return 1
    [ -d "$BACKUP_DIR/confs.lastbak" ] || return 1
    mv -f "$BACKUP_DIR/confs.lastbak" "$BACKUP_DIR/confs.lastbak.old" || return 1
    _config_write_merged '{"version":{"min":"26.4.25","max":"9.9"}}' || return 1
    _restore_config >/dev/null 2>&1 || return 1
    [ "$(_config_jq -r '.version.max')" = "" ] || return 1
    _config_write_merged '{"version":{"max":"9.9"}}' || return 1
    # 模拟上次轮换在改名后中断，这次发布新备份也失败。
    mv() {
        if [[ $3 == "$BACKUP_DIR/confs.lastbak."* && $3 != *.old ]]; then return 1; fi
        command mv "$@"
    }
    _backup_config && return 1
    unset -f mv
    _restore_config >/dev/null 2>&1 || return 1
    [ "$(_config_merged | jq -r '.version.max')" = "" ]
)

config_field_subsets() (
    local a b stamp initial final
    local -a docs=()
    _fsync_path() { :; }
    # 三个字段的每对非空初态和任意终态，覆盖保留、新增、删除及空目录。
    mapfile -t docs < <(jq -nc 'range(8) as $n |
        {log:false,dns:null,"extra.x-y":[1,"中\n文","\u0000"]} | to_entries
        | [to_entries[] | select(($n / pow(2;.key) | floor) % 2 == 1) | .value] | from_entries')
    [ "${#docs[@]}" -eq 8 ] || return 1
    for a in {1..7}; do
        initial=${docs[a]}
        _config_write_merged "$initial" && _backup_config || return 1
        for b in {0..7}; do
            final=${docs[b]}
            _config_write_merged "$final" || return 1
            [ "$(_config_jq -c .)" = "$final" ] || return 1
            stamp=$(stat -c '%n %i %y %a' "$CONFIG_DIR"/*.json 2>/dev/null || :)
            _config_write_merged "$final" || return 1
            [ "$(stat -c '%n %i %y %a' "$CONFIG_DIR"/*.json 2>/dev/null || :)" = "$stamp" ] || return 1
            _restore_config 2>/dev/null || return 1
            [ "$(_config_jq -c .)" = "$initial" ] || return 1
        done
    done
)

snapshot_integrity() (
    local last="$BACKUP_DIR/confs.lastbak" original="$TMP/original" bad
    printf '%s\n' '{"log": {"level":12345678901234567890}, "dns":{}}' > "$CONFIG_DIR/custom name.json"
    _backup_config || return 1
    cp -r "$CONFIG_DIR" "$original" || return 1
    for bad in '{"log":{}}' '{}{}' '' '   ' 'false' '[]' '{'; do
        printf '%s' "$bad" > "$CONFIG_DIR/02_log.json"
        _config_merged >/dev/null 2>&1 && return 1
        _backup_config >/dev/null 2>&1 && return 1
        diff -r "$original" "$last" || return 1
    done
    # 写到一半时新、旧文件重复定义 log，回滚不能再依赖现场有效。
    printf '{"log":{"level":1}}' > "$CONFIG_DIR/02_log.json"
    _restore_config 2>/dev/null && diff -r "$original" "$CONFIG_DIR" || return 1
    printf '{"log":{}}' > "$last/duplicate.json"
    _restore_config >/dev/null 2>&1 && return 1
    diff -r "$original" "$CONFIG_DIR" || return 1
    rm -f "$CONFIG_DIR"/*.json
    ! _backup_config
)

reset_snapshot_retry() (
    local snap journal bad
    snap=$(_reset_snapshot_path)
    journal=$(_reset_journal_path)
    mkdir -p "$snap/confs" "$snap/nodes"
    printf old > "$snap/nodes/old"
    printf new > "$NODES_DIR/new"
    _backup_config || return 1
    jq -nc --arg s "$snap" '{snapshot:$s,phase:"prepared",had_config:true,hop_specs:[]}' > "$journal" || return 1
    for bad in '' '   ' '[1]' '{}{}' '{"dns":123}'; do
        printf '{"dns":{}}' > "$snap/confs/dns.json"
        printf '%s' "$bad" > "$snap/confs/bad.json"
        _reset_config_recover_locked >/dev/null 2>&1 && return 1
        [ -f "$journal" ] && [ -f "$snap/nodes/old" ] && [ -f "$NODES_DIR/new" ] || return 1
        diff -r "$CONFIG_DIR" "$BACKUP_DIR/confs.lastbak" || return 1
    done
    rm "$snap/confs/bad.json"
    _reset_config_recover_locked >/dev/null 2>&1 || return 1
    [ ! -e "$journal" ] && [ ! -e "$snap" ] && [ -f "$NODES_DIR/old" ] && [ ! -e "$NODES_DIR/new" ] &&
        [ "$(_config_jq -c .)" = '{"dns":{}}' ]
)

reset_local_files() (
    local had_config original journal
    journal=$(_reset_journal_path)
    _hy2_hop_cleanup_candidates() { :; }
    _hy2_clear_hop_rules() { :; }
    _init_config_if_empty() { _config_write_merged '{"new":{}}'; return 1; }
    for had_config in yes no; do
        original="$TMP/pre-reset-$had_config"
        if [ "$had_config" = no ]; then rm "$CONFIG_DIR/15_version.json"; fi
        printf '// custom\n{}' > "$CONFIG_DIR/local.jsonc"
        printf 'notes' > "$CONFIG_DIR/.notes"
        cp -r "$CONFIG_DIR" "$original" || return 1
        # 第一次恢复后，模拟删除账本失败，下一次启动必须可以再恢复。
        rm() {
            [ "${!#}" != "$journal" ] || return 1
            command rm "$@"
        }
        _reset_config_locked >/dev/null 2>&1 && return 1
        unset -f rm
        [ -f "$journal" ] && diff -r "$original" "$CONFIG_DIR" || return 1
        _reset_config_recover_locked >/dev/null 2>&1 || return 1
        [ ! -e "$journal" ] && diff -r "$original" "$CONFIG_DIR" || return 1
    done
    _init_config_if_empty() { _config_write_merged '{"new":{}}'; }
    _reset_config_locked >/dev/null 2>&1 || return 1
    [ ! -e "$CONFIG_DIR/local.jsonc" ] && [ ! -e "$CONFIG_DIR/.notes" ] &&
        [ "$(_config_jq -c .)" = '{"new":{}}' ]
)

reset_damaged_config() (
    local original
    _hy2_hop_cleanup_candidates() { :; }
    _hy2_clear_hop_rules() { :; }
    _backup_config || return 1
    printf '{bad' > "$CONFIG_DIR/broken.json"
    original=$(stat -c %i "$CONFIG_DIR/broken.json")
    _init_config_if_empty() { touch "$TMP/no-space"; return 1; }
    # 目录移开后磁盘已满，恢复不能再依赖复制文件。
    cp() { [ ! -f "$TMP/no-space" ] && command cp "$@"; }
    _reset_config_locked >/dev/null 2>&1 && return 1
    [ ! -e "$DEPLOY_DIR/.reset-journal.json" ] && [ "$original" = "$(stat -c %i "$CONFIG_DIR/broken.json")" ] || return 1
    unset -f cp
    _init_config_if_empty() { _config_write_merged '{"log":{}}'; }
    _reset_config_locked >/dev/null 2>&1 || return 1
    [ "$(_config_jq -c .)" = '{"log":{}}' ] && [ ! -e "$BACKUP_DIR/confs.lastbak/broken.json" ] || return 1
    [ -s "$BACKUP_DIR/confs.lastbak/15_version.json" ] && grep -Fqx '{bad' "$BACKUP_DIR"/confs.lastbak.*/broken.json
)

reset_cleanup_retry() (
    local snap journal
    snap=$(_reset_snapshot_path)
    journal=$(_reset_journal_path)
    jq -nc --arg s "$snap" '{snapshot:$s,phase:"prepared",had_config:true,hop_specs:[]}' > "$journal" || return 1
    _reset_config_recover_locked >/dev/null 2>&1 && return 1
    [ -f "$journal" ] && [ -f "$CONFIG_DIR/15_version.json" ] || return 1
    mkdir -p "$snap/confs"
    printf '{"log":{}}' > "$snap/confs/log.json"
    printf '{"dns":{}}' > "$snap/confs/dns.json"
    rm() {
        if [[ ${!#} == "$snap" ]]; then
            command rm -f "$snap/confs/log.json"
            return 1
        fi
        command rm "$@"
    }
    _reset_config_recover_locked >/dev/null 2>&1 || return 1
    [ ! -e "$journal" ] && [ -f "$snap/confs/dns.json" ] && [ ! -e "$snap/confs/log.json" ] || return 1
    unset -f rm
    _reset_config_recover_locked || return 1
    [ ! -e "$snap" ] && [ "$(_config_jq -c .)" = '{"dns":{},"log":{}}' ]
)

reset_phases() (
    local snap journal restarts=0
    XRAY_BIN=/bin/true
    snap=$(_reset_snapshot_path)
    journal=$(_reset_journal_path)
    _restart_xray_verified() { restarts=$((restarts+1)); [ "$restarts" -gt 1 ]; }
    mkdir -p "$snap/confs"
    printf '{"old":true}' > "$snap/confs/old.json"
    _reset_journal_write "$journal" "$snap" committed || return 1
    _reset_config_recover_locked >/dev/null 2>&1 && return 1
    [ -f "$snap/confs/old.json" ] && [ -f "$CONFIG_DIR/15_version.json" ] || return 1
    [ "$(jq -r .phase "$journal")" = committed ] || return 1
    _reset_config_recover_locked >/dev/null 2>&1 || return 1
    [ ! -e "$snap" ] && [ ! -e "$journal" ] && [ "$restarts" -eq 2 ] || return 1
    mkdir "$snap"
    _reset_journal_write "$journal" "$snap" runtime_verified || return 1
    _reset_journal_write() { return 1; }
    _reset_config_recover_locked || return 1
    [ ! -e "$snap" ] && [ ! -e "$journal" ] && [ "$restarts" -eq 2 ] &&
        [ -f "$CONFIG_DIR/15_version.json" ]
)

reset_sync_failure() (
    local rule='4:1 -A PREROUTING -p udp --dport 2048 -m comment --comment "xray-deploy-hy2-hop" -j DNAT --to-destination :443'
    local snap journal replay=0 from_journal=0
    snap=$(_reset_snapshot_path)
    journal=$(_reset_journal_path)
    printf original > "$NODES_DIR/example"
    _hy2_hop_cleanup_candidates() { printf '%s\n' "$rule"; }
    _hy2_clear_hop_rules() { [[ $# == 1 && $1 == "$rule" ]] && from_journal=1; }
    _hy2_restore_hop_rules_checked() {
        replay=$((replay+1))
        [[ $replay -gt 1 && $# == 2 && -z $1 && $2 == "$rule" ]]
    }
    _init_config_if_empty() { mkdir -p "$CONFIG_DIR"; printf '{}' > "$CONFIG_DIR/new.json"; return 1; }
    _reset_config_locked >/dev/null 2>&1 && return 1
    [ "$from_journal" -eq 1 ] && [ "$replay" -eq 1 ] && [ -f "$snap/nodes/example" ] && [ -f "$journal" ] || return 1
    _reset_config_recover_locked >/dev/null 2>&1 || return 1
    [ "$replay" -eq 2 ] && [ ! -e "$journal" ] && [ ! -e "$snap" ] &&
        [ -f "$NODES_DIR/example" ] && diff -r "$CONFIG_DIR" "$BACKUP_DIR/confs.lastbak"
)

cleanup_batch() (
    local i candidate mode=ok
    local fixture_spec='-A PREROUTING -p udp --dport 1000:1002 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443'
    iptables() {
        if [ "$3" = -D ]; then printf '4 %s\n' "${*:3}" >> "$TMP/removals"; return; fi
        if [ -f "$NODES_DIR/hop.json" ] && [ ! -e "$TMP/removals" ]; then printf '%s\n' "$fixture_spec"; fi
        printf '%s\n' "${fixture_spec/xray-deploy-hy2-hop/user}" "${fixture_spec/hy2-hop/hy2-hop-other}" "${fixture_spec/-p udp/-p tcp}"
    }
    ip6tables() {
        if [ "$3" = -D ]; then printf '6 %s\n' "${*:3}" >> "$TMP/removals"; return; fi
        [ "$mode" = ok ] || return 1
        if [ -f "$NODES_DIR/hop.json" ] && [ ! -e "$TMP/removals" ]; then
            printf '%s\n' "$fixture_spec" "${fixture_spec}0" "${fixture_spec/1000:1002/1000:10020}"
        fi
    }
    _hy2_ipv6_state() { printf ip6tables; }
    for i in {1..100}; do
        printf '{"protocol":"hysteria2","port":%d}' "$((20000+i))" > "$NODES_DIR/n$i.json"
    done
    jq() { printf x >> "$TMP/hop-jq"; command jq "$@"; }
    _hy2_hop_cleanup_candidates && _hy2_cleanup_all_hops || return 1
    [ "$(wc -c < "$TMP/hop-jq")" -le 2 ] && [ ! -e "$TMP/removals" ] || return 1
    printf '{"protocol":"hysteria2","port":443,"hop_ranges":"1000-1002,2000"}' > "$NODES_DIR/hop.json"
    candidate=$(_hy2_hop_cleanup_candidates) || return 1
    [ "$candidate" = "4:1 $fixture_spec"$'\n'"6:1 $fixture_spec" ] || return 1
    mode=fail
    _hy2_cleanup_all_hops >/dev/null 2>&1 && return 1
    mode=ok
    printf '{"protocol":"hysteria2","port":444,"hop_ranges":"3000-1000"}' > "$NODES_DIR/bad.json"
    _hy2_cleanup_all_hops >/dev/null 2>&1 && return 1
    [ ! -e "$TMP/removals" ] || return 1
    # 既有卸载契约允许跳过损坏文件，仍须完整处理其余有效节点，且只处理一次。
    printf '{' > "$NODES_DIR/bad.json"
    _hy2_cleanup_all_hops 2>/dev/null || return 1
    [ "$(cat "$TMP/removals")" = "4 ${fixture_spec/-A/-D}"$'\n'"6 ${fixture_spec/-A/-D}" ]
)

cleanup_failure_replays() (
    local fixture_spec='-A PREROUTING -p udp --dport 2053 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443'
    local other='-A PREROUTING -j DOCKER' mode writes=0
    _hy2_ipv6_state() { echo ip6tables; }
    cleanup_table() {
        local file="$TMP/nat$1"
        shift 3
        case "$1" in
            -S) cat "$file" ;;
            -D)
                [ "$*" = "${fixture_spec/-A/-D}" ] || return 1
                if [[ $file == *6 ]]; then
                    if [ "$mode" = error ]; then return 1; fi
                    if [ "$mode" = ignored ]; then return 0; fi
                fi
                printf '%s\n' "$other" > "$file" ;;
            -A) writes=$((writes+1)); printf '%s\n' "$*" >> "$file" ;;
            *) return 1 ;;
        esac
    }
    iptables() { cleanup_table 4 "$@"; }
    ip6tables() { cleanup_table 6 "$@"; }
    printf '{"protocol":"hysteria2","port":443,"hop_ranges":"2053"}' > "$NODES_DIR/node.json"
    printf '%s\n' "$other" "$fixture_spec" > "$TMP/nat4"
    cp "$TMP/nat4" "$TMP/nat6"
    for mode in error ignored; do
        writes=0
        _hy2_cleanup_all_hops >/dev/null 2>&1 && return 1
        [[ $writes == 1 && $(cat "$TMP/nat4") == "$other"$'\n'"$fixture_spec" ]] &&
            cmp "$TMP/nat4" "$TMP/nat6" || return 1
    done
    mode=ok
    _hy2_cleanup_all_hops || return 1
    [[ $(cat "$TMP/nat4") == "$other" && $(cat "$TMP/nat6") == "$other" ]]
)

hop_replay_exact() (
    local rule='-A PREROUTING -p udp --dport 1000 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443'
    local quoted mode=ok
    quoted=${rule/xray-deploy-hy2-hop/\"xray-deploy-hy2-hop\"}
    replay_table() {
        local table="$TMP/replay-$1"
        shift 3
        case "$1" in
            -S) [ "$mode" != unknown ] && cat "$table" ;;
            -A) [ "$mode" = discard ] || printf '%s\n' "$*" >> "$table" ;;
            *) return 1 ;;
        esac
    }
    iptables() { replay_table v4 "$@"; }
    ip6tables() { replay_table v6 "$@"; }
    printf '%s\n' "${rule}0" > "$TMP/replay-v4"
    printf '%s\n' "$quoted" > "$TMP/replay-v6"
    _hy2_restore_hop_rules "4 $quoted" "4 $rule" "6 $rule" || return 1
    _hy2_restore_hop_rules "4 $rule" "6 $quoted" || return 1
    [[ $(cat "$TMP/replay-v4") == "${rule}0"$'\n'"$rule" && $(cat "$TMP/replay-v6") == "$quoted" ]] || return 1
    mode=unknown
    _hy2_restore_hop_rules "4 ${rule}1" "6 ${rule}1" && return 1
    [[ $(wc -l < "$TMP/replay-v4") == 2 && $(wc -l < "$TMP/replay-v6") == 1 ]] || return 1
    mode=discard
    ! _hy2_restore_hop_rules "6 ${rule}1"
)

reset_entry_guards() (
    local journal snap
    snap=$(_reset_snapshot_path)
    journal=$(_reset_journal_path)
    # 使用真实三层锁，仍在临时目录内运行；不操作系统服务或防火墙。
    _hy2_hop_cleanup_candidates() { :; }
    _hy2_clear_hop_rules() {
        [[ $XRAY_DEPLOY_INSTALL_LOCK_HELD == 1 && $XRAY_DEPLOY_LOCK_HELD == 1 && $XRAY_DEPLOY_CORE_LOCK_HELD == 1 ]] &&
            touch "$TMP/locked"
    }
    _init_config_if_empty() { _config_write_merged '{"inbounds":[]}'; }
    rm "$CONFIG_DIR/15_version.json"
    printf '{}' > "$NODES_DIR/n.json"
    _reset_config <<< n >/dev/null 2>&1 || return 1
    [ -f "$NODES_DIR/n.json" ] && [ ! -e "$TMP/locked" ] || return 1
    touch "$NODES_DIR/n.porttxn"
    _reset_config <<< y >/dev/null 2>&1 && return 1
    [ -f "$NODES_DIR/n.porttxn" ] && [ ! -e "$snap" ] || return 1
    rm "$NODES_DIR/n.porttxn"
    touch "$STATE_DIR/coretxn.blocked"
    _reset_config <<< y >/dev/null 2>&1 && return 1
    [ -f "$NODES_DIR/n.json" ] && [ ! -e "$TMP/locked" ] || return 1
    rm "$STATE_DIR/coretxn.blocked"
    _reset_config <<< y >/dev/null 2>&1 || return 1
    [ -f "$TMP/locked" ] && [ ! -f "$NODES_DIR/n.json" ] && [ ! -e "$journal" ] || return 1
    mkdir "$snap"
    printf '{}{}' > "$journal"
    _reset_config_recover >/dev/null 2>&1 && return 1
    [ -f "$journal.corrupt" ] && [ -d "$snap" ] || return 1
    ! _txn_allow_config_write >/dev/null 2>&1
)

reset_geo_required() (
    local file
    XRAY_BIN=/bin/true
    mkdir -p "$ASSET_DIR"
    printf original > "$NODES_DIR/node"
    _hy2_hop_cleanup_candidates() { :; }
    _hy2_clear_hop_rules() { touch "$TMP/cleanup-started"; }
    _restart_xray_verified() { :; }
    _xray_block_outbound_json() { echo '{"protocol":"blackhole","tag":"block"}'; }
    for file in geosite.dat geoip.dat; do
        printf data > "$ASSET_DIR/geosite.dat"
        printf data > "$ASSET_DIR/geoip.dat"
        : > "$ASSET_DIR/$file"
        _reset_config <<< y > "$TMP/geo-error" 2>&1 && return 1
        grep -q 'Geo 数据管理' "$TMP/geo-error" || return 1
        [[ -f $CONFIG_DIR/15_version.json && -f $NODES_DIR/node && ! -e $TMP/cleanup-started &&
           ! -e $BACKUP_DIR/confs.lastbak && ! -e $DEPLOY_DIR/.reset-journal.json ]] || return 1
    done
    printf data > "$ASSET_DIR/geoip.dat"
    _reset_config <<< y >/dev/null 2>&1 || return 1
    [[ -f $TMP/cleanup-started && ! -e $NODES_DIR/node ]] &&
        _config_jq -e '.inbounds == [] and (.routing.rules | length > 0)' >/dev/null
)

setup_case guards
check '空配置仍需确认，三层锁与未完成事务保护恢复现场' reset_entry_guards
setup_case reset_geo
check '已有核心时任一 Geo 为空都保留配置、节点和备份，补齐后可重置' reset_geo_required
setup_case cleanup
check '批量跳跃清理精确匹配双栈，查询失败和非法区间不删除' cleanup_batch
setup_case partial_cleanup
check '双栈删除失败或命令假成功时只补缺项，重试保留其它规则' cleanup_failure_replays
setup_case replay
check '跳跃回补逐行精确匹配，查询失败不加规则，写后复查' hop_replay_exact
setup_case local_files
check '重置失败与重复恢复保留本地文件，成功重置清空原目录' reset_local_files
setup_case damaged
check '损坏配置可重置，写满后移回原件，保留可用备份' reset_damaged_config
setup_case interrupted_cleanup
check 'prepared 缺快照不报成功，回滚清理中断不重放残缺快照' reset_cleanup_retry
setup_case phases
check '已提交重置可重试重启，已验证阶段只清理' reset_phases
setup_case sync
check '重置失败后按日志回补规则，失败时可在下次启动恢复' reset_sync_failure

setup_case subsets
check '56 组配置变更可往返、重复写入不改变文件' config_field_subsets
setup_case integrity
check '坏片段不能污染备份，混合现场可按字节恢复' snapshot_integrity
setup_case retry
check '损坏 reset 快照保留日志、配置和节点，修复后可重试' reset_snapshot_retry

setup_case roundtrip
check '配置往返和恢复保留未变文件并收紧权限' config_roundtrip

setup_case traversal
check '配置字段名路径穿越整体拒绝' config_path_traversal_rejected
check '非法字段和多份 JSON 在写入前整体拒绝' config_rejects_stream_without_writing

setup_case tags
check '批量补 tag 避开冲突且重复运行不写配置' auto_tag_batch_is_stable

setup_case atomic
check '原子写失败保留旧 JSON' atomic_write_keeps_old_on_invalid_json
check '链接改写按最后一个 @ 分割' link_at_split_uses_last_at

setup_case nodes
check '节点批量读取与损坏文件回退' node_rows_batch_and_fallback

setup_case perf
check '100 节点查看路径不超过 2 次 jq' view_nodes_uses_single_jq_pass

setup_case lookup
check '100 节点查重、跳跃检查和启动采纳共用不超过 8 次 jq，坏文件回退不丢身份' node_lookup_is_batched

setup_case masq
check '伪装描述批量读取保持单节点语义' masq_desc_rows_are_batched

setup_case backup
check 'lastbak 缺失时使用 .old 恢复' backup_restore_uses_old_if_last_missing

printf 'invariants: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
