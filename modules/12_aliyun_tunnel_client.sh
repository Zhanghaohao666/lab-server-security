#!/usr/bin/env bash
# Module: 12_aliyun_tunnel_client
# Description: 部署阿里云反向隧道客户端(实验室服务器侧)
# Idempotent: yes
# Reboot required: no
# Manual: 是 - 需要 --aliyun-tunnel + --bastion-ip + --ssh-port 等参数
# ============================================================================
# 部署内容:
#   1. 安装 autossh
#   2. 生成专用密钥 /etc/lab-tunnel/aliyun_tunnel_key
#   3. 输出需要复制到阿里云 tunnel 用户 authorized_keys 的公钥行
#   4. 等待用户确认已在阿里云上配好
#   5. 测试 SSH 连通到阿里云
#   6. 部署 systemd 单元 /etc/systemd/system/aliyun-tunnel.service
#   7. 启动并验证
#
# 必需参数(从 install.sh 传入):
#   ALIYUN_BASTION_IP    阿里云堡垒公网 IP
#   ALIYUN_SSH_PORT      分配给本机的反向 SSH 端口(如 22001)
#
# 可选参数:
#   ALIYUN_TUNNEL_USER       阿里云 tunnel 用户名(默认 tunnel)
#
# 注意:
#   当前版本(v0.2)只反向转发 SSH(22)。Jupyter/TensorBoard 请通过
#   SSH LocalForward 从客户端按需建立,更安全、也节省阿里云端口。
#   例如: ssh -L 8888:localhost:8888 -p 22001 user@<bastion>
# ============================================================================

TUNNEL_DIR=/etc/lab-tunnel
TUNNEL_KEY="${TUNNEL_DIR}/aliyun_tunnel_key"
TUNNEL_KNOWN_HOSTS="${TUNNEL_DIR}/known_hosts"
TUNNEL_USER_LOCAL=tunnel-runner
SERVICE_FILE=/etc/systemd/system/aliyun-tunnel.service

hard_module() {
    log_step "阿里云隧道客户端部署..."

    # ---- 1. 验证参数 ----
    if [[ -z "${ALIYUN_BASTION_IP:-}" ]]; then
        log_error "缺少 --bastion-ip"
        log_error "用法:"
        log_error "  sudo bash install.sh --aliyun-tunnel \\"
        log_error "      --bastion-ip=1.2.3.4 \\"
        log_error "      --ssh-port=22001"
        return 1
    fi
    if [[ -z "${ALIYUN_SSH_PORT:-}" ]]; then
        log_error "缺少 --ssh-port"
        return 1
    fi

    local bastion="$ALIYUN_BASTION_IP"
    local user="${ALIYUN_TUNNEL_USER:-tunnel}"
    local ssh_port="$ALIYUN_SSH_PORT"

    # 弃用提醒: Jupyter/TBoard 参数不再使用
    if [[ -n "${ALIYUN_JUPYTER_PORT:-}" ]] || [[ -n "${ALIYUN_TENSORBOARD_PORT:-}" ]]; then
        log_warn "检测到 --jupyter-port / --tensorboard-port"
        log_warn "v0.2 起不再反向转发 Jupyter/TBoard;参数将被忽略"
        log_warn "客户端使用 LocalForward 按需转发,例如:"
        log_warn "  ssh -L 8888:localhost:8888 -p ${ssh_port} <你的用户>@${bastion}"
    fi

    # 端口范围校验
    if ! [[ "$ssh_port" =~ ^[0-9]+$ ]] || [[ "$ssh_port" -lt 1024 ]] || [[ "$ssh_port" -gt 65535 ]]; then
        log_error "端口非法: $ssh_port (必须 1024-65535)"
        return 1
    fi

    log_info "阿里云堡垒  : $bastion"
    log_info "tunnel 用户 : $user"
    log_info "SSH 反向端口: $ssh_port (仅转发 22)"

    # ---- 2. 安装 autossh ----
    log_step "安装 autossh..."
    ensure_pkg autossh

    # ---- 3. 创建本地 tunnel-runner 用户(低权运行 autossh)----
    log_step "创建本地 ${TUNNEL_USER_LOCAL} 用户..."
    if ! id "$TUNNEL_USER_LOCAL" &>/dev/null; then
        run_or_dry "useradd --system --shell /usr/sbin/nologin --home /var/lib/${TUNNEL_USER_LOCAL} --create-home ${TUNNEL_USER_LOCAL}"
    else
        log_debug "用户已存在"
    fi

    # ---- 4. 准备密钥目录 ----
    log_step "准备密钥目录..."
    run_or_dry "mkdir -p ${TUNNEL_DIR}"
    run_or_dry "chown ${TUNNEL_USER_LOCAL}:${TUNNEL_USER_LOCAL} ${TUNNEL_DIR}"
    run_or_dry "chmod 750 ${TUNNEL_DIR}"

    # ---- 5. 生成或重用密钥 ----
    if [[ -f "$TUNNEL_KEY" ]]; then
        log_info "已存在密钥,跳过生成: $TUNNEL_KEY"
    else
        log_step "生成专用密钥..."
        local key_comment="lab-$(hostname)-tunnel-$(date +%Y%m%d)"
        run_or_dry "ssh-keygen -t ed25519 -f ${TUNNEL_KEY} -N '' -C '${key_comment}'"
        run_or_dry "chown ${TUNNEL_USER_LOCAL}:${TUNNEL_USER_LOCAL} ${TUNNEL_KEY} ${TUNNEL_KEY}.pub"
        run_or_dry "chmod 600 ${TUNNEL_KEY}"
        run_or_dry "chmod 644 ${TUNNEL_KEY}.pub"
    fi

    # ---- 6. 显示需要在阿里云上配置的公钥行 ----
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]] && [[ -f "${TUNNEL_KEY}.pub" ]]; then
        local pubkey
        pubkey=$(cat "${TUNNEL_KEY}.pub")

        # permitlisten 仅允许本机分配到的那个 SSH 端口
        local permits="permitlisten=\"127.0.0.1:${ssh_port}\""

        local authorized_line="no-pty,no-X11-forwarding,no-agent-forwarding,no-user-rc,${permits},command=\"/bin/echo no-shell\" ${pubkey}"

        log_header "★ 需要你在阿里云堡垒上做的事 ★"
        cat >&2 <<EOF

