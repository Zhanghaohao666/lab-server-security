#!/usr/bin/env bash
# ============================================================================
#  lib/common.sh - 共用函数库
# ----------------------------------------------------------------------------
#  本文件被 install.sh 和所有 modules/*.sh 引用
#  提供:日志/备份/服务管理/幂等性/确认/锁/dry-run 等通用功能
#  使用: source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
# ============================================================================

# ============================================================================
#  全局变量(可被 install.sh 覆盖)
# ============================================================================

# 项目根目录(由调用方设置)
: "${LAB_SEC_ROOT:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
export LAB_SEC_ROOT

# 日志目录与文件
: "${LAB_SEC_LOG_DIR:=/var/log/lab-sec}"
: "${LAB_SEC_LOG_FILE:=${LAB_SEC_LOG_DIR}/install_$(date +%Y%m%d_%H%M%S).log}"
export LAB_SEC_LOG_DIR LAB_SEC_LOG_FILE

# 备份目录(每次安装一个独立目录,方便回滚)
: "${LAB_SEC_BACKUP_DIR:=/root/lab-sec-backup_$(date +%Y%m%d_%H%M%S)}"
export LAB_SEC_BACKUP_DIR

# Dry-run 模式(不实际改变系统)
: "${LAB_SEC_DRY_RUN:=0}"
export LAB_SEC_DRY_RUN

# 详细模式
: "${LAB_SEC_VERBOSE:=0}"
export LAB_SEC_VERBOSE

# 锁文件(防止并发运行)
: "${LAB_SEC_LOCK_FILE:=/var/run/lab-sec.lock}"
export LAB_SEC_LOCK_FILE

# 颜色支持(只在 TTY 下启用)
if [[ -t 1 ]] && [[ "${TERM:-}" != "dumb" ]]; then
    C_RED=$'\033[0;31m'
    C_GREEN=$'\033[0;32m'
    C_YELLOW=$'\033[0;33m'
    C_BLUE=$'\033[0;34m'
    C_CYAN=$'\033[0;36m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_RESET=$'\033[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
    C_BOLD='' C_DIM='' C_RESET=''
fi

# ============================================================================
#  日志
# ============================================================================

# 写日志(同时输出到 stderr 和日志文件)
_log() {
    local level="$1"; shift
    local color="$1"; shift
    local msg="$*"
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    printf '%s%s [%s]%s %s\n' "$color" "$ts" "$level" "$C_RESET" "$msg" >&2
    if [[ -n "${LAB_SEC_LOG_FILE:-}" ]] && [[ -w "$(dirname "${LAB_SEC_LOG_FILE}")" ]]; then
        printf '%s [%s] %s\n' "$ts" "$level" "$msg" >> "${LAB_SEC_LOG_FILE}"
    fi
}

log_info()    { _log "INFO " "$C_BLUE"   "$*"; }
log_warn()    { _log "WARN " "$C_YELLOW" "$*"; }
log_error()   { _log "ERROR" "$C_RED"    "$*"; }
log_success() { _log "OK   " "$C_GREEN"  "$*"; }
log_step()    { _log "STEP " "$C_CYAN"   "$*"; }

log_debug() {
    [[ "${LAB_SEC_VERBOSE:-0}" == "1" ]] || return 0
    _log "DEBUG" "$C_DIM" "$*"
}

# 标题(章节分隔)
log_header() {
    local msg="$*"
    local sep
    sep=$(printf '%.0s=' {1..70})
    printf '\n%s%s%s\n' "$C_BOLD" "$sep" "$C_RESET" >&2
    printf '%s  %s%s\n' "$C_BOLD" "$msg" "$C_RESET" >&2
    printf '%s%s%s\n\n' "$C_BOLD" "$sep" "$C_RESET" >&2
    if [[ -n "${LAB_SEC_LOG_FILE:-}" ]] && [[ -w "$(dirname "${LAB_SEC_LOG_FILE}")" ]]; then
        printf '\n=== %s ===\n\n' "$msg" >> "${LAB_SEC_LOG_FILE}"
    fi
}

# 初始化日志目录
init_logging() {
    mkdir -p "${LAB_SEC_LOG_DIR}"
    chmod 750 "${LAB_SEC_LOG_DIR}"
    : > "${LAB_SEC_LOG_FILE}"
    chmod 640 "${LAB_SEC_LOG_FILE}"
    log_debug "logging to ${LAB_SEC_LOG_FILE}"
}

# ============================================================================
#  环境检查
# ============================================================================

require_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "本脚本必须以 root 身份运行,请使用 sudo"
        exit 1
    fi
}

