#!/usr/bin/env bash
# 可选集成测试。只在独立网络命名空间中写真实规则，持久化文件指向临时目录。
# 用法：bash tests/verify-hy2-netns.sh [nft|legacy]
set -euo pipefail
backend=${1:-nft}
case "$backend" in nft|legacy) ;; *) echo "请选择 nft 或 legacy" >&2; exit 2 ;; esac
for tool in jq unshare {iptables,ip6tables}-"$backend"{,-restore}; do
    command -v "$tool" >/dev/null || { echo "缺少 $tool" >&2; exit 2; }
done
cd "$(dirname "${BASH_SOURCE[0]}")/.."
parent=$(readlink /proc/self/ns/net)
exec unshare --net -- bash -euo pipefail -s -- "$backend" "$parent" <<'TEST'
[[ $(readlink /proc/self/ns/net) != "$2" ]] || exit 80
umask 077
. lib/00-common.sh
. lib/20-xray-core.sh
. lib/50-nodes.sh
. lib/90-menu.sh
DEPLOY_DIR=$(mktemp -d)
trap 'rm -rf "${DEPLOY_DIR:?}"' EXIT
export XTABLES_LOCKFILE=$DEPLOY_DIR/xtables.lock
CONFIG_DIR=$DEPLOY_DIR/confs STATE_DIR=$DEPLOY_DIR/state BACKUP_DIR=$STATE_DIR/backup NODES_DIR=$DEPLOY_DIR/nodes
XRAY_BIN=$DEPLOY_DIR/bin/xray
HY2_IPTABLES_DIR=$DEPLOY_DIR/firewall HY2_CONF_DIR=$DEPLOY_DIR/conf HY2_INITD_DIR=$DEPLOY_DIR/init
mkdir -p "$CONFIG_DIR" "$NODES_DIR" "$STATE_DIR" "$HY2_IPTABLES_DIR"
_deploy_lock_root() { echo "$DEPLOY_DIR/locks"; }
backend=$1
# 仅在指定的第 N 次删除前返回错误，其余操作交给真实后端。
calls=0 fail_at=0
xt_exec() {
    local tool="$1-$backend"
    shift
    if [[ ${3:-} == -D ]]; then
        calls=$((calls+1))
        if [[ $calls == "$fail_at" ]]; then
            printf '%s' "$calls" > "$DEPLOY_DIR/failed-at"
            return 1
        fi
    fi
    "$tool" "$@"
}
iptables() { xt_exec iptables "$@"; }
ip6tables() { xt_exec ip6tables "$@"; }
dump_nat() {
    for tool in iptables ip6tables; do
        echo "$tool"
        "$tool" -t nat -S
    done
}
printf '%s\n' '{"protocol":"hysteria2","port":443,"hop_ranges":"40000-40003,40200"}' > "$NODES_DIR/a.json"
printf '%s\n' '{"protocol":"hysteria2","port":8443,"hop_ranges":"40300"}' > "$NODES_DIR/b.json"
printf '%s\n' '{"log":{"loglevel":"info"}}' > "$CONFIG_DIR/local.json"
for tool in iptables ip6tables; do
    "$tool" -t nat -N INDEPENDENT
    "$tool" -t nat -A PREROUTING -p udp --dport 40200 -m comment --comment user-rule -j DNAT --to-destination :4430
    "$tool" -t nat -A PREROUTING -p udp --dport 40200 -m comment --comment xray-deploy-hy2-hop-other -j DNAT --to-destination :443
    "$tool" -t nat -A PREROUTING -p tcp --dport 40200 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443
done
dump_nat > "$DEPLOY_DIR/unrelated"
for tool in iptables ip6tables; do
    # 故意在同端口用户规则前插入一条，任意排序或链尾追加都会改变实际优先级。
    "$tool" -t nat -I PREROUTING 1 -p udp --dport 40200 -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination :443
    # 模拟旧持久化文件重复加载同一条规则。回补应保留原份数，重试不再增加。
    for pair in 40000:40003/443 40300/8443 40200/443; do
        "$tool" -t nat -A PREROUTING -p udp --dport "${pair%/*}" -m comment --comment xray-deploy-hy2-hop -j DNAT --to-destination ":${pair#*/}"
    done
