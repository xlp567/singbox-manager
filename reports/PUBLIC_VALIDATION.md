# 公开验证摘要 / Public validation summary

原始日志、真实地址、SSH 端口、主机名、节点域名、登录资料及备份位置仅保存在私有目录；以下只发布能力与结果。

## v3.8.1

- 本机 600 项自动化测试、Bash 语法、ShellCheck 和分发摘要检查通过。覆盖新装默认关闭、确认与取消、证书账户绑定、异常复核、申请冷却、文件权限、备份完整性、半途写入及回滚失败保留恢复记录。
- 授权 Debian 练手机上，使用真实 sing-box、临时 systemd 服务、隔离缓存和本地模拟 ACME 签发机构。新旧证书分别完成受信任的本机握手。自动补签测试模拟证书记录与签发账户不一致，复核后以已有账户取得新证书并验证实际服务。另验证账户密钥缺失时从已校验备份恢复且未下新订单。
- 换证后注入错误握手结果，核对原文件摘要和恢复后的握手。模拟切换中断后读取事务记录并恢复。另通过指定备份恢复、冷却期阻止重复申请、拒绝有效期更短的候选证书。练手机原节点不参与故障注入。
- 模拟签发机构预先授权测试订单，复核等待使用测试时间。未向公网签发机构申请证书或验证实际挑战，也未等待下一次自然续期。只读巡检与独立自动修复均不能保证外网可达。

Local checks passed 600 automated tests, Bash syntax, ShellCheck and distribution checksums. Coverage includes opt-in consent, cancellation, issuer binding, observation windows, request limits, permissions, backup integrity, interrupted writes and retaining a recovery journal after rollback fails.

On an authorized Debian practice host, a real sing-box runtime and disposable systemd unit used an isolated cache and a local mock ACME server. Tests verified trusted TLS handshakes before and after replacement, automatic reissuance after an account mismatch, recovery of a missing account key from a verified backup without a new order, rollback on an injected health failure, interrupted activation recovery, selected backup restore, cooldown enforcement and rejection of a shorter-lived candidate. No faults were injected into live nodes.

The mock issuer pre-authorized test orders. The observation clock was advanced for testing. Public CA validation, real issuance and the next natural renewal were not tested.

## v3.8.0

- 本机通过 501 项测试、Bash 语法、ShellCheck 和分发摘要。授权 Debian 练手机通过 499 项，缺少 Git 的两项用例仅在本机运行。
- 练手机通过九种内置协议回环、定制 SOCKS、按官方 Schema 生成的 Snell、57 项出口策略用例和十阶段隔离 systemd 测试。故障注入使用隔离实例。
- 练手机核对了真实签发账户、证书链和本机 TCP 入口。另用独立客户端经 AnyTLS 和 Hysteria2 分别验证外部 HTTPS、SSH 握手和面板 HTTPS，不提交管理凭据。定时巡检不会自行执行这些外部访问。
- 测试覆盖签发账户不匹配、计划续期逾期、证书临期、服务异常、外部文件冲突、安装回滚与重复安装。异常场景使用测试数据。未等待下一次正式续期，未实签 ZeroSSL，未将 UDP 入口的缓存检查计为线上握手。

Local checks passed 501 tests, Bash syntax, ShellCheck and distribution checksums. The authorized Debian host passed 499 tests. Two Git-dependent cases ran locally only. Live checks covered nine built-in protocol loopbacks, custom SOCKS, generated Snell, 57 routing cases and ten isolated systemd stages.

The host's issuer account, chain and local TCP certificate were checked. Separate AnyTLS and Hysteria2 clients reached external HTTPS, SSH and the panel over HTTPS without submitting administrator credentials. The hourly monitor itself makes no such external requests. Fixtures covered ownership mismatch, overdue renewal, expiry, service failures, file conflicts, rollback and repeat installs. The next scheduled renewal and live ZeroSSL issuance were not exercised. A cached certificate check does not prove a UDP handshake.

## v3.7.5