${C_YELLOW}${C_BOLD}请在阿里云堡垒(${bastion})上以 admin/root 执行:${C_RESET}

  ${C_CYAN}1. 编辑 tunnel 用户的 authorized_keys${C_RESET}
     sudo nano /home/${user}/.ssh/authorized_keys

  ${C_CYAN}2. 添加这一整行(注意:整行不要换行):${C_RESET}

${C_GREEN}${authorized_line}${C_RESET}

  ${C_CYAN}3. 设置正确的权限:${C_RESET}
     sudo chown ${user}:${user} /home/${user}/.ssh/authorized_keys
     sudo chmod 600 /home/${user}/.ssh/authorized_keys

  ${C_CYAN}4. 确保阿里云 UFW 放行端口:${C_RESET}
     sudo ufw allow ${ssh_port}/tcp comment 'lab tunnel SSH'

  ${C_CYAN}5. 阿里云控制台安全组也要放行 ${ssh_port}/tcp${C_RESET}
     (登录控制台 -> ECS -> 安全组 -> 入方向)

EOF

        if ! confirm "已经在阿里云上完成了上述配置?" "n"; then
            log_warn "请配置完成后重新运行本命令"
            return 1
        fi
    fi

    # ---- 7. 测试 SSH 连通性 ----
    log_step "测试 SSH 连接到阿里云..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        # 先把 host key 加入 known_hosts(避免 strict check 失败)
        run_or_dry "sudo -u ${TUNNEL_USER_LOCAL} ssh-keyscan -t ed25519,rsa -H ${bastion} > ${TUNNEL_KNOWN_HOSTS} 2>/dev/null"
        run_or_dry "chmod 644 ${TUNNEL_KNOWN_HOSTS}"

        # 测试连接(BatchMode 防止挂起,ConnectTimeout 5 秒)
        local test_output
        test_output=$(sudo -u "$TUNNEL_USER_LOCAL" ssh \
            -i "$TUNNEL_KEY" \
            -o BatchMode=yes \
            -o ConnectTimeout=10 \
            -o StrictHostKeyChecking=accept-new \
            -o UserKnownHostsFile="$TUNNEL_KNOWN_HOSTS" \
            -o IdentitiesOnly=yes \
            "${user}@${bastion}" \
            'echo OK' 2>&1 || true)

        # 由于阿里云那边的 ForceCommand 是 /bin/echo no-shell,我们看到 "no-shell" 也算正常
        if echo "$test_output" | grep -qE "(no-shell|^OK$)"; then
            log_success "SSH 连接成功(收到 tunnel 用户的拒绝 shell 响应,这是正常的)"
        elif echo "$test_output" | grep -qi "permission denied"; then
            log_error "SSH 认证失败"
            log_error "$test_output"
            log_error "请检查阿里云上的 authorized_keys 是否正确"
            return 1
        elif echo "$test_output" | grep -qi "connection refused\|timed out\|no route"; then
            log_error "无法连接到阿里云 ${bastion}:22"
            log_error "请检查:"
            log_error "  1) 阿里云 IP 是否正确"
            log_error "  2) 阿里云安全组是否放行 22 端口"
            log_error "  3) 本机是否能访问公网"
            return 1
        else
            log_warn "测试响应未确认,但未明确失败:"
            log_warn "$test_output"
            if ! confirm "继续部署 systemd 服务?" "y"; then
                return 1
            fi
        fi
    fi

    # ---- 8. 写 systemd 服务文件 ----
    log_step "部署 systemd 服务..."
    backup_file "$SERVICE_FILE"

    # 只反向转发 SSH
    local r_args="-R ${ssh_port}:localhost:22"

    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Reverse SSH tunnel to Aliyun bastion (${bastion})