done
dump_nat > "$DEPLOY_DIR/initial"
iptables -t nat -S PREROUTING > "$HY2_IPTABLES_DIR/rules.v4"
ip6tables -t nat -S PREROUTING > "$HY2_IPTABLES_DIR/rules.v6"
cp -r "$HY2_IPTABLES_DIR" "$DEPLOY_DIR/persisted"
candidates=$(_hy2_hop_cleanup_candidates)
mapfile -t specs <<< "$candidates"
[[ ${#specs[@]} == 8 ]]
for ((fail_at=1; fail_at<=${#specs[@]}; fail_at++)); do
    calls=0
    if _hy2_cleanup_all_hops > "$DEPLOY_DIR/diag" 2>&1; then exit 3; fi
    [[ $calls == "$fail_at" ]] || { cat "$DEPLOY_DIR/diag"; exit 1; }
    dump_nat > "$DEPLOY_DIR/check"
    diff "$DEPLOY_DIR/initial" "$DEPLOY_DIR/check"
    diff -r "$DEPLOY_DIR/persisted" "$HY2_IPTABLES_DIR"
done
# 卸载和重置的回滚分别只应执行一次，持久化规则不被再次清除。
fail_at=5
calls=0
rm "$DEPLOY_DIR/failed-at"
if _reset_config <<< y > "$DEPLOY_DIR/diag" 2>&1; then exit 6; fi
[[ $(cat "$DEPLOY_DIR/failed-at") == 5 && ! -e $DEPLOY_DIR/.reset-journal.json ]]
dump_nat > "$DEPLOY_DIR/check"
diff "$DEPLOY_DIR/initial" "$DEPLOY_DIR/check"
diff -r "$DEPLOY_DIR/persisted" "$HY2_IPTABLES_DIR"
fail_at=0
calls=0
_hy2_cleanup_all_hops >/dev/null 2>&1
[[ $calls == "${#specs[@]}" ]]
dump_nat > "$DEPLOY_DIR/check"
diff "$DEPLOY_DIR/unrelated" "$DEPLOY_DIR/check"
_hy2_no_hop_rules_persisted || exit 5
for family in 4 6; do
    grep -q user-rule "$HY2_IPTABLES_DIR/rules.v$family"
    grep -q xray-deploy-hy2-hop-other "$HY2_IPTABLES_DIR/rules.v$family"
    grep -q -- '-p tcp' "$HY2_IPTABLES_DIR/rules.v$family"
done
_hy2_restore_hop_rules "${specs[@]}"
_hy2_restore_hop_rules "${specs[@]}"
dump_nat > "$DEPLOY_DIR/check"
diff "$DEPLOY_DIR/initial" "$DEPLOY_DIR/check"
cp "$DEPLOY_DIR/persisted"/rules.v? "$HY2_IPTABLES_DIR/"
# 改用同一 xtables 二进制的两个入口，验证批量增删不冲掉自定义链和其它规则。
unset -f iptables ip6tables
mkdir "$DEPLOY_DIR/tools"
for tool in iptables ip6tables; do
    for suffix in '' -restore; do
        ln -s "$(command -v "$tool-$backend$suffix")" "$DEPLOY_DIR/tools/$tool$suffix"
    done
done
export PATH="$DEPLOY_DIR/tools:$PATH"
_hy2_run_rule_line() { echo "多条规则未走批量提交" >&2; return 1; }
# 同步失败和强杀中断都要经过真实的锁与账本恢复节点、配置及双栈规则。
_init_config_if_empty() {
    _config_write_merged '{"new":{}}' || return 1
    touch "$DEPLOY_DIR/attempted"
    if [ "$failure_mode" = kill ]; then kill -KILL "$BASHPID"; fi
    return 1
}
for failure_mode in error kill; do
    rm -f "$DEPLOY_DIR/attempted"
    if ( _reset_config <<< y ) > "$DEPLOY_DIR/diag" 2>&1; then exit 4; fi
    [[ -f $DEPLOY_DIR/attempted ]]
    if [ "$failure_mode" = kill ]; then
        [[ $(jq -r .phase "$DEPLOY_DIR/.reset-journal.json") == prepared ]]
        _reset_config_recover >> "$DEPLOY_DIR/diag" 2>&1
        _reset_config_recover
    fi
    dump_nat > "$DEPLOY_DIR/check"
    diff "$DEPLOY_DIR/initial" "$DEPLOY_DIR/check"
    diff -r "$DEPLOY_DIR/persisted" "$HY2_IPTABLES_DIR"
    [[ ! -e $DEPLOY_DIR/.reset-journal.json && ! -e $DEPLOY_DIR/.reset-snapshot &&
       -s $NODES_DIR/a.json && -s $NODES_DIR/b.json && -s $CONFIG_DIR/local.json ]]
    grep -q '已回滚到重置前' "$DEPLOY_DIR/diag"
done
echo "PASS - $backend 双栈删除故障、规则顺序和份数、持久化文件及重置中断恢复"
TEST
