# 应急响应手册（Incident Response Playbook）

> **被攻击 / 怀疑被入侵时，从上往下严格执行。第一个小时是黄金时间。**

---

## 0. 心态准则

1. **冷静**：90% 的"被入侵"其实是误报或学生误操作。
2. **不要恐慌删除**：删除可疑文件 = 销毁证据 + 告诉攻击者你发现了。
3. **保留现场**：先取证再处置。
4. **及时上报**：导师 → 学院网络中心。涉及个人信息泄露**必须**上报。

---

## 1. 立即动作（5 分钟内）

### 1.1 隔离机器（断网 ≠ 关机）

**关键**：保留内存中的进程、网络连接、攻击者的 shell 状态。

```bash
# 方式 A: 在机器上断网（推荐，可立刻取证）
sudo ufw default deny incoming
sudo ufw default deny outgoing
# 留一条本地访问规则给自己 (如果你在 Tailscale 上，保留 tailscale0)
sudo ufw allow in on tailscale0
sudo ufw allow out on tailscale0
sudo ufw enable

# 方式 B: 在交换机/路由器上拔掉该机器的网线/VLAN
# (物理上最安全，但你失去远程访问)
```

**绝对不要做**：
- ❌ `sudo reboot` —— 内存证据全没
- ❌ `sudo shutdown` —— 同上
- ❌ `rm -rf /tmp/可疑文件` —— 销毁证据
- ❌ 立即重装系统 —— 不知道攻击者怎么进来的，重装也会再被打

### 1.2 通知

按顺序：
1. 实验室导师
2. 其他管理员（如有）
3. 学院/学校网络安全中心（如怀疑数据泄露/勒索）
4. （严重情况）报警

---

## 2. 取证（隔离后立刻做，30 分钟内）

把以下命令的输出**全部保存到一个独立的、新挂载的 U 盘或网络存储**（**不要**保存到本机，因为本机已不可信）。

### 2.1 一键取证脚本

```bash
# 在机器上执行
EVID=/mnt/usb/evidence_$(hostname)_$(date +%Y%m%d_%H%M%S)
sudo mkdir -p "$EVID"
cd "$EVID"

# 进程
sudo ps auxef > processes.txt
sudo ps -eo pid,ppid,user,cmd --forest > processes_tree.txt

# 网络
sudo ss -tunap > netstat.txt
sudo ss -tunlp > listening.txt
sudo iptables-save > iptables.txt

# 用户与登录
sudo last -a > last.txt
sudo lastb -a > lastb.txt
sudo who -a > who.txt
sudo cat /etc/passwd > passwd.txt
sudo cat /etc/shadow > shadow.txt
sudo cat /etc/group > group.txt
sudo cp -r /etc/sudoers /etc/sudoers.d/ . 2>/dev/null

# SSH 密钥
sudo cp -r /root/.ssh ssh_root 2>/dev/null
sudo cp -r /home/*/.ssh ssh_users 2>/dev/null

# Cron
sudo cp /etc/crontab .
sudo cp -r /etc/cron.* .
for u in $(cut -f1 -d: /etc/passwd); do
    sudo crontab -u "$u" -l > "cron_$u.txt" 2>/dev/null
done

# Systemd
systemctl list-units --type=service --state=running > systemd_running.txt
sudo cp -r /etc/systemd/system systemd_etc

# 日志（重要）
sudo cp -r /var/log .
# 注意 /var/log 可能很大，可以只拿关键的:
# sudo cp /var/log/{auth,syslog,kern,dmesg,wtmp,btmp}.log* .

# 内存中已删除但仍运行的进程
sudo ls -l /proc/*/exe 2>/dev/null | grep deleted > deleted_exec.txt

# 文件最近修改时间
sudo find / -xdev -mtime -7 -type f -not -path '/proc/*' -not -path '/sys/*' \
     2>/dev/null > files_modified_7d.txt

# 当前 shell 历史
sudo cp /root/.bash_history bash_history_root.txt 2>/dev/null
for h in /home/*/.bash_history; do
    sudo cp "$h" "bash_history_$(basename $(dirname "$h")).txt" 2>/dev/null
done

# 内存 dump (如有 LiME 工具，可选，需要 root + 大磁盘空间)
# sudo insmod lime.ko "path=$EVID/memory.lime format=raw"

# 计算所有证据文件的哈希（防止后续证据被质疑）
find "$EVID" -type f -exec sha256sum {} \; > /tmp/evidence_hashes.txt
mv /tmp/evidence_hashes.txt "$EVID/"

echo "证据保存到 $EVID"
ls -la "$EVID"
```