# 检测操作系统,导出 OS_ID, OS_VERSION, OS_CODENAME
detect_os() {
    if [[ ! -f /etc/os-release ]]; then
        log_error "/etc/os-release 不存在,无法识别系统"
        return 1
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    export OS_ID="${ID:-unknown}"
    export OS_VERSION="${VERSION_ID:-unknown}"
    export OS_CODENAME="${VERSION_CODENAME:-unknown}"
    export OS_LIKE="${ID_LIKE:-}"
    log_debug "OS: $OS_ID $OS_VERSION ($OS_CODENAME)"
}

# 检查是否为支持的发行版
is_debian_family() {
    [[ "${OS_ID:-}" =~ ^(debian|ubuntu)$ ]] || [[ "${OS_LIKE:-}" =~ debian ]]
}

is_rhel_family() {
    [[ "${OS_ID:-}" =~ ^(rhel|centos|rocky|almalinux|fedora)$ ]] || [[ "${OS_LIKE:-}" =~ rhel ]]
}

# 要求支持的发行版
require_supported_os() {
    detect_os
    if is_debian_family; then
        log_debug "Debian/Ubuntu 系统:支持"
        return 0
    fi
    log_error "暂不支持的系统: $OS_ID $OS_VERSION"
    log_error "目前只支持 Debian 系(Debian/Ubuntu)。RHEL 系将在 v2 添加。"
    exit 1
}

# ============================================================================
#  锁(防止并发执行)
# ============================================================================

acquire_lock() {
    exec 200>"${LAB_SEC_LOCK_FILE}"
    if ! flock -n 200; then
        log_error "另一个 lab-sec 实例正在运行(锁文件: ${LAB_SEC_LOCK_FILE})"
        log_error "如果上次异常中断,可以执行: rm -f ${LAB_SEC_LOCK_FILE}"
        exit 1
    fi
    echo $$ >&200
}

release_lock() {
    flock -u 200 2>/dev/null || true
}

# ============================================================================
#  备份
# ============================================================================

# 初始化备份目录
init_backup_dir() {
    mkdir -p "${LAB_SEC_BACKUP_DIR}"
    chmod 700 "${LAB_SEC_BACKUP_DIR}"
    log_info "备份目录: ${LAB_SEC_BACKUP_DIR}"
    # 写一个清单方便回滚
    {
        echo "# lab-sec backup manifest"
        echo "# Created: $(date)"
        echo "# Hostname: $(hostname)"
        echo "# OS: ${OS_ID:-?} ${OS_VERSION:-?}"
        echo ""
    } > "${LAB_SEC_BACKUP_DIR}/MANIFEST"
}

# 备份单个文件到 BACKUP_DIR(保持原路径结构)
# 用法: backup_file /etc/ssh/sshd_config
backup_file() {
    local src="$1"
    [[ -e "$src" ]] || { log_debug "backup_file: $src 不存在,跳过"; return 0; }

    local dest="${LAB_SEC_BACKUP_DIR}${src}"
    mkdir -p "$(dirname "$dest")"
    cp -a "$src" "$dest"
    echo "$src" >> "${LAB_SEC_BACKUP_DIR}/MANIFEST"
    log_debug "backed up: $src -> $dest"
}

# 备份目录(递归)
backup_dir() {
    local src="$1"
    [[ -d "$src" ]] || { log_debug "backup_dir: $src 不存在,跳过"; return 0; }
    local dest="${LAB_SEC_BACKUP_DIR}${src}"
    mkdir -p "$(dirname "$dest")"
    cp -a "$src" "$dest"
    echo "$src/" >> "${LAB_SEC_BACKUP_DIR}/MANIFEST"
    log_debug "backed up dir: $src -> $dest"
}

# 从备份还原(危险操作,仅在 rollback 时调用)
restore_file() {
    local target="$1"
    local src="${LAB_SEC_BACKUP_DIR}${target}"
    if [[ ! -e "$src" ]]; then
        log_warn "备份不存在: $src"
        return 1
    fi
    cp -a "$src" "$target"
    log_info "已还原: $target"
}

# ============================================================================
#  幂等性辅助函数
# ============================================================================

# 检查文件是否包含某行(精确)
file_contains_line() {
    local file="$1" line="$2"
    [[ -f "$file" ]] || return 1
    grep -qxF "$line" "$file"
}

# 如果文件不包含某行,追加
add_line_if_missing() {
    local file="$1" line="$2"
    if [[ ! -f "$file" ]]; then
        run_or_dry "touch '$file'"
    fi
    if ! file_contains_line "$file" "$line"; then
        run_or_dry "echo '$line' >> '$file'"
        log_debug "appended to $file: $line"
    else
        log_debug "already in $file: $line"
    fi
}