- 本机 450 项、授权 Debian 练手机 448 项通过。练手机缺少 Git，两项 Git 用例仅在本机运行。Bash 语法、ShellCheck 和分发摘要在本机通过。
- 两套官方核心分别完成九种内置协议的真实回环传输和 57 项出口用例。路由测试将通过策略的公开测试目的地映射到隔离监听。Debian 另通过自定义 SOCKS 和官方 Schema 生成的 Snell。内置 Shadowsocks 走内置适配器，未将它作为新模块验收。
- 临时 Reality 目标未声明 ALPN 时，Debian 实测两次握手失败。启用 HTTP 协商的三组对照共六次通过。正式回归使用支持 HTTP 协商的 TLS 1.3 靶站。
- 隔离 systemd 实例通过三次启停重启、策略迁移、运行失败回滚、强制中断及恢复、损坏审计操作与修复、备份保留共十阶段。故障注入未指向已有服务。
- 升级前两端核对完整备份。旧证书过期的初测未通过，使用原签发机构在隔离目录重新签发并验证。新策略和证书的隔离实例通过 AnyTLS、Hysteria2 的 SSH 握手与面板 HTTPS 检查，未提交管理凭据。此项不代表管理账户登录或未来自动续期已验证。

Local checks passed 450 tests, Bash syntax, ShellCheck and distribution checksums. The authorized Debian practice host passed 448 tests. Two Git-dependent checks ran locally only. Both official runtimes passed all nine built-in protocol transfers and 57 routing cases each. The latter map accepted test destinations to isolated listeners. Debian also passed custom SOCKS, generated Snell and ten isolated systemd stages covering service cycles, migration, recovery, audit repair and snapshot retention. Built-in Shadowsocks was verified through its own adapter.

On Debian the temporary Reality target failed twice without ALPN. Three HTTP negotiation variants passed six times in total. The initial external checks also detected an expired certificate before upgrade. A replacement from the existing issuer was verified separately after checking the backup on both sides. An isolated instance with the new configuration and certificate reached the host SSH banner and panel over HTTPS via AnyTLS and Hysteria2. Administrative login and future automatic renewal were not tested.

## v3.6.9

420 项本地测试通过，含 SSH 回执及待恢复标记回归。Bash 语法、ShellCheck 和分发摘要通过。练手服务器验收单独记录。

All 420 local tests passed, including SSH installation receipts and pending recovery during inspection. Bash syntax, ShellCheck and distribution checksum checks passed. Practice-server verification is recorded separately.

## v3.6.8 — 2026-11-18

macOS 与练手 Debian 各通过 418 项测试，含 8 项新回归；Bash 语法、ShellCheck、分发摘要通过。完整备份在远端与本地校验。隔离安装、备份校验分支、签名更新检查、同版本快捷命令修复通过，隔离前后已有节点 HTTPS 请求 12/12 成功，原服务进程和受保护文件一致。正式部署与匿名读回另见本版 Release 正文。

Both macOS and Debian passed all 418 tests, including eight new regressions, syntax, ShellCheck and checksums. The complete backup was checked on both sides. Isolated installation, backup verification, signed update inspection and shortcut repair passed. Existing nodes completed all 12 HTTPS requests before and after isolation. Protected processes and files matched the baseline. Publication and deployment results are recorded in the Release notes.

## v3.6.7 — 2026-11-13

- 修复公开一行安装入口及独立 Python 安装器用读写缓冲方式打开 `/dev/tty` 引发的 `File or stream is not seekable`。终端读写改为独立流；固定公钥验签、正式 Release 限制及执行前确认保持不变。
- macOS 与练手 Debian 各 **410/410** 项测试通过，含新增 **10 项真实终端回归**；Bash 语法、ShellCheck、分发摘要检查通过。新增测试不模拟 `/dev/tty`，覆盖旧错误复现、标准输入为管道、两个入口、确认前不执行、取消、空输入、EOF、Ctrl+C 和缺少控制终端时拒绝继续。
- Linux 私有挂载命名空间中，原版 v3.6.6 一行命令真实复现错误且没有安装文件；修复后的 Bash 与 Python 两个入口均完成真实 GitHub 下载、固定公钥验签、确认、安装与打开菜单后退出。发布前这两次下载的是当时最新稳定版 v3.6.6；候选入口在执行前单独以既有固定公钥验签。最终公开 v3.6.7 一行命令的发布后验收另记于 Release 正文。
- 首次安装测试将管理器、配置、状态、运行程序和数据路径绑定到临时空目录；既有节点不参与安装。完整备份已在远端与本地校验；练手机现有管理器保留 v3.6.6，节点配置、凭据、Runtime、原 sing-box / 3X-UI / Xray 进程、受保护文件和网络参数保持一致。没有连接报告问题的新 Ubuntu 主机，不将 Debian 隔离验证称作该 Ubuntu 主机验收。
- 当前源码及解码引擎严格隐私检查通过；历史与旧 Release 中 6 条已知作者邮箱提供商域名提示逐项人工复核，无未处理发现。原始记录和备份仅保存在私有目录。

