#!/usr/bin/env bash
# Module: 99_aliyun_bastion_setup
# Description: 阿里云堡垒加固 - 在阿里云 ECS 上跑(不是实验室服务器)
# Idempotent: yes
# Reboot required: no
# Manual: 是 - 需要 --aliyun-bastion 触发
# ============================================================================
# 在阿里云 ECS 上完成:
#   1. 提示用户在阿里云控制台开 Workbench(逃生通道)
#   2. 创建管理员普通用户(从 root 迁移)
#   3. 关闭 root SSH 登录
#   4. 创建 tunnel 专用用户(只能反向转发,不能开 shell)
#   5. 安装并启用 UFW + CrowdSec + unattended-upgrades
#   6. 显示阿里云控制台安全组配置提示
#
# 只开放 SSH 反向隐道端口段(22001-22099);
# Jupyter/TensorBoard 不在阿里云侧暴露,从客户端用 LocalForward 按需转发。
#
# 警告: 本模块会改变 SSH 配置,可能锁定你。请务必先确认 Workbench 可用!
# ============================================================================

hard_module() {
    log_header "★★ 阿里云堡垒加固 - 高风险操作 ★★"

    # ---- 0. 严重警告 ----
    cat >&2 <<EOF
${C_YELLOW}${C_BOLD}本模块会:${C_RESET}
  - 关闭 root SSH 登录(改用普通管理员账号)
  - 修改 sshd_config(可能影响连接)
  - 启用 UFW 防火墙(默认拒绝入站)

${C_RED}${C_BOLD}如果中途失败或配置错误,你可能被锁在外面!${C_RESET}

${C_GREEN}必须先确认逃生通道可用:${C_RESET}
  1. 打开阿里云控制台
  2. ECS -> 实例列表 -> 找到本机 -> 远程连接
  3. 选择 "Workbench 远程连接"
  4. 用 ECS 实例密码登录,${C_BOLD}测试能进去${C_RESET}
  5. 如果不知道密码,先去 ECS 详情 -> "重置实例密码"

EOF
    if ! confirm "已经在阿里云控制台测试了 Workbench 远程连接可用?" "n"; then
        log_error "请先准备 Workbench 逃生通道再运行本模块"
        return 1
    fi

    # ---- 1. 检测当前环境 ----
    log_step "环境检测..."
    if [[ -f /sys/class/dmi/id/product_name ]]; then
        local product
        product=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
        log_info "DMI product: $product"
        if echo "$product" | grep -qiE 'Alibaba|Aliyun'; then
            log_success "检测到阿里云 ECS 平台"
        else
            log_warn "DMI 信息不像阿里云。本模块仍会运行,但请确认你在正确的机器上!"
            if ! confirm "确认这是你想加固的阿里云堡垒?" "n"; then
                return 1
            fi
        fi
    fi

    # ---- 2. 当前登录用户审计 ----
    log_step "审计当前登录情况..."
    log_info "最近登录:"
    last -a -n 10 2>/dev/null | head -10 >&2 || true
    log_info ""
    log_info "近期失败登录尝试:"
    grep "Failed password" /var/log/auth.log 2>/dev/null | tail -5 >&2 || true

    # ---- 3. 创建管理员用户 ----
    log_header "Step 1: 创建管理员普通用户"

    local admin_user=""
    if [[ -n "${LAB_SEC_ADMIN_USER:-}" ]]; then
        admin_user="$LAB_SEC_ADMIN_USER"
    else
        local default_admin="admin"
        # 检查 admin 是否已存在
        if id "$default_admin" &>/dev/null; then
            log_info "admin 用户已存在"
            admin_user="$default_admin"
        else
            read -r -p "请输入管理员用户名(默认: admin): " admin_user
            admin_user="${admin_user:-admin}"
        fi
    fi

    if ! id "$admin_user" &>/dev/null; then
        log_step "创建用户: $admin_user"
        run_or_dry "useradd -m -s /bin/bash -G sudo ${admin_user}"

        if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
            log_warn "请为 $admin_user 设置一个强密码(至少 16 位混合字符)"
            until passwd "$admin_user"; do
                log_warn "请重试"
            done
        fi
    else
        # 确保在 sudo 组
        if ! id -nG "$admin_user" | grep -qw sudo; then
            log_info "添加 $admin_user 到 sudo 组"
            run_or_dry "usermod -aG sudo ${admin_user}"
        fi
    fi

    # ---- 4. 配置 admin SSH 公钥 ----
    log_step "配置 $admin_user 的 SSH 公钥..."
    local ssh_dir="/home/${admin_user}/.ssh"
    run_or_dry "mkdir -p ${ssh_dir}"
    run_or_dry "chmod 700 ${ssh_dir}"
    run_or_dry "touch ${ssh_dir}/authorized_keys"
    run_or_dry "chmod 600 ${ssh_dir}/authorized_keys"
    run_or_dry "chown -R ${admin_user}:${admin_user} ${ssh_dir}"

    # 如果 admin 还没有公钥,提示从 root 复制
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]] && [[ ! -s "${ssh_dir}/authorized_keys" ]]; then
        if [[ -s /root/.ssh/authorized_keys ]]; then
            log_warn "admin 没有公钥。要从 /root/.ssh/authorized_keys 复制吗?"
            log_warn "${C_RED}注意: 仅复制你管理员自己的公钥,不要复制反向隧道用的公钥!${C_RESET}"
            log_info ""
            log_info "/root/.ssh/authorized_keys 内容:"
            nl /root/.ssh/authorized_keys >&2
            log_info ""
            read -r -p "请输入要复制的行号(逗号分隔,如 '1,3'): " line_nums
            if [[ -n "$line_nums" ]]; then
                for n in ${line_nums//,/ }; do
                    sed -n "${n}p" /root/.ssh/authorized_keys >> "${ssh_dir}/authorized_keys"
                done
                chown "${admin_user}:${admin_user}" "${ssh_dir}/authorized_keys"
                log_success "已复制 $(wc -l < "${ssh_dir}/authorized_keys") 个公钥"
            fi
        else
            log_warn "请稍后手工把你的公钥粘贴到 ${ssh_dir}/authorized_keys"
        fi
    fi

    # 测试登录(强烈建议)
    log_warn ""
    log_warn "${C_YELLOW}${C_BOLD}★ 在继续之前,请在你本机另开终端测试:${C_RESET}"
    log_warn "  ssh ${admin_user}@$(get_primary_ip || echo '<本机IP>')"
    log_warn "  登录后执行: sudo whoami"
    log_warn "  应该输出 root"
    log_warn ""
    if ! confirm "已经在新窗口测试 admin 登录成功且 sudo 可用?" "n"; then
        log_error "请先确认 admin 账号可用,再继续。"
        return 1
    fi

    # ---- 5. 创建 tunnel 用户 ----
    log_header "Step 2: 创建 tunnel 反向隧道用户"

    if ! id tunnel &>/dev/null; then
        log_step "创建 tunnel 用户..."
        run_or_dry "useradd -m -s /usr/sbin/nologin tunnel"
        run_or_dry "passwd -l tunnel"
    else
        log_info "tunnel 用户已存在"
    fi

    run_or_dry "mkdir -p /home/tunnel/.ssh"
    run_or_dry "chmod 700 /home/tunnel/.ssh"
    run_or_dry "touch /home/tunnel/.ssh/authorized_keys"
    run_or_dry "chmod 600 /home/tunnel/.ssh/authorized_keys"
    run_or_dry "chown -R tunnel:tunnel /home/tunnel/.ssh"

    # ---- 6. SSH 加固(关 root, 加 tunnel Match)----
    log_header "Step 3: 加固 sshd_config"

    backup_file /etc/ssh/sshd_config
    backup_dir /etc/ssh/sshd_config.d

    # 用 sshd_config.d/ 模式
    if ! grep -q '^Include /etc/ssh/sshd_config.d' /etc/ssh/sshd_config; then
        log_info "添加 Include /etc/ssh/sshd_config.d/*.conf"
        run_or_dry "sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config"
    fi

    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > /etc/ssh/sshd_config.d/00-bastion.conf <<EOF
# ============================================================================
# lab-server-security :: aliyun bastion sshd config
# Generated: $(date)
# ============================================================================

Protocol 2

# 强加密
KexAlgorithms curve25519-sha256@libssh.org,ecdh-sha2-nistp521,ecdh-sha2-nistp384,ecdh-sha2-nistp256,diffie-hellman-group-exchange-sha256
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com

# 认证
PubkeyAuthentication yes
PasswordAuthentication no
PermitEmptyPasswords no
ChallengeResponseAuthentication no
HostbasedAuthentication no

# 关键: 禁止 root 直接登录
PermitRootLogin no
MaxAuthTries 3
MaxSessions 10
LoginGraceTime 30

# 仅允许指定用户/组登录
AllowUsers ${admin_user} tunnel

# 协议安全
StrictModes yes
UsePAM yes
ClientAliveInterval 300
ClientAliveCountMax 2
PermitUserEnvironment no
X11Forwarding no
PrintMotd no

# Banner
Banner /etc/issue.net

# ============================================================================
# Tunnel 用户专属规则(只能反向转发,不能开 shell)
# ============================================================================
Match User tunnel
    AllowTcpForwarding remote
    GatewayPorts no
    X11Forwarding no
    PermitTTY no
    ForceCommand /bin/echo "This account is for tunneling only. No interactive shell."
    PermitOpen any
    AuthenticationMethods publickey
EOF

        # Banner
        cat > /etc/issue.net <<'BANNER'
*****************************************************************
                    AUTHORIZED ACCESS ONLY
*****************************************************************
This is the lab security bastion. All activity is logged.
Unauthorized access will be prosecuted.
*****************************************************************
BANNER
    fi

    # 验证语法
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        if ! sshd -t; then
            log_error "sshd 语法错误,移除新配置"
            rm -f /etc/ssh/sshd_config.d/00-bastion.conf
            return 1
        fi
    fi
    log_success "sshd 配置语法 OK"

    # 重启 sshd
    log_warn "${C_YELLOW}即将重启 sshd。当前 SSH 会话不会断,但新连接会用新配置。${C_RESET}"
    run_or_dry "systemctl restart ssh"

    # ---- 7. UFW ----
    log_header "Step 4: UFW 主机防火墙"

    ensure_pkg ufw

    log_step "配置 UFW..."
    run_or_dry "ufw --force reset"
    run_or_dry "ufw default deny incoming"
    run_or_dry "ufw default allow outgoing"

    # SSH(限速 + 来源控制提示)
    run_or_dry "ufw limit 22/tcp comment 'SSH (rate-limited)'"

    # 反向隧道 SSH 端口段(大方放开,真实隧道由 authorized_keys permitlisten 控制)
    # 注: v0.2 只反向转发 SSH。Jupyter/TBoard 请用客户端 LocalForward。
    log_info "放行反向 SSH 隧道端口段 22001-22099"
    run_or_dry "ufw allow 22001:22099/tcp comment 'lab tunnel SSH range'"

    log_step "启用 UFW..."
    run_or_dry "yes | ufw enable"
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        ufw status verbose >&2
    fi

    # ---- 8. CrowdSec (取代 fail2ban) ----
    log_header "Step 5: CrowdSec (取代 fail2ban)"
    install_crowdsec_and_bouncer

    # ---- 8b. 如果系统装过旧版 fail2ban,停掉以免两套冲突 ----
    if dpkg -s fail2ban &>/dev/null; then
        log_warn "检测到旧的 fail2ban 已安装,CrowdSec 已接手封禁职责"
        log_warn "停掉并禁用 fail2ban,配置文件保留在 /etc/fail2ban/ 方便下次排查"
        run_or_dry "systemctl disable --now fail2ban" || true
    fi

    # ---- 9. unattended-upgrades ----
    log_header "Step 6: 自动安全更新"
    ensure_pkgs unattended-upgrades apt-listchanges

    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        # 启用自动安装
        cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
    fi
    run_or_dry "systemctl enable --now unattended-upgrades"

    # ---- 10. 日志审计配置 ----
    log_header "Step 7: 审计基础"
    ensure_pkg auditd

    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > /etc/audit/rules.d/bastion.rules <<'EOF'
-w /etc/sudoers -p wa -k sudoers_change
-w /etc/sudoers.d/ -p wa -k sudoers_change
-w /etc/ssh/sshd_config -p wa -k sshd_config
-w /etc/ssh/sshd_config.d/ -p wa -k sshd_config
-w /home/tunnel/.ssh/authorized_keys -p wa -k tunnel_keys
-w /etc/passwd -p wa -k user_change
-w /etc/shadow -p wa -k user_change
-w /etc/group -p wa -k user_change
-w /etc/ufw/ -p wa -k ufw_change
-w /etc/crowdsec/ -p wa -k crowdsec_change
EOF
    fi
    run_or_dry "augenrules --load 2>/dev/null || true"
    run_or_dry "systemctl enable --now auditd"

    # ---- 11. 最终输出: 阿里云控制台手工步骤 ----
    log_header "完成!以下是你需要在阿里云控制台手工做的事"

    cat >&2 <<EOF
${C_CYAN}${C_BOLD}阿里云堡垒加固完成。${C_RESET}

但还有 ${C_YELLOW}${C_BOLD}3 件事必须在阿里云控制台手工完成:${C_RESET}

${C_GREEN}A. 收紧安全组规则${C_RESET}
   控制台 -> ECS -> 实例 -> 找到本机 -> 安全组 -> 配置规则
   入方向规则:
     - 22/TCP : 授权对象改为你能确定的 IP 段
       (例如 HUST 校园网 115.156.0.0/16 + 你家固定 IP)
       ${C_RED}不要保留 0.0.0.0/0${C_RESET}
     - 22001-22099/TCP : 0.0.0.0/0 (学生反向 SSH - 当前唯一对外转发端口段)
   出方向规则: 默认全放行即可

   注: Jupyter / TensorBoard / Web 不在阿里云侧暴露。
       学生在客户端用 ssh -L 8888:localhost:8888 -p 2200X 按需转发。

${C_GREEN}B. 启用云监控告警${C_RESET}
   控制台 -> 云监控 -> 报警服务 -> 报警规则
   建议配置:
     - CPU 使用率 > 90% 持续 5 分钟 (异常占用 / 挖矿)
     - 公网出方向流量 > 100 Mbps (数据外泄)
     - SSH 登录失败次数突增 (暴破)

${C_GREEN}C. 启用操作审计 (ActionTrail)${C_RESET}
   控制台 -> 操作审计 -> 创建跟踪
   把所有控制台操作的事件保存到 OSS,留 90 天
   (有助于回溯"谁在控制台改了什么")

${C_CYAN}下一步:${C_RESET}
  在每台实验室服务器上跑:
    sudo bash install.sh --aliyun-tunnel \\
        --bastion-ip=$(get_primary_ip || echo '<本机IP>') \\
        --ssh-port=2200X

  端口分配建议(只需一个端口/机):
    GPU-1: 22001
    GPU-2: 22002
    NAS  : 22020

  Jupyter/TBoard 客户端访问示例(以 GPU-1 为例):
    ssh -L 8888:localhost:8888 -p 22001 <你的用户>@$(get_primary_ip || echo '<本机IP>')
    ssh -L 6006:localhost:6006 -p 22001 <你的用户>@$(get_primary_ip || echo '<本机IP>')

${C_YELLOW}重要: 确认完上面 A/B/C 后,从你本机测试一次:${C_RESET}
  ssh ${admin_user}@$(get_primary_ip || echo '<本机IP>')
  应该能正常登录,且原来的 root@${admin_user/admin/IP} 不能再用

EOF

    return 0
}
