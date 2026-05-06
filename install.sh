#!/usr/bin/env bash
# ============================================================================
#  lab-server-security :: install.sh
# ----------------------------------------------------------------------------
#  实验室服务器安全加固工具包 - 一键入口脚本
#
#  快速使用:
#    sudo bash install.sh                           # 默认 standard 等级
#    sudo bash install.sh --level=basic             # 基础等级
#    sudo bash install.sh --level=paranoid          # 偏执等级
#    sudo bash install.sh --modules=01,02,03        # 仅指定模块
#    sudo bash install.sh --exclude=11              # 排除指定模块
#    sudo bash install.sh --dry-run                 # 演练
#    sudo bash install.sh --list-modules            # 列出所有模块
#    sudo bash install.sh --rollback <backup-dir>   # 回滚
#
#  阿里云隧道部署 (v0.2 起只反向转发 SSH):
#    sudo bash install.sh --aliyun-tunnel \
#        --bastion-ip=1.2.3.4 \
#        --tunnel-user=tunnel \
#        --ssh-port=22001
#
#  GitHub: https://github.com/<your-username>/lab-server-security
#  License: MIT
# ============================================================================

set -euo pipefail

VERSION="0.2.0"
SCRIPT_NAME="$(basename "$0")"

# ============================================================================
#  路径解析
# ============================================================================

# 脚本所在目录(支持远程 curl|bash 场景)
if [[ -z "${BASH_SOURCE[0]:-}" ]] || [[ "${BASH_SOURCE[0]}" == "bash" ]]; then
    # 通过 stdin 运行(curl|bash):需要先克隆仓库
    SCRIPT_DIR=""
else
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# 如果是 curl|bash 模式,提示用户使用 git clone
if [[ -z "$SCRIPT_DIR" ]] || [[ ! -d "$SCRIPT_DIR/modules" ]]; then
    cat >&2 <<'EOF'
错误:本脚本需要完整的项目目录结构(modules/、lib/、configs/)。

请改用以下方式安装:

    # 方法 1:克隆仓库后运行
    git clone https://github.com/<your-username>/lab-server-security.git
    cd lab-server-security
    sudo bash install.sh

    # 方法 2:下载 tarball 解压后运行
    curl -fsSL https://github.com/<your-username>/lab-server-security/archive/refs/heads/main.tar.gz | tar -xz
    cd lab-server-security-main
    sudo bash install.sh

EOF
    exit 1
fi

export LAB_SEC_ROOT="$SCRIPT_DIR"

# 加载公共库
# shellcheck source=lib/common.sh
source "${LAB_SEC_ROOT}/lib/common.sh"

# ============================================================================
#  参数默认值
# ============================================================================

LEVEL="standard"
INCLUDE_MODULES=""
EXCLUDE_MODULES=""
ASSUME_YES=0
LIST_ONLY=0
ROLLBACK_DIR=""
ACTION_ALIYUN_TUNNEL=0
ACTION_ALIYUN_BASTION=0

# Aliyun 隧道相关
ALIYUN_BASTION_IP=""
ALIYUN_TUNNEL_USER="tunnel"
ALIYUN_SSH_PORT=""
# 以下两个参数自 v0.2 弃用(仅保留解析以免旧命令行报错),模块会忽略它们
ALIYUN_JUPYTER_PORT=""
ALIYUN_TENSORBOARD_PORT=""

# ============================================================================
#  参数解析
# ============================================================================

