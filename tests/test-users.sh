#!/bin/bash
# 仅替换核心/API 与 init，在隔离目录执行生产账本、投影和事务代码。
# shellcheck disable=SC2329,SC2034
set -eu
umask 077
cd "$(dirname "$0")/.."
for m in 00-common 20-xray-core 50-nodes 55-users 56-user-menu 57-user-service 90-menu; do
    . "lib/$m.sh"
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
DEPLOY_DIR=$tmp
STATE_DIR=$tmp/state
CONFIG_DIR=$tmp/confs
BACKUP_DIR=$tmp/backup
NODES_DIR=$tmp/nodes
XRAY_BIN=$tmp/xray
USERS_SOCKET=$tmp/private/api.sock
INIT_SYSTEM=systemd
mkdir "$STATE_DIR" "$CONFIG_DIR" "$NODES_DIR"
printf '#!/bin/bash\ncat /proc/sys/kernel/random/uuid\n' > "$XRAY_BIN"
chmod 700 "$XRAY_BIN"
file=$STATE_DIR/users.json
owner=owner@xd.invalid
one=node.0000000000000001
two=node.0000000000000002
version=26.12.22
test_date=2026-12-29
gen="$(< /proc/sys/kernel/random/boot_id):$$:$(_proc_starttime "$$")"
_deploy_lock_root() { echo "$tmp/locks"; }
# 只控制时钟，时区解析和日期换算仍走生产代码。
date() {
    if [[ $1 != +%F ]]; then command date "$@"
    elif [[ -n ${test_epoch:-} ]]; then command date -d "@$test_epoch" +%F
    else echo "$test_date"; fi
}
_users_instance() { echo "$gen"; }
_xray_current_version() { echo "$version"; }
_users_service_enable() { touch "$tmp/service"; }
_users_service_disable() { rm -f "$tmp/service"; }
_restart_xray_verified() {
    if [ -f "$tmp/fail" ]; then rm "$tmp/fail"; return 1; fi
    if [ -e "$tmp/service" ]; then _users_prepare || return 1; fi
    jq -c '.inbounds | map({key:.tag,value:.settings.clients}) | from_entries' "$CONFIG_DIR/07_inbounds.json" > "$tmp/live"
}
_users_api() {
    local tag=${2#-tag=}
    case "$1" in
        statsquery) cat "$tmp/stats" ;;
        inbounduser) jq --arg t "$tag" '{users:[.[$t][] | {email,level,account:{id}}]}' "$tmp/live" ;;
        rmu)
            # 模拟 CLI 返回 0 但实际上没有删人。
            if [[ $tag == b && -f $tmp/drop ]]; then return 0; fi
            jq --arg t "$tag" --arg m "$3" '.[$t] |= map(select(.email!=$m))' "$tmp/live" > "$tmp/next"
            mv "$tmp/next" "$tmp/live" ;;
        adu)
            jq -s '.[1].inbounds[0] as $i | .[0] | .[$i.tag] += $i.settings.clients' "$tmp/live" - > "$tmp/next"
            mv "$tmp/next" "$tmp/live" ;;
        *) return 1 ;;
    esac
}
deny() { if "$@" >/dev/null 2>&1; then echo "应拒绝 $1 ${2:-}" >&2; exit 1; fi; }
check() { jq -e "$1" "${2:-$file}" >/dev/null || { echo "断言失败 $1" >&2; exit 1; }; }
(
    export TZ=UTC0
    test_epoch=1798646399
    [[ $(_users_today Asia/Shanghai) == 2026-12-30 ]]
    test_epoch=1798646400
    [[ $(_users_today Asia/Shanghai) == 2026-12-31 && $(_users_today UTC) == 2026-12-30 ]]
    [[ $TZ == UTC0 ]]
    deny _users_today '../etc/localtime'
    deny _users_today Asia/Unknown
    deny _users_today 'UTC+8'
    if [[ -f /usr/share/zoneinfo/Europe/London ]]; then
        test_epoch=1782862200  # 2026-06-30 23:30 UTC，伦敦已进入次日
        [[ $(_users_today Europe/London) == 2026-07-01 && $(_users_today UTC) == 2026-06-30 ]]
    fi
)
period_is() {
    jq -ne --arg date "$1" --argjson day "$2" --arg expected "$3" \
        "$_USERS_PERIOD"'{day:$day} | period == $expected' >/dev/null ||
        { echo "账期错误 $1 重置日 $2 预期 $3" >&2; exit 1; }
}
for day in 29 30 31; do
    period_is 2027-02-27 "$day" 2027-01
    period_is 2027-02-28 "$day" 2027-02
    period_is 2028-02-28 "$day" 2028-01
    period_is 2028-02-29 "$day" 2028-02
    period_is "2028-03-$((day-1))" "$day" 2028-02
    period_is "2028-03-$day" "$day" 2028-03