### 2.2 把证据带离现场

```bash
# 打包加密（密码自己记牢）
tar -czf - "$EVID" | gpg -c > "$EVID.tar.gz.gpg"
# 或用 zip 加密
# 拷到 U 盘 / 上传到不在被攻击网络里的存储
```

---

## 3. 分析（取证完成后）

### 3.1 找入口点

回答 3 个问题：
1. **怎么进来的？**（SSH 暴破？frp 隧道？暴露的 Jupyter？已知漏洞？）
2. **什么时候进来的？**（看 last/auth.log 找异常登录时间点）
3. **做了什么？**（bash_history、文件修改时间线）

```bash
# 失败登录最多的 IP（可能是暴破来源）
grep 'Failed password' /var/log/auth.log* | \
    grep -oE 'from [0-9.]+' | sort | uniq -c | sort -rn | head

# 成功登录的异常 IP（不是常用的）
grep 'Accepted' /var/log/auth.log* | \
    grep -oE 'from [0-9.]+' | sort -u

# 最近一周新增的可执行文件
find / -xdev -mtime -7 -type f -perm -100 \
    -not -path '/proc/*' -not -path '/sys/*' \
    -not -path '/usr/*' -not -path '/var/lib/dpkg/*' 2>/dev/null

# 攻击者的命令历史 (如果还在)
for h in /home/*/.bash_history /root/.bash_history; do
    echo "=== $h ==="; cat "$h" 2>/dev/null
done

# 看时间点附近的 /var/log/syslog
grep -A 5 -B 5 "异常时间点" /var/log/syslog
```

### 3.2 评估损失

| 检查项 | 命令 |
|---|---|
| 数据是否被删 | 检查 `/home`、关键数据目录文件数对比备份 |
| 数据是否被偷 | 看 `/var/log/auth.log` 出站连接、`scp`/`rsync` 调用 |
| 是否被加密勒索 | 找扩展名异常的文件: `find /home -name "*.locked"` |
| 是否在挖矿 | `top`、`nvidia-smi`、电费记录 |
| 是否被植入后门 | SSH authorized_keys、cron、systemd 服务、`/etc/ld.so.preload` |
| 是否成跳板攻击别人 | 出站连接日志、出站流量异常 |

---

## 4. 处置

### 4.1 决策树

```
是否能确定入口、范围、清除所有后门?
       │
       ├── 是  →  可考虑"原地修复" (但风险仍大，不推荐)
       └── 否  →  从备份重装 (强烈推荐)
```

> **现实建议**：除非是非常轻微的事件（比如学生不小心把端口开到公网，但没被利用），**一律重装**。Rootkit 和高级持久化几乎不可能彻底清干净。

### 4.2 重装流程（推荐）

1. **从备份恢复用户数据到一个干净的存储**（不是直接覆盖到新系统）。
2. **新机器全新安装最新 OS**（注意从官方镜像，校验 SHA256）。
3. **应用 `MANAGEMENT_PLAN.md` 的全部加固**，再连网。
4. **检查恢复回来的用户数据**：
   - 扫毒：`clamscan -r --infected /restored-data`
   - 检查 `~/.ssh/authorized_keys` 是否被植入
   - 检查 `~/.bashrc` `~/.profile` 是否被改
   - 检查家目录里的 `.systemd/` `.config/autostart/` 之类
5. **更换所有密钥与凭证**：
   - 所有用户的 SSH 密钥废弃，重新提交新公钥
   - 所有 API Key（GitHub Token、云厂商 Key 等）轮换
   - 数据库密码全部改
   - 服务器自身的 SSH host key 重新生成

### 4.3 原地修复（仅当 100% 确定范围）