usage() {
    cat <<EOF
${C_BOLD}lab-server-security${C_RESET} v${VERSION}
实验室服务器安全加固工具包

${C_BOLD}用法:${C_RESET}
    sudo bash install.sh [选项]

${C_BOLD}主要选项:${C_RESET}
    --level=LEVEL         安全等级:basic | standard | paranoid (默认 standard)
    --modules=LIST        仅运行指定模块(逗号分隔编号,如 01,02,03)
    --exclude=LIST        排除指定模块
    --dry-run             演练,不实际修改系统
    --yes, -y             自动确认所有提示
    --verbose, -v         详细输出
    --list-modules        列出所有可用模块
    --rollback=DIR        从备份目录回滚
    --version             显示版本
    --help, -h            显示本帮助

${C_BOLD}阿里云隧道部署(仅当 --aliyun-tunnel 时):${C_RESET}
    --aliyun-tunnel               部署阿里云反向隧道客户端(在实验室服务器上)
    --aliyun-bastion              加固阿里云堡垒(在阿里云 ECS 上)
    --bastion-ip=IP               阿里云堡垒公网 IP
    --tunnel-user=USER            阿里云上的 tunnel 用户名(默认 tunnel)
    --ssh-port=PORT               反向 SSH 端口(如 22001) - v0.2 唯一转发的端口

    Jupyter/TensorBoard 请从客户端用 LocalForward 按需转发:
      ssh -L 8888:localhost:8888 -p <ssh-port> <你的用户>@<bastion>

${C_BOLD}安全等级说明:${C_RESET}
    basic       仅核心:更新 + UFW + SSH + CrowdSec + 自动更新 + sysctl
                适合个人或单机测试

    standard    包含 basic + 审计 + 密码策略 + 用户限制 + 反隧道 + AppArmor
                ${C_GREEN}推荐用于实验室服务器${C_RESET}

    paranoid    standard + 更严格的限制(移除非管理员 sudo / 更低的 ulimit)
                高敏数据 / 等保要求

${C_BOLD}示例:${C_RESET}
    # 默认加固
    sudo bash install.sh

    # 仅运行 SSH 加固和防火墙
    sudo bash install.sh --modules=02,03

    # 演练所有 standard 等级的修改
    sudo bash install.sh --dry-run

    # 加固完成后部署阿里云隧道
    sudo bash install.sh --aliyun-tunnel \\
        --bastion-ip=1.2.3.4 --ssh-port=22001

    # 在阿里云 ECS 上加固堡垒
    sudo bash install.sh --aliyun-bastion

文档: ${LAB_SEC_ROOT}/README.md
日志: /var/log/lab-sec/
EOF
}

# 解析参数
while [[ $# -gt 0 ]]; do
    case "$1" in
        --level=*)              LEVEL="${1#*=}" ;;
        --level)                shift; LEVEL="$1" ;;
        --modules=*)            INCLUDE_MODULES="${1#*=}" ;;
        --modules)              shift; INCLUDE_MODULES="$1" ;;
        --exclude=*|--exclude-modules=*) EXCLUDE_MODULES="${1#*=}" ;;
        --exclude|--exclude-modules) shift; EXCLUDE_MODULES="$1" ;;
        --dry-run)              LAB_SEC_DRY_RUN=1 ;;
        -y|--yes)               ASSUME_YES=1 ;;
        -v|--verbose)           LAB_SEC_VERBOSE=1 ;;
        --list-modules)         LIST_ONLY=1 ;;
        --rollback=*)           ROLLBACK_DIR="${1#*=}" ;;
        --rollback)             shift; ROLLBACK_DIR="$1" ;;
        --aliyun-tunnel)        ACTION_ALIYUN_TUNNEL=1 ;;
        --aliyun-bastion)       ACTION_ALIYUN_BASTION=1 ;;
        --bastion-ip=*)         ALIYUN_BASTION_IP="${1#*=}" ;;
        --bastion-ip)           shift; ALIYUN_BASTION_IP="$1" ;;
        --tunnel-user=*)        ALIYUN_TUNNEL_USER="${1#*=}" ;;
        --tunnel-user)          shift; ALIYUN_TUNNEL_USER="$1" ;;
        --ssh-port=*)           ALIYUN_SSH_PORT="${1#*=}" ;;
        --ssh-port)             shift; ALIYUN_SSH_PORT="$1" ;;
        --jupyter-port=*)       ALIYUN_JUPYTER_PORT="${1#*=}" ;;
        --jupyter-port)         shift; ALIYUN_JUPYTER_PORT="$1" ;;
        --tensorboard-port=*)   ALIYUN_TENSORBOARD_PORT="${1#*=}" ;;
        --tensorboard-port)     shift; ALIYUN_TENSORBOARD_PORT="$1" ;;
        --strip-sudo)           export LAB_SEC_STRIP_SUDO=1 ;;
        --version)              echo "lab-server-security v${VERSION}"; exit 0 ;;
        -h|--help)              usage; exit 0 ;;
        *)                      log_error "未知参数: $1"; usage; exit 2 ;;
    esac
    shift
