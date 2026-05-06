# 阿里云堡垒端口分配台账

> **作用**：记录每台实验室服务器在阿里云堡垒上分配到的反向隧道端口，避免冲突、便于运维。
> **维护者**：管理员（你）。每次新增/移除服务器时同步更新。

> **v0.2 变更**：只在阿里云堡垒侧反向转发 **SSH**，每台机只占一个对外端口。
> Jupyter / TensorBoard / Web 等默认不再在阿里云侧暴露，用客户端 `ssh -L` 按需转发。

---

## 端口分配规范

| 端口段 | 协议 | 用途 | 说明 |
|:--:|:--:|---|---|
| `22001-22099` | TCP | 各服务器的反向 **SSH** | **一台机一个端口，唯一对外端口段** |
| ~~23001-23099~~ | ~~TCP~~ | ~~反向 Jupyter~~ | v0.2 **废弃**，用 `ssh -L 8888:localhost:8888 -p 22XXX` |
| ~~24001-24099~~ | ~~TCP~~ | ~~反向 TensorBoard~~ | v0.2 **废弃**，用 `ssh -L 6006:localhost:6006 -p 22XXX` |
| ~~25001-25099~~ | ~~TCP~~ | ~~反向 HTTP/Web~~ | v0.2 **废弃**，用 `ssh -L <local>:localhost:<remote> -p 22XXX` |

**编号约定**：每台服务器有一个唯一的 2 位序号 `XX`（01-99）。
**例**：GPU-1 序号 `01`，那么它的 SSH=`22001`。

---

## 当前分配（请按你实验室的真实情况修改）

| 服务器名 | 内网 IP | 序号 | SSH 端口 | 责任人 | 备注 |
|---|---|:--:|:--:|---|---|
| `gpu-01` | 192.168.1.11 | 01 | 22001 | 张三 | RTX 4090 ×2 |
| `gpu-02` | 192.168.1.12 | 02 | 22002 | 李四 | RTX 4090 ×2 |
| `gpu-03` | 192.168.1.13 | 03 | 22003 | 王五 | RTX 3090 ×4 |
| `cpu-01` | 192.168.1.21 | 21 | 22021 | 集体 | 数据预处理 |
| `nas-01` | 192.168.1.30 | 30 | 22030 | 管理员 | Synology |

> **添加新服务器时**：
> 1. 给它分配下一个未用的序号 `XX` (01-99)
> 2. 在表格中加一行
> 3. 在该服务器上跑：
>    ```bash
>    sudo bash install.sh --aliyun-tunnel \
>        --bastion-ip=<阿里云IP> \
>        --ssh-port=22XX
>    ```
> 4. 在阿里云上 UFW 放行（或接受 22001-22099 段默认放行）：
>    ```bash
>    sudo ufw allow 22XX/tcp
>    ```
> 5. 阿里云控制台安全组同步放行（见下）

---

## 学生访问指南（可发给学生）

```bash
# 你的实验室阿里云堡垒地址: <填写实际地址>
BASTION=1.2.3.4

# 1) 连接 GPU-01 的 SSH
ssh -p 22001 yourname@$BASTION

# 2) 通过 SSH 转发访问 GPU-01 的 Jupyter (8888)
#    先在笔记本本地启用 8888 转发, SSH 进去后 Jupyter 会监听在 localhost
ssh -L 8888:localhost:8888 -p 22001 yourname@$BASTION
# 然后浏览器打开 http://localhost:8888

# 3) TensorBoard (6006) 同理
ssh -L 6006:localhost:6006 -p 22001 yourname@$BASTION

# 4) VS Code Remote-SSH 连接示例 (在 ~/.ssh/config 中加):
#   Host lab-gpu-01
#     HostName 1.2.3.4
#     User yourname
#     Port 22001
#     IdentityFile ~/.ssh/id_ed25519
# 然后: code --remote ssh-remote+lab-gpu-01 /home/yourname/project
```

在实验室服务器上启动 Jupyter 时，请确保它只监听 127.0.0.1（而不是 0.0.0.0）：

```bash
jupyter notebook --ip=127.0.0.1 --no-browser --port=8888
```

这样 Jupyter 只在实验室服务器内网网卡上监听，公网根本碰不到。

---

## 阿里云安全组规则汇总

每次新增端口段后，需要确认阿里云安全组（控制台 → ECS → 安全组 → 入方向）放行：

| 协议 | 端口范围 | 授权对象 | 描述 |
|---|---|---|---|
| TCP | 22/22 | `<HUST 校园网>/16` 和 `<管理员家庭IP>/32` | 管理员 SSH（不要用 `0.0.0.0/0`！） |
| TCP | 22001/22099 | `0.0.0.0/0` | 学生反向 SSH - **v0.2 唯一对外端口段** |
| ICMP | -1/-1 | `0.0.0.0/0` | 允许 ping（可选） |

> 之前版本的 23xxx / 24xxx / 25xxx 端口段已在 v0.2 废弃。
> 如果查到这些规则仍在，确认没有客户在用后**删除它们**，减少攻击面。

---

## 当前阿里云堡垒状态摘要

> **更新时间**：YYYY-MM-DD（手工填写）

```
ECS 实例 ID  : i-xxxxxxxxx
公网 IP      : 1.2.3.4
私网 IP      : 192.168.0.X
ECS 规格     : ecs.t6-c1m1.small (1C1G) | ecs.s6-c1m2.small (1C2G)
带宽         : 3 Mbps（按需调整）
admin 用户   : admin
tunnel 用户  : tunnel
当前隧道数   : N
```

---

## 故障排查

### 学生反映"连不上 22XXX"

```bash
# 1. 在阿里云上检查端口是否在监听
sudo ss -tlnp | grep :22XXX

# 2. 检查实验室服务器是否在跑 autossh
# (登实验室服务器)
sudo systemctl status aliyun-tunnel.service
sudo journalctl -u aliyun-tunnel.service -n 50

# 3. 检查 tunnel 用户的 authorized_keys 是否有该机的公钥
sudo grep "<主机名>" /home/tunnel/.ssh/authorized_keys

# 4. 检查 UFW / 阿里云安全组是否放行
sudo ufw status | grep 22XXX
```

### 端口冲突（两台机抢同一个端口）

错误日志通常是：`remote port forwarding failed for listen port 22001`

```bash
# 在阿里云上看是哪个隧道占着
sudo ss -tlnp | grep :22001

# 通常是某台实验室服务器在某次配置改错了。
# 找到那台机器,改对端口后 systemctl restart aliyun-tunnel.service
```

---

## 历史变更

| 日期 | 操作 | 操作人 | 备注 |
|---|---|---|---|
| YYYY-MM-DD | 初始化阿里云堡垒 | 管理员 | - |
| YYYY-MM-DD | 接入 gpu-01 | 管理员 | 序号 01 |
| YYYY-MM-DD | 接入 gpu-02 | 管理员 | 序号 02 |
