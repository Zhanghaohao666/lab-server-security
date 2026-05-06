# 实验室服务器安全管理方案

> 适用场景：高校 / 研究机构 GPU 服务器集群，由 1~2 名管理员（你）+ N 名学生用户共用
> 起因：实验室服务器曾因学生安装 `frp` 反向代理被入侵，数据被删
> 目标：建立**纵深防御 + 统一管理**体系，杜绝同类事件

---

## 一、事件复盘：为什么 frp 这么危险

`frp`（Fast Reverse Proxy）是合法的内网穿透工具，但在**用户共享的服务器**上使用它是**灾难性**的：

```
       公网 (frps 服务器，可能被攻击者控制 / 配置泄露)
                 │
                 │  反向 TCP 隧道（学生主动发起，绕过你的防火墙）
                 ▼
       实验室服务器 (frpc 客户端 / 普通用户即可启动)
                 │
                 │  攻击者通过隧道直连内网服务: SSH / Jupyter / 数据库
                 ▼
              你的服务器内部
```

**关键风险点**：

1. **frpc 不需要 root 即可运行** —— 普通学生用户就能在自己家目录里跑起来。
2. **绕过所有入站防火墙** —— 因为是从内向外发起的连接。
3. **frps 一旦被攻陷或配置泄露**，攻击者就有了一条直达内网的"专线"。
4. **开发者用法常含弱口令甚至无认证**，比如直接把 SSH 22 暴露到公网随机端口。

**结论**：必须从**技术 + 制度**两面双重防御。

---

## 二、总体架构

```
                ┌─────────────────────────────────────┐
                │  管理员 (你)                          │
                └──────────────┬──────────────────────┘
                               │ SSH (密钥+2FA)
                               ▼
   ┌─────────────────────────────────────────────────────────┐
   │       Tailscale / WireGuard 私有网络 (零信任接入)        │
   │              所有服务器仅在 VPN 内可达                    │
   └────────┬─────────────┬────────────┬────────────┬────────┘
            │             │            │            │
        ┌───▼───┐     ┌───▼───┐    ┌───▼───┐   ┌───▼─────┐
        │ GPU-1 │     │ GPU-2 │    │ NAS   │   │ Bastion │
        └───────┘     └───────┘    └───────┘   └─────────┘
            │             │            │
            └──────┬──────┴────────────┘
                   ▼
          ┌────────────────────┐
          │  Ansible (配置)     │
          │  Wazuh   (HIDS)    │
          │  Prometheus(监控)   │
          └────────────────────┘

学生使用方式：
  在自己设备上装 Tailscale → 加入 lab tailnet → ssh 到指定 GPU 服务器
  绝不在公网开放 SSH 端口
```

**3 层防御**：

| 层级 | 措施 | 防御目标 |
|---|---|---|
| **网络层** | Tailscale + 出站白名单 + 公网 22 端口关闭 | 阻止外部直接攻击、阻止 frp 出站 |
| **主机层** | 用户最小权限 + 无 sudo + AppArmor + auditd | 限制学生作恶能力 |
| **监控层** | Wazuh + Prometheus + quick_check.sh | 发现异常立刻告警 |

---

## 三、技术加固清单（按优先级）

### 3.1 【必做】第一周内完成

#### A. 关闭公网 SSH，改用 Tailscale

**这是反 frp 最有效的一招** —— 既然学生想从家访问，那就给他们提供合规通道：

1. 申请免费 Tailscale 账号（学校邮箱可注册团队版）。
2. 在每台服务器上：
   ```bash
   curl -fsSL https://tailscale.com/install.sh | sh
   sudo tailscale up --ssh --advertise-tags=tag:lab-server
   ```
3. 学生在自己的笔记本/手机装 Tailscale → 邀请加入 tailnet。
4. 服务器 `/etc/ssh/sshd_config` 改为只监听 Tailscale 接口：
   ```
   ListenAddress 100.x.x.x   # tailscale0 接口的 IP
   ```