done

export LAB_SEC_DRY_RUN LAB_SEC_VERBOSE
export LAB_SEC_ASSUME_YES="$ASSUME_YES"

# 导出 aliyun 相关变量供模块使用
export ALIYUN_BASTION_IP ALIYUN_TUNNEL_USER
export ALIYUN_SSH_PORT ALIYUN_JUPYTER_PORT ALIYUN_TENSORBOARD_PORT

# ============================================================================
#  模块发现与等级映射
# ============================================================================

# 列出 modules/ 下所有 NN_*.sh
discover_modules() {
    find "${LAB_SEC_ROOT}/modules" -maxdepth 1 -type f -name '[0-9][0-9]_*.sh' \
        | sort | while read -r f; do
            echo "$(basename "$f")"
        done
}

# 等级到模块编号范围的映射
# 注: 12 (aliyun_tunnel_client) 和 99 (aliyun_bastion_setup) 不在自动等级中,
#     必须通过 --aliyun-tunnel / --aliyun-bastion 显式触发
#
# 注: 纯函数,只输出模块编号 —— 不要在这里做 export,
# 否则 $(level_modules ...) 子 shell export 不会传到父 shell (v0.1 bug)
level_modules() {
    local lvl="$1"
    case "$lvl" in
        basic)     echo "00 01 02 03 04 05 06" ;;
        standard)  echo "00 01 02 03 04 05 06 07 08 09 10 11" ;;
        paranoid)  echo "00 01 02 03 04 05 06 07 08 09 10 11" ;;
        *)         log_error "未知等级: $lvl"; exit 2 ;;
    esac
}

# paranoid 开关 —— 这些 export 必须在父 shell 执行不能在 subshell
apply_level_side_effects() {
    local lvl="$1"
    if [[ "$lvl" == "paranoid" ]]; then
        export LAB_SEC_STRIP_SUDO=1
        : "${LIMIT_NPROC:=512}"
        export LIMIT_NPROC
        log_info "paranoid 模式: LAB_SEC_STRIP_SUDO=1, LIMIT_NPROC=${LIMIT_NPROC}"
    fi
}

# 列出可用模块详情
list_modules() {
    log_header "可用模块列表"
    discover_modules | while read -r mod; do
        local mod_path="${LAB_SEC_ROOT}/modules/${mod}"
        local desc
        desc=$(grep -m1 '^# Description:' "$mod_path" 2>/dev/null | sed 's/^# Description:[[:space:]]*//')
        printf "  %-40s %s\n" "$mod" "${desc:-(未提供描述)}"
    done
    echo
    echo "等级 → 模块映射:"
    for lvl in basic standard paranoid; do
        printf "  %-12s -> %s\n" "$lvl" "$(level_modules "$lvl")"
    done
}

# ============================================================================
#  回滚
# ============================================================================

