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
    NODES_DIR="$DEPLOY_DIR/nodes"
    LOG_DIR="$DEPLOY_DIR/logs"
    CERT_DIR="$DEPLOY_DIR/certs"
    BIN_DIR="$DEPLOY_DIR/bin"
    XRAY_BIN="$BIN_DIR/xray"
    rm -rf "${TMP:?}/$name"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR" "$BACKUP_DIR"
    printf '{"version":{"min":"26.4.25","max":""}}' > "$CONFIG_DIR/15_version.json"
}

config_roundtrip() (
    local payload='{"version":{"min":"26.4.25","max":""},"log":{"loglevel":"warning"},"inbounds":[{"tag":"a","port":443}],"customTop":{"nested":[1,true,null,"中文"]}}'
    _config_write_merged "$payload" || return 1
    local first second
    first=$(_config_merged | jq -S -c .) || return 1
    second=$(printf '%s' "$payload" | jq -S -c .) || return 1
    [ "$first" = "$second" ] || return 1
    _config_write_merged "$payload" || return 1
    [ "$(_config_merged | jq -S -c .)" = "$first" ]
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
    _atomic_write_json() { printf 'Unexpected write: %s\n' "$1" >&2; exit 1; }
    for input in '{"log":{}}{"dns":{}}' '[1] {"log":{}}' '{"bad\n":1}'; do
        if _config_write_merged "$input" 2>/dev/null; then
            printf '意外接受配置: %s\n' "$input"
            return 1
        fi
    done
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
    [ "$(_config_merged | jq -r '.version.max')" = "" ]
)

setup_case roundtrip
check '配置 write->merge 往返' config_roundtrip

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
