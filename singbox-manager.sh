#!/usr/bin/env bash
# singbox-manager v3.8.1 - transactional core and independent protocol adapters
# Single-file distribution: Bash service/transaction layer + bundled modular Python config engine.
# Official APT provides the base service; verified official release binaries are staged
# independently so changing runtime versions can be rolled back without downgrading dpkg.
set -uo pipefail
umask 077
export LC_ALL=C.UTF-8
CONF=/etc/sing-box
STATE=/var/lib/singbox-manager
BACKUPS=$STATE/backups
RUNTIME=/opt/singbox-manager
BIN=$RUNTIME/current/sing-box
DROP=/etc/systemd/system/sing-box.service.d/90-singbox-manager.conf
EXPORTS=$STATE/exports
DATA=/var/lib/sing-box
# Not VERSION: sourcing /etc/os-release in require_host would overwrite it.
SBM_VERSION=3.8.1
SHORTCUT=/usr/local/bin/sbm
# Used by service.sh bundled below; tests redirect them.
# shellcheck disable=SC2034
BBR_CONF=/etc/sysctl.d/90-singbox-manager-bbr.conf
# shellcheck disable=SC2034
CC_AVAILABLE=/proc/sys/net/ipv4/tcp_available_congestion_control
TMP=''; TX=''; CANDIDATE=''; ACTION_ID=manual
# Shared with transactions.sh bundled below.
# shellcheck disable=SC2034
POLICY=0
#!/usr/bin/env bash
# Stable management core: runtime. Bundled by tools/build.py.
# SagerNet APT signing key (Project S <contact@sagernet.org>). Cross-checked on
# 2026-10-20: identical key from sing-box.app and deb.sagernet.org, and the same
# full fingerprint in several independent public deployment projects.
SAGERNET_KEY_FPR=2C317FBD5D886B4E89BAE8DA6D9152172A2B2F0C
sagernet_key_check() {
    # Exactly one primary key whose full fingerprint equals the pinned value.
    local listing pubs fpr
    listing=$(gpg --batch --with-colons --show-keys "$1" 2>/dev/null) || return 1
    pubs=$(awk -F: '$1=="pub"' <<<"$listing" | wc -l)
    fpr=$(awk -F: '$1=="fpr" {print $10; exit}' <<<"$listing")
    (( pubs == 1 )) && [[ $fpr == "$SAGERNET_KEY_FPR" ]]
}
repo_setup() {
    curl --proto '=https' --tlsv1.2 -fsSL --retry 2 --max-time 45 https://sing-box.app/gpg.key -o "$TMP/sagernet.asc"
    sagernet_key_check "$TMP/sagernet.asc" || die "SagerNet APT 公钥指纹与固定值 ${SAGERNET_KEY_FPR} 不符（或包含多把主密钥），未写入 APT 源。若官方已更换密钥，请从官方渠道独立核实后升级管理器。"
    install -d -m 755 /etc/apt/keyrings
    install -m 644 "$TMP/sagernet.asc" /etc/apt/keyrings/sagernet.asc
    cat >/etc/apt/sources.list.d/sagernet.sources <<'REPO'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
REPO
    chmod 644 /etc/apt/sources.list.d/sagernet.sources
}
base_install() {
    managed_unit_check
    if [[ -x /usr/bin/sing-box ]]; then
        dpkg-query -W -f='${Status}' sing-box 2>/dev/null | grep -qx 'install ok installed' || die '发现非 APT 安装；请人工迁移，避免覆盖。'
        return
    fi
    [[ ! -e /usr/sbin/policy-rc.d ]] || die '已有 policy-rc.d，请管理员先安装官方 APT sing-box 包。'
    repo_setup
    apt-get update
    local selected='' v
    while read -r v; do
        [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ ]] || continue
        if [[ -z $selected ]] || dpkg --compare-versions "$v" gt "$selected"; then selected=$v; fi
    done < <(apt-cache madison sing-box | awk '$5 ~ /^https:\/\/deb\.sagernet\.org/ {print $3}')
    [[ -n $selected ]] || die '官方 APT 仓库没有本架构可用的稳定包。'
    # Keep package scripts from starting an unconfigured daemon. Do not overwrite a policy.
    (set -o noclobber; printf '#!/bin/sh\n# singbox-manager temporary policy\nexit 101\n' >/usr/sbin/policy-rc.d)
    POLICY=1
    chmod 755 /usr/sbin/policy-rc.d
    apt-get install -y "sing-box=$selected"
    rm -f /usr/sbin/policy-rc.d
    # Consumed by transactions.sh during exit recovery.
    # shellcheck disable=SC2034
    POLICY=0
    # A cancelled first deployment must not leave a default daemon enabled at boot.
    systemctl disable --now sing-box
}
fetch_versions() {
    local arch
    arch=$(dpkg --print-architecture)
    case $arch in amd64|arm64|386|s390x|riscv64|loong64) ;; armhf) arch=armv7;; armel) arch=armv6;; *) die "暂不支持架构 ${arch}；不猜测二进制型号。";; esac
    say '实时查询 SagerNet 官方 GitHub 发布版本（网络失败不会改动现有程序）……'
    rm -f -- "$TMP/catalog.json" "$TMP/selected.json"
    if ! engine fetch-releases "$TMP/releases.json" "$TMP/release-query.json" "${1:-full}"; then
        engine release-query-status "$STATE" failed || true
        say '本次查询未成功，无法判断是否有新版本；当前运行程序、配置和服务保持原状。' >&2
        return 1
    fi
    if ! engine releases "$TMP/releases.json" "$TMP/catalog.json" "$arch" "$TMP/release-query.json"; then
        engine release-query-status "$STATE" failed || true
        return 1
    fi
    # Cached only for the dashboard hint; selecting a version always uses this fresh query.
    engine release-query-status "$STATE" success "$TMP/catalog.json" || true
}
current_version() {
    local b
    b=$(active_binary 2>/dev/null) || return 0
    "$b" version 2>/dev/null | awk 'NR==1 {print $3}'
}
stage_version() {
    # $1=skip-same: picking the version already running is a no-op (CANDIDATE stays empty).
    local current
    CANDIDATE=''
    disk_guard
    fetch_versions full
    current=$(current_version) || current=""
    engine select-release "$TMP/catalog.json" "$TMP/selected.json" "$current"
    stage_selected "${1:-}"
}
stage_selected() {
    # selected.json comes exclusively from the freshly verified official catalog.
    local url version expected dest actual current
    CANDIDATE=''
    current=$(current_version) || current=""
    url=$(engine get "$TMP/selected.json" url)
    version=$(engine get "$TMP/selected.json" version)
    expected=$(engine get "$TMP/selected.json" sha256)
    if [[ ${1:-} == skip-same && $version == "$current" ]]; then
        say "当前已在运行 ${version}，与所选版本相同，无需升级；未下载、未重启服务。"
        return 0
    fi
    say "下载并验证官方版本 ${version}……"
    curl --proto '=https' --tlsv1.2 -fL --retry 2 --connect-timeout 10 --max-time 300 "$url" -o "$TMP/release.tar.gz"
    engine extract "$TMP/selected.json" "$TMP/release.tar.gz" "$TMP/sing-box" "$TMP/companions"
    actual=$("$TMP/sing-box" version | head -n 1)
    [[ $actual == "sing-box version $version" ]] || die '二进制自报版本与选择不符。'
    dest="$RUNTIME/releases/$version-${expected:0:12}"
    install -d -m 700 "$dest"
    install -m 755 "$TMP/sing-box" "$dest/sing-box"
    engine runtime-copy-libs "$TMP/sing-box" "$dest" "$TMP/companions"
    install -m 600 "$TMP/selected.json" "$dest/release.json"
    # Consumed by the controller after staging.
    # shellcheck disable=SC2034
    CANDIDATE=$dest/sing-box
    say "已准备 ${version}；尚未切换运行中的版本。"
}
active_binary() {
    if [[ -f $DROP ]] && grep -q '^ExecStart=/usr/bin/sing-box ' "$DROP" && [[ -x /usr/bin/sing-box ]]; then
        printf '%s' /usr/bin/sing-box; return
    fi
    if [[ -x $BIN ]]; then printf '%s' "$BIN"; elif [[ -x /usr/bin/sing-box ]]; then printf '%s' /usr/bin/sing-box; else return 1; fi
}
#!/usr/bin/env bash
# Stable management core: transactions. Bundled by tools/build.py.
atomic_link() {
    python3 - "$1" "$2" <<'PY'
import os,sys
src,dst=sys.argv[1:]; tmp=dst+'.new'
if os.path.lexists(tmp): os.unlink(tmp)
os.symlink(src,tmp); os.replace(tmp,dst)
PY
}
disk_guard() {
    engine snapshot-space "$BACKUPS" "$STATE/runtime-objects" "$CONF" "$EXPORTS" "$(active_binary || true)"
}
snapshot() {
    disk_guard
    local dest binary kind=${1:-manual}
    dest=$(mktemp -d "$BACKUPS/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
    [[ ! -d $CONF ]] || cp -a "$CONF" "$dest/config-dir"
    [[ ! -f $DROP ]] || cp -a "$DROP" "$dest/manager-override"
    [[ ! -d $EXPORTS ]] || cp -a "$EXPORTS" "$dest/exports"
    [[ ! -d $STATE/protocols ]] || cp -a "$STATE/protocols" "$dest/protocols"
    [[ ! -f $STATE/client-info.txt ]] || cp -a "$STATE/client-info.txt" "$dest/legacy-info"
    if binary=$(active_binary); then
        engine runtime-backup "$binary" "$dest" "$STATE/runtime-objects"
        "$binary" version >"$dest/version.txt"
    fi
    systemctl is-active --quiet sing-box && touch "$dest/was-active"
    systemctl is-enabled --quiet sing-box 2>/dev/null && touch "$dest/was-enabled"
    engine snapshot-kind "$dest" "$kind"
    engine backup-seal "$dest"
    engine backup-complete "$dest"
    SNAP=$dest
    audit_record snapshot ok "${dest##*/}"
    say "备份已保存：$dest"
}
restore_files() {
    local src=$1 digest dest
    [[ -f $src/.complete ]] || return 1
    engine backup-verify "$src" || return 1
    if [[ -f $src/runtime.bin ]]; then
        digest=$(engine runtime-id "$src/runtime.bin" "$src/runtime-libs") || return 1
        dest="$RUNTIME/releases/restored-$digest"
        install -d -m 700 "$dest" || return 1
        install -m 755 "$src/runtime.bin" "$dest/sing-box" || return 1
        engine runtime-copy-libs "$src/runtime.bin" "$dest" "$src/runtime-libs" || return 1
        atomic_link "$dest" "$RUNTIME/current" || return 1
    else
        rm -f "$RUNTIME/current" || return 1
    fi
    rm -rf -- "$CONF" "$EXPORTS" || return 1
    [[ ! -d $src/config-dir ]] || cp -a "$src/config-dir" "$CONF" || return 1
    [[ ! -d $src/exports ]] || cp -a "$src/exports" "$EXPORTS" || return 1
    rm -rf -- "$STATE/protocols" || return 1
    [[ ! -d $src/protocols ]] || cp -a "$src/protocols" "$STATE/protocols" || return 1
    if [[ -f $src/manager-override ]]; then
        install -D -m 600 "$src/manager-override" "$DROP" || return 1
        if [[ -f $src/runtime.bin ]]; then
            python3 - "$DROP" "$BIN" <<'PY_FIX_UNIT' || return 1
import pathlib,sys
p=pathlib.Path(sys.argv[1])
s=p.read_text().replace('ExecStart=/usr/bin/sing-box ', 'ExecStart='+sys.argv[2]+' ')
p.write_text(s)
PY_FIX_UNIT
        fi
    else
        rm -f "$DROP" || return 1
    fi
    if [[ -f $src/legacy-info ]]; then
        cp -a "$src/legacy-info" "$STATE/client-info.txt" || return 1
    elif [[ -f $src/client-info.txt ]]; then
        cp -a "$src/client-info.txt" "$STATE/client-info.txt" || return 1
    else
        rm -f "$STATE/client-info.txt" || return 1
    fi
    systemctl daemon-reload || return 1
}
restore_service() {
    local src=$1
    if [[ -f $src/was-enabled ]]; then systemctl enable sing-box || return 1; else systemctl disable sing-box || return 1; fi
    if [[ -f $src/was-active ]]; then systemctl restart sing-box || return 1; else systemctl stop sing-box || return 1; fi
}
cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    if [[ -n $TX ]]; then
        say '操作失败/中断，回滚程序、配置、客户端资料及原服务状态……' >&2
        systemctl stop sing-box
        if restore_files "$TX" && restore_service "$TX" && { [[ ! -f $TX/was-active ]] || health; }; then
            rm -f "$STATE/pending"
            audit_record rollback ok "${TX##*/}" || say '警告：恢复成功，但审计日志未能写入。' >&2
            say '回滚完成。' >&2
        else
            rc=1
            audit_record rollback failed "${TX##*/}" || true
            say "回滚未完成；保留恢复标记和备份 ${TX}，下次运行可恢复。" >&2
        fi
    fi
    if (( POLICY )) && grep -qx '# singbox-manager temporary policy' /usr/sbin/policy-rc.d 2>/dev/null; then rm -f /usr/sbin/policy-rc.d; fi
    if [[ $ACTION_ID != audit ]]; then
        if (( rc==78 || rc==130 )) || [[ ${MENU_CANCELLED:-0} == 1 && $rc == 0 ]]; then audit_record action-finish cancelled || true
        elif (( rc==0 )); then audit_record action-finish ok || say '警告：操作已完成，但审计日志未能写入。' >&2
        else audit_record action-finish failed || true; fi
    fi
    [[ -z $TMP ]] || rm -rf -- "$TMP"
    # Preserve successful audit/cleanup, then tell the main menu to skip its
    # result pause. CLI returns stay zero; an external error 77 stays an error.
    if (( rc==78 )) || [[ $rc == 0 && ${MENU_CANCELLED:-0} == 1 ]]; then
        if [[ ${MENU_ACTIVE:-0} == 1 ]]; then rc=77; else rc=0; fi
    elif (( rc==0 )) && [[ ${MENU_RELOAD:-0} == 1 && ${MENU_ACTIVE:-0} == 1 ]]; then
        rc=76
    elif (( rc==0 )) && [[ ${MENU_ACTIVE:-0} == 1 && ${MENU_RETURN_REQUESTED:-0} == 1 ]]; then
        rc=77
    elif (( rc==77 )); then
        rc=1
    fi
    exit "$rc"
}
begin_transaction() {
    snapshot automatic
    audit_record transaction-begin started "${SNAP##*/}"
    engine pending-write "$STATE/pending" "$SNAP"
    TX=$SNAP
}
commit_transaction() {
    local snapshot_id=${TX##*/}
    engine pending-clear "$STATE/pending"
    TX=''
    audit_record transaction-commit ok "$snapshot_id" || say '警告：变更已提交，但审计日志未能写入。' >&2
    engine prune-automatic "$BACKUPS" "$STATE/runtime-objects" "$STATE/pending" || say '警告：变更已提交，但自动备份清理未完成。可用菜单 24 清理。' >&2
}
recover_pending() {
    if [[ -f /usr/sbin/policy-rc.d ]] && grep -qx '# singbox-manager temporary policy' /usr/sbin/policy-rc.d; then
        say '发现上次安装中断遗留的本脚本临时策略，正在清理。'
        rm -f /usr/sbin/policy-rc.d
    fi
    [[ -f $STATE/pending ]] || return 0
    local src
    src=$(cat "$STATE/pending")
    [[ $src == "$BACKUPS/"* && $src != *'/../'* && -f $src/.complete ]] || die '未完成事务标记异常，请人工检查。'
    setup_tmp
    trap cleanup EXIT
    engine backup-verify "$src" || die '事务备份校验失败；保持原服务，等待人工核查。'
    confirm "上次操作异常中断。先恢复备份 $src 才能继续" || die '恢复前暂不执行其他修改。'
    audit_record recovery-start started "${src##*/}" || true
    systemctl stop sing-box || return 1
    restore_files "$src" || return 1
    restore_service "$src" || return 1
    if [[ -f $src/was-active ]]; then health || return 1; fi
    engine pending-clear "$STATE/pending" || return 1
    audit_record recovery-finish ok "${src##*/}" || say '警告：恢复成功，但审计日志未能写入。' >&2
    say '上次操作已恢复。'
}
#!/usr/bin/env bash
# Stable management core: service. Bundled by tools/build.py.
managed_unit_check() {
    local f
    [[ ! -e /etc/systemd/system/sing-box.service ]] || die '发现自定义主单元，不能安全接管。请人工审查。'
    for f in /etc/systemd/system/sing-box.service.d/*.conf /run/systemd/system/sing-box.service.d/*.conf; do
        [[ -e $f ]] || continue
        if [[ $f != "$DROP" ]] || ! grep -qx '# Managed by singbox-manager.sh' "$f"; then
            die "发现未知服务覆盖项 ${f}，停止接管。"
        fi
    done
}
write_override() {
    install -d -m 755 "$(dirname "$DROP")"
    cat >"$DROP" <<UNIT
# Managed by singbox-manager.sh
[Service]
User=root
Group=root
ExecStart=
ExecStart=$BIN -D $DATA -c $CONF/config.json run
Restart=on-failure
RestartSec=5
UMask=0077
UNIT
    chmod 600 "$DROP"
    systemctl daemon-reload
}
port_free() {
    local net=$1 p=$2 found
    if [[ $net == tcp ]]; then found=$(ss -H -lntp "sport = :$p"); else found=$(ss -H -lnup "sport = :$p"); fi
    [[ -z $found ]] || die "$net/$p 被其他进程占用：$found"
}
health() {
    local before now
    before=$(systemctl show sing-box -p MainPID --value)
    [[ $before =~ ^[1-9][0-9]*$ ]] || return 1
    for _ in 1 2 3 4 5; do
        sleep 2
        systemctl is-active --quiet sing-box || return 1
        now=$(systemctl show sing-box -p MainPID --value)
        [[ $before == "$now" ]] || return 1
    done
}
firewall_info() {
    say '需要在云安全组与本机防火墙放行以下入站端口：'
    engine ports "$TMP/model.json"
    say 'ACME 的 TCP 80/443 必须长期可达以自动续期。还需放行出站 DNS/HTTPS。'
    if command -v ufw >/dev/null; then ufw status verbose || true; fi
    if command -v firewall-cmd >/dev/null; then firewall-cmd --list-all || true; fi
    say '脚本不自动变更防火墙、SSH 或系统网络参数。'
}
service_stopped() {
    local observed_state pid
    for _ in 1 2 3 4 5; do
        sleep 2
        observed_state=$(systemctl show sing-box -p ActiveState --value) || return 1
        pid=$(systemctl show sing-box -p MainPID --value) || return 1
        # systemctl stop keeps a crashed unit in failed; with no main PID it is stopped.
        [[ ($observed_state == inactive || $observed_state == failed) && $pid == 0 ]] || return 1
    done
}
service_action() {
    local command=$1 binary
    case $command in start|stop|restart) ;; *) die '未知服务操作。';; esac
    managed_unit_check
    # A broken configuration or missing runtime must not prevent a safe stop.
    if [[ $command != stop ]]; then
        binary=$(active_binary) || die '尚未安装。'
        if [[ -f $CONF/manager.json ]]; then engine compatibility "$CONF/manager.json" "$binary"; fi
        "$binary" check -c "$CONF/config.json"
    fi
    begin_transaction
    systemctl "$command" sing-box || die '服务操作失败，自动恢复之前状态。'
    if [[ $command == stop ]]; then
        service_stopped || die '服务未稳定停止，自动恢复之前状态。'
    else
        health || die '服务未稳定运行，自动恢复之前状态。'
    fi
    commit_transaction
}
diagnostics() {
    local b
    b=$(active_binary) || die '尚未安装。'
    engine dashboard "$CONF" "$STATE" "$(current_version)"
    say '---------------------- 检查 ----------------------'
    if "$b" check -c "$CONF/config.json"; then say '配置检查：通过'; else say '配置检查：失败 ⚠（见上方错误）'; fi
    if [[ -f /etc/apt/keyrings/sagernet.asc ]]; then
        if sagernet_key_check /etc/apt/keyrings/sagernet.asc; then say "APT 公钥：指纹与固定值一致（${SAGERNET_KEY_FPR}）"
        else say 'APT 公钥：指纹与固定值不符 ⚠ 请从官方渠道核实 /etc/apt/keyrings/sagernet.asc'; fi
    fi
    say 'sing-box 正在监听：'
    ss -Hlntup | awk '/"sing-box"/ {print "  " $1 " " $5}' || true
    engine logsummary
    if [[ -f $CONF/manager.json ]]; then
        say '本机 TLS 证书握手测试：'
        engine probe "$CONF/manager.json"
    fi
    say '提示：完整日志用菜单 13；本机检查不能替代外网客户端实测，UDP 节点需客户端实际连接。'
}
bbr_original_restore() {
    # Restores the runtime values recorded before this manager enabled BBR.
    local saved=$1 cc qdisc failed=0
    cc=$(sed -n 's/^tcp_congestion_control=\([a-z0-9_]\{1,32\}\)$/\1/p' "$saved")
    qdisc=$(sed -n 's/^default_qdisc=\([a-z0-9_]\{1,32\}\)$/\1/p' "$saved")
    [[ -n $cc && -n $qdisc ]] || return 1
    grep -qw -- "$cc" "$CC_AVAILABLE" || return 1
    sysctl -w "net.ipv4.tcp_congestion_control=$cc" >/dev/null || failed=1
    sysctl -w "net.core.default_qdisc=$qdisc" >/dev/null || failed=1
    (( failed == 0 )) || return 1
    [[ $(sysctl -n net.ipv4.tcp_congestion_control) == "$cc" && $(sysctl -n net.core.default_qdisc) == "$qdisc" ]]
}
bbr_action() {
    local f=$BBR_CONF saved=$STATE/bbr-original.conf cc qdisc
    [[ ! -L $saved && ! -L $f ]] || die 'BBR 配置或原设置记录为符号链接，请人工核查。'
    if [[ ! -f $f && -e $saved ]]; then
        [[ -f $saved ]] || die "BBR 原设置记录不是普通文件：$saved"
        confirm '发现上次未完成的 BBR 恢复；先重试恢复记录的两项原设置' || return 0
        if bbr_original_restore "$saved"; then
            rm -f "$saved"; say '原拥塞算法与队列设置已恢复并读回确认。'
        else die "未能完全恢复 BBR 原设置；记录保留在 $saved，可再次用菜单 27 重试，或人工核查。"; fi
        return 0
    fi
    cc=$(sysctl -n net.ipv4.tcp_congestion_control)
    if [[ -f $f ]]; then
        say "当前拥塞控制：${cc}（由本脚本开启）。"
        if [[ -f $saved && ! -L $saved ]]; then
            confirm '关闭本脚本开启的 BBR，恢复开启前的拥塞算法与队列规则' || return 0
        else
            confirm '关闭本脚本开启的 BBR（旧版开启时未记录原设置，将恢复为 cubic 并重新加载系统 sysctl 配置）' || return 0
        fi
        rm -f "$f"
        if [[ -f $saved && ! -L $saved ]]; then
            if bbr_original_restore "$saved"; then rm -f "$saved"
            else
                if sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null; then
                    say '警告：原设置未完全恢复，已回退为 cubic。' >&2
                else say '警告：原设置恢复与 cubic 回退均未完成。' >&2; fi
                die "恢复记录保留在 $saved；菜单 27 将重试恢复，不会覆盖该记录。"
            fi
        else
            sysctl --system >/dev/null 2>&1 || true
            sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null
        fi
        say "已关闭：当前 $(sysctl -n net.ipv4.tcp_congestion_control) / $(sysctl -n net.core.default_qdisc)"
        return 0
    fi
    if [[ $cc == bbr ]]; then say '系统已在使用 BBR（不是本脚本设置的），无需操作。'; return 0; fi
    qdisc=$(sysctl -n net.core.default_qdisc)
    say "当前拥塞控制：${cc}；队列规则：${qdisc}。"
    say 'BBR 可改善 TCP 节点（AnyTLS/Trojan/VLESS/Reality/VMess/Naive/Shadowsocks）在高延迟、丢包线路上的速度；Hysteria2/TUIC 自带拥塞控制，不受影响。'
    say '注意：这是整机 TCP 参数，会同时影响本机其他 TCP 服务；关闭时恢复当前记录的设置。'
    confirm "写入 $f 开启 BBR + fq（立即生效，重启后保持，可随时在此关闭）" || return 0
    grep -qw bbr "$CC_AVAILABLE" || modprobe tcp_bbr 2>/dev/null || true
    grep -qw bbr "$CC_AVAILABLE" || die '内核不支持 BBR（部分 OpenVZ/LXC 容器无法修改），未做改动。'
    [[ $cc =~ ^[a-z0-9_]{1,32}$ && $qdisc =~ ^[a-z0-9_]{1,32}$ ]] || die '无法识别当前拥塞控制设置，未做改动。'
    [[ ! -L $saved ]] || die "原设置记录为符号链接，请人工核查：$saved"
    printf '# Runtime values before singbox-manager enabled BBR\ntcp_congestion_control=%s\ndefault_qdisc=%s\n' "$cc" "$qdisc" >"$saved"
    chmod 600 "$saved"
    printf '# Managed by singbox-manager.sh\nnet.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' >"$f"
    if ! sysctl -p "$f" >/dev/null; then
        rm -f "$f"
        if bbr_original_restore "$saved"; then
            rm -f "$saved"; die '系统拒绝修改该参数（可能是容器环境），已撤销并读回确认原设置。'
        else die "系统拒绝修改参数，且未能完全恢复原设置。恢复记录保留在 $saved；再次运行菜单 27 可重试。"; fi
    fi
    say "已开启：$(sysctl -n net.ipv4.tcp_congestion_control) / $(sysctl -n net.core.default_qdisc)"
}
uninstall_action() {
    confirm '停用服务并卸载 APT sing-box（保留节点、证书、客户端资料、版本和备份）' || return 0
    snapshot
    if watch_context && [[ -d $STATE/cert-repair ]]; then engine cert-repair disable; fi
    systemctl disable --now sing-box || true
    apt-get remove -y sing-box
    rm -f "$DROP" /etc/apt/preferences.d/singbox-manager
    systemctl daemon-reload
    if watch_context; then
        engine watch remove || say '警告：巡检组件未移除，请检查菜单 32。' >&2
    fi
    say '软件包已卸载。管理数据及运行版本文件保留，便于重装/回退；服务已停用。'
}
#!/usr/bin/env bash
# Management-script updates; deliberately independent of sing-box runtime changes.
manager_update_action() {
    local mode=${1:-menu} path=${2:-} checksum choice backup operation=install
    if [[ $mode == menu ]]; then
        say '管理脚本升级（只替换管理器，不重启 sing-box）'
        say '1  安装 SSH/SCP 上传到 /root 的新版脚本'
        say '2  从 GitHub 拉取并安装'
        say '3  回退到之前的管理脚本'
        say '4  配置 GitHub 仓库 / 私有仓库只读令牌'
        say '5  检查管理器更新（仅检查）'
        say '0  返回'
        menu_read_choice choice '升级方式: ' '^[0-5]$' || return 0
        case $choice in 1) mode=local;; 2) mode=github;; 3) mode=rollback;; 4) mode=configure;; 5) mode=check;; 0) menu_back; return 0;; *) die '升级方式无效。';; esac
        if [[ $mode != check ]]; then recover_manager_if_pending; fi
    fi
    if [[ $mode == check ]]; then
        require_inspection_ready
        engine manager-update check "$STATE" "$TMP" "$SBM_VERSION" /root "$SHORTCUT"
        return
    fi
    if [[ $mode == configure ]]; then engine manager-update configure "$STATE"; return; fi
    if [[ $mode == rollback ]]; then
        engine manager-update list "$STATE"
        read_field backup '选择要回退的脚本备份完整目录（空行或 /cancel 取消）: '
        [[ -n $backup ]] || cancel_action
        engine manager-update rollback-stage "$STATE" "$backup" /root "$SHORTCUT" "$TMP"
        operation=install-rollback
        say '提示：旧备份可能没有发布签名；回退可能丢失新版安全修复。仅使用本机已校验备份。'
    elif [[ $mode == local ]]; then
        if [[ -z $path ]]; then read_field path '已上传的新版脚本路径 [/root/singbox-manager.sh]（/cancel 取消）: '; fi
        path=${path:-/root/singbox-manager.sh}
        [[ ${path%/*} == /root && $path == *.sh && ! -L $path ]] || die '请将新版 .sh 普通文件通过 SSH/SCP 上传到 /root。'
        checksum=${path%.sh}.sha256
        [[ -f $path && -f $checksum && ! -L $checksum ]] || die "请同时上传脚本与校验文件：$path 和 $checksum"
        cp -- "$path" "$TMP/singbox-manager.sh"
        cp -- "$checksum" "$TMP/singbox-manager.sha256"
        local manifest=${path%.sh}.SHA256SUMS
        [[ -f $manifest && -f $manifest.sig && ! -L $manifest && ! -L $manifest.sig ]] || die '请同时上传对应的 .SHA256SUMS 和 .SHA256SUMS.sig 签名清单。'
        cp -- "$manifest" "$TMP/SHA256SUMS"
        cp -- "$manifest.sig" "$TMP/SHA256SUMS.sig"
    elif [[ $mode == github ]]; then
        engine manager-update fetch "$STATE" "$TMP" "$SBM_VERSION" >"$TMP/update-origin.json"
        say 'GitHub 正式 Release、源与固定提交：'
        engine get "$TMP/update-origin.json" tag
        engine get "$TMP/update-origin.json" repository
        engine get "$TMP/update-origin.json" commit
    else die '脚本升级方式无效。'; fi
    [[ $mode == rollback ]] || engine manager-update verify-release "$TMP"
    engine manager-update verify "$TMP/singbox-manager.sh" "$TMP/singbox-manager.sha256" >"$TMP/update-info.json"
    [[ $mode == rollback ]] || engine manager-update check-version "$(engine get "$TMP/update-info.json" version)" "$SBM_VERSION"
    say "目标管理脚本版本：$(engine get "$TMP/update-info.json" version)"
    say "SHA-256：$(engine get "$TMP/update-info.json" sha256)"
    say '安装位置：/root/singbox-manager.sh、/usr/local/bin/sbm'
    confirm '备份当前管理脚本并安装以上版本' || return 0
    engine manager-update "$operation" "$TMP/singbox-manager.sh" "$TMP/singbox-manager.sha256" "$STATE" /root "$SHORTCUT"
    ACTION_ID=self-update audit_record action-finish ok || say '警告：脚本已安装，但审计未能写入。' >&2
    say "管理脚本安装完成；旧脚本备份：$STATE/manager-backups/"
    say '请重新运行 sbm 使用新版。'
    # Consumed by cleanup only after a successful installation.
    # shellcheck disable=SC2034
    MENU_RELOAD=1
}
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

say() { printf '%s\n' "$*"; }
die() { say "错误：$*" >&2; exit 1; }
menu_clear() {
    # Clear the visible page only; keep terminal scrollback for earlier output.
    if [[ -t 1 && -n ${TERM:-} && ${TERM:-} != dumb ]]; then
        printf '\033[2J\033[H'
    fi
}
cancel_action() {
    say '已取消，未提交本次变更。'
    exit 78
}
read_field() {
    local destination=$1 prompt=$2 field_value
    read -r -p "$prompt" field_value || cancel_action
    [[ ! $field_value =~ ^[[:space:]]*/cancel[[:space:]]*$ ]] || cancel_action
    printf -v "$destination" '%s' "$field_value"
}
menu_wait_return() {
    local return_answer result=0
    # Handle interruption in the reading shell, including a prior main-menu INT.
    trap 'trap "MENU_INTERRUPTED=1" INT; return 0' INT
    say ''
    say '0  返回主菜单'
    while true; do
        if ! read -r -p '请输入 0 返回: ' return_answer; then result=1; break; fi
        [[ $return_answer != 0 && $return_answer != /cancel ]] || break
        say '当前为结果页，请输入 0 返回主菜单。'
    done
    trap 'MENU_INTERRUPTED=1' INT
    return "$result"
}
menu_read_choice() {
    local destination=$1 prompt=$2 pattern=$3 default=${4:-} answer
    while true; do
        read_field answer "$prompt"
        answer=${answer:-$default}
        if [[ $answer =~ $pattern ]]; then
            printf -v "$destination" '%s' "$answer"
            return 0
        fi
        say '无效选择，请重新输入。'
    done
}
menu_back() {
    # Navigation is a successful action, not an operation result to pause on.
    MENU_RETURN_REQUESTED=1
}
confirm() {
    local answer
    while true; do
        if ! read -r -p "$*（输入 yes 确认 / no 取消，不区分大小写）: " answer; then
            MENU_CANCELLED=1; say '输入结束，已取消。'; return 1
        fi
        case $answer in
            [Yy]|[Yy][Ee][Ss]) return 0;;
            ''|/cancel|[Nn]|[Nn][Oo]) MENU_CANCELLED=1; say '已取消，未提交本次变更。'; return 1;;
            *) say '无法识别，请输入 yes 或 no。';;
        esac
    done
}
engine() { SBM_PROTOCOL_DIR="$STATE/protocols" SBM_STATE="$STATE" python3 "$TMP/engine.pyz" "$@"; }
audit_record() {
    if [[ -n $TMP && -f $TMP/engine.pyz ]] && command -v python3 >/dev/null; then
        engine audit-append "$STATE/audit.jsonl" "$1" "$ACTION_ID" "$2" "${3:-}" || {
            say '警告：审计记录未写入；操作继续，原审计文件保留。可用 sbm audit 检查、sbm audit repair 隔离修复。' >&2
        }
    fi
    return 0
}
setup_tmp() {
    TMP=$(mktemp -d "$STATE/tmp.XXXXXX") || return 1
    emit_engine >"$TMP/engine.pyz"
}
require_no_draft() {
    [[ ! -e $STATE/draft.json && ! -L $STATE/draft.json ]] ||
        die '有未提交草稿；请先用菜单 22 继续、归档或清理，避免覆盖。'
}
security_action() {
    local mode=${1:-menu} choice changed
    require_managed
    if [[ $mode == menu ]]; then
        engine security-status "$CONF/manager.json" "$CONF/config.json"
        say '1  迁移旧出口配置（先备份，应用时短暂重启 sing-box）'
        say '0  返回'
        menu_read_choice choice '选择: ' '^[01]$' || return 0
        if [[ $choice == 0 ]]; then menu_back; return 0; fi
        mode=apply
    fi
    if [[ $mode == status ]]; then engine security-status "$CONF/manager.json" "$CONF/config.json" "${2:-}";return;fi
    if [[ $mode == public-ip ]]; then
        case ${2:-show} in
            show) engine public-ip "$STATE" show;;
            add|remove) [[ -n ${3:-} ]] || die '请提供公网 IP。'
                local verb=加入; [[ $2 == add ]] || verb=移出
                confirm "将 ${3} ${verb}已确认公网地址（用于节点及证书 DNS 核对，不改节点、不重启服务）" || return 0
                engine public-ip "$STATE" "$2" "$3";;
            clear) confirm '清空已确认公网地址' || return 0; engine public-ip "$STATE" clear;;
            *) die '公网地址操作无效（show / add / remove / clear）。';;
        esac
        return
    fi
    [[ $mode == apply ]] || die '旧的逐端口例外已取消，请用菜单 31 查看本机访问状态。'
    require_no_draft
    prepare_model
    changed=$(engine security-migrate "$TMP/model.json" "$CONF/config.json") || return 1
    if [[ $changed == current ]]; then
        say '已使用新版出口配置，无需重启。'
        return 0
    fi
    apply_draft "$(active_binary)" preserve egress
}
require_host() {
    (( BASH_VERSINFO[0] >= 4 )) || die '需要 Bash 4+，请在 Debian/Ubuntu VPS 上执行。'
    [[ $(uname -s) == Linux && -r /etc/os-release ]] || die '仅支持 Linux Debian/Ubuntu。'
    (( EUID == 0 )) || die '请运行 sudo bash singbox-manager.sh。'
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ ${ID:-} == debian || ${ID:-} == ubuntu ]] || die '仅支持 Debian/Ubuntu。'
    [[ -d /run/systemd/system ]] || die '需要正在运行的 systemd。'
    if [[ ${1:-interactive} == interactive ]]; then
        [[ -t 0 ]] || die '需要交互式终端，请先下载脚本，不要用 curl 管道执行。'
    fi
    command -v flock >/dev/null || die '请先安装 util-linux。'
    local p
    for p in "$CONF" "$CONF/config.json" "$CONF/manager.json" "$STATE" "$STATE/protocols" "$STATE/manager-backups" "$STATE/update-source.json" "$STATE/github-token" "$BACKUPS" "$RUNTIME" "$DROP"; do
        [[ ! -L $p ]] || die "管理目录/文件为符号链接，请先人工核查：$p"
    done
    install -d -m 700 "$STATE" "$BACKUPS" "$RUNTIME" "$RUNTIME/releases"
    exec 9>"$STATE/manager.lock"
    if ! flock -n 9; then
        if [[ ${1:-} == auto ]]; then say '管理器忙，延后至下一轮复查。'; exit 0; fi
        die '已有另一个管理脚本运行。'
    fi
    # Holding the lock means any leftover work directory is from an interrupted run.
    find "$STATE" -mindepth 1 -maxdepth 1 -type d -name 'tmp.*' -exec rm -rf -- {} + 2>/dev/null || true
    [[ ${1:-interactive} != interactive ]] || say "系统：${PRETTY_NAME}；架构：$(dpkg --print-architecture)"
}
dependencies() {
    local c missing=0
    for c in python3 curl gpg openssl ss dig ssh-keygen; do command -v "$c" >/dev/null || missing=1; done
    if (( missing )); then
        say '安装必要的系统依赖……'
        apt-get update
        apt-get install -y python3 curl ca-certificates gnupg openssl iproute2 dnsutils util-linux openssh-client
    fi
}
pristine_package_config() {
    local expected actual extra
    [[ -f $CONF/config.json && ! -L $CONF/config.json ]] || return 1
    if systemctl is-active --quiet sing-box; then say '阻挡原因：sing-box 服务正在运行，不能作为未使用的默认配置接管。' >&2; return 1; fi
    expected=$(dpkg-query -W -f='${Conffiles}\n' sing-box 2>/dev/null | awk -v path="$CONF/config.json" '$1==path && NF==2 {print $2}') || return 1
    [[ $expected =~ ^[[:xdigit:]]{32}$ ]] || { say '阻挡原因：dpkg 未提供可核对的默认配置摘要。' >&2; return 1; }
    actual=$(md5sum "$CONF/config.json" | awk '{print $1}') || return 1
    [[ $actual == "$expected" ]] || { say '阻挡原因：当前 config.json 与 dpkg 的默认配置摘要不一致。' >&2; return 1; }
    extra=$(find "$CONF" -mindepth 1 -maxdepth 1 ! -name config.json -print -quit) || return 1
    [[ -z $extra ]] || { say "阻挡原因：配置目录还包含额外文件：$extra" >&2; return 1; }
}
prepare_model() {
    managed_unit_check
    if [[ -f $CONF/manager.json ]]; then
        engine verify-generated "$CONF/manager.json" "$CONF/config.json"
        cp "$CONF/manager.json" "$TMP/model.json"
    elif [[ -f $DROP && -f $CONF/config.json ]]; then
        say '检测到旧版脚本配置，先验证能否无损迁移。'
        engine migrate "$CONF/config.json" "$TMP/model.json"
        say '旧节点、端口及密码已保留到临时草稿；尚未写入。'
    elif [[ -f $CONF/config.json ]]; then
        # Compare against dpkg's installed conffile reference, never guess from JSON shape.
        if pristine_package_config; then
            say '已核对为未修改且未运行的 APT 默认配置，可继续初始化。'
            engine new "$TMP/model.json"
        else die '没有自动覆盖现有配置。若要重新搭建，请选菜单 23：先备份现状，再重新初始化。'; fi
    else
        engine new "$TMP/model.json"
    fi
}
apply_draft() {
    local candidate=$1 mode=${2:-preserve} change=${3:-nodes} net p approved
    engine draft-save "$TMP/model.json" "$STATE/draft.json" "$CONF" "$mode"
    say '本次草稿已保存；若取消或检查失败，可用菜单 22 继续。'
    engine compatibility "$TMP/model.json" "$candidate"
    # An egress-only migration preserves the existing listeners and DNS settings.
    if [[ $change != egress ]]; then engine netcheck "$TMP/model.json"; fi
    engine compile-checked "$TMP/model.json" "$candidate" "$TMP/config.json"
    engine export "$TMP/model.json" "$TMP/exports"
    engine preflight "$TMP/model.json"
    firewall_info
    engine publish-preview "$CONF/manager.json" "$TMP/model.json"
    say '本机公网访问：所有节点用户可连接本机公网地址及域名上的可达服务，仍需登录；内网、回环与元数据受保护。'
    approved=$(sha256sum "$STATE/draft.json" "$TMP/model.json" "$TMP/config.json" "$candidate") || return 1
    if ! confirm '已核对节点/防火墙并同意所选 ACME CA 条款；应用此次变更（服务短暂重启）'; then
        say '节点尚未部署；草稿和凭据已保存，选择菜单 22 可继续。'
        return 0
    fi
    # A human/another tool may edit files while the final confirmation is open.
    # Recheck the saved base before stopping any service.
    engine draft-load "$STATE/draft.json" "$CONF" "$TMP/checked-model.json"
    [[ ! -L $STATE/draft.json && $approved == "$(sha256sum "$STATE/draft.json" "$TMP/model.json" "$TMP/config.json" "$candidate")" ]] ||
        die '确认期间草稿、候选配置或运行程序已变化，请重新核对。'
    engine preflight "$TMP/model.json"
    begin_transaction
    systemctl stop sing-box
    engine ports "$TMP/model.json" >"$TMP/ports"
    while read -r net p; do port_free "$net" "$p"; done <"$TMP/ports"
    # Promote candidate into an immutable directory before switching the symlink.
    local digest dest
    digest=$(engine runtime-id "$candidate")
    dest="$RUNTIME/releases/runtime-$digest"
    install -d -m 700 "$dest"
    if [[ ! -f $dest/sing-box ]] || ! cmp -s "$candidate" "$dest/sing-box"; then
        install -m 755 "$candidate" "$dest/sing-box"
    fi
    engine runtime-copy-libs "$candidate" "$dest"
    atomic_link "$dest" "$RUNTIME/current"
    install -d -m 700 "$CONF" "$DATA/acme"
    install -m 600 "$TMP/model.json" "$CONF/manager.json"
    install -m 600 "$TMP/config.json" "$CONF/config.json"
    write_override
    "$BIN" check -c "$CONF/config.json"
    systemctl restart sing-box
    health || die '服务启动不稳定，自动回滚。'
    local pid found
    pid=$(systemctl show sing-box -p MainPID --value)
    engine nodeports "$TMP/model.json" >"$TMP/nodeports"
    while read -r net p; do
        if [[ $net == tcp ]]; then found=$(ss -H -lntp "sport = :$p"); else found=$(ss -H -lnup "sport = :$p"); fi
        [[ $found == *"pid=$pid,"* ]] || die "节点 $net/$p 未由 sing-box 正常监听，自动回滚。"
    done <"$TMP/nodeports"
    if [[ $mode == start ]]; then systemctl enable sing-box; else
        # Editing stopped nodes does not silently leave the whole service running.
        [[ -f $TX/was-active ]] || systemctl stop sing-box
    fi
    rm -rf "$EXPORTS"
    cp -a "$TMP/exports" "$EXPORTS"
    install -m 600 "$EXPORTS/client-info.txt" "$STATE/client-info.txt"
    commit_transaction
    rm -f "$STATE/draft.json"
    if [[ $mode == start ]]; then watch_auto install; fi
    say '变更已保存；证书签发和公网连通性请用“诊断”及客户端复测。'
    say "客户端资料已更新：$EXPORTS（菜单 9 查看凭据和二维码）"
}
initialize() {
    require_no_draft
    confirm '初始化/安装服务并添加节点（已有节点将保留）' || return 0
    dependencies
    stage_version
    base_install
    prepare_model
    engine add "$TMP/model.json" "$CANDIDATE"
    apply_draft "$CANDIDATE" start
}
reinitialize() {
    require_no_draft
    managed_unit_check
    say '此入口会先备份当前配置和运行程序，再创建全新的节点草稿。'
    say '现有配置不会自动合并；只有最后确认提交后才切换服务，旧节点将由新节点替代。'
    confirm '备份现状并开始重新初始化' || return 0
    dependencies
    snapshot
    say "现状备份完成：${SNAP}；填写期间保留现有文件及服务状态。"
    stage_version
    base_install
    engine new "$TMP/model.json"
    engine add "$TMP/model.json" "$CANDIDATE"
    apply_draft "$CANDIDATE" start
}
resume_draft() {
    [[ -f $STATE/draft.json ]] || die '没有已保存草稿。旧 v2 取消时会删除临时草稿，需要重新输入一次。'
    dependencies
    managed_unit_check
    engine draft-load "$STATE/draft.json" "$CONF" "$TMP/model.json"
    local mode
    mode=$(engine get "$STATE/draft.json" mode)
    engine list "$TMP/model.json"
    local more
    read_field more '提交前先往草稿里补加节点吗？y/N（/cancel 取消）: '
    confirm '继续处理以上已保存草稿（当前文件未发生变化）' || return 0
    stage_version
    base_install
    if [[ $more == [Yy] ]]; then engine add "$TMP/model.json" "$CANDIDATE"; fi
    apply_draft "$CANDIDATE" "$mode"
}
draft_discard_action() {
    [[ -f $STATE/draft.json ]] || { say '没有未提交草稿。'; return 0; }
    local expected archived
    expected=$(engine draft-fingerprint "$STATE/draft.json")
    engine draft-summary "$STATE/draft.json"
    say '只清理未提交的草稿；线上配置、节点、端口和服务保持原状。'
    confirm '将这份草稿移入私有归档，并清除草稿提醒' || return 0
    archived=$(engine draft-discard "$STATE/draft.json" "$STATE/discarded-drafts" "$expected")
    audit_record draft-discard ok || say '警告：草稿已归档，但审计记录未能写入。' >&2
    say "草稿已清理，归档保存在：$archived"
}
draft_action() {
    local choice
    engine draft-summary "$STATE/draft.json"
    say '1  继续编辑 / 提交草稿'
    say '2  查看草稿节点'
    say '3  放弃并清理草稿（先归档）'
    say '4  彻底删除当前草稿（不再归档）'
    say '5  彻底清空已归档草稿（释放空间）'
    say '0  返回'
    menu_read_choice choice '草稿操作 [1]: ' '^[0-5]$' 1 || return 0
    case ${choice:-1} in
        1) resume_draft;;
        2) engine draft-summary "$STATE/draft.json";;
        3) draft_discard_action;;
        4) draft_purge_action;;
        5) draft_archives_purge_action;;
        0) menu_back; return 0;;
        *) die '草稿操作序号无效。';;
    esac
}
permanent_delete_confirm() {
    local answer
    read_field answer '此操作无法从草稿归档恢复；输入 DELETE 永久删除，其他输入取消: '
    [[ $answer == DELETE ]] || { MENU_CANCELLED=1; say '已取消永久删除。'; return 1; }
}
draft_purge_action() {
    [[ -f $STATE/draft.json ]] || { say '没有未提交草稿。'; return 0; }
    local expected
    expected=$(engine draft-fingerprint "$STATE/draft.json")
    engine draft-summary "$STATE/draft.json"
    say "将永久删除：$STATE/draft.json"
    permanent_delete_confirm || return 0
    engine draft-purge "$STATE/draft.json" "$expected"
    ACTION_ID=draft-purge audit_record action-finish ok || say '警告：草稿已永久删除，但审计未能写入。' >&2
    say '当前草稿已彻底删除；未产生归档文件。'
}
draft_archives_purge_action() {
    engine draft-archive-plan "$STATE/discarded-drafts" "$TMP/draft-delete-plan.json"
    [[ $(engine get "$TMP/draft-delete-plan.json" count) != 0 ]] || return 0
    permanent_delete_confirm || return 0
    engine draft-archives-purge "$STATE/discarded-drafts" "$TMP/draft-delete-plan.json"
    ACTION_ID=draft-archives-purge audit_record action-finish ok || say '警告：草稿归档已清空，但审计未能写入。' >&2
    say '以上已归档草稿已彻底删除。'
}
paths_action() {
    local unit script
    unit=$(systemctl show sing-box -p FragmentPath --value 2>/dev/null) || unit=''
    script=$(readlink -f "${BASH_SOURCE[0]}")
    engine paths "$CONF" "$STATE" "$RUNTIME" "$DROP" "$EXPORTS" "$DATA" "$SHORTCUT" "$script" "$unit" "${1:-}"
}
protocol_action() {
    local choice path kind
    engine protocols --text
    engine profile errors
    say '1  从官方核心自动发现协议并生成表单（无需 JSON）'
    say '2  导入协议模块 JSON'
    say '3  自定义模块配置检查'
    say '4  归档移除自定义模块'
    say '5  高级：手工 JSON 模板向导'
    say '6  扫描当前核心的全部官方协议'
    say '0  返回'
    menu_read_choice choice '模块操作: ' '^[0-6]$' || return 0
    case $choice in
        1) engine official create "$(active_binary)";;
        2) read_field path '协议模板 JSON 路径（空行或 /cancel 取消）: '; [[ -n $path ]] || cancel_action; engine profile import "$path" "$(active_binary)";;
        3) read_field kind '模块标识（all 检查全部；空行或 /cancel 取消）: '; [[ -n $kind ]] || cancel_action; engine module-test "$(active_binary)" "$kind";;
        4) read_field kind '待移除模块标识（空行或 /cancel 取消）: '; [[ -n $kind ]] || cancel_action; engine profile delete "$kind" "$CONF" "$STATE";;
        5) engine profile create "$(active_binary)";;
        6) engine official list "$(active_binary)";;
        0) menu_back; return 0;;
        *) die '模块操作序号无效。';;
    esac
}
list_action() {
    if [[ -f $CONF/manager.json || -f $DROP ]]; then
        prepare_model
        engine list "$TMP/model.json"
    else
        say '现有 sing-box 配置尚未由本脚本接管，所以没有可列出的托管节点；线上服务不受影响。'
        say '接管方法：菜单 23 先备份，再按原端口和密码重新填写全部节点。'
    fi
    if [[ -f $STATE/draft.json ]]; then
        python3 -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["model"],open(sys.argv[2],"w"))' "$STATE/draft.json" "$TMP/draft-model.json"
        say '—— 未提交草稿中的节点（菜单 22 可补加节点后提交）——'
        engine list "$TMP/draft-model.json"
    fi
}
edit_nodes() {
    require_no_draft
    local operation=$1 binary
    binary=$(active_binary) || die '请先初始化安装。'
    require_managed
    prepare_model
    engine "$operation" "$TMP/model.json" "$binary"
    apply_draft "$binary"
}
change_version() {
    require_no_draft
    require_managed
    prepare_model
    stage_version skip-same
    [[ -n $CANDIDATE ]] || return 0
    apply_draft "$CANDIDATE"
}
verify_snapshots() {
    local dir count=0 failed=0
    require_inspection_ready
    for dir in "$BACKUPS"/*; do
        [[ -d $dir && ! -L $dir && -f $dir/.complete ]] || continue
        count=$((count+1))
        if [[ -L $dir/.complete || -L $dir/manifest.json ]]; then
            say "${dir##*/}：备份标记或清单异常"; failed=1
        elif [[ ! -e $dir/manifest.json && ! -s $dir/.complete ]]; then
            say "${dir##*/}：旧格式无摘要，无法验证完整性"
        elif [[ -f $dir/manifest.json ]] && engine backup-verify "$dir"; then
            say "${dir##*/}：文件清单与摘要一致"
        else
            say "${dir##*/}：校验失败"; failed=1
        fi
    done
    (( count > 0 )) || say '没有已完成的快照。'
    return "$failed"
}
restore_action() {
    local dirs=() d n chosen checker
    for d in "$BACKUPS"/*; do [[ ! -f $d/.complete || ! -f $d/config-dir/config.json ]] || dirs+=("$d"); done
    say 'v  仅校验备份（检查全部已完成快照）' 
    for n in "${!dirs[@]}"; do say "$((n+1))) ${dirs[n]##*/}"; done
    say '0  返回（空行或 /cancel 也取消）'
    while true; do
        read_field n '恢复序号（v 仅校验）: '
        if [[ $n == v || $n == V ]]; then verify_snapshots; return; fi
        [[ -n $n && $n != 0 ]] || cancel_action
        if [[ $n =~ ^[1-9][0-9]{0,5}$ ]] && (( n<=${#dirs[@]} )); then break; fi
        say '无效序号，请重新输入。'
    done
    recover_manager_if_pending
    chosen=${dirs[n-1]}
    checker=$chosen/runtime.bin
    engine backup-verify "$chosen"
    if [[ ! -f $checker ]]; then
        say '此旧版备份没有运行二进制，仅恢复配置；将使用现有 APT 程序。'
        checker=/usr/bin/sing-box
        [[ -x $checker ]] || die '缺少旧版备份所需的 APT 运行程序。'
    fi
    chmod u+x "$checker"
    if [[ -f $chosen/config-dir/manager.json ]]; then engine compatibility "$chosen/config-dir/manager.json" "$checker"; fi
    "$checker" check -c "$chosen/config-dir/config.json"
    confirm "恢复配置、运行版本及当时启停状态：${chosen##*/}" || return 0
    begin_transaction
    systemctl stop sing-box
    restore_files "$chosen"
    restore_service "$chosen"
    if [[ -f $chosen/was-active ]]; then health || die '恢复后的服务不稳定。'; fi
    commit_transaction
    say '恢复完成；ACME 缓存不回退。建议用菜单 32 立即检查证书和签发账户。'
}
export_action() {
    require_managed
    prepare_model
    engine export "$TMP/model.json" "$TMP/exports"
    install -d -m 700 "$EXPORTS"
    cp "$TMP/exports/"* "$EXPORTS/"
    chmod 600 "$EXPORTS/"*
    install -m 600 "$EXPORTS/client-info.txt" "$STATE/client-info.txt"
    cat "$EXPORTS/client-info.txt"
    show_qr
    say "已保存摘要、导入链接及 sing-box 客户端出站配置片段：$EXPORTS"
}
require_managed() {
    [[ -f $CONF/manager.json || -f $DROP ]] && return 0
    [[ -f $CONF/config.json ]] || die '尚未部署节点，请先用菜单 1 初始化安装。'
    if [[ -f $STATE/draft.json ]]; then
        die '现有配置尚未由本脚本接管。你有未提交草稿：用菜单 22 补全节点并提交，或用菜单 23 重新接管。'
    fi
    die '现有配置尚未由本脚本接管，暂不能使用此功能。请先用菜单 23 接管（会先备份，再按原端口和密码重新填写节点）。'
}
show_qr() {
    [[ -s $EXPORTS/links.txt ]] || return 0
    if ! command -v qrencode >/dev/null; then
        say '提示：安装 qrencode（apt-get install -y qrencode）后，导出时会同时显示导入二维码。'
        return 0
    fi
    local link i=0
    while IFS= read -r link; do
        [[ -n $link ]] || continue
        i=$((i+1))
        say "── 二维码 ${i}：${link%%://*} ──"
        qrencode -t ANSIUTF8 -m 1 "$link" || true
    done <"$EXPORTS/links.txt"
    say '二维码含明文凭据，请勿截图外传。'
}
prune_action() {
    local keep pending='' d n=0 current all=() old=() stale=()
    [[ ! -f $STATE/pending ]] || pending=$(cat "$STATE/pending")
    say '当前占用：'
    du -sh "$BACKUPS" "$RUNTIME/releases" 2>/dev/null || true
    while true; do
        read_field keep '保留最近几份备份 [5]（0 或 /cancel 返回）: '
        keep=${keep:-5}
        [[ $keep != 0 ]] || cancel_action
        [[ $keep =~ ^[1-9][0-9]{0,2}$ ]] && break
        say '保留份数需为 1–999，请重新输入。'
    done
    mapfile -t all < <(find "$BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort -r)
    for d in "${all[@]}"; do
        n=$((n+1))
        if (( n > keep )) && [[ $d != "$pending" ]]; then old+=("$d"); fi
    done
    # The live runtime is whatever "current" resolves to; every other staged release is recoverable from backups.
    current=$(readlink -f "$RUNTIME/current" 2>/dev/null || true)
    for d in "$RUNTIME/releases"/*; do
        [[ -d $d && $d != "$current" ]] || continue
        stale+=("$d")
    done
    if (( ${#old[@]} + ${#stale[@]} == 0 )); then say '没有需要清理的内容。'; return 0; fi
    (( ${#old[@]} == 0 )) || { say "将删除 ${#old[@]} 份旧备份："; du -sh "${old[@]}"; }
    (( ${#stale[@]} == 0 )) || { say "将删除 ${#stale[@]} 个未在运行的版本目录："; du -sh "${stale[@]}"; }
    say '当前运行版本、未完成事务备份和最近的备份不会删除。删除后无法再恢复到这些旧快照。'
    confirm '确认删除以上旧数据' || return 0
    for d in "${old[@]}" "${stale[@]}"; do
        case $d in
            "$BACKUPS"/?*|"$RUNTIME/releases"/?*) rm -rf -- "$d";;
            *) die "拒绝删除异常路径：$d";;
        esac
    done
    engine runtime-gc "$STATE/runtime-objects"
    say '清理完成。'
    df -h "$STATE" | awk 'NR==2 {print "剩余空间：" $4}'
}
install_shortcut() {
    engine manager-update shortcut "$STATE" "$TMP" "$SBM_VERSION" /root "$SHORTCUT"
}
menu_summary() (
    # A redraw is outside action(). Use the bundled compiler without dispatching
    # another action, running recovery, or reusing a previous action's files.
    local TMP
    trap '[[ -z ${TMP:-} ]] || rm -rf -- "$TMP"' EXIT
    setup_tmp || exit 1
    engine menu-summary "$CONF"
)
status_line() {
    local state ver='' nodes='-' b extra=''
    state=$(systemctl is-active sing-box 2>/dev/null) || true
    case $state in active) state='运行中';; inactive) state='已停止';; failed) state='失败';; '') state='未知';; esac
    if b=$(active_binary 2>/dev/null); then ver=$("$b" version 2>/dev/null | awk 'NR==1 {print $3}'); else ver='未安装'; fi
    if [[ -f $CONF/manager.json ]]; then
        nodes=$(menu_summary 2>/dev/null) || nodes='?｜出口配置：无法核验（12）'
    fi
    [[ ! -f $STATE/draft.json ]] || extra='｜有未提交草稿（22）'
    [[ ! -f $STATE/pending ]] || extra+='｜有未完成事务'
    if watch_context && [[ -f /etc/systemd/system/sbm-renewal-check.timer && -f /var/lib/sbm-renewal-check/status && ! -L /var/lib/sbm-renewal-check/status ]]; then
        if ! grep -qE '^(OK|SKIP) ' /var/lib/sbm-renewal-check/status ||
                [[ -n $(find /var/lib/sbm-renewal-check/status -mmin +180 -print -quit 2>/dev/null) ]]; then
            extra+='｜证书巡检异常（32）'
        fi
    fi
    say "服务：${state}｜运行版本：${ver:-未知}｜启用/全部节点：${nodes}${extra}"
}
usage() {
    cat <<USAGE
singbox-manager v$SBM_VERSION
用法：sudo bash singbox-manager.sh [命令]      （安装快捷命令后可用：sudo sbm [命令]）
  （无参数）  打开交互菜单
  status      服务器与 sing-box 概况（资源、流量、节点、连接、证书）
  versions    对比当前运行版本与官方最新版本
  list        列出节点
  export      重新导出并显示客户端资料（含二维码，需 qrencode）
  check       综合诊断
  backup      立即完整备份
  restart     检查配置后重启服务
  log         实时日志（Ctrl+C 退出）
  prune       清理旧备份与未运行的版本（交互确认）
  shortcut    安装 / 更新快捷命令 $SHORTCUT
  upgrade     选择 / 升级官方运行版本（与菜单 10 相同）
  node        节点操作：list / add / edit / toggle / delete / rotate / acme
  draft       草稿菜单；list / resume / discard（归档）/ purge（永久删除当前草稿）
              purge-archives（永久清空已归档草稿）
  paths       显示运行文件、配置、草稿、备份、证书和日志位置，可加 --json
  self-update 管理脚本升级菜单；local [/root/脚本.sh] / github / check / rollback / configure
  cert        证书管理：status / check / install / enable / disable / repair / reissue
              history / backup / backups / restore ID / policy [7|14|21]
  service     服务操作：status / start / stop / restart
  protocols   列出协议模块与版本要求，可加 --json
  protocol    协议菜单；discover [--json] / create [协议名]（官方自动表单）
              advanced（手工模板）/ import 文件 / test 标识 / delete 标识
  compat      检查现有节点与实际运行程序的兼容性，可加 --json
  validate    统一编译并执行官方配置检查（只读），可加 --json
  module-test [all|协议] [--json]，离线模块配置自检
  runtime     查看实际运行程序的版本和构建能力，可加 --json
  audit       校验本地审计链，可加 --json；repair 确认后隔离损坏文件并开新链
  security    本机公网访问：status [--json] / apply（迁移旧配置时备份、重启 sing-box）
              public-ip show|add|remove|clear：确认 NAT / 浮动 IP 的本机公网地址
  version     显示脚本版本
  help        显示本帮助
USAGE
}
# A selected inspection must never implicitly complete a previous transaction.
require_inspection_ready() {
    local marker
    for marker in "$STATE/pending" "$STATE/manager-update-pending.json"; do
        if [[ -e $marker || -L $marker ]]; then
            die '存在待恢复事务，本次仅检查已停止。请不带参数运行 sbm 处理恢复后重试。'
        fi
    done
}
recover_manager_if_pending() {
    if [[ -f $STATE/manager-update-pending.json ]]; then
        engine manager-update recover "$STATE" /root "$SHORTCUT"
        say '管理脚本中断恢复已完成，请重新运行 sbm。'
        exit 76
    fi
}
action() (
    set -Eeuo pipefail
    # Consumed by cleanup() in the bundled transactions.sh module.
    # shellcheck disable=SC2034
    MENU_RETURN_REQUESTED=0 MENU_CANCELLED=0 MENU_RELOAD=0
    if [[ -e $STATE/cert-repair/pending.json || -L $STATE/cert-repair/pending.json ]]; then
        case "$1:${2:-}" in
            cert:auto|cert:recover) ;;
            *) die '证书事务未完成。请重新打开 sbm 以完成恢复。';;
        esac
    fi
    if [[ $1 == self-update && ${2:-menu} == check ]]; then require_inspection_ready; fi
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    setup_tmp
    ACTION_ID=$1
    # For mixed menus the selected operation decides whether recovery is allowed.
    case "$1:${2:-menu}" in
        19:*|30:*|32:*|cert:*|self-update:menu|self-update:check) ;;
        *) recover_manager_if_pending;;
    esac
    if [[ $1 != audit ]]; then audit_record action-start started; fi
    case $1 in
        1) initialize;;
        2) list_action;;
        3) edit_nodes add;; 4) edit_nodes edit;; 5) edit_nodes toggle;;
        6) edit_nodes delete;; 7) edit_nodes rotate;;
        8) edit_nodes acme;; 9) export_action;;
        10) change_version;;
        11) dependencies; fetch_versions summary; engine catalog "$TMP/catalog.json" "$(current_version)";;
        12) diagnostics; watch_overview;;
        13) say 'Ctrl+C 返回菜单。日志可能包含访问地址；UDP 不能据此精确统计在线人数。'; journalctl -u sing-box -n 30 -f -o cat;;
        14) engine connections "$CONF";;
        15) service_action start;;
        17) service_action restart;;
        16) service_action stop;;
        18) snapshot; say '快照含明文凭据和运行二进制，请私密保存。';;
        19) restore_action;; 20) edit_nodes loglevel;;
        21) uninstall_action;;
        22) draft_action;;
        23) reinitialize;;
        24) prune_action;;
        25) install_shortcut;;
        26|dash)
            if [[ $1 == dash ]]; then watch_auto; fi
            engine dashboard "$CONF" "$STATE" "$(current_version)"
            watch_overview;;
        27) bbr_action;;
        28) protocol_action;;
        29|paths) paths_action "${2:-}";;
        30) manager_update_action;;
        31) security_action;;
        32) watch_action;;
        cert) watch_action "$2" "${3:-}";;
        audit-repair) confirm '保留损坏审计原件，开新链并记录旧链最后有效哈希（不改服务）' || return 0; engine audit-repair "$STATE/audit.jsonl";;
        security) shift; security_action "$@";;
        self-update) manager_update_action "${2:-menu}" "${3:-}";;
        protocols) if [[ ${2:-} == --json ]]; then engine protocols --json; else engine protocols --text; fi;;
        compat) require_managed; prepare_model; engine compatibility "$TMP/model.json" "$(active_binary)" "${2:-}";;
        validate) require_managed; prepare_model; engine compile-checked "$TMP/model.json" "$(active_binary)" "$TMP/validate.json" "${2:-}";;
        module-test) engine module-test "$(active_binary)" "${2:-all}" "${3:-}";;
        runtime) engine runtime-info "$(active_binary)" "${2:-}";;
        audit) engine audit-verify "$STATE/audit.jsonl" "${2:-}";;
        draft-list) engine draft-summary "$STATE/draft.json";;
        draft-resume) resume_draft;;
        draft-discard) draft_discard_action;;
        draft-purge) draft_purge_action;;
        draft-archives-purge) draft_archives_purge_action;;
        profile-create) engine official create "$(active_binary)" "${2:-}";;
        profile-advanced) engine profile create "$(active_binary)";;
        official-discover) engine official list "$(active_binary)" "${2:-}";;
        profile-import) engine profile import "$2" "$(active_binary)";;
        profile-delete) engine profile delete "$2" "$CONF" "$STATE";;
        *) say '无效选择。';;
    esac
)
resolve_action() {
    case $1 in
        status) say 26;; versions) say 11;; list) say 2;; export) say 9;; check) say 12;;
        backup) say 18;; restart) say 17;; log) say 13;; prune) say 24;; shortcut) say 25;;
        upgrade) say 10;; start) say 15;; stop) say 16;;
        add) say 3;; edit) say 4;; toggle) say 5;; delete) say 6;; rotate) say 7;; acme) say 8;;
        protocols|compat|validate|module-test|runtime|audit|paths) say "$1";;
        *) return 1;;
    esac
}
main() {
    local resolved MENU_ACTIVE=0 MENU_INTERRUPTED=0
    if [[ ${1:-} == audit && ${2:-} == repair ]]; then
        (( $#==2 )) || die '审计修复不支持额外参数。'
        require_host cli
        action audit-repair
        return
    fi
    if [[ ${1:-} == cert ]]; then
        case ${2:-status} in
            status|check|install|enable|disable|repair|reissue|history|backups|backup|auto)
                (( $#<=2 )) || die '证书操作不接受额外参数。';;
            restore) [[ $# == 3 && ${3:-} =~ ^[0-9]{19}-[0-9a-f]{12}$ ]] || die '用法：sbm cert restore 备份编号';;
            policy) [[ $# == 2 || ( $# == 3 && ${3:-} =~ ^(7|14|21)$ ) ]] || die '用法：sbm cert policy [7|14|21]';;
            *) die '未知证书操作，请使用 sbm help 查看用法。';;
        esac
        require_inspection_ready
        if [[ ${2:-} == auto ]]; then require_host auto; else require_host cli; fi
        action cert "${2:-status}" "${3:-}"
        return
    fi
    if [[ ${1:-} == security ]]; then
        case ${2:-menu} in
            menu|apply) (( $#<=2 )) || die '出口安全参数过多。';;
            status) (( $#<=3 )) || die '参数过多。'; [[ -z ${3:-} || ${3:-} == --json ]] || die '仅支持 --json。';;
            ssh|panel|all) die '逐端口例外已取消。请用 sbm security status 查看，旧配置可用 sbm security apply 迁移。';;
            public-ip)
                case ${3:-show} in
                    show|clear) (( $#<=3 )) || die '参数过多。';;
                    add|remove) (( $#==4 )) || die '用法：sbm security public-ip add|remove <公网IP>';;
                    *) die '公网地址操作无效（show / add / remove / clear）。';;
                esac;;
            *) die '出口安全操作无效。';;
        esac
        require_host cli
        [[ ! -f $STATE/pending ]] || die '请先恢复未完成事务。'
        action security "${@:2}"
        return
    fi
    if [[ ${1:-} == self-update ]]; then
        case ${2:-menu} in
            local) (( $#<=3 )) || die '本地脚本升级参数过多。';;
            menu|github|rollback|configure|check) (( $#<=2 )) || die '脚本升级参数过多。';;
            *) die '脚本升级方式无效。';;
        esac
        # Avoid setup/cleanup writes when an explicitly read-only request is
        # already blocked. action() repeats the check with the manager lock.
        if [[ ${2:-menu} == check ]]; then require_inspection_ready; fi
        require_host cli
        [[ ! -f $STATE/pending ]] || die '存在未完成配置事务；请先恢复。'
        action self-update "${2:-menu}" "${3:-}"
        return
    fi
    if [[ ${1:-} == protocol ]]; then
        case ${2:-menu} in
            menu) resolved=28;; create) resolved=profile-create;;
            discover) resolved=official-discover;; advanced) resolved=profile-advanced;;
            list) resolved=protocols;; test) resolved=module-test;;
            import) resolved=profile-import;; delete) resolved=profile-delete;;
            *) die '模块子命令无效。';;
        esac
        case $resolved in
            profile-import|profile-delete) (( $#==3 )) || die '请提供文件路径或模块标识。';;
            module-test) (( $#==2 || $#==3 )) || die '测试参数无效。';;
            profile-create) (( $#<=3 )) || die '参数过多。'; [[ -z ${3:-} || ${3:-} =~ ^[a-z][a-z0-9_-]{0,40}$ ]] || die '协议标识无效。';;
            official-discover) (( $#<=3 )) || die '参数过多。'; [[ -z ${3:-} || ${3:-} == --json ]] || die '仅支持 --json 选项。';;
            *) (( $#<=2 )) || die '模块操作参数过多。';;
        esac
        local argument=${3:-}
        [[ $resolved != module-test || -n $argument ]] || argument=all
        require_host cli
        [[ ! -f $STATE/pending ]] || die '存在未完成事务；请先恢复。'
        if [[ $resolved =~ ^(profile-import|profile-delete|module-test|official-discover)$ || ( $resolved == profile-create && -n $argument ) ]]; then action "$resolved" "$argument"; else action "$resolved"; fi
        return
    fi
    if [[ ${1:-} == draft ]]; then
        case ${2:-menu} in
            menu) resolved=22;;
            list) resolved=draft-list;;
            resume) resolved=draft-resume;;
            discard|clear) resolved=draft-discard;;
            purge|delete) resolved=draft-purge;;
            purge-archives) resolved=draft-archives-purge;;
            *) die '草稿子命令无效：可用 list / resume / discard / purge / purge-archives。';;
        esac
        (( $#<=2 )) || die '草稿命令不支持额外参数。'
        require_host cli
        [[ ! -f $STATE/pending ]] || die '存在未完成事务；请先打开菜单恢复，暂不清理草稿。'
        action "$resolved"
        return
    fi
    if [[ ${1:-} == node || ${1:-} == service ]]; then
        case "$1:${2:-}" in
            node:list|node:add|node:edit|node:toggle|node:delete|node:rotate|node:acme|service:status|service:start|service:stop|service:restart)
                resolved=$(resolve_action "$2"); shift 2;;
            *) usage >&2; die '节点 / 服务子命令无效。';;
        esac
        (( $#==0 )) || die '此操作不支持额外参数；节点输入和变更仍按交互确认执行。'
        require_host cli
        [[ ! -f $STATE/pending ]] || die '存在未完成事务；请先打开菜单恢复。'
        action "$resolved"
        return
    fi
    case ${1:-menu} in
        menu) ;;
        help|-h|--help) usage; return 0;;
        version|-v|--version) say "singbox-manager v$SBM_VERSION"; return 0;;
        status|versions|list|export|check|backup|restart|log|prune|shortcut|upgrade|protocols|compat|validate|module-test|runtime|audit|paths)
            resolved=$(resolve_action "$1")
            shift
            if [[ $resolved == module-test ]]; then
                (( $#<=2 )) || die '模块测试参数过多。'
                if [[ ${1:-} == --json ]]; then (( $#==1 )) || die '无效参数。'; set -- all --json; fi
                [[ -z ${1:-} || ${1:-} == all || ${1:-} =~ ^[a-z][a-z0-9_-]*$ ]] || die '模块标识无效。'
                [[ -z ${2:-} || ${2:-} == --json ]] || die '无效模块测试选项。'
            elif [[ $resolved =~ ^(protocols|compat|validate|runtime|audit|paths)$ ]]; then
                (( $#<=1 )) || die '参数过多。'; [[ -z ${1:-} || ${1:-} == --json ]] || die '仅支持 --json 选项。'
            else (( $#==0 )) || die '此命令不支持额外参数。'; fi
            require_host cli
            [[ ! -f $STATE/pending ]] || die '存在未完成事务；请先不带参数运行脚本，在菜单中完成恢复。'
            action "$resolved" "$@"
            return;;
        *) usage >&2; die "未知命令：$1";;
    esac
    require_host
    # Recovery is deliberately before the menu; errors must not silently continue.
    if [[ -e $STATE/cert-repair/pending.json || -L $STATE/cert-repair/pending.json ]]; then
        require_inspection_ready
        action cert recover || die '上次证书事务尚未恢复，已保留备份和恢复标记。'
    fi
    recover_pending || die '未完成事务尚未恢复。'
    action dash || { local dash_rc=$?; (( dash_rc!=76 )) || return 0; }
    # Consumed by cleanup() in the bundled transactions.sh module.
    # shellcheck disable=SC2034
    MENU_ACTIVE=1
    trap 'MENU_INTERRUPTED=1' INT
    local n rc
    while true; do
        say ''
        say "============= sing-box 多节点管理 v$SBM_VERSION ============="
        status_line
        cat <<'MENU'
---------------------- 节点 ----------------------
1  初始化 / 安装并添加节点
2  列出节点          3  继续添加节点
4  修改节点          5  单节点启用 / 停用
6  删除节点          7  重置节点凭据
8  修改共用证书      9  导出 / 查看客户端资料（含二维码）
---------------------- 版本 ----------------------
10 选择 / 升级运行版本（对比当前与官方最新）
11 检查是否有新版本  12 综合诊断 / CPU / 内存 / 证书
---------------------- 服务 ----------------------
13 实时日志          14 连接快照
15 启动服务          16 停止服务
17 重启服务          20 修改日志等级
---------------------- 维护 ----------------------
18 完整配置与运行版本备份
19 恢复备份 / 回退版本 / 仅校验备份
21 卸载（保留数据）
22 草稿管理：继续 / 查看 / 归档 / 彻底删除
23 先备份，再重新初始化（处理未完成安装/外部配置）
24 清理旧备份 / 旧运行版本
25 校验 / 修复快捷命令 sbm
26 服务器概况        27 开启 / 关闭 BBR
28 官方协议自动发现 / 参数表单 / 模块管理
29 文件目录：运行程序 / 配置 / 草稿 / 备份 / 日志
30 管理脚本：检查更新 / SSH 上传 / GitHub 拉取 / 回退
31 本机公网访问：SSH / 面板 / 迁移旧出口配置
32 证书管理：巡检 / 自动修复 / 重新申请 / 备份恢复
0  退出
MENU
        say '扩展命令：protocols / compat / validate / module-test / runtime / audit（菜单序号保持不变）'
        say '返回：选择页输入 0；表单输入 /cancel 或 Ctrl+C 取消；空行保留提示中的默认值。'
        while true; do
            MENU_INTERRUPTED=0
            if ! read -r -p '请选择: ' n; then
                [[ $MENU_INTERRUPTED == 1 ]] && continue
                return 0
            fi
            [[ $n =~ ^([0-9]|[12][0-9]|3[012])$ ]] && break
            say '无效选择，请输入 0–32。'
        done
        [[ $n != 0 ]] || break
        menu_clear
        action "$n"
        rc=$?
        # cleanup emits 77 only for an explicit, successful submenu return.
        if (( rc==77 )); then menu_clear; continue; fi
        if (( rc==76 )); then return 0; fi
        if (( rc!=0 && rc!=130 )); then say "操作未完成（退出码 ${rc}）；请查看上方原因。"; fi
        # Ctrl+C already explicitly requests a return (notably for live logs).
        if (( rc!=130 )); then menu_wait_return || return 0; fi
        menu_clear
    done
}
emit_engine() {
    base64 -d <<'SBM_BUNDLE'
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
aW1lLnB5UEsFBgAAAAAlACUAxQkAAG2kAQAAAA==
SBM_BUNDLE
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
