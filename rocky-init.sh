#!/usr/bin/env bash
###############################################################################
# Rocky Linux 10 Admin V4.2
#
# 功能：
#   init              系统初始化
#   install           安装基础软件
#   repos             查看及管理可选仓库
#   security          安全管理入口
#   ssh-check         SSH 检查
#   ssh-hardening     SSH 加固
#   firewall          防火墙管理
#   selinux           SELinux 检查
#   audit             Auditd 管理
#   dotfiles          个人环境配置
#   check             完整系统检查
#   daily             每日巡检
#   weekly            每周巡检
#   monthly           每月巡检
#   backup-etc        备份 /etc
#   backup-user       备份个人配置
#   backup-list       查看备份
#   restore-user      恢复个人配置
#   restore-etc       恢复 /etc 中的单个文件
#   all               初始化、安装、个人配置、检查
#
# 原则：
#   - 支持 root、普通用户、sudo
#   - 普通用户可以执行只读检查和个人配置
#   - 系统修改操作才要求 root
#   - root 默认配置 root 自身
#   - sudo 默认配置 SUDO_USER
#   - ADMIN_USER 可指定目标用户
#   - 修改配置前备份
#   - 不修改默认软件源
#   - 不默认关闭 SSH 密码认证
#   - 不关闭 SELinux
#   - 不擅自限制 SSH 来源地址
###############################################################################

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

VERSION="4.2"
SCRIPT_NAME="${0##*/}"

#==============================================================================
# 01. 默认变量
#==============================================================================

HOSTNAME_NEW="${HOSTNAME_NEW:-rocky-server01}"
TIMEZONE="${TIMEZONE:-Asia/Shanghai}"
SYSTEM_LOCALE="${SYSTEM_LOCALE:-zh_CN.UTF-8}"
USER_LOCALE="${USER_LOCALE:-zh_CN.UTF-8}"

BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/rocky-admin}"
LOG_ROOT="${LOG_ROOT:-/var/log/rocky-admin}"

ADMIN_USER="${ADMIN_USER:-}"

SSH_PORT="${SSH_PORT:-22}"
DISABLE_SSH_PASSWORD_AUTH="${DISABLE_SSH_PASSWORD_AUTH:-no}"

ENABLE_SSH_HARDENING="${ENABLE_SSH_HARDENING:-no}"
ENABLE_FIREWALL="${ENABLE_FIREWALL:-no}"
ENABLE_AUDIT="${ENABLE_AUDIT:-yes}"
OPEN_WEB_SERVICES="${OPEN_WEB_SERVICES:-no}"

AUTO_CONFIRM="${AUTO_CONFIRM:-no}"
CONFIRMED="${CONFIRMED:-no}"

TMP_WORKDIR=""
LOG_FILE=""

#==============================================================================
# 02. 颜色及输出
#==============================================================================

C_RESET=''
C_RED=''
C_GREEN=''
C_YELLOW=''
C_BLUE=''

if [[ -t 1 ]]; then
    C_RESET='\033[0m'
    C_RED='\033[31m'
    C_GREEN='\033[32m'
    C_YELLOW='\033[33m'
    C_BLUE='\033[36m'
fi

timestamp() {
    date '+%F %T'
}

log() {
    printf '%b[INFO]%b %s %s\n' \
        "$C_GREEN" "$C_RESET" "$(timestamp)" "$*"
}

warn() {
    printf '%b[WARN]%b %s %s\n' \
        "$C_YELLOW" "$C_RESET" "$(timestamp)" "$*" >&2
}

err() {
    printf '%b[ERROR]%b %s %s\n' \
        "$C_RED" "$C_RESET" "$(timestamp)" "$*" >&2
}

success() {
    printf '%b[PASS]%b %s\n' "$C_GREEN" "$C_RESET" "$*"
}

failure() {
    printf '%b[FAIL]%b %s\n' "$C_RED" "$C_RESET" "$*"
}

step() {
    printf '\n%b========== %s ==========%b\n' \
        "$C_BLUE" "$*" "$C_RESET"
}

#==============================================================================
# 03. 错误处理及临时目录
#==============================================================================

cleanup() {
    if [[ -n "$TMP_WORKDIR" &&
          -d "$TMP_WORKDIR" &&
          "$TMP_WORKDIR" == /tmp/rocky-admin.* ]]; then
        rm -rf -- "$TMP_WORKDIR"
    fi
}

on_error() {
    local rc=$?
    local line="${1:-unknown}"

    err "脚本执行失败"
    err "位置：第 $line 行"
    err "退出状态：$rc"

    exit "$rc"
}

trap 'on_error "$LINENO"' ERR
trap cleanup EXIT

create_tmpdir() {
    if [[ -n "$TMP_WORKDIR" && -d "$TMP_WORKDIR" ]]; then
        return 0
    fi

    TMP_WORKDIR=$(mktemp -d /tmp/rocky-admin.XXXXXXXX)
    chmod 0700 "$TMP_WORKDIR"
}

#==============================================================================
# 04. 日志
#==============================================================================

init_log() {
    local log_dir

    if [[ $EUID -eq 0 ]]; then
        log_dir="$LOG_ROOT"
        install -d -m 0700 "$log_dir"
    else
        log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/rocky-admin/logs"
        install -d -m 0700 "$log_dir"
    fi

    LOG_FILE="$log_dir/admin-$(date +%F).log"

    exec > >(tee -a "$LOG_FILE") 2>&1

    log "Rocky Linux Admin V$VERSION"
    log "执行用户：$(id -un)"
    log "日志：$LOG_FILE"
}

#==============================================================================
# 05. 权限及确认
#==============================================================================

require_root() {
    if [[ $EUID -ne 0 ]]; then
        err "此操作需要 root 权限。"
        err "请使用 sudo 或切换到 root。"
        return 1
    fi
}