5. 防火墙关闭公网 22 端口：
   ```bash
   sudo ufw delete allow 22
   sudo ufw default deny incoming
   sudo ufw allow in on tailscale0
   sudo ufw enable
   ```

**效果**：公网完全找不到你的 SSH 端口；学生不需要 frp 也能从家访问。

#### B. 出站防火墙（拦截 frp 客户端）

`frpc` 默认连接公网 7000 端口（也可改）。我们对**普通用户**做出站限制：

```bash
# 创建一个 "no-tunnel" 用户组
sudo groupadd no-tunnel
# 把所有学生加进去
sudo usermod -aG no-tunnel student1

# iptables 规则: no-tunnel 组用户禁止访问公网，只允许校园网/常用端口
sudo iptables -I OUTPUT -m owner --gid-owner no-tunnel -j REJECT
sudo iptables -I OUTPUT -m owner --gid-owner no-tunnel -d 10.0.0.0/8 -j ACCEPT
sudo iptables -I OUTPUT -m owner --gid-owner no-tunnel -d 192.168.0.0/16 -j ACCEPT
sudo iptables -I OUTPUT -m owner --gid-owner no-tunnel -d 校园网网段 -j ACCEPT
# 允许 80/443 出站（pip/git/conda 需要）
sudo iptables -I OUTPUT -m owner --gid-owner no-tunnel -p tcp --dport 443 -j ACCEPT
sudo iptables -I OUTPUT -m owner --gid-owner no-tunnel -p tcp --dport 80 -j ACCEPT
sudo iptables -I OUTPUT -m owner --gid-owner no-tunnel -p tcp --dport 22 -j ACCEPT
sudo iptables -I OUTPUT -m owner --gid-owner no-tunnel -p udp --dport 53 -j ACCEPT
# 持久化
sudo apt install iptables-persistent
sudo netfilter-persistent save
```

> ⚠️ 这条规则会**阻止 frpc 连接公网 7000/特殊端口**，但**不影响 pip/conda/git** 等正常工作。

更彻底的方案：用 **nftables + cgroups** 或 **OPA-style 出站代理**，但上面的简单方案已经能挡住 95% 的滥用。

#### C. 学生账号一律不给 sudo

```bash
# 检查当前 sudo 组
getent group sudo

# 把所有学生从 sudo 组移除
sudo gpasswd -d student1 sudo

# 学生有合理的 sudo 需求（如装系统包）→ 你来装，或用 conda/pip user 安装
```

**例外管理**：如果某学生确实有装系统包的需要，使用 `sudoers.d/` 给**精确命令白名单**：

```bash
# /etc/sudoers.d/student-limited
student1 ALL=(ALL) NOPASSWD: /usr/bin/apt install python3-*, /usr/bin/systemctl restart my-service
```

#### D. SSH 强制密钥登录 + 2FA（管理员）

参考 `ansible/playbooks/harden_ssh.yml`（在 `ansible/` 目录下，可后续展开）。

关键 `/etc/ssh/sshd_config`：
```
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
AllowGroups ssh-users
MaxAuthTries 3
ClientAliveInterval 300
ClientAliveCountMax 2
```

**管理员**额外开启 2FA（Google Authenticator）：
```bash
sudo apt install libpam-google-authenticator
google-authenticator   # 在管理员账号下运行
# 编辑 /etc/pam.d/sshd 加入: auth required pam_google_authenticator.so
# 编辑 /etc/ssh/sshd_config: ChallengeResponseAuthentication yes
```

#### E. CrowdSec + UFW 基础防护（v0.2：取代 fail2ban）

