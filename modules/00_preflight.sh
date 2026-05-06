#!/usr/bin/env bash
# Module: 00_preflight
# Description: 前置检查 - 系统兼容性 / 磁盘空间 / 必要工具 / SSH 在用确认
# Idempotent: yes
# Reboot required: no
# ============================================================================

hard_module() {
    log_step "前置检查..."

    # ---- 1. OS 检查(已在 install.sh 做过,这里二次确认)----
    if ! is_debian_family; then
        log_error "本工具仅支持 Debian/Ubuntu 系统"
        return 1
    fi
    log_success "OS: $OS_ID $OS_VERSION"

    # ---- 2. 必要命令检查 ----
    local required_cmds=(apt-get systemctl ss ip awk sed grep)
    local missing=()
    for cmd in "${required_cmds[@]}"; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "缺少必要命令: ${missing[*]}"
        return 1
    fi
    log_success "必要命令完整"

    # ---- 3. 磁盘空间(/var、/root 各至少 500MB)----
    local var_avail root_avail
    var_avail=$(df --output=avail /var | tail -1)
    root_avail=$(df --output=avail /root | tail -1)
    if [[ "$var_avail" -lt 512000 ]]; then
        log_warn "/var 可用空间不足 500MB ($((var_avail/1024)) MB)"
    fi
    if [[ "$root_avail" -lt 512000 ]]; then
        log_warn "/root 可用空间不足 500MB ($((root_avail/1024)) MB)"
    fi

    # ---- 4. 检测当前 SSH 会话(避免误锁 root)----
    local ssh_users
    ssh_users=$(who | awk '{print $1}' | sort -u)
    log_info "当前在线用户: ${ssh_users//$'\n'/, }"

    if echo "$ssh_users" | grep -qx root; then
        log_warn "★ 当前有 root 用户 SSH 会话"
        log_warn "  本工具会关闭 root SSH 登录(在 03_ssh_hardening 模块)"
        log_warn "  请确保你已经创建了能 sudo 的非 root 用户,且测试可以登录"
        if ! confirm "已经准备好非 root 管理员账号了?" "n"; then
            log_error "请先创建非 root 管理员账号:"
            log_error "  sudo adduser admin"
            log_error "  sudo usermod -aG sudo admin"
            log_error "  sudo mkdir -p /home/admin/.ssh"
            log_error "  sudo cp /root/.ssh/authorized_keys /home/admin/.ssh/"
            log_error "  sudo chown -R admin:admin /home/admin/.ssh"
            log_error "  sudo chmod 700 /home/admin/.ssh"
            log_error "  sudo chmod 600 /home/admin/.ssh/authorized_keys"
            log_error "然后在新窗口测试: ssh admin@<本机>"
            log_error "通过后再运行本工具。"
            return 1
        fi
    fi

    # ---- 5. 检查是否有 sudoers 用户 ----
    local sudoers
    sudoers=$(getent group sudo | cut -d: -f4)
    if [[ -z "$sudoers" ]]; then
        log_warn "sudo 组为空。如果关闭 root 登录后将无人能管理本机!"
        if ! confirm "继续?" "n"; then
            return 1
        fi
    else
        log_success "sudo 组成员: $sudoers"
    fi

    # ---- 6. 检查 apt 锁 ----
    if fuser /var/lib/dpkg/lock-frontend &>/dev/null; then
        log_error "apt/dpkg 当前正在被使用,请等其他进程结束后重试"
        log_error "通常的原因: unattended-upgrades / 手动 apt 操作"
        return 1
    fi

    # ---- 7. 网络连通性(影响 apt update)----
    log_step "测试网络连通..."
    if ! timeout 5 bash -c 'cat < /dev/null > /dev/tcp/archive.ubuntu.com/80' 2>/dev/null && \
       ! timeout 5 bash -c 'cat < /dev/null > /dev/tcp/mirrors.aliyun.com/80' 2>/dev/null; then
        log_warn "无法访问标准 apt 源,可能影响包安装"
    fi

    # ---- 8. 信息汇总 ----
    log_info ""
    log_info "=== 主机信息 ==="
    log_info "Hostname  : $(hostname)"
    log_info "Kernel    : $(uname -r)"
    log_info "Uptime    : $(uptime -p 2>/dev/null || echo unknown)"
    log_info "Memory    : $(free -h | awk '/^Mem:/{print $2 " total, " $3 " used"}')"
    log_info "CPU       : $(grep -c ^processor /proc/cpuinfo) cores"
    log_info "Primary IP: $(get_primary_ip || echo unknown)"
    log_info "All IPs   : $(get_all_ipv4 | tr '\n' ' ')"

    return 0
}
