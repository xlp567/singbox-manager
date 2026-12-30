# Changelog / 更新记录

## v3.8.1

### 中文

- 菜单 **32** 新增自动修复开关、立即诊断、隔离补签、历史、独立证书及账户备份恢复、临期阈值。新装和旧版升级均默认只巡检。升级后重开 `sbm`，用 **32 → 1** 复核，再按需在 **32 → 3** 输入 `yes` 授权。
- 修复任务与只读巡检分离。只有绑定的签发机构、域名和账户满足条件时才会处理。首次发现异常后再独立复核，优先复用有效证书或从已验证备份恢复原账户。缺少可信凭据时停止，不注册新账户。
- 申请前检查 ACME 活动、服务、时间、域名、验证端口和冷却期。管理器共用申请上限为 24 小时 1 次、7 天 2 次，签发机构要求更长等待时继续等候。**32 → 5** 手动补签也使用该额度。
- 切换前验证证书、私钥、账户、信任链和回滚备份。切换可能短暂中断 sing-box。失败时恢复原文件并检查服务，中断记录供下次恢复。常规菜单 18 / 19 不包含 ACME 缓存，证书备份请使用 **32 → 7** 并严格保密。不会自动改 DNS、防火墙或停用其他服务。

### English

- Menu **32** adds opt-in repair, immediate diagnosis, isolated reissuance, history, dedicated certificate and account backups, restore and expiry thresholds. Fresh installs and upgrades keep repair off by default. Reopen `sbm` after upgrading, run **32 → 1**, then confirm **32 → 3** with `yes` to opt in.
- Repair runs separately from read-only inspection. It rechecks a persistent fault and binds consent to the provider settings and account. It prefers a usable certificate or a verified backup of the authorized account. It never registers a new account.
- Preflight checks cover ACME activity, service state, time, DNS, challenge port and cooldown. The manager allows one attempt per 24 hours and two per seven days across manual and scheduled requests. Longer issuer delays take precedence.
- Validation covers the certificate, key, trust chain, issuer account and rollback snapshot. Switching may briefly interrupt sing-box. Failure triggers rollback and health checks. A journal supports interrupted operations. Regular **18 / 19** snapshots exclude ACME data. Protect the dedicated backups in **32 → 7**. No automatic DNS or firewall changes or termination of unrelated services.

## v3.8.0

### 中文

- 新装管理器会启用每小时证书巡检。旧版通过菜单 **30 → 2** 升级后，再打开一次 `sbm`，或执行 `sbm cert install`。已知独立版通过四项文件核对后原位接管。遇到同名外部文件时保留原文件并提示。
- 菜单 **32** 提供状态、立即巡检和组件修复。命令行使用 `sbm cert status`、`sbm cert check`、`sbm cert install`。无托管 ACME 节点时跳过检查。
- 核对签发账户、证书有效期、续期计划、近期错误及本机 TCP 实际证书。发现异常时提供处理提示，并通过本机日志和支持动态 MOTD 的 SSH 登录页提醒。UDP 入口不作在线握手判定。
- 自动续期仍由 sing-box 执行。巡检不删除缓存、不重签证书、不改节点、不重启代理。变更签发机构或账户时，发布预览会提示核查续期归属。

### English

- Fresh installs enable hourly certificate checks. After updating an older manager via **30 → 2**, reopen `sbm` once or run `sbm cert install`. Adoption of the known standalone monitor requires four matching files. Conflicting third-party files are left intact.
- Menu **32** and `sbm cert status|check|install` show status, run a check or repair the monitor. Hosts without an enabled managed ACME node skip certificate checks.
- Check issuer account ownership, expiry, the renewal schedule, recent errors and the certificate served by local TCP listeners. Warnings appear locally and on SSH login where dynamic MOTD is enabled. No live UDP handshake is inferred.
- sing-box still renews certificates. Checks never purge caches, request issuance, modify nodes or restart the proxy. Change previews flag issuer and account changes.

## v3.7.5

### 中文

