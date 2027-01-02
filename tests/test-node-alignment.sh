#!/bin/bash
# 离线节点契约; 只改临时 fixture, 不触碰宿主服务。
# 桩函数与渲染上下文 R_* 由 source 进来的生产模块间接消费。
# shellcheck disable=SC2329,SC2034
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d) || exit 1
trap 'case "$TMP" in "${TMPDIR:-/tmp}"/tmp.*) rm -rf "$TMP" ;; esac' EXIT
(
. "$ROOT/lib/00-common.sh"
DEPLOY_DIR="$TMP"
CONFIG_DIR="$TMP/confs" BACKUP_DIR="$TMP/state/backup"
. "${NODE_ALIGNMENT_NODES_MODULE:-$ROOT/lib/50-nodes.sh}"
_xray_supports() { return 1; } # 模拟稳定版的二进制带宽单位
. "$ROOT/lib/51-reality-pq.sh"
NODES_DIR="$TMP/nodes" CERT_DIR="$TMP/certs" STATE_DIR="$TMP/state"
mkdir -p "$NODES_DIR" "$CERT_DIR" "$STATE_DIR"
GREEN='' RED='' YELLOW='' NC='' CYAN='' SKYBLUE=''
passed=0 failed=0
check() { local label="$1"; shift; if "$@"; then passed=$((passed+1)); else failed=$((failed+1)); printf 'FAIL: %s\n' "$label"; fi; }
eq() { [ "$1" = "$2" ]; }
contains() { [[ "$1" == *"$2"* ]]; }
lacks() { ! contains "$1" "$2"; }
_info() { :; }; _tip() { :; }; _success() { :; }; _warn() { :; }; _error() { printf '%s\n' "$*" >> "$TMP/errors"; }
_url_encode() { jq -rn --arg v "$1" '$v | @uri'; }
actual_config_jq=$(declare -f _config_jq)
# 后面的用例会在模块作用域内定义 _hy2_persist_iptables 桩, 先留一份真实实现给需要真实持久化的用例。
actual_persist_iptables=$(declare -f _hy2_persist_iptables) || { printf 'missing _hy2_persist_iptables\n' >&2; exit 1; }
_config_jq() { printf call >> "$TMP/preflight"; return 1; }
_ensure_unique_name() { return 0; }
_tpl_path() { printf '%s/templates/%s.server.jsonc' "$ROOT" "$1"; }
_commit_node_txn_locked() { printf '%s' "$2" > "$TMP/inbound.json"; printf '%s' "$3" > "$TMP/committed.json"; }

# 多选删除的路由清理必须逐元素判定: 单元素/混装数组/标量(Xray StringList 接受逗号串)三种
# inboundTag 形态都要移除(旧实现的数组 index 恒为 null, 且 []? 对标量产出空流 ⇒ 留下僵尸规则)。
multi_delete_routing() (
    local dir="$TMP/multidel"
    CONFIG_DIR="$dir/confs" NODES_DIR="$dir/nodes" STATE_DIR="$dir/state" BACKUP_DIR="$dir/backup"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR" "$BACKUP_DIR"
    eval "$actual_config_jq"
    _with_config_lock() { "$@"; }
    _backup_config() { return 0; }
    _restart_xray_verified() { return 0; }
    _reset_journal_path() { printf '%s\n' "$STATE_DIR/reset.txn"; }
    _core_txn_pending_probe() { return 0; }
    _with_core_lock() { "$@"; }
    _txn_allow_config_write() { _with_core_lock _core_txn_pending_probe; }
    _config_write_merged '{"version":{"min":"26.4.25","max":""},"inbounds":[{"tag":"tun-a"},{"tag":"tun-b"},{"tag":"node-1"}],"routing":{"rules":[{"inboundTag":["tun-a"],"outboundTag":"direct"},{"inboundTag":["tun-a","other"],"outboundTag":"block"},{"inboundTag":"tun-a","outboundTag":"scalar"},{"inboundTag":"tun-a,tun-b","outboundTag":"scalar-list"},{"inboundTag":"node-1","outboundTag":"node-rule"},{"inboundTag":"tun-ab","outboundTag":"prefix-keep"},{"inboundTag":["tun-ab"],"outboundTag":"prefix-keep2"},{"inboundTag":["keep"],"outboundTag":"direct"},{"inboundTag":null,"outboundTag":"block"}]}}' || exit 1
    printf '{"tag":"node-1","name":"n","protocol":"vless-tcp-reality-vision","tunnel_tag":"tun-a"}' > "$NODES_DIR/node-1.json"
    _reality_tunnel_has_surviving_refs() { return 1; }
    local id; id=$(_node_identity node-1) || exit 1
    _delete_node_apply_multi node-1 "$id" >/dev/null 2>&1 || exit 1
    # 引用 tun-a 的四条规则(数组单元素/数组混装/标量/逗号串)全删;
    # tun-a 的子串前缀 tun-ab(标量与数组)与 ["keep"] 必须保留, null 保留。
    _config_jq -e '([.routing.rules[] | select(.inboundTag == "tun-ab")] | length == 1)
        and ([.routing.rules[] | select(.inboundTag == ["tun-ab"])] | length == 1)
        and ([.routing.rules[] | select(.inboundTag == ["keep"])] | length == 1)
        and ([.routing.rules[] | select(.inboundTag == ["tun-a"] or .inboundTag == "tun-a" or .inboundTag == "tun-a,tun-b" or .inboundTag == ["tun-a","other"] or .inboundTag == "node-1")] | length == 0)' >/dev/null 2>&1 || exit 1
    _config_jq -e '([.inbounds[] | .tag] | index("tun-a")) == null' >/dev/null 2>&1 || exit 1
)
check 'multi-delete removes tunnel routing rules by element' multi_delete_routing

delete_all_probe() (
    local d="$TMP/delete-all" bad change rows
    CONFIG_DIR="$d/confs" NODES_DIR="$d/nodes" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR" "$BACKUP_DIR"
    eval "$actual_config_jq"
    clear() { :; }
    _press_any_key() { :; }
    _with_config_lock() { "$@"; }
    _with_core_lock() { "$@"; }
    _txn_allow_config_write() { :; }
    _backup_config() { :; }
    _restart_xray_verified() { echo restart >> "$d/restarts"; }
    _delete_node_hop_args() { echo teardown >> "$d/actions"; }
    _hy2_purge_self_certs() { :; }
    _hy2_ask_purge_self_certs() {
        case "$change" in
            add) echo '{"tag":"C"}' > "$NODES_DIR/C.json" ;;
            replace) echo '{"tag":"B","name":"changed"}' > "$NODES_DIR/B.json" ;;
        esac
    }
    _config_write_merged '{"inbounds":[{"tag":"A"},{"tag":"B"},{"tag":"external"}],"routing":{"rules":[]}}' || return 1
    echo '{"tag":"A","name":"Alpha"}' > "$NODES_DIR/A.json"
    change=none
    for bad in '' $'  \n' '{} {}' '[]' '{'; do
        printf '%s' "$bad" > "$NODES_DIR/B.json"
        rows=$(_node_rows) && return 1
        [ "$(cut -d$'\x1f' -f1 <<< "$rows")" = $'A\nB' ] || return 1
        _node_identity B >/dev/null && return 1
        _delete_node <<< $'a\ny' > "$d/output"
        if grep -q '确认删除全部' "$d/output"; then return 1; fi
        [ -f "$NODES_DIR/A.json" ] && [ -f "$NODES_DIR/B.json" ] || return 1
    done
    # 模拟列表显示后、输入 a 前，B 已被另一会话替换。
    echo '{"tag":"B","name":"Beta"}' > "$NODES_DIR/B.json"
    (
        read() {
            if [ "${!#}" = choice ]; then echo '{"tag":"B","name":"new"}' > "$NODES_DIR/B.json"; fi
            builtin read -r "$@"
        }
        _delete_node <<< $'a\ny' > "$d/output"
    )
    if grep -q '确认删除全部' "$d/output" || [ -e "$d/actions" ]; then return 1; fi
    grep -q '"new"' "$NODES_DIR/B.json" || return 1
    for change in replace add none; do
        echo '{"tag":"B","name":"Beta"}' > "$NODES_DIR/B.json"
        _delete_node <<< $'a\ny' > "$d/output"
        grep -q '确认删除全部 2 个节点' "$d/output" || return 1
        [ "$change" = none ] && break
        [ ! -e "$d/actions" ] && [ ! -e "$d/restarts" ] || return 1
        [ -f "$NODES_DIR/A.json" ] && [ -f "$NODES_DIR/B.json" ] || return 1
        _config_jq -e '[.inbounds[].tag] == ["A","B","external"]' >/dev/null || return 1
        if [ "$change" = add ]; then rm "$NODES_DIR/C.json" || return 1; fi
    done
    [ "$(_node_count)" = 0 ] && [ "$(cat "$d/restarts")" = restart ] &&
        _config_jq -e '[.inbounds[].tag] == ["external"]' >/dev/null
)
check '全删拒绝异常元数据和确认后的节点变化，仅删除确认范围内的节点' delete_all_probe

# 单删普通 Reality 节点也必须移除以节点自身 tag 绑定的路由规则。
single_delete_node_routing() (
    local dir="$TMP/singledel"
    CONFIG_DIR="$dir/confs" NODES_DIR="$dir/nodes" STATE_DIR="$dir/state" BACKUP_DIR="$dir/backup"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR" "$BACKUP_DIR"
    eval "$actual_config_jq"
    _with_config_lock() { "$@"; }
    _backup_config() { return 0; }
    _restart_xray_verified() { return 0; }
    _reset_journal_path() { printf '%s\\n' "$STATE_DIR/reset.txn"; }
    _core_txn_pending_probe() { return 0; }
    _with_core_lock() { "$@"; }
    _txn_allow_config_write() { _with_core_lock _core_txn_pending_probe; }
    _config_write_merged '{"inbounds":[{"tag":"xd-reality-xhttp-443"}],"routing":{"rules":[{"inboundTag":["xd-reality-xhttp-443"],"outboundTag":"USA-Verizon1"},{"inboundTag":["keep"],"outboundTag":"direct"}]}}' || exit 1
    printf '{"tag":"xd-reality-xhttp-443","name":"Reality-XHTTP-443","protocol":"vless-xhttp-reality"}' > "$NODES_DIR/xd-reality-xhttp-443.json"
    _node_protocol_safe() { printf 'vless-xhttp-reality'; }
    _hy2_purge_self_certs() { :; }
    local id; id=$(_node_identity xd-reality-xhttp-443) || exit 1
    _delete_node_apply_single xd-reality-xhttp-443 "$id" >/dev/null 2>&1 || exit 1
    _config_jq -e '([.routing.rules[] | select(.inboundTag == ["xd-reality-xhttp-443"])] | length == 0)
        and ([.routing.rules[] | select(.inboundTag == ["keep"])] | length == 1)
        and ([.inbounds[] | select(.tag == "xd-reality-xhttp-443")] | length == 0)' >/dev/null 2>&1
)
check 'single-delete removes node routing rules' single_delete_node_routing

# 删除入口持有相同标签集合时，单删和多删的结果应相同。共享、归属不明的隧道均保留。
tunnel_delete_probe() (
    local mode="$1" refs="$2" d="$TMP/delete-$1-$2" id
    CONFIG_DIR="$d/conf" NODES_DIR="$d/nodes" STATE_DIR="$d/state"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR"
    eval "$actual_config_jq"
    echo '{"inbounds":[{"tag":"a"},{"tag":"tun"},{"tag":"keep"}],"routing":{"rules":[{"inboundTag":["a"]},{"inboundTag":"tun,other"},{"inboundTag":["keep"]}]}}' > "$CONFIG_DIR/in.json"
    echo '{"tag":"a","protocol":"vless-xhttp-reality","tunnel_tag":"tun"}' > "$NODES_DIR/a.json"
    _reality_tunnel_has_surviving_refs() { return "$refs"; }
    _hy2_purge_self_certs() { :; }
    _mutate_config() { _config_jq "$@" > "$d/result"; }
    id=$(_node_identity a) || return 1
    "_delete_node_apply_$mode" a "$id" || return 1
    jq -e --argjson refs "$refs" '
        ([.inbounds[].tag] == (if $refs == 1 then ["keep"] else ["tun","keep"] end))
        and ([.routing.rules[].inboundTag] == (if $refs == 1 then [["keep"]] else ["tun,other",["keep"]] end))
    ' "$d/result" >/dev/null
)
for mode in single multi; do
    for refs in 0 1 2; do
        check "删除节点与隧道路由一致 $mode refs=$refs" tunnel_delete_probe "$mode" "$refs"
    done
done

# 新节点 UDP 端口落进其它节点已启用的跳跃区间会被 PREROUTING DNAT 静默劫持, 必须重问;
# 改端口时节点自身的跳跃区间不算冲突。
hop_range_port_conflict() (
    local dir="$TMP/hop-port" out
    NODES_DIR="$dir/nodes"
    rm -rf "$dir"; mkdir -p "$NODES_DIR"
    printf '{"tag":"xd-hy2-40000","name":"hy2","protocol":"hysteria2","port":40000,"hop_ranges":"20000-50000"}' \
        > "$NODES_DIR/xd-hy2-40000.json"
    out=$(printf '25000\n61000\n' | _input_port udp 2>/dev/null)
    [ "$out" = "61000" ] || return 1
    out=$(printf '25000\n' | _input_port udp xd-hy2-40000 2>/dev/null)
    [ "$out" = "25000" ] || return 1
    # 他人元数据损坏 = 占用未知; 按冲突处理(fail-closed), 端口重问直至 EOF 取消。
    printf '{broken' > "$NODES_DIR/bad.json"
    out=$(printf '61000\n' | _input_port udp 2>/dev/null)
    [ -z "$out" ]
)
check 'UDP port inside another node hop range is rejected' hop_range_port_conflict

# 跳跃范围输入允许全角/半角逗号混用: 解析入口归一, 切词仍按半角逗号。
check 'hop ranges parse mixed full/half-width commas' eq "$(_parse_hop_ranges '11，13，15-17')" "$(_parse_hop_ranges '11,13,15-17')"

# 任何已排除、被监听或已写入配置的候选都不能在重试耗尽时被返回。
tunnel_port_probe() (
    local occupied port
    _gen_random_port() { printf 4444; }
    _input_port() { printf 443; }
    _check_port_occupied() { [ "$occupied" = listen ]; }
    _check_port_in_config() { [ "$occupied" = config ]; }
    for occupied in listen config; do
        port=$(_gen_free_tunnel_port 443) && return 1
        [ -z "$port" ] || return 1
        _prompt_reality_ports tunnel example.test >/dev/null && return 1
    done
    occupied=none
    port=$(_gen_free_tunnel_port 4444) && return 1
    [ -z "$port" ] && [ "$(_gen_free_tunnel_port 443)" = 4444 ]
)
check '隧道端口重试耗尽后取消创建' tunnel_port_probe

# 输入完成后其他事务可能抢占端口，写入时须按锁内元数据复核，失败不得安装服务或改动规则。
hop_locked_probe() (
    local dir="$TMP/hop-locked"
    CONFIG_DIR="$dir/conf" NODES_DIR="$dir/nodes"
    mkdir -p "$NODES_DIR" "$CONFIG_DIR"
    eval "$actual_config_jq"
    _txn_allow_config_write() { :; }
    _hy2_gen_newmeta() { touch "$dir/changed"; return 1; }
    echo '{"tag":"self","protocol":"hysteria2","port":443}' > "$NODES_DIR/self.json"
    echo '{"inbounds":[{"tag":"self","protocol":"hysteria","port":443}]}' > "$CONFIG_DIR/in.json"
    _range_hits_other_udp self 443 443 500:550 && return 1
    echo '{"hop_ranges":"550-600"}' > "$NODES_DIR/other.json"
    _hy2_hop_txn_locked add "$NODES_DIR/self.json" 443 443 500:550 && return 1
    [ ! -e "$dir/changed" ] || return 1
    echo '{}' > "$NODES_DIR/other.json"
    _hy2_hop_txn_locked add "$NODES_DIR/self.json" 443 443 500:550 && return 1
    [ -e "$dir/changed" ]
)
check '锁内复核最后一段端口冲突' hop_locked_probe