Both macOS and the authorized Debian practice host passed **410/410** tests, Bash syntax, ShellCheck and distribution checksums. **10 new real-terminal regressions** reproduce the old failure and cover piped standard input, both entry points, consent before execution, cancellation, empty input, EOF, Ctrl+C and absence of a controlling terminal. The tty itself is never mocked.

A private Linux mount namespace reproduced the original v3.6.6 one-line failure without installed files. Both corrected entry points then completed actual GitHub downloads, pinned-key verification, confirmation, installation and menu entry/exit. Before publication these fetched the then-current stable v3.6.6; candidate entry files were independently signature-verified before execution. Post-publication checks of the final v3.6.7 one-line command are recorded in the Release notes. Installation paths were bound to empty temporary directories, preserving the existing v3.6.6 manager, node/configuration/credential/runtime bytes, original sing-box / 3X-UI / Xray processes, protected files and network settings. Complete backups were verified on both sides. The newly reported Ubuntu host was not contacted. Strict source privacy checks passed; six historical email-provider metadata warnings were reviewed, with no unresolved findings. Raw evidence remains private.

## v3.6.6 — 2026-11-13

- 六类导航问题已修复：菜单 30 仅成功安装才退出；取消删除/重置不报失败；选择页支持 0 返回和无效重输；确认取消不再二次等待；BBR 确认后才加载模块；EOF 作为取消处理。普通表单支持 /cancel，数值 0 和空默认值保持各自语义。
- macOS 与练手 Debian 各 **400/400** 项测试通过（新增 21 项），Bash 语法、ShellCheck 和构建摘要通过。测试使用实际菜单/动作/引擎，外部服务在临时目录中替代；包含真实伪终端、取消审计、草稿保留、失败升级和回滚失败不被取消掩盖。
- 练手服务器完整备份已在两端核验，通过原管理器验签完成 **v3.6.5 → v3.6.6**。三个真实终端轮次，共 **132/132** 条场景通过：取消、返回、无效输入重试、EOF、Ctrl+C、升级错误保留以及结果页停留。
- 两个既有 AnyTLS / Hysteria2 节点在升级前后各完成 3 次外部 HTTPS 请求，共 **12/12**。原节点凭据、配置、Runtime、sing-box / 3X-UI / Xray 原进程、8 项受保护文件及 BBR 参数均保持一致；未应用出口策略、未重启代理服务。
- BBR 模块加载/失败及启停、删除、恢复等破坏性分支在隔离环境验证，没有切换真实内核参数或中断现有节点。未穷举全部协议字段或所有网络故障；测试通过不等于不存在其他问题。GitHub 同版本拉取与发布匿名读回在 Release 正文另行记录；原始记录仅私有保留。

The six navigation issue categories are fixed with explicit cancellation separate from failure. Both macOS and the authorized Debian host passed **400/400** tests (21 added), Bash syntax, ShellCheck and checksums. Tests exercise real actions/engine/cleanup and terminal input while substituting external services in isolated directories. A verified full backup preceded the signed **v3.6.5 → v3.6.6** manager update. Three live-terminal rounds passed **132/132** scenarios, including invalid input, cancellation, EOF, Ctrl+C and visible update failures. Existing AnyTLS/Hysteria2 nodes passed **12/12** external HTTPS requests before/after. Configuration, credentials, runtime, original sing-box/3X-UI/Xray processes, eight protected files and host BBR settings stayed unchanged. Destructive branches and BBR loading were tested in isolation; no live kernel change, policy application or proxy restart was performed. Not every protocol field or network fault is covered. Release readback and GitHub updater verification are recorded separately; raw evidence stays private.

## v3.6.5 — 2026-11-13

