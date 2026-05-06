#!/usr/bin/env bash
# Module: 07_auditd
# Description: auditd 审计 - 监控关键文件改动 / 提权 / 异常行为
# Idempotent: yes
# Reboot required: no
# ============================================================================

hard_module() {
    log_step "安装 auditd..."
    ensure_pkgs auditd audispd-plugins

    backup_file /etc/audit/auditd.conf
    backup_dir /etc/audit/rules.d

    # ---- 1. auditd 主配置 ----
    log_step "调整 auditd 主配置..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        # 仅修改关键参数,不重写整个文件
        sed -i \
            -e 's/^max_log_file = .*/max_log_file = 50/' \
            -e 's/^num_logs = .*/num_logs = 10/' \
            -e 's/^space_left_action = .*/space_left_action = email/' \
            -e 's/^admin_space_left_action = .*/admin_space_left_action = halt/' \
            -e 's/^disk_full_action = .*/disk_full_action = halt/' \
            -e 's/^disk_error_action = .*/disk_error_action = halt/' \
            /etc/audit/auditd.conf
    fi

    # ---- 2. 写自定义规则 ----
    log_step "写入审计规则..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > /etc/audit/rules.d/99-lab-sec.rules <<'EOF'
# ============================================================================
# lab-server-security :: 审计规则
# 应用: augenrules --load
# 查询示例: ausearch -k <key> | aureport -i
# ============================================================================

# 删除所有现有规则
-D

# 缓冲区大小(防止丢日志)
-b 8192

# 失败模式: 1=panic 2=panic and halt | 1 比较保守
-f 1

# ============================================================================
# 用户/账号变更
# ============================================================================
-w /etc/passwd        -p wa -k user_change
-w /etc/shadow        -p wa -k user_change
-w /etc/group         -p wa -k user_change
-w /etc/gshadow       -p wa -k user_change
-w /etc/security/opasswd -p wa -k user_change

# ============================================================================
# sudo / 提权
# ============================================================================
-w /etc/sudoers       -p wa -k sudoers_change
-w /etc/sudoers.d/    -p wa -k sudoers_change
-a always,exit -F arch=b64 -S execve -F euid=0 -F auid>=1000 -F auid!=4294967295 -k sudo_action
-a always,exit -F arch=b32 -S execve -F euid=0 -F auid>=1000 -F auid!=4294967295 -k sudo_action

# ============================================================================
# SSH 配置
# ============================================================================
-w /etc/ssh/sshd_config       -p wa -k sshd_config
-w /etc/ssh/sshd_config.d/    -p wa -k sshd_config
-w /root/.ssh/                -p wa -k ssh_keys
-w /etc/ssh/ssh_host_rsa_key  -p wa -k ssh_host_keys
-w /etc/ssh/ssh_host_ed25519_key -p wa -k ssh_host_keys

# ============================================================================
# 防火墙
# ============================================================================
-w /etc/ufw/        -p wa -k firewall_change
-w /etc/iptables/   -p wa -k firewall_change
-w /etc/crowdsec/   -p wa -k crowdsec_change

# ============================================================================
# 计划任务(攻击者常用持久化点)
# ============================================================================
-w /etc/crontab        -p wa -k cron_change
-w /etc/cron.allow     -p wa -k cron_change
-w /etc/cron.deny      -p wa -k cron_change
-w /etc/cron.d/        -p wa -k cron_change
-w /etc/cron.daily/    -p wa -k cron_change
-w /etc/cron.hourly/   -p wa -k cron_change
-w /etc/cron.monthly/  -p wa -k cron_change
-w /etc/cron.weekly/   -p wa -k cron_change
-w /var/spool/cron/    -p wa -k cron_change

# ============================================================================
# systemd 服务(攻击者持久化点)
# ============================================================================
-w /etc/systemd/system/      -p wa -k systemd_change
-w /usr/lib/systemd/system/  -p wa -k systemd_change

# ============================================================================
# 内核模块加载(rootkit 检测)
# ============================================================================
-a always,exit -F arch=b64 -S init_module,delete_module,finit_module -k kernel_modules
-a always,exit -F arch=b32 -S init_module,delete_module,finit_module -k kernel_modules
-w /etc/modprobe.d/       -p wa -k modprobe_change
-w /etc/modules-load.d/   -p wa -k modprobe_change

# ============================================================================
# 关键库 / 二进制(供应链攻击 / Rootkit)
# ============================================================================
-w /etc/ld.so.preload     -p wa -k ldpreload
-w /etc/ld.so.conf        -p wa -k ldconfig
-w /etc/ld.so.conf.d/     -p wa -k ldconfig

# ============================================================================
# 关键命令使用
# ============================================================================
-w /sbin/insmod            -p x -k module_insertion
-w /sbin/modprobe          -p x -k module_insertion
-w /sbin/rmmod             -p x -k module_insertion
-w /usr/bin/passwd         -p x -k passwd_use
-w /usr/sbin/usermod       -p x -k usermod_use
-w /usr/sbin/groupmod      -p x -k usermod_use
-w /usr/sbin/useradd       -p x -k usermod_use
-w /usr/sbin/userdel       -p x -k usermod_use
-w /usr/sbin/visudo        -p x -k visudo_use
-w /bin/su                 -p x -k su_use

# ============================================================================
# Identity 数据库与登录
# ============================================================================
-w /var/log/lastlog -p wa -k logins
-w /var/log/btmp    -p wa -k logins
-w /var/log/wtmp    -p wa -k logins
-w /var/log/faillog -p wa -k logins

# ============================================================================
# lab-sec 自身配置(防止攻击者篡改我们的反隧道脚本)
# ============================================================================
-w /etc/lab-sec/                       -p wa -k lab_sec_config
-w /usr/local/sbin/lab-tunnel-watchdog.sh -p wa -k lab_sec_watchdog
-w /usr/local/sbin/lab-sec-output-rules.sh -p wa -k lab_sec_firewall

# ============================================================================
# 锁定规则(任何修改 audit 规则的尝试都会失败)
# 这必须是最后一行!
# ============================================================================
# -e 2
# (注释掉因为 -e 2 后无法热重载,改运维不便。生产环境可启用)
EOF
    fi

    # ---- 3. 加载规则 ----
    log_step "加载审计规则..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        if augenrules --load 2>/dev/null; then
            log_success "规则加载成功"
        else
            log_warn "augenrules --load 失败,尝试重启 auditd"
        fi
    fi

    log_step "重启 auditd..."
    # auditd 不能用 systemctl restart,得用专门方式
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        if systemctl is-active --quiet auditd; then
            service auditd restart 2>/dev/null || systemctl reload auditd
        else
            systemctl start auditd
        fi
    fi
    run_or_dry "systemctl enable auditd"

    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        sleep 1
        local rule_count
        rule_count=$(auditctl -l 2>/dev/null | wc -l)
        log_info "已加载 $rule_count 条审计规则"
    fi

    log_success "auditd 配置完成"
    log_info ""
    log_info "查询审计日志:"
    log_info "  sudo ausearch -k sshd_config           # 谁改过 SSH 配置"
    log_info "  sudo ausearch -k user_change           # 用户/密码变化"
    log_info "  sudo aureport -au -i                   # 认证报告"
    log_info "  sudo ausearch -k sudo_action --start today  # 今天的提权操作"

    return 0
}