# 反向检查: 新跳跃区间覆盖 config 里的 UDP 入站时要命中。
udp_range_conflict_probe() (
    local dir="$TMP/udp-range"
    NODES_DIR="$dir/nodes"
    rm -rf "$dir"; mkdir -p "$NODES_DIR"
    printf '{"tag":"xd-hy2-41000","protocol":"hysteria2","port":41000}' > "$NODES_DIR/xd-hy2-41000.json"
    eval "$actual_config_jq"
    CONFIG_DIR="$dir/conf"
    mkdir "$CONFIG_DIR"
    echo '{"inbounds":[{"protocol":"wireguard","port":"40000,45000"}]}' > "$CONFIG_DIR/in.json"
    _range_hits_other_udp xd-hy2-41000 41000 39900:40100 || return 1
    _range_hits_other_udp xd-hy2-41000 41000 46000:47000 && return 1
    # 本节点自身的监听端口不算冲突。
    echo '{"inbounds":[{"tag":"xd-hy2-41000","protocol":"hysteria","port":41000}]}' > "$CONFIG_DIR/in.json"
    _range_hits_other_udp xd-hy2-41000 41000 40000:42000 && return 1
    # 另一个 UDP 入站恰好与本节点同端口，不能一起排除。
    echo '{"inbounds":[{"tag":"other","protocol":"wireguard","port":41000}]}' > "$CONFIG_DIR/in.json"
    _range_hits_other_udp xd-hy2-41000 41000 1000 41000 || return 1
    echo '{broken' > "$CONFIG_DIR/in.json"
    _range_hits_other_udp xd-hy2-41000 41000 51000 2>/dev/null || return 1
    # 其它节点已启用的跳跃区间与本区间重叠也要拒绝(两条 DNAT 抢同一目的端口)。
    printf '{"tag":"xd-hy2-20000","protocol":"hysteria2","port":20000,"hop_ranges":"20000-50000"}' \
        > "$NODES_DIR/xd-hy2-20000.json"
    echo '{"inbounds":[]}' > "$CONFIG_DIR/in.json"
    _range_hits_other_udp xd-hy2-41000 41000 45000:46000 || return 1
    _range_hits_other_udp xd-hy2-41000 41000 51000:52000 && return 1
    # 自身已有的跳跃区间不算冲突(改区间/重开跳跃时复用同一范围)。
    rm -f "$NODES_DIR/xd-hy2-20000.json"
    printf '{"tag":"xd-hy2-41000","protocol":"hysteria2","port":41000,"hop_ranges":"40000-42000"}' \
        > "$NODES_DIR/xd-hy2-41000.json"
    _range_hits_other_udp xd-hy2-41000 41000 40000:42000 && return 1
    # 他人元数据损坏 = 未知占用, 同样按冲突处理(fail-closed)。
    printf '{broken' > "$NODES_DIR/bad.json"
    _range_hits_other_udp xd-hy2-41000 41000 60000:61000 || return 1
    return 0
)
check 'hop range conflict covers Xray UDP inbounds and other hop ranges' udp_range_conflict_probe

# hop_ranges 是合法 JSON 但值非法时, 必须按"元数据不可读"处理(单文件和批量同口径);
# 必须逐项校验所有 token, 否则混合合法/非法、越界、倒置区间会绕过冲突判定。
hop_ranges_invalid_value_fail_closed() (
    local dir="$TMP/hop-badval" bad
    NODES_DIR="$dir/nodes"
    rm -rf "$dir"; mkdir -p "$NODES_DIR"
    for bad in ',,' 'garbage' ' ' '40000-42000,garbage' '70000' '42000-40000'; do
        printf '{"tag":"xd-hy2-badval","protocol":"hysteria2","port":40000,"hop_ranges":"%s"}' "$bad" \
            > "$NODES_DIR/xd-hy2-badval.json"
        _port_in_hop_ranges 61000 2>/dev/null || return 1
        _range_hits_other_udp '' '' 60000:61000 2>/dev/null || return 1
    done
    # 阴性对照: 上一轮实现只校验首个合法 token 即 break, 混合值会放行;
    # 证明本轮逐项校验的断言能捕获回归。
    (
        _read_hop_ranges() {
            local raw ranges tok valid=0
            raw=$(_read_hop_ranges_raw "$1") || return 1
            [ -n "$raw" ] || return 0
            ranges=$(printf '%s' "$raw" | tr ',' ' ' | tr '-' ':')
            for tok in $ranges; do
                if [[ "$tok" =~ ^[0-9]+(:[0-9]+)?$ ]]; then valid=1; break; fi
            done
            [ "$valid" -eq 1 ] || return 1
            printf '%s' "$ranges"
        }
        printf '{"tag":"xd-hy2-badval","protocol":"hysteria2","port":40000,"hop_ranges":"40000-42000,garbage"}' \
            > "$NODES_DIR/xd-hy2-badval.json"
        _port_in_hop_ranges 61000 2>/dev/null && return 1
        _range_hits_other_udp '' '' 60000:61000 2>/dev/null && return 1
        return 0
    ) || return 1
    return 0
)
check 'invalid hop_ranges value is treated as unreadable (fail-closed)' hop_ranges_invalid_value_fail_closed

# SS 的 network 使用 settings.network; allowedNetwork 属于 tunnel/dokodemo, 顶层写法不参与判定。
inbound_network_probe() (
    local dir="$TMP/net-probe"
    CONFIG_DIR="$dir/confs" BACKUP_DIR="$dir/backup" STATE_DIR="$dir/state"
    rm -rf "$dir"; mkdir -p "$CONFIG_DIR" "$BACKUP_DIR" "$STATE_DIR"
    eval "$actual_config_jq"
    _config_write_merged '{"inbounds":[
        {"tag":"ss-tcp","protocol":"shadowsocks","port":1,"settings":{"network":"tcp"}},
        {"tag":"ss-udp","protocol":"shadowsocks","port":2,"settings":{"network":"tcp,udp"}},
        {"tag":"ss-none","protocol":"shadowsocks","port":3,"settings":{}},
        {"tag":"ss-legacy","protocol":"shadowsocks","port":4,"settings":{"allowedNetwork":"udp"}},
        {"tag":"ss-top","protocol":"shadowsocks","port":5,"network":"udp"}]}' >/dev/null || return 1
    [ "$(_inbound_network ss-tcp)" = "tcp" ] || return 1
    [ "$(_inbound_network ss-udp)" = "tcp,udp" ] || return 1
    [ -z "$(_inbound_network ss-none)" ] || return 1
    [ -z "$(_inbound_network ss-legacy)" ] || return 1
    [ -z "$(_inbound_network ss-top)" ] || return 1
    [ -z "$(_inbound_network missing)" ]
)
check 'inbound network reads settings.network only' inbound_network_probe

# 跳跃冲突用的 UDP 入站枚举必须覆盖真实 config 能力, 端口范围也要展开。
udp_port_ranges_probe() (
    local dir="$TMP/udp-ranges" out
    CONFIG_DIR="$dir/confs" BACKUP_DIR="$dir/backup" STATE_DIR="$dir/state"
    rm -rf "$dir"; mkdir -p "$CONFIG_DIR" "$BACKUP_DIR" "$STATE_DIR"
    eval "$actual_config_jq"
    _config_write_merged '{"inbounds":[
        {"tag":"hy2","protocol":"hysteria","port":443},
        {"tag":"ss-udp","protocol":"shadowsocks","port":8443,"settings":{"network":"tcp,udp"}},
        {"tag":"ss-tcp","protocol":"shadowsocks","port":9443,"settings":{"network":"tcp"}},
        {"tag":"wg","protocol":"wireguard","port":"51820-51821"},
        {"tag":"socks","protocol":"socks","port":1080,"settings":{"udp":true}},
        {"tag":"vless","protocol":"vless","port":12345}]}' >/dev/null || return 1
    out=$(_xray_udp_port_ranges) || return 1
    contains "$out" '443:443' || return 1
    contains "$out" '8443:8443' || return 1
    contains "$out" '51820:51821' || return 1
    contains "$out" '1080:1080' || return 1
    ! contains "$out" '9443:9443' || return 1
    ! contains "$out" '12345:12345'
)
check 'UDP port range enumerator matches Xray inbound capabilities' udp_port_ranges_probe

# 渲染并执行真实创建事务; metadata 保留服务端方向。
R_LISTEN=0.0.0.0 R_PORT=443 R_TAG=hy2-test R_AUTH=secret
R_CERT_FILE=/fixture/cert.pem R_KEY_FILE=/fixture/key.pem R_CONGESTION=bbr
_render_template "$ROOT/templates/hysteria2.server.jsonc" > "$TMP/rendered.json"
check 'new settings.clients auth' jq -e '.settings.clients[0].auth == "secret" and (.settings | has("users") | not)' "$TMP/rendered.json"
check 'default masquerade omitted' jq -e '.streamSettings.hysteriaSettings | has("masquerade") | not' "$TMP/rendered.json"
check 'network and version unchanged' jq -e '.streamSettings.network == "hysteria" and .settings.version == 2 and .streamSettings.hysteriaSettings.version == 2' "$TMP/rendered.json"
for up in '' 1kbps 524287bps; do
    rc=0
    _commit_hy2_node_txn_locked hy2-test node server 443 0.0.0.0 secret sni false '' force-brutal "$up" '' '' '' '' /fixture/cert.pem /fixture/key.pem || rc=$?
    check "force-brutal rejects [$up] before mutation" eq "$rc" 1
    check "force-brutal [$up] no config preflight" test ! -e "$TMP/preflight"
    check "force-brutal [$up] no committed state" test ! -e "$TMP/committed.json"
done
for up in '100 mbps' 512kbps '0.5 gbps'; do
    check "positive force bandwidth [$up]" _hy2_force_brutal_up_valid "$up"
done
rc=0
_commit_hy2_node_txn_locked hy2-test node server 443 0.0.0.0 secret sni false '' force-brutal '80 mbps' '20 mbps' '' '' '' /fixture/cert.pem /fixture/key.pem || rc=$?
check 'valid force transaction succeeds' eq "$rc" 0
check 'new auth survives real transaction' jq -e '.settings.clients[0].auth == "secret"' "$TMP/inbound.json"
check 'server direction preserved in config' jq -e '.streamSettings.finalmask.quicParams | .brutalUp == "80 mbps" and .brutalDown == "20 mbps"' "$TMP/inbound.json"
check 'server direction preserved in metadata' jq -e '.brutal_up == "80 mbps" and .brutal_down == "20 mbps"' "$TMP/committed.json"
link=$(_rebuild_hy2_link "$TMP/committed.json")
check 'URI client upload is server download' contains "$link" '&up=20%20mbps'
check 'URI client download is server upload' contains "$link" '&down=80%20mbps'
rc=0
_commit_hy2_node_txn_locked hy2-test node server 443 0.0.0.0 secret sni false '' force-brutal '80 mbps' '' '' '' '' /fixture/cert.pem /fixture/key.pem || rc=$?
check 'one-sided force transaction succeeds' eq "$rc" 0
link=$(_rebuild_hy2_link "$TMP/committed.json")
check 'one-sided URI writes unlimited side as 0' contains "$link" '&up=0'
check 'one-sided URI keeps configured side' contains "$link" '&down=80%20mbps'
rc=0
_commit_hy2_node_txn_locked hy2-test node server 443 0.0.0.0 secret sni false '' brutal '' '' '' '' '' /fixture/cert.pem /fixture/key.pem || rc=$?
check 'ordinary brutal empty bandwidth remains accepted' eq "$rc" 0
check 'ordinary brutal empty omits both fields' jq -e '.streamSettings.finalmask.quicParams | has("brutalUp") or has("brutalDown") | not' "$TMP/inbound.json"
link=$(_rebuild_hy2_link "$TMP/committed.json")
check 'ordinary brutal URI empty omits upload' lacks "$link" '&up='

# 两个方向都走创建路径, 并带既有字节快照用于保护。
creation_fixture() {
    printf '{"existing":"config"}\n' > "$TMP/inbound.json"
    printf '{"existing":"metadata"}\n' > "$TMP/committed.json"
    cp "$TMP/inbound.json" "$TMP/before-inbound.json"
    cp "$TMP/committed.json" "$TMP/before-committed.json"
    : > "$TMP/preflight"
    : > "$TMP/errors"
}
creation_invoke() {
    rc=0
    _commit_hy2_node_txn_locked hy2-test node server 443 0.0.0.0 secret sni false '' "$1" "$2" "$3" '' '' '' /fixture/cert.pem /fixture/key.pem || rc=$?
}
creation_rejected() {
    local label="$1"
    check "$label rejects" eq "$rc" 1
    check "$label rejects before config preflight" test ! -s "$TMP/preflight"
    check "$label preserves config bytes" cmp -s "$TMP/before-inbound.json" "$TMP/inbound.json"
    check "$label preserves metadata bytes" cmp -s "$TMP/before-committed.json" "$TMP/committed.json"
    check "$label reports invalid rate" test -s "$TMP/errors"
}
creation_committed() {
    local label="$1" cc="$2" up="$3" down="$4"
    check "$label succeeds" eq "$rc" 0
    check "$label config direction and empty omission" jq -e --arg cc "$cc" --arg up "$up" --arg down "$down" '
        .streamSettings.finalmask.quicParams == ({congestion: $cc}
            + (if $up == "" then {} else {brutalUp: $up} end)
            + (if $down == "" then {} else {brutalDown: $down} end))' "$TMP/inbound.json"
    check "$label metadata direction" jq -e --arg cc "$cc" --arg up "$up" --arg down "$down" '
        .congestion == $cc and .brutal_up == $up and .brutal_down == $down' "$TMP/committed.json"
}
creation_fixture
creation_invoke force-brutal 1kbps ''
creation_rejected 'creation force-up=1kbps'
creation_fixture
creation_invoke force-brutal 0.5mbps ''
creation_committed 'creation force-up=0.5mbps' force-brutal 0.5mbps ''
for rate in 1kbps 524287bps not-a-rate; do
    rc=0
    _hy2_brutal_rate_valid "$rate" || rc=$?
    check "shared rate rejects [$rate]" eq "$rc" 1
done

# 两种 CDN 传输都保留既有 Firefox, 缺省 fp 回落 Chrome。
for proto in vless-xhttp-cdn vless-ws-cdn; do
    jq -n --arg p "$proto" '{protocol:$p,name:"cdn",link_addr:"edge",port:443,uuid:"id",host:"site.example",path:"/path",fp:"firefox"}' > "$TMP/cdn.json"
    link=$(_rebuild_cdn_link "$TMP/cdn.json")
    check "$proto URI preserves Firefox" contains "$link" '&fp=firefox&'
    jq 'del(.fp)' "$TMP/cdn.json" > "$TMP/default.json"
    link=$(_rebuild_cdn_link "$TMP/default.json")
    check "$proto URI defaults Chrome" contains "$link" '&fp=chrome&'
done

# XHTTP+VLESS Encryption 自动 Vision: 只有 xhttp 链接携带 flow, WS 与无 flow 元数据保持原样。
ENC_ENABLED=0
check 'xhttp flow stays empty without ENC' eq '' "$(_xhttp_enc_flow)"
ENC_ENABLED=1
check 'xhttp flow auto-enables Vision with ENC' eq 'xtls-rprx-vision' "$(_xhttp_enc_flow)"
ENC_ENABLED=0
jq -n '{protocol:"vless-xhttp-cdn",name:"cdn",link_addr:"edge",port:443,uuid:"id",host:"site.example",path:"/path",flow:"xtls-rprx-vision"}' > "$TMP/cdn-flow.json"
link=$(_rebuild_cdn_link "$TMP/cdn-flow.json")
check 'xhttp cdn rebuild keeps flow' contains "$link" '&flow=xtls-rprx-vision'
jq -n '{protocol:"vless-ws-cdn",name:"cdn",link_addr:"edge",port:443,uuid:"id",host:"site.example",path:"/path",flow:"xtls-rprx-vision"}' > "$TMP/ws-flow.json"
link=$(_rebuild_cdn_link "$TMP/ws-flow.json")
check 'ws cdn rebuild ignores flow' lacks "$link" 'flow='
jq -n '{protocol:"vless-xhttp-reality",name:"rx",link_addr:"edge",port:443,uuid:"id",sni:"site.example",public_key:"pk",short_id:"sid",path:"/p",flow:"xtls-rprx-vision"}' > "$TMP/reality-flow.json"
link=$(_rebuild_reality_link "$TMP/reality-flow.json") || link=""
check 'xhttp reality rebuild keeps flow' contains "$link" '&flow=xtls-rprx-vision'
jq 'del(.flow)' "$TMP/reality-flow.json" > "$TMP/reality-no-flow.json"
link=$(_rebuild_reality_link "$TMP/reality-no-flow.json") || link=""
check 'xhttp reality rebuild omits empty flow' lacks "$link" 'flow='
jq -n '{protocol:"vless-xhttp-reality",name:"rx-empty-sid",link_addr:"edge",port:443,uuid:"id",
    sni:"site.example",public_key:"pk",short_id:"",short_id_empty_allowed:true,path:"/p",flow:""}' > "$TMP/reality-empty-sid.json"