do_rollback() {
    local dir="$1"
    if [[ ! -d "$dir" ]]; then
        log_error "回滚目录不存在: $dir"
        exit 2
    fi
    if [[ ! -f "$dir/MANIFEST" ]]; then
        log_error "缺少 MANIFEST,可能不是 lab-sec 备份: $dir"
        exit 2
    fi

    log_header "从 $dir 回滚"
    log_warn "这将覆盖以下文件,请确认:"
    grep -v '^#' "$dir/MANIFEST" | grep -v '^$' | head -20
    echo "  ..."
    if ! confirm "继续回滚?" "n"; then
        log_info "用户取消"
        exit 0
    fi

    # 还原所有备份过的文件
    grep -v '^#' "$dir/MANIFEST" | grep -v '^$' | while read -r path; do
        if [[ -e "${dir}${path}" ]]; then
            cp -a "${dir}${path}" "$path"
            log_info "还原: $path"
        fi
    done

    # 重启关键服务 (按部署实际存在的服务逐一尝试)
    log_info "重启关键服务..."
    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || log_warn "sshd 重启失败"
    for svc in ufw crowdsec crowdsec-firewall-bouncer fail2ban auditd; do
        if systemctl list-unit-files "${svc}.service" &>/dev/null; then
            systemctl restart "$svc" 2>/dev/null || true
        fi
    done

    log_success "回滚完成。建议立即在新会话测试 SSH 登录。"
}

# ============================================================================
#  执行单个模块
# ============================================================================

run_module() {
    local mod_file="$1"
    local mod_name
    mod_name=$(basename "$mod_file" .sh)

    log_header "模块: $mod_name"

    # shellcheck disable=SC1090
    if ! source "$mod_file"; then
        log_error "无法加载模块: $mod_file"
        return 1
    fi

    # 模块必须定义 hard_module 函数
    if ! declare -F hard_module &>/dev/null; then
        log_error "模块 $mod_name 缺少 hard_module 函数"
        return 1
    fi

    # 执行
    if hard_module; then
        log_success "$mod_name 完成"
    else
        log_error "$mod_name 失败"
        return 1
    fi

    # 取消定义,避免污染下一个模块
    unset -f hard_module verify_module rollback_module 2>/dev/null || true
}

# ============================================================================
#  主流程
# ============================================================================

