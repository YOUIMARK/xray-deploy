#!/usr/bin/env bash
# 离线复现预装 iptables、没有 netfilter-persistent 和重启清空运行时的情况。
# shellcheck disable=SC2034,SC2329
set -u
root=$(cd "$(dirname "$0")/.." && pwd) || exit 1
. "$root/lib/00-common.sh"
. "$root/lib/10-system.sh"
. "$root/lib/20-xray-core.sh"
. "$root/lib/50-nodes.sh"
fixture=$(mktemp -d) || exit 1
trap 'rm -rf "$fixture"' EXIT
fail() { echo "FAIL - $*" >&2; exit 1; }
DEPLOY_DIR="$fixture"
NODES_DIR="$fixture/nodes"
CONFIG_DIR="$fixture/confs"
HY2_IPTABLES_DIR="$fixture/iptables"
HY2_INITD_DIR="$fixture/init"
HY2_CONF_DIR="$fixture/conf"
INIT_SYSTEM=systemd
mkdir "$NODES_DIR" "$CONFIG_DIR" "$HY2_IPTABLES_DIR"
touch "$fixture/xray-deploy.sh"
chmod +x "$fixture/xray-deploy.sh"
echo '{"inbounds":[{"tag":"demo","port":443,"protocol":"hysteria"}]}' > "$CONFIG_DIR/07_inbounds.json"
echo '{"tag":"demo","port":443,"protocol":"hysteria2","hop_ranges":"2053,2083-2085"}' > "$NODES_DIR/demo.json"
other='-A PREROUTING -j DOCKER'
legacy='-A PREROUTING -p udp --dport 2053 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443'
for v in 4 6; do
    printf '%s\n%s\n' "$other" "$legacy" > "$HY2_IPTABLES_DIR/rules.v$v"
    echo "$other" > "$fixture/v$v"
done
_txn_allow_config_write() { [ "${pending:-0}" = 0 ]; }
_hy2_boot_path() { echo "$fixture/unit"; }
systemctl() {
    case "$1" in
        daemon-reload) return 0 ;;
        enable) [ "${reject:-0}" = 0 ] && touch "$fixture/enabled" ;;
        is-enabled) [ -f "$fixture/enabled" ] && echo enabled ;;
        disable) rm -f "$fixture/enabled" ;;
        *) return 1 ;;
    esac
}
rc-update() {
    case "$1" in
        add) touch "$fixture/openrc" ;;
        show) [ -f "$fixture/openrc" ] && echo ' xray-deploy-hy2 | default' ;;
        del) rm -f "$fixture/openrc" ;;
        *) return 1 ;;
    esac
}
fake_nat() {
    local table="$fixture/$1" op="$4"
    shift 4
    case "$op" in
        -S) cat "$table" ;;
        -A) echo "-A $*" >> "$table" ;;
        -C) grep -Fqx -- "-A $*" "$table" ;;
        *) return 1 ;;
    esac
}
iptables() { fake_nat v4 "$@"; }
ip6tables() { fake_nat v6 "$@"; }
_pkg_install() { fail "不应调用软件包安装"; }
_ensure_iptables || fail "已有 iptables"
for bad in '' '{}{}' '{"protocol":"hysteria2","tag":"bad","port":443,"hop_ranges":"2053\n"}'; do
    printf %s "$bad" > "$NODES_DIR/bad.json"
    if _hy2_restore_locked manual 2>/dev/null; then fail "跳过损坏的节点文件"; fi
    [ ! -e "$fixture/enabled" ] && [ "$(cat "$fixture/v4")" = "$other" ] || fail "校验前修改服务或规则"
done
rm -f "$NODES_DIR/bad.json"
reject=1
if _hy2_restore_locked manual 2>/dev/null; then fail "忽略服务启用失败"; fi
[ "$(cat "$fixture/v4")" = "$other" ] || fail "启用失败仍修改运行时"
reject=0
_hy2_restore_locked manual || fail "首次迁移"
_hy2_boot_ready || fail "未启用开机服务"
grep -q 'hy2-restore --boot' "$fixture/unit" || fail "服务缺少恢复入口"
for v in 4 6; do
    [ "$(cat "$HY2_IPTABLES_DIR/rules.v$v")" = "$other" ] || fail "改动非本项目规则"
    echo "$other" > "$fixture/v$v"