link=$(_rebuild_reality_link "$TMP/reality-empty-sid.json") || link=""
check 'reality rebuild accepts explicitly allowed empty short id' contains "$link" '&sid='
jq 'del(.short_id_empty_allowed)' "$TMP/reality-empty-sid.json" > "$TMP/reality-empty-sid-unproven.json"
rc=0; out=$(_rebuild_reality_link "$TMP/reality-empty-sid-unproven.json") || rc=$?
check 'reality rebuild rejects unproven empty short id' eq "$rc" 1
check 'reality rebuild prints nothing for unproven empty short id' eq "$out" ""
jq 'del(.short_id)' "$TMP/reality-empty-sid.json" > "$TMP/reality-no-sid.json"
rc=0; out=$(_rebuild_reality_link "$TMP/reality-no-sid.json") || rc=$?
check 'reality rebuild rejects missing short id' eq "$rc" 1
check 'reality rebuild prints nothing when short id is missing' eq "$out" ""

# 缺必填字段时重建必须失败: 调用方据此保留旧 share_link, 不能写出连不通的链接。
jq -n '{protocol:"vless-ws-cdn",name:"cdn",link_addr:"edge.example",port:80,uuid:"id",host:"site.example",path:"/p"}' > "$TMP/cdn-full.json"
link=$(_rebuild_cdn_link "$TMP/cdn-full.json") || link=""
check "cdn rebuild keeps host when fields exist" contains "$link" 'host=site.example'
jq 'del(.path)' "$TMP/cdn-full.json" > "$TMP/cdn-no-path.json"
rc=0; out=$(_rebuild_cdn_link "$TMP/cdn-no-path.json") || rc=$?
check "cdn rebuild rejects missing path" eq "$rc" 1
check "cdn rebuild prints nothing on failure" eq "$out" ""
jq -n '{protocol:"vless-enc",name:"enc",link_addr:"1.2.3.4",port:443,uuid:"id",encryption:"QUJD"}' > "$TMP/enc-full.json"
link=$(_rebuild_vless_enc_link "$TMP/enc-full.json") || link=""
check "enc rebuild keeps encryption when fields exist" contains "$link" 'encryption=QUJD'
jq 'del(.encryption)' "$TMP/enc-full.json" > "$TMP/enc-no-key.json"
rc=0; out=$(_rebuild_vless_enc_link "$TMP/enc-no-key.json") || rc=$?
check "enc rebuild rejects missing encryption" eq "$rc" 1
check "enc rebuild prints nothing on failure" eq "$out" ""

# 真实端口事务与恢复跑在 confdir/metadata fixture 上; 不取宿主锁、不碰服务。
eval "$actual_config_jq"
_with_config_lock() { "$@"; }
_restart_xray_verified() { return 0; }
# 真实事务闸门要求 reset/core 探测 helper 存在；本套件不创建任何未收敛账本。
_reset_journal_path() { printf '%s\n' "$STATE_DIR/reset.txn"; }
_core_txn_pending_probe() { return 0; }
_with_core_lock() { "$@"; }
_txn_allow_config_write() { _with_core_lock _core_txn_pending_probe; }
# 反向关联与正向同判据: 任意回环host+端口都算引用, 手改 target host 不能让删除漏掉在用节点。
refs_reality_for() (
    local dir="$TMP/reality-refs-$1"
    CONFIG_DIR="$dir/confs" NODES_DIR="$dir/nodes" STATE_DIR="$dir/state" BACKUP_DIR="$dir/backup"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR" "$BACKUP_DIR"
    jq -n '{inbounds:[
        {tag:"reality-a",protocol:"vless",streamSettings:{realitySettings:{target:"127.0.0.2:4444"}}},
        {tag:"reality-b",protocol:"vless",streamSettings:{realitySettings:{target:"[::1]:4444"}}},
        {tag:"reality-c",protocol:"vless",streamSettings:{realitySettings:{target:"10.1.1.1:4444"}}},
        {tag:"tun-4444",protocol:"tunnel",port:4444}]}' > "$CONFIG_DIR/07_inbounds.json"
    _find_reality_for_tunnel_tag tun-4444 | sort | tr '\n' ' '
)
check 'reverse tunnel refs accept any loopback target' eq 'reality-a reality-b ' "$(refs_reality_for 1)"
_warn() { printf '%s\n' "$*" >> "$TMP/warnings"; }
reality_fixture() {
    local dir="$1" shared="$2" addr_key="$3" peer_host="${4:-127.0.0.1}"
    DEPLOY_DIR="$TMP/$dir" CONFIG_DIR="$TMP/$dir/confs" NODES_DIR="$TMP/$dir/nodes"
    BACKUP_DIR="$TMP/$dir/backup"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR"
    jq -n --arg key "$addr_key" --arg peer "$peer_host:10443" --argjson shared "$shared" '
        {version:{min:"26.4.25",max:""},inbounds:([
            {tag:"xd-reality-vision-443",protocol:"vless",port:443,
             streamSettings:{network:"raw",security:"reality",realitySettings:{target:"127.0.0.1:10443",serverNames:["site.example"]}}},
            {tag:"reality-tunnel-node.00000000000000a1",protocol:"tunnel",listen:"127.0.0.1",port:10443,
             settings:{($key):"site.example",rewritePort:443,allowedNetwork:"tcp"}}
        ] + (if $shared then [{tag:"xd-reality-xhttp-9443",protocol:"vless",port:9443,
             streamSettings:{network:"xhttp",security:"reality",realitySettings:{target:$peer,serverNames:["site.example"]}}}] else [] end)),
         routing:{rules:[{type:"field",inboundTag:["reality-tunnel-node.00000000000000a1"],domain:["full:site.example"],outboundTag:"direct"},
                         {type:"field",inboundTag:["xd-reality-vision-443"],outboundTag:"USA-Verizon1"}]}}
    ' > "$DEPLOY_DIR/config-before.json"
    _config_write_merged "$(cat "$DEPLOY_DIR/config-before.json")" || return 1
    for tag in xd-reality-vision-443 xd-reality-xhttp-9443; do
        [ "$shared" = true ] || [ "$tag" = xd-reality-vision-443 ] || continue
        local port="${tag##*-}" proto=vless-tcp-reality-vision
        [ "$port" = 9443 ] && proto=vless-xhttp-reality
        jq -n --arg tag "$tag" --argjson p "$port" --arg proto "$proto" '
            {tag:$tag,protocol:$proto,port:$p,name:("Reality-"+($p|tostring)),reality_mode:"tunnel",
             tunnel_tag:"reality-tunnel-node.00000000000000a1",tunnel_port:10443,sni:"site.example",uuid:"id",
             link_addr:"edge.example",public_key:"key",short_id:"abcd",path:"/path",share_link:"old"}
        ' > "$NODES_DIR/$tag.json"
    done
}
for addr_key in address rewriteAddress; do
    label="shared $addr_key"
    reality_fixture "shared-$addr_key" true "$addr_key" 127.0.0.1 || exit 1
        cp "$NODES_DIR/xd-reality-xhttp-9443.json" "$DEPLOY_DIR/peer-before.json"
        rc=0; _reality_port_txn xd-reality-vision-443 "$NODES_DIR/xd-reality-vision-443.json" 443 8443 || rc=$?
        check "$label A port transaction succeeds" eq "$rc" 0
        check "$label A metadata keeps tunnel identity" jq -e '.tag == "xd-reality-vision-8443" and .port == 8443 and .tunnel_tag == "reality-tunnel-node.00000000000000a1" and .tunnel_port == 10443 and (.share_link | contains(":8443?"))' "$NODES_DIR/xd-reality-vision-8443.json"
        check "$label peer metadata bytes unchanged" cmp -s "$DEPLOY_DIR/peer-before.json" "$NODES_DIR/xd-reality-xhttp-9443.json"
        _config_merged > "$DEPLOY_DIR/config-after.json"
        check "$label only A config tag/port/route changes" jq -e --slurpfile before "$DEPLOY_DIR/config-before.json" 'del(.inbounds[0].tag,.inbounds[0].port,.routing.rules[1].inboundTag) == ($before[0] | del(.inbounds[0].tag,.inbounds[0].port,.routing.rules[1].inboundTag)) and .inbounds[0].tag == "xd-reality-vision-8443" and .inbounds[0].port == 8443' "$DEPLOY_DIR/config-after.json"
        check "$label A route tag follows renamed inbound" _config_jq -e '([.routing.rules[] | select(.inboundTag == ["xd-reality-vision-8443"])] | length == 1) and ([.routing.rules[] | select(.inboundTag == ["xd-reality-vision-443"])] | length == 0)'
        check "$label no completed journal remains" test ! -e "$NODES_DIR/xd-reality-vision-443.json.porttxn"
        rc=0; _reality_port_txn xd-reality-xhttp-9443 "$NODES_DIR/xd-reality-xhttp-9443.json" 9443 10444 || rc=$?
        check "$label B remains manageable" eq "$rc" 0
        check "$label B metadata keeps tunnel identity" jq -e '.port == 10444 and .tunnel_tag == "reality-tunnel-node.00000000000000a1"' "$NODES_DIR/xd-reality-xhttp-10444.json"
        check "$label B change leaves A port intact" _config_jq -e '[.inbounds[] | select(.tag == "xd-reality-vision-8443" and .port == 8443)] | length == 1'
    reality_fixture "single-$addr_key" false "$addr_key" || exit 1
    rc=0; _reality_port_txn xd-reality-vision-443 "$NODES_DIR/xd-reality-vision-443.json" 443 8443 || rc=$?
    check "single $addr_key transaction succeeds" eq "$rc" 0
    check "single $addr_key tunnel tag unchanged" jq -e '.tunnel_tag == "reality-tunnel-node.00000000000000a1"' "$NODES_DIR/xd-reality-vision-8443.json"
    check "single $addr_key route keeps tunnel tag" _config_jq -e '.routing.rules[0].inboundTag == ["reality-tunnel-node.00000000000000a1"]'
    check "single $addr_key route follows renamed inbound" _config_jq -e '([.routing.rules[] | select(.inboundTag == ["xd-reality-vision-8443"])] | length == 1) and ([.routing.rules[] | select(.inboundTag == ["xd-reality-vision-443"])] | length == 0)'
    check "single $addr_key address/port untouched" _config_jq -e --arg key "$addr_key" '.inbounds[1] | .tag == "reality-tunnel-node.00000000000000a1" and .port == 10443 and .settings[$key] == "site.example" and .settings.rewritePort == 443'
done

# 分别在 metadata 提交后与 config 提交后中断, 使用真实 journal 写入器。
for committed in false true; do
    reality_fixture "recover-$committed" true rewriteAddress || exit 1
    orig=$(cat "$NODES_DIR/xd-reality-vision-443.json")
    next=$(jq '.tag="xd-reality-vision-8443" | .port=8443 | .name="Reality-8443"' <<< "$orig")
    _port_txn_journal_write "$NODES_DIR/xd-reality-vision-443.json" "$NODES_DIR/xd-reality-vision-8443.json" reality 443 8443 '' "$orig" "$next" || exit 1
    _atomic_write_json "$NODES_DIR/xd-reality-vision-8443.json" "$next" || exit 1
    rm "$NODES_DIR/xd-reality-vision-443.json"
    if [ "$committed" = true ]; then
        _mutate_config '(.inbounds[0].tag)="xd-reality-vision-8443" | .inbounds[0].port=8443 | .routing.rules[1].inboundTag=["xd-reality-vision-8443"]' || exit 1
        expected="$NODES_DIR/xd-reality-vision-8443.json" expected_port=8443
    else
        expected="$NODES_DIR/xd-reality-vision-443.json" expected_port=443
    fi
    rc=0; _port_txn_recover || rc=$?
    check "shared recovery committed=$committed succeeds" eq "$rc" 0
    check "shared recovery committed=$committed metadata reconciles" jq -e --argjson p "$expected_port" '.port == $p and .tunnel_tag == "reality-tunnel-node.00000000000000a1"' "$expected"
    check "shared recovery committed=$committed journal cleaned" test ! -e "$NODES_DIR/xd-reality-vision-443.json.porttxn"
    check "shared recovery committed=$committed preserves tunnel" _config_jq -e '.inbounds[1].tag == "reality-tunnel-node.00000000000000a1" and .routing.rules[0].inboundTag == ["reality-tunnel-node.00000000000000a1"] and .inbounds[2].port == 9443'
    if [ "$committed" = true ]; then
        check "shared recovery committed=$committed syncs route rename" _config_jq -e '.routing.rules[1].inboundTag == ["xd-reality-vision-8443"]'
    else
        check "shared recovery committed=$committed rolls route rename back" _config_jq -e '.routing.rules[1].inboundTag == ["xd-reality-vision-443"]'
    fi
done

# 缺 congestion 时真实 URI 构造器必须失败且不写半成品链接。
DEPLOY_DIR="$TMP/derived"
mkdir -p "$DEPLOY_DIR"
hy2_derived_fixture() {
    jq -n '{tag:"hy2-test",protocol:"hysteria2",name:"hy2-new",auth:"secret",link_addr:"edge.example",port:443,sni:"site.example",congestion:"bbr",share_link:"old-link"}' > "$DEPLOY_DIR/meta.json"
    : > "$TMP/warnings"
}
hy2_derived_fixture
_meta_update "$DEPLOY_DIR/meta.json" 'del(.congestion)' || exit 1
rc=0; _hy2_sync_derived "$DEPLOY_DIR/meta.json" || rc=$?
check 'Hy2 URI failure returns nonzero' eq "$rc" 1
check 'Hy2 URI failure preserves old link' jq -e '.share_link == "old-link"' "$DEPLOY_DIR/meta.json"
hy2_derived_fixture
_meta_update "$DEPLOY_DIR/meta.json" '.obfs_type="salamander" | .obfs_password="obfs" | .obfs_packet_size="800-1000"' || exit 1
rc=0; _hy2_sync_derived "$DEPLOY_DIR/meta.json" || rc=$?
check 'Hy2 custom Gecko unexpressible succeeds' eq "$rc" 0
check 'Hy2 custom Gecko clears old link' jq -e '.share_link == ""' "$DEPLOY_DIR/meta.json"
hy2_derived_fixture
rc=0; _hy2_sync_derived "$DEPLOY_DIR/meta.json" || rc=$?
check 'Hy2 normal derived sync succeeds' eq "$rc" 0
check 'Hy2 normal derived sync rebuilds link' jq -e '.share_link | startswith("hy2://") and contains("@edge.example:443/")' "$DEPLOY_DIR/meta.json"

hy2_pin_fixture() {
    local tag="$1"
    jq -n --arg t "$tag" '{tag:$t,protocol:"hysteria2",name:"hy2-pin",auth:"secret",link_addr:"edge.example",port:443,sni:"site.example",congestion:"bbr",self_signed:true,share_link:"old-link"}' > "$DEPLOY_DIR/meta.json"
    : > "$TMP/warnings"
    : > "$TMP/errors"
}
hy2_pin_value() {
    local pin='' i
    for i in $(seq 1 31); do pin="${pin}AB:"; done
    printf '%sAB' "$pin"
}
hy2_pin_stub() {
    mkdir -p "$TMP/pin-bin"
    cat > "$TMP/pin-bin/openssl" <<EOF
#!/bin/sh
printf 'sha256 Fingerprint=%s\n' '$1'
EOF
    chmod +x "$TMP/pin-bin/openssl"
}
hy2_pin_probe() (
    local pin link encoded old_path="$PATH"
    pin=$(hy2_pin_value)
    hy2_pin_fixture hy2-pin
    mkdir -p "$CERT_DIR/hy2-pin"
    printf cert > "$CERT_DIR/hy2-pin/cert.pem"
    hy2_pin_stub "$pin"
    PATH="$TMP/pin-bin:$old_path"
    link=$(_rebuild_hy2_link "$DEPLOY_DIR/meta.json") || return 1
    PATH="$old_path"
    encoded=$(_url_encode "$pin")
    contains "$link" "insecure=1&pinSHA256=$encoded" && lacks "$link" 'allowInsecure'
)
check 'Hy2 self-signed link pins certificate without allowInsecure' hy2_pin_probe

hy2_pin_legacy_cert_probe() (
    local pin link encoded old_path="$PATH"
    pin=$(hy2_pin_value)
    hy2_pin_fixture hy2-legacy
    printf cert > "$CERT_DIR/hy2-legacy.crt"
    hy2_pin_stub "$pin"
    PATH="$TMP/pin-bin:$old_path"
    link=$(_rebuild_hy2_link "$DEPLOY_DIR/meta.json") || return 1
    PATH="$old_path"
    encoded=$(_url_encode "$pin")
    contains "$link" "pinSHA256=$encoded"
)
check 'Hy2 self-signed link supports legacy cert layout' hy2_pin_legacy_cert_probe

hy2_pin_missing_cert_probe() (
    local rc=0
    hy2_pin_fixture hy2-pin-missing
    _hy2_sync_derived "$DEPLOY_DIR/meta.json" || rc=$?
    eq "$rc" 1 &&
        jq -e '.share_link == ""' "$DEPLOY_DIR/meta.json" &&
        grep -qF '已清空分享链接' "$TMP/warnings"
)
check 'Hy2 self-signed missing cert clears unsafe link' hy2_pin_missing_cert_probe

