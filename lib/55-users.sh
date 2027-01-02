#!/bin/bash
# 共享用户。以账本为准，配置只保存当前允许连接的用户。
# 普通采样和菜单复用 config → core 锁。启动钩子不能再等发起重启的锁。
USERS_SOCKET=/run/xray-deploy-users/api.sock

_users_api() {
    local method=$1; shift
    "$XRAY_BIN" api "$method" --server="unix://$USERS_SOCKET" -t 2 "$@"
}

_users_instance() {
    local id
    [ -S "$USERS_SOCKET" ] || return 1
    id=$(_users_core_identity) || return 1
    printf '%s:%s' "$(< /proc/sys/kernel/random/boot_id)" "$id"
}

# 时区只作用于本次日期读取，不修改服务器或调用者的 TZ。
_USERS_DEFAULT_ZONE=Asia/Shanghai
_users_zone() {
    local zone=$1 file="/usr/share/zoneinfo/$1" magic
    [ "${#zone}" -le 128 ] || return 1
    case "$zone" in
        UTC) printf UTC0; return ;;
        Asia/Shanghai)
            # 精简 Alpine 可能没有 tzdata。POSIX 时区的偏移符号与 UTC 偏移相反。
            if [ ! -f "$file" ]; then printf CST-8; return; fi ;;
    esac
    # 拒绝任意路径和 POSIX 表达式，避免 date 将无效时区静默当成 UTC。
    [[ $zone =~ ^[A-Za-z_]+(/[A-Za-z0-9_+-]+)+$ && -f $file ]] || return 1
    IFS= read -r -N 4 magic < "$file" && [[ $magic == TZif ]] || return 1
    printf '%s' "$zone"
}

_users_today() {
    local zone
    zone=$(_users_zone "$1") || { _error "账期时区不可用，请检查时区名称和 tzdata"; return 1; }
    TZDIR=/usr/share/zoneinfo TZ="$zone" date +%F
}
_USERS_JQ='
    def uint: type == "number" and . >= 0 and . == floor and . <= 9007199254740991;
    def uuid: type == "string" and test("^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\\z");
    def user_email: .=="owner@xd.invalid" or (type=="string" and startswith("u") and endswith("@xd.invalid")
        and (ltrimstr("u")|rtrimstr("@xd.invalid")|uuid));
    def managed: .level==65534 and (.email|user_email);
    def node_id: type == "string" and test("^node\\.[a-f0-9]{16}\\z");
    def reality: .protocol=="vless-tcp-reality-vision" or .protocol=="vless-xhttp-reality";
    def active: .enabled and (.limit==0 or .up+.down < .limit);'
_USERS_PERIOD='def period:
        ($date | split("-") | map(tonumber)) as $d |
        $d[0] as $y | $d[1] as $m |
        (if $m == 2 then
           if ($y%400 == 0 or ($y%4 == 0 and $y%100 != 0)) then 29 else 28 end
         elif ([4,6,9,11] | index($m)) != null then 30 else 31 end) as $last |
        if $d[2] >= ([.day,$last] | min) then $date[:7]
        elif $d[1] == 1 then "\($d[0]-1)-12"
        else $date[:5] + (("0"+(($d[1]-1)|tostring))[-2:]) end;'

_users_read() {
    jq -ces --arg default_zone "$_USERS_DEFAULT_ZONE" "$_USERS_JQ"'
      select(length == 1) | .[0] |
      if has("timezone") then . else .timezone=$default_zone end | . as $s |
      select(.timezone | type=="string" and test("^[A-Za-z0-9_+/-]{1,128}\\z")) |
      select(.version == 1 and (.day | uint and . >= 1 and . <= 31)
        and (.period | test("^[0-9]{4}-(0[1-9]|1[0-2])\\z")) and (.pending | type == "boolean")
        and ((has("instance")|not) or (.instance|type=="string" and length>0))
        and (.nodes | type == "object" and length > 0)
        and (.users | type == "object" and has("owner@xd.invalid"))
        and all(.nodes | to_entries[];
            (.key | node_id) and (.value.original.id | uuid)
            and (.value.original | keys-["id","flow"]==[])
            and $s.users["owner@xd.invalid"].ids[.key] == .value.original.id)
        and all(.users | to_entries[];
            (.key|user_email)
            and (.value | (.name|type=="string") and (.enabled | type == "boolean") and (.limit | uint)
                and (.up | uint) and (.down | uint) and (.ids | type == "object")
                and (if $s.instance then (.last.up|uint) and (.last.down|uint) else (has("last")|not) and .up+.down==0 end)
                and all(.ids | to_entries[]; $s.nodes[.key] != null and (.value | uuid)))))
    ' "$STATE_DIR/users.json" || { _error "共享用户账本无效，已停止操作"; return 1; }
}

