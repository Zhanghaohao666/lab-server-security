#!/usr/bin/env bash
# Module: 01_system_update
# Description: 更新所有系统包到最新版本(含安全补丁)
# Idempotent: yes
# Reboot required: maybe (内核更新时)
# ============================================================================

hard_module() {
    log_step "更新 apt 索引..."
    run_or_dry "apt-get update -qq"

    # 显示有多少升级
    local upgradable
    upgradable=$(apt list --upgradable 2>/dev/null | grep -c upgradable || echo 0)
    if [[ "$upgradable" -gt 1 ]]; then
        log_info "有 $((upgradable - 1)) 个包可升级"
    else
        log_info "已是最新"
    fi

    log_step "升级所有包(含安全补丁)..."
    # -y 自动同意
    # --no-install-recommends 减少不必要的包
    # -o Dpkg::Options 处理被修改的配置文件:保留旧的(避免我们的加固被覆盖)
    run_or_dry "DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
        -o Dpkg::Options::='--force-confdef' \
        -o Dpkg::Options::='--force-confold'"

    log_step "升级系统级别(dist-upgrade,处理依赖变化)..."
    run_or_dry "DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -y \
        -o Dpkg::Options::='--force-confdef' \
        -o Dpkg::Options::='--force-confold'"

    log_step "清理无用包..."
    run_or_dry "apt-get autoremove -y"
    run_or_dry "apt-get autoclean -y"

    # 检查是否需要重启(Debian/Ubuntu 在 /var/run/reboot-required 留标记)
    if [[ -f /var/run/reboot-required ]]; then
        log_warn "系统需要重启以完成内核/库更新"
        log_warn "重启文件: $(cat /var/run/reboot-required 2>/dev/null)"
        if [[ -f /var/run/reboot-required.pkgs ]]; then
            log_warn "涉及包:"
            sed 's/^/  - /' /var/run/reboot-required.pkgs >&2
        fi
        log_warn "建议:全部加固完成后再统一重启"
    fi

    return 0
}
