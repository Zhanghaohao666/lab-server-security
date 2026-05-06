#!/usr/bin/env bash
# Module: 02_firewall
# Description: 安装并配置 UFW 防火墙(默认拒绝入站,放行 SSH)
# Idempotent: yes
# Reboot required: no
# ============================================================================

hard_module() {
    log_step "安装 UFW..."
    ensure_pkg ufw

    log_step "备份当前防火墙规则..."
    backup_file /etc/ufw/user.rules
    backup_file /etc/ufw/user6.rules
    backup_file /etc/default/ufw

    log_step "确定 SSH 端口..."
    # 从现有 sshd_config 解析当前端口(可能已被改过)
    local ssh_port
    ssh_port=$(grep -E '^Port\s+[0-9]+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | head -1)
    ssh_port="${ssh_port:-22}"
    log_info "SSH 端口: $ssh_port"

    log_step "配置 UFW 默认策略..."
    run_or_dry "ufw --force reset"
    run_or_dry "ufw default deny incoming"
    run_or_dry "ufw default allow outgoing"

    log_step "放行 SSH(rate-limit 防暴破)..."
    # ufw limit:同一 IP 30 秒内连接不能超过 6 次,触发后封禁
    run_or_dry "ufw limit ${ssh_port}/tcp comment 'SSH (rate-limited)'"

    # 反向隧道场景:如果是阿里云堡垒,要放行学生反向连接的端口段
    # 这里不开,留给 99_aliyun_bastion_setup 处理

    log_step "配置 UFW 日志级别为 low..."
    run_or_dry "ufw logging low"

    log_step "启用 UFW..."
    # 检查是否已经在 SSH 会话中,提醒一下
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        log_warn "★ 你正在通过 SSH 连接。启用 UFW 时如有问题,可能会断连。"
        log_warn "  当前 SSH 来源 IP: ${SSH_CLIENT%% *}"
        log_warn "  ufw 已经允许 SSH 端口,理论上不会断"
    fi
    run_or_dry "yes | ufw enable"

    log_step "验证 UFW 状态..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        ufw status verbose >&2
    fi

    # ---- 检测 Docker 干扰 ----
    if command -v docker &>/dev/null && systemctl is-active --quiet docker; then
        log_warn "检测到 Docker 在运行"
        log_warn "  Docker 会自己改 iptables,可能绕过 UFW 规则"
        log_warn "  如果用 Docker,建议:"
        log_warn "    a) 容器只 publish 到 127.0.0.1:PORT 而不是 0.0.0.0"
        log_warn "    b) 或者参考: https://docs.docker.com/network/iptables/"
    fi

    log_success "防火墙配置完成"
    return 0
}
