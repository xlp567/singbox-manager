# 已知问题与限制 / Known issues and limits

文档对应版本为 v3.8.1。旧问题保留各自的历史结论。各版本的验证范围以[公开验证摘要](../reports/PUBLIC_VALIDATION.md)和[更新记录](../CHANGELOG.md)为准。

仅校验备份时，旧格式缺少摘要的项目应单独看待。检查更新需要联网。显式执行 `sbm self-update check` 或在已打开的菜单选 **19 → v**、**30 → 5** 时，检查入口遇到待恢复事务会提示并退出。无参数启动仍会先处理恢复。

此清单区分未修复行为、待复现疑点与使用限制；测试通过不代表问题清零。公开记录不包含测试环境标识。

| 状态 | 未完成项及影响 |
|---|---|
| 巡检安装 | 使用旧管理器升级后需重开一次 `sbm`，纯 CLI 可执行 `sbm cert install`。无法确认归属的同名文件可能阻止接管，请先核实来源。 |
| 证书续期 | 巡检负责本机检查和告警，实际续期由 sing-box ACME 负责。SSH 提示取决于系统登录消息设置，无外部推送。无 ACME 节点时跳过，纯 UDP / QUIC 仍须外部客户端验证。见[告警处理](USER_GUIDE.zh-CN.md#证书巡检与续期告警)。 |
| 证书修复 | 新装和旧版升级均需在 **32 → 3** 单独授权自动修复。补签要求已有有效账户，域名需能核对到本机公网地址。无法确认地址、验证端口冲突或触发限流都可能阻止补签。切换或恢复证书可能暂时中断 sing-box。 |
| 备份范围 | **18 / 19** 不备份或恢复 ACME 缓存。请用 **32 → 7** 查看和恢复独立的证书备份。备份含私钥，严格限制访问。 |
| 访问范围 | 通过节点可访问 VPS 公网地址上的所有可达服务，适用于所有节点用户。客户端需将流量交给节点。面板域名按 DNS 连接，旧例外中的固定 IP 随迁移移除。仅监听回环或内网的服务仍无法由节点直接访问。 |
| 迁移与回退 | 主菜单、概况及菜单 31 反映磁盘配置。旧规则保留至确认 **31 → 1** 或提交下一次节点配置。管理器回退前先经 **19** 恢复迁移前的配置和运行版本。 |
| 检查范围 | **30 → 5** 仅在管理器版本与最新签名正式版相同时，逐一对照签名摘要。跨版本检查只比较本地副本，不能据此确认本机版本的来源。 |
| 使用限制 | 菜单 27 的 BBR 是整机 TCP 参数，开启期间影响同机其他 TCP 服务；v3.6.0 起关闭时恢复开启前记录的设置，旧版开启的主机无记录时回退为 cubic。 |
| 使用限制 | SagerNet APT 公钥指纹已固定；若官方更换密钥，安装会拒绝并提示，需从官方渠道独立核实后升级管理器。 |
| 使用限制 | 审计日志保留最近 20 个封存段（约 10 万条），更早的段会被清理；损坏只警告，隔离修复前新操作不能写入该链。 |
| 兼容边界 | 旧版已经清理的审计尾段没有保留边界证据，仍会提示无法核实；不能事后证明为何缺失。新版格式 4 的轮转日志不能由旧管理器读取，回退不会转换审计格式。 |
| 恢复边界 | 缺失审计记录不能靠 repair 重建；需恢复相符的私有备份。修复隔离的封存段不自动清理，保留证据也会占用磁盘。 |
| 使用限制 | BBR 原设置无法恢复时会保留记录并返回失败；菜单 27 可重试，但不能保证内核接受原参数，需人工排查。 |
| 使用限制 | 公网检测源全部不可达且网卡无公网地址时，需要管理员用 `sbm security public-ip add` 确认地址。确认列表同时用于节点地址核对和补签前的 DNS 检查。 |
| 使用限制 | v3.6.3 起每个 UDP 会话只能发往首包通过检查的一个目的地，依赖全锥形 NAT 的应用可能无法连接。旧版的 UDP 验收覆盖 SOCKS 和 Shadowsocks 入站，其他协议的测试情况见对应版本记录。 |
| 工具边界 | 隐私规则不能识别任意未知账号、少见域名或内部名称；正式发布必须结合非空私有精确匹配清单与人工复核。完整历史 / Release 下载审计尚未接入自动 CI。 |

v3.6.7 修复了一键入口和独立安装器在真实终端确认时的 `File or stream is not seekable`；签名验证与安装确认仍然保留。此次新增安装验证使用 Debian 练手机上的独立挂载命名空间，未连接报告问题的新 Ubuntu 主机，不能等同于该主机已安装验收。

本机公网地址无需登记为例外。回环、私网、链路本地、云元数据和组播地址仍受限制。当前策略拒绝 NAT64、6to4、Teredo 等转换前缀，相关网络可能受影响。

首次引导器依赖 GitHub HTTPS，必须独立建立首次信任。菜单 18 是配置与运行版本备份，不是整机备份，ACME 缓存不随恢复回退。旧外部缓存的清理申请不代表已经全部删除。

v3.6.1 本地已修复本轮四项边界：审计轮转并发误删、缺段误报正常清理、BBR 恢复失败丢记录并报成功，以及公网检测接受组播。审计追加只校验当前段；完整保留历史需运行 `sbm audit`。独立锁要求所有并发写入者使用新版，不能保证与绕过该锁的旧版独立引擎混写。处理方法见[手册第 17 节](USER_GUIDE.zh-CN.md#17-v361-边界修复与故障处理)。BBR 内核切换仍只用替身验证；v3.6.6 的菜单和管理器升级实机验收另见公开验证摘要，签名及发布验收见 Release 正文。

v3.6.0 已修复：BBR 原设置恢复、APT 公钥指纹固定、审计日志分段轮转、公网地址多源检测与管理员确认。BBR 使用替身验证，未在真实内核上切换。v3.5.9 已修复：连接中途断开导致的静默截断不再绕过重试，元数据解析错误提示更明确。v3.5.8 已修复：failed 且无主进程的停止误报、dig 失败的原始错误、.object-* 暂存遗留、根目录旧校验文件，以及 GitHub 读取重试不统一。failed 状态停止使用替身验证，尚未在真实 systemd 主机复现。v3.5.7 处理了最低环境诊断、公开记录引用、Git 跟踪、严格隐私清单、安装器死代码及 SSH 上传降级。上表其他事项未声称已修复。

## English

Document scope is v3.8.1. Earlier findings retain their historical scope. See [validation records](../reports/PUBLIC_VALIDATION.md) and the [changelog](../CHANGELOG.md) for version-specific coverage.

After an upgrade from an older manager, reopen `sbm` once or run `sbm cert install` from the CLI. Inspect conflicting files before replacing them. The monitor checks locally and reports problems. The sing-box ACME client handles renewal. SSH warnings require login messages to be enabled. There is no external notification. Checks skip hosts without ACME nodes. UDP/QUIC-only nodes still need an external client test. See [renewal alerts](USER_GUIDE.en.md#certificate-checks-and-renewal-alerts).

Both new and upgraded hosts require opt-in through **32 → 3** for automatic repair. Reissuance needs an existing valid account. Unverifiable DNS records, occupied challenge ports and rate limits may prevent issuance. Public addresses confirmed with `sbm security public-ip` are used for both node address checks and DNS checks before reissuance. Switching or restoring certificates can briefly interrupt sing-box. Use **32 → 7** to review and restore dedicated certificate backups. They contain private keys and require restricted access.

Legacy backups without digests are reported separately. Update checks require network access. Explicit `sbm self-update check` and **19 → v** or **30 → 5** in an open menu report pending recovery and exit the check. Normal startup still processes recovery first.

The v3.6.1 review recorded fixes for four boundary defects found in v3.6.0: audit rotation races, missing retained segments reported as pruning, lost BBR recovery records/false success, and acceptance of multicast addresses. Usage limits: BBR is host-wide while enabled (v3.6.0 restores recorded settings; hosts enabled by older versions fall back to cubic); a rotated SagerNet APT key is refused until verified and pinned in a manager update; only the newest 20 audit segments are retained; hosts without reachable detection sources or interface public addresses need `sbm security public-ip add`.

Legacy audit gaps cannot be retrospectively proven as retention; they are explicitly reported as unverified. Older managers cannot parse format 4 rotation headers, and rollback does not convert the logs. All concurrent writers must honor the stable lock; mixed old independent backends are not protected. Appends check only the current segment; `sbm audit` checks retained history. Missing records require matching backup material; repair cannot recreate them. Repair evidence is retained outside automatic cleanup and uses disk space. BBR recovery keeps the saved record on failure but cannot force a kernel to accept settings; menu 27 offers retries. See [guide section 17](USER_GUIDE.en.md#17-v361-boundary-fixes-and-recovery). BBR kernel changes use a sysctl double; v3.6.6 live navigation/manager-upgrade validation is recorded in the public validation summary. Signing and publication verification are recorded in the Release notes.

All node users can try to reach any available service on the VPS's public addresses. The client must route the traffic through the node. Panel hostnames follow DNS once the old address pin is removed. Loopback, private, link-local, metadata and multicast destinations remain blocked.

The main menu, overview and menu 31 report the configuration on disk. Existing routes remain until you confirm **31 → 1** or commit a node configuration. Restore the pre-migration configuration and runtime in **19** before rolling back the manager. **30 → 5** compares each installed file to the signed digest only when versions match. Across versions it compares the local copies to each other without verifying their provenance.

Since v3.6.3 each UDP session reaches only the destination checked on its first packet. Applications relying on full-cone NAT may fail. Earlier UDP tests covered SOCKS and Shadowsocks inbounds. Consult each version's validation records for protocol coverage.

Privacy patterns cannot identify arbitrary unknown accounts or internal names. Maintainer publication requires a non-empty private exact-match list and human review; full history/Release collection and auditing are not automated CI. Transition prefixes such as NAT64/6to4/Teredo are denied. Establish initial bootstrap trust independently. Menu 18 is a configuration/runtime backup, not a whole-machine backup; ACME cache is not rolled back. An external-cache removal request does not prove deletion.

v3.6.0 restores recorded BBR settings, pins the APT key fingerprint, rotates the audit log and adds multi-source public-address detection with operator confirmation (BBR verified with a sysctl double, not a live kernel). v3.5.9 makes truncated responses (early EOF against a declared Content-Length) retryable and reports malformed metadata clearly. v3.5.8 fixes the failed-but-exited stop false negative, raw dig errors, leftover .object-* staging directories, the stale root checksum sidecar and non-uniform GitHub retries. The failed-state stop is verified with a systemctl double, not yet on a live systemd host. v3.5.7 addressed dependency diagnostics, public evidence references, Git tracking, strict privacy prerequisites, installer dead code and local-upload downgrade checks. The remaining items above are not claimed fixed.

v3.6.6 修复菜单取消/返回的六类问题；选择页 0、表单 /cancel 和输入结束不再误报操作失败。BBR 确认前不加载模块。未穷举每种协议的全部字段；运行时、网络或内核限制并未因此消失。

v3.6.6 fixes the six cancellation/navigation issue categories and defers BBR module loading until consent. Tests do not exhaust every protocol field or remove runtime, network or kernel limitations.

v3.6.7 fixes `File or stream is not seekable` at real-terminal confirmation in both installation entries, preserving signature checks and consent. New installation validation uses a private mount namespace on the authorized Debian practice host. The newly reported Ubuntu host was not contacted or validated.