- v3.6.4 的实机验证覆盖了六种结果页面，却遗漏了子菜单的 `0` 返回路径；原有替身 action 测试也不能证明真实子菜单的返回行为。本版先用真实子菜单 / action / cleanup 路径复现问题，再修复并补上 9 项回归（包括伪终端验证）。
- macOS 与授权练手 Debian 均通过 **379/379** 自动化测试、Bash 语法、ShellCheck 和脚本 SHA-256。明确验证菜单 **22、28、30、31** 的单次返回、连续进入退出、CLI 返回、无效选项重试、草稿空行默认、成功审计，以及外部失败不能误判为返回。真实操作结果仍保留等待。
- 练手 VPS 在真实终端连续 **3 轮**完成上述四个子菜单的 **12 次返回**、**24 次无效选项重试**；每次返回后立即选择节点列表，验证下一条操作不会被多余的结果等待吞掉。共 **18 次结果页**检查通过，另有 **12 个 CLI** 检查通过（含四个子菜单直接退出）。
- 完整备份已在服务器和本地核对；通过已安装管理器验签后，从 v3.6.4 更新到 **v3.6.5**。两个既有 AnyTLS / Hysteria2 节点在升级前后各完成 3 次外部 HTTPS 请求，共 **12/12**。配置、节点凭据、Runtime、sing-box / 3X-UI / Xray 原进程及受保护文件保持一致，无待恢复标记。
- 未调用出口策略应用、重启代理、切换核心或改动其他服务器。测试依赖只在私有目录解包。源码、内嵌引擎及发布说明经过严格隐私检查；历史 / Release 下载材料单独复核，签名与发布后匿名读回结果记录在 Release 正文。原始日志和备份不公开。

v3.6.4 live testing covered six result pages but missed submenu `0` returns; its replaced action dispatcher could not establish real submenu behavior. This release first reproduced the problem through the real submenu/action/cleanup functions, then added nine regressions, including a pseudo-terminal test. Both macOS and the authorized Debian host passed **379/379** tests, Bash syntax, ShellCheck and checksums. Three live-terminal rounds exercised **12 returns** from menus **22 / 28 / 30 / 31**, **24 invalid-choice retries**, an immediate node-list action after each return, **18 retained result pages** and **12 CLI checks**. Navigation remains a successful audited action; real results still wait, and external failures cannot masquerade as navigation. A full backup was verified remotely and locally before the signed v3.6.4 → **v3.6.5** manager update. The two existing nodes passed **12/12** external HTTPS requests before/after. Configuration, credentials, runtime bytes, original sing-box / 3X-UI / Xray processes and protected files stayed unchanged. No policy was applied and no proxy was restarted. Test tools and raw records remain private. Privacy/publication checks and anonymous readback are recorded separately in the Release notes.

## v3.6.4 — 2026-11-13

- macOS 和授权练手 Debian 各通过 **370/370** 自动化测试、Bash 语法、ShellCheck 与脚本 SHA-256 校验。新增 9 项菜单用例覆盖结果等待 `0`、结果页不派发其他菜单编号、无效选择不重画、失败信息停留、EOF、直接 CLI、日志中断和升级/恢复退出。Debian 首轮有两项因缺少 Git 报错；仅在私有测试目录解包 Git / ShellCheck 后，重跑完整套件通过，未安装系统软件。
- 在真实终端连续 **3 轮**检查菜单 2、9、12、14、26、29，共 **18 次**结果页停留、错误输入及 `0` 返回；核对可见画面清理序列且不清除滚动历史。另通过 **8 个 CLI** 不等待输入检查，以及实时日志 Ctrl+C、取消升级、结果页 EOF 三种真实终端退出路径。
- 练手机从管理器 v3.6.3 更新到 **v3.6.4**，安装前由已有管理器验证固定公钥签名、版本及摘要。完整备份在远端和本地均已核对。既有 AnyTLS、Hysteria2 节点升级前后各通过 3 次外部 HTTPS 请求，共 **12 次**。
- 配置、节点凭据、sing-box Runtime、sing-box / 3X-UI / Xray 原进程与受保护文件保持一致，无待恢复标记；未应用出口策略、重启代理服务或更改系统网络参数。测试只覆盖此次菜单变更及上述场景，不增加其他协议 / UDP 行为的实机覆盖承诺。
- 当前发布白名单及解码引擎严格隐私检查通过；公开历史及旧 Release 下载复核中的 6 条旧作者邮箱域名提示已逐项人工核对，无未处理发现。重复构建一致；最终签名附件、标签、默认分支和匿名读回结果在本版 Release 正文单独记录。私有连接资料、完整备份及原始日志未纳入发布。

Both macOS and the authorized Debian practice host passed **370/370** tests, Bash syntax, ShellCheck and distribution checksums. The initial Debian run had two errors because Git was absent; Git and ShellCheck were unpacked only into the private test directory, and the full suite then passed without installing system packages. Real-terminal acceptance completed **3 rounds / 18 result pages**, **8 nonwaiting CLI checks**, and live-log interruption, cancelled-update and EOF exits. The practice host was updated from v3.6.3 to **v3.6.4** through its installed manager after signature/version/hash validation and a complete backup verified remotely and locally. Both existing AnyTLS and Hysteria2 nodes passed three external HTTPS requests before and after (**12 total**). Configuration, credentials, runtime bytes, original sing-box / 3X-UI / Xray processes and protected files remained unchanged; there was no policy application, proxy restart or pending recovery. This does not extend live coverage to other protocols or UDP behavior. Strict current-source privacy checks and reproducible builds passed; six historical author-email provider warnings were individually reviewed, leaving no unresolved findings. Raw records remain private. Publication and anonymous download verification are recorded separately in the Release notes.