```bash
# 移除攻击者的进程
sudo kill -9 <PID>

# 移除可疑文件 (先备份再删)
sudo cp 可疑文件 /root/quarantine/
sudo rm 可疑文件

# 删除攻击者添加的用户
sudo userdel -r <user>

# 清理 authorized_keys
# 备份后逐个核对每个 key，删掉不认识的
sudo cp /root/.ssh/authorized_keys /root/quarantine/

# 清理 cron
sudo crontab -e   # 全部用户都要查

# 清理 systemd 服务
sudo systemctl stop 可疑服务
sudo systemctl disable 可疑服务
sudo rm /etc/systemd/system/可疑.service

# 清理 ld.so.preload
sudo cp /etc/ld.so.preload /root/quarantine/
sudo truncate -s 0 /etc/ld.so.preload

# 重启网络服务
sudo systemctl restart sshd
```

---

## 5. 恢复

1. 重新放行流量到机器（先恢复内网、再考虑外网）。
2. 通知用户机器已经可用，但所有人**必须重新提交 SSH 公钥**（旧的全部失效）。
3. 至少**前 7 天**密集监控（`tail -f /var/log/lab-sec/quick.log`）。
4. 跑全量 `security_check.sh` 确认干净。

---

## 6. 复盘（事后必做）

写一份事故报告，至少包含：

| 项目 | 内容 |
|---|---|
| 时间线 | 入侵开始时间 / 发现时间 / 隔离时间 / 恢复时间 |
| 入口 | 哪个漏洞/弱点被利用 |
| 影响范围 | 哪些机器、哪些数据、哪些用户 |
| 攻击者行为 | 来源 IP、做了什么、是否还活跃 |
| 损失评估 | 数据损失、停机时长、人力成本 |
| 改进措施 | 本方案需要怎么更新 |
| 是否需要外部通知 | 学校、用户、公安 |

**事故报告归档**到一个独立的私有 Git 仓库，作为知识库累积。

---

## 7. 常见入侵剧本快速识别

### 7.1 frp / 反向隧道入侵 (本实验室上次的情况)

**特征**：
- 有 `frpc`、`frps`、`ngrok` 等进程
- 有 `ssh -R` 反向隧道
- 出站连接到一个固定的公网 IP:7000 或 7100
- 学生家目录里有 `frpc.ini` / `frpc.toml`

**处置**：杀进程 → 找配置文件 → 找学生谈话 → 加固出站防火墙

### 7.2 暴力破解 SSH 后入侵

**特征**：
- `/var/log/auth.log` 大量 `Failed password`
- 突然出现 `Accepted password from <异常 IP>`
- 紧接着可能出现新增用户、新增 SSH key

**处置**：CrowdSec（取代 fail2ban，含社区黑名单）+ 密钥-only + 改 SSH 端口（治标）

### 7.3 挖矿木马

**特征**：
- CPU/GPU 100% 占用，进程名诡异（`kdevtmpfsi`、`kinsing`、`xmrig` 改名）
- 出站到矿池 IP（`stratum+tcp://`）
- 在 `/tmp`、`/var/tmp`、`/dev/shm` 中有可执行文件
- cron 里有定时下载执行的命令

**处置**：杀进程（注意有些会自启动，要先删 cron 再杀进程）→ 看进入点（多半是弱口令 Redis/Docker API/SSH）

### 7.4 勒索软件

**特征**：
- 大量文件扩展名变成 `.locked` `.crypt` `.encrypted`
- 桌面或目录里出现 `READ_ME.txt` / `HOW_TO_DECRYPT.html`
- 文件无法打开

**处置**：**绝不付赎金**（多半付了也拿不回来）→ 从备份恢复 → 上报警方

### 7.5 供应链攻击 (恶意 pip 包 / Docker 镜像)

**特征**：
- 装完某个库后服务器开始有异常出站
- 来源是某个不太知名的 PyPI 包

**处置**：定位到具体 pip/conda 包 → 卸载 → 上报到 PyPI 安全团队

---

## 8. 联系信息（请填写）

> 在事件发生时这些信息要立刻可用，建议**打印贴墙上**。

```
导师 (姓名 / 电话 / 邮箱):
副管理员:
学院网络中心:
学校信息中心:
报警电话: 110
网安报警: 12377
```

---

**最重要的话**：处理一个被入侵的服务器，**只有"做对"和"做错"，没有"差不多"**。慢一点、写下来、按步骤来，比慌乱中乱删文件好一万倍。
