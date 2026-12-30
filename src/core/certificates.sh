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
    local mode=${1:-menu} arg=${2:-} choice result=0
    require_inspection_ready
    if [[ $mode == menu ]]; then
        say '证书巡检与续期诊断（自动续期由 sing-box 负责）'
        watch_report || :
        engine cert-repair status || say '无法读取自动修复策略，请检查状态文件。'
        say '1  立即巡检（不重新签发，不重启节点）'
        say '2  安装 / 修复每小时巡检与 SSH 登录提醒'
        say '3  开启 / 关闭自动修复'
        say '4  立即诊断并修复证书'
        say '5  手动重新申请证书'
        say '6  查看修复历史'
        say '7  查看 / 创建 / 恢复证书备份'
        say '8  自动修复策略设置'
        say '0  返回'
        menu_read_choice choice '选择: ' '^[0-8]$' || return 0
        case $choice in
            0) menu_back; return 0;;
            1) mode=check;;
            2) confirm '安装或修复本机巡检服务与定时器，不修改节点和证书' || return 0
               mode=install;;
            3) engine cert-repair enabled || result=$?
               case $result in
                   0) mode=disable;;
                   3) mode=enable;;
                   *) die '无法确认授权状态，可用 sbm cert disable 关闭。';;
               esac;;
            4) mode=repair;;
            5) mode=reissue;;
            6) mode=history;;
            7) engine cert-repair backups
               read_field arg '输入备份编号恢复，b 创建新备份，0 返回: '
               case $arg in
                   0|'') menu_back; return 0;;
                   b|B) mode=backup;;
                   *) [[ $arg =~ ^[0-9]{19}-[0-9a-f]{12}$ ]] || die '备份编号无效。'
                      mode=restore;;
               esac;;
            8) engine cert-repair policy
               menu_read_choice arg '临期修复阈值（7 / 14 / 21 天，0 返回）: ' '^(0|7|14|21)$' || return 0
               [[ $arg != 0 ]] || { menu_back; return 0; }
               mode=policy;;
        esac
    fi
    case $mode in
        status) engine cert-repair status || result=1
                watch_report || result=1
                return "$result";;
        check) engine watch run; return;;
        install) engine watch install; return;;
        enable) confirm '仅授权当前域名与签发账户。自动修复可恢复账户、申请与切换证书，必要时短暂重启 sing-box。确认开启' || return 0;;
        disable) confirm '关闭自动修复，保留巡检、证书和备份' || return 0;;
        repair) confirm '立即诊断，必要时备份、补签或恢复证书并短暂重启 sing-box' || return 0;;
        reissue) confirm '即使证书正常也会占用申请配额，通过验证后会短暂重启 sing-box。确认重新申请' || return 0;;
        restore) confirm "恢复证书与账户备份 $arg，必要时短暂重启 sing-box" || return 0;;
        policy) if [[ -n $arg ]]; then confirm "将临期修复阈值设置为 $arg 天" || return 0; fi;;
        history|backups|backup|auto|recover) ;;
        *) die '未知证书操作。';;
    esac
    case $mode in
        repair|reissue|enable|restore|auto)
            if [[ $mode != auto || ! -e $STATE/cert-repair/pending.json ]]; then
                require_no_draft
            fi;;
    esac
    if [[ $mode == policy || $mode == restore ]]; then
        engine cert-repair "$mode" "$arg"
    else
        engine cert-repair "$mode"
    fi
}
watch_overview() {
    if watch_context; then
        engine watch report || say '请用菜单 32 查看证书巡检详情。'
        engine cert-repair status || say '请用菜单 32 核对修复策略。'
    fi
}