confirm() {
    local message="$1"
    local answer

    if [[ "$CONFIRMED" == "yes" || "$AUTO_CONFIRM" == "yes" ]]; then
        log "已确认：$message"
        return 0
    fi

    if [[ ! -t 0 ]]; then
        err "当前不是交互终端，无法进行人工确认。"
        return 1
    fi

    printf '%b%s [y/N]：%b' "$C_YELLOW" "$message" "$C_RESET"
    read -r answer

    case "$answer" in
        y|Y|yes|YES)
            return 0
            ;;
        *)
            log "已取消。"
            return 1
            ;;
    esac
}

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        err "缺少命令：$1"
        return 1
    fi
}

#==============================================================================
# 06. 操作系统检查
#==============================================================================

check_os() {
    if [[ ! -r /etc/os-release ]]; then
        err "无法读取 /etc/os-release"
        return 1
    fi

    # shellcheck disable=SC1091
    source /etc/os-release

    if [[ "${ID:-}" != "rocky" ]]; then
        err "当前系统不是 Rocky Linux。"
        return 1
    fi

    if [[ "${VERSION_ID%%.*}" != "10" ]]; then
        err "当前系统不是 Rocky Linux 10。"
        return 1
    fi

    success "系统检查通过：$PRETTY_NAME"
}

#==============================================================================
# 07. 用户识别
#==============================================================================