# 替换或追加 KEY=VALUE 风格的配置(等号分隔)
# 用法: replace_or_append /etc/file KEY VALUE
replace_or_append() {
    local file="$1" key="$2" value="$3"
    if [[ ! -f "$file" ]]; then
        run_or_dry "touch '$file'"
    fi
    # 用 grep 检查行是否存在
    if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$file" 2>/dev/null; then
        run_or_dry "sed -i 's|^[[:space:]]*${key}[[:space:]]*=.*|${key}=${value}|' '$file'"
    else
        run_or_dry "echo '${key}=${value}' >> '$file'"
    fi
}

# 替换或追加 sshd_config 风格的配置(空格分隔,如 PermitRootLogin no)
replace_or_append_sshd() {
    local file="$1" key="$2" value="$3"
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]" "$file" 2>/dev/null; then
        run_or_dry "sed -i 's|^[[:space:]]*#*[[:space:]]*${key}[[:space:]].*|${key} ${value}|' '$file'"
    else
        run_or_dry "echo '${key} ${value}' >> '$file'"
    fi
}

# ============================================================================
#  服务/包管理
# ============================================================================

# 安装单个包(idempotent)
ensure_pkg() {
    local pkg="$1"
    if dpkg -s "$pkg" &>/dev/null; then
        log_debug "已安装: $pkg"
        return 0
    fi
    log_info "安装: $pkg"
    run_or_dry "DEBIAN_FRONTEND=noninteractive apt-get install -y $pkg"
}