- 连接节点后，可通过本机公网 IP 或解析到公网地址的域名访问 SSH、面板及其他可达服务，无需逐端口登记例外。**所有持有节点凭据的人都可能访问这些端口。** 迁移前请检查防火墙、管理服务认证和节点分享范围。内网、回环、链路本地及元数据拦截和 UDP 目的地绑定保留。
- 菜单 31 可识别旧模板并单独迁移。主菜单和概况提示磁盘配置状态。无变更时不重启，无法匹配的手工配置不自动覆盖。
- 发布节点前按序号预览增删改和启停，确认后再次核对草稿、配置、核心和端口。已有草稿请先用菜单 22 处理。成功后用菜单 9 查看凭据或二维码。
- 菜单 30 → 5 将本机两份脚本分别与同版本签名正式版核对。另改善证书已过期和 Reality 目标未协商 HTTP 协议时的提示。

**升级**　先用菜单 30 → 2 升级管理器。此步不改节点，不重启核心。已有服务器如需直接管理本机，请在核对访问范围后使用菜单 31 → 1 或 `sbm security apply`。这一步会创建备份并短暂重启 sing-box，后续正常发布节点也会采用新规则。需要回退配置时用菜单 19 恢复迁移前备份。管理器回退与配置恢复是两个操作。

### English

- Reach services on the VPS through a node using its public address or a name resolving to it. Per-port exceptions are retired. **Every node user can attempt to connect to reachable public services.** Check authentication, firewall rules and who holds credentials before migration. Private, loopback, link-local and metadata destinations remain blocked. UDP sessions stay bound to their first destination.
- Menu 31 recognizes historical templates and migrates them separately. The dashboard and menu report on-disk state. Reapplying the current policy skips the restart. Unrecognized edits are rejected.
- Review node changes by position before applying. The manager rechecks the draft, configuration, runtime and ports after confirmation. Resolve pending drafts in menu 22. Open menu 9 to view credentials or QR codes.
- Menu 30 → 5 compares each installed copy with the signed release when versions match. Expired certificates and Reality targets without negotiated HTTP ALPN now have clearer diagnostics.

**Upgrade**　Use 30 → 2 to update the manager without changing nodes or restarting the runtime. To migrate existing hosts, review the exposure and use 31 → 1 or `sbm security apply`. This creates a backup and briefly restarts sing-box. Subsequent node deployments also use the new policy. Restore the pre-migration backup in menu 19 to revert the configuration. Rolling back the manager is separate.

## v3.6.9

SSH 上传前在本机确认。取消、完成安装和副本已一致分别显示结果。安装后核对远端回执与两个脚本摘要。菜单 19 的仅校验、菜单 30 的检查更新及 `sbm self-update check` 在检查入口遇到待恢复事务时提示并退出，普通启动保留自动恢复。

The SSH helper requests consent before upload, distinguishes cancellation, installation and identical copies, and verifies the installation receipt and both installed digests. Backup verification and manager update checks report pending transactions at the inspection entry point and exit. Normal startup retains automatic recovery.

## v3.6.8

菜单 19 输入 `v` 仅校验全部已完成备份。旧格式无摘要会单独标出。菜单 **30 → 5** 或 `sbm self-update check` 显示已签名的最新正式版和两个已安装副本的摘要。菜单 25 从对应版本的正式 Release 核验本机安装副本后修复快捷命令，需要联网。版本不一致请用菜单 30。SSH 上传升级由服务器上已安装的 sbm 验签和确认。 恢复前核对每条清单记录与目标文件的对应关系。

Enter `v` in menu 19 to verify all completed backups. Legacy backups without hashes are reported separately. Menu **30 → 5** or `sbm self-update check` shows the signed stable release and both installed file digests. Menu 25 verifies the installed copy against its matching signed release online before repairing the shortcut. Use menu 30 for version changes. SSH uploads are verified and confirmed by the installed manager. Recovery validates both manifest rows in target order before writing.


## 3.6.7 — 2026-11-13

- 修复一键首次安装在签名通过后报 `File or stream is not seekable`：安装入口与独立安装器均改为分别读取和写入控制终端，不再以需要 seek 的 `r+` 模式打开 `/dev/tty`。
- 保留固定公钥验签与先确认后执行；取消、空输入、EOF、Ctrl+C 均不会执行下载的安装器。已有管理器继续使用菜单 30。
- 增加真实控制终端回归，覆盖 Python 标准输入为管道的启动方式、内嵌安装入口和独立安装器。安装仍不创建节点、不重启代理。