| 版本 / Version | 验证范围 / Validation | 结果 / Result |
|---|---|---|
| 3.5.1 | macOS / Debian；九协议、草稿、管理器升级 | 当时各 144 项通过，授权练手验收通过 |
| 3.5.2 | 官方版本查询失败处理 | 当时各 158 项通过 |
| 3.5.3 | 私有源首次安装与已有安装保护 | 当时各 174 项通过 |
| 3.5.4 | 匿名安装、管理器升级、节点连接 | 当时各 186 项通过，练手验收通过 |
| 3.5.5 | 事务停止服务、发布隐私 | 当时本地 208 项通过，未部署 |
| 3.5.6 | 四项安全 / 可靠性修复与实际部署 | macOS / Debian 各 246 项通过；下述实际验证通过 |
| 3.5.7 | 安装兼容、隐私前置条件与本地更新降级检查 | macOS 267 项通过；本次未部署 VPS |
| 3.5.8 | 停止状态、DNS 失败提示、暂存清理、根校验文件、统一重试 | macOS 281 项通过；本次未部署 VPS |
| 3.5.9 | 截断响应检测与重试、元数据解析错误提示 | macOS 289 项通过；本次未部署 VPS |
| 3.6.0 | BBR 原设置恢复、APT 指纹固定、审计分段轮转、多源公网地址 | macOS 311 项通过；本次未部署 VPS |
| 3.6.1 | 审计轮转互斥、保留边界、BBR 失败恢复记录、仅公网单播 | macOS 338 项通过；本次未连接或部署 VPS |
| 3.6.2 | 本机 SSH、3X-UI 面板管理例外 | 本地 347 项；1.14.4 隔离连通 39 项通过；未部署 |
| 3.6.3 | 出口保护 UDP 会话绑定、旧规则识别与刷新 | 本地 361 项；1.14.3 / 1.14.4 隔离连通各 43 项通过；未部署 |
| 3.6.4 | 菜单结果页停留、输入重试、CLI 保持直接退出 | macOS / Debian 各 370 项；实机 3 轮菜单及既有节点连接通过；已部署练手机 |
| 3.6.6 | 统一返回、取消和输入结束；确认后才加载 BBR 模块 | macOS / Debian 各 400 项；132 条真实终端场景；已部署练手机 |
| 3.6.5 | 修复子菜单重复返回，补齐真实子菜单验收 | macOS / Debian 各 379 项；实机四个子菜单各 3 轮通过；已部署练手机 |

## v3.6.3 — 2026-11-12

- 本地通过 361 项全量测试、Bash 语法、ShellCheck 和脚本 SHA-256 校验。新增 14 项覆盖放行规则的 UDP 绑定、策略标识、旧规则的精确识别与状态提示，以及旧规则主机上的状态查询、节点修改前检查、刷新、失败回滚和刷新后的外部修改检查。
- 官方 sing-box 1.14.3 与 1.14.4 在本机隔离环境下各通过 43 项 TCP/UDP 路由测试（不含管理例外时 31 项）。新增 4 项在同一 UDP 会话的公网首包之后，再向回环地址、IPv4 映射回环、`localhost` 和解析到回环的域名发送数据包，均未送达。同样的用例在 v3.6.2 源码上有 2 项失败（回环与映射回环的后续数据包到达了本机监听）。
- 另用内置 Shadowsocks 入站（真实加密，sing-box 作客户端）在本机复现并确认修复。Hysteria2、TUIC 及 TLS 协议的 UDP 未逐一测试。未连接或部署 VPS。

The 361-test local suite, Bash syntax, ShellCheck and script SHA-256 passed; 14 new tests cover UDP binding on the allow rule, the policy marker, exact recognition and reporting of the earlier rules, and status, pre-edit checks, refresh, failed-apply rollback and post-refresh tamper detection on a host running them. Official sing-box 1.14.3 and 1.14.4 each passed 43 isolated TCP/UDP cases (31 without management exceptions). Four new cases send a later packet of an admitted UDP session to loopback, IPv4-mapped loopback, `localhost` and a name resolving to loopback; none was delivered. Two of them fail against the v3.6.2 source. The gap and the fix were also reproduced locally through the built-in Shadowsocks inbound with a sing-box client. UDP over Hysteria2, TUIC and the TLS protocols was not tested individually. No VPS was contacted.

