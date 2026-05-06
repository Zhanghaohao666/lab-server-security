#!/usr/bin/env bash
# Module: 06_sysctl_hardening
# Description: 内核参数加固(网络栈 / ASLR / 共享内存 / dmesg 限制)
# Idempotent: yes
# Reboot required: no (sysctl --system 即时生效)
# ============================================================================

hard_module() {
    log_step "应用内核参数加固..."

    backup_file /etc/sysctl.conf
    backup_dir /etc/sysctl.d

    local conf=/etc/sysctl.d/99-lab-sec.conf

    # 检查是否启用了 IP 转发(Docker 需要)
    local need_ip_forward=0
    if command -v docker &>/dev/null && systemctl is-active --quiet docker 2>/dev/null; then
        need_ip_forward=1
        log_info "检测到 Docker 运行,保留 IP 转发"
    fi

    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > "$conf" <<EOF
# ============================================================================
# lab-server-security :: 内核安全参数
# Generated: $(date)
# 应用: sysctl --system
# 文档: https://www.kernel.org/doc/Documentation/networking/ip-sysctl.txt
# ============================================================================

# ============================================================================
# 网络:防欺骗与扫描
# ============================================================================

# SYN flood 防护
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_syn_retries = 5

# TIME-WAIT 重用(防止端口耗尽)
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15

# 反向路径过滤(防 IP spoofing)
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1

# 不接收 ICMP redirects(防 MITM)
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0

# 不发送 ICMP redirects(本机不当路由器)
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0

# 不接收源路由数据包
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0

# 忽略广播 ping(防 smurf 攻击)
net.ipv4.icmp_echo_ignore_broadcasts = 1

# 忽略恶意 ICMP 错误(防 OS 指纹识别)
net.ipv4.icmp_ignore_bogus_error_responses = 1

# 记录欺骗/源路由/redirect 包(供审计)
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1

# IPv6 路由通告(不接受外部 RA,防恶意网关)
net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0

EOF

        # IP 转发(根据 Docker 检测)
        if [[ "$need_ip_forward" == "1" ]]; then
            cat >> "$conf" <<'EOF'
# IP 转发: Docker 需要,保留启用
net.ipv4.ip_forward = 1
EOF
        else
            cat >> "$conf" <<'EOF'
# IP 转发: 服务器不当路由器,禁用
net.ipv4.ip_forward = 0
net.ipv6.conf.all.forwarding = 0
EOF
        fi

        cat >> "$conf" <<'EOF'

# ============================================================================
# 内核安全
# ============================================================================

# ASLR(地址空间布局随机化)- 防止 ROP 等内存攻击
kernel.randomize_va_space = 2

# 限制 dmesg 给非 root(防止内核地址泄漏)
kernel.dmesg_restrict = 1

# 限制 /proc/kallsyms 给非 root
kernel.kptr_restrict = 2

# 限制 ptrace(只能 trace 自己的子进程)
kernel.yama.ptrace_scope = 1

# 限制 perf_event(防止侧信道攻击)
kernel.perf_event_paranoid = 2

# core dump 包含 setuid 程序(默认开,关闭以减少敏感内存泄漏)
fs.suid_dumpable = 0

# protected hardlinks/symlinks(防止 race condition 攻击 /tmp)
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2

# ============================================================================
# 文件系统 / 内存
# ============================================================================

# 限制内核日志被普通用户读取
kernel.printk = 3 4 1 3

# 限制 unprivileged BPF(去掉学生用户跑 eBPF 的能力,降低攻击面)
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2

# 关闭未使用的协议(减少攻击面)
# 注意:如果用 SCTP/DCCP 请取消下面注释
#net.ipv4.conf.all.disable_xfrm = 1
EOF
    fi

    log_step "应用 sysctl 配置..."
    run_or_dry "sysctl --system 2>&1 | grep -v '^\\* Applying' | tail -20"

    # 验证关键参数生效
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        log_step "验证关键参数:"
        for param in \
            net.ipv4.tcp_syncookies \
            kernel.randomize_va_space \
            kernel.dmesg_restrict \
            kernel.yama.ptrace_scope; do
            local val
            val=$(sysctl -n "$param" 2>/dev/null || echo "?")
            log_info "  $param = $val"
        done
    fi

    log_success "内核参数加固完成"
    return 0
}