hy2_pin_autoinstall_probe() (
    local rc=0 out
    hy2_pin_fixture hy2-pin-autoinstall
    mkdir -p "$CERT_DIR/hy2-pin-autoinstall"
    printf cert > "$CERT_DIR/hy2-pin-autoinstall/cert.pem"
    : > "$TMP/openssl.absent"
    command() {
        if [ "${1:-}" = -v ] && [ "${2:-}" = openssl ]; then
            [ -f "$TMP/openssl.absent" ] && return 1 || return 0
        fi
        builtin command "$@"
    }
    _pkg_install() { rm -f "$TMP/openssl.absent"; }
    openssl() { printf 'sha256 Fingerprint=%s\n' "$(hy2_pin_value)"; }
    out=$(_hy2_cert_pin "$CERT_DIR/hy2-pin-autoinstall/cert.pem") || rc=$?
    eq "$rc" 0 && [ "$out" = "$(hy2_pin_value)" ] && [ ! -f "$TMP/openssl.absent" ]
)
check 'Hy2 self-signed pin auto-installs openssl before deriving' hy2_pin_autoinstall_probe

hy2_pin_no_openssl_probe() (
    local rc=0 out
    hy2_pin_fixture hy2-pin-no-openssl
    mkdir -p "$CERT_DIR/hy2-pin-no-openssl"
    printf cert > "$CERT_DIR/hy2-pin-no-openssl/cert.pem"
    command -v openssl >/dev/null 2>&1 || return 1
    # shellcheck disable=SC2123
    PATH=/nonexistent
    command -v openssl >/dev/null 2>&1 && return 1
    out=$(_hy2_cert_pin "$CERT_DIR/hy2-pin-no-openssl/cert.pem") || rc=$?
    eq "$rc" 1 && [ -z "$out" ]
)
check 'Hy2 self-signed pin fails closed without openssl' hy2_pin_no_openssl_probe

hy2_pin_bad_field_probe() (
    local rc=0
    hy2_pin_fixture hy2-pin-bad
    _meta_update "$DEPLOY_DIR/meta.json" 'del(.congestion)' || return 1
    _hy2_sync_derived "$DEPLOY_DIR/meta.json" || rc=$?
    eq "$rc" 1 &&
        jq -e '.share_link == ""' "$DEPLOY_DIR/meta.json" &&
        grep -qF '已清空原链接' "$TMP/warnings"
)
check 'Hy2 self-signed general rebuild failure clears unsafe link' hy2_pin_bad_field_probe

hy2_pin_port_probe() (
    local rc=0 newmeta
    hy2_pin_fixture hy2-pin-port
    newmeta=$(_hy2_gen_newmeta "$DEPLOY_DIR/meta.json" '' 8443) || rc=$?
    [ "$rc" -eq 0 ] && jq -e '.port == 8443 and .share_link == ""' <<< "$newmeta" >/dev/null
)
check 'Hy2 self-signed missing pin clears link during port rebuild' hy2_pin_port_probe

hy2_listen_sync_probe() (
    local tag=hy2-listen meta
    NODES_DIR="$TMP/listen-nodes"
    mkdir -p "$NODES_DIR"
    meta="$NODES_DIR/$tag.json"
    jq -n '{tag:"hy2-listen",protocol:"hysteria2",name:"hy2-listen",auth:"secret",link_addr:"old.example",port:443,sni:"site.example",congestion:"bbr",self_signed:true,share_link:"hy2://secret@old.example:443/?insecure=1&allowInsecure=1#hy2-listen"}' > "$meta"
    _node_identity() { printf same; }
    _config_jq() { printf '[{"tag":"hy2-listen","listen":"0.0.0.0"}]'; }
    _mutate_config() { return 0; }
    _hy2_sync_derived() { printf '%s' "$1" > "$TMP/sync-called"; return 0; }
    _update_listen_commit_locked "$tag" same 127.0.0.1 edge.example 'hy2://secret@old.example:443/?insecure=1&allowInsecure=1#hy2-listen' || return 1
    [ "$(cat "$TMP/sync-called")" = "$meta" ]
)
check 'Hy2 listen update rebuilds derived link' hy2_listen_sync_probe

# 用确定性的本地命令输出驱动真实 PQ 判定。
XRAY_BIN="$TMP/xray"
printf '#!/bin/bash\nexit 99\n' > "$XRAY_BIN"
chmod +x "$XRAY_BIN"
seed=$(printf '%043d' 0); seed=${seed//0/A}
verify=$(printf '%02603d' 0); verify=${verify//0/B}; verify="${verify:0:2602}A"
PING_RC=0 CHAIN_LENGTH=3501
_pq_run_bounded() {
    printf '%s\n' "$*" >> "$TMP/probes"
    case "$*" in
        *' tls ping '*) printf "X25519MLKEM768\nCertificate chain's total length: %s\n" "$CHAIN_LENGTH"; return "$PING_RC" ;;
        *' mldsa65') printf 'Verify: %s\nSeed: %s\n' "$verify" "$seed" ;;
        *) return 99 ;;
    esac
}
: > "$TMP/probes"
rc=0; _detect_reality_pq example:443 || rc=$?
check 'PQ supported output accepted' eq "$rc" 0
check 'PQ labelled seed output' eq "$PQ_SEED" "$seed"
check 'PQ labelled verify output' eq "$PQ_VERIFY" "$verify"
ping_count=0 key_count=0
while IFS= read -r command; do
    case "$command" in *' tls ping '*) ping_count=$((ping_count+1)) ;; *' mldsa65') key_count=$((key_count+1)) ;; esac
done < "$TMP/probes"
check 'PQ only one TLS ping' eq "$ping_count" 1
check 'PQ one local key command' eq "$key_count" 1

reality_pq_seed_probe() (
    local seed want_verify
    seed=$(printf '%043d' 1)
    want_verify=$(printf '%02603d' 1); want_verify=${want_verify//0/B}
    _pq_run_bounded() {
        printf '%s\n' "$*" >> "$TMP/pq-seed-probe"
        case "$*" in
            *' mldsa65 -i '*) printf 'Seed: %s\nVerify: %s\n' "$seed" "$want_verify" ;;
            *) return 99 ;;
        esac
    }
    REALITY_DERIVED_PQV=""
    _reality_pq_verify_from_seed "$seed" || return 1
    [ "$REALITY_DERIVED_PQV" = "$want_verify" ] || return 1
    grep -Fq -- "mldsa65 -i $seed" "$TMP/pq-seed-probe"
)
check 'PQ derives verify from server seed' reality_pq_seed_probe

CHAIN_LENGTH=3500
rc=0; _detect_reality_pq example:443 || rc=$?
check 'PQ chain threshold is strictly greater than 3500' eq "$rc" 1
PING_RC=124
rc=0; _detect_reality_pq example:443 || rc=$?
check 'PQ probe failure unknown not unsupported' eq "$rc" 2
# 自签证书生成 rc=2(生成器回滚不完整): 必须保留快照并把 2 上报, 不得静默降级成 1 或删掉旧证书副本。
_hy2_cert_reusable() { return 1; }
_gen_hy2_cert() { return 2; }
# 前面的用例把 DEPLOY_DIR/NODES_DIR 指向了别的 fixture 目录, 这里一并复位,
# 否则"未写节点文件"的断言会落在前一个 fixture 的目录上, 恒真。
DEPLOY_DIR="$TMP" CERT_DIR="$TMP/certs" NODES_DIR="$TMP/nodes"
mkdir -p "$NODES_DIR"
mkdir -p "$CERT_DIR/hy2-cert-rc2"
printf 'old-cert\n' > "$CERT_DIR/hy2-cert-rc2/cert.pem"
printf 'old-key\n' > "$CERT_DIR/hy2-cert-rc2/key.pem"
rm -rf "$TMP"/hy2cert.bak.*
rc=0
_commit_hy2_node_txn_locked hy2-cert-rc2 node server 443 0.0.0.0 secret sni true example.com '' '' '' '' '' '' /fixture/cert.pem /fixture/key.pem || rc=$?
check 'self-signed cert rc=2 is reported as 2' eq "$rc" 2
check 'self-signed cert rc=2 keeps a snapshot' bash -c 'compgen -G "$1/hy2cert.bak.*" >/dev/null' _ "$TMP"
check 'self-signed cert rc=2 snapshot holds the old cert' bash -c 'grep -qx "old-cert" "$1"/hy2cert.bak.*/cert.pem' _ "$TMP"
check 'self-signed cert rc=2 wrote no node file' test ! -e "$NODES_DIR/hy2-cert-rc2.json"

# B5/B6/B7/B14: hop 回滚聚合、锁内名称复核、Reality 端口输出、常量站点。
hop_retarget_probe() {
    local log="$TMP/hop-retarget.log" rc=0 body
    _hy2_remove_hop_rules() { printf 'OLD_REMOVE %s\n' "$*" >> "$log"; [ "${SCEN_REMOVE_FAIL:-0}" = 1 ] && return 1; return 0; }
    _hy2_add_hop_rules() { printf 'ADD %s\n' "$*" >> "$log"; if [ "$1" = 10001 ]; then [ "${SCEN_ADD_FAIL:-0}" = 1 ] && return 1; printf 'created-a created-b'; fi; return 0; }
    _hy2_persist_iptables() { printf 'PERSIST\n' >> "$log"; [ "${SCEN_PERSIST_FAIL:-0}" = 1 ] && return 1; return 0; }
    _hy2_remove_created_hop_rules() { printf 'CLEAN %s\n' "$*" >> "$log"; return 0; }
    SCEN_REMOVE_FAIL=0 SCEN_ADD_FAIL=0 SCEN_PERSIST_FAIL=0
    : > "$log"
    _hy2_hop_retarget 10000 10001 20000:20100 || rc=$?
    [ "$rc" -eq 0 ] || return 1
    body=$(cat "$log")
    [[ "$body" == *"ADD 10001 20000:20100"* ]] || return 1
    [[ "$body" == *"PERSIST"* ]] || return 1
    rc=0; : > "$log"; : > "$TMP/errors"
    SCEN_ADD_FAIL=1
    _hy2_hop_retarget 10000 10001 20000:20100 || rc=$?
    [ "$rc" -eq 1 ] || return 1
    body=$(cat "$log")
    [[ "$body" == *"CLEAN 10001"* ]] || return 1
    [[ "$body" == *"ADD 10000 20000:20100"* ]] || return 1
    [[ "$(cat "$TMP/errors")" == *"新端口跳跃规则添加失败"* ]] || return 1
    SCEN_ADD_FAIL=0
    rc=0; : > "$log"; : > "$TMP/errors"
    SCEN_PERSIST_FAIL=1
    _hy2_hop_retarget 10000 10001 20000:20100 || rc=$?
    [ "$rc" -eq 2 ] || return 1
    [[ "$(cat "$log")" == *"CLEAN 10001 created-a created-b"* ]] || return 1
    [[ "$(cat "$TMP/errors")" == *"端口回滚不完整"* ]] || return 1
    SCEN_PERSIST_FAIL=0
    rc=0; : > "$log"; : > "$TMP/errors"
    SCEN_REMOVE_FAIL=1
    _hy2_hop_retarget 10000 10001 20000:20100 || rc=$?
    [ "$rc" -eq 1 ] || return 1
    [[ "$(cat "$log")" == *"ADD 10000 20000:20100"* ]] || return 1
    [[ "$(cat "$TMP/errors")" != *"旧端口规则恢复失败"* ]] || return 1
    rc=0; : > "$log"; : > "$TMP/errors"
    SCEN_PERSIST_FAIL=1
    _hy2_hop_retarget 10000 10001 20000:20100 || rc=$?
    [ "$rc" -eq 2 ] || return 1
    [[ "$(cat "$TMP/errors")" == *"旧端口规则恢复失败"* ]] || return 1
    SCEN_REMOVE_FAIL=0
    SCEN_PERSIST_FAIL=0
    return 0
}
check 'hop retarget rollback: clean failure returns 1, incomplete returns 2' hop_retarget_probe

hop_port_journal_probe() (
    local d="$TMP/hop-port-journal" meta ranges rc=0
    mkdir -p "$d/nodes" || return 1
    NODES_DIR="$d/nodes"
    meta="$NODES_DIR/hy2.json"
    jq -n '{tag:"hy2",protocol:"hysteria2",port:10000,name:"n",hop_ranges:"20000:20100",auth:"pw"}' > "$meta" || return 1
    _txn_allow_config_write() { return 0; }
    _config_jq() { return 0; }
    _hy2_gen_newmeta() { jq -c --argjson p "$3" '.port=$p' "$1"; }
    ranges=$(_read_hop_ranges "$meta") || return 1
    _hy2_hop_retarget() { return 1; }
    _hy2_port_txn_locked hy2 "$meta" 10000 10001 $ranges >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || return 1
    [ ! -e "${meta}.porttxn" ] || return 1
    _hy2_hop_retarget() { return 2; }
    rc=0
    _hy2_port_txn_locked hy2 "$meta" 10000 10001 $ranges >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] && [ -f "${meta}.porttxn" ]
)
check 'hop port journal is removed only after a clean rollback' hop_port_journal_probe

# 走真实配置写入和端口恢复，只替换服务、防火墙及指定故障点。
hop_config_failure_probe() (
    local mode="$1" d="$TMP/hop-config-$1" meta rc=0 target=444
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" BACKUP_DIR="$d/backup" STATE_DIR="$d/state"
    mkdir -p "$NODES_DIR" "$CONFIG_DIR" "$BACKUP_DIR" "$STATE_DIR"
    meta="$NODES_DIR/h.json"
    echo '{"tag":"h","port":443,"protocol":"hysteria2","hop_ranges":"20000-20100"}' > "$meta"
    echo '{"inbounds":[{"tag":"h","port":443,"protocol":"hysteria"}]}' > "$CONFIG_DIR/in.json"
    eval "$actual_config_jq"
    _with_config_lock() { "$@"; }
    _with_core_lock() { "$@"; }
    _txn_allow_config_write() { :; }
    _hy2_gen_newmeta() { jq --argjson p "$3" '.port=$p' "$1"; }
    _hy2_hop_available() { :; }
    _hy2_hop_retarget() { echo "$2" > "$d/dnat"; }
    _hy2_hop_reverse() { [ "$mode" != offline ] && [ "$*" = "remove 444 20000:20100" ] && echo "$2" > "$d/dnat"; }
    _backup_config() { _config_merged > "$d/before"; }
    _restart_xray_verified() { [ "$mode" = unlink ]; }
    _restore_config() { [ "$mode" = restart ] && _config_write_merged "$(cat "$d/before")"; }
    rm() {
        if [ "$mode" = unlink ] && [ "${!#}" = "$meta.porttxn" ]; then return 1; fi
        command rm "$@"
    }
    _hy2_port_txn h "$meta" 443 444 20000:20100 || rc=$?
    [ -f "$meta.porttxn" ] && [ "$(cat "$d/dnat")" = 444 ] && jq -e '.port==444' "$meta" >/dev/null || return 1
    if [ "$mode" = unlink ]; then
        [ "$rc" = 3 ] || return 1
        _port_txn_recover && return 1
        mode=retry
    else
        [ "$rc" = 2 ] || return 1
        if [ "$mode" = restart ]; then target=443; fi
    fi
    _config_jq -e --argjson p "$target" '.inbounds[0].port==$p' >/dev/null || return 1
    : > "$d/dnat"
    if [ "$target" = 444 ]; then
        mode=offline
        _port_txn_recover && return 1
        [ -f "$meta.porttxn" ] || return 1
        mode=retry
    fi
    _port_txn_recover || return 1
    [ ! -e "$meta.porttxn" ] && [ "$(cat "$d/dnat")" = "$target" ] &&
        jq -e --argjson p "$target" '.port==$p' "$meta" >/dev/null
)
for failure in restore restart unlink; do
    check "Hy2 端口事务保留日志并按配置恢复: $failure" hop_config_failure_probe "$failure"
done

modify_port_hop_warning_probe() (
    local d="$TMP/hop-warn"
    mkdir -p "$d"
    _read_hop_ranges_raw() { printf '20000:20100\n'; }
    _hy2_gen_newmeta() { printf '%s\n' '{}'; }
    _warn() { printf '%s\n' "$*" >> "$d/warn"; }
    : > "$d/warn"
    _hy2_port_txn() { return 2; }
    _modify_port_hop t "$d/m" 10000 10001 20000:20100 >/dev/null 2>&1 && return 1
    grep -q '保持一致' "$d/warn" && return 1
    grep -q '回滚不完整' "$d/warn" || return 1
    : > "$d/warn"
    _hy2_port_txn() { return 1; }
    _modify_port_hop t "$d/m" 10000 10001 20000:20100 >/dev/null 2>&1 && return 1
    grep -q '未开始或已回滚' "$d/warn"
)
check 'hop port warning claims consistency only after a clean rollback' modify_port_hop_warning_probe