done
period_is 2100-02-28 31 2100-02
period_is 2000-02-28 31 2000-01
period_is 2027-01-30 31 2026-12
for month in 04 06 09 11; do
    period_is "2027-$month-30" 31 "2027-$month"
done
sample() {
    jq -n --arg m "$guest" --arg up "$1" --arg down "$2" '
        {stat:[{name:("user>>>"+$m+">>>traffic>>>uplink"),value:$up},
               {name:("user>>>"+$m+">>>traffic>>>downlink"),value:$down}]}' > "$tmp/stats"
}
echo '{}' > "$tmp/stats"
for tag in a b; do
    id=$one
    if [ "$tag" = b ]; then id=$two; fi
    jq -n --arg tag "$tag" --arg id "$id" --arg u "$(_gen_uuid)" '
        {tag:$tag,id:$id,name:$tag,uuid:$u,port:443,protocol:"vless-tcp-reality-vision",
         share_link:("vless://"+$u+"@example.test:443?type=tcp#"+$tag)}' > "$NODES_DIR/$tag.json"
done
orig=$(jq -sc '{inbounds:map({tag,port,protocol:"vless",streamSettings:{security:"reality"},
    settings:{clients:[{id:.uuid,flow:"xtls-rprx-vision"}]}}),
    policy:{levels:{"0":{bufferSize:16}}},stats:{},outbounds:[]}' "$NODES_DIR"/*.json)
_config_write_merged "$orig"
version=26.11.9
deny _users_change enable "$one"
version=26.12.22
deny _users_configure '{"api":{}}' enable '{}'
deny _users_configure '{"policy":{"levels":{"65534":{}}}}' enable '{}'
touch "$tmp/fail"
deny _users_change enable "$one"
[[ ! -e $file && ! -e $tmp/service ]]
[[ $(jq -Sc . <<< "$orig") == "$(_config_jq -Sc .)" ]]
_users_change enable "$one"
check '.timezone=="Asia/Shanghai" and .day==1'
(
    # 老账本缺少时区时按北京时间读取，不能接受越界的重置日。
    jq 'del(.timezone)' "$file" > "$tmp/legacy"
    STATE_DIR=$tmp
    cp "$tmp/legacy" "$tmp/users.json"
    _users_read | jq -e '.timezone=="Asia/Shanghai"' >/dev/null
    jq '.day=32' "$tmp/legacy" > "$tmp/users.json"
    deny _users_read
)
(
    clear() { :; }
    _press_any_key() { :; }
    _xray_stop_and_verify() { return 1; }
    _uninstall_cloudflared() { touch "$tmp/cf-removed"; }
    deny _uninstall_menu <<< $'3\ny'
    [[ ! -e $tmp/cf-removed ]]
)
deny _xray_users_check_version v26.11.9
deny _users_guard_delete a
_users_guard_delete b
check '.inbounds[1].settings.clients[0].email==null' "$CONFIG_DIR/07_inbounds.json"
_users_change manage "$two"
printf '{bad' > "$NODES_DIR/unrelated.json"
rm "$tmp/service"
_users_change sync
[[ -e $tmp/service ]]
_users_change add 测试 100 "$one"
guest=$(jq -r '.users|keys[]|select(.!="owner@xd.invalid")' "$file")
_users_change grant "$guest" "$two"
(
    _users_apply() { return 1; }
    _users_change limit "$guest" 101
    _users_change limit "$guest" 100
)
deny _users_change grant "$guest" "$two"
deny _users_change delete "$owner"
deny _users_change add 测试 1 "$two"
check '[.users[].ids[]]|unique|length==4'
[[ $(_users_ui_limit <<< 000125.000000001) == 125000000001 ]]
links=$(_users_ui_nodes links "$guest")
for tag in a b; do
    [[ $links != *"$(jq -r .uuid "$NODES_DIR/$tag.json")"* ]]
