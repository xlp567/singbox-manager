#!/usr/bin/env bash
# singbox-manager v3.8.0 - transactional core and independent protocol adapters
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
SBM_VERSION=3.8.0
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
  cert        证书巡检：status 查看 / check 立即检查 / install 安装或修复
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
        cert) watch_action "$2";;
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
        (( $#<=2 )) || die '用法：sbm cert status|check|install'
        case ${2:-status} in status|check|install) ;; *) die '用法：sbm cert status|check|install';; esac
        require_inspection_ready
        require_host cli
        action cert "${2:-status}"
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
32 证书巡检：状态 / 立即检查 / 安装修复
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
IAAgAGkIAAAdTQEAAAA=
SBM_BUNDLE
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