Fix first installation failing with `File or stream is not seekable` after signature verification. Both the bootstrap and standalone installer now use separate read/write terminal streams instead of seek-dependent buffered `r+`. Pinned-key verification and consent-before-execution remain mandatory. Add real controlling-terminal regressions for piped Python stdin, the bundled loader, direct installation and cancellation. Existing managers continue to use menu 30; first installation does not create nodes or restart proxies.

## 3.6.6 — 2026-11-13

- 统一选择页 0、表单 /cancel、确认取消与 EOF；正常取消不再报错或要求二次返回，草稿保留规则不变。
- 修复菜单 30 取消/失败也退出管理器的问题；只有安装成功才退出，失败提示保留。
- 节点/恢复/清理选择支持返回和重输，节点删除、凭据重置及模块移除取消独立记录。
- BBR 模块加载移至用户确认后；回滚失败不会被取消状态掩盖。
- 新增实际动作、Python 引擎、伪终端、审计与无写入回归；实机与发布验证见公开验证摘要和 Release 正文。

Unify selection `0`, form `/cancel`, confirmation cancellation and EOF without double returns or false errors. Keep saved drafts. Menu 30 exits only after a successful manager installation and retains failures. Add retry/return handling for node, restore and cleanup choices; audit cancellation distinctly. Defer BBR module loading until consent and preserve rollback failures. Add real-action/engine/terminal and no-write regressions; see public validation and Release notes for deployment evidence.

## 3.6.5 — 2026-11-13

- 修复菜单 31、22、28 选择 `0` 返回后仍需再输入 `0` 的问题；菜单 30 的 `0` 也统一返回主菜单。真实操作结果仍停留供查看，成功升级后仍退出以重新载入脚本。
- 四个子菜单的无效输入只重试提示，保留草稿菜单空行默认项；正常返回记录为审计成功，直接 CLI 子菜单返回时仍以成功状态退出。
- v3.6.4 的实机验收遗漏了子菜单返回路径。本版增加真实菜单处理与清理逻辑的回归测试，不再只以替身 action 验证这一行为。

- Fix the extra result pause after returning with `0` from menus 31, 22 and 28. Menu 30 now also returns to the main menu with `0`; actual results still wait for acknowledgement and a completed update still exits for reloading.
- Invalid submenu choices retry only the prompt; the draft menu retains its blank-input default. Navigation is audited as success and direct CLI submenus still exit successfully.
- v3.6.4 live acceptance missed submenu return paths. New regressions exercise the real submenu/action/cleanup functions rather than replacing the action dispatcher.

## 3.6.4 — 2026-11-13

- 交互菜单操作后停留在结果页，输入 `0` 返回主菜单；无效输入只重试提示，不再重打整张菜单。终端切页只清理当前画面，保留终端滚动历史。直接 CLI 命令保持输出后退出；实时日志 `Ctrl+C` 与管理器升级的退出行为保持不变。
- Interactive actions keep their result visible until `0` returns to the main menu. Invalid input repeats only the prompt. Terminal page changes preserve scrollback; direct CLI commands, live-log interruption and manager-update exit behavior are unchanged.

## 3.6.3 — 2026-11-12

- 修复出口保护的 UDP 缺口：sing-box 只按 UDP 会话的首个数据包匹配路由，旧规则下同一会话的后续数据包可到达回环、内网或本机地址的 UDP 端口。放行规则加入 `udp_connect`，每个会话只连接首包通过检查的目的地；TCP 拦截不变。
- 策略标识升为 `public-only-v2`。已应用旧规则的配置仍按原模板精确识别，不阻挡节点修改；`sbm security status` 提示旧版规则，**31 → 1** 或 `sbm security apply` 确认后刷新。
- 一个 UDP 会话只能发往一个目的地，依赖全锥形 NAT 的应用可能受影响。应用新规则后回退到 v3.6.2 或更早的管理器前，需先恢复应用前的备份。