name_guard_probe() {
    local saved ok=0 rc=0
    saved=$(declare -f _ensure_unique_name)
    _ensure_unique_name() { [ "$1" = occupied ] && return 1; return 0; }
    _node_meta_name_guard '{"name":"alpha"}' || ok=1
    _node_meta_name_guard '{"name":"occupied"}' || rc=$?
    [ "$rc" -eq 1 ] || ok=1
    _node_meta_name_guard '{}' || ok=1
    eval "$saved"
    return "$ok"
}
check 'name guard: free name passes, occupied rejected, empty skipped' name_guard_probe

reality_ports_probe() {
    _input_port() { [ "${SCEN_PORT_FAIL:-0}" = 1 ] && return 1; printf '%s' "${SCEN_PORT:-10000}"; }
    _gen_free_tunnel_port() { printf '%s' "${SCEN_TUNNEL:-4443}"; }
    SCEN_PORT_FAIL=0 SCEN_PORT=10000 SCEN_TUNNEL=4443
    _prompt_reality_ports direct example.com || return 1
    [ "$REALITY_PORT" = 10000 ] || return 1
    [ -z "$REALITY_TUNNEL_PORT" ] || return 1
    _prompt_reality_ports tunnel example.com || return 1
    [ "$REALITY_PORT" = 10000 ] || return 1
    [ "$REALITY_TUNNEL_PORT" = 4443 ] || return 1
    local rc=0
    SCEN_PORT_FAIL=1
    _prompt_reality_ports direct example.com || rc=$?
    [ "$rc" -eq 1 ] || return 1
    SCEN_PORT_FAIL=0
    return 0
}
check 'reality ports helper: direct skips tunnel, tunnel allocates, cancel returns 1' reality_ports_probe

consts_probe() {
    [ "$XD_HY2_DEFAULT_SNI" = build.nvidia.com ] || return 1
    local meta="$TMP/nodes/consts-probe.json" link hopdel ind
    printf '%s' '{"auth":"pw","link_addr":"1.2.3.4","port":443,"congestion":"bbr","name":"n1"}' > "$meta"
    link=$(_rebuild_hy2_link "$meta") || return 1
    [[ "$link" == *"sni=build.nvidia.com"* ]] || return 1
    printf '%s' '{"auth":"pw","link_addr":"1.2.3.4","port":443,"congestion":"bbr","name":"n1","sni":"custom.example"}' > "$meta"
    link=$(_rebuild_hy2_link "$meta") || return 1
    [[ "$link" == *"sni=custom.example"* ]] || return 1
    hopdel=$(jq "$XD_HOP_JQ_DEL_FIELDS" <<< '{"port":123,"hop_ranges":"1-2","other":"x"}') || return 1
    [ "$(jq -c . <<< "$hopdel")" = '{"port":123,"other":"x"}' ] || return 1
    ind=$(jq "$XD_NODE_JQ_DEL_INBOUND" --arg t b <<< '{"inbounds":[{"tag":"a"},{"tag":"b"},"scalar",{"no":"tag"}]}') || return 1
    [ "$(jq -c . <<< "$ind")" = '{"inbounds":[{"tag":"a"},"scalar",{"no":"tag"}]}' ] || return 1
    return 0
}
check 'literal constants: sni default, hop field removal, inbound tag removal' consts_probe