get_target_user() {
    local user

    if [[ -n "$ADMIN_USER" ]]; then
        user="$ADMIN_USER"
    elif [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        user="$SUDO_USER"
    else
        user="$(id -un)"
    fi

    if ! id "$user" >/dev/null 2>&1; then
        err "用户不存在：$user"
        return 1
    fi

    printf '%s\n' "$user"
}

get_target_home() {
    local user="$1"
    local record
    local home

    record=$(getent passwd "$user") || return 1

    IFS=: read -r _ _ _ _ _ home _ <<< "$record"

    if [[ -z "$home" || ! -d "$home" ]]; then
        err "用户家目录不存在：$user"
        return 1
    fi

    printf '%s\n' "$home"
}

check_target_permission() {
    local target="$1"
    local current

    current=$(id -un)

    if [[ $EUID -ne 0 && "$target" != "$current" ]]; then
        err "普通用户只能修改自己的个人配置。"
        err "目标用户：$target"
        return 1
    fi
}

#==============================================================================
# 08. 参数验证
#==============================================================================

validate_hostname() {
    local label

    if [[ ${#HOSTNAME_NEW} -gt 253 || -z "$HOSTNAME_NEW" ]]; then
        err "主机名长度不正确。"
        return 1
    fi

    if ! [[ "$HOSTNAME_NEW" =~ ^[a-zA-Z0-9.-]+$ ]]; then
        err "主机名包含非法字符。"
        return 1
    fi

    if [[ "$HOSTNAME_NEW" == .* || "$HOSTNAME_NEW" == *. ||
          "$HOSTNAME_NEW" == *..* ]]; then
        err "主机名格式不正确。"
        return 1
    fi

    local IFS=.
    read -r -a labels <<< "$HOSTNAME_NEW"

    for label in "${labels[@]}"; do
        if [[ ${#label} -gt 63 ||
              ! "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
            err "主机名标签格式不正确：$label"
            return 1
        fi
    done
}

validate_timezone() {
    if [[ ! -f "/usr/share/zoneinfo/$TIMEZONE" ]]; then
        err "无效时区：$TIMEZONE"
        return 1
    fi
}

validate_locale() {
    if ! [[ "$1" =~ ^[a-zA-Z0-9_.@-]+$ ]]; then
        err "无效语言环境：$1"
        return 1
    fi
}

validate_port() {
    if ! [[ "$SSH_PORT" =~ ^[0-9]{1,5}$ ]]; then
        err "SSH 端口格式错误。"
        return 1
    fi

    if (( 10#$SSH_PORT < 1 || 10#$SSH_PORT > 65535 )); then
        err "SSH 端口必须在 1-65535 范围内。"
        return 1
    fi
}

#==============================================================================
# 09. 备份基础函数
#==============================================================================

backup_file() {
    local file="$1"
    local backup

    if [[ ! -e "$file" && ! -L "$file" ]]; then
        return 0
    fi

    backup="${file}.backup.$(date +%Y%m%d-%H%M%S-%N)"

    cp -a -- "$file" "$backup"

    log "已备份：$file"
    log "备份位置：$backup"
}

backup_directory() {
    local directory="$1"
    local backup

    [[ -d "$directory" ]] || return 0

    backup="${directory}.backup.$(date +%Y%m%d-%H%M%S-%N)"

    cp -a -- "$directory" "$backup"

    log "已备份目录：$directory"
    log "备份位置：$backup"
}

#==============================================================================
# 10. 系统初始化
#==============================================================================

cmd_init() {
    require_root
    check_os
    validate_hostname
    validate_timezone
    validate_locale "$SYSTEM_LOCALE"

    step "系统初始化计划"

    cat <<PLAN
主机名：$HOSTNAME_NEW
时区：$TIMEZONE
系统语言：$SYSTEM_LOCALE

执行内容：
1. 安装中文语言包及时间同步组件
2. 设置主机名
3. 设置时区
4. 启用 chronyd
5. 设置系统语言

PLAN

    confirm "确认执行系统初始化？" || return 0

    step "安装必要软件包"

    dnf install -y chrony glibc-langpack-zh

    step "设置主机名"

    hostnamectl set-hostname "$HOSTNAME_NEW"

    step "设置时区"

    timedatectl set-timezone "$TIMEZONE"

    step "启用时间同步"

    systemctl enable --now chronyd

    chronyc tracking || warn "暂时无法获取时间同步状态。"

    step "设置系统语言"

    localectl set-locale "LANG=$SYSTEM_LOCALE"

    step "验证"

    hostnamectl
    timedatectl
    localectl status

    success "系统初始化完成。"
}

#==============================================================================
# 11. 基础软件安装
#==============================================================================

cmd_install() {
    require_root
    check_os

    local packages=(
        vim-enhanced
        bash-completion
        tmux
        less
        man-db
        man-pages
        chrony
        lvm2
        policycoreutils-python-utils
        audit
        sysstat
        tcpdump
        traceroute
        bind-utils
        strace
        smartmontools
        firewalld
        tar
        gzip
        rsync
        iproute
        procps-ng
        util-linux
        findutils
        coreutils
        openssh-clients
    )

    step "软件安装计划"

    printf '  %s\n' "${packages[@]}"

    confirm "确认安装以上全部软件包？" || return 0

    dnf install -y "${packages[@]}"

    step "软件包验证"

    local package

    for package in "${packages[@]}"; do
        if rpm -q "$package" >/dev/null 2>&1; then
            success "$package"
        else
            failure "$package"
        fi
    done

    success "基础软件安装完成。"
}

#==============================================================================
# 12. 软件仓库管理
#==============================================================================

cmd_repos() {
    require_root

    step "当前软件仓库"

    dnf repolist --all

    step "可选操作"

    if confirm "是否安装 EPEL 仓库？"; then
        dnf install -y epel-release
    fi

    if confirm "是否启用 CRB 仓库？"; then
        dnf install -y dnf-plugins-core
        dnf config-manager --set-enabled crb
    fi

    step "当前已启用仓库"

    dnf repolist --enabled
}

#==============================================================================
# 13. SSH 检查
#==============================================================================

cmd_ssh_check() {
    require_command sshd

    step "SSH 配置语法"

    sshd -t

    success "SSH 配置语法正常。"

    step "SSH 实际配置"

    sshd -T |
        grep -E '^(port|permitrootlogin|pubkeyauthentication|passwordauthentication|maxauthtries|logingracetime|x11forwarding) ' ||
        true

    step "SSH 服务"

    if command -v systemctl >/dev/null 2>&1; then
        systemctl status sshd --no-pager || true
    fi
}

#==============================================================================
# 14. SSH 加固
#==============================================================================

cmd_ssh_hardening() {
    require_root
    require_command sshd
    validate_port

    case "$DISABLE_SSH_PASSWORD_AUTH" in
        yes|no)
            ;;
        *)
            err "DISABLE_SSH_PASSWORD_AUTH 只能设置为 yes 或 no。"
            return 1
            ;;
    esac

    local config_dir="/etc/ssh/sshd_config.d"
    local config_file="$config_dir/00-rocky-admin.conf"
    local old_config="$TMP_WORKDIR/sshd_config.old"
    local existed="no"
    local tmp
    local effective_port
    local effective_password

    ensure_directory "$config_dir" 0755

    if [[ -e "$config_file" ]]; then
        if ! grep -qF '# Managed by rocky10-admin' "$config_file"; then
            err "配置文件已存在且不是本脚本创建的：$config_file"
            return 1
        fi

        cp -a "$config_file" "$old_config"
        existed="yes"
    fi

    step "SSH 加固计划"

    cat <<PLAN
SSH 端口：$SSH_PORT
公钥认证：启用
最大认证尝试：3
登录宽限时间：30 秒
X11 转发：关闭
关闭密码认证：$DISABLE_SSH_PASSWORD_AUTH

注意：
如果关闭密码认证，必须先确认密钥登录有效。
修改端口时，必须确认远程访问路径和防火墙规则。
PLAN

    confirm "确认修改 SSH 配置？" || return 0

    tmp=$(mktemp "$config_dir/.rocky-admin.XXXXXXXX")

    {
        echo "# Managed by rocky10-admin"
        echo "Port $SSH_PORT"
        echo "PubkeyAuthentication yes"
        echo "MaxAuthTries 3"
        echo "LoginGraceTime 30"
        echo "X11Forwarding no"

        if [[ "$DISABLE_SSH_PASSWORD_AUTH" == "yes" ]]; then
            echo "PasswordAuthentication no"
        fi
    } > "$tmp"

    chmod 0600 "$tmp"
    mv -f -- "$tmp" "$config_file"

    if ! sshd -t; then
        err "SSH 配置语法检查失败，正在回滚。"

        if [[ "$existed" == "yes" ]]; then
            cp -a "$old_config" "$config_file"
        else
            rm -f -- "$config_file"
        fi

        return 1
    fi

    effective_port=$(sshd -T | awk '$1=="port"{print $2; exit}')
    effective_password=$(sshd -T | awk '$1=="passwordauthentication"{print $2; exit}')

    if [[ "$effective_port" != "$SSH_PORT" ]]; then
        err "SSH 实际端口与预期不一致。"
        err "预期：$SSH_PORT，实际：$effective_port"

        if [[ "$existed" == "yes" ]]; then
            cp -a "$old_config" "$config_file"
        else
            rm -f -- "$config_file"
        fi

        return 1
    fi

    if [[ "$DISABLE_SSH_PASSWORD_AUTH" == "yes" &&
          "$effective_password" != "no" ]]; then
        err "密码认证未按预期关闭，正在回滚。"

        if [[ "$existed" == "yes" ]]; then
            cp -a "$old_config" "$config_file"
        else
            rm -f -- "$config_file"
        fi

        return 1
    fi

    if ! systemctl reload sshd; then
        err "SSH 服务重载失败，正在回滚。"

        if [[ "$existed" == "yes" ]]; then
            cp -a "$old_config" "$config_file"
        else
            rm -f -- "$config_file"
        fi

        systemctl reload sshd || true
        return 1
    fi

    success "SSH 配置已更新。"
    warn "请保留当前 SSH 会话，并使用另一个终端测试新连接。"
}

#==============================================================================
# 15. 防火墙管理
#==============================================================================

cmd_firewall() {
    require_root

    step "防火墙操作计划"

    cat <<PLAN
1. 安装 firewalld（如果尚未安装）
2. 确认当前 SSH 端口
3. 在启用防火墙前允许当前 SSH 端口
4. 启用 firewalld
5. 可选开放 HTTP/HTTPS

不会清空现有防火墙规则。
PLAN

    confirm "确认执行防火墙操作？" || return 0

    dnf install -y firewalld

    local ssh_port
    ssh_port=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}')

    if [[ -z "$ssh_port" ]]; then
        ssh_port=22
    fi

    if ! [[ "$ssh_port" =~ ^[0-9]{1,5}$ ]] ||
       (( ssh_port < 1 || ssh_port > 65535 )); then
        err "无法识别当前 SSH 端口。"
        return 1
    fi

    local zone
    zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo public)

    firewall-cmd --permanent --zone="$zone" \
        --add-port="${ssh_port}/tcp"

    if [[ "$OPEN_WEB_SERVICES" == "yes" ]]; then
        firewall-cmd --permanent --zone="$zone" --add-service=http
        firewall-cmd --permanent --zone="$zone" --add-service=https
    fi

    systemctl enable --now firewalld

    firewall-cmd --reload

    step "防火墙最终状态"

    firewall-cmd --state
    firewall-cmd --get-active-zones
    firewall-cmd --list-all --zone="$zone"

    success "防火墙操作完成。"
}

#==============================================================================
# 16. SELinux 检查
#==============================================================================

cmd_selinux() {
    step "SELinux 状态"

    if ! command -v getenforce >/dev/null 2>&1; then
        warn "未找到 getenforce 命令。"
        return 0
    fi

    getenforce
    sestatus

    step "配置文件"

    if [[ -f /etc/selinux/config ]]; then
        grep -E '^SELINUX=' /etc/selinux/config || true
    fi

    step "近期 AVC 拒绝"

    if command -v ausearch >/dev/null 2>&1; then
        ausearch -m AVC -ts recent 2>/dev/null | tail -n 30 || true
    fi

    warn "本脚本只检查 SELinux，不会自动关闭或修改 SELinux 模式。"
}

#==============================================================================
# 17. Auditd
#==============================================================================

cmd_audit() {
    require_root

    step "Auditd 操作计划"

    cat <<PLAN
1. 安装 audit
2. 启用 auditd
3. 创建本脚本管理的审计规则
4. 检查规则
5. 在允许的情况下加载规则

不会设置 audit immutable。
PLAN

    confirm "确认执行 Auditd 配置？" || return 0

    dnf install -y audit

    systemctl enable --now auditd

    ensure_directory /etc/audit/rules.d 0750
    ensure_directory /etc/ssh/sshd_config.d 0755

    local rulefile="/etc/audit/rules.d/50-rocky-admin.rules"
    local tmp

    if [[ -e "$rulefile" ]] &&
       ! grep -qF '# Managed by rocky10-admin' "$rulefile"; then
        err "规则文件已存在且不是本脚本管理的文件。"
        return 1
    fi

    backup_file "$rulefile"

    tmp=$(mktemp /etc/audit/rules.d/.rocky-admin.XXXXXXXX)

    cat > "$tmp" <<'AUDITEOF'
# Managed by rocky10-admin

-w /etc/passwd -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/gshadow -p wa -k identity

-w /etc/sudoers -p wa -k sudo_changes
-w /etc/sudoers.d/ -p wa -k sudo_changes

-w /etc/ssh/sshd_config -p wa -k ssh_config
-w /etc/ssh/sshd_config.d/ -p wa -k ssh_config

-w /etc/pam.d/ -p wa -k pam_config
-w /etc/audit/ -p wa -k audit_config
AUDITEOF

    chmod 0640 "$tmp"
    mv -f -- "$tmp" "$rulefile"

    step "检查规则"

    augenrules --check

    local enabled
    enabled=$(auditctl -s | awk '$1=="enabled"{print $2}')

    if [[ "$enabled" == "2" ]]; then
        warn "Auditd 当前处于 immutable 状态。"
        warn "规则不能在本次启动周期重新加载。"
        return 0
    fi

    augenrules --load

    step "审计状态"

    auditctl -s
    auditctl -l

    success "Auditd 配置完成。"
}

#==============================================================================
# 18. 安全管理入口
#==============================================================================

cmd_security() {
    require_root

    case "$ENABLE_SSH_HARDENING" in yes|no) ;; *) err "ENABLE_SSH_HARDENING 只能为 yes/no"; return 1 ;; esac
    case "$ENABLE_FIREWALL" in yes|no) ;; *) err "ENABLE_FIREWALL 只能为 yes/no"; return 1 ;; esac
    case "$ENABLE_AUDIT" in yes|no) ;; *) err "ENABLE_AUDIT 只能为 yes/no"; return 1 ;; esac

    step "安全管理计划"

    cat <<PLAN