- Close a UDP gap in the egress policy. sing-box routes a UDP session by its first packet, so later packets of an admitted session could reach UDP ports on loopback, private or host addresses. The allow rule now sets `udp_connect`, binding each session to the checked destination. TCP denial is unchanged.
- The policy marker becomes `public-only-v2`. A configuration applied by earlier versions is still recognized exactly and does not block node changes. `sbm security status` reports the older rules; refresh with **31 → 1** or `sbm security apply`.
- One UDP session reaches one destination, which can affect applications relying on full-cone NAT. Restore the pre-apply backup before rolling back to manager v3.6.2 or earlier.

## 3.6.2 — 2026-11-12

- 菜单 31 增加可独立启用和撤销的本机 SSH、3X-UI 面板例外。仅匹配已核对的本机公网 IP 和指定 TCP 监听端口；面板可选用固定到该 IP 的精确 HTTPS 域名。
- 默认保持原有出口拦截。生效前复核本机地址和监听进程；配置仍走现有备份、确认及回滚事务。

- Add independent SSH and 3X-UI panel exceptions in menu 31, scoped to a verified local public IP and exact TCP listener port. Optionally pin the panel's existing HTTPS hostname to the verified IP.
- Preserve strict egress defaults. Recheck interface addresses and listener ownership before applying through the existing backup, confirmation and rollback transaction.

## 3.6.1 — 2026-10-20

- 审计使用独立锁串行化追加、轮转、清理与修复，校验取得同一把共享锁，修复替换日志后并发写入误删新段的问题。
- 轮转首行记录受哈希保护的实际保留边界；保留范围内缺段报错，旧版无法证明的尾段清理明确提示未知。隔离修复同时保存封存段证据。
- BBR 恢复失败保留原设置并提供菜单 27 重试；只有写入和读回都成功才删除恢复记录，不再错误报告“已撤销”。正常恢复不加载其他 sysctl 配置。
- 公网检测及管理员确认统一拒绝组播、未指定和其他非公网单播地址。菜单 29 补齐审计锁与恢复记录位置。

- Serialize audit append, rotation, pruning and repair with a stable sidecar lock; readers share it, preventing replacement races from deleting newer segments.
- Hash-bind the actual retention boundary. Reject missing retained segments and report legacy tail gaps as unverified; preserve sealed evidence during corrupt-current repair.
- Keep saved BBR settings after incomplete restoration and offer a confirmed retry in menu 27. Require successful writes and readback before removing recovery records; normal recovery avoids unrelated sysctl reloads.
- Require public unicast for detection and operator confirmation. Menu 29 lists audit locking and recovery records.

## 3.6.0 — 2026-10-20

- BBR（菜单 27）开启前记录原拥塞算法与队列规则，关闭时恢复这两项；开启被系统拒绝时也恢复。旧版开启、没有记录的主机仍回退为 cubic，并重新加载系统 sysctl 配置。
- SagerNet APT 公钥固定完整指纹 `2C317FBD5D886B4E89BAE8DA6D9152172A2B2F0C`：必须恰好一把主密钥且指纹一致才写入 APT 源；菜单 12 检查已安装公钥。指纹由两个官方地址的同一公钥与多个独立公开项目交叉核对。
- 审计日志分段轮转：当前段达到 5000 条或 2 MiB 时封存为只读 gzip，新段首行用哈希链接上一段，追加只校验当前段；保留最近 20 段，`sbm audit` 逐段核对摘要与链接。旧审计文件无需迁移。
- 公网地址核对不再只依赖 ipify：每个协议族依次尝试多个 HTTPS 检测源，并合并网卡上的公网地址；NAT / 浮动 IP 主机可用 `sbm security public-ip add <IP>` 确认地址（只接受公网地址，不改节点、不重启服务）。

- BBR (menu 27) records the original congestion control and qdisc before enabling and restores both when disabled, including after a rejected enable. Hosts enabled by older versions without a record still fall back to cubic and reload system sysctl settings.
- Pin the SagerNet APT key's full fingerprint `2C317FBD5D886B4E89BAE8DA6D9152172A2B2F0C`; exactly one primary key must match before APT sources are written, and menu 12 checks the installed key. The fingerprint was cross-checked across both official endpoints and several independent public projects.
- Rotate the audit log: at 5000 entries or 2 MiB the current segment is sealed as read-only gzip and the next segment's first row links its hash. Appends verify only the current segment; the newest 20 segments are kept and `sbm audit` verifies each digest and link. Existing logs need no migration.
- Public-address checks no longer depend on ipify alone: several HTTPS sources are tried per family and global interface addresses are included. NAT/floating-IP hosts can confirm addresses with `sbm security public-ip add <IP>` (public addresses only; no node or service change).