```bash
# 加官方 apt 仓库
sudo apt install -y curl gnupg ca-certificates ufw
curl -s https://packagecloud.io/install/repositories/crowdsec/crowdsec/script.deb.sh | sudo bash

# 安装 CrowdSec + iptables bouncer
sudo apt install -y crowdsec crowdsec-firewall-bouncer-iptables
sudo systemctl enable --now crowdsec crowdsec-firewall-bouncer

# 内网白名单 (避免误封自己)
sudo tee /etc/crowdsec/parsers/s02-enrich/whitelists.yaml <<'EOF'
name: lab-sec/whitelists
whitelist:
  reason: "lab internal network"
  cidr: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16]
EOF
sudo systemctl reload crowdsec

# 日常运维
sudo cscli decisions list   # 看被封的 IP
sudo cscli metrics          # 看实时活动度
sudo cscli alerts list      # 看告警
```

> 相比 fail2ban，CrowdSec 额外订阅了社区威胁情报（CAPI），可以预防式封禁"刚在全球某处被实锤"的恶意 IP，而不只是本机日志里露馅的那些。

#### F. 部署本仓库的安全检查脚本

```bash
sudo mkdir -p /opt/lab-sec
sudo cp scripts/security_check.sh scripts/quick_check.sh /opt/lab-sec/
sudo chmod 700 /opt/lab-sec/*.sh
sudo chown root:root /opt/lab-sec/*.sh

# 加入 cron: 每 6 小时一次快查
echo "0 */6 * * * /opt/lab-sec/quick_check.sh > /var/log/lab-sec/quick.log 2>&1" \
    | sudo tee /etc/cron.d/lab-sec
sudo mkdir -p /var/log/lab-sec
```

---

### 3.2 【强烈推荐】第二周完成

#### G. Ansible 统一配置管理

部署一台轻量的"控制机"（你的笔记本 / 一台小 VPS / 实验室任何一台机器都行）：

```bash
sudo apt install ansible -y
mkdir ~/lab-ansible && cd ~/lab-ansible
```

`inventory.yml`：
```yaml
all:
  children:
    gpu_servers:
      hosts:
        gpu-1: { ansible_host: 100.64.0.11 }
        gpu-2: { ansible_host: 100.64.0.12 }
    storage:
      hosts:
        nas-1: { ansible_host: 100.64.0.20 }
  vars:
    ansible_user: amax
    ansible_become: yes
```

常用命令：
```bash
# 全部机器打补丁
ansible all -i inventory.yml -m apt -a "upgrade=safe update_cache=yes"

# 全部机器跑安全检查
ansible all -i inventory.yml -m script -a "scripts/security_check.sh --quick"

# 批量加学生用户 + 公钥
ansible all -i inventory.yml -m user -a "name=newstudent groups=no-tunnel shell=/bin/bash"
ansible all -i inventory.yml -m authorized_key -a "user=newstudent key='{{ lookup('file', 'pubkeys/newstudent.pub') }}'"

# 批量删账号（学生离开）
ansible all -i inventory.yml -m user -a "name=oldstudent state=absent remove=yes"
```

#### H. auditd —— 记录关键系统调用

```bash
sudo apt install auditd audispd-plugins -y

# /etc/audit/rules.d/lab.rules
sudo tee /etc/audit/rules.d/lab.rules <<'EOF'
# 监控 sudo / su 调用
-w /etc/sudoers -p wa -k sudoers_change
-w /etc/sudoers.d/ -p wa -k sudoers_change

# 监控 SSH 配置和 authorized_keys
-w /etc/ssh/sshd_config -p wa -k sshd_config
-w /root/.ssh/ -p wa -k ssh_keys

# 监控用户/密码文件
-w /etc/passwd -p wa -k user_change
-w /etc/shadow -p wa -k user_change
-w /etc/group -p wa -k user_change

# 监控 cron
-w /etc/crontab -p wa -k cron
-w /etc/cron.d/ -p wa -k cron

# 监控对外网络连接 (重点!)
-a always,exit -F arch=b64 -S connect -F a2=16 -k network_connect

# 监控可执行文件落地到临时目录
-w /tmp -p wa -k tmp_write
-w /dev/shm -p wa -k shm_write

# 监控 systemd 单元创建
-w /etc/systemd/system/ -p wa -k systemd_change
EOF

sudo systemctl restart auditd
# 查看告警: ausearch -k network_connect
```