done
[[ $(grep -c '^vless://' <<< "$links") == 2 ]]
_users_ui_summary "$guest" | grep -q '测试  正常'
rm "$NODES_DIR/unrelated.json"
(
    _users_api() { echo '{"error":"unavailable"}'; }
    deny _users_actual a
    deny _users_idle
    deny _users_change tick
)
bad=$(jq -c '.inbounds[0].settings.clients += [{email:"manual@xd.invalid", level:65534}]' "$CONFIG_DIR/07_inbounds.json")
deny _users_plan "$(_users_read)" "$bad"
sample 30 60
deny _users_idle
_users_change tick
_users_idle
(
    # 同一批计数器反序返回时仍应空闲；单方向变化、回退和核心重启后的空表必须结算。
    _users_api() { jq '.stat |= reverse' "$tmp/stats"; }
    _users_idle
    _users_api() { echo '{}'; }
    deny _users_idle
    # 同名计数器不能被最后一条记录静默覆盖。
    _users_api() { jq '.stat = [.stat[0]+{value:"300"},.stat[]]' "$tmp/stats"; }
    deny _users_idle
    deny _users_change tick
    check '([.users[]|.up+.down]|add)==90'
)
(
    # PID 相同、启动时间不同，即使新进程恰好也用了 90 字节，仍须完整入账一次。
    STATE_DIR=$tmp/restarted
    mkdir "$STATE_DIR"
    jq --arg old "${gen%:*}:0" '.instance=$old | .users[].limit=1000' "$file" > "$STATE_DIR/users.json"
    deny _users_idle
    _users_change tick
    _users_idle
    _users_change tick
    check '([.users[]|.up+.down]|add)==180' "$STATE_DIR/users.json"
)
(
    # 复制账本隔离菜单场景，不改变后续回滚测试的时间线。
    STATE_DIR=$tmp/calendar
    mkdir "$STATE_DIR"
    cp "$file" "$STATE_DIR/users.json"
    file=$STATE_DIR/users.json
    clear() { :; }
    _press_any_key() { :; }
    _users_watch_status() { echo ok; }
    deny _users_change day 0
    deny _users_change day 32
    deny _users_change timezone Invalid/Zone
    _users_menu <<< $'D\n31\nT\nUTC\n0\n' >/dev/null 2>&1
    check '.day==31 and .timezone=="UTC" and .period=="2026-11" and ([.users[]|.up+.down]|add)==90'
    _users_ui_summary | grep -q '31 日 00:00 重置（UTC）'
    test_epoch=1798646400
    _users_change tick
    check '.period=="2026-11"'
    _users_change timezone Asia/Shanghai
    _users_change tick
    check '.period=="2026-12" and ([.users[]|.up+.down]|add)==90'
    unset test_epoch
    test_date=2027-02-27
    _users_change tick
    check '.period=="2027-01"'
    sample 31 62
    _users_change tick
    check '([.users[]|.up+.down]|add)==3'
    test_date=2027-02-28
    _users_change tick
    check '.period=="2027-02" and .day==31 and all(.users[];.up+.down==0)'
    sample 32 63
    _users_change tick
    test_date=2027-03-30
    _users_change tick
    check '.period=="2027-02" and ([.users[]|.up+.down]|add)==2'
    test_date=2027-03-31
    _users_change tick
    check '.period=="2027-03" and all(.users[];.up+.down==0)'
    jq '.timezone="Removed/Zone"' "$file" > "$tmp/changed"
    mv "$tmp/changed" "$file"
    deny _users_change tick
    _users_change timezone UTC
    check '.timezone=="UTC"'
)
sample 30 60
inode=$(stat -c %i "$file")
_users_change tick
[[ $(stat -c %i "$file") == "$inode" ]]
sample 29 80
deny _users_idle
deny _users_change tick
[[ $(stat -c %i "$file") == "$inode" ]]
sample 30 70
touch "$tmp/drop"
deny _users_change tick
check '.pending'
deny _users_idle
check '(.a|length)==1 and (.b|length)==2' "$tmp/live"
rm "$tmp/drop"
# 统计倒退时仍重试已入账的撤权，不改游标。
sample 29 70
deny _users_change tick
check '.pending==false and ([.users[].last.up]|add)==30'
check '(.a|length)==1 and (.b|length)==1' "$tmp/live"
sample 30 70
(
    _users_disk() { return 1; }
    deny _users_change toggle "$owner"
)
check '.pending'
check '(.a+.b)==[]' "$tmp/live"
_users_change tick
check '.pending==false'
_config_write_merged "$orig"
_users_prepare
check 'all(.inbounds[];.settings.clients==[])' "$CONFIG_DIR/07_inbounds.json"
_users_change day 12
test_date=2027-01-11
_users_change tick
check '.period=="2026-12"'
test_date=2027-01-12
_users_change tick
check '.period=="2027-01" and all(.users[];.up+.down==0)'
check '(.a|length)==1 and .a[0].email!="owner@xd.invalid"' "$tmp/live"
sample 31 72
(
    # 只让 stop 经过真实核心锁与补采逻辑，不操作宿主机服务。
    systemctl() { [[ $1 == stop && $2 == xray ]]; }
    mkdir -p "$tmp/private"
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$USERS_SOCKET"
    _manage_xray stop
    check '[.users[]|.up+.down]|add==3'
)
_users_change tick
check '[.users[]|.up+.down]|add==3'
gen=second
sample 45 95
_users_change tick
check '[.users[]|.up+.down]|add==143'
_users_change reset "$guest"
_users_change tick
check 'all(.users[];.up+.down==0)'
_users_change revoke "$guest" "$two"
_users_change release "$two"
_users_change delete "$guest"
touch "$tmp/fail"
deny _users_change disable
[[ -e $file && -e $tmp/service ]]
_users_prepare
_config_write_merged "$orig"
echo '{"error":"offline"}' > "$tmp/stats"
_users_change disable
[[ ! -e $file && ! -e $tmp/service ]]
[[ $(jq -Sc . <<< "$orig") == "$(_config_jq -Sc .)" ]]
(
    # 账期切换且核心未重启时，上次采样后的增量记入新账期。增量为 0 仍从 0 开始；超额必须停用。
    test_date=2027-01-01
    _users_instance() { echo 'gen:1:1'; }
    _users_api() { cat "$tmp/reset-stats"; }
    stats_at() {
        jq -n --argjson up "$1" '{stat:[
            {name:"user>>>owner@xd.invalid>>>traffic>>>uplink",value:$up},
            {name:"user>>>owner@xd.invalid>>>traffic>>>downlink",value:0}]}' > "$tmp/reset-stats"
    }
    book=$(jq -nc '{
        version:1,day:1,timezone:"UTC",period:"2026-12",pending:false,instance:"gen:1:1",
        nodes:{"node.0000000000000001":{original:{id:"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}}},
        users:{"owner@xd.invalid":{name:"owner",enabled:true,limit:1000,up:100,down:0,
            last:{up:100,down:0},
            ids:{"node.0000000000000001":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}}}}')
    stats_at 100
    out=$(_users_sample "$book") || exit 1
    jq -e '.period=="2027-01" and .pending==false and .users["owner@xd.invalid"].up==0 and .users["owner@xd.invalid"].last.up==100' <<<"$out" >/dev/null
    stats_at 500
    out=$(_users_sample "$book") || exit 1
    jq -e '.period=="2027-01" and .pending==false and .users["owner@xd.invalid"].up==400 and .users["owner@xd.invalid"].last.up==500' <<<"$out" >/dev/null
    book=$(jq '.users["owner@xd.invalid"].up=900 | .users["owner@xd.invalid"].last.up=900' <<<"$book")
    stats_at 5000
    out=$(_users_sample "$book") || exit 1
    jq -e '.period=="2027-01" and .pending==true and .users["owner@xd.invalid"].up==4100 and .users["owner@xd.invalid"].last.up==5000 and (.users["owner@xd.invalid"] | .enabled and (.limit==0 or .up+.down < .limit) | not)' <<<"$out" >/dev/null
)
echo 'PASS - 可选用户托管、跨节点计费、热更新复核、月度恢复和回滚'