## 3.5.9 — 2026-10-20

- 修复连接中途断开时响应被静默截断：声明了 Content-Length 的响应提前结束时，读取函数现在报告不完整读取，交给共享重试（最多 3 次），不再把半截数据当作完整结果。
- GitHub 元数据 JSON 不完整或格式无效时，管理器自升级和两个安装入口都给出明确提示，不再显示原始解析错误；仍不会安装未验证文件。

- Fix silent truncation when a connection drops mid-response: a short read against a declared Content-Length now raises IncompleteRead, so the shared retry (up to 3 attempts) handles it instead of returning partial data.
- Incomplete or malformed GitHub metadata JSON now produces a clear error in manager self-update and both bootstrap entry points instead of a raw parser error. Unverified files are still never installed.

## 3.5.8 — 2026-10-20

- 停止服务时，systemd 保持 failed 但主进程已退出（MainPID=0）也视为已停止，不再误报失败并回滚；仍有主进程则拒绝。
- 节点域名 DNS 查询失败或超时（15 秒上限）时给出包含域名和记录类型的明确提示，不再显示原始命令错误；现有服务不改动。
- 运行对象垃圾回收在管理锁下清理强制中断遗留的 .object-* 暂存目录，不影响已完成对象及其他名称。
- 管理器自升级同步更新根目录 singbox-manager.sha256，并纳入备份与失败回滚；内容相同时仅修复过期校验文件。v3.5.8 之前的备份仍可恢复。
- GitHub 元数据、附件读取和两个安装入口统一自动重试：只对网络中断、超时、408 / 429 / 5xx 最多尝试 3 次；权限、跳转、大小、格式和签名失败立即停止，仍不会安装未验证文件。

- Treat a failed unit with MainPID=0 as stopped after `systemctl stop`; a lingering main process is still rejected.
- Report DNS lookup failures/timeouts (15 s bound) with the node name and record type instead of a raw command error.
- Runtime-object GC removes `.object-*` staging directories left by hard interruption, under the manager lock.
- Manager self-update refreshes the root `singbox-manager.sha256`, backing it up and rolling it back with the scripts; pre-3.5.8 backups still restore.
- Share one bounded retry (3 attempts, transport / 408 / 429 / 5xx only) across GitHub metadata, assets and both bootstrap entry points; permission, redirect, size, format and signature failures fail immediately.

## 3.5.7 — 2026-10-20

- 明确隐私检测测试的合成地址命名，避免将临时测试值误识别为真实 secret；不关闭或排除 CodeQL 规则。

- 明确 Debian 11+ / Ubuntu 20.04+、Python 3.8+、OpenSSH 客户端 8.1+ 的最低要求；安装入口提前检查，旧签名工具给出明确诊断。
- 公开说明改为引用脱敏验证摘要；回归确认管理核心可被 Git 正常跟踪，补充 private/ 排除。
- 隐私门禁增加缺失 / 空私有清单警告与 --require-private 严格模式，贯通源码清单、打包及历史 / Release 审计。
- 删除旧下载解码函数、遗留测试和未使用的 getpass；修正公开仓库读取失败提示。
- SSH 上传更新拒绝降级；确认前检查，写入前核对两个已安装入口。主动回退仍使用明确确认的本机备份流程。

- Clarify synthetic-address fixture naming without disabling or excluding CodeQL rules.
- Document/enforce Debian 11+ / Ubuntu 20.04+, Python 3.8+ and OpenSSH client 8.1+; distinguish unsupported signature tools from invalid signatures.
- Point public manuals to sanitized validation; verify Git tracks the core and excludes private/.
- Warn about missing/empty private identifiers and add --require-private across source preparation, packaging and history/Release auditing.
- Remove the obsolete download decoder, its legacy test and unused getpass; correct public-repository error guidance.
- Reject SSH-upload downgrades before consent and check both installed entry points before writing. Explicit local-backup rollback remains available.

