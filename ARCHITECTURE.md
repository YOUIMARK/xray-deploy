# 十分钟读懂 xray-deploy

`xd` 是管理入口，Xray 进程实际读取 `/opt/xray-deploy/confs/`。排查“菜单已改、连接没变”时，先比对配置片段和节点元数据，再确认重启后的进程身份。

## 第 1–2 分钟 · 找入口

从 [xray-deploy.sh](xray-deploy.sh) 的 `main` 开始。无参数进入 [主菜单](lib/90-menu.sh) 的 `_main_menu`。启动时先处理重置、核心和端口事务，再补 tag、采纳孤儿入站、补环境配置、尝试迁移旧阻断出口。进入菜单并不保证每项恢复都成功。

| 要改的行为 | 第一站 | 接着看 |
| --- | --- | --- |
| 安装、升级、模块清单 | [install.sh](install.sh) | 入口的 `LIB_MODULES` 和 [系统依赖](lib/10-system.sh) |
| 添加节点、分享链接、改端口 | [50-nodes.sh](lib/50-nodes.sh) | [模板](templates/)、[Reality 参数](lib/51-reality-pq.sh) |
| 导入出口 | [52-outbounds.sh](lib/52-outbounds.sh) | [链接解析器](support/outbound_link.py) |
| 分流、DNS、Geo、出站防火墙 | [30-geo.sh](lib/30-geo.sh) | [核心能力与进程](lib/20-xray-core.sh) |
| 用户配额与授权 | [用户菜单](lib/56-user-menu.sh) | [账本和采样](lib/55-users.sh)、[后台服务](lib/57-user-service.sh) |
| 外围服务 | [WARP](lib/35-warp.sh) | [cloudflared](lib/40-cloudflared.sh)、[日志轮换](lib/45-logrotate.sh) |

后台入口也在 `main`。定时任务调用 `geo-update` 或 `timed-restart`，开机恢复调用 `hy2-restore --boot`，用量监控调用 `users-watch`。监控只加载部分模块。

## 第 3–5 分钟 · 跟一次 DNS 修改

1. 在 `30-geo.sh` 找 `_dns_apply`，接着看 `50-nodes.sh` 的 `_mutate_config`。普通修改先拿 config 锁，再拿 core 锁。安装或重置需要三把锁时，顺序为 install → config → core。
2. `_txn_allow_config_write` 检查未完成的事务。[00-common.sh](lib/00-common.sh) 的 `_config_jq` 合并片段后执行过滤器。每个文件只能有一个 JSON 对象，不同文件不能定义同一个顶层字段。
3. `_backup_config` 先保存原件。`_config_write_merged` 生成候选文件，`_config_publish` 逐个替换有变化的片段，移走已删除字段。只改 DNS 时，通常只会替换 `04_dns.json`。未变片段保留 inode 和修改时间，权限收紧到 `600`。
4. `_restart_xray_verified` 核对进程和运行状态。失败时，`_restore_config` 用本次备份恢复原文件，再尝试启动旧配置。多文件发布可以在命令报错时撤销，但进程被强杀或整机掉电仍可能留下混合配置。

## 第 6–8 分钟 · 分清恢复源

以下路径均相对 `/opt/xray-deploy/`。

| 现场 | 从哪里查 | 判断依据 |
| --- | --- | --- |
| 普通配置修改失败 | `state/backup/confs.lastbak/` | 保存最近一次修改前的 JSON 原件。轮换中断且主目录缺失时才用同名 `.old` |
| 重置中断 | `.reset-journal.json`、`.reset-snapshot/` | `prepared` 回补跳跃规则并恢复配置与节点，`committed` 继续核验新运行态，`runtime_verified` 只清理 |
| 核心或 Geo 切换中断 | `state/coretxn.json` | 看 `_xray_core_txn_recover_locked`。遇到 `coretxn.blocked` 或损坏账本先保留恢复源 |
| 节点端口变更中断 | `nodes/*.porttxn` | 从 `_port_txn_recover` 追踪 tag、路由、元数据与跳跃规则 |
| 用户被停用或限额 | `state/users.json` | 对照 `_users_sample`、`_users_plan` 和 `_users_prepare`。恢复旧配置后仍要按当前账本投影授权 |

普通配置快照只覆盖受管理的 `*.json`。如果显式重置时片段无法合并，脚本会提示原件单独存放的位置，并保留上次有效的 `lastbak`。

重置只用自己的快照回滚。新版账本带有 `version: 2`，快照中的 `original/` 和 `nodes/` 是移走的原目录。提交前失败时直接移回，连同本地文件一起恢复。旧版账本用 `had_config` 判断是否需要从 `confs/` 恢复 JSON 副本。回滚成功后先删除账本并刷盘，再清理快照，避免中断后重放残缺副本。

启用了 Hy2 端口跳跃时，查看 `50-nodes.sh` 的 `_hy2_hop_cleanup_candidates`。新版账本按原顺序保存地址族、链中位置和完整规则。删除按规则匹配，回补按缺少的份数和原位置插入。旧版防火墙持久化文件里含有项目规则时，也保留原文件到快照的 `iptables/`。

默认路由要读取 `assets/geosite.dat` 和 `assets/geoip.dat`。已安装核心时，缺文件或文件为空会在清空节点前取消重置。若已进入 `committed`，先按核心报错修复启动条件，再启动 `xd` 重试。日志或备份可能包含凭据，排障时只分享去敏后的必要字段。

## 第 9–10 分钟 · 验证改动

在仓库根目录用 Bash 运行。前两条适合改配置时快速检查，第三条会包含前两条。

```bash
bash tests/test-common-regressions.sh
bash tests/test-invariants.sh
bash tests/run-tests.sh
```

已有 Xray 时可运行 `bash tests/verify-configs.sh /path/to/xray`，它用临时配置执行核心解析。

Linux 上有权限创建网络命名空间时，可运行 [双栈回滚测试](tests/verify-hy2-netns.sh)。`bash tests/verify-hy2-netns.sh nft` 使用 iptables-nft，换成 `legacy` 可测另一后端。脚本在独立网络命名空间中逐条注入删除失败，并在重建配置时强制终止子进程。恢复后按原顺序比对整条链和临时持久化文件。服务重启、开机恢复和公网连通性仍需单独验证。

抽象判据见 [配置模型](tests/config-invariants.smt2) 和 [节点模型](tests/node-invariants.smt2)，两个文件头部写有 Z3 的预期结果。