# 安装多个包
ensure_pkgs() {
    local pkgs=("$@")
    local need_install=()
    for p in "${pkgs[@]}"; do
        if ! dpkg -s "$p" &>/dev/null; then
            need_install+=("$p")
        fi
    done
    if [[ ${#need_install[@]} -eq 0 ]]; then
        log_debug "所有包已安装: ${pkgs[*]}"
        return 0
    fi
    log_info "安装: ${need_install[*]}"
    run_or_dry "DEBIAN_FRONTEND=noninteractive apt-get install -y ${need_install[*]}"
}

# 启用并启动服务
enable_service() {
    local svc="$1"
    log_info "启用服务: $svc"
    run_or_dry "systemctl enable --now $svc"
}

restart_service() {
    local svc="$1"
    log_info "重启服务: $svc"
    run_or_dry "systemctl restart $svc"
}

# ============================================================================
#  CrowdSec 通用安装器
# ----------------------------------------------------------------------------
#  被 modules/04_crowdsec.sh 和 modules/99_aliyun_bastion_setup.sh 共用
#  作用:
#    1) 幂等地添加 CrowdSec 官方 apt 仓库
#    2) 安装 crowdsec 主程序 + iptables firewall-bouncer
#    3) 启用并启动服务
#    4) 打印状态和常用运维命令
# ============================================================================

# 添加 CrowdSec 官方 apt 仓库(幂等)
ensure_crowdsec_repo() {
    local list_file=/etc/apt/sources.list.d/crowdsec_crowdsec.list
    if [[ -f "$list_file" ]]; then
        log_debug "CrowdSec apt 仓库已配置"
        return 0
    fi
    log_step "添加 CrowdSec 官方 apt 仓库..."
    ensure_pkgs curl gnupg ca-certificates debian-archive-keyring
    run_or_dry "curl -fsSL https://packagecloud.io/install/repositories/crowdsec/crowdsec/script.deb.sh -o /tmp/crowdsec-repo.sh"
    run_or_dry "bash /tmp/crowdsec-repo.sh"
    run_or_dry "rm -f /tmp/crowdsec-repo.sh"
}

# 安装 CrowdSec + iptables firewall bouncer(幂等)
# 用法: install_crowdsec_and_bouncer [--no-enroll]
install_crowdsec_and_bouncer() {
    local do_enroll=1
    for arg in "$@"; do
        [[ "$arg" == "--no-enroll" ]] && do_enroll=0
    done

    ensure_crowdsec_repo
    ensure_pkgs crowdsec crowdsec-firewall-bouncer-iptables

    # 启动 crowdsec
    if ! systemctl is-active --quiet crowdsec 2>/dev/null; then
        run_or_dry "systemctl enable --now crowdsec"
    else
        log_debug "crowdsec 已在运行"
    fi

    # 启动 firewall-bouncer
    if ! systemctl is-active --quiet crowdsec-firewall-bouncer 2>/dev/null; then
        run_or_dry "systemctl enable --now crowdsec-firewall-bouncer"
    else
        log_debug "crowdsec-firewall-bouncer 已在运行"
    fi

    # 确保 iptables-nft 风格可用(避免 Docker 共存时 legacy/nft 打架)
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        sleep 2
        # 拉最新的 hub 内容(集合 + 场景) —— 确保 ssh-bruteforce 场景在位
        cscli hub update >/dev/null 2>&1 || true
        cscli collections install crowdsecurity/linux >/dev/null 2>&1 || true
        cscli collections install crowdsecurity/sshd  >/dev/null 2>&1 || true
        run_or_dry "systemctl reload crowdsec 2>/dev/null || systemctl restart crowdsec"
    fi

    # 可选: enroll 到 CrowdSec Central API (免费)
    # 没有 console token 时也会加入社区黑名单(CAPI),这是 crowdsec 默认行为
    if [[ "$do_enroll" == "1" ]] && [[ -n "${CROWDSEC_ENROLL_KEY:-}" ]]; then
        log_info "CrowdSec console enroll..."
        run_or_dry "cscli console enroll -e context '${CROWDSEC_ENROLL_KEY}' 2>/dev/null || true"
    fi

    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        log_info ""
        log_info "CrowdSec 状态:"
        cscli metrics 2>/dev/null | head -30 >&2 || true
        log_info ""
        log_info "已启用的场景(scenarios):"
        cscli scenarios list -o raw 2>/dev/null | head -20 >&2 || true
    fi

    log_success "CrowdSec + firewall-bouncer 安装完成"
    log_info ""
    log_info "常用命令:"
    log_info "  查看被封 IP   : sudo cscli decisions list"
    log_info "  手动封 IP     : sudo cscli decisions add --ip <IP> --duration 24h"
    log_info "  手动解封      : sudo cscli decisions delete --ip <IP>"
    log_info "  白名单某 IP   : sudo cscli decisions add --ip <IP> --type whitelist"
    log_info "  查看告警      : sudo cscli alerts list"
    log_info "  查看实时度量  : sudo cscli metrics"
}

# ============================================================================
#  Dry-run 网关
# ============================================================================

# 在 dry-run 模式下只打印不执行;否则正常执行
run_or_dry() {
    if [[ "${LAB_SEC_DRY_RUN:-0}" == "1" ]]; then
        printf '%s[DRY-RUN]%s would run: %s\n' "$C_DIM" "$C_RESET" "$*" >&2
        return 0
    fi
    eval "$@"
}

# ============================================================================
#  确认提示
# ============================================================================

# 用户输入 yes/no 确认。默认 = $2 (y 或 n)
confirm() {
    local prompt="$1"
    local default="${2:-n}"
    local hint="[y/N]"
    [[ "$default" == "y" ]] && hint="[Y/n]"

    if [[ "${LAB_SEC_ASSUME_YES:-0}" == "1" ]]; then
        log_debug "auto-yes: $prompt"
        return 0
    fi

    local reply
    read -r -p "$(printf '%s%s%s %s ' "$C_YELLOW" "$prompt" "$C_RESET" "$hint")" reply
    reply="${reply:-$default}"
    [[ "$reply" =~ ^[Yy]$ ]]
}

# ============================================================================
#  网络/IP 工具
# ============================================================================

# 获取本机第一个外网 IP(用于显示)
get_primary_ip() {
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}'
}

# 获取本机所有 IPv4 地址
get_all_ipv4() {
    ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1
}

# 检查端口是否被监听
port_is_listening() {
    local port="$1"
    ss -tlnp 2>/dev/null | awk '{print $4}' | grep -qE ":${port}$"
}

# ============================================================================
#  错误处理
# ============================================================================

# Trap 错误并清理
on_error() {
    local exit_code=$?
    local line_no=$1
    log_error "脚本在第 $line_no 行失败,退出码 $exit_code"
    log_error "查看日志: ${LAB_SEC_LOG_FILE}"
    log_error "如需回滚: bash $0 --rollback ${LAB_SEC_BACKUP_DIR}"
    release_lock
    exit "$exit_code"
}

# 调用方在文件开头加: trap 'on_error $LINENO' ERR

# ============================================================================
#  Banner
# ============================================================================

print_banner() {
    cat >&2 <<EOF
${C_CYAN}${C_BOLD}
   _         _      _____           ____            
  | |    __ _| |__  |  ___|__   ___ / ___| ___  ___  
  | |   / _\` | '_ \\ | |_ / _ \\ / __\\___ \\ / _ \\/ __| 
  | |__| (_| | |_) ||  _| (_) | (__ ___) |  __/ (__  
  |_____\\__,_|_.__/ |_|  \\___/ \\___|____/ \\___|\\___| 

       Lab Server Security Hardening Toolkit
${C_RESET}
EOF
}

# ============================================================================
#  库加载完成
# ============================================================================

log_debug "common.sh loaded from ${LAB_SEC_ROOT}"
