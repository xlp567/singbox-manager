#!/usr/bin/env bash
# Loaded by the standalone manager. Certificate issuance belongs to sing-box.
watch_context() {
    [[ $STATE == /var/lib/singbox-manager && $CONF == /etc/sing-box &&
       $SHORTCUT == /usr/local/bin/sbm && $DATA == /var/lib/sing-box &&
       $RUNTIME == /opt/singbox-manager && $0 == "${BASH_SOURCE[0]}" ]]
}
watch_auto() {
    local mode=${1:-ensure} installed=/root/singbox-manager.sh
    watch_context || return 0
    [[ $0 -ef $SHORTCUT || $0 -ef $installed ]] || return 0
    if [[ -L $installed || -L $SHORTCUT || ! -f $installed || ! -f $SHORTCUT ]] ||
            ! cmp -s "$installed" "$SHORTCUT"; then
        say '警告：管理脚本副本缺失或不一致，未自动配置巡检，请先用菜单 30 核对。' >&2
        return 0
    fi
    if ! engine watch "$mode"; then
        say '警告：证书巡检未能自动配置。管理器仍可使用，请检查菜单 32。' >&2
    fi
}
watch_report() {
    local result=0
    engine watch report || result=1
    if (( result )); then
        say '先核对签发账户、域名解析和验证端口，再查看 journalctl -u sing-box；勿删除 ACME 缓存或关闭证书验证。'
    fi
    return "$result"
}
watch_action() {
    local mode=${1:-menu} choice
    require_inspection_ready
    if [[ $mode == menu ]]; then
        say '证书巡检与续期诊断（自动续期由 sing-box 负责）'
        watch_report || :
        say '1  立即巡检（不重新签发，不重启节点）'
        say '2  安装 / 修复每小时巡检与 SSH 登录提醒'
        say '0  返回'
        menu_read_choice choice '选择: ' '^[012]$' || return 0
        case $choice in
            0) menu_back; return 0;;
            1) mode=check;;
            2) confirm '安装或修复本机巡检服务与定时器，不修改节点和证书' || return 0
               mode=install;;
        esac
    fi
    case $mode in
        status) watch_report;;
        check) engine watch run;;
        install) engine watch install;;
        *) die '用法：sbm cert status|check|install';;
    esac
}
watch_overview() {
    # Keep an unavailable monitor from blocking normal administration.
    if watch_context; then
        engine watch report || say '请用菜单 32 查看证书巡检详情。'
    fi
}