## 3.5.6 — 2026-10-20

- 所有协议统一加入出口保护，拒绝本机、私网、链路本地和元数据访问；域名解析后再次检查，失败时拒绝。新增菜单 31 / security CLI，以及精确识别旧模板的事务迁移。
- 审计写入失败只警告；新增 audit repair，隔离原损坏文件并将摘要及最后有效哈希续接到新链。
- 运行文件快照按摘要去重、硬链接复用；跨文件系统回退复制；自动保留最近 10 份自动快照，手动 / 旧版 / 待恢复备份保留，旧核心清理不影响恢复。
- 安装 / 自升级改为最新正式 Release、固定 Ed25519 公钥签名及版本绑定清单；确认前静态校验，不执行候选脚本。源码包同步安装入口、公钥、签名和中英文说明。
- 隐私检查增加常见裸域名识别，以及可达 Git 历史、Release 正文和下载包的只读检查工具；原始测试环境信息仅保存在私有目录。

- Apply shared egress protection across protocols, resolving domains before rejecting private/local/metadata destinations. Add menu 31 / security CLI and exact legacy-template migration through normal transactions.
- Audit-write failures warn; audit repair preserves the corrupt original and links its digest and last valid hash into a new chain.
- Deduplicate runtime backup objects with portable snapshot hard links and cross-filesystem copy fallback. Retain 10 automatic snapshots; preserve manual/legacy/pending backups and restore after runtime pruning.
- Install/update only from the latest formal Release, with pinned Ed25519 signatures, tag-bound manifests and static checks before consent. Include signed bootstrap assets and bilingual documentation.
- Extend privacy review to common bare domains and provide a read-only history/release audit tool. Keep all raw environment identifiers and evidence private.

## 3.5.5 — 2026-10-20

- 菜单 16 接入与 15 / 17 相同的服务事务入口：快照、停止状态与主进程检查、失败 / 中断回滚、审计。
- 停止服务不依赖可用配置或运行程序；启动 / 重启继续执行兼容性、配置与运行健康检查。
- 清理源码中残留的部署标识，验收脚本改用私有目标标记与显式进程基线；原始实机报告从发布清单移除。
- 源码发布和打包增加隐私门禁，扫描地址、SSH 端口、凭据和解码后的 Python 引擎；补充中英文说明和回归测试。

- Menu 16 now shares transactional service control with 15 / 17, including snapshots, stopped-state / PID checks, audit and rollback after failure or interruption.
- Stopping works even with invalid configuration or a missing runtime. Start and restart retain validation and running-health checks.
- Remove deployment identifiers from source, parameterize acceptance guards and exclude raw live-server reports from publication.
- Add shared source/package privacy checks, decoded-engine scanning, bilingual documentation and regression coverage.

## 3.5.4 — 2026-10-20

- 公开发布准备：MIT 许可证、中英文介绍与完整操作手册。
- 新增 `install.sh`，公开仓库支持短命令安装，无需 GitHub 令牌。
- 管理器升级优先匿名读取公开仓库；旧版遗留令牌不再阻挡公开读取，私有仓库仍可回退只读凭据。
- 保留 27 项原有菜单、九种协议、v2.4 配置兼容、校验、备份与恢复。

- Public distribution: MIT license, Chinese/English READMEs and user guides.
- Short `install.sh` bootstrap without GitHub credentials for the public repository.
- Public-first manager updates, with read-only credential fallback for private repositories.
- Existing menu numbers, nine protocols, legacy configuration compatibility and recovery remain supported.

## 3.5.3 — 2026-10-20

首次 GitHub 安装入口、固定提交下载、隐藏令牌、既有管理器保护；随后补充单行私有安装入口。

Initial GitHub bootstrap with pinned downloads, hidden credentials, existing-manager protection and a private one-line entry.

## 3.5.2 — 2026-10-19

官方版本查询小分页、稳定版备用接口、有限重试；查询失败不再把旧记录显示为最新。

Smaller official release queries, an independent stable endpoint, bounded retries, and honest cached-status reporting.

## 3.5.1 / 3.5 / 3.0

历史功能与验证记录见 [测试与部署结果](测试与部署结果.md)。

See the [historical validation records](测试与部署结果.md) for earlier versions.
