#!/bin/bash
# lib/57-user-service.sh — 用户托管的服务设施。账本和 API 配置由调用方事务管理。
# watcher 独立常驻, 不依赖或拉起 xray。核心停止期间由 users-watch 跳过采样。

_users_core_identity() {
    case "$INIT_SYSTEM" in
        systemd) _xray_proc_identity; return $? ;;
        openrc) ;;
        *) return 1 ;;
    esac
    _xray_openrc_child_identity
}

# systemd 会递归清理 RuntimeDirectory。拒绝接管同名目录中的其它文件、
# 符号链接或非 root 私有目录。只有核心拥有此目录, watcher 不声明它。
_users_runtime_check() {
    local dir=${USERS_SOCKET%/*} f
    [ "$USERS_SOCKET" = /run/xray-deploy-users/api.sock ] || return 1
    _xray_core_path_present "$dir" || return 0
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ "$(stat -c '%u:%a' "$dir")" = 0:700 ] || return 1
    for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        _xray_core_path_present "$f" || continue
        [ ! -L "$f" ] || return 1
        # Xray 会在 socket 旁创建一个同名 .lock，重装核心和崩溃恢复都可能遇到它。
        case "$f" in
            "$USERS_SOCKET") [ -S "$f" ] || return 1 ;;
            "$USERS_SOCKET.lock") [ -f "$f" ] && [ ! -s "$f" ] || return 1 ;;
            *) return 1 ;;
        esac
    done
}

_users_openrc_prepare() {
    local dir=${USERS_SOCKET%/*}
    if [ "$INIT_SYSTEM" != openrc ] || ! _users_runtime_check; then
        _error "无法安全使用用户 API 运行目录: $dir"; return 1
    fi
    if [ ! -d "$dir" ]; then
        mkdir -m 0700 "$dir" || return 1
    elif [ -S "$USERS_SOCKET" ]; then
        # 崩溃后文件可能还在。无法读内核表或地址仍被绑定时一律保留。
        if ! awk -v path="$USERS_SOCKET" '
            NR == 1 && $1 == "Num" { valid=1 }
            $8 == path { busy=1 }
            END { exit (!valid || busy) }
        ' /proc/net/unix; then
            _error "用户 API socket 仍在使用或无法确认已释放: $USERS_SOCKET"
            return 1
        fi
        rm -f -- "$USERS_SOCKET" || return 1
    fi
}

# 独立文件只认本模块标记。用同目录临时文件发布, 中断后 enable/disable 均可重试。
_users_unit_owned() {
    [ ! -L "$1" ] && [ -f "$1" ] && grep -Fxq '# xray-deploy: users' "$1"
}

_users_unit_write() {
    local dest="$1" mode="$2" tmp
    tmp=$(mktemp "${dest%/*}/.xd-users.XXXXXX") || return 1
    if cat > "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$dest"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# 只切换项目模板的两行, 不改主服务的自启状态、资源限制或其它定制项。
_users_openrc_hook() {
    local unit="$1" action="$2" body plain managed mode
    if [ "$action" = disable ] && ! _xray_core_path_present "$unit"; then return 0; fi
    [ -f "$unit" ] && [ ! -L "$unit" ] || return 1
    body=$(cat "$unit") || return 1
    plain=$'\n'"$(_xray_openrc_command plain)"$'\n'
    managed=$'\n'"$(_xray_openrc_command managed)"$'\n'
    if [ "$action" = enable ]; then
        [[ "$body" == *"$managed"* ]] && return 0
        [[ "$body" == *"$plain"* ]] || return 1
        body=${body/"$plain"/"$managed"}
    else
        [[ "$body" == *users-run* ]] || return 0
        [[ "$body" == *"$managed"* ]] || return 1
        body=${body/"$managed"/"$plain"}
    fi
    mode=$(stat -c '%a' "$unit") || return 1
    _users_unit_write "$unit" "$mode" <<< "$body"
}

_users_systemd_service() {
    local action="$1" unit="$2" name="$3"
    local hook="$unit.d/50-xray-deploy-users.conf" watch="${unit%/*}/$name.service" f
    [ ! -L "$unit.d" ] || return 1
    if [ "$action" = disable ]; then
        # enable 遇到重名文件也会走撤销, 只操作带本模块标记的文件。
        if _users_unit_owned "$watch"; then
            systemctl stop "$name.service" && systemctl disable "$name.service" || return 1
            rm -f "$watch" || return 1
        fi
        if _users_unit_owned "$hook"; then
            rm -f "$hook" || return 1
            rmdir "$unit.d" 2>/dev/null || :
        elif _xray_core_path_present "$hook"; then
            # 外部改过的钩子仍依赖账本时不可报告撤销成功。
            [ -f "$hook" ] && [ ! -L "$hook" ] && ! grep -q users-prepare "$hook" || return 1
        fi
        # 即使上次已经删完文件, 也要重试可能失败的 reload。
        systemctl daemon-reload
        return $?
    fi

    [ -f "$unit" ] && [ ! -L "$unit" ] || return 1
    for f in "$hook" "$watch"; do
        if _xray_core_path_present "$f" && ! _users_unit_owned "$f"; then
            _error "拒绝覆盖非托管文件: $f"; return 1
        fi
    done
    [ -d "$unit.d" ] || mkdir -m 755 "$unit.d" || return 1
    _users_unit_write "$hook" 644 <<EOF || return 1
# xray-deploy: users
[Service]
RuntimeDirectory=xray-deploy-users
RuntimeDirectoryMode=0700
ExecStartPre=$DEPLOY_DIR/xray-deploy.sh users-prepare
EOF
    _users_unit_write "$watch" 644 <<EOF || return 1
# xray-deploy: users
[Unit]
Description=Xray user watcher (xray-deploy)
After=xray.service
ConditionPathExists=$STATE_DIR/users.json

[Service]
Type=simple
ExecStart=$DEPLOY_DIR/xray-deploy.sh users-watch
Restart=always
RestartSec=5
NoNewPrivileges=true
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload && systemctl enable "$name.service" && systemctl start "$name.service"
}

_users_openrc_service() {
    local action="$1" unit="$2" name="$3"
    local watch="${unit%/*}/$name" levels
    if [ "$action" = disable ]; then
        if _users_unit_owned "$watch"; then
            rc-service "$name" stop || [[ $(rc-service "$name" status 2>&1) == *stopped* ]] || return 1
            levels=$(rc-update show default) || return 1
            if [[ "$levels" =~ (^|[[:space:]])${name}([[:space:]]|$) ]]; then
                rc-update del "$name" default || return 1
            fi
            rm -f "$watch" || return 1
        fi
        _users_openrc_hook "$unit" disable
        return $?
    fi

    if _xray_core_path_present "$watch" && ! _users_unit_owned "$watch"; then
        _error "拒绝覆盖非托管文件: $watch"; return 1
    fi
    _users_openrc_hook "$unit" enable || return 1
    _users_unit_write "$watch" 755 <<EOF || return 1
#!/sbin/openrc-run
# xray-deploy: users
description="Xray user watcher (xray-deploy)"
supervisor=supervise-daemon
pidfile="/run/$name.pid"
command="$DEPLOY_DIR/xray-deploy.sh"
command_args="users-watch"
respawn_delay=5
respawn_max=20
respawn_period=600
no_new_privs=yes

depend() {
    after xray
}
EOF
    rc-update add "$name" default && rc-service "$name" start
}

# 调用方持 config → core 锁。只等待 init 启动前台进程, 不等待 watcher 取锁或采样。
_users_service_apply() (
    local unit name=xray-deploy-users
    unit=$(_xray_service_unit_path) || { _error "用户托管需要 systemd 或 OpenRC"; return 1; }
    local CORE_LOCK_FD="${CORE_LOCK_FD:-9}" DEPLOY_INSTALL_LOCK_FD="${DEPLOY_INSTALL_LOCK_FD:-9}"
    exec 9>&- {CORE_LOCK_FD}>&- {DEPLOY_INSTALL_LOCK_FD}>&-
    unset XRAY_DEPLOY_LOCK_HELD XRAY_DEPLOY_CORE_LOCK_HELD XRAY_DEPLOY_INSTALL_LOCK_HELD
    case "$INIT_SYSTEM" in
        systemd) _users_systemd_service "$1" "$unit" "$name" ;;
        openrc)  _users_openrc_service "$1" "$unit" "$name" ;;
        *) return 1 ;;
    esac
)

_users_service_enable() {
    [ -f "$STATE_DIR/users.json" ] && [ -x "$DEPLOY_DIR/xray-deploy.sh" ] || {
        _error "缺少用户账本或可执行的管理入口"; return 1; }
    _xray_users_check_version "$(_xray_current_version)" || return 1
    _users_runtime_check || { _error "用户 API 运行目录有冲突: ${USERS_SOCKET%/*}"; return 1; }
    _users_service_apply enable || {
        _error "用户托管服务安装失败, 请重试或关闭托管回滚"; return 1; }
}

_users_service_disable() {
    # 旧核心可能仍持有 API socket, 不在这里删除它或重启核心。
    _users_service_apply disable || {
        _error "用户托管服务移除失败, 请保留账本并重试"; return 1; }
}

_users_watch_status() {
    local name=xray-deploy-users status
    if [ ! -f "$STATE_DIR/users.json" ]; then echo "未启用"; return 0; fi
    case "$INIT_SYSTEM" in
        systemd)
            status=$(systemctl is-active "$name.service" 2>/dev/null) || :
            case "$status" in
                active) echo "运行中" ;;
                activating) echo "启动中" ;;
                failed) echo "启动失败" ;;
                inactive) echo "已停止" ;;
                *) echo "状态未知" ;;
            esac ;;
        openrc)
            status=$(rc-service "$name" status 2>/dev/null) || :
            case "$status" in
                *crashed*) echo "异常退出" ;;
                *started*|*running*) echo "运行中" ;;
                *starting*) echo "启动中" ;;
                *stopped*) echo "已停止" ;;
                *) echo "状态未知" ;;
            esac ;;
        *) echo "不支持的服务管理器" ;;
    esac
}