#### I. 文件完整性监控 (AIDE)

```bash
sudo apt install aide -y
sudo aideinit  # 建立基线 (可能需要 5~10 分钟)
sudo mv /var/lib/aide/aide.db.new /var/lib/aide/aide.db

# 加入 cron 每天检查
echo "0 3 * * * root /usr/bin/aide --check | mail -s 'AIDE Report' admin@lab.edu" \
    | sudo tee /etc/cron.d/aide-daily
```

#### J. 自动安全更新

```bash
sudo apt install unattended-upgrades -y
sudo dpkg-reconfigure -plow unattended-upgrades

# /etc/apt/apt.conf.d/50unattended-upgrades 中确认开启 security 源
```

---

### 3.3 【建议】第三~四周完成

#### K. Wazuh —— 集中化 HIDS / SIEM

Wazuh 是开源 SIEM 里**性价比最高**的方案，覆盖：
- 文件完整性监控（FIM）
- Rootkit 检测
- 日志聚合与告警
- 漏洞扫描
- CIS 合规检查

部署（一台 manager 机器，每台服务器装 agent）：
```bash
# Manager (推荐 4GB RAM 以上，可用一台旧服务器或虚拟机)
curl -sO https://packages.wazuh.com/4.7/wazuh-install.sh
sudo bash ./wazuh-install.sh -a   # 一键 all-in-one

# Agent (每台被监控机器)
sudo bash ./wazuh-install.sh -a -i WAZUH_MANAGER='100.64.0.10'
```

Web UI 访问 `https://wazuh-manager-ip`，可看：
- 实时告警（暴力破解、新增用户、文件改动等）
- 各机器合规分数
- 漏洞列表

#### L. Prometheus + Grafana + GPU 监控

参考 `monitoring/docker-compose.yml`（可后续展开），核心组件：
- **node_exporter**：主机指标
- **nvidia_gpu_exporter**：GPU 利用率/显存/温度
- **process_exporter**：按进程统计资源
- **Loki + Promtail**：日志聚合

告警规则示例：
```yaml
# CPU 长时间 100% (可能是挖矿)
- alert: HighCPUUsage
  expr: 100 - avg by(instance) (rate(node_cpu_seconds_total{mode="idle"}[5m])) * 100 > 95
  for: 30m

# GPU 被未授权用户占用
- alert: UnknownGPUUser
  expr: nvidia_gpu_process_user{user!~"alice|bob|amax|root"} > 0
  for: 5m

# 新增系统用户
- alert: NewUserCreated
  expr: changes(node_users_total[1h]) > 0
```

#### M. 备份策略 (3-2-1 原则)

| 数据 | 频率 | 工具 | 目标位置 |
|---|---|---|---|
| 系统配置 (`/etc`) | 每天 | `etckeeper` | git 仓库 |
| 用户数据 (`/home`) | 每天增量 + 每周全量 | `restic` 或 `borgbackup` | 另一台服务器 + 外接硬盘 |
| 数据库 / 代码仓库 | 实时 | git push + 数据库 dump | 校外对象存储 (s3) |

**关键纪律**：
- 备份**必须加密**（restic/borg 都支持）。
- 每月**演练一次恢复**，不能恢复的备份 = 没备份。
- 备份服务器**不能从主服务器直接登录**（防止勒索软件随手把备份也加密了）。

```bash
# restic 示例
sudo apt install restic
restic init --repo /mnt/backup/lab
restic -r /mnt/backup/lab backup /home /etc /root \
    --exclude='*.pyc' --exclude='node_modules' --exclude='.cache'
```