done
if _hy2_check_hop_rules 443 2053 2>/dev/null; then fail "未识别规则丢失"; fi
_hy2_show_hop demo 443 2053 2>&1 | grep -q 'xd hy2-restore' || fail "状态页未提示修复"
mv "$NODES_DIR/demo.json" "$NODES_DIR/demo.json.deleting"
echo '{"tag":"gone","port":8443}' > "$NODES_DIR/gone.json.deleting"
echo '{}' > "$NODES_DIR/bad.json"
echo '{}' >> "$NODES_DIR/bad.json"
if _hy2_restore_locked --boot 2>/dev/null; then fail "跳过整批校验"; fi
[ "$(cat "$fixture/v4")" = "$other" ] || fail "校验前恢复了暂存节点规则"
[ -f "$NODES_DIR/demo.json" ] && [ ! -e "$NODES_DIR/gone.json.deleting" ] || fail "删除中断恢复"
rm "$NODES_DIR/bad.json"
_hy2_restore_locked --boot || fail "重启后补建"
_hy2_restore_locked --boot || fail "重复恢复"
for v in 4 6; do
    [ "$(wc -l < "$fixture/v$v")" = 3 ] || fail "双栈重复或丢失"
    grep -Fqx -- "$other" "$fixture/v$v" || fail "其他规则被覆盖"
done
echo "$other" > "$fixture/v6"
if _hy2_check_hop_rules 443 2053 2>/dev/null; then fail "未识别 IPv6 单侧缺失"; fi
_hy2_restore_locked --boot || fail "单侧补建"
_hy2_check_hop_rules 443 2053 2083:2085 || fail "部分恢复"
pending=1
if _hy2_restore_locked --boot; then fail "跳过事务检查"; fi
pending=0
echo '{"inbounds":[]}' > "$CONFIG_DIR/07_inbounds.json"
if _hy2_restore_locked --boot 2>/dev/null; then fail "错误恢复孤立节点"; fi
_hy2_boot_remove && [ ! -e "$fixture/unit" ] && [ ! -e "$fixture/enabled" ] || fail "卸载 systemd"
INIT_SYSTEM=openrc
if ! _hy2_boot_install || ! _hy2_boot_ready; then fail "OpenRC 启用"; fi
_hy2_boot_remove && [ ! -e "$fixture/unit" ] && [ ! -e "$fixture/openrc" ] || fail "卸载 OpenRC"
echo "PASS - Hy2 端口跳跃开机恢复、幂等、双栈、状态检查及旧规则迁移"

# 卸载清理失败时，已经停止的 Xray 必须被重新拉起。
root2=$(mktemp -d) || exit 1
trap 'rm -rf "$fixture" "$root2"' EXIT
DEPLOY_DIR="$root2/deploy"
XRAY_BIN="$DEPLOY_DIR/bin/xray"
STATE_DIR="$DEPLOY_DIR/state"
NODES_DIR="$DEPLOY_DIR/nodes"
CONFIG_DIR="$DEPLOY_DIR/confs"
CMD_NAME=xd
INIT_SYSTEM=direct
mkdir -p "$DEPLOY_DIR/bin" "$STATE_DIR" "$NODES_DIR" "$CONFIG_DIR"
: > "$XRAY_BIN"
_xray_stop_and_verify() { printf stopped >> "$root2/trace"; return 0; }
_manage_xray() { [ "$1" = start ] && printf started >> "$root2/trace"; }
_hy2_boot_remove() { return 1; }
_hy2_cleanup_all_hops() { fail "开机服务失败后仍继续清理"; }
_error() { :; }
_warn() { :; }
_success() { :; }
_tip() { :; }
_logrotate_cleanup() { :; }
_crontab_replace() { return 0; }
_xray_core_path_present() { false; }
_uninstall_xray_locked all >/dev/null 2>&1 && fail "清理失败却报告卸载成功"
[ "$(cat "$root2/trace")" = stoppedstarted ] || fail "卸载失败后未恢复 Xray"
[ -d "$DEPLOY_DIR" ] || fail "卸载失败后部署目录被删除"
echo "PASS - 卸载清理失败后恢复 Xray"
