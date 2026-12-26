#!/bin/bash
# lib/56-user-menu.sh — 用户管理。菜单只读账本，所有变更交给 _users_change。

_users_ui_limit() {
    local gb fraction bytes
    read -rp "  每月限额 (GB，可填小数，0 不限，回车取消): " gb || return 1
    [ -n "$gb" ] || return 1
    [[ "$gb" =~ ^([0-9]+)(\.([0-9]{1,9}))?$ ]] || {
        _warn "请输入非负数，最多 9 位小数 (1 GB = 1000000000 字节)"
        return 1
    }
    # 拼接十进制字节数，避免浮点舍入及前导零被解释为八进制。
    fraction="${BASH_REMATCH[3]:-}000000000"
    bytes="${BASH_REMATCH[1]}${fraction:0:9}"
    bytes="${bytes#"${bytes%%[!0]*}"}"
    if [ "${#bytes}" -gt 16 ] || [ "${bytes:-0}" -gt 9007199254740991 ]; then
        _warn "限额不能超过 9007199.254740991 GB"
        return 1
    fi
    printf '%s' "${bytes:-0}"
}

_users_ui_confirm() {
    local answer
    read -rp "  $1 [y/N]: " answer && [[ "$answer" == [yY] ]]
}

_users_ui_apply() {
    _users_change "$@" || return 1
    _success "操作成功"
}

# 同一次读取生成列表和序号对应的 email。指定 email 时只显示该用户的详情。
_users_ui_summary() {
    local book
    book=$(_users_read) || return 1
    jq -er --arg email "${1:-}" "$_USERS_JQ"'
        def gb:
            ((. / 1000000000 | floor | tostring) + "." +
             ((. % 1000000000 + 1000000000 | tostring)[1:])) | sub("\\.0+$|0+$"; "");
        if $email == "" then
            "  账期 \(.period)  |  每月 \(.day) 日 00:00 重置（\(.timezone)）  |  托管 \(.nodes | length) 个节点" +
            (if .pending then "  |  待同步，请按 S 重试" else "" end)
          else empty end,
          (.users | to_entries[] | select($email == "" or .key == $email)
           | .key as $key | .value
           | (.up + .down) as $used
           | (if .enabled == false then "人工停用"
              elif active then "正常" else "超额" end) as $status
           | (if .limit == 0 then "不限" else (.limit | gb) + " GB" end) as $limit
           | (if $email == "" then $key + "\t" else "  " end) +
             "\(.name | gsub("[[:cntrl:]]"; " "))  \($status)  \($used | gb) GB / \($limit)  \(.ids | length) 个节点" +
             (if $email == "" then "" else "\n  上传 \(.up | gb) GB  下载 \(.down | gb) GB  |  \($key)" end))
    ' <<< "$book"
}