SSH 加固：$ENABLE_SSH_HARDENING
防火墙：$ENABLE_FIREWALL
Auditd：$ENABLE_AUDIT
关闭 SSH 密码认证：$DISABLE_SSH_PASSWORD_AUTH
开放 HTTP/HTTPS：$OPEN_WEB_SERVICES

SELinux：只检查，不修改。
PLAN

    confirm "确认执行以上安全管理计划？" || return 0

    step "SSH 检查"
    cmd_ssh_check

    step "SELinux 检查"
    cmd_selinux

    if [[ "$ENABLE_SSH_HARDENING" == "yes" ]]; then
        CONFIRMED=yes cmd_ssh_hardening
    fi

    if [[ "$ENABLE_FIREWALL" == "yes" ]]; then
        CONFIRMED=yes cmd_firewall
    fi

    if [[ "$ENABLE_AUDIT" == "yes" ]]; then
        CONFIRMED=yes cmd_audit
    fi

    success "安全管理完成。"
}

#==============================================================================
# 19. 个人环境配置
#==============================================================================

cmd_dotfiles() {
    local user
    local home
    local uid
    local gid
    local item
    local loader_marker='# >>> rocky-admin loader >>>'

    user=$(get_target_user)
    check_target_permission "$user"

    home=$(get_target_home "$user")
    uid=$(id -u "$user")
    gid=$(id -g "$user")

    validate_locale "$USER_LOCALE"

    step "个人环境配置计划"

    cat <<PLAN
目标用户：$user
家目录：$home
用户语言：$USER_LOCALE

将配置：
1. Vim
2. Readline
3. Tmux
4. Bash
5. 常用命令别名
6. 运维辅助函数

已有配置会先备份。
PLAN

    confirm "确认配置个人环境？" || return 0

    step "备份原配置"

    for item in \
        .vimrc \
        .inputrc \
        .tmux.conf \
        .bashrc \
        .bashrc.d/rocky-admin.sh
    do
        if [[ -e "$home/$item" ]]; then
            backup_file "$home/$item"
        fi
    done

    step "创建 Vim 目录"

    install -d -m 0700 \
        "$home/.vim" \
        "$home/.vim/undo" \
        "$home/.vim/backup" \
        "$home/.vim/swap"

    step "Vim 配置"

    cat > "$home/.vimrc" <<'VIMEOF'
set nocompatible

" 编码
set encoding=utf-8
set fileencoding=utf-8
set fileencodings=utf-8,gb18030,gbk,latin1

" 界面
syntax enable
set number
set relativenumber
set cursorline
set ruler
set showcmd
set showmatch
set laststatus=2
set signcolumn=yes

" 搜索
set hlsearch
set incsearch
set ignorecase
set smartcase

" 缩进
set autoindent
set smartindent
set expandtab
set tabstop=4
set shiftwidth=4
set softtabstop=4
set shiftround

" 编辑
set mouse=a
set wrap
set scrolloff=5
set sidescrolloff=5
set history=1000
set wildmenu
set wildmode=longest:full,full
set autoread

" 撤销
set undofile
set undodir=~/.vim/undo//
set undolevels=1000

" 备份
set backup
set backupdir=~/.vim/backup//

" 交换文件
set swapfile
set directory=~/.vim/swap//

" 不可见字符
set list
set listchars=tab:>>,trail:.,extends:>,precedes:<

" 文件类型
filetype on
filetype plugin on
filetype indent on

" 补全
set completeopt=menuone,noselect
set wildignore=*.o,*.obj,*.pyc,*.class
VIMEOF

    step "Readline 配置"

    cat > "$home/.inputrc" <<'INPUTEOF'
set editing-mode emacs
set completion-ignore-case on
set show-all-if-ambiguous on
set show-all-if-unmodified on
set completion-prefix-display-length 3
set bell-style none
set colored-stats on
INPUTEOF

    step "Tmux 配置"

    cat > "$home/.tmux.conf" <<'TMUXEOF'
set -g mouse on
set -g base-index 1
setw -g pane-base-index 1
set -g history-limit 20000
set -g status on
set -g status-interval 5
set -g status-right '%Y-%m-%d %H:%M'
set -g escape-time 10
set -g focus-events on
set -g renumber-windows on
TMUXEOF

    step "Bash 配置"

    install -d -m 0700 "$home/.bashrc.d"

    cat > "$home/.bashrc.d/rocky-admin.sh" <<BASHEOF
# Rocky Linux Admin V$VERSION

export LANG="$USER_LOCALE"
export EDITOR=vim
export VISUAL=vim

export HISTSIZE=10000
export HISTFILESIZE=20000
export HISTCONTROL=ignoredups:erasedups
export HISTTIMEFORMAT='%F %T '
export HISTIGNORE='ls:ll:pwd:history:exit'

export LESS='-R -M -i -S'

alias ll='ls -lah'
alias la='ls -A'
alias l='ls -CF'
alias grep='grep --color=auto'
alias ls='ls --color=auto'
alias df='df -hT'
alias free='free -h'
alias cls='clear'
alias routes='ip route'
alias failed='systemctl --failed'
alias errors='journalctl -p err -b'

ports() {
    ss -tulnp
}

disk() {
    df -hT
}

memory() {
    free -h
}

failed-services() {
    systemctl --failed
}

service-log() {
    if [[ \$# -ne 1 ]]; then
        echo "用法：service-log <服务名>"
        return 2
    fi

    journalctl -u "\$1" -n 100 --no-pager
}

service-follow() {
    if [[ \$# -ne 1 ]]; then
        echo "用法：service-follow <服务名>"
        return 2
    fi

    journalctl -u "\$1" -f
}

system-errors() {
    journalctl -p err -b -n 100 --no-pager
}

boot-time() {
    uptime -s
}

port() {
    if [[ \$# -ne 1 ]] || ! [[ "\$1" =~ ^[0-9]{1,5}\$ ]]; then
        echo "用法：port <1-65535>"
        return 2
    fi

    if (( 10#\$1 < 1 || 10#\$1 > 65535 )); then
        echo "端口范围必须为 1-65535"
        return 2
    fi

    ss -tulnp | command grep -E ":\${1}([[:space:]]|$)" || true
}
BASHEOF

    step "配置 Bashrc 加载入口"

    if ! grep -qF "$loader_marker" "$home/.bashrc" 2>/dev/null; then
        cat >> "$home/.bashrc" <<'LOADER'

# >>> rocky-admin loader >>>
if [[ -f "$HOME/.bashrc.d/rocky-admin.sh" ]]; then
    source "$HOME/.bashrc.d/rocky-admin.sh"
fi
# <<< rocky-admin loader <<<
LOADER
    fi

    step "设置权限"

    chown -R "$uid:$gid" \
        "$home/.vim" \
        "$home/.bashrc.d"

    chown "$uid:$gid" \
        "$home/.vimrc" \
        "$home/.inputrc" \
        "$home/.tmux.conf" \
        "$home/.bashrc"

    chmod 0700 \
        "$home/.vim" \
        "$home/.vim/undo" \
        "$home/.vim/backup" \
        "$home/.vim/swap" \
        "$home/.bashrc.d"

    chmod 0600 \
        "$home/.vimrc" \
        "$home/.inputrc" \
        "$home/.tmux.conf" \
        "$home/.bashrc.d/rocky-admin.sh"

    success "个人环境配置完成：$user"
    log "重新登录，或执行 source ~/.bashrc。"
}

#==============================================================================
# 20. 系统检查
#==============================================================================

cmd_check() {
    step "系统信息"

    cat /etc/rocky-release 2>/dev/null || true
    uname -a
    hostnamectl 2>/dev/null || true

    step "时间"

    timedatectl 2>/dev/null || true
    chronyc tracking 2>/dev/null || true

    step "CPU 和负载"

    uptime
    lscpu 2>/dev/null | grep -E '^(CPU\(s\)|Model name|Architecture):' || true

    step "内存"

    free -h
    swapon --show

    step "磁盘"

    lsblk -f
    df -hT

    step "网络"

    ip -brief address
    ip route
    ss -tulnp

    step "防火墙"

    if command -v firewall-cmd >/dev/null 2>&1; then
        firewall-cmd --state 2>/dev/null || true
        firewall-cmd --list-all 2>/dev/null || true
    else
        warn "未安装 firewalld。"
    fi

    step "SELinux"

    if command -v getenforce >/dev/null 2>&1; then
        getenforce
    fi

    step "SSH"

    if command -v sshd >/dev/null 2>&1; then
        if sshd -t; then
            success "SSH 配置正常。"
        else
            failure "SSH 配置异常。"
        fi
    fi

    step "审计"

    if command -v auditctl >/dev/null 2>&1; then
        systemctl is-active auditd 2>/dev/null || true
        auditctl -s 2>/dev/null || true
    fi

    step "失败服务"

    systemctl --failed --no-pager 2>/dev/null || true

    step "系统错误"

    journalctl -p err -b -n 30 --no-pager 2>/dev/null || true

    step "当前用户个人配置"

    local user
    local home
    local item

    user=$(get_target_user)
    home=$(get_target_home "$user")

    printf '用户：%s\n家目录：%s\n' "$user" "$home"

    for item in \
        .vimrc \
        .inputrc \
        .tmux.conf \
        .bashrc \
        .bashrc.d/rocky-admin.sh
    do
        if [[ -f "$home/$item" ]]; then
            success "$item"
        else
            warn "$item 不存在"
        fi
    done

    success "系统检查完成。"
}

#==============================================================================
# 21. 每日巡检
#==============================================================================

cmd_daily() {
    step "每日巡检"

    date
    uptime

    step "内存"
    free -h

    step "磁盘"
    df -hT

    step "失败服务"
    systemctl --failed --no-pager 2>/dev/null || true

    step "系统错误"
    journalctl -p err -b -n 50 --no-pager 2>/dev/null || true

    step "SSH 异常记录"
    journalctl -u sshd --since today --no-pager 2>/dev/null |
        grep -Ei 'failed|invalid|error' |
        tail -n 30 || true

    step "监听端口"
    ss -tulnp

    success "每日巡检完成。"
}

#==============================================================================
# 22. 每周巡检
#==============================================================================

cmd_weekly() {
    step "每周巡检"

    local rc=0
    dnf check-update || rc=$?

    case "$rc" in
        0) log "没有可用更新。" ;;
        100) log "存在可用更新。" ;;
        *) warn "DNF 检查异常，状态码：$rc" ;;
    esac

    step "更新历史"
    dnf history list 2>/dev/null | head -n 20 || true

    step "监听端口"
    ss -tulnp

    step "防火墙"
    firewall-cmd --list-all 2>/dev/null || true

    step "审计"
    ausearch -ts this-week 2>/dev/null | tail -n 30 || true

    step "磁盘"
    df -hT

    success "每周巡检完成。"
}

#==============================================================================
# 23. 每月巡检
#==============================================================================

cmd_monthly() {
    step "每月巡检"

    step "最近登录"
    last | head -n 20

    step "失败登录"
    lastb 2>/dev/null | head -n 20 || true

    step "审计摘要"
    aureport --summary 2>/dev/null | head -n 30 || true

    step "日志占用"
    journalctl --disk-usage 2>/dev/null || true

    step "文件系统"
    lsblk -f
    df -hT

    step "系统版本"
    cat /etc/rocky-release
    uname -r

    success "每月巡检完成。"
}

#==============================================================================
# 24. 备份目录
#==============================================================================

get_user_backup_dir() {
    local user="$1"
    local home="$2"

    if [[ $EUID -eq 0 ]]; then
        printf '%s\n' "$BACKUP_ROOT/users/$user"
    else
        printf '%s\n' "$home/.local/backups/rocky-admin"
    fi
}

#==============================================================================
# 25. 备份 /etc
#==============================================================================

cmd_backup_etc() {
    require_root

    local destination="$BACKUP_ROOT/etc"
    local archive

    install -d -m 0700 "$destination"

    archive="$destination/etc-$(date +%Y%m%d-%H%M%S-%N).tar.gz"

    step "备份 /etc"

    tar --acls --xattrs --selinux \
        -czpf "$archive" -C / etc

    chmod 0600 "$archive"

    sha256sum "$archive" > "$archive.sha256"

    (
        cd "$destination"
        sha256sum -c "$(basename "$archive").sha256"
    )

    tar -tzf "$archive" >/dev/null

    success "系统配置备份完成。"
    log "备份文件：$archive"
}

#==============================================================================
# 26. 备份个人配置
#==============================================================================

cmd_backup_user() {
    local user
    local home
    local destination
    local archive
    local item
    local files=()

    user=$(get_target_user)
    check_target_permission "$user"

    home=$(get_target_home "$user")
    destination=$(get_user_backup_dir "$user" "$home")

    install -d -m 0700 "$destination"

    for item in \
        .bashrc \
        .bash_profile \
        .profile \
        .vimrc \
        .inputrc \
        .tmux.conf \
        .bashrc.d \
        .vim
    do
        if [[ -e "$home/$item" ]]; then
            files+=("$item")
        fi
    done

    if [[ ${#files[@]} -eq 0 ]]; then
        warn "没有可备份的个人配置。"
        return 0
    fi

    archive="$destination/config-$(date +%Y%m%d-%H%M%S-%N).tar.gz"

    tar -czpf "$archive" -C "$home" "${files[@]}"

    chmod 0600 "$archive"

    {
        printf 'user=%s\n' "$user"
        printf 'uid=%s\n' "$(id -u "$user")"
        printf 'gid=%s\n' "$(id -g "$user")"
        printf 'home=%s\n' "$home"
        printf 'date=%s\n' "$(timestamp)"
    } > "$archive.info"

    chmod 0600 "$archive.info"

    sha256sum "$archive" > "$archive.sha256"

    (
        cd "$destination"
        sha256sum -c "$(basename "$archive").sha256"
    )

    tar -tzf "$archive" >/dev/null

    success "个人配置备份完成。"
    log "用户：$user"
    log "备份文件：$archive"
}

#==============================================================================
# 27. 备份校验
#==============================================================================

verify_archive() {
    local archive="$1"
    local directory
    local checksum

    if [[ ! -f "$archive" ]]; then
        err "备份文件不存在：$archive"
        return 1
    fi

    directory=$(dirname "$archive")
    checksum="$archive.sha256"

    if [[ -f "$checksum" ]]; then
        (
            cd "$directory"
            sha256sum -c "$(basename "$checksum")"
        )
    else
        warn "未找到 SHA256 文件，只检查压缩包结构。"
    fi

    tar -tzf "$archive" >/dev/null

    success "备份文件结构检查通过。"
}

#==============================================================================
# 28. 个人备份路径检查
#==============================================================================

validate_user_archive() {
    local archive="$1"
    local member

    while IFS= read -r member; do
        case "$member" in
            .bashrc|.bash_profile|.profile|.vimrc|.inputrc|.tmux.conf)
                ;;
            .bashrc.d|.bashrc.d/|.bashrc.d/*)
                ;;
            .vim|.vim/|.vim/*)
                ;;
            *)
                err "备份包含不允许恢复的路径：$member"
                return 1
                ;;
        esac

        case "$member" in
            /*|../*|*/../*|*/..|*//*)
                err "备份包含不安全路径：$member"
                return 1
                ;;
        esac
    done < <(tar -tzf "$archive")

    return 0
}

#==============================================================================
# 29. 恢复个人配置
#==============================================================================

cmd_restore_user() {
    local archive="${2:-}"
    local user
    local home
    local uid
    local gid
    local staged
    local item

    if [[ -z "$archive" ]]; then
        err "请指定备份文件。"
        echo "用法：$SCRIPT_NAME restore-user <备份文件.tar.gz>"
        return 1
    fi

    user=$(get_target_user)
    check_target_permission "$user"

    home=$(get_target_home "$user")
    uid=$(id -u "$user")
    gid=$(id -g "$user")

    verify_archive "$archive"
    validate_user_archive "$archive"

    step "个人配置恢复计划"

    printf '目标用户：%s\n家目录：%s\n备份文件：%s\n' \
        "$user" "$home" "$archive"

    confirm "确认恢复个人配置？" || return 0

    create_tmpdir
    staged="$TMP_WORKDIR/user"

    install -d -m 0700 "$staged"

    tar --no-same-owner -xzf "$archive" -C "$staged"

    # 只处理固定白名单中的配置文件。
    for item in \
        .bashrc \
        .bash_profile \
        .profile \
        .vimrc \
        .inputrc \
        .tmux.conf
    do
        if [[ -f "$staged/$item" && ! -L "$staged/$item" ]]; then
            backup_file "$home/$item"
            install -m 0600 "$staged/$item" "$home/$item"
        fi
    done

    # 个人配置目录采用合并方式，不清空用户现有目录。
    if [[ -d "$staged/.bashrc.d" && ! -L "$staged/.bashrc.d" ]]; then
        install -d -m 0700 "$home/.bashrc.d"
        cp -a "$staged/.bashrc.d/." "$home/.bashrc.d/"
    fi

    if [[ -d "$staged/.vim" && ! -L "$staged/.vim" ]]; then
        install -d -m 0700 "$home/.vim"
        cp -a "$staged/.vim/." "$home/.vim/"
    fi

    if [[ $EUID -eq 0 ]]; then
        chown -R "$uid:$gid" "$home/.bashrc.d" "$home/.vim" 2>/dev/null || true

        for item in \
            .bashrc \
            .bash_profile \
            .profile \
            .vimrc \
            .inputrc \
            .tmux.conf
        do
            if [[ -f "$home/$item" ]]; then
                chown "$uid:$gid" "$home/$item"
            fi
        done
    fi

    success "个人配置恢复完成。"
    warn "请检查配置并重新登录。"
}

#==============================================================================
# 30. /etc 备份成员验证
#==============================================================================

validate_etc_member() {
    local member="$1"

    case "$member" in
        etc/*)
            ;;
        *)
            err "只能恢复 etc/ 下的文件。"
            return 1
            ;;
    esac

    case "$member" in
        /*|../*|*/../*|*/..|*//*)
            err "不安全的备份路径：$member"
            return 1
            ;;
    esac
}

#==============================================================================
# 31. 恢复 /etc 单个文件
#==============================================================================

cmd_restore_etc() {
    require_root

    local archive="${2:-}"
    local member="${3:-}"
    local destination
    local staged

    if [[ -z "$archive" || -z "$member" ]]; then
        err "缺少备份文件或目标文件。"
        echo "用法：$SCRIPT_NAME restore-etc <备份.tar.gz> <etc/相对路径>"
        echo "示例：$SCRIPT_NAME restore-etc backup.tar.gz etc/ssh/sshd_config"
        return 1
    fi

    validate_etc_member "$member"
    verify_archive "$archive"

    destination="/$member"

    if [[ ! -d "${destination%/*}" ]]; then
        err "目标父目录不存在：${destination%/*}"
        return 1
    fi

    if ! tar -tzf "$archive" | grep -Fx -- "$member" >/dev/null; then
        err "备份中不存在：$member"
        return 1
    fi

    create_tmpdir

    tar --extract \
        --file "$archive" \
        --directory "$TMP_WORKDIR" \
        --same-owner \
        --same-permissions \
        --acls \
        --xattrs \
        --selinux \
        "$member"

    staged="$TMP_WORKDIR/$member"

    if [[ ! -f "$staged" || -L "$staged" ]]; then
        err "只允许恢复普通文件，拒绝恢复目录或符号链接。"
        return 1
    fi

    step "系统文件恢复计划"

    printf '备份：%s\n成员：%s\n目标：%s\n' \
        "$archive" "$member" "$destination"

    confirm "确认恢复系统配置文件？" || return 0

    backup_file "$destination"

    cp -a -- "$staged" "$destination"

    if command -v restorecon >/dev/null 2>&1; then
        restorecon "$destination" || warn "restorecon 执行失败，请检查 SELinux 标签。"
    fi

    success "系统文件恢复完成：$destination"
}

#==============================================================================
# 32. 备份列表
#==============================================================================

cmd_backup_list() {
    local user
    local home
    local backup_dir

    step "系统备份"

    if [[ -d "$BACKUP_ROOT" ]]; then
        find "$BACKUP_ROOT" -type f \
            -printf '%TY-%Tm-%Td %TH:%TM %p\n' |
            sort -r
    else
        warn "系统备份目录不存在。"
    fi

    step "个人备份"

    user=$(get_target_user)
    home=$(get_target_home "$user")
    backup_dir=$(get_user_backup_dir "$user" "$home")

    if [[ -d "$backup_dir" ]]; then
        find "$backup_dir" -maxdepth 1 -type f \
            -printf '%TY-%Tm-%Td %TH:%TM %p\n' |
            sort -r
    else
        warn "个人备份目录不存在。"
    fi
}

#==============================================================================
# 33. 全部初始化
#==============================================================================

cmd_all() {
    require_root
    check_os

    step "全部初始化计划"

    cat <<PLAN
1. 系统初始化
2. 基础软件安装
3. 个人环境配置
4. 系统检查

目标个人用户：$(get_target_user)

不包含：
- SSH 加固
- 防火墙启用
- 关闭 SELinux
- 修改默认软件源

PLAN

    confirm "确认执行全部初始化？" || return 0

    CONFIRMED=yes cmd_init
    CONFIRMED=yes cmd_install
    CONFIRMED=yes cmd_dotfiles

    cmd_check

    success "全部初始化完成。"
}

#==============================================================================
# 34. 帮助
#==============================================================================

usage() {
    cat <<HELP
Rocky Linux 10 Admin V$VERSION

用法：
  $SCRIPT_NAME <命令>

系统管理：
  init              系统初始化
  install           安装基础软件
  repos             查看及管理可选仓库

安全管理：
  security          安全管理入口
  ssh-check         SSH 配置检查
  ssh-hardening     SSH 安全加固
  firewall          防火墙管理
  selinux           SELinux 检查
  audit             Auditd 管理

个人环境：
  dotfiles          Vim/Bash/Readline/Tmux 配置

系统检查：
  check             完整系统检查
  daily             每日巡检
  weekly            每周巡检
  monthly           每月巡检

备份恢复：
  backup-etc        备份 /etc
  backup-user       备份个人配置
  backup-list       查看备份
  restore-user      恢复个人配置
  restore-etc       恢复 /etc 单个文件

组合操作：
  all               初始化、安装、个人配置、检查

其他：
  help              显示帮助

可配置环境变量：
  HOSTNAME_NEW
  TIMEZONE
  SYSTEM_LOCALE
  USER_LOCALE
  BACKUP_ROOT
  LOG_ROOT
  ADMIN_USER

  SSH_PORT
  DISABLE_SSH_PASSWORD_AUTH

  ENABLE_SSH_HARDENING
  ENABLE_FIREWALL
  ENABLE_AUDIT
  OPEN_WEB_SERVICES

示例：

  $SCRIPT_NAME help
  $SCRIPT_NAME check
  $SCRIPT_NAME daily
  $SCRIPT_NAME dotfiles

  sudo $SCRIPT_NAME init
  sudo $SCRIPT_NAME install
  sudo $SCRIPT_NAME backup-etc

  $SCRIPT_NAME backup-user
  $SCRIPT_NAME backup-list

  sudo ADMIN_USER=admin-user $SCRIPT_NAME dotfiles
  sudo ADMIN_USER=admin-user $SCRIPT_NAME backup-user

  sudo ADMIN_USER=admin-user $SCRIPT_NAME restore-user backup.tar.gz

  sudo SSH_PORT=2222 $SCRIPT_NAME ssh-hardening

  sudo DISABLE_SSH_PASSWORD_AUTH=yes $SCRIPT_NAME ssh-hardening

  sudo ENABLE_SSH_HARDENING=yes \\
       ENABLE_FIREWALL=yes \\
       ENABLE_AUDIT=yes \\
       $SCRIPT_NAME security

说明：
  1. root 默认配置 root 自身的个人环境。
  2. sudo 默认识别 SUDO_USER。
  3. ADMIN_USER 可以指定目标用户。
  4. 普通用户不能修改其他用户的个人配置。
  5. 系统级操作需要 root。
  6. 配置修改前会备份已有文件。
  7. 不修改默认软件源。
  8. 不默认关闭 SSH 密码认证。
  9. 不关闭 SELinux。
 10. 不擅自限制 SSH 来源地址。

版本：$VERSION
HELP
}

#==============================================================================
# 35. 主程序入口
#==============================================================================

main() {
    local cmd="${1:-help}"

    case "$cmd" in
        help|-h|--help)
            usage
            return 0
            ;;
    esac

    init_log

    case "$cmd" in
        init)
            cmd_init
            ;;
        install)
            cmd_install
            ;;
        repos)
            cmd_repos
            ;;
        security)
            cmd_security
            ;;
        ssh-check)
            cmd_ssh_check
            ;;
        ssh-hardening)
            cmd_ssh_hardening
            ;;
        firewall)
            cmd_firewall
            ;;
        selinux)
            cmd_selinux
            ;;
        audit)
            cmd_audit
            ;;
        dotfiles)
            cmd_dotfiles
            ;;
        check)
            cmd_check
            ;;
        daily)
            cmd_daily
            ;;
        weekly)
            cmd_weekly
            ;;
        monthly)
            cmd_monthly
            ;;
        backup-etc)
            cmd_backup_etc
            ;;
        backup-user)
            cmd_backup_user
            ;;
        backup-list)
            cmd_backup_list
            ;;
        restore-user)
            cmd_restore_user "$@"
            ;;
        restore-etc)
            cmd_restore_etc "$@"
            ;;
        all)
            cmd_all
            ;;
        *)
            err "未知命令：$cmd"
            usage
            return 1
            ;;
    esac
}

main "$@"
