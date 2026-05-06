# 阿里云跳板（Bastion）加固手册

> **适用场景**：你已经有一台阿里云 ECS 作为反向隧道中转，目前是用 `root@IP` 跑 `autossh -R` 把实验室服务器穿透到公网。本手册带你**不中断现有服务**地把它升级成生产级安全的"堡垒机"。
> **预计时间**：分章节做，全部完成 1.5~3 小时。每章可独立完成、不必一次性做完。
> **风险提示**：操作 SSH 时**有一定概率把自己锁在外面**。本手册的每个章节都设计了"逃生通道"和"回滚方案"，请严格按顺序读完再操作。

---

## 目录

- [0. 加固前必读（逃生通道）](#0-加固前必读逃生通道)
- [1. 备份当前配置](#1-备份当前配置)
- [2. 创建管理员普通用户 + 关闭 root SSH](#2-创建管理员普通用户--关闭-root-ssh)
- [3. 创建 tunnel 专用用户 + 限制权限](#3-创建-tunnel-专用用户--限制权限)
- [4. 迁移现有 autossh 服务到 tunnel 用户（不中断）](#4-迁移现有-autossh-服务到-tunnel-用户不中断)
- [5. 主机防火墙 UFW](#5-主机防火墙-ufw)
- [6. CrowdSec](#6-crowdsec)
- [7. 阿里云控制台安全组收紧](#7-阿里云控制台安全组收紧)
- [8. 管理员账号 2FA（Google Authenticator）](#8-管理员账号-2fagoogle-authenticator)
- [9. 自动安全更新 unattended-upgrades](#9-自动安全更新-unattended-upgrades)
- [10. 日志与审计 auditd](#10-日志与审计-auditd)
- [11. 验证清单](#11-验证清单)
- [12. 应急回滚](#12-应急回滚)

---

## 0. 加固前必读（逃生通道）

加固 SSH 时最大的风险是 **改完配置重启服务后发现自己进不去了**。所以**必须先准备至少一条"如果 SSH 锁死、还能进服务器"的逃生通道**：

### 阿里云 Workbench（强烈推荐）

阿里云控制台提供网页版的远程登录，**不依赖 SSH**：

1. 打开阿里云控制台 → ECS → 实例列表
2. 找到你的 ECS → 点最右侧的 **远程连接** 按钮
3. 选 **Workbench 远程连接** → 用 root 密码或 ECS 实例密码登录
4. **现在测试一下能不能连**：能进就说明逃生通道可用

> ⚠️ 如果你不记得 root 密码，去 ECS 控制台 → 实例详情 → "重置实例密码"。重置完**先用 Workbench 登录测试一遍**，确认能进去再继续。

### VNC（备选）

阿里云控制台 → ECS → 远程连接 → **VNC**。也是网页版，不走 SSH。

### 双 SSH 会话（推荐操作技巧）

**改 SSH 配置时永远开两个窗口**：
- 窗口 A：`ssh root@aliyun_IP` 已登录的会话——**永远不要关**，所有改动在这里执行
- 窗口 B：每次改完 sshd_config 后，**用窗口 B 新开一个 SSH 测试能否登录**

如果窗口 B 进不去，你还有窗口 A 可以回滚。如果窗口 A 也断了，还有 Workbench 兜底。

---

## 1. 备份当前配置

**必做的第一步**。万一改坏了，能立刻还原。

```bash
# 创建备份目录
sudo mkdir -p /root/hardening_backup_$(date +%Y%m%d)
BAK=/root/hardening_backup_$(date +%Y%m%d)

# 备份 SSH 配置和密钥
sudo cp -a /etc/ssh "$BAK/ssh_etc"
sudo cp -a /root/.ssh "$BAK/ssh_root"

# 备份用户/权限文件
sudo cp /etc/passwd /etc/shadow /etc/group /etc/sudoers "$BAK/"
sudo cp -a /etc/sudoers.d "$BAK/sudoers.d"

# 备份现有 autossh 相关
sudo cp /etc/systemd/system/*.service "$BAK/" 2>/dev/null
sudo systemctl list-units --type=service --state=running > "$BAK/running_services.txt"
sudo ss -tunlp > "$BAK/listen_ports.txt"
sudo iptables-save > "$BAK/iptables.txt" 2>/dev/null

# 备份当前防火墙状态
sudo ufw status verbose > "$BAK/ufw_status.txt" 2>/dev/null

ls -la "$BAK"
echo "备份完成: $BAK"
```

---

## 2. 创建管理员普通用户 + 关闭 root SSH

### 为什么要这么做

- 当前你直接用 `root` SSH 登录——一旦 root 密钥/密码泄露，攻击者立即拿到完整服务器权限
- 改成"普通用户登录 + 需要时 sudo"后，攻击者要拿到 sudo 权限还得多绕一层
- 这是 **Linux 服务器最基本的安全卫生**

### 操作步骤

**整个步骤建议在 Workbench 里同时开一个会话作为保险。**

```bash
# 2.1 创建管理员用户（替换 admin 为你想要的用户名，如 yourname）
sudo adduser admin
# 会提示设置密码 + 一些信息（可全部回车跳过）

# 2.2 加入 sudo 组
sudo usermod -aG sudo admin

# 2.3 创建 SSH 目录
sudo mkdir -p /home/admin/.ssh
sudo chmod 700 /home/admin/.ssh

# 2.4 把你本机已有的公钥复制过来（在你的 Windows / 笔记本上找到 ~/.ssh/id_*.pub）
#     ↓ 把当前 root 的 authorized_keys 中你**自己**的那个公钥复制过来
sudo cp /root/.ssh/authorized_keys /home/admin/.ssh/authorized_keys
sudo chmod 600 /home/admin/.ssh/authorized_keys
sudo chown -R admin:admin /home/admin/.ssh

# 2.5 ★ 立刻在新窗口测试 admin 用户登录（关键步骤！）
#     在你本机另开一个终端：
#     ssh admin@aliyun_IP
#     如果能进，再继续。如果不能进，回到 root 会话排查。

# 2.6 测试 sudo 是否能用
#     在 admin 会话里执行：
sudo whoami     # 应该输出 root
```

**只有第 2.5 步成功才能继续**。

### 关闭 root SSH 登录

```bash
# 2.7 编辑 /etc/ssh/sshd_config
sudo cp /etc/ssh/sshd_config /etc/ssh/sshd_config.bak

sudo sed -i 's/^#*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config

# 2.8 限制只允许特定用户登录 SSH
echo "" | sudo tee -a /etc/ssh/sshd_config
echo "# Hardening: only these users can SSH" | sudo tee -a /etc/ssh/sshd_config
echo "AllowUsers admin tunnel" | sudo tee -a /etc/ssh/sshd_config
#                       ↑ 后面要建的 tunnel 用户，先写进去

# 2.9 测试配置语法
sudo sshd -t
# 没有输出就是 OK，有报错则停止

# 2.10 重启 sshd
sudo systemctl restart sshd

# 2.11 ★ 立刻在新窗口测试以下两件事：
#      a) admin@aliyun_IP 能登录（应该能）
#      b) root@aliyun_IP 应该被拒绝（应该不能）
```

### 验证

```bash
# 在你本机执行
ssh root@aliyun_IP
# 应该看到: Permission denied (publickey).

ssh admin@aliyun_IP
# 应该能正常登录
```

✅ **本节完成的标志**：root 不能直接 SSH，admin 用户可以 SSH 并 sudo。

---

## 3. 创建 tunnel 专用用户 + 限制权限

### 设计思路

- 实验室服务器跑 autossh 用专门的 `tunnel` 用户登录阿里云
- 这个 `tunnel` 用户**只能做端口转发，不能开 shell、不能执行命令、不能 sudo**
- 即使实验室服务器被入侵、tunnel 用户私钥泄露，攻击者拿到的也是个**残废账号**

### 操作步骤

```bash
# 在阿里云上以 admin 用户登录后执行

# 3.1 创建 tunnel 用户，无密码、无登录 shell（避免本地登录）
sudo useradd -m -s /usr/sbin/nologin tunnel
sudo passwd -l tunnel    # 锁定密码

# 3.2 创建 .ssh 目录
sudo mkdir -p /home/tunnel/.ssh
sudo chmod 700 /home/tunnel/.ssh
sudo touch /home/tunnel/.ssh/authorized_keys
sudo chmod 600 /home/tunnel/.ssh/authorized_keys
sudo chown -R tunnel:tunnel /home/tunnel/.ssh

# 3.3 在 sshd_config 里加一段"tunnel 用户专属规则"
sudo tee -a /etc/ssh/sshd_config <<'EOF'

# ====== Tunnel user restrictions ======
Match User tunnel
    AllowTcpForwarding remote
    GatewayPorts no
    X11Forwarding no
    PermitTTY no
    ForceCommand /bin/echo "This account is for tunneling only. No interactive shell."
    PermitOpen any
EOF

# 关键参数解释:
#   AllowTcpForwarding remote  : 只允许反向 (-R) 转发，不允许正向 (-L)
#   GatewayPorts no            : 反向端口默认只在 127.0.0.1 监听（不暴露公网）
#   X11Forwarding no           : 不允许 X11
#   PermitTTY no               : 不分配伪终端
#   ForceCommand               : 强制执行的命令，登录立刻退出
#   PermitOpen any             : 允许转发到任何端口（实际由 authorized_keys 二次限制）

# 3.4 验证配置语法
sudo sshd -t
sudo systemctl restart sshd
```

### 接下来要做的事

下一节会让你为每台**实验室服务器**生成一个专用的密钥对，然后把对应的公钥写到这个 `authorized_keys` 里——并且每个公钥都带 `permitopen` 限制只能转发指定端口。

---

## 4. 迁移现有 autossh 服务到 tunnel 用户（不中断）

### 关键原则

我们要做到**新隧道建立 → 旧隧道下线**，中间不中断学生的访问。

### 操作步骤（在每台实验室服务器上做）

#### 4.1 在实验室服务器上生成专用密钥（不要复用现有密钥）

```bash
# 在实验室 GPU-1 上以 root 执行
sudo mkdir -p /etc/lab-tunnel
sudo ssh-keygen -t ed25519 -f /etc/lab-tunnel/aliyun_tunnel_key -N "" \
    -C "lab-gpu1-tunnel-$(date +%Y%m%d)"
sudo chmod 600 /etc/lab-tunnel/aliyun_tunnel_key
sudo chmod 644 /etc/lab-tunnel/aliyun_tunnel_key.pub

# 显示公钥（待会要复制到阿里云）
sudo cat /etc/lab-tunnel/aliyun_tunnel_key.pub
```

输出大概是：
```
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... lab-gpu1-tunnel-20251231
```

#### 4.2 在阿里云上把这个公钥写入 tunnel 的 authorized_keys（带限制）

**为这台 GPU-1 分配端口**：
- SSH 反向端口：`22001` (v0.2 只反向转发 SSH)

> 为什么不再开 Jupyter/TBoard 反向端口？暴露在公网的任何 Web UI 都是攻击面
> (token 泄露即走人)。v0.2 起学生先用 SSH 鉴权进来，再用 `ssh -L`
> 建转发 —— 所有访问必经 SSH 密钥。

```bash
# 在阿里云上 admin 用户执行
sudo tee -a /home/tunnel/.ssh/authorized_keys <<'EOF'
# === lab-gpu1 (assigned port: 22001 SSH) ===
no-pty,no-X11-forwarding,no-agent-forwarding,no-user-rc,permitlisten="127.0.0.1:22001",command="/bin/echo no-shell" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... lab-gpu1-tunnel-20260506
EOF
#                  ↑ 这里粘贴 4.1 步骤里得到的完整公钥

sudo chown tunnel:tunnel /home/tunnel/.ssh/authorized_keys
sudo chmod 600 /home/tunnel/.ssh/authorized_keys
```

**关键限制说明**：

| 选项 | 作用 |
|---|---|
| `no-pty` | 不分配伪终端 |
| `no-X11-forwarding` | 禁用 X11 |
| `no-agent-forwarding` | 禁用 SSH agent 转发 |
| `permitlisten="127.0.0.1:22001"` | **只允许反向转发到这一个端口** |
| `command="/bin/echo no-shell"` | 即使有人尝试登录，立刻退出 |

#### 4.3 在实验室 GPU-1 上手工测试新连接

**先不要动现有 systemd 服务**，手动测试一下：

```bash
sudo ssh -i /etc/lab-tunnel/aliyun_tunnel_key \
  -o StrictHostKeyChecking=accept-new \
  -o ServerAliveInterval=60 \
  -N -R 22001:localhost:22 \
  tunnel@<阿里云IP> &

# 查看是否建立连接
sleep 3
sudo ss -tunap | grep 'tunnel@\|22001'
```

在**学生侧**测试连进来：
```bash
# 学生本机
ssh -p 22001 amax@<阿里云IP>
# 应该连到 GPU-1 的 SSH
```

**测试通过后，杀掉刚才的临时连接**：

```bash
sudo pkill -f "ssh.*tunnel@<阿里云IP>"
```

#### 4.4 写新的 systemd 服务（替换现有的）

保存为 `/etc/systemd/system/aliyun-tunnel-gpu1.service`：

```ini
[Unit]
Description=Reverse SSH tunnel to Aliyun bastion (gpu1)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=600
StartLimitBurst=5

[Service]
Type=simple
User=root
Group=root
Environment="AUTOSSH_GATETIME=0"
Environment="AUTOSSH_PORT=0"
ExecStart=/usr/bin/autossh -M 0 -N \
    -i /etc/lab-tunnel/aliyun_tunnel_key \
    -o ServerAliveInterval=60 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile=/etc/lab-tunnel/known_hosts \
    -R 22001:localhost:22 \
    tunnel@<阿里云IP>

Restart=always
RestartSec=15

# 安全加固
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=/etc/lab-tunnel
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictNamespaces=true
RestrictRealtime=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
```

> 把 `<阿里云IP>` 替换成实际地址。
>
> **v0.2 只保留 SSH 反向转发**。如果需要访问 Jupyter（译 8888）或 TensorBoard（6006），
> 请从客户端用 `ssh -L` 按需转发：
> ```bash
> # 笔记本上
> ssh -L 8888:localhost:8888 -p 22001 <你的用户>@<阿里云IP>
> ssh -L 6006:localhost:6006 -p 22001 <你的用户>@<阿里云IP>
> ```

#### 4.5 切换：停旧、启新

```bash
# 停掉旧的 autossh 服务（替换成你现在的实际服务名）
sudo systemctl stop <现有服务名>.service
sudo systemctl disable <现有服务名>.service

# 启动新的
sudo systemctl daemon-reload
sudo systemctl enable aliyun-tunnel-gpu1.service
sudo systemctl start aliyun-tunnel-gpu1.service

# 查看状态
sudo systemctl status aliyun-tunnel-gpu1.service
sudo journalctl -u aliyun-tunnel-gpu1.service -f
```

#### 4.6 删除阿里云 root 的反向隧道公钥（清理旧的）

新隧道工作 24 小时稳定后，回到阿里云上：

```bash
# admin@aliyun
sudo cp /root/.ssh/authorized_keys /root/.ssh/authorized_keys.bak
# 编辑 /root/.ssh/authorized_keys，删除 "lab-gpu1" 等反向隧道用的旧公钥
# 只保留你（管理员）自己的公钥
sudo nano /root/.ssh/authorized_keys
```

> 注意区分：root 的 `authorized_keys` 现在应该**只有你管理员自己的公钥**（用来你 root 登录用，但前面我们已禁用 root SSH，所以这里其实可以全部删除），实际上你应该把 root 的 authorized_keys 清空：
> ```bash
> sudo truncate -s 0 /root/.ssh/authorized_keys
> ```

✅ **本节完成的标志**：所有反向隧道走 `tunnel@aliyun`、不再用 root；学生从外部访问无中断。

---

## 5. 主机防火墙 UFW

### 当前问题

你阿里云上 `ufw status: inactive`，意味着主机防火墙完全没启用。攻击面 = 阿里云安全组放行的所有端口。

### 设计：UFW 规则

| 端口 | 协议 | 来源 | 用途 |
|---|---|---|---|
| 22 | tcp | 你能确认的 IP 段（校园网 + 家） | admin SSH |
| 22001-22099 | tcp | 任意 | 学生 SSH 反向隧道入口（**v0.2 唯一对外端口段**） |
| 80, 443 | tcp | 任意 | 如果跑 Nginx 反代 |

### 操作步骤

```bash
# 在阿里云上以 admin 执行

# 5.1 安装
sudo apt update
sudo apt install ufw -y

# 5.2 默认策略：拒绝所有入站，放行所有出站
sudo ufw default deny incoming
sudo ufw default allow outgoing

# 5.3 放行 SSH（限定来源更安全）
# 如果你的家庭/校园网有固定 IP，只放行这些：
sudo ufw allow from 115.156.0.0/16 to any port 22 proto tcp comment 'HUST campus'
# sudo ufw allow from <你家固定IP>/32 to any port 22 proto tcp comment 'home'
# 如果不确定，先放开全部 22（不推荐长期）：
# sudo ufw allow 22/tcp comment 'admin SSH'

# 5.4 放行反向隧道入口端口段 (v0.2 只剩 SSH)
sudo ufw allow 22001:22099/tcp comment 'reverse SSH tunnels'

# 5.5 如果你跑了 Nginx 反代，放行 80/443
# sudo ufw allow 80/tcp comment 'http'
# sudo ufw allow 443/tcp comment 'https'

# 5.6 ★ 启用前再三确认你能从规则允许的 IP 进来！
#     启用 UFW 后，如果你不在白名单 IP 上，会立刻被拒绝
sudo ufw enable
# 提示 "Command may disrupt existing ssh connections" → 输入 y

# 5.7 验证
sudo ufw status verbose
```

### 测试

```bash
# 从你本机：
ssh admin@aliyun_IP    # 应能进
nmap -p 1-65535 aliyun_IP   # 应只看到上面放行的端口
```

✅ **本节完成的标志**：UFW active，只放行你定义的端口；其他端口外部扫不到。

---

## 6. CrowdSec

> v0.2 用 CrowdSec 取代了旧的 fail2ban。原因：CrowdSec 除了会像 fail2ban 一样按日志 regex 封本机 IP，还会从它的社区 API (CAPI) 拉一份 **全球各地刚被实锤的恶意 IP 黑名单**，在这些 IP 还没到达你这里之前就先封了——预防式防御（pre-emptive block）。

### 操作步骤

```bash
# 6.1 添加官方 apt 仓库
sudo apt install -y curl gnupg ca-certificates
curl -s https://packagecloud.io/install/repositories/crowdsec/crowdsec/script.deb.sh | sudo bash

# 6.2 安装 CrowdSec 主程序 + iptables firewall-bouncer
sudo apt install -y crowdsec crowdsec-firewall-bouncer-iptables

# 6.3 安装完后两个服务自动跑起来，确认一下
sudo systemctl status crowdsec
sudo systemctl status crowdsec-firewall-bouncer

# 6.4 内网白名单（避免误封自己）
sudo tee /etc/crowdsec/parsers/s02-enrich/whitelists.yaml <<'EOF'
name: lab-sec/whitelists
description: "Never ban my own internal network"
whitelist:
  reason: "lab internal & campus network"
  ip:
    - "127.0.0.1"
    - "::1"
  cidr:
    - "10.0.0.0/8"
    - "172.16.0.0/12"
    - "192.168.0.0/16"
    - "115.156.0.0/16"   # 校园网按需改
EOF
sudo systemctl reload crowdsec

# 6.5 如果系统上还有旧的 fail2ban，禁用它避免两套打架
if dpkg -s fail2ban &>/dev/null; then
    sudo systemctl disable --now fail2ban
fi
```

### 常用运维命令

```bash
# 看目前被封的 IP
sudo cscli decisions list

# 看实时活动度 (解析了多少行日志、触发了几条规则)
sudo cscli metrics

# 看最近告警
sudo cscli alerts list

# 误封了某个 IP，手动解封
sudo cscli decisions delete --ip 1.2.3.4

# 把某个 IP 加永久白名单
sudo cscli decisions add --ip 1.2.3.4 --type whitelist --duration 1y

# 手动封某个 IP
sudo cscli decisions add --ip 1.2.3.4 --duration 7d
```

### 测试

```bash
# 随便挂一个恶意 IP 模拟封禁 (不影响你自己, 因为白名单里)
sudo cscli decisions add --ip 198.51.100.42 --duration 5m
sudo cscli decisions list  # 应该看到这个 IP
sudo iptables -L crowdsec-blacklists -n | grep 198.51.100.42  # iptables 中应有

# 删掉
sudo cscli decisions delete --ip 198.51.100.42
```

### 可选：接入 CrowdSec Web Console（免费）

1. 到 https://app.crowdsec.net 注册个账号（免费）
2. Console 上点 "Add a security engine"，拷贝给的 enroll key
3. 在堡垒机上执行：
   ```bash
   sudo cscli console enroll <enroll-key>
   ```
4. 回 Web Console 点 "Accept"
5. 之后所有告警/封禁都在 Web 看得到

✅ **本节完成的标志**：`cscli metrics` 能输出表格；`systemctl is-active crowdsec crowdsec-firewall-bouncer` 全部 active。

---

## 7. 阿里云控制台安全组收紧

### 设计

UFW 是主机层防火墙，阿里云安全组是云层防火墙。**两者都开 = 双保险**。

| 协议 | 端口范围 | 授权对象 | 备注 |
|---|---|---|---|
| TCP | 22/22 | 你能确定的 IP 段（学校 + 家） | 仅管理员 SSH |
| TCP | 22001/22099 | `0.0.0.0/0` | 学生反向 SSH - **v0.2 唯一对外端口段** |
| TCP | 80/80 | `0.0.0.0/0` | HTTP（仅当跑 Nginx） |
| TCP | 443/443 | `0.0.0.0/0` | HTTPS（仅当跑 Nginx） |
| ICMP | -1/-1 | `0.0.0.0/0` | 允许 ping（可选） |

### 操作步骤（控制台）

1. 登录阿里云控制台 → ECS → 实例
2. 找到你的 ECS → 实例详情 → 安全组
3. 点击进入安全组 → 配置规则 → 入方向
4. **删除** "授权对象 = `0.0.0.0/0`、端口 = 22" 的规则
5. **添加** 新规则：
   - 协议: TCP
   - 端口: 22/22
   - 授权对象: `115.156.0.0/16`（HUST 校园网网段）
   - 描述: `admin SSH from HUST`
6. 如果你家有固定 IP，再加一条：
   - 授权对象: `<你家公网IP>/32`
   - 描述: `admin SSH from home`
7. 添加端口段规则：
   - TCP `22001/22099`，`0.0.0.0/0`，描述 `student reverse SSH`
8. **保存**

> ⚠️ 改完安全组规则后**立刻测试**：
> ```bash
> ssh admin@aliyun_IP        # 应该能连
> ssh -p 22001 amax@aliyun_IP    # 应该能连到实验室 GPU-1
> ```

### 找不到家里固定 IP？

```bash
# 在你家网络下执行
curl ifconfig.me
# 或浏览器打开 https://ip.cn
```

> 注意家庭宽带 IP 可能会变（动态 IP）。可以放宽到运营商的城市级网段（比如 `218.197.0.0/16`），代价是稍微宽一点。

---

## 8. 管理员账号 2FA（Google Authenticator）

### 为什么

阿里云是公网门面，管理员账号被打 = 全军覆没。**2FA 把"密钥泄露"变成"密钥泄露 + 手机也丢了"才能登入**，门槛指数级上升。

### 操作步骤

```bash
# 8.1 在阿里云上以 admin 用户安装
sudo apt install libpam-google-authenticator -y

# 8.2 在 admin 用户下生成 2FA 密钥（不要 sudo，要用 admin 自己跑）
google-authenticator
# 一路回答 y, y, y, y, y
# 中间会显示一个 QR 码 → 用手机 Google Authenticator / Microsoft Authenticator / 阿里云 APP 扫描
# 也会列出 5 个紧急恢复码 → 抄下来收好

# 8.3 配置 PAM
sudo tee -a /etc/pam.d/sshd <<'EOF'

# Google Authenticator 2FA for SSH
auth required pam_google_authenticator.so nullok
EOF
# nullok 表示：还没设置 2FA 的用户也能登录（避免误锁）；等所有用户都配置 2FA 后改为不写

# 8.4 配置 sshd
sudo sed -i 's/^#*ChallengeResponseAuthentication.*/ChallengeResponseAuthentication yes/' /etc/ssh/sshd_config
sudo sed -i 's/^#*KbdInteractiveAuthentication.*/KbdInteractiveAuthentication yes/' /etc/ssh/sshd_config
sudo sed -i 's/^#*UsePAM.*/UsePAM yes/' /etc/ssh/sshd_config

# 强制密钥 + 2FA 双重认证
echo "AuthenticationMethods publickey,keyboard-interactive" | sudo tee -a /etc/ssh/sshd_config
echo "Match User tunnel" | sudo tee -a /etc/ssh/sshd_config
echo "    AuthenticationMethods publickey" | sudo tee -a /etc/ssh/sshd_config
# tunnel 用户只用密钥（不用 2FA），否则 autossh 没法跑

# 8.5 测试配置
sudo sshd -t

# 8.6 ★ 在新窗口测试登录后再重启服务
sudo systemctl restart sshd

# 8.7 在新终端测试
ssh admin@aliyun_IP
# 应该提示输入 6 位验证码
```

### 失败了怎么办

如果 2FA 把你锁在外面了，用 Workbench 进去把这一行删掉：
```bash
# 在 /etc/ssh/sshd_config 中删除
AuthenticationMethods publickey,keyboard-interactive
```
然后重启 sshd 即可。

---

## 9. 自动安全更新 unattended-upgrades

### 操作步骤

```bash
sudo apt install unattended-upgrades apt-listchanges -y

# 确认配置文件中开启了 security 源
sudo grep -E '^[^/]*"\${distro_id}:\${distro_codename}-security' \
    /etc/apt/apt.conf.d/50unattended-upgrades

# 启用自动下载和安装
sudo dpkg-reconfigure -plow unattended-upgrades
# 选 Yes

# 测试一次
sudo unattended-upgrade --dry-run -d

# 查看自动更新历史
sudo cat /var/log/unattended-upgrades/unattended-upgrades.log
```

> 这个会**只装安全补丁**（不会随便升级所有包），不影响你的服务运行。

---

## 10. 日志与审计 auditd

### 操作步骤

```bash
sudo apt install auditd audispd-plugins -y

# 自定义审计规则
sudo tee /etc/audit/rules.d/bastion.rules <<'EOF'
# 监控 sudoers 改动
-w /etc/sudoers -p wa -k sudoers_change
-w /etc/sudoers.d/ -p wa -k sudoers_change

# 监控 SSH 配置和密钥
-w /etc/ssh/sshd_config -p wa -k sshd_config
-w /home/tunnel/.ssh/authorized_keys -p wa -k tunnel_keys
-w /home/admin/.ssh/authorized_keys -p wa -k admin_keys

# 监控用户/密码文件
-w /etc/passwd -p wa -k user_change
-w /etc/shadow -p wa -k user_change
-w /etc/group -p wa -k user_change

# 监控防火墙规则
-w /etc/ufw/ -p wa -k ufw_change
-w /etc/crowdsec/ -p wa -k crowdsec_change

# 监控 cron
-w /etc/crontab -p wa -k cron_change
-w /etc/cron.d/ -p wa -k cron_change
EOF

sudo systemctl restart auditd
sudo auditctl -l   # 列出当前规则
```

### 查询审计日志

```bash
# 谁改过 sshd_config
sudo ausearch -k sshd_config | aureport -i

# 最近的认证事件
sudo aureport -au -i
```

---

## 11. 验证清单

加固完成后，在阿里云上跑下面这串命令，全部 ✅ 表示加固到位：

```bash
# 1) root SSH 关闭
sudo grep "^PermitRootLogin" /etc/ssh/sshd_config
# 应输出: PermitRootLogin no

# 2) 只允许指定用户登录
sudo grep "^AllowUsers" /etc/ssh/sshd_config
# 应输出: AllowUsers admin tunnel

# 3) UFW 启用
sudo ufw status | head -1
# 应输出: Status: active

# 4) CrowdSec 运行中
sudo systemctl is-active crowdsec crowdsec-firewall-bouncer
# 应都输出: active
sudo cscli metrics  # 应该能输出多张统计表

# 5) tunnel 用户登录会立刻退出
ssh -i /path/to/some/key tunnel@aliyun_IP
# 应该立刻打印 "no-shell" 后断开（如果你能显式调出 shell 就说明限制没生效）

# 6) 反向隧道仍然工作
ssh -p 22001 amax@aliyun_IP
# 应该能登录到实验室 GPU-1

# 7) 自动安全更新启用
sudo systemctl is-active unattended-upgrades
# 应输出: active

# 8) auditd 工作中
sudo systemctl is-active auditd
sudo auditctl -l | wc -l
# 应该 >= 10 条规则
```

跑一遍主目录里的 `scripts/security_check.sh` 也是好的二次校验。

---

## 12. 应急回滚

### 12.1 SSH 登不进去了

1. 用阿里云控制台 → Workbench / VNC 进入
2. 恢复 SSH 配置：
   ```bash
   sudo cp /root/hardening_backup_*/ssh_etc/sshd_config /etc/ssh/sshd_config
   sudo systemctl restart sshd
   ```

### 12.2 反向隧道断了，学生连不进来了

```bash
# 在实验室服务器上
sudo systemctl status aliyun-tunnel-gpu1
sudo journalctl -u aliyun-tunnel-gpu1 -n 50

# 常见问题:
# - 阿里云 IP 改了 → 改 systemd unit
# - tunnel 公钥写错 → 检查 authorized_keys
# - UFW 没放行 22 → ufw allow from <实验室公网IP> to any port 22
```

应急通道：临时把现有的 root@aliyun 反向隧道再起来一遍。

### 12.3 误锁了 admin 账号

Workbench 进去后：
```bash
sudo passwd admin                # 重置密码
sudo usermod -U admin            # 解锁账号
sudo faillock --user admin --reset  # 清理失败计数
```

### 12.4 完整回滚到加固前

```bash
# Workbench 进去
BAK=/root/hardening_backup_<日期>
sudo cp $BAK/ssh_etc/sshd_config /etc/ssh/sshd_config
sudo cp $BAK/sudoers /etc/sudoers
sudo cp -a $BAK/sudoers.d/* /etc/sudoers.d/
sudo cp -a $BAK/ssh_root /root/.ssh
sudo systemctl restart sshd
sudo ufw disable
sudo systemctl stop crowdsec crowdsec-firewall-bouncer 2>/dev/null || true
sudo systemctl stop fail2ban 2>/dev/null || true
```

---

## 完成后的安全态势

```
之前:
  公网 ----> 阿里云 root  ----> 反向隧道  ----> 实验室
              ↑
              ★ 单点失败:任何环节出问题都崩

之后:
  公网 ----> [安全组白名单] ----> [UFW] ----> [CrowdSec] ----> 阿里云 admin (2FA)
                                                                    ↓
                                                                  sudo 操作
                                                                    
  公网 ----> [安全组放行 22001+] ----> [UFW 22001+] ----> 阿里云 tunnel (无 shell)
                                                              ↓
                                                          反向隧道 -> 实验室
```

任何一层被攻破，其他层仍然能挡——这就是**纵深防御**。