# 只用稳定 ID 关联账本与元数据。选择列表不带凭据，链接也在 jq 内完成替换后才输出。
_users_ui_nodes() {   # <动作> [email]
    local book="$STATE_DIR/users.json" meta
    [ "$1" != enable ] || book=/dev/null
    meta=$(_users_metadata) || return 1
    jq -r --slurpfile ledger "$book" --arg action "$1" --arg email "${2:-}" "$_USERS_JQ"'
        def link($book; $user):
            .id as $id | $user.ids[$id] as $uid | $book.nodes[$id].original.id as $original
            | .share_link as $link
            | select(($uid | uuid) and ($original | uuid) and ($link | type == "string"))
            | select($book.users["owner@xd.invalid"].ids[$id] == $original and (.uuid // $original) == $original)
            | ("vless://" + $original + "@") as $prefix
            | select($link | startswith($prefix))
            | ($link | ltrimstr($prefix)) as $rest
            | select($rest | test("^[^/?#]+:[0-9]+([?][^#]*)?(#[^#]*)?\\z") and (test("[@[:space:][:cntrl:]]") | not))
            | "vless://" + $uid + "@" + $rest +
              (if $rest | contains("#") then "-" else "#" end) + ($user.name | @uri)
            # 同时拦截错绑 UUID 和查询串、备注中夹带的其他用户凭据。
            | ascii_downcase as $out
            | select(all($book.users | to_entries[] | select(.key != $email) | .value.ids[] | select(uuid);
                         ascii_downcase as $other | $out | contains($other) | not));

        ($ledger[0] // {}) as $book | $book.users[$email] as $user
        | select($action == "enable" or ($ledger | length) == 1)
        | group_by(.id)[] | select(length == 1) | .[0]
        | select((.id | node_id) and reality)
        | .id as $id
        | select(if $action == "enable" or $action == "manage" then $book.nodes[$id] == null
                 elif $book.nodes[$id] == null then false
                 elif $action == "grant" then $user.ids[$id] == null
                 elif $action == "revoke" or $action == "links" then $user.ids[$id] != null
                 else true end)
        | if $action == "links" then link($book; $user)
          else .id + "  " + ("\(.name // .tag // "")  \(.protocol)  端口 \(.port // "-")" | gsub("[[:cntrl:]]"; " ")) end
    ' <<< "$meta" 2>/dev/null
}

_users_ui_pick() {
    local rows row choice idx
    local -a ids=()
    rows=$(_users_ui_nodes "$@") || { _error "无法读取节点或账本"; return 1; }
    [ -n "$rows" ] || { _warn "没有符合条件的节点"; return 1; }
    while IFS= read -r row; do
        ids+=("${row%% *}")
        printf '  %b[%d]%b %s\n' "$GREEN" "${#ids[@]}" "$NC" "$row" >&2
    done <<< "$rows"
    read -rp "  选择节点 (0 取消): " choice || return 1
    [ "${choice:-0}" != 0 ] || return 1
    idx=$(_xd_index_from_choice "$choice" "${#ids[@]}") || { _warn "无效选择"; return 1; }
    printf '%s' "${ids[idx]}"
}

_users_ui_hosting() {
    local action="$1" id
    if [ "$action" = release ] && ! jq -e '.nodes | length > 1' "$STATE_DIR/users.json" >/dev/null 2>&1; then
        _warn "最后一个托管节点请用「关闭用户管理」退出"
        return 1
    fi
    if [ "$action" = disable ] || [ "$action" = release ]; then
        _warn "退出托管将恢复原始凭据，不再限额，其他用户的专属链接将失效"
    fi
    if [ "$action" = disable ]; then
        _users_ui_confirm "确认退出全部节点、删除用户账本并重启 Xray？" || return 1
        _users_ui_apply disable
    else
        id=$(_users_ui_pick "$action") || return 1
        if [ "$action" = release ]; then
            _users_ui_confirm "确认退出 $id 并重启 Xray？" || return 1
        else
            _users_ui_confirm "确认托管 $id，保留原 UUID 给本人并重启 Xray？" || return 1
        fi
        _users_ui_apply "$action" "$id"
    fi
}

_users_ui_person() {
    local email="$1" summary choice id bytes links
    while true; do
        clear
        summary=$(_users_ui_summary "$email") || { _warn "无法读取该用户，请刷新列表"; _press_any_key; return 0; }
        printf '\n  %b【用户详情】%b\n%s\n\n' "$CYAN" "$NC" "$summary"
        _menu_row 1 "查看专属链接" 2 "调整限额"
        _menu_row 3 "启用 / 停用" 4 "重置用量"
        if [ "$email" != owner@xd.invalid ]; then
            _menu_row 5 "授权节点" 6 "撤销授权"
            _menu_row 7 "删除用户"
        fi
        _menu_row 0 "返回"
        read -rp "  请选择: " choice || return 0
        case "${choice:-0}" in
            0) return 0 ;;
            1)
                if ! links=$(_users_ui_nodes links "$email"); then
                    _error "无法读取节点或账本"
                elif [ -z "$links" ]; then
                    _warn "没有可展示的专属链接，请检查授权和节点分享链接"
                else
                    _tip "仅向该用户提供以下链接，停用或超额时无法使用"
                    printf '%s\n' "$links"
                fi ;;
            2) bytes=$(_users_ui_limit) && _users_ui_apply limit "$email" "$bytes" ;;
            3) _users_ui_apply toggle "$email" ;;
            4) _users_ui_confirm "确认清零该用户本期用量？" && _users_ui_apply reset "$email" ;;
            5|6|7)
                if [ "$email" = owner@xd.invalid ]; then
                    _warn "本人不能单独授权、撤销或删除"
                elif [ "$choice" = 5 ]; then
                    id=$(_users_ui_pick grant "$email") && _users_ui_apply grant "$email" "$id"
                elif [ "$choice" = 6 ]; then
                    id=$(_users_ui_pick revoke "$email") && _users_ui_confirm "确认撤销 $id 的授权？" &&
                        _users_ui_apply revoke "$email" "$id"
                elif _users_ui_confirm "确认删除该用户及其全部授权？" && _users_ui_apply delete "$email"; then
                    _press_any_key
                    return 0
                fi ;;
            *) _warn "无效选择" ;;
        esac || :
        _press_any_key || return 0
    done
}