## v3.6.2 — 2026-11-12

- 本地通过 347 项全量测试、Bash 语法、ShellCheck 和脚本 SHA-256 校验，含提交前监听核对失败时保持服务的事务用例。无管理例外时，含地址快照及不含快照的样例配置与 v3.6.1 编译结果一致。
- 官方 sing-box 1.14.4 在本机隔离环境下通过 39 项 TCP/UDP 路由测试：原有 27 项拦截与公网路径，以及 12 项精确管理规则和负向用例。通过 SOCKS 测试规则匹配，测试目标替换为回环服务，未连接实际 SSH 或 3X-UI 服务，未部署 VPS。

Local verification passed the 347-test full suite, Bash syntax, ShellCheck and script SHA-256, including a transaction test preserving the service when the final listener check fails. Configurations without management exceptions match v3.6.1 for both fixtures. Official sing-box 1.14.4 passed 39 isolated TCP/UDP cases (27 existing and 12 management cases). The SOCKS tests exercise actual routing with loopback test targets, not live SSH or 3X-UI logins. No VPS deployment was performed.

## v3.6.1 — 2026-10-20

- 本机和完整源码包独立副本的自动化均 **338/338**；Bash 语法、ShellCheck 与管理脚本摘要检查通过。新增 **27 项**回归覆盖实际双进程轮转交错、读取互斥、稳定锁与符号链接拒绝、存在封存历史时当前段缺失、最新 / 中间段缺失、受哈希保护的清理边界、清理中断、旧版尾段告警与迁移、隔离修复证据保留、BBR 恢复失败 / 取消 / 重试 / 读回不符、非公网单播拒绝，以及菜单 29 路径。
- 使用缩小到 3 条的轮转阈值，控制写入进程在首进程替换日志后尝试写入：必须等待清理与追加完成，再成功追加；7 条操作记录全部保留。双进程轮转与并发读取各额外 **5 轮**通过。正常菜单本已有管理锁；本次修复的是独立审计写入者的轮转边界。
- BBR 失败保留、成功重试、重复失败保留原记录各额外 **3 轮**通过；全部使用 sysctl 替身，没有切换真实内核参数。
- 旧版保留 20 段后的尾段缺失无法追溯证明，将明确提示未核实；新轮转记录格式 4 的实际保留边界。旧管理器不理解格式 4，回退不会转换审计记录。缺失记录需相符备份，repair 不能重建；详情见中英文手册第 17 节。
- 本版的签名及发布验收另见 Release 正文；不连接或部署 VPS，不修改节点、sing-box Runtime、3X-UI 或 Xray。发布与服务器验收另行记录，历史实机结果不能算作本次验收。

Workspace and independently extracted source regression each passed **338/338**, including Bash syntax, ShellCheck and distribution checksums. **27 new cases** cover actual process interleaving, readers sharing the stable lock, missing current (with sealed history)/newest/middle audit segments, hash-bound retention, interrupted cleanup, legacy migration, repair evidence, failed BBR recovery/readback/retries, public-unicast validation and paths. With rotation reduced to 3 entries, a competing writer waits until the first writer finishes replacement/pruning/append, preserving all 7 action records; rotation and reader checks each passed **5 extra rounds**. BBR failed-restore retention, successful retry and repeated failure each passed **3 extra rounds**, using a sysctl double only. Legacy tail gaps remain explicitly unverified; format 4 is not readable by older managers. Missing records require backups; repair cannot recreate them. Signing and publication verification are recorded separately in the Release notes. No VPS was connected or deployed, and no runtime/node/protected-service changes were made.

## v3.6.0 — 2026-10-20

- 本机自动化 **311/311**、Bash 语法、ShellCheck 与管理脚本摘要校验通过。新增：BBR 开启 / 关闭 / 取消 / 被拒绝 / 旧版无记录 / 记录无效六种路径（sysctl 替身）；APT 公钥指纹一致、不一致、多主密钥、gpg 失败，以及指纹不符时不写入 APT 文件；审计分段轮转、封存段篡改检测、首行链接校验、按链保留与清理崩溃遗留段、旧日志兼容、4 进程并发写入；公网检测源回退、仅 HTTPS、拒绝私网 / 错误协议族、网卡公网地址、管理员确认地址及 CLI 参数校验。
- 过程中发现并修复：同一秒内封存的段名不保证排序，按名称清理可能误删最新段；改为沿哈希链保留最新段。
- APT 指纹于 2026-10-20 核对：sing-box.app 与 deb.sagernet.org 返回相同公钥，主密钥指纹与多个独立公开部署项目记载一致。BBR 使用 sysctl 替身验证，未在真实内核上切换；本次不连接或部署 VPS。