#### N. 蜜罐 (可选，进阶)

在闲置 IP 部署一个 `cowrie` 假 SSH 蜜罐，记录所有暴力破解尝试。任何连到它的 IP 立即拉黑。

---

## 四、用户管理流程（制度部分）

### 4.1 学生入职 5 步法

```
1. 学生填表 → 提交 SSH 公钥、学号、导师签字
2. 管理员（你）用 Ansible 一条命令创建账号:
     ansible-playbook -i inventory.yml playbooks/add_user.yml \
       -e "username=zhangsan pubkey=@pubkeys/zhangsan.pub"
3. 邀请学生加入 lab tailnet
4. 学生签署《使用守则》(USER_POLICY.md) - 必须有签字版存档
5. 第一次登录: 强制改密码 (即使密码登录已禁用，作为提醒) + 阅读 ~/README.txt
```

### 4.2 学生离开 3 步法

```
1. 离开当天: ansible all -m user -a "name=zhangsan state=absent remove=no"
   (state=absent 会锁定账号，remove=no 保留家目录 30 天用于交接)
2. 30 天后: 备份家目录到归档存储后删除
3. 从 Tailscale ACL 中移除该用户
```

### 4.3 sudo 权限审批流程

- **默认无 sudo**。
- 学生有需要 → 在 issue 系统 / 微信群里提需求 → 管理员判断：
  - 装系统包 → 管理员直接装，或写到 Ansible playbook 里。
  - 重启某服务 → 给 `sudoers.d/` 精准白名单。
  - 完整 sudo → **拒绝**，让导师介入。

### 4.4 资源使用规范

- GPU 任务用 `nvidia-smi --query-compute-apps=pid,used_memory` 自查。
- 不允许长期独占（>48h 不释放且无活动）→ 可写 cron 自动 kill。
- 推荐使用 `slurm` 或 `kueue` 做 GPU 调度（中等规模实验室适用）。

---

## 五、监控与告警（你每天要看什么）

### 5.1 每天早上 5 分钟检查清单

| 项目 | 命令 / 位置 | 异常处理 |
|---|---|---|
| 昨日 quick_check 报告 | `tail /var/log/lab-sec/quick.log` | 有 ALERT 立刻处理 |
| Wazuh 告警面板 | Web UI | Critical 立刻响应 |
| Tailscale 设备列表 | `tailscale status` | 不认识的设备立刻踢 |
| 磁盘使用 | `df -h` (Grafana) | >85% 通知用户清理 |
| GPU 占用 | `nvidia-smi` (Grafana) | 不明用户进程立刻 kill+联系 |
| 失败登录 | `lastb \| head -20` | 暴力破解 IP 拉黑 |

### 5.2 每周

- 跑一次完整 `security_check.sh`（`--quick` 关闭，做全盘）。
- 检查 `/etc` 是否有未提交到 etckeeper 的变更。
- 演练一次备份恢复（小文件即可）。
- 查 `apt list --upgradable | grep -i security`，必要时打补丁。

### 5.3 每月

- 审计所有用户账号，离校学生立即清理。
- 审计 `authorized_keys` 是否有过期公钥。
- 旋转管理员密钥（生成新密钥，废弃旧的）。
- 复盘所有 Wazuh 告警，更新规则。

### 5.4 每季度

- 全量备份恢复演练（恢复一台机器到测试环境）。
- 安全意识培训（向学生讲一次最近的真实案例）。
- 审视本方案是否需要更新。

---

## 六、应急响应（被攻击时怎么办）

详见 `INCIDENT_RESPONSE.md`，核心原则：

1. **断网而不关机**（保留内存证据）：`sudo ufw default deny`
2. **取证三件套**：`ps auxf > /tmp/ps.txt; ss -tunap > /tmp/net.txt; last -a > /tmp/login.txt`
3. **通知导师** → 评估是否报警（数据涉密/泄露）
4. **重装而非清理**：被入侵的机器**几乎不可能彻底清干净**，应从备份重建
5. **复盘**：写事故报告，更新本方案

