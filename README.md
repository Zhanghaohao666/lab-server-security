# lab-server-security

> **面向实验室共享 GPU 服务器的纵深防御工具包**
> 防外部攻击 + 防内部用户作恶 + 阿里云反向隧道集中接入。一键部署。

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Shell](https://img.shields.io/badge/shell-bash-blue.svg)]()
[![Platform](https://img.shields.io/badge/platform-Ubuntu%2020.04%2B%20%7C%20Debian%2011%2B-lightgrey.svg)]()

---

## 这是什么

一套**模块化的 Bash 加固工具包**，专门解决三个问题：

1. **防外部攻击** —— SSH 暴破、扫描、内核漏洞、横向移动
2. **防内部作恶** —— 学生私装 frp / 挖矿 / 反向代理、误操作、资源滥用
3. **阿里云反向隧道集中接入** —— 用阿里云 ECS 做堡垒，安全地把内网服务器穿透出来

借鉴了 [FORTRESS.SH](https://github.com/captainzero93/security_harden_linux)、[JShielder](https://github.com/Jsitech/JShielder)、[DevSec](https://github.com/dev-sec) 等业界优秀项目，并加入了**实验室特定场景**的差异化模块（用户限制、反隧道守护、阿里云穿透）。

---

## 30 秒上手

```bash
# 在每台需要加固的服务器上执行
git clone https://github.com/<your-username>/lab-server-security.git
cd lab-server-security
sudo bash install.sh                    # 默认 standard 等级
```

仅此而已。脚本会**自动备份所有修改的文件**到 `/root/lab-sec-backup_<时间戳>/`，万一出问题一键回滚：

```bash
sudo bash install.sh --rollback /root/lab-sec-backup_20260106_120000
```

---

## 三个使用场景

### 场景 A：加固一台实验室服务器

```bash
sudo bash install.sh                          # standard（推荐）
sudo bash install.sh --level=basic            # basic（轻量）
sudo bash install.sh --level=paranoid         # paranoid（最严）
sudo bash install.sh --dry-run                # 演练，不实改
```

### 场景 B：加固阿里云堡垒（公网入口）

```bash
sudo bash install.sh --aliyun-bastion         # 在阿里云 ECS 上跑
```

会做：创建 admin / tunnel 用户、关闭 root SSH、UFW、CrowdSec、安全组提示。

### 场景 C：把实验室服务器接入阿里云堡垒

```bash
# 在阿里云上预先创建好 tunnel 用户，然后在实验室服务器上跑：
sudo bash install.sh --aliyun-tunnel \
    --bastion-ip=1.2.3.4 \
    --ssh-port=22001
```

完成后该服务器**对公网完全隐身**，仅在阿里云堡垒上暴露 SSH。Jupyter / TensorBoard 等从客户端用 SSH LocalForward 按需转发：

```bash
# 笔记本上访问实验室服务器的 Jupyter
ssh -L 8888:localhost:8888 -p 22001 <你的用户>@<bastion>
# 浏览器打开 http://localhost:8888
```

> v0.2 起不再在阿里云侧直接暴露 Jupyter/TBoard，原因：未经 SSH 鉴权直接暴露 Web UI 风险过高（token 泄露即走人）。LocalForward 要求先 SSH 鉴权通过才能建转发。

---

## 安全等级与模块

### 三个等级

| 等级 | 模块 | 适用场景 |
|---|---|---|
| `basic` | 00-06 | 个人 / 测试 |
| `standard` ⭐ | 00-11 | **实验室服务器默认** |
| `paranoid` | 全部 + 可选项 | 高敏数据 / 等保要求 |

### 12 个加固模块

| # | 模块 | 作用 | 等级 |
|:--:|---|---|:--:|
| 00 | `preflight` | 前置检查（OS / 磁盘 / 工具 / SSH 在用确认） | All |
| 01 | `system_update` | 系统包更新 | All |
| 02 | `firewall` | UFW 防火墙（默认拒绝入站 + SSH 限速） | All |
| 03 | `ssh_hardening` | SSH 密钥-only / 关 root / 强加密算法 | All |
| 04 | `crowdsec` ⚡ | 暴破封禁 + 社区黑名单（取代 fail2ban） | basic+ |
| 05 | `unattended_upgrades` | 自动安全更新 | basic+ |
| 06 | `sysctl_hardening` | 内核网络栈 / ASLR / 共享内存加固 | basic+ |
| 07 | `auditd` | 关键文件改动审计 | standard+ |
| 08 | `password_policy` | 密码强度 + 锁定策略 | standard+ |
| 09 | `user_restrictions` ⭐ | **学生用户限制**（资源/权限/家目录） | standard+ |
| 10 | `anti_tunnel` ⭐ | **反 frp / 反挖矿守护进程 + 出站策略** | standard+ |
| 11 | `apparmor` | 强制访问控制 | standard+ |
| 12 | `aliyun_tunnel_client` ⭐ | **阿里云反向隧道客户端**（实验室服务器侧） | manual |
| 99 | `aliyun_bastion_setup` ⭐ | **阿里云堡垒加固**（在阿里云 ECS 上跑） | manual |

⭐ = 本工具包独有的差异化模块。

```bash
# 列出所有模块详情
sudo bash install.sh --list-modules

# 仅运行特定模块
sudo bash install.sh --modules=02,03,04

# 排除某个模块
sudo bash install.sh --exclude=11
```

---

## 三个差异化模块详解（与主流加固脚本的区别）

### `09_user_restrictions` —— 防止学生作恶

| 措施 | 作用 |
|---|---|
| 创建 `students` 组，把所有非 sudo 用户加入 | 统一管理边界 |
| 创建 `no-tunnel` 组（用于 10 模块的出站策略） | 网络隔离 |
| `/etc/security/limits.conf` 限制学生 `nproc/nofile/cputime` | 防 fork bomb / 资源耗尽 |
| `chmod 700 /home/<student>` | 学生互相不能读家目录 |
| 登录显示使用守则 + GPU 占用情况 | 知情合规 |
| **可选**：移除非管理员的 sudo 权限 | 治本 |

### `10_anti_tunnel` —— 反 frp / 反挖矿守护进程

部署一个 systemd timer，每 2 分钟扫一次：

| 检测项 | 处置 |
|---|---|
| `frpc/frps/ngrok/gost/nps/rathole/chisel/cloudflared` 进程 | kill + 写日志 + 告警 |
| 非系统级的 `ssh -R` 反向隧道 | kill + 告警（白名单系统级 autossh） |
| 已知矿机进程（`xmrig/kdevtmpfsi/kinsing` 等） | kill + 告警 |
| `/tmp /dev/shm` 中的可执行文件 | 隔离到 `/var/quarantine` + 告警 |

并配置 iptables OUTPUT：`no-tunnel` 组用户只能访问 `53/UDP`、`80,443/TCP`、`22/TCP`、`123/UDP`，其他端口（包括 frp 默认的 `7000`）一律拒绝。

### `12_aliyun_tunnel_client` + `99_aliyun_bastion_setup` —— 阿里云中转

完整的"内网服务器 ↔ 阿里云堡垒 ↔ 公网用户"架构落地：

```
学生家 ──► 阿里云堡垒（admin SSH + 2FA）
                │
                │ 反向隧道（实验室主动拨出）
                ▼
          实验室服务器（公网完全不可见）
```

实验室服务器对公网零暴露，攻击面 = 阿里云一台。详见 `docs/ALIYUN_BASTION_HARDENING.md`。

---

## 仓库结构

```
lab-server-security/
├── README.md                              # 你在看
├── LICENSE                                # MIT
├── install.sh                             # ★ 一键入口
│
├── lib/
│   └── common.sh                          # 共用函数库
│
├── modules/                               # 加固模块（编号顺序）
│   ├── 00_preflight.sh
│   ├── 01_system_update.sh
│   ├── 02_firewall.sh
│   ├── 03_ssh_hardening.sh
│   ├── 04_crowdsec.sh                    # ⚡ v0.2 新，取代 fail2ban
│   ├── 05_unattended_upgrades.sh
│   ├── 06_sysctl_hardening.sh
│   ├── 07_auditd.sh
│   ├── 08_password_policy.sh
│   ├── 09_user_restrictions.sh         ★
│   ├── 10_anti_tunnel.sh               ★
│   ├── 11_apparmor.sh
│   ├── 12_aliyun_tunnel_client.sh      ★
│   └── 99_aliyun_bastion_setup.sh      ★
│
├── configs/                               # 配置模板
│   ├── aliyun-tunnel.service.template
│   └── authorized_keys_tunnel.template
│
├── scripts/                               # 只读检查脚本
│   ├── security_check.sh                  # 全面体检（每周）
│   └── quick_check.sh                     # 快查（cron 每 6h）
│
└── docs/                                  # 详细文档
    ├── MANAGEMENT_PLAN.md                 # 完整管理方案
    ├── ALIYUN_BASTION_HARDENING.md        # 阿里云堡垒加固手册
    ├── INCIDENT_RESPONSE.md               # 应急响应手册
    └── USER_POLICY.md                     # 学生使用守则
```

---

## 文档导航

| 文档 | 给谁看 | 何时看 |
|---|---|---|
| `README.md`（本文件） | 所有人 | 第一次接触本项目 |
| `docs/MANAGEMENT_PLAN.md` | 管理员 | 整体规划 / 长期运营 |
| `docs/ALIYUN_BASTION_HARDENING.md` | 管理员 | 部署/迁移阿里云堡垒 |
| `docs/INCIDENT_RESPONSE.md` | 管理员 | 怀疑被入侵 |
| `docs/USER_POLICY.md` | 学生用户 | 入组前签字 |

---

## 安全等级对比矩阵

| 加固项 | basic | standard | paranoid |
|---|:--:|:--:|:--:|
| 系统更新 | ✅ | ✅ | ✅ |
| UFW 防火墙 | ✅ | ✅ | ✅ |
| SSH 密钥-only | ✅ | ✅ | ✅ |
| CrowdSec ⚡ | ✅ | ✅ | ✅ |
| 自动安全更新 | ✅ | ✅ | ✅ |
| 内核 sysctl 加固 | ✅ | ✅ | ✅ |
| auditd 审计 | | ✅ | ✅ |
| 密码强度策略 | | ✅ | ✅ |
| 学生用户限制 | | ✅ | ✅ |
| 反隧道守护 | | ✅ | ✅ |
| AppArmor | | ✅ | ✅ |
| 移除非管理员 sudo | | | ✅ |
| 更低 ulimit（LIMIT_NPROC=512） | | | ✅ |

---

## 兼容性

| OS | 状态 |
|---|---|
| Ubuntu 22.04 LTS / 24.04 LTS | ✅ 主要测试 |
| Ubuntu 20.04 LTS | ✅ 支持 |
| Debian 11 / 12 | ✅ 支持 |
| RHEL / CentOS / Rocky | 🚧 v2 计划 |

---

## 常见问题

**Q: 会把我自己锁在外面吗？**
A: 每次运行前**强制备份**所有要改的文件到 `/root/lab-sec-backup_<时间戳>/`。`03_ssh_hardening` 还会在改 SSH 之前显式提醒并要求确认非 root 管理员账号已配好。万一锁死，用阿里云 Workbench / VPS 控制台进入后 `bash install.sh --rollback <备份目录>`。

**Q: 已加固的服务器再跑一次会怎样？**
A: 全部模块**幂等**——已经做过的不会重做，新出的检查会做。备份目录会按时间戳新建一个，不覆盖之前的。

**Q: 我已经用 autossh 做了反向穿透，需要换掉吗？**
A: `12_aliyun_tunnel_client` 模块本质就是加固版的 autossh + systemd，**用专用 tunnel 用户、专用密钥、严格 permitlisten 限制**，比 `root@IP` 那种用法安全得多。详见 `docs/ALIYUN_BASTION_HARDENING.md`。

**Q: 加固会影响 Docker / Conda / pip 吗？**
A: 不会。模块 02 / 06 都对 Docker 有特殊处理（不破坏 Docker 的 iptables）。模块 10 的出站策略默认放行 80/443，不影响 pip/conda/apt。

**Q: 我不想要某个模块怎么办？**
A: 用 `--exclude=11` 或自定义 `--modules=01,02,03`。

**Q: 学生抱怨某些操作被限制了怎么办？**
A: 模块 10 默认配置是合理保守的。如果需要放宽（比如某课题需要 SSH 到外部 8080）：
1. 编辑 `/etc/lab-sec/anti-tunnel.conf` 加白名单
2. 重启 `lab-tunnel-watchdog.service`

---

## 路线图

- [x] v0.1：核心 12 模块 + 阿里云隧道
- [x] **v0.2：CrowdSec 取代 fail2ban + 阿里云隧道收紧为仅 SSH（当前）**
- [ ] v0.3：CentOS/RHEL 兼容
- [ ] v0.4：Wazuh agent 自动接入（数据中心规模才推荐）
- [ ] v0.5：Prometheus exporter + Grafana 看板
- [ ] v0.6：Ansible playbook 化
- [ ] v1.0：CI/CD + 自动化测试（Bats）

---

## 致谢

灵感来自：
- [FORTRESS.SH](https://github.com/captainzero93/security_harden_linux) — 模块化架构
- [JShielder](https://github.com/Jsitech/JShielder) — CIS 兼容
- [DevSec Hardening Framework](https://github.com/dev-sec) — 系统化加固清单
- [CIS Benchmarks](https://www.cisecurity.org/cis-benchmarks/) — 行业标准

---

## 免责

- 安全没有银弹，本工具大幅降低风险但**不保证 100% 安全**
- 生产环境部署前**务必先在测试机验证**
- 出现问题先看 `/var/log/lab-sec/`，必要时 `--rollback`
- 详细见 `LICENSE`