_users_menu() {
    local rows key label choice idx name bytes id day zone
    local -a emails
    while true; do
        clear
        printf '\n  %b【用户管理】%b\n' "$CYAN" "$NC"
        if [ ! -e "$STATE_DIR/users.json" ]; then
            echo "  已关闭。需要 systemd 或 OpenRC，Xray >= 26.12.22。"
            echo "  支持 VLESS + Reality (TCP Vision / XHTTP)。首次托管后本人默认不限额。"
            _menu_row 1 "开启并托管节点" 0 "返回"
            read -rp "  请选择: " choice || return 0
            case "${choice:-0}" in
                0) return 0 ;;
                1) _users_ui_hosting enable ;;
                *) _warn "无效选择" ;;
            esac || :
            _press_any_key || return 0
            continue
        fi
        rows=$(_users_ui_summary) || { _error "无法读取用户账本"; _press_any_key; return 0; }
        printf '%s\n  流量监控: %s\n\n' "${rows%%$'\n'*}" "$(_users_watch_status)"
        [ -S "$USERS_SOCKET" ] || _warn "未找到用户 API，当前无法计量。请检查 Xray 是否运行"
        echo "  编号  用户 / 状态 / 已用流量 (上传 + 下载) / 月限额 / 授权"
        emails=()
        while IFS=$'\t' read -r key label; do
            emails+=("$key")
            printf '  %b[%d]%b %s\n' "$GREEN" "${#emails[@]}" "$NC" "$label"
        done <<< "${rows#*$'\n'}"
        echo
        _menu_row A "添加用户" D "修改重置日"
        _menu_row M "托管节点" R "退出托管"
        _menu_row S "重试同步" X "关闭用户管理"
        _menu_row T "修改账期时区" 0 "返回"
        read -rp "  输入用户编号或操作字母: " choice || return 0
        case "${choice:-0}" in
            0) return 0 ;;
            a|A)
                read -rp "  用户名 (不可重名，最多 64 个字符，回车取消): " name || return 0
                [ -n "$name" ] || continue
                bytes=$(_users_ui_limit) && id=$(_users_ui_pick add) && _users_ui_apply add "$name" "$bytes" "$id" ;;
            d|D)
                read -rp "  每月重置日 (1-31，短月取月末，回车取消): " day || return 0
                [ -n "$day" ] || continue
                if [[ "$day" =~ ^([1-9]|[12][0-9]|3[01])$ ]]; then
                    _users_ui_apply day "$day"
                else
                    _warn "请输入 1 到 31 的整数"
                fi ;;
            t|T)
                echo "  仅影响流量重置，不改系统时区，不清零当前用量。"
                read -rp "  账期时区 (如 Asia/Shanghai、UTC、Europe/London，回车取消): " zone || return 0
                [ -n "$zone" ] || continue
                if _users_zone "$zone" >/dev/null; then
                    _users_ui_apply timezone "$zone"
                else
                    _warn "时区不可用，请检查名称或安装 tzdata"
                fi ;;
            m|M) _users_ui_hosting manage ;;
            r|R) _users_ui_hosting release ;;
            s|S) _users_ui_apply sync ;;
            x|X) _users_ui_hosting disable ;;
            *)
                if idx=$(_xd_index_from_choice "$choice" "${#emails[@]}"); then
                    _users_ui_person "${emails[idx]}"
                    continue
                fi
                _warn "无效选择" ;;
        esac || :
        _press_any_key || return 0
    done
}