# 运行时干净但持久化文件残留 hop(旧安装/手工测试遗留): metadata 为空时清理循环不会调用持久化,
# 只有删掉 hop 条目才能收敛; 用户自有规则不得被 runtime 整表覆盖。
hop_persist_stale_probe() (
    local bin="$TMP/hopbin" failbin="$TMP/hopbin-fail" ipt="$TMP/hop-ipt" clean="$TMP/hop-nodes" rc=0 realmv state
    mkdir -p "$bin" "$failbin" "$ipt" "$clean" "$TMP/hop-initd" "$TMP/hop-conf" || return 1
    printf '#!/bin/sh\ncase "$*" in *"-S PREROUTING"*) printf -- "-P PREROUTING ACCEPT\\n" ;; esac\nexit 0\n' > "$bin/iptables" || return 1
    cp "$bin/iptables" "$bin/ip6tables" || return 1
    # 阴性对照让 v4 替换成功后 v6 失败, 验证已清理的 v4 也会按快照回滚。
    realmv=$(command -v mv) || return 1
    state="$TMP/hop-mv-count"
    cp "$bin/iptables" "$failbin/iptables" || return 1
    cp "$bin/ip6tables" "$failbin/ip6tables" || return 1
    printf '#!/bin/sh\nn=$(cat "%s" 2>/dev/null || echo 0)\nn=$((n+1))\nprintf "%%s\\n" "$n" > "%s"\n[ "$n" -ge 2 ] && exit 1\nexec "%s" "$@"\n' \
        "$state" "$state" "$realmv" > "$failbin/mv" || return 1
    chmod +x "$bin"/* "$failbin"/* || return 1
    user4='-A PREROUTING -p tcp -m tcp --dport 8443 -j ACCEPT'
    user6='-A PREROUTING -p tcp -m tcp --dport 8443 -j ACCEPT'
    stale='-A PREROUTING -p udp -m udp --dport 44300:44310 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443'
    printf '%s\n%s\n' "$user4" "$stale" > "$ipt/rules.v4" || return 1
    printf '%s\n%s\n' "$user6" "$stale" > "$ipt/rules.v6" || return 1
    # shellcheck disable=SC2030,SC2031  # 探针整体在子 shell 内运行, 不跨用例
    NODES_DIR="$clean" HY2_IPTABLES_DIR="$ipt" HY2_INITD_DIR="$TMP/hop-initd" HY2_CONF_DIR="$TMP/hop-conf"
    # 本套件不加载平台模块; 目标平台是 Debian, 按 debian 分支验证 v4+v6 两面都只删 hop 条目。
    _detect_os_family() { printf 'debian\n'; }
    eval "$actual_persist_iptables"
    # shellcheck disable=SC2030,SC2031
    export PATH="$bin:$PATH"
    _hy2_cleanup_all_hops || rc=$?
    [ "$rc" -eq 0 ] || return 1
    grep -q "xray-deploy-hy2-hop" "$ipt/rules.v4" && return 1
    grep -q "xray-deploy-hy2-hop" "$ipt/rules.v6" && return 1
    grep -qxF -e "$user4" "$ipt/rules.v4" || return 1
    grep -qxF -e "$user6" "$ipt/rules.v6" || return 1
    # 删除失败时不得放行: 残留仍在, 必须继续 fail-closed, 用户规则保持原样
    printf '%s\n%s\n' "$user4" "$stale" > "$ipt/rules.v4" || return 1
    printf '%s\n%s\n' "$user6" "$stale" > "$ipt/rules.v6" || return 1
    rm -f "$state"
    # shellcheck disable=SC2031
    PATH="$failbin:$PATH"
    rc=0
    _hy2_cleanup_all_hops || rc=$?
    [ "$rc" -eq 1 ] || return 1
    [ "$(cat "$state" 2>/dev/null || echo 0)" -eq 2 ] || return 1
    grep -q "xray-deploy-hy2-hop" "$ipt/rules.v4" || return 1
    grep -q "xray-deploy-hy2-hop" "$ipt/rules.v6" || return 1
    grep -qxF -e "$user4" "$ipt/rules.v4" || return 1
    grep -qxF -e "$user6" "$ipt/rules.v6" || return 1
    return 0
)
check 'hop cleanup: stale persist file removes hop lines only, write failure stays fail-closed' hop_persist_stale_probe

# runtime 仍含活跃 hop 规则: 必须阻塞卸载并保留现场, 不能被持久化重写掩盖。
hop_runtime_dirty_probe() (
    local bin="$TMP/hopdirty-bin" ipt="$TMP/hopdirty-ipt" clean="$TMP/hopdirty-nodes" rc=0
    mkdir -p "$bin" "$ipt" "$clean" "$TMP/hopdirty-initd" "$TMP/hopdirty-conf" || return 1
    printf '#!/bin/sh\ncase "$*" in *"-S PREROUTING"*) printf -- "-A PREROUTING -p udp -m udp --dport 44300:44310 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443\\n" ;; esac\nexit 0\n' > "$bin/iptables" || return 1
    printf '#!/bin/sh\ncase "$*" in *"-S PREROUTING"*) printf -- "-P PREROUTING ACCEPT\\n" ;; esac\nexit 0\n' > "$bin/ip6tables" || return 1
    printf '#!/bin/sh\nprintf "*filter\\nCOMMIT\\n"\nexit 0\n' > "$bin/iptables-save" || return 1
    cp "$bin/iptables-save" "$bin/ip6tables-save" || return 1
    chmod +x "$bin"/* || return 1
    printf -- '-A PREROUTING -p udp -m udp --dport 44300:44310 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443\n' > "$ipt/rules.v4" || return 1
    # shellcheck disable=SC2030,SC2031  # 探针整体在子 shell 内运行, 不跨用例
    NODES_DIR="$clean" HY2_IPTABLES_DIR="$ipt" HY2_INITD_DIR="$TMP/hopdirty-initd" HY2_CONF_DIR="$TMP/hopdirty-conf"
    _detect_os_family() { printf 'debian\n'; }
    eval "$actual_persist_iptables"
    # shellcheck disable=SC2030,SC2031
    export PATH="$bin:$PATH"
    _hy2_cleanup_all_hops || rc=$?
    [ "$rc" -eq 1 ] || return 1
    # runtime 脏时不得重写持久化: 文件仍保留 marker 证明未拿脏 runtime 去覆盖
    grep -q "xray-deploy-hy2-hop" "$ipt/rules.v4" || return 1
    return 0
)
check 'hop cleanup: live hop rule in runtime still blocks and keeps persist untouched' hop_runtime_dirty_probe

# 无 iptables 的 nft 主机: 跳跃规则判定必须实测 nft 规则集, 不能凭"检测到 nft"直接判 UNKNOWN。
# shellcheck disable=SC2031  # 上一用例在子 shell 内改过 NODES_DIR/PATH(有意隔离)
nft_saved_path="$PATH" nft_saved_nodes="$NODES_DIR"
nft_bin="$TMP/nftbin"
mkdir -p "$nft_bin" "$TMP/nft-ipt" "$TMP/nft-initd" "$TMP/nft-conf" "$TMP/nft-nodes" "$TMP/nft-proc" || exit 1
cat > "$nft_bin/nft" <<'EOF'
#!/bin/sh
printf '%s\n' "$NFT_OUT"
exit "${NFT_RC:-0}"
EOF
chmod +x "$nft_bin/nft" || exit 1
# 桩只替换目标动作: 假 nft 进 PATH 首位, iptables/ip6tables 仍不可见; 持久化路径指向空临时目录。
PATH="$nft_bin:$PATH"
NFT_OUT='' NFT_RC=0
export NFT_OUT NFT_RC
HY2_IPTABLES_DIR="$TMP/nft-ipt" HY2_INITD_DIR="$TMP/nft-initd" HY2_CONF_DIR="$TMP/nft-conf"
# x_tables 注册表也隔离: 空 IPv4 注册表 + 无 IPv6 注册表, 不再依赖真实 /proc。
: > "$TMP/nft-proc/ip_tables_names"
HY2_PROC_NET="$TMP/nft-proc"
NODES_DIR="$TMP/nft-nodes"

nft_fixture_env() {
    ! command -v iptables >/dev/null 2>&1 && ! command -v ip6tables >/dev/null 2>&1 \
        && command -v nft >/dev/null 2>&1
}
check 'nft fixture: iptables hidden, nft resolved from PATH' nft_fixture_env

nft_empty_probe() {
    local rc=0
    NFT_OUT='' NFT_RC=0
    _hy2_no_hop_rules_at_all || rc=$?
    eq "$rc" 0
}
check 'nft-only: empty ruleset proves no hop rules' nft_empty_probe

nft_unrelated_probe() {
    local rc=0
    NFT_OUT='table inet filter { chain input { type filter hook input priority 0; accept } }' NFT_RC=0
    _hy2_no_hop_rules_at_all || rc=$?
    eq "$rc" 0
}
check 'nft-only: unrelated nft rules do not block proof' nft_unrelated_probe

nft_tag_probe() {
    local rc=0
    NFT_OUT='table ip nat { chain PREROUTING { counter comment "xray-deploy-hy2-hop" } }' NFT_RC=0
    _hy2_no_hop_rules_at_all || rc=$?
    eq "$rc" 1
}
check 'nft-only: residual hop tag stays unproven' nft_tag_probe

nft_query_fail_probe() {
    local rc=0
    : > "$TMP/warnings"
    NFT_OUT='' NFT_RC=1
    _hy2_no_hop_rules_at_all || rc=$?
    eq "$rc" 1 && grep -qF 'nft list ruleset 查询失败' "$TMP/warnings"
}
check 'nft-only: failed nft query is fail-closed and names nft' nft_query_fail_probe

nft_cleanup_plain_probe() {
    local rc=0
    printf '%s' '{"protocol":"hysteria2","port":443}' > "$NODES_DIR/plain.json"
    NFT_OUT='' NFT_RC=0
    _hy2_cleanup_all_hops || rc=$?
    eq "$rc" 0
}
check 'nft-only cleanup: no hop metadata and clean nft succeeds' nft_cleanup_plain_probe

nft_cleanup_meta_probe() {
    local rc=0
    : > "$TMP/warnings"
    printf '%s' '{"protocol":"hysteria2","port":443,"hop_ranges":"10000-10010"}' > "$NODES_DIR/hop.json"
    NFT_OUT='' NFT_RC=0
    _hy2_cleanup_all_hops || rc=$?
    eq "$rc" 0 && grep -qF '按无残留继续清理' "$TMP/warnings"
}
check 'nft-only cleanup: hop metadata continues when nft proves clean' nft_cleanup_meta_probe

nft_cleanup_residual_probe() {
    local rc=0
    : > "$TMP/errors"
    printf '%s' '{"protocol":"hysteria2","port":443,"hop_ranges":"10000-10010"}' > "$NODES_DIR/hop.json"
    NFT_OUT='table ip nat { chain PREROUTING { counter comment "xray-deploy-hy2-hop" } }' NFT_RC=0
    _hy2_cleanup_all_hops || rc=$?
    eq "$rc" 1 && grep -qF '已保留节点数据' "$TMP/errors"
}
check 'nft-only cleanup: residual hop rule keeps hop metadata undeleted' nft_cleanup_residual_probe

# legacy ip6tables 规则不进 nf_tables: nft 干净后仍须看 IPv6 x_tables 注册表, 注册 nat 即无从证明。
nft_legacy_v6_probe() {
    local rc=0
    : > "$TMP/warnings"
    printf 'filter\nnat\n' > "$TMP/nft-proc/ip6_tables_names"
    NFT_OUT='' NFT_RC=0
    _hy2_no_hop_rules_at_all || rc=$?
    rm -f "$TMP/nft-proc/ip6_tables_names"
    # 助手默认路径须与 /proc/net 逐字一致: IPv4 是 ip_tables_names(无 "4")。
    ( unset HY2_PROC_NET
      [ "$(_hy2_xt_names_path 4)" = /proc/net/ip_tables_names ] &&
      [ "$(_hy2_xt_names_path 6)" = /proc/net/ip6_tables_names ] ) || return 1
    eq "$rc" 1 && grep -qF 'IPv6' "$TMP/warnings"
}
check 'nft-only: legacy IPv6 nat registry without ip6tables stays unproven' nft_legacy_v6_probe

nft_legacy_v6_filter_probe() {
    local rc=0
    printf 'filter\n' > "$TMP/nft-proc/ip6_tables_names"
    NFT_OUT='' NFT_RC=0
    _hy2_no_hop_rules_at_all || rc=$?
    rm -f "$TMP/nft-proc/ip6_tables_names"
    eq "$rc" 0
}
check 'nft-only: legacy IPv6 registry without nat does not block proof' nft_legacy_v6_filter_probe

nft_legacy_v6_unreadable_probe() {
    local rc=0
    mkdir -p "$TMP/nft-proc/ip6_tables_names" || return 1
    NFT_OUT='' NFT_RC=0
    _hy2_no_hop_rules_at_all || rc=$?
    rmdir "$TMP/nft-proc/ip6_tables_names"
    eq "$rc" 1
}
check 'nft-only: unreadable IPv6 x_tables registry is fail-closed' nft_legacy_v6_unreadable_probe

# ip6tables 可用但查询失败: 必须 fail-closed 并点名 ip6tables, 不能静默当成无残留。
nft_legacy_v6_query_fail_probe() {
    local rc=0 saved_path="$PATH"
    : > "$TMP/warnings"
    printf 'nat\n' > "$TMP/nft-proc/ip6_tables_names"
    mkdir -p "$TMP/ip6bin" || return 1
    printf '#!/bin/sh\nexit 1\n' > "$TMP/ip6bin/ip6tables" || return 1
    chmod +x "$TMP/ip6bin/ip6tables" || return 1
    NFT_OUT='' NFT_RC=0
    PATH="$TMP/ip6bin:$PATH"
    _hy2_no_hop_rules_at_all || rc=$?
    PATH="$saved_path"
    rm -f "$TMP/nft-proc/ip6_tables_names"
    eq "$rc" 1 && grep -qF 'ip6tables 查询失败' "$TMP/warnings"
}
check 'nft-only: failed ip6tables query is fail-closed and names ip6tables' nft_legacy_v6_query_fail_probe

nft_cleanup_legacy_v6_probe() {
    local rc=0
    : > "$TMP/errors"
    printf 'nat\n' > "$TMP/nft-proc/ip6_tables_names"
    printf '%s' '{"protocol":"hysteria2","port":443,"hop_ranges":"10000-10010"}' > "$NODES_DIR/hop.json"
    NFT_OUT='' NFT_RC=0
    _hy2_cleanup_all_hops || rc=$?
    rm -f "$TMP/nft-proc/ip6_tables_names"
    eq "$rc" 1 && grep -qF '已保留节点数据' "$TMP/errors"
}
check 'nft-only cleanup: legacy IPv6 nat registry keeps hop metadata undeleted' nft_cleanup_legacy_v6_probe

PATH="$nft_saved_path"
NODES_DIR="$nft_saved_nodes"
unset HY2_IPTABLES_DIR HY2_INITD_DIR HY2_CONF_DIR HY2_PROC_NET

# SOCKS: 协议清单可选中; 模板默认 password 认证/监听 127.0.0.1/UDP 开启。
socks_protocol_probe() (
    local entry="" found=""
    for entry in "${PROTOCOLS[@]}"; do
        case "$entry" in socks\|*) found="$entry" ;; esac
    done
    [ -n "$found" ] || return 1
    eq "${found%%|*}" socks
)
check 'SOCKS is listed in protocol menu' socks_protocol_probe

socks_template_probe() (
    local inbound
    R_LISTEN="127.0.0.1" R_PORT=10808 R_TAG="xd-socks-10808" \
        R_USERNAME="xduser" R_PASSWORD="p@ss:word" R_UDP=true R_IP_BLOCK=',
        "ip": "127.0.0.1"'
    inbound=$(_render_template "$(_tpl_path socks)") || return 1
    jq -e '.protocol == "socks"
        and .listen == "127.0.0.1"
        and .port == 10808
        and .settings.auth == "password"
        and .settings.users == [{"user":"xduser","pass":"p@ss:word"}]
        and .settings.udp == true
        and .settings.ip == "127.0.0.1"' <<< "$inbound" >/dev/null
)
check 'SOCKS template enables udp with loopback ip by default' socks_template_probe

socks_template_udp_probe() (
    local inbound
    R_LISTEN="127.0.0.1" R_PORT=10809 R_TAG="xd-socks-10809" \
        R_USERNAME="xduser" R_PASSWORD="secret" R_UDP=true R_IP_BLOCK=',
        "ip": "203.0.113.10"'
    inbound=$(_render_template "$(_tpl_path socks)") || return 1
    jq -e '.settings.udp == true and .settings.ip == "203.0.113.10"' <<< "$inbound" >/dev/null
)
check 'SOCKS template keeps an explicit udp ip when supplied' socks_template_udp_probe

# 默认监听 127.0.0.1 时 UDP 开启且回连地址固定 127.0.0.1, 不再询问。
socks_udp_ip_probe() (
    local dir="$TMP/socks-nodes"
    NODES_DIR="$dir/nodes"
    rm -rf "$dir"; mkdir -p "$NODES_DIR"
    _get_public_ip() { printf '198.51.100.20'; }
    _input_port() { printf '20808'; }
    _node_name_prompt() { name="SOCKS-20808"; }
    _commit_node_txn_locked() { printf '%s' "$2" > "$TMP/socks-inbound.json"; printf '%s' "$3" > "$TMP/socks-meta.json"; }
    printf '\n\n\n' | _add_socks >/dev/null 2>&1 || return 1
    jq -e '.port == 20808 and .settings.udp == true and .settings.ip == "127.0.0.1"' "$TMP/socks-inbound.json" >/dev/null || return 1
    jq -e '.udp == true and .udp_ip == "127.0.0.1" and .link_addr == "127.0.0.1"' "$TMP/socks-meta.json" >/dev/null
)
check 'SOCKS creation defaults UDP on for loopback' socks_udp_ip_probe

socks_public_listen_disables_udp_probe() (
    local dir="$TMP/socks-public-nodes"
    NODES_DIR="$dir/nodes"
    rm -rf "$dir"; mkdir -p "$NODES_DIR"
    jq -n '{tag:"socks-public",protocol:"socks",name:"socks-public",port:1080,
        listen:"127.0.0.1",link_addr:"127.0.0.1",username:"u",password:"p",
        udp:true,udp_ip:"127.0.0.1",share_link:"socks5://u:p@127.0.0.1:1080#socks-public"}' > "$NODES_DIR/socks-public.json"
    _node_identity() { printf same; }
    _config_jq() { printf '[{"tag":"socks-public","listen":"127.0.0.1","settings":{"auth":"password","udp":true,"ip":"127.0.0.1"}}]'; }
    _mutate_config() {
        local filter="${!#}" args=("${@:1:$#-1}")
        jq -n --argjson cfg '[{"tag":"socks-public","listen":"127.0.0.1","settings":{"auth":"password","udp":true,"ip":"127.0.0.1"}}]' \
            '{inbounds:$cfg}' | jq "${args[@]}" "$filter" > "$TMP/socks-public-config" || return 1
    }
    _rewrite_link_addr() { printf '%s' "$2"; }
    _press_any_key() { :; }
    _get_public_ip() { printf '203.0.113.5'; }
    printf '203.0.113.5\n\n' | _update_listen socks-public >/dev/null 2>&1 || return 1
    jq -e '.inbounds[0].listen == "203.0.113.5" and .inbounds[0].settings.udp == false
        and (.inbounds[0].settings | has("ip") | not)' "$TMP/socks-public-config" >/dev/null
)
check 'SOCKS public listen disables UDP' socks_public_listen_disables_udp_probe

# 内网监听更新时自动启用 UDP 且 ip 固定 127.0.0.1。
socks_lan_listen_enables_udp_probe() (
    local tag=socks-loopback dir="$TMP/socks-loopback"
    NODES_DIR="$dir/nodes"
    rm -rf "$dir"; mkdir -p "$NODES_DIR"
    jq -n '{tag:"socks-loopback",protocol:"socks",name:"socks-loopback",port:1080,
        listen:"::",link_addr:"edge.example",username:"u",password:"p",
        udp:false,share_link:"socks5://u:p@edge.example:1080#socks-loopback"}' > "$NODES_DIR/$tag.json"
    _node_identity() { printf same; }
    _config_jq() { printf '[{"tag":"socks-loopback","listen":"::","settings":{"auth":"password","udp":false}}]'; }
    _mutate_config() {
        local filter="${!#}" args=("${@:1:$#-1}")
        jq -n --argjson cfg '[{"tag":"socks-loopback","listen":"::","settings":{"auth":"password","udp":false}}]' \
            '{inbounds:$cfg}' | jq "${args[@]}" "$filter" > "$TMP/socks-loopback-config" || return 1
    }
    _rewrite_link_addr() { printf '%s' "$2"; }
    _press_any_key() { :; }
    printf '192.168.1.10\n192.168.1.10\n' | _update_listen "$tag" >/dev/null 2>&1 || return 1
    jq -e '.inbounds[0].listen == "192.168.1.10" and .inbounds[0].settings.udp == true and .inbounds[0].settings.ip == "127.0.0.1"' "$TMP/socks-loopback-config" >/dev/null
)
check 'SOCKS LAN listen enables UDP with loopback ip' socks_lan_listen_enables_udp_probe

# metadata 写失败时 config 的 listen、udp 与 settings.ip 必须一起回滚。
socks_listen_rollback_probe() (
    local tag=socks-rollback meta dir="$TMP/socks-rollback" calls=0
    NODES_DIR="$dir/nodes" CONFIG_DIR="$dir/confs" STATE_DIR="$dir/state" BACKUP_DIR="$dir/backup"
    rm -rf "$dir"; mkdir -p "$NODES_DIR" "$CONFIG_DIR" "$STATE_DIR" "$BACKUP_DIR"
    meta="$NODES_DIR/$tag.json"
    jq -n '{tag:"socks-rollback",protocol:"socks",name:"socks-rollback",port:1080,
        listen:"127.0.0.1",link_addr:"127.0.0.1",username:"u",password:"p",
        udp:true,udp_ip:"127.0.0.1",share_link:"socks5://u:p@127.0.0.1:1080#socks-rollback"}' > "$meta"
    _node_identity() { printf same; }
    _config_jq() { case "$*" in *inbounds*) printf '[{"tag":"socks-rollback","listen":"127.0.0.1","settings":{"auth":"password","udp":true,"ip":"127.0.0.1"}}]' ;; *) printf 'null' ;; esac; }
    _mutate_config() {
        calls=$((calls+1))
        local filter="${!#}"
        local args=("${@:1:$#-1}")
        if [ "$calls" -eq 1 ]; then
            local cfg='[{"tag":"socks-rollback","listen":"127.0.0.1","settings":{"auth":"password","udp":true,"ip":"127.0.0.1"}}]'
            jq -n --argjson cfg "$cfg" '{inbounds:$cfg}' | jq "${args[@]}" "$filter" > "$TMP/socks-rollback-main" || return 1
        elif [ "$calls" -eq 2 ]; then
            jq -n --argjson cfg '[{"tag":"socks-rollback","listen":"127.0.0.1","settings":{"auth":"password","udp":true,"ip":"127.0.0.1"}}]' \
                '{inbounds:$cfg}' | jq "${args[@]}" "$filter" > "$TMP/socks-rollback-config" || return 1
        fi
        return 0
    }
    _meta_update() { return 1; }
    _update_listen_commit_locked "$tag" same :: edge.example '' >/dev/null 2>&1 && return 1
    jq -e '.inbounds[0].listen == "::" and .inbounds[0].settings.udp == false
        and (.inbounds[0].settings | has("ip") | not)' "$TMP/socks-rollback-main" >/dev/null || return 1
    jq -e '.inbounds[0].listen == "127.0.0.1" and .inbounds[0].settings.udp == true
        and .inbounds[0].settings.ip == "127.0.0.1"' "$TMP/socks-rollback-config" >/dev/null || return 1
    jq -e '.listen == "127.0.0.1" and .udp == true and .udp_ip == "127.0.0.1"' "$meta" >/dev/null
)
check 'SOCKS metadata failure rolls back listen and UDP policy' socks_listen_rollback_probe

# 非 SOCKS 节点没有 settings.udp/ip, 回滚仍须把合法的 JSON 默认值交给 jq。
non_socks_listen_rollback_probe() (
    local tag=vless-rollback meta dir="$TMP/vless-rollback" calls=0
    NODES_DIR="$dir/nodes" CONFIG_DIR="$dir/confs" STATE_DIR="$dir/state" BACKUP_DIR="$dir/backup"
    rm -rf "$dir"; mkdir -p "$NODES_DIR" "$CONFIG_DIR" "$STATE_DIR" "$BACKUP_DIR"
    meta="$NODES_DIR/$tag.json"
    jq -n '{tag:"vless-rollback",protocol:"vless",name:"vless-rollback",port:443,
        listen:"127.0.0.1",link_addr:"edge.example",
        share_link:"vless://id@edge.example:443#vless-rollback"}' > "$meta"
    _node_identity() { printf same; }
    _config_jq() { case "$*" in *inbounds*) printf '[{"tag":"vless-rollback","protocol":"vless","listen":"127.0.0.1"}]' ;; *) printf 'null' ;; esac; }
    _mutate_config() {
        calls=$((calls+1))
        local filter="${!#}"
        local args=("${@:1:$#-1}")
        if [ "$calls" -eq 1 ]; then
            jq -n --argjson cfg '[{"tag":"vless-rollback","protocol":"vless","listen":"127.0.0.1"}]' \
                '{inbounds:$cfg}' | jq "${args[@]}" "$filter" > "$TMP/vless-rollback-main" || return 1
        elif [ "$calls" -eq 2 ]; then
            jq -n --argjson cfg '[{"tag":"vless-rollback","protocol":"vless","listen":"127.0.0.1"}]' \
                '{inbounds:$cfg}' | jq "${args[@]}" "$filter" > "$TMP/vless-rollback-config" || return 1
        fi
        return 0
    }
    _meta_update() { return 1; }
    _update_listen_commit_locked "$tag" same :: edge.example '' >/dev/null 2>&1 && return 1
    jq -e '.inbounds[0].listen == "::"' "$TMP/vless-rollback-main" >/dev/null || return 1
    jq -e '.inbounds[0].listen == "127.0.0.1"' "$TMP/vless-rollback-config" >/dev/null
)
check 'non-SOCKS metadata failure still rolls back listen' non_socks_listen_rollback_probe

# 旧 config 没有 settings.ip 时, 回滚必须删掉临时写入的 ip, 不能留下 null。
socks_listen_rollback_missing_ip_probe() (
    local tag=socks-rollback-missing meta dir="$TMP/socks-rollback-missing" calls=0
    NODES_DIR="$dir/nodes" CONFIG_DIR="$dir/confs" STATE_DIR="$dir/state" BACKUP_DIR="$dir/backup"
    rm -rf "$dir"; mkdir -p "$NODES_DIR" "$CONFIG_DIR" "$STATE_DIR" "$BACKUP_DIR"
    meta="$NODES_DIR/$tag.json"
    jq -n '{tag:"socks-rollback-missing",protocol:"socks",name:"socks-rollback-missing",port:1080,
        listen:"127.0.0.1",link_addr:"127.0.0.1",username:"u",password:"p",
        udp:true,udp_ip:"127.0.0.1",share_link:"socks5://u:p@127.0.0.1:1080#socks-rollback-missing"}' > "$meta"
    _node_identity() { printf same; }
    _config_jq() { case "$*" in *inbounds*) printf '[{"tag":"socks-rollback-missing","listen":"127.0.0.1","settings":{"auth":"password","udp":true}}]' ;; *) printf 'null' ;; esac; }
    _mutate_config() {
        calls=$((calls+1))
        local filter="${!#}"
        local args=("${@:1:$#-1}")
        if [ "$calls" -eq 1 ]; then
            local cfg='[{"tag":"socks-rollback-missing","listen":"127.0.0.1","settings":{"auth":"password","udp":true}}]'
            jq -n --argjson cfg "$cfg" '{inbounds:$cfg}' | jq "${args[@]}" "$filter" > "$TMP/socks-rollback-missing-main" || return 1
        elif [ "$calls" -eq 2 ]; then
            jq -n --argjson cfg '[{"tag":"socks-rollback-missing","listen":"127.0.0.1","settings":{"auth":"password","udp":true}}]' \
                '{inbounds:$cfg}' | jq "${args[@]}" "$filter" > "$TMP/socks-rollback-missing-config" || return 1
        fi
        return 0
    }
    _meta_update() { return 1; }
    _update_listen_commit_locked "$tag" same :: edge.example '' >/dev/null 2>&1 && return 1
    jq -e '.inbounds[0].listen == "::" and .inbounds[0].settings.udp == false
        and (.inbounds[0].settings | has("ip") | not)' "$TMP/socks-rollback-missing-main" >/dev/null || return 1
    jq -e '.inbounds[0].listen == "127.0.0.1" and .inbounds[0].settings.udp == true
        and (.inbounds[0].settings | has("ip") | not)' "$TMP/socks-rollback-missing-config" >/dev/null || return 1
    jq -e '.udp == true and .udp_ip == "127.0.0.1"' "$meta" >/dev/null
)
check 'SOCKS rollback removes an ip that did not exist' socks_listen_rollback_missing_ip_probe

# 监听范围决定 UDP 默认策略; 公网/通配必须关闭, 私网/回环必须开启并固定回连 127.0.0.1。
socks_udp_default_probe() (
    local listen out
    for listen in 127.0.0.1 127.2.3.4 10.0.0.1 172.16.0.1 172.31.255.254 \
                  192.168.1.10 ::1 fc00::1 fd12:3456::1 fe80::1; do
        out=$(_socks_udp_default "$listen") || return 1
        [ "$out" = "true 127.0.0.1" ] || return 1
    done
    for listen in 0.0.0.0 :: 203.0.113.10 172.15.0.1 172.32.0.1 2001:db8::1 \
                  127.0.0.1.example 10.example.net; do
        out=$(_socks_udp_default "$listen") || return 1
        [ "$out" = "false " ] || return 1
    done
)
check 'SOCKS UDP policy follows listen scope' socks_udp_default_probe

# 分享链接必须能被本仓库导入端原样解析, 且凭据/名称经百分号编码后无损。
socks_share_link_roundtrip_probe() (
    local user="xd%user" pass="p@ss:word" name="SOCKS 测试" link out
    link="socks5://$(_url_encode "$user"):$(_url_encode "$pass")@203.0.113.10:10808#$(_url_encode "$name")"
    out=$(python3 "$ROOT/support/outbound_link.py" --batch "$link") || return 1
    jq -e --arg user "$user" --arg pass "$pass" --arg name "$name" '
        (.links | length) == 1
        and .links[0].tag == $name
        and .links[0].protocol == "socks"
        and .links[0].outbound.settings.user == $user
        and .links[0].outbound.settings.pass == $pass
    ' <<< "$out" >/dev/null
)
check 'SOCKS share link round-trips through outbound importer' socks_share_link_roundtrip_probe

# 改端口时链接必须换到新端口并保留原凭据与名称。
socks_port_rebuild_probe() (
    local dir="$TMP/socks-port" orig newlink
    NODES_DIR="$dir/nodes"
    mkdir -p "$NODES_DIR" || return 1
    orig=$(jq -n '{tag:"xd-socks-10808",name:"SOCKS-10808",protocol:"socks",
        port:10808,listen:"127.0.0.1",link_addr:"127.0.0.1",
        username:"xduser",password:"secret",udp:false,
        share_link:"socks5://xduser:secret@127.0.0.1:10808#SOCKS-10808"}')
    printf '%s' "$orig" > "$NODES_DIR/xd-socks-10808.json" || return 1
    newlink=$(_port_txn_build_newmeta "$NODES_DIR/xd-socks-10808.json" "$orig" 10808 10809 \
        | jq -r '.share_link') || return 1
    eq "$newlink" "socks5://xduser:secret@127.0.0.1:10809#SOCKS-10809"
)
check 'SOCKS port change rebuilds share link with new port' socks_port_rebuild_probe

metadata_unlink_failure_probe() (
    local d="$TMP/metadata-unlink-failure" tag=meta-fail
    mkdir -p "$d/nodes" || return 1
    NODES_DIR="$d/nodes"
    printf '%s\n' '{"tag":"meta-fail","protocol":"vless","name":"meta-fail"}' > "$NODES_DIR/$tag.json" || return 1
    _node_identity() { printf 'identity'; }
    _node_protocol_safe() { printf 'vless'; }
    _mutate_config() { return 0; }
    _hy2_purge_self_certs() { :; }
    rm() {
        case "$*" in *"/$tag.json"*) return 1 ;; esac
        command rm "$@"
    }
    _delete_node_apply_single "$tag" identity >/dev/null 2>&1 && return 1
    [ ! -e "$NODES_DIR/$tag.json" ] || return 1
    [ -f "$NODES_DIR/$tag.json.deleting" ]
)
check 'metadata unlink failure leaves no live json for hop restore' metadata_unlink_failure_probe

hop_delete_metadata_park_probe() (
    local d="$TMP/hop-meta-park" tag=xd-hy2-443
    CONFIG_DIR="$d/confs" NODES_DIR="$d/nodes" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR" "$BACKUP_DIR" "$d/bin" || return 1
    printf '#!/bin/sh\nexit 0\n' > "$d/bin/iptables"
    chmod +x "$d/bin/iptables"
    PATH="$d/bin:$PATH"
    printf '%s\n' '{"tag":"xd-hy2-443","name":"hy2","protocol":"hysteria2","port":443,"hop_ranges":"20000:20100"}' > "$NODES_DIR/$tag.json"
    _node_identity() { printf 'identity'; }
    _hy2_hop_teardown() { printf 'teardown %s\n' "$*" >> "$d/log"; return 0; }
    _hy2_hop_reverse() { printf 'reverse %s\n' "$*" >> "$d/log"; return 0; }
    _hy2_purge_self_certs() { :; }
    _config_jq() { printf '443'; }
    : > "$d/log"
    _mutate_config() { return 1; }
    _delete_node_apply_single "$tag" identity >/dev/null 2>&1 && return 1
    [ -f "$NODES_DIR/$tag.json" ] || return 1
    [ ! -e "$NODES_DIR/$tag.json.deleting" ] || return 1
    grep -q 'reverse remove 443' "$d/log" || return 1
    : > "$d/log"
    rm() {
        case "$*" in *".json.deleting"*) return 1 ;; esac
        command rm "$@"
    }
    _mutate_config() { printf 'deleted\n' >> "$d/log"; return 0; }
    _delete_node_apply_single "$tag" identity >/dev/null 2>&1 && return 1
    [ ! -e "$NODES_DIR/$tag.json" ] || return 1
    [ -f "$NODES_DIR/$tag.json.deleting" ] || return 1
    grep -q 'deleted' "$d/log" || return 1
    grep -q 'reverse' "$d/log" && return 1
    return 0
)
check 'hop delete restores DNAT only when metadata returns' hop_delete_metadata_park_probe

delete_recovery_probe() (
    local mode="$1" d="$TMP/delete-recovery-$1" rc=0
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state"
    mkdir -p "$NODES_DIR" "$CONFIG_DIR" "$STATE_DIR"
    echo '{"tag":"a","port":443,"protocol":"hysteria2","hop_ranges":"20000-20100"}' > "$NODES_DIR/a.json"
    echo '{"tag":"b","port":444,"protocol":"hysteria2","hop_ranges":"21000-21100"}' > "$NODES_DIR/b.json"
    echo '{"inbounds":[{"tag":"a","protocol":"hysteria","port":443},{"tag":"b","protocol":"hysteria","port":444}]}' > "$CONFIG_DIR/in.json"
    eval "$actual_config_jq"
    _with_config_lock() { "$@"; }
    _node_identity() { echo id; }
    iptables() { return 1; }
    _hy2_hop_teardown() {
        if [ "$mode" = early ]; then exit 77; fi
        return 0
    }
    _hy2_hop_reverse() { echo "$*" >> "$d/log"; [ "$mode" != reverse ] || [ "$2" != 443 ]; }
    _error() { echo "$*" >> "$d/errors"; }
    mv() {
        if [ "$mode" = unpark ] && [ "${!#}" = "$NODES_DIR/a.json" ]; then return 1; fi
        command mv "$@"
    }
    _mutate_config() {
        case "$mode" in
            abort) exit 77 ;;
            committed) echo '{"inbounds":[]}' > "$CONFIG_DIR/in.json"; exit 77 ;;
            *) return 1 ;;
        esac
    }
    ( _delete_node_apply_multi a id b id ) || rc=$?
    case "$mode" in
        early)
            [ "$rc" = 77 ] && [ -f "$NODES_DIR/a.json.deleting" ] && [ -f "$NODES_DIR/b.json" ] || return 1 ;;
        abort|committed)
            [ "$rc" = 77 ] && [ -f "$NODES_DIR/a.json.deleting" ] && [ -f "$NODES_DIR/b.json.deleting" ] || return 1 ;;
        *)
            [ "$rc" = 1 ] && [ -f "$NODES_DIR/b.json" ] || return 1
            grep -q '回滚不完整' "$d/errors" || return 1
            grep -q '已回滚' "$d/errors" && return 1
            [ "$(cat "$d/log")" = $'remove 443 20000:20100\nremove 444 21000:21100' ] || return 1 ;;
    esac
    if [ "$mode" = reverse ]; then
        [ -f "$NODES_DIR/a.json.deleting" ] || return 1
        _adopt_single_inbound_write a && return 1
        grep -q '拒绝采纳' "$d/errors" || return 1
        : > "$d/log"
    fi
    mode=retry
    _port_txn_recover && _port_txn_recover || return 1
    [ ! -e "$NODES_DIR/a.json.deleting" ] && [ ! -e "$NODES_DIR/b.json.deleting" ] || return 1
    case "$1" in
        early|reverse) [ -f "$NODES_DIR/a.json" ] && [ "$(cat "$d/log")" = "remove 443 20000:20100" ] ;;
        committed) [ ! -e "$d/log" ] && [ ! -e "$NODES_DIR/a.json" ] && [ ! -e "$NODES_DIR/b.json" ] ;;
        *) [ -f "$NODES_DIR/a.json" ] && [ -f "$NODES_DIR/b.json" ] && grep -q 'remove 444 21000:21100' "$d/log" ;;
    esac
)
for failure in early abort committed unpark reverse; do
    check "节点删除中断与逐项回滚: $failure" delete_recovery_probe "$failure"
done

node_id_taken_probe() (
    local d="$TMP/node-id-taken"
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    printf '%s\n' '{"id":"node.0123456789abcdef","tag":"a","protocol":"socks"}' > "$NODES_DIR/a.json"
    _node_id_taken "node.0123456789abcdef" || return 1
    _config_write_merged '{"inbounds":[{"tag":"node.1111111111111111","protocol":"socks","port":10808}]}' || return 1
    ! _node_id_taken "node.1111111111111111" || return 1
    ! _node_id_taken "node.ffffffffffffffff"
)
check 'node id occupancy only checks metadata ids' node_id_taken_probe

config_sync_links_probe() (
    local d="$TMP/config-sync-links" before
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _reality_public_from_private() { REALITY_DERIVED_PK="PBK-NEW"; return 0; }
    jq -n '{id:"node.0000000000000001",tag:"ss",name:"SS-8443",protocol:"shadowsocks",port:8443,
        link_addr:"203.0.113.1",method:"aes-256-gcm",password:"oldpw",share_link:"stale"}' > "$NODES_DIR/ss.json" || return 1
    jq -n '{id:"node.0000000000000002",tag:"cdn",name:"CDN-22222",protocol:"vless-xhttp-cdn",port:22222,
        host:"cdn.example",path:"/old",uuid:"uuid-old",share_link:"stale"}' > "$NODES_DIR/cdn.json" || return 1
    jq -n '{id:"node.0000000000000003",tag:"reality",name:"R-443",protocol:"vless-tcp-reality-vision",port:443,
        link_addr:"203.0.113.3",uuid:"uuid-old",sni:"old.example",public_key:"PBK-OLD",short_id:"ab",
        reality_mode:"direct",share_link:"stale"}' > "$NODES_DIR/reality.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"ss","protocol":"shadowsocks","port":9443,"listen":"::",
         "settings":{"method":"aes-128-gcm","password":"newpw"}},
        {"tag":"cdn","protocol":"vless","port":443,"listen":"::",
         "settings":{"clients":[{"id":"uuid-new"}],"flow":"xtls-rprx-vision","decryption":"none"},
         "streamSettings":{"security":"none","network":"xhttp","xhttpSettings":{"path":"/new"}}},
        {"tag":"reality","protocol":"vless","port":8443,"listen":"::",
         "settings":{"clients":[{"id":"uuid-new"}]},
         "streamSettings":{"security":"reality","network":"raw",
           "realitySettings":{"privateKey":"PRIV-NEW","serverNames":["new.example"],
             "shortIds":["cd"],"target":"new.example:443"}}}]}' || return 1
    before=$(_config_jq -c .) || return 1
    _sync_all_node_links_from_config || return 1
    [ "$(_config_jq -c .)" = "$before" ] || return 1
    jq -e '.port == 9443 and .name == "SS-9443" and .method == "aes-128-gcm" and .password == "newpw"' \
        "$NODES_DIR/ss.json" >/dev/null || return 1
    jq -e '.share_link | startswith("ss://") and contains(":9443#SS-9443")' "$NODES_DIR/ss.json" >/dev/null || return 1
    jq -e '.port == 443 and .uuid == "uuid-new" and .path == "/new" and .host == "cdn.example"
        and .flow == "xtls-rprx-vision"' \
        "$NODES_DIR/cdn.json" >/dev/null || return 1
    jq -e '.share_link | contains("uuid-new") and contains("host=cdn.example")
        and contains("path=%2Fnew") and contains("flow=xtls-rprx-vision")' \
        "$NODES_DIR/cdn.json" >/dev/null || return 1
    jq -e '.port == 8443 and .uuid == "uuid-new" and .sni == "new.example"
        and .short_id == "cd" and .public_key == "PBK-NEW"' "$NODES_DIR/reality.json" >/dev/null || return 1
    jq -e '.share_link | contains("uuid-new") and contains("sni=new.example") and contains("pbk=PBK-NEW")' \
        "$NODES_DIR/reality.json" >/dev/null
)
check 'config edits sync into metadata and share links' config_sync_links_probe

config_sync_reality_tunnel_probe() (
    local d="$TMP/config-sync-tunnel"
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _reality_public_from_private() { REALITY_DERIVED_PK="PBK-TUN"; return 0; }
    jq -n '{id:"node.0000000000000007",tag:"reality",name:"R-443",protocol:"vless-tcp-reality-vision",
        port:443,listen:"::",link_addr:"203.0.113.7",uuid:"uuid-old",sni:"old.example",
        public_key:"PBK-OLD",short_id:"ab",reality_mode:"tunnel",
        tunnel_tag:"reality-tunnel-node.00000000000000ff",tunnel_port:10443,share_link:"stale"}' \
        > "$NODES_DIR/reality.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"reality","protocol":"vless","port":443,"listen":"::",
         "settings":{"clients":[{"id":"uuid-new"}]},
         "streamSettings":{"security":"reality","network":"raw",
           "realitySettings":{"privateKey":"PRIV-TUN","serverNames":["tunnel.example"],
             "shortIds":["cd"],"target":"127.0.0.1:10443"}}},
        {"tag":"reality-tunnel-node.0000000000000007","protocol":"tunnel","listen":"127.0.0.1","port":10443,
         "settings":{"allowedNetwork":"tcp","rewriteAddress":"tunnel.example","rewritePort":443}}]}' || return 1
    _sync_all_node_links_from_config || return 1
    jq -e '.reality_mode == "tunnel" and .tunnel_tag == "reality-tunnel-node.0000000000000007"
        and .tunnel_port == 10443 and .sni == "tunnel.example" and .uuid == "uuid-new"
        and .public_key == "PBK-TUN"' "$NODES_DIR/reality.json" >/dev/null || return 1
    jq -e '.share_link | contains("uuid-new") and contains("sni=tunnel.example") and contains("pbk=PBK-TUN")' \
        "$NODES_DIR/reality.json" >/dev/null || return 1

    local cfg edit
    cfg=$(_config_jq -c '.inbounds[0].settings.clients[0].id = "next"') || return 1
    cp "$NODES_DIR/reality.json" "$d/before" || return 1
    for edit in \
        '.inbounds[1].settings.rewriteAddress = "other.example"' \
        'del(.inbounds[1])' \
        '.inbounds[1].port = 10444' \
        '.inbounds += [(.inbounds[1] | .tag = "other")]' \
        '.inbounds[0].streamSettings.realitySettings.serverNames = []'; do
        _config_write_merged "$(jq -c "$edit" <<< "$cfg")" || return 1
        if _sync_all_node_links_from_config; then return 1; fi
        cmp -s "$d/before" "$NODES_DIR/reality.json" || return 1
    done
    _config_write_merged "$(jq -c '.inbounds[1].settings = {address:"tunnel.example"}' <<< "$cfg")" || return 1
    _sync_all_node_links_from_config || return 1
    jq -e '.uuid == "next"' "$NODES_DIR/reality.json" >/dev/null || return 1
    # 自管回环转发不要求 Xray tunnel 入站。
    jq 'del(.tunnel_tag,.tunnel_port)' "$d/before" > "$NODES_DIR/reality.json" || return 1
    _config_write_merged "$(jq -c 'del(.inbounds[1])' <<< "$cfg")" || return 1
    _sync_all_node_links_from_config || return 1
    jq -e '.uuid == "next" and .tunnel_tag == null' "$NODES_DIR/reality.json" >/dev/null
)
check 'Reality tunnel association syncs from config' config_sync_reality_tunnel_probe

config_sync_pq_fixture() {
    local d="$1" seed="$2" cfg
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _reality_public_from_private() { REALITY_DERIVED_PK="PBK-NEW"; return 0; }
    jq -n '{id:"node.000000000000000d",tag:"rx",name:"RX-443",protocol:"vless-xhttp-reality",port:443,
        listen:"::",link_addr:"203.0.113.9",uuid:"uuid-old",sni:"old.example",public_key:"PBK-OLD",
        short_id:"ab",path:"/old",flow:"",mldsa65_verify:"PQV-OLD",
        share_link:"vless://old?pqv=PQV-OLD"}' > "$NODES_DIR/rx.json" || return 1
    cfg=$(jq -n --arg seed "$seed" '{
        inbounds:[{tag:"rx",protocol:"vless",port:443,listen:"::",
          settings:{clients:[{id:"uuid-new"}]},
          streamSettings:{security:"reality",network:"xhttp",xhttpSettings:{path:"/new"},
            realitySettings:({privateKey:"PRIV",serverNames:["new.example"],shortIds:["cd"],target:"new.example:443"}
              + (if $seed == "" then {} else {mldsa65Seed:$seed} end))}}]}') || return 1
    _config_write_merged "$cfg"
}

config_sync_pq_seed_change_probe() (
    config_sync_pq_fixture "$TMP/config-sync-pq-change" "SEED-NEW" || return 1
    _reality_pq_verify_from_seed() {
        printf '%s' "$1" > "$TMP/pq-seed-called"
        REALITY_DERIVED_PQV="PQV-NEW"
        return 0
    }
    _sync_all_node_links_from_config || return 1
    [ "$(cat "$TMP/pq-seed-called")" = "SEED-NEW" ] || return 1
    jq -e '.mldsa65_verify == "PQV-NEW"
        and (.share_link | contains("pqv=PQV-NEW") and (contains("pqv=PQV-OLD") | not))' \
        "$NODES_DIR/rx.json" >/dev/null
)
check 'config sync derives Reality verify from mldsa65Seed' config_sync_pq_seed_change_probe

config_sync_pq_seed_delete_probe() (
    config_sync_pq_fixture "$TMP/config-sync-pq-delete" "" || return 1
    _reality_pq_verify_from_seed() { printf called > "$TMP/pq-seed-unexpected"; return 0; }
    _sync_all_node_links_from_config || return 1
    [ ! -e "$TMP/pq-seed-unexpected" ] || return 1
    jq -e '((has("mldsa65_verify") | not) and (.share_link | contains("pqv=") | not))' \
        "$NODES_DIR/rx.json" >/dev/null
)
check 'config sync removes Reality verify when mldsa65Seed is absent' config_sync_pq_seed_delete_probe

config_sync_pq_seed_failure_probe() (
    local before out rc
    config_sync_pq_fixture "$TMP/config-sync-pq-fail" "SEED-BAD" || return 1
    _reality_pq_verify_from_seed() { return 1; }
    _warn() { printf '%s\n' "$*"; }
    before=$(cat "$NODES_DIR/rx.json") || return 1
    out=$(_sync_all_node_links_from_config 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || return 1
    [[ "$out" == *"mldsa65Seed"* ]] || return 1
    [ "$(cat "$NODES_DIR/rx.json")" = "$before" ]
)
check 'config sync refuses when Reality verify cannot be derived' config_sync_pq_seed_failure_probe

config_sync_reality_pubkey_failure_probe() (
    local d="$TMP/config-sync-pbk-fail" before out rc
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _reality_public_from_private() { return 1; }
    _warn() { printf '%s\n' "$*"; }
    jq -n '{id:"node.0000000000000007",tag:"reality",name:"R-443",protocol:"vless-tcp-reality-vision",
        port:443,listen:"::",link_addr:"203.0.113.7",uuid:"uuid-old",sni:"old.example",
        public_key:"PBK-OLD",short_id:"ab",reality_mode:"direct",share_link:"vless://old"}' \
        > "$NODES_DIR/reality.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"reality","protocol":"vless","port":443,"listen":"::",
         "settings":{"clients":[{"id":"uuid-new"}]},
         "streamSettings":{"security":"reality","network":"raw",
           "realitySettings":{"privateKey":"PRIV-BAD","serverNames":["new.example"],
             "shortIds":["cd"],"target":"new.example:443"}}}]}' || return 1
    before=$(cat "$NODES_DIR/reality.json") || return 1
    out=$(_sync_all_node_links_from_config 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || return 1
    [[ "$out" == *"privateKey"* ]] || return 1
    [ "$(cat "$NODES_DIR/reality.json")" = "$before" ]
)
check 'config sync refuses when Reality public key cannot be derived' config_sync_reality_pubkey_failure_probe

config_sync_empty_short_id_probe() (
    local d="$TMP/config-sync-empty-sid"
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _reality_public_from_private() { REALITY_DERIVED_PK="PBK"; return 0; }
    jq -n '{id:"node.000000000000000b",tag:"rx",name:"RX-443",protocol:"vless-xhttp-reality",port:443,
        listen:"::",link_addr:"203.0.113.8",uuid:"uuid-old",sni:"old.example",public_key:"PBK-OLD",
        short_id:"ab",path:"/old",flow:"",share_link:"vless://old"}' > "$NODES_DIR/rx.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"rx","protocol":"vless","port":443,"listen":"::",
         "settings":{"clients":[{"id":"uuid-new"}]},
         "streamSettings":{"security":"reality","network":"xhttp",
           "xhttpSettings":{"path":"/new"},
           "realitySettings":{"privateKey":"PRIV","serverNames":["new.example"],
             "shortIds":[""],"target":"new.example:443"}}}]}' || return 1
    _sync_all_node_links_from_config || return 1
    jq -e '.short_id == "" and .short_id_empty_allowed == true
        and .uuid == "uuid-new" and .sni == "new.example"
        and (.share_link | contains("&sid=") and (contains("sid=ab") | not))' \
        "$NODES_DIR/rx.json" >/dev/null
)
check 'config sync accepts an empty Reality short id' config_sync_empty_short_id_probe

config_sync_missing_short_id_fails_probe() (
    local d="$TMP/config-sync-missing-sid"
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _reality_public_from_private() { REALITY_DERIVED_PK="PBK"; return 0; }
    jq -n '{id:"node.000000000000000c",tag:"rx",name:"RX-443",protocol:"vless-xhttp-reality",port:443,
        listen:"::",link_addr:"203.0.113.9",uuid:"uuid-old",sni:"old.example",public_key:"PBK-OLD",
        short_id:"ab",path:"/old",flow:"",share_link:"vless://old"}' > "$NODES_DIR/rx.json" || return 1
    # 空数组不能生成 sid=: 同步必须失败, 并删除旧的 short_id, 不能伪造可用空值。
    _config_write_merged '{"inbounds":[
        {"tag":"rx","protocol":"vless","port":443,"listen":"::",
         "settings":{"clients":[{"id":"uuid-new"}]},
         "streamSettings":{"security":"reality","network":"xhttp",
           "xhttpSettings":{"path":"/new"},
           "realitySettings":{"privateKey":"PRIV","serverNames":["new.example"],
             "shortIds":[],"target":"new.example:443"}}}]}' || return 1
    if _sync_all_node_links_from_config 2>/dev/null; then return 1; fi
    jq -e '(has("short_id") | not) and (has("short_id_empty_allowed") | not)
        and .share_link == "vless://old"' "$NODES_DIR/rx.json" >/dev/null || return 1
    # 键缺失同样失败: 即使元数据里残留 short_id, 也不能把空值当成合法 shortId。
    jq '.short_id = "cd"' "$NODES_DIR/rx.json" > "$NODES_DIR/rx.next" &&
        mv -f "$NODES_DIR/rx.next" "$NODES_DIR/rx.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"rx","protocol":"vless","port":443,"listen":"::",
         "settings":{"clients":[{"id":"uuid-new"}]},
         "streamSettings":{"security":"reality","network":"xhttp",
           "xhttpSettings":{"path":"/new"},
           "realitySettings":{"privateKey":"PRIV","serverNames":["new.example"],
             "target":"new.example:443"}}}]}' || return 1
    if _sync_all_node_links_from_config 2>/dev/null; then return 1; fi
    jq -e '(has("short_id") | not) and (has("short_id_empty_allowed") | not)
        and .share_link == "vless://old"' "$NODES_DIR/rx.json" >/dev/null
)
check 'config sync fails and clears stale short_id when shortIds is empty or absent' config_sync_missing_short_id_fails_probe

config_sync_hy2_probe() (
    local d="$TMP/config-sync-hy2" before
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    jq -n '{id:"node.0000000000000004",tag:"hy2",name:"H-443",protocol:"hysteria2",port:443,
        listen:"::",link_addr:"203.0.113.9",auth:"old-auth",congestion:"bbr",sni:"hy.example",
        self_signed:false,share_link:"stale"}' > "$NODES_DIR/hy2.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"hy2","protocol":"hysteria","port":9443,"listen":"::",
         "settings":{"version":2,"clients":[{"auth":"new-auth"}]},
         "streamSettings":{"network":"hysteria","security":"tls",
           "tlsSettings":{"alpn":["h3"],"certificates":[{"usage":"encipherment",
             "certificateFile":"/tmp/cert.pem","keyFile":"/tmp/key.pem"}]},
           "hysteriaSettings":{"version":2},
           "finalmask":{"udp":[{"type":"salamander","settings":{"password":"new-obfs","xd_managed":true}}],
             "quicParams":{"congestion":"brutal","brutalUp":"20 mbps","brutalDown":"50 mbps"}}}}]}' || return 1
    before=$(_config_jq -c .) || return 1
    _sync_all_node_links_from_config || return 1
    [ "$(_config_jq -c .)" = "$before" ] || return 1
    jq -e '.port == 9443 and .name == "H-9443" and .auth == "new-auth"
        and .congestion == "brutal" and .brutal_up == "20 mbps" and .brutal_down == "50 mbps"
        and .obfs_type == "salamander" and .obfs_password == "new-obfs"' "$NODES_DIR/hy2.json" >/dev/null || return 1
    jq -e '.share_link | contains("new-auth") and contains(":9443") and contains("congestion=brutal")
        and contains("obfs=salamander")' "$NODES_DIR/hy2.json" >/dev/null
)
check 'Hy2 config edits sync into metadata and share links' config_sync_hy2_probe

config_sync_missing_probe() (
    local d="$TMP/config-sync-missing" before
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    jq -n '{id:"node.0000000000000005",tag:"gone",name:"GONE",protocol:"shadowsocks",port:8443,
        link_addr:"203.0.113.5",method:"aes-256-gcm",password:"old",share_link:"keep-me"}' > "$NODES_DIR/gone.json" || return 1
    _config_write_merged '{"inbounds":[]}' || return 1
    before=$(cat "$NODES_DIR/gone.json") || return 1
    _sync_all_node_links_from_config || return 1
    [ "$(cat "$NODES_DIR/gone.json")" = "$before" ]
)
check 'nodes missing from config are skipped without stale blocking' config_sync_missing_probe

config_sync_encryption_warning_probe() (
    local d="$TMP/config-sync-enc" out rc
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _warn() { printf '%s\n' "$*"; }
    jq -n '{id:"node.0000000000000006",tag:"enc",name:"ENC-443",protocol:"vless-enc",port:443,
        listen:"::",link_addr:"203.0.113.6",uuid:"old-uuid",encryption:"old-enc",decryption:"old-dec",
        share_link:"stale"}' > "$NODES_DIR/enc.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"enc","protocol":"vless","port":443,"listen":"::",
         "settings":{"clients":[{"id":"new-uuid"}],"decryption":"new-dec"},
         "streamSettings":{"security":"none","network":"raw"}}]}' || return 1
    out=$(_sync_all_node_links_from_config 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || return 1
    [[ "$out" == *"encryption 无法自动推导"* ]] || return 1
    jq -e '.uuid == "new-uuid" and .decryption == "old-dec" and .encryption == "old-enc"
        and (.share_link | contains("encryption=old-enc"))' "$NODES_DIR/enc.json" >/dev/null || return 1
    out=$(_sync_all_node_links_from_config 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || return 1
    [[ "$out" == *"encryption 无法自动推导"* ]]
)
check 'VLESS encryption change keeps warning and old client encryption' config_sync_encryption_warning_probe

config_sync_cdn_encryption_warning_probe() (
    local d="$TMP/config-sync-cdn-enc" out rc
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _warn() { printf '%s\n' "$*"; }
    jq -n '{id:"node.0000000000000008",tag:"cdn",name:"CDN-22222",protocol:"vless-xhttp-cdn",port:22222,
        listen:"::",link_addr:"cf.example",uuid:"old-uuid",host:"cf.example",path:"/old",
        preferred_addr:"cf.example",preferred_port:443,sni:"cf.example",fp:"chrome",alpn:"h2",flow:"",
        encryption:"old-enc",decryption:"old-dec",share_link:"stale"}' > "$NODES_DIR/cdn.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"cdn","protocol":"vless","port":22222,"listen":"::",
         "settings":{"clients":[{"id":"new-uuid"}],"decryption":"new-dec"},
         "streamSettings":{"network":"xhttp","security":"none","xhttpSettings":{"mode":"auto","path":"/new"}}}]}' || return 1
    out=$(_sync_all_node_links_from_config 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || return 1
    [[ "$out" == *"encryption 无法自动推导"* ]] || return 1
    jq -e '.uuid == "new-uuid" and .path == "/new" and .decryption == "old-dec" and .encryption == "old-enc"
        and (.share_link | contains("encryption=old-enc") and contains("path=%2Fnew"))' \
        "$NODES_DIR/cdn.json" >/dev/null
)
check 'CDN VLESS encryption change warns and keeps old client encryption' config_sync_cdn_encryption_warning_probe

config_sync_transaction_gate_probe() (
    local d="$TMP/config-sync-gate" before out rc
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    _txn_allow_config_write() { return 1; }
    jq -n '{id:"node.0000000000000009",tag:"ss",name:"SS-8443",protocol:"shadowsocks",port:8443,
        link_addr:"203.0.113.1",method:"aes-256-gcm",password:"old",share_link:"keep"}' > "$NODES_DIR/ss.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"ss","protocol":"shadowsocks","port":9443,
         "settings":{"method":"aes-128-gcm","password":"new"}}]}' || return 1
    before=$(cat "$NODES_DIR/ss.json") || return 1
    out=$(_sync_all_node_links_from_config 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || return 1
    [ "$(cat "$NODES_DIR/ss.json")" = "$before" ]
)
check 'config sync refuses to write while a transaction is pending' config_sync_transaction_gate_probe

config_sync_hy2_hop_port_probe() (
    local d="$TMP/config-sync-hy2-hop" before out rc
    mkdir -p "$d/nodes" "$d/confs" "$d/state" "$d/backup" || return 1
    eval "$actual_config_jq"
    NODES_DIR="$d/nodes" CONFIG_DIR="$d/confs" STATE_DIR="$d/state" BACKUP_DIR="$d/backup"
    _with_config_lock() { "$@"; }
    jq -n '{id:"node.000000000000000a",tag:"hy2",name:"H-8443",protocol:"hysteria2",port:8443,
        listen:"::",link_addr:"203.0.113.9",auth:"auth",sni:"hy.example",self_signed:false,
        hop_ranges:"20000:20010",share_link:"keep"}' > "$NODES_DIR/hy2.json" || return 1
    _config_write_merged '{"inbounds":[
        {"tag":"hy2","protocol":"hysteria","port":9443,"listen":"::",
         "settings":{"version":2,"clients":[{"auth":"auth"}]},
         "streamSettings":{"network":"hysteria","security":"tls",
           "tlsSettings":{"alpn":["h3"],"certificates":[{"certificateFile":"/tmp/cert.pem","keyFile":"/tmp/key.pem"}]},
           "hysteriaSettings":{"version":2}}}]}' || return 1
    before=$(cat "$NODES_DIR/hy2.json") || return 1
    : > "$TMP/errors"
    out=$(_sync_all_node_links_from_config 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || return 1
    grep -q 'DNAT(hy2)' "$TMP/errors" || return 1
    [ "$(cat "$NODES_DIR/hy2.json")" = "$before" ]
)
check 'Hy2 hop port change is refused by config sync' config_sync_hy2_hop_port_probe

view_nodes_probe() (
    local d="$TMP/view-nodes" out
    mkdir -p "$d/nodes" || return 1
    NODES_DIR="$d/nodes"
    clear() { :; }
    _press_any_key() { :; }
    jq -n '{id:"node.0123456789abcdef",name:"ENC-62983",protocol:"vless-enc",port:62983,
        link_addr:"203.0.113.1",share_link:"vless://x"}' > "$NODES_DIR/enc.json" || return 1
    jq -n '{id:"node.1111111111111111",name:"XHTTP-CDN-22222",protocol:"vless-xhttp-cdn",port:22222,
        link_addr:"cf.example",preferred_addr:"cf.example",preferred_port:443,share_link:"vless://x"}' \
        > "$NODES_DIR/cdn.json" || return 1
    out=$(printf '0\n' | _view_nodes) || return 1
    [[ "$out" == *"【查看节点】"* ]] || return 1
    [[ "$out" != *"【节点列表】"* ]] || return 1
    [[ "$out" == *"重新生成全部节点链接"* ]] || return 1
    [[ "$out" == *"node.0123456789abcdef  ENC-62983  vless-enc  203.0.113.1:62983"* ]] || return 1
    [[ "$out" == *"cf.example:443"* ]] || return 1
    [[ "$out" != *"cf.example:22222"* ]]
)
check 'node view uses compact rows, CDN client port, and regenerate action' view_nodes_probe

printf 'node-alignment: %s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
)