---

## 七、本仓库文件说明

```
lab-server-security/
├── README.md                  # 整套方案使用说明
├── docs/
│   ├── MANAGEMENT_PLAN.md     # 本文档（你正在读）
│   ├── INCIDENT_RESPONSE.md   # 应急响应手册
│   └── USER_POLICY.md         # 学生使用守则（让学生签字）
└── scripts/
    ├── security_check.sh      # 全面安全体检（每周跑一次）
    └── quick_check.sh         # 日常快查（cron 每 6 小时跑）
```

后续可扩展：
- `ansible/` —— Ansible playbooks（统一加固）
- `monitoring/` —— Prometheus + Grafana docker-compose
- `wazuh/` —— Wazuh 自定义规则

---

## 八、为什么这套方案能挡住"frp 事件"再次发生

回顾事件路径，对照本方案的拦截点：

| 攻击步骤 | 原来 | 本方案的拦截 |
|---|---|---|
| ① 学生在家想用服务器 | 自己装 frp | ✅ 提供 Tailscale 合规通道，根本没需求 |
| ② 学生下载 frpc | 直接下载 | ⚠️ 出站 80/443 仍允许，但... |
| ③ 学生跑 frpc 连公网 | 成功 | ✅ 出站防火墙阻止非常用端口 (7000/443 改包等) |
| ④ frpc 进程长期运行 | 无人发现 | ✅ quick_check.sh 每 6h 检测到 frpc 进程立即告警 |
| ⑤ 攻击者通过隧道入侵 | 直接进 SSH | ✅ SSH 仅监听 tailscale0，进不去 |
| ⑥ 攻击者删数据 | 数据全没 | ✅ 每日加密备份 + 备份机不能从主机登录 |
| ⑦ 攻击者植入后门 | 无人发现 | ✅ Wazuh FIM + auditd 立即告警 |
| ⑧ 你才发现 | 数周后 | ✅ 实时告警 |

**纵深防御的意义**：单层失守不会导致全局沦陷。

---

## 九、常见问题

**Q1: 学生抱怨没了 sudo 不方便怎么办？**
A: 90% 的需求其实是 pip/conda 装包，这些**都不需要 sudo**。系统包需求让管理员统一装。给学生一个 `~/README.txt` 解释清楚。

**Q2: Tailscale 不稳定/被墙怎么办？**
A: 可以自建 WireGuard，或用 headscale（Tailscale 的开源协议实现），把控制平面也搬到自己服务器。

**Q3: 实验室没预算上 Wazuh 怎么办？**
A: 单台 manager 用一台 4GB 内存的旧机器即可，**完全免费**。如果实在没机器，先靠 `quick_check.sh` + `auditd` + 邮件告警也能覆盖 80% 风险。

**Q4: 我一个人管不过来怎么办？**
A: 训练一个学生当"二级管理员"（无 sudo 权限，但有 Wazuh / Grafana 只读权限），帮你看告警。

**Q5: 学生坚持要装 frp/ngrok 怎么办？**
A: 拒绝。让他们看 `USER_POLICY.md` 的违规处罚条款。如果他们的需求是合理的（比如演示一个 demo 给外部看），由你来部署一个**反向代理服务**（Nginx + Let's Encrypt），统一管理。

---

## 十、本方案的局限

- 对**有 sudo 权限的内部威胁**（比如管理员本人作恶）防御能力有限——这是任何方案的极限。
- 不能防御**0day 内核漏洞**——但好在小实验室不太会成为针对性攻击目标。
- 不能取代**物理安全**：服务器机房门禁、防止 U 盘插拔等需另行管理。

---

**最后一条原则**：**安全是过程不是状态**。这份文档不是一次性的，每次发现新问题都要更新它。