main() {
    print_banner

    # 处理 --rollback (不需要其他初始化)
    if [[ -n "$ROLLBACK_DIR" ]]; then
        require_root
        do_rollback "$ROLLBACK_DIR"
        exit 0
    fi

    # 处理 --list-modules (不需要 root)
    if [[ "$LIST_ONLY" == "1" ]]; then
        list_modules
        exit 0
    fi

    require_root
    init_logging
    require_supported_os
    acquire_lock
    trap 'release_lock' EXIT

    log_info "lab-server-security v${VERSION}"
    log_info "运行参数: level=$LEVEL dry-run=$LAB_SEC_DRY_RUN"
    log_info "主机: $(hostname) | OS: $OS_ID $OS_VERSION ($OS_CODENAME)"
    log_info "主 IP: $(get_primary_ip || echo unknown)"

    # ============= 处理特殊动作 =============

    # --aliyun-bastion: 仅在阿里云堡垒上跑
    if [[ "$ACTION_ALIYUN_BASTION" == "1" ]]; then
        init_backup_dir
        local mod="${LAB_SEC_ROOT}/modules/99_aliyun_bastion_setup.sh"
        if [[ ! -f "$mod" ]]; then
            log_error "模块不存在: $mod"
            exit 1
        fi
        run_module "$mod"
        log_header "完成"
        log_success "阿里云堡垒加固完成"
        log_info "备份目录: ${LAB_SEC_BACKUP_DIR}"
        exit 0
    fi

    # --aliyun-tunnel: 仅部署隧道客户端
    if [[ "$ACTION_ALIYUN_TUNNEL" == "1" ]]; then
        if [[ -z "$ALIYUN_BASTION_IP" ]]; then
            log_error "--aliyun-tunnel 需要 --bastion-ip=<阿里云IP>"
            exit 2
        fi
        if [[ -z "$ALIYUN_SSH_PORT" ]]; then
            log_error "--aliyun-tunnel 需要 --ssh-port=<分配的端口>"
            exit 2
        fi
        init_backup_dir
        local mod="${LAB_SEC_ROOT}/modules/12_aliyun_tunnel_client.sh"
        if [[ ! -f "$mod" ]]; then
            log_error "模块不存在: $mod"
            exit 1
        fi
        run_module "$mod"
        log_header "完成"
        log_success "阿里云隧道客户端部署完成"
        log_info "备份目录: ${LAB_SEC_BACKUP_DIR}"
        exit 0
    fi

    # ============= 标准加固流程 =============

    # 计算要运行的模块
    local all_mods enabled_mods
    all_mods=$(discover_modules)

    # 收集启用的模块编号
    if [[ -n "$INCLUDE_MODULES" ]]; then
        # 显式指定
        enabled_mods="$INCLUDE_MODULES"
    else
        # 由 level 决定 (先 apply 副作用, 再取纯输出)
        apply_level_side_effects "$LEVEL"
        enabled_mods=$(level_modules "$LEVEL")
    fi

    # 转成可匹配的形式(空格分隔的编号)
    enabled_mods="$(echo "$enabled_mods" | tr ',' ' ')"
    log_info "启用的模块: $enabled_mods"

    # 排除清单
    if [[ -n "$EXCLUDE_MODULES" ]]; then
        log_info "排除的模块: $EXCLUDE_MODULES"
    fi

    # 备份目录
    init_backup_dir

    # 用户最终确认
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        log_warn "即将对系统进行加固修改。备份位置: ${LAB_SEC_BACKUP_DIR}"
        log_warn "如果出现问题,可执行: bash $0 --rollback ${LAB_SEC_BACKUP_DIR}"
        if ! confirm "确认开始加固?" "n"; then
            log_info "用户取消"
            exit 0
        fi
    fi

    # 依次运行模块
    local failed=0
    while IFS= read -r mod; do
        local mod_num="${mod%%_*}"
        # 检查是否在启用列表
        if [[ ! " $enabled_mods " =~ \ ${mod_num}\  ]]; then
            log_debug "跳过(未启用): $mod"
            continue
        fi
        # 检查是否在排除列表
        if [[ -n "$EXCLUDE_MODULES" ]] && [[ ",${EXCLUDE_MODULES}," =~ ,${mod_num}, ]]; then
            log_warn "跳过(被排除): $mod"
            continue
        fi
        if ! run_module "${LAB_SEC_ROOT}/modules/${mod}"; then
            failed=$((failed + 1))
            if ! confirm "模块 $mod 失败,继续运行其他模块?" "y"; then
                break
            fi
        fi
    done <<< "$all_mods"

    # ============= 结束总结 =============
    log_header "加固完成"

    if [[ "$failed" -gt 0 ]]; then
        log_warn "有 $failed 个模块失败,请查看日志: ${LAB_SEC_LOG_FILE}"
    else
        log_success "所有模块成功"
    fi

    log_info "备份目录: ${LAB_SEC_BACKUP_DIR}"
    log_info "日志文件: ${LAB_SEC_LOG_FILE}"
    log_info ""
    log_info "建议下一步:"
    log_info "  1) 在新窗口测试 SSH 登录 (不要关闭当前会话,万一锁死还能补救)"
    log_info "  2) 检查防火墙    : sudo ufw status verbose"
    log_info "  3) 检查 CrowdSec   : sudo cscli metrics && sudo cscli decisions list"
    log_info "  4) 检查 SSH 服务   : sudo systemctl status ssh"
    log_info "  5) 安全体检      : sudo bash ${LAB_SEC_ROOT}/scripts/security_check.sh"
    log_info ""
    log_info "如果发现问题需要回滚:"
    log_info "  sudo bash $0 --rollback ${LAB_SEC_BACKUP_DIR}"
}

main "$@"