Local regression passed **311/311** tests covering BBR record/restore paths (sysctl double), APT fingerprint acceptance and rejection before any APT file is written, audit rotation (sealed-segment tampering, link checks, chain-based retention, crash orphans, legacy logs, four concurrent writers), and multi-source public-address detection with interface and operator-confirmed addresses. A same-second segment-ordering pruning bug was found and fixed during testing. The APT fingerprint was cross-checked on 2026-10-20. BBR was not toggled on a real kernel; not deployed to a VPS.

## v3.5.9 — 2026-10-20

- 本机自动化 **289/289**、Bash 语法、ShellCheck 与管理脚本摘要校验通过。新增：真实 `http.client` 响应在 Content-Length 未满时提前结束会被识别为不完整读取；元数据和附件截断后重试成功；持续截断 3 次后给出干净错误；格式无效的 JSON 不重试并给出明确提示；两个安装入口同样处理。
- 该问题在 v3.5.8 发布读回时发现：维护者本机旧版系统 Python（LibreSSL）连接 GitHub API 时偶发中途断开。v3.5.8 遇到时会安全失败（不安装），但不会重试。本次不连接或部署 VPS。

Local regression passed **289/289** tests, including early EOF on a real `http.client` response with a declared Content-Length, retried truncated metadata/assets, a clean error after three truncated attempts, and non-retried malformed JSON in all readers. Found during v3.5.8 readback, where intermittent mid-response disconnects failed safely but were not retried. Not deployed to a VPS.

## v3.5.8 — 2026-10-20

- 本机自动化 **281/281**、Bash 语法、ShellCheck 与管理脚本摘要校验通过。新增：failed 且无主进程的停止接受、仍有主进程拒绝；dig 失败 / 超时提示；.object-* 暂存清理且保留已完成对象；根目录校验文件更新、写入失败回滚、旧格式备份恢复；共享重试的可重试 / 不可重试分类及次数上限。
- failed 状态停止使用 systemctl 替身验证，尚未在真实 systemd 主机复现；本次不连接或部署 VPS，不修改节点、sing-box Runtime、3X-UI 或 Xray。

Local regression passed **281/281** tests, covering failed-but-exited stops, DNS failure reporting, `.object-*` cleanup, root checksum refresh/rollback and the shared retry classification. The failed-state stop is verified with a systemctl double, not yet on a live systemd host. Not deployed to a VPS.

## v3.5.7 — 2026-10-20

- CodeQL 告警 #1 指向临时测试文件中的合成地址；该数据流由固定数值生成，不读取真实配置、凭据或环境。明确测试命名并保留检测与不回显断言，不关闭扫描规则；远程复扫结果单独核对。

- 本机自动化 **267/267**、Bash 语法、ShellCheck 与管理脚本摘要校验通过；新增系统 / Python / OpenSSH 能力诊断、签名有效但版本较旧的本地上传拦截、双入口版本核对、确认前拒绝、严格隐私清单缺失 / 空值 / 各工具入口及 Git 跟踪检查。
- 发行版最低支持边界为 Debian 11+ / Ubuntu 20.04+，Python 3.8+ 与 OpenSSH 客户端 8.1+。旧版本使用隔离替身和边界测试验证，Python 源码按 3.8 语法解析；不声称已在这些最低版本系统逐一实机安装。
- 本次不连接或部署 VPS，不修改节点、sing-box Runtime、3X-UI 或 Xray。v3.5.6 的实机验收记录是历史结果，不能当作本次新版部署验收。
- 正式发布执行 --require-private，检查当前白名单和解码引擎；发布后匿名读回附件、签名、标签、默认分支及两种自动源码下载，并独立检查公开历史与 Release 材料。
- [已知问题与限制](../docs/KNOWN_ISSUES.md)列出仍未修复的 BBR、APT 指纹、审计性能、公网发现、根目录旧校验文件、强制中断临时对象、网络重试，以及 failed 状态停止疑点和隐私检查边界。

