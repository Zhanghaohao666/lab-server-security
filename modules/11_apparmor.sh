#!/usr/bin/env bash
# Module: 11_apparmor
# Description: 启用 AppArmor 强制访问控制(MAC)
# Idempotent: yes
# Reboot required: no
# ============================================================================

hard_module() {
    log_step "AppArmor 启用..."

    # AppArmor 在 Ubuntu 默认安装,Debian 可能没有
    ensure_pkgs apparmor apparmor-utils apparmor-profiles apparmor-profiles-extra

    log_step "检查 AppArmor 状态..."
    if [[ "$LAB_SEC_DRY_RUN" == "1" ]]; then
        log_info "[dry-run] 检查 aa-status"
    else
        if ! systemctl is-active --quiet apparmor; then
            log_info "启动 AppArmor 服务..."
            systemctl enable --now apparmor
        fi

        # 检查内核是否启用 AppArmor
        if ! [[ -d /sys/kernel/security/apparmor ]]; then
            log_warn "内核未启用 AppArmor LSM"
            log_warn "请检查 /etc/default/grub 中是否包含 'apparmor=1 security=apparmor'"
            log_warn "如未包含,加上后运行: sudo update-grub && sudo reboot"
            log_warn "本模块继续但不能确保 AppArmor 真正运行"
        fi
    fi

    # ---- 启用所有可用的 profile ----
    log_step "启用所有可用 AppArmor profile..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        # 找所有 disable 状态的 profile,试着 enable
        local enabled=0 failed=0
        for profile in /etc/apparmor.d/*; do
            [[ -f "$profile" ]] || continue
            local pname
            pname=$(basename "$profile")
            # 跳过 abstractions / tunables
            [[ "$pname" =~ ^(abi|tunables|abstractions|local) ]] && continue

            if [[ -L "/etc/apparmor.d/disable/$pname" ]]; then
                log_info "启用 profile: $pname"
                rm -f "/etc/apparmor.d/disable/$pname"
                if apparmor_parser -r "$profile" 2>/dev/null; then
                    enabled=$((enabled + 1))
                else
                    failed=$((failed + 1))
                fi
            fi
        done
        log_info "本次启用 $enabled 个 profile (失败 $failed)"
    fi

    # ---- 把所有 complain 模式的切到 enforce ----
    log_step "切换 profile 到 enforce 模式..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        if command -v aa-enforce &>/dev/null; then
            # aa-status 列出 complain 的,然后逐个 enforce
            aa-status --complaining 2>/dev/null | tail -n +2 | while read -r p; do
                [[ -z "$p" ]] && continue
                log_info "enforce: $p"
                aa-enforce "$p" 2>/dev/null || true
            done
        fi
    fi

    # ---- 状态汇总 ----
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        log_step "AppArmor 状态:"
        if command -v aa-status &>/dev/null; then
            aa-status --verbose 2>&1 | head -10 >&2 || true
            local n_enforce n_complain
            n_enforce=$(aa-status --enforced 2>/dev/null | head -1 | awk '{print $1}')
            n_complain=$(aa-status --complaining 2>/dev/null | head -1 | awk '{print $1}')
            log_info "Enforce 模式: ${n_enforce:-?} 个 profile"
            log_info "Complain 模式: ${n_complain:-?} 个 profile"
        fi
    fi

    log_success "AppArmor 配置完成"
    log_info ""
    log_info "查询 profile 状态:"
    log_info "  sudo aa-status"
    log_info ""
    log_info "查看违规日志:"
    log_info "  sudo journalctl -k | grep -i apparmor"
    log_info "  sudo cat /var/log/syslog | grep audit | grep apparmor"
    log_info ""
    log_info "如果某 profile 误拦合法操作,临时切到 complain 模式:"
    log_info "  sudo aa-complain /etc/apparmor.d/<profile-name>"

    return 0
}