# StatsService 返回顺序不固定，按名称匹配；未建立的计数器视为零。
_USERS_COUNTERS='
    def counters:
      select(length==2) | .[1] | select(.=={} or (.stat|type=="array")) |
      reduce .stat[]? as $s ({};
        if ($s.name|type)!="string" or has($s.name) then error("用户计数器名称无效或重复")
        else .[$s.name]=($s | if has("value") then (.value|tonumber) else 0 end) end);
    def bytes($m;$k): .["user>>>"+$m+">>>traffic>>>"+$k+"link"] // 0;'

# 单次读取所有用户，不清零核心计数器。跨进程从零起算，同一进程倒退则拒绝记账。
# 同一核心跨过账期时，上次采样之后尚未入账的增量记入新账期；计数器没动则新账期从零开始。
_users_sample() {
    local before stats today zone
    before=$(_users_instance) || return 1
    stats=$(_users_api statsquery -pattern 'user>>>') || return 1
    [ "$before" = "$(_users_instance)" ] || return 1
    zone=$(jq -er .timezone <<< "$1") || return 1
    today=$(_users_today "$zone") || return 1
    printf '%s\n' "$1" "$stats" | jq -ces --arg gen "$before" --arg date "$today" "$_USERS_JQ$_USERS_PERIOD$_USERS_COUNTERS"'
      counters as $raw |
      .[0] | (.instance == $gen) as $same |
      period as $p | ($p > .period) as $reset |
      if $reset then .period=$p else . end |
      .instance=$gen | .pending=(.pending or ($same|not)) |
      reduce (.users | keys[]) as $m (.;
        (.users[$m] | active) as $was |
        .users[$m] |= (
          reduce ["up","down"][] as $k (.;
            ($raw|bytes($m;$k)) as $cur |
            (if $same then .last[$k] // 0 else 0 end) as $prev |
            if ($cur|uint|not) or $cur < $prev then error("用户计数器无效、回退或缺失") else
              .[$k]=((if $reset then 0 else .[$k] end) + ($cur-$prev)) |
              if (.[$k]|uint|not) then error("累计流量超出精确计量范围") else . end |
              .last[$k]=$cur
            end)
        ) |
        if $was != (.users[$m] | active) then .pending=true else . end)
    '
}

# 所有用户修改均在锁内按稳定 ID 复核，新增授权才发新 UUID。
_users_edit() {
    local book=$1 op=$2 a=${3:-} b=${4:-} c=${5:-} uuid="" email="" today
    case "$op" in
        add) email="u$(_gen_uuid)" || return 1; email="${email,,}@xd.invalid" ;;
        grant|delete|toggle|revoke|limit|reset|day|timezone|sync) ;;
        *) return 1 ;;
    esac
    if [[ $op == add || $op == grant ]]; then uuid=$(_gen_uuid) || return 1; fi
    # 先按旧规则结算，再按新规则定位本期，保留已用流量。
    case "$op" in
        day) today=$(_users_today "$(jq -er .timezone <<< "$book")") || return 1 ;;
        timezone) today=$(_users_today "$a") || return 1 ;;
        *) today="" ;;
    esac
    jq -ce --arg op "$op" --arg a "$a" --arg b "$b" --arg c "$c" --arg id "${uuid,,}" \
        --arg email "$email" --arg date "$today" "$_USERS_JQ$_USERS_PERIOD"'
      def bytes: select(test("^[0-9]{1,16}$")) | tonumber | select(. <= 9007199254740991);
      def grants: [.users | to_entries[] | select(.value|active) | [.key,.value.ids]];
      grants as $before |
      if $op=="sync" then .pending=true
      elif $op=="day" then
        .day=($a|bytes|select(. >= 1 and . <= 31)) |
        .period=period
      elif $op=="timezone" then .timezone=$a | .period=period
      elif $op=="add" then
        select(.nodes[$c] and (.users[$email]|not)
          and ($a | length>0 and length<=64 and (test("[[:cntrl:]]")|not))
          and all(.users[]; .name != $a)) |
        .users[$email]={name:$a,limit:($b|bytes),up:0,down:0,last:{up:0,down:0},enabled:true,ids:{($c):$id}}
      else
        select(.users[$a]) |
        if $op=="limit" then .users[$a].limit=($b|bytes)
        elif $op=="toggle" then .users[$a].enabled |= not
        elif $op=="reset" then .users[$a] += {up:0,down:0}
        elif $a=="owner@xd.invalid" then empty
        elif $op=="delete" then del(.users[$a])
        elif $op=="grant" then select(.nodes[$b] and (.users[$a].ids[$b]|not)) | .users[$a].ids[$b]=$id
        elif $op=="revoke" then select(.users[$a].ids[$b]) | del(.users[$a].ids[$b])
        else empty end
      end | .pending=(.pending or grants!=$before)
    ' <<< "$book"
}