Documentation=https://github.com/your-username/lab-server-security
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=600
StartLimitBurst=5

[Service]
Type=simple
User=${TUNNEL_USER_LOCAL}
Group=${TUNNEL_USER_LOCAL}

Environment="AUTOSSH_GATETIME=0"
Environment="AUTOSSH_PORT=0"

ExecStart=/usr/bin/autossh -M 0 -N \\
    -i ${TUNNEL_KEY} \\
    -o ServerAliveInterval=60 \\
    -o ServerAliveCountMax=3 \\
    -o ExitOnForwardFailure=yes \\
    -o StrictHostKeyChecking=yes \\
    -o UserKnownHostsFile=${TUNNEL_KNOWN_HOSTS} \\
    -o IdentitiesOnly=yes \\
    -o PasswordAuthentication=no \\
    -o PubkeyAuthentication=yes \\
    ${r_args} \\
    ${user}@${bastion}

Restart=always
RestartSec=15

# systemd 安全沙箱
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=${TUNNEL_DIR}
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
ProtectProc=invisible
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
SystemCallFilter=@system-service
CapabilityBoundingSet=
AmbientCapabilities=
PrivateUsers=true
LockPersonality=true
MemoryDenyWriteExecute=true

StandardOutput=journal
StandardError=journal
SyslogIdentifier=aliyun-tunnel

[Install]
WantedBy=multi-user.target
EOF
    fi

    # ---- 9. 启动服务 ----
    log_step "启动 aliyun-tunnel.service..."
    run_or_dry "systemctl daemon-reload"
    run_or_dry "systemctl enable aliyun-tunnel.service"

    # 如果服务已经在跑,先停掉再起,避免新旧并存
    if systemctl is-active --quiet aliyun-tunnel.service 2>/dev/null; then
        log_info "服务已在运行,先停止..."
        run_or_dry "systemctl stop aliyun-tunnel.service"
        sleep 2
    fi
    run_or_dry "systemctl start aliyun-tunnel.service"

    # 等待 5 秒看是否稳定
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        sleep 5
        if ! systemctl is-active --quiet aliyun-tunnel.service; then
            log_error "服务启动失败,查看:"
            log_error "  journalctl -u aliyun-tunnel.service -n 50"
            return 1
        fi
        log_success "服务运行中"

        # 显示状态
        systemctl status aliyun-tunnel.service --no-pager -l | head -20 >&2 || true
    fi

    # ---- 10. 输出验证步骤 ----
    log_header "完成"
    cat >&2 <<EOF

${C_GREEN}${C_BOLD}阿里云隧道客户端部署完成!${C_RESET}

${C_CYAN}本机状态:${C_RESET}
  服务名称   : aliyun-tunnel.service
  运行用户   : ${TUNNEL_USER_LOCAL}
  专用密钥   : ${TUNNEL_KEY}
  阿里云堡垒 : ${user}@${bastion}
  反向 SSH   : ${ssh_port} -> localhost:22 (仅此一个端口)

${C_CYAN}验证(从你笔记本):${C_RESET}
  ssh -p ${ssh_port} <你的用户名>@${bastion}

${C_CYAN}如果需要访问本机的 Jupyter / TensorBoard / Web 服务:${C_RESET}
  不要在阿里云侧再开反向端口,用客户端 LocalForward 更安全:
    ssh -L 8888:localhost:8888 -p ${ssh_port} <你的用户名>@${bastion}
    # 然后浏览器打开 http://localhost:8888
  原理: 先 SSH 进实验室机,再由 SSH 在本地建立 8888 转发

${C_CYAN}查看服务状态:${C_RESET}
  sudo systemctl status aliyun-tunnel.service
  sudo journalctl -u aliyun-tunnel.service -f

${C_CYAN}如需重启:${C_RESET}
  sudo systemctl restart aliyun-tunnel.service

${C_YELLOW}建议下一步:${C_RESET}
  1) 关闭本机公网 22 端口(已通过隧道暴露)
     sudo ufw delete allow 22/tcp 2>/dev/null
     如果 SSH 仍需 LAN 内访问,只放行内网:
     sudo ufw allow from 10.0.0.0/8 to any port 22

  2) Jupyter / TensorBoard 改为只监听 127.0.0.1
     例如 Jupyter:
       jupyter notebook --ip=127.0.0.1 --no-browser

EOF

    return 0
}
