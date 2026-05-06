# Changelog

本项目所有重要变更将记录在此文件中。

格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

---

## [Unreleased]

### 计划中
- CentOS / RHEL 兼容
- Wazuh agent 自动接入（数据中心规模才推荐）
- Prometheus exporter
- Ansible playbook 化
- CI/CD（Bats 测试）

---

## [0.2.0] - 2026-05-06

### 破坏性变更 (Breaking)
- **`04_fail2ban` 模块已移除**，改为 `04_crowdsec`：
  - 仍然做 SSH 暴破封禁
  - 额外订阅 CrowdSec Central API (CAPI) 社区黑名单，封那些"全球各地刚被实锤"的 IP
  - 通过 iptables firewall-bouncer 下发
  - 如果旧系统装过 `fail2ban`，新模块会自动 `systemctl disable --now fail2ban` 避免冲突，配置文件保留在 `/etc/fail2ban/` 便于排查
- **阿里云反向隧道只转发 SSH(22)**，Jupyter/TensorBoard/Web 不再在阿里云侧暴露：
  - `install.sh` 的 `--jupyter-port` / `--tensorboard-port` 参数弃用（保留解析以免旧命令行报错，但模块会忽略）
  - `modules/99_aliyun_bastion_setup.sh` UFW 只开放 `22001-22099/tcp`
  - `configs/aliyun-tunnel.service.template` 和 `configs/authorized_keys_tunnel.template` 同步简化
  - 客户端访问 Jupyter 改为 `ssh -L 8888:localhost:8888 -p 22XXX user@bastion`

### 修复 (Fixed)
- `install.sh` paranoid 等级 bug：原来 `$(level_modules paranoid)` 在 subshell 里 `export LAB_SEC_STRIP_SUDO=1`，父 shell 收不到，导致 paranoid 和 standard 行为无差。拆分为 `level_modules`（纯函数）+ `apply_level_side_effects`（父 shell 里执行 export）
- 回滚 `systemctl restart fail2ban` 改成按实际存在的服务（ssh/crowdsec/crowdsec-firewall-bouncer/fail2ban/auditd）逐一 restart
- `install.sh` 最终提示的"检查 fail2ban"改成"检查 CrowdSec (`cscli decisions list`)"

### 新增 (Added)
- `lib/common.sh` 新增 `ensure_crowdsec_repo()` 和 `install_crowdsec_and_bouncer()` 共用函数
- `install.sh` 新增 `--strip-sudo` 显式开关（等同于 paranoid 下自动开的 `LAB_SEC_STRIP_SUDO=1`）
- `04_crowdsec.sh` 内置内网白名单（`10.0.0.0/8` `172.16/12` `192.168/16`）
- 支持 `CROWDSEC_ENROLL_KEY=xxx sudo -E bash install.sh` 把机器接入 CrowdSec Web Console（免费）

---

## [0.1.0] - 2026-05-05

### 新增
- 一键加固入口 `install.sh`（含 dry-run / rollback / 模块选择）
- 共用函数库 `lib/common.sh`（日志/备份/幂等性/锁/确认）
- **12 个加固模块**：
  - `00_preflight` - 前置检查
  - `01_system_update` - 系统更新
  - `02_firewall` - UFW 防火墙
  - `03_ssh_hardening` - SSH 加固
  - `04_fail2ban` - 暴破封禁 (v0.2 已被 04_crowdsec 取代)
  - `05_unattended_upgrades` - 自动安全更新
  - `06_sysctl_hardening` - 内核参数
  - `07_auditd` - 审计日志
  - `08_password_policy` - 密码策略
  - `09_user_restrictions` ⭐ - 学生用户限制
  - `10_anti_tunnel` ⭐ - 反 frp / 反挖矿守护
  - `11_apparmor` - 强制访问控制
- **2 个阿里云模块**：
  - `12_aliyun_tunnel_client` ⭐ - 实验室服务器接入阿里云堡垒
  - `99_aliyun_bastion_setup` ⭐ - 阿里云堡垒加固
- 三个安全等级：basic / standard / paranoid
- 文档：
  - `docs/MANAGEMENT_PLAN.md`
  - `docs/ALIYUN_BASTION_HARDENING.md`
  - `docs/INCIDENT_RESPONSE.md`
  - `docs/USER_POLICY.md`
  - `docs/PORT_INVENTORY.md`
- 配置模板：
  - `configs/aliyun-tunnel.service.template`
  - `configs/authorized_keys_tunnel.template`
  - `configs/example-users.conf`
- 只读检查脚本：
  - `scripts/security_check.sh`
  - `scripts/quick_check.sh`

### 已知问题
- 仅在 Ubuntu 22.04 / 24.04 完整测试
- AppArmor 模块在某些 Debian 11 环境可能需要手工启用 LSM
- iptables OUTPUT 规则与 Docker 共存时需特别注意（已加注释提示）
