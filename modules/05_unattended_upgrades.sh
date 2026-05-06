#!/usr/bin/env bash
# Module: 05_unattended_upgrades
# Description: 自动安装安全更新(unattended-upgrades)
# Idempotent: yes
# Reboot required: no
# ============================================================================

hard_module() {
    log_step "安装 unattended-upgrades..."
    ensure_pkgs unattended-upgrades apt-listchanges

    log_step "备份现有配置..."
    backup_file /etc/apt/apt.conf.d/50unattended-upgrades
    backup_file /etc/apt/apt.conf.d/20auto-upgrades

    log_step "启用周期性更新..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Verbose "1";
EOF
    fi

    log_step "调整 unattended-upgrades 策略..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        # 写一个独立的覆盖文件,不直接改主配置(易被升级覆盖)
        cat > /etc/apt/apt.conf.d/51lab-sec-overrides <<'EOF'
// ============================================================================
// lab-server-security :: unattended-upgrades 覆盖配置
// 此文件覆盖 50unattended-upgrades 中的设置
// ============================================================================

// 仅安装安全更新(不动其他包,避免破坏环境)
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};

// 邮件告警(可选,需要配置 mail)
//Unattended-Upgrade::Mail "root";
//Unattended-Upgrade::MailReport "on-change";

// 自动重启(默认 false,内核更新后需要管理员手工重启)
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Automatic-Reboot-WithUsers "false";

// 删除旧的内核
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";

// 设置升级时机(凌晨,影响最小)
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";

// 不升级以下包(添加你不想自动升级的关键服务)
//Unattended-Upgrade::Package-Blacklist {
//    "linux-";
//    "nvidia-";
//};
EOF
    fi

    log_step "启用 unattended-upgrades 服务..."
    run_or_dry "systemctl enable --now unattended-upgrades"

    # 演练一次确认配置正确
    log_step "演练一次(--dry-run,不实际安装)..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        if unattended-upgrade --dry-run -d 2>&1 | tail -10 | grep -qE 'No packages|will be upgraded|Would'; then
            log_success "unattended-upgrades 配置正确"
        else
            log_warn "unattended-upgrades 演练输出异常,查看:"
            log_warn "  sudo unattended-upgrade --dry-run -d"
        fi
    fi

    log_success "自动安全更新已启用"
    log_info ""
    log_info "查看自动更新历史:"
    log_info "  sudo cat /var/log/unattended-upgrades/unattended-upgrades.log"
    log_info ""
    log_info "如果有可用安全更新,会在每天凌晨自动安装。"
    log_info "内核更新需要重启,会在 /var/run/reboot-required 留标记。"

    return 0
}
