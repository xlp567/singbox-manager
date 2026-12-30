#!/usr/bin/env bash
# singbox-manager v3.7.5 - transactional core and independent protocol adapters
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
SBM_VERSION=3.7.5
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
    systemctl disable --now sing-box || true
    apt-get remove -y sing-box
    rm -f "$DROP" /etc/apt/preferences.d/singbox-manager
    systemctl daemon-reload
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
                confirm "将 ${3} ${verb}已确认公网地址（只用于节点地址核对，不改节点、不重启服务）" || return 0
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
    flock -n 9 || die '已有另一个管理脚本运行。'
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
    say '恢复完成；ACME 缓存不回退，以避免重复签发和丢失续期结果。'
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
    if [[ $1 == self-update && ${2:-menu} == check ]]; then require_inspection_ready; fi
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    setup_tmp
    ACTION_ID=$1
    # For mixed menus the selected operation decides whether recovery is allowed.
    case "$1:${2:-menu}" in
        19:*|30:*|self-update:menu|self-update:check) ;;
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
        12) diagnostics;;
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
        26|dash) engine dashboard "$CONF" "$STATE" "$(current_version)";;
        27) bbr_action;;
        28) protocol_action;;
        29|paths) paths_action "${2:-}";;
        30) manager_update_action;;
        31) security_action;;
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
            [[ $n =~ ^([0-9]|[12][0-9]|3[01])$ ]] && break
            say '无效选择，请输入 0–31。'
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
SBM_BUNDLE
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