Local regression passed **267/267** tests and covers installer dependency diagnostics, signed local-upload downgrade rejection, both installed entry points, pre-consent rejection, strict missing/empty private-list handling across publication tools and Git tracking. OS/Python/OpenSSH minimums are covered by isolated boundary tests and Python 3.8 syntax parsing, not live installation on every minimum-version distribution. This patch is not deployed to a VPS; v3.5.6 live evidence below remains historical. Publication uses the strict private-list gate and requires anonymous asset/source verification plus history/Release privacy auditing. See the [known issues](../docs/KNOWN_ISSUES.md) for outstanding items.

## v3.5.6 — 2026-10-20

- macOS 与 Debian 自动化各 **246/246**；Bash 语法、ShellCheck、脚本摘要通过。
- 官方 sing-box **1.14.3**：本机九协议实际传输通过；练手 Debian 上九协议实际传输连续 **3 轮**通过，出口安全 **27 项 × 3 轮**通过。回环、私网、元数据、IPv6、映射地址、域名私网 / 混合结果 / 解析失败均被拒绝，正常请求通过。
- 上述隔离连接测试使用拒绝规则之后的测试专用目标映射，将合成公网目标指向回环测试源站；生产配置不含这些覆盖字段，不向真实元数据服务发请求。
- JSON 自定义 SOCKS 与官方 Schema 自动生成的 Snell 实际传输通过；管理脚本未被模块创建修改。
- 独立 systemd 测试实例 **10 个阶段**通过：3 轮启停重启、旧模板迁移、运行失败回滚、强制终止、恢复、审计截断后继续操作、隔离修复续链、备份自动保留与去重。最近 10 份自动快照复用同一运行文件 inode。
- 练手机先完成完整备份并另存本地，随后管理器从旧版更新到 **3.5.6**；单独应用出口保护。管理器更新阶段配置、运行程序与 sing-box PID 未变；策略迁移阶段 sing-box 按事务短暂重启。
- 两个既有节点在变更前 / 后，各连续 **3 次**外部客户端 HTTPS 访问通过；迁移后两种节点均拒绝通过代理访问回环测试页面和 localhost。测试源站仅收到直接对照请求。
- 节点及凭据摘要、运行程序摘要未变；3X-UI / Xray 的原进程与受保护文件摘要未变。无待恢复标记。
- 发布使用同一白名单、固定公钥签名和可复现构建；当前文件、解码引擎、历史 refs、旧 Release 正文 / 附件 / 自动源码包均执行隐私检查。本版发布后的匿名下载与 GitHub 拉取回执见 Release 正文。

测试仅覆盖上述环境和场景，不代表任意未来协议、内核、网络或所有版本都已验证。新主机的首次引导仍需独立建立信任。低优先级跟进：BBR 原参数恢复、APT 公钥指纹固定、长审计链性能及公网地址发现依赖；本版未声称解决这些独立问题。已申请的旧外部缓存清理仍由托管方处理，当前源码检查不等于缓存已消失。

## English

v3.5.6 passed **246/246** automated checks on both macOS and Debian, plus Bash syntax, ShellCheck and distribution checksums. Official sing-box 1.14.3 completed nine-protocol local transfers; the authorized Debian practice host passed **3 rounds** of nine-protocol transfers and **27 egress cases per round**. Test-only mappings after the deny rules keep synthetic public destinations local; production configuration contains no such overrides. No real metadata service is contacted.

JSON-only SOCKS and Schema-generated Snell transfers passed. A disposable systemd unit passed **10 stages**, covering three stop/start/restart cycles, migration, failed-runtime rollback, forced termination/recovery, corrupt-audit operation/repair and deduplicated retention of ten automatic snapshots. Existing production service names were not used for fault injection.

The practice host was fully backed up and the archive copied locally before updating to v3.5.6. Manager installation preserved configuration, runtime and the existing sing-box process. A separate transaction applied egress protection and briefly restarted sing-box. Both existing nodes passed three external HTTPS requests before and after, and rejected controlled loopback/localhost targets afterward. Node credentials, runtime bytes, original 3X-UI/Xray processes and protected file hashes remained unchanged; no pending recovery marker remained.

Only sanitized summaries are published. Source/archives share an allowlist, pinned-key signatures and reproducible builds; privacy review includes decoded engines, reachable history/refs and old releases/assets/generated archives. See the Release body for post-publication anonymous-download and GitHub-pull receipts.

These results cover the named environments and cases, not every future runtime or network. Establish initial bootstrap trust independently. Separate low-priority follow-ups remain: BBR parameter restoration, APT key fingerprint pinning, long-chain audit performance and public-address discovery dependencies. Previously requested external-cache removal remains with the hosting provider; clean current source does not prove cached copies are gone.