# 端口事务回滚时也要能根据旧 tag 找到同一节点。单个无关节点损坏时，
# 逐文件读取，其余节点仍能计费；受管节点缺失或歧义由 _users_plan 拒绝。
_users_metadata() {
    local f files=() batch
    for f in "$NODES_DIR"/*.json "$NODES_DIR"/*.json.porttxn; do
        [ -f "$f" ] && files+=("$f")
    done
    [ "${#files[@]}" -gt 0 ] || { echo '[]'; return 0; }
    local filter='[.[] | objects | if .kind=="reality" then .old,.new else . end |
        select(.id and .tag) | {id,tag,uuid,protocol,port,name,share_link}] | unique'
    if batch=$(jq -cs "$filter" "${files[@]}" 2>/dev/null); then
        printf '%s' "$batch"
    else
        for f in "${files[@]}"; do
            jq -cs 'select(length==1) | .[0]' "$f" 2>/dev/null || :
        done | jq -cs "$filter"
    fi
}

# 仅接管模板生成的单用户 Reality 节点，拒绝已有的手工用户、策略或 API 冲突。
_users_enroll() {
    local meta
    meta=$(_users_metadata) || return 1
    printf '%s\n' "$1" "$2" "$meta" | jq -ces --arg id "$3" "$_USERS_JQ"'
        .[0] as $s | .[1] as $cfg |
        (.[2] | map(select(.id==$id)) | select(length==1) | .[0]) as $n |
        select(($id|node_id) and ($s.nodes[$id]|not) and ($n|reality)) |
        ($cfg.inbounds | map(select(.tag==$n.tag)) | select(length==1) | .[0]) as $i |
        $i.settings.clients[0] as $o |
        select($i.protocol=="vless" and $i.streamSettings.security=="reality"
          and $i.port==$n.port and ($i.settings.clients|length)==1
          and $o.id==$n.uuid and ($o.id|uuid)
          and (($o | keys)-["id","flow"] | length)==0) |
        $s | .nodes[$id]={original:$o} | .users["owner@xd.invalid"].ids[$id]=$o.id
    '
}

# 输出仅受管入站的新名单（包括空名单）。不可按 tag 猜身份或把陌生客户端覆盖掉。
_users_plan() {
    local meta
    meta=$(_users_metadata) || return 1
    printf '%s\n' "$1" "$2" "$meta" | jq -ces --arg release "${3:-}" "$_USERS_JQ"'
      .[0] as $s | .[1].inbounds as $ins | .[2] as $meta |
      [ $s.nodes | to_entries[] | .key as $id | .value.original as $o |
        [ $meta[] | select(.id==$id and .uuid==$o.id) as $n |
          $ins[] | select(.tag==$n.tag and .port==$n.port and .protocol=="vless"
                         and .streamSettings.security=="reality") ] |
        if length!=1 then error("托管节点与配置不一致") else .[0] end |
        .tag as $tag |
        if ([$ins[] | select(.tag==$tag)] | length)!=1 then error("托管入站 tag 重复") else . end |
        if any(.settings.clients[]; . != $o and (managed|not))
        then error("托管节点存在未知客户端") else . end |
        {tag,port,listen,clients:
          (if $release=="all" or $release==$id then [$o] else
            [ $s.users | to_entries[] | select(.value.ids[$id] and (.value|active)) |
              $o + {email:.key,id:.value.ids[$id],level:65534} ]
           end)}
      ] | if (map(.tag)|unique|length)!=length or any(.[];
          (.clients|map(.id)|unique|length)!=(.clients|length))
        then error("重复的用户或入站") else . end |
      map(.tag) as $tags |
      if any($ins[]; (.tag as $t | ($tags|index($t))==null) and
          any(.settings.clients[]?; .level==65534 or ((.email // "")|ascii_downcase|user_email)))
      then error("未托管入站与共享用户或策略冲突，请核对配置") else . end
    '
}

_users_project() {
    printf '%s\n' "$1" "$2" | jq -ces '
        .[1] as $plan | .[0] |
        reduce $plan[] as $p (.; (.inbounds[] | select(.tag==$p.tag) | .settings.clients)=$p.clients)'
}

# 正常运行仅在有效授权变化时写一个片段。启动前同样执行，不能让旧备份复活超额用户。
_users_disk() {
    local conf=$1 plan=$2 target="$CONFIG_DIR/07_inbounds.json" projected
    projected=$(_users_project "$conf" "$plan") || return 1
    if [[ $conf != "$projected" ]]; then
        _atomic_write_json "$target" "$projected" || return 1
    fi
}

_users_prepare() {
    local book conf restored plan
    _xray_users_check_version "$(_xray_current_version)" || return 1
    book=$(_users_read) || return 1
    conf=$(_config_jq -c .) || return 1
    restored=$(_users_configure "$conf" prepare "$book") || {
        _error "用户管理 API 或策略冲突，已阻止未计量启动"; return 1;
    }
    plan=$(_users_plan "$book" "$restored") || return 1
    if [[ $conf != "$restored" ]]; then
        restored=$(_users_project "$restored" "$plan") || return 1
        _config_write_merged "$restored"
        return $?
    fi
    conf=$(_users_inbounds) || return 1
    _users_disk "$conf" "$plan"
}

_users_inbounds() {
    jq -ce 'select(keys==["inbounds"] and (.inbounds|type=="array"))' "$CONFIG_DIR/07_inbounds.json"
}

# rmu/adu 的退出码不能证明成功。直接读 validator，按 email 和 UUID 双重核验。
_users_actual() {
    local data
    data=$(_users_api inbounduser -tag="$1") || return 1
    jq -ces 'select(length==1) | .[0] | select(.=={} or (.users|type=="array")) |
        [.users[]? | {email,id:.account.id,level}] | sort_by(.email)' <<< "$data"
}

_users_sync_node() {
    local node=$1 tag actual want remove email add
    tag=$(jq -er '.tag' <<< "$node") || return 1
    actual=$(_users_actual "$tag") || return 1
    want=$(jq -c '[.clients[]|{email,id,level}] | sort_by(.email)' <<< "$node") || return 1
    [[ $actual != "$want" ]] || return 0
    remove=$(printf '%s\n' "$actual" "$want" | jq -sr "$_USERS_JQ"'
        (.[0]-.[1])[] | if managed then .email else error("未知用户") end') || return 1
    while IFS= read -r email; do
        [ -n "$email" ] || continue
        # 单人失败仍继续撤销其他用户，最后统一读取实际名单判定。
        _users_api rmu -tag="$tag" "$email" >/dev/null || :
    done <<< "$remove"
    add=$(printf '%s\n' "$node" "$actual" | jq -cs '
        .[1] as $have | .[0] |
        [.clients[] | select(({email,id,level} as $u | $have|index($u)) == null)] as $new |
        if ($new|length)>0 then {inbounds:[{tag,listen,port,protocol:"vless",
           settings:{decryption:"none",clients:$new}}]} else empty end') || return 1
    if [ -n "$add" ]; then
        _users_api adu stdin: <<< "$add" >/dev/null || :
    fi
    actual=$(_users_actual "$tag") && [[ $actual == "$want" ]]
}

_users_apply() {
    local book=$1 conf plan rows node rc=0
    conf=$(_users_inbounds) || return 1
    plan=$(_users_plan "$book" "$conf") || return 1
    # 账本已持久化。片段写入失败时仍要执行断流，保留 pending 供下轮修复。
    _users_disk "$conf" "$plan" || rc=1
    rows=$(jq -c '.[]' <<< "$plan") || return 1
    while IFS= read -r node; do
        _users_sync_node "$node" || rc=1
    done <<< "$rows"
    [ "$rc" = 0 ] || return 1
    _meta_update "$STATE_DIR/users.json" '.pending=false' -c
}

# 调用方持有核心锁。账本、用量游标和待同步状态一起落盘，禁止清零核心计数器。
_users_save_sample() {
    [[ $1 == "$2" ]] || _atomic_write_json "$STATE_DIR/users.json" "$2"
}

# 脚本主动停止或重启前补采尾量。只更新账本，不在核心锁内反向申请配置锁。
_users_checkpoint() {
    local old book
    [ -S "$USERS_SOCKET" ] || return 0
    old=$(_users_read) && book=$(_users_sample "$old") && _users_save_sample "$old" "$book"
}

_users_configure() {
    local conf=$1 op=$2 book=$3
    printf '%s\n' "$conf" "$book" | jq -ces --arg op "$op" --arg socket "$USERS_SOCKET,0600" '
      .[1] as $s | .[0] |
      {tag:"xd-api",listen:$socket,services:["StatsService","HandlerService"]} as $api |
      if $op=="enable" or $op=="prepare" then
        select(all(.inbounds[],.outbounds[]?; .tag!="xd-api")) |
        if $op=="enable" then
          select((has("api")|not) and (.policy.levels["65534"]==null))
        else
          select((.api==null or .api==$api) and (.policy.levels["65534"] |
            .==null or (.statsUserUplink==true and .statsUserDownlink==true)))
        end |
        .api=$api | .stats //= {} |
        .policy.levels["65534"] //= ((.policy.levels["0"] // {})+{statsUserUplink:true,statsUserDownlink:true})
      elif $op=="disable" then
        # 上次关闭可能在写回配置后被中断，允许幂等重试，保留外部 API。
        select(.api==null or .api==$api) | del(.api,.policy.levels["65534"]) |
        if .policy.levels=={} and ($s.hadLevels|not) then del(.policy.levels) else . end |
        if .policy=={} and ($s.hadPolicy|not) then del(.policy) else . end |
        if .stats=={} and ($s.hadStats|not) then del(.stats) else . end
      else . end'
}

_users_publish() {
    local op=$1 book=$2 conf=$3
    if [[ $op == manage ]]; then
        _atomic_write_json "$STATE_DIR/users.json" "$book" || return 1
    fi
    _config_write_merged "$conf" || return 1
    if [[ $op == disable ]]; then _users_service_disable || return 1; fi
    # 撤出节点先恢复原凭据，避免中断后账本已删除节点而配置还留着共享用户。
    if [[ $op == release ]]; then _atomic_write_json "$STATE_DIR/users.json" "$book" || return 1; fi
    _restart_xray_verified || return 1
    if [[ $op == disable ]]; then
        rm -f "$STATE_DIR/users.json" || return 1
        rmdir "${USERS_SOCKET%/*}" 2>/dev/null || :
    else
        local sampled
        sampled=$(_users_sample "$book") && _users_save_sample "$book" "$sampled" && _users_apply "$sampled"
    fi
}

# 托管范围变更涉及原始无 email 的凭据，因此走现有备份、重启和回滚流程。
_users_topology() {
    # 范围变更已在持锁后采样，发布和回滚时禁止用即将替换的进程更新新账本。
    # shellcheck disable=SC2034
    local XD_USERS_PUBLISH=1
    local op=$1 book=$2 id=${3:-} old=$2 conf plan release="" file="$STATE_DIR/users.json"
    conf=$(_config_merged) || return 1
    if [[ $op == enable ]]; then
        [[ ! -e $file && ! -L $file ]] || return 1
        local today
        today=$(_users_today "$_USERS_DEFAULT_ZONE") || return 1
        book=$(jq -ce --arg date "$today" --arg zone "$_USERS_DEFAULT_ZONE" '
          {version:1,day:1,timezone:$zone,period:$date[:7],pending:true,hadStats:has("stats"),hadPolicy:has("policy"),
           hadLevels:(.policy|.!=null and has("levels")),nodes:{},
           users:{"owner@xd.invalid":{name:"本人",limit:0,enabled:true,up:0,down:0,ids:{}}}}' <<< "$conf") || return 1
    fi
    conf=$(_users_configure "$conf" "$op" "$book") || {
        _error "API、用户标识或策略与托管配置冲突，未覆盖"; return 1;
    }
    case "$op" in
        enable|manage)
            book=$(_users_enroll "$book" "$conf" "$id") || {
                _error "请选择未托管且凭据与元数据一致的单用户 VLESS Reality 节点"; return 1;
            } ;;
        release) release=$id ;;
        disable) release=all ;;
    esac
    plan=$(_users_plan "$book" "$conf" "$release") || return 1
    conf=$(_users_project "$conf" "$plan") || return 1
    if [[ $op == release ]]; then
        book=$(jq -ce --arg id "$id" 'select(.nodes[$id] and (.nodes|length)>1) |
            del(.nodes[$id],.users[].ids[$id])' <<< "$book") || { _error "最后一个节点请直接关闭用户管理"; return 1; }
    fi
    _backup_config || return 1
    if [[ $op == enable ]]; then
        _atomic_write_json "$file" "$book" || return 1
        if ! _users_service_enable; then
            if _users_service_disable; then rm -f "$file"; fi
            return 1
        fi
    fi
    if _users_publish "$op" "$book" "$conf"; then return 0; fi
    _error "托管变更失败，正在恢复配置及服务"
    if [[ $op == enable ]]; then
        if ! _users_service_disable || ! rm -f "$file"; then _error "撤销服务失败，请检查用户管理服务"; return 1; fi
    else
        _atomic_write_json "$file" "$old" || return 1
        if [[ $op == disable ]]; then _users_service_enable || return 1; fi
    fi
    if ! _restore_config || ! _restart_xray_verified; then _error "回滚未完成，请检查配置备份与运行状态"; fi
    return 1
}

_users_locked() {
    local op=$1 old book source_book
    _txn_allow_config_write || return 1
    if [[ $op == enable ]]; then
        [[ $INIT_SYSTEM == systemd || $INIT_SYSTEM == openrc ]] || { _error "用户管理需要 systemd 或 OpenRC"; return 1; }
        _xray_version_at_least "$(_xray_current_version)" 26.12.22 || { _error "强制断开要求 Xray 26.12.22 或更新版本"; return 1; }
        _users_topology enable "" "$2"
        return $?
    fi
    old=$(_users_read) || return 1
    if [[ $op == sync ]]; then _users_service_enable || return 1; fi
    source_book=$old
    # 如果系统卸载了原时区数据，允许通过菜单修复。保留用量和游标，仍须成功采样。
    if [[ $op == timezone ]] && ! _users_zone "$(jq -er .timezone <<< "$old")" >/dev/null; then
        source_book=$(_users_edit "$old" "$@") || return 1
    fi
    if ! book=$(_users_sample "$source_book"); then
        # 统计与授权是独立 API。读数异常不能阻止已落盘的撤权，也不能推进游标。
        if [[ $op == disable ]]; then
            book=$old
        else
            if jq -e '.pending' <<< "$old" >/dev/null; then
                _users_apply "$old" || _error "用户授权仍待同步"
            fi
            _error "无法安全读取用户统计，本次未结算"
            return 1
        fi
    fi
    case "$op" in
        manage|release|disable) _users_topology "$op" "$book" "${2:-}"; return $? ;;
        tick) ;;
        *) book=$(_users_edit "$book" "$@") || { _error "操作无效，请检查用户、节点和额度"; return 1; } ;;
    esac
    # 先持久化含游标的目标状态。热更新失败或中途退出，下一轮继续核对。
    _users_save_sample "$old" "$book" || return 1
    if jq -e '.pending' <<< "$book" >/dev/null; then
        _users_apply "$book" || { _error "账本已保存，授权尚未全部生效，将自动重试"; return 1; }
    fi
    return 0
}

_users_change() {
    _config_edit_preflight "管理共享用户" || return 1
    _with_config_lock _with_config_write_barrier _users_locked "$@"
}

# 只读探测，不用锁外读数记账。任一计数变化、待同步或查询失败均走原持锁路径。
_users_idle() {
    local stats id
    stats=$(_users_api statsquery -pattern 'user>>>') || return 1
    id=$(jq -ers "$_USERS_COUNTERS"'
      counters as $raw | .[0] |
      select(.pending==false and all(.users|to_entries[];
        .key as $m | .value.last.up==($raw|bytes($m;"up")) and .value.last.down==($raw|bytes($m;"down")))) |
      .instance
    ' "$STATE_DIR/users.json" - <<< "$stats") || return 1
    # socket 可能在 stat 和查询之间重建，新进程读数恰好相等也要从零结算。
    [[ $id == "$(< /proc/sys/kernel/random/boot_id):"* ]] || return 1
    id=${id#*:}
    _xd_pid_unchanged "${id%:*}" "${id#*:}"
}

_users_watch() {
    local delay=5 entry stamp last_stamp="" now file="$STATE_DIR/users.json"
    entry=$(stat -c '%d:%i:%z' "$SELF_PATH") || return 1
    while [ -f "$file" ]; do
        # 安装器更新后重新走入口的发布锁，避免常驻进程一直运行旧版逻辑。
        stamp=$(stat -c '%d:%i:%z' "$SELF_PATH" "$file" "$USERS_SOCKET" 2>/dev/null) || last_stamp=""
        if [[ ${stamp%%$'\n'*} != "$entry" ]]; then
            exec "$SELF_PATH" users-watch
        fi
        if [ ! -S "$USERS_SOCKET" ]; then
            last_stamp=""
            sleep 5 || return 1
            continue
        fi
        # 账本、核心 socket 或分钟变化均须完整检查，跨午夜也能在下一轮重置。
        printf -v now '%(%s)T' -1
        stamp+=":$((now / 60))"
        if [[ $stamp == "$last_stamp" ]] && _users_idle; then
            : # 维持上次的检查间隔，低余额用户即使空闲也每秒探测。
        elif _users_change tick; then
            last_stamp=$stamp
            delay=5
            if jq -e 'any(.users[]; .enabled and .limit > .up+.down and .limit-.up-.down <= 1000000000)' \
                "$file" >/dev/null; then delay=1; fi
        else
            last_stamp=""
            delay=1
        fi
        sleep "$delay" || return 1
    done
}

_users_guard_delete() {
    local tag id
    for tag in "$@"; do
        id=$(jq -r '.id // ""' "$NODES_DIR/$tag.json") || return 1
        if ! jq -e --arg id "$id" '(.nodes|type=="object") and .nodes[$id]==null' "$STATE_DIR/users.json" >/dev/null; then
            _error "请先在用户管理中解除节点托管: $tag"; return 1
        fi
    done
}
