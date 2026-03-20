#!/usr/bin/env bash
set -euo pipefail

log(){ echo "[INFO] $*"; }
warn(){ echo "[WARN] $*" >&2; }
die(){ echo "[ERR ] $*" >&2; exit 1; }

need_root(){
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "请用 root 运行：sudo -E bash $0"
  fi
}

prompt(){
  local var="$1" msg="$2" def="${3:-}"
  local val=""
  if [[ -n "$def" ]]; then
    read -r -p "${msg} (默认: ${def}): " val || true
    val="${val:-$def}"
  else
    read -r -p "${msg}: " val || true
  fi
  printf -v "$var" "%s" "$val"
}

confirm(){
  local msg="$1"
  if [[ "${ASSUME_YES:-0}" == "1" ]]; then return 0; fi
  read -r -p "${msg} [y/N]: " ans || true
  [[ "$ans" == "y" || "$ans" == "Y" ]]
}

backup_file(){
  local f="$1"
  [[ -f "$f" ]] || return 0
  local b="${f}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$f" "$b"
  log "已备份: $f -> $b"
}

# ========= 参数 =========
ASSUME_YES=0
SSH_PORT=""
NEW_USER=""
PUBKEY=""

usage(){
  cat <<'USAGE'
用法:
  sudo -E bash secure-bootstrap-debian12.sh [options]

Options:
  --yes                 跳过确认
  --ssh-port <port>     SSH 端口 (默认 22)
  --user <name>         新建/配置的用户名 (默认 ops)
  --pubkey <key|path>   公钥内容 或 公钥文件路径
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) ASSUME_YES=1; shift ;;
    --ssh-port) SSH_PORT="${2:-}"; shift; shift || true ;;
    --user) NEW_USER="${2:-}"; shift; shift || true ;;
    --pubkey) PUBKEY="${2:-}"; shift; shift || true ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1（用 --help 查看）" ;;
  esac
done

collect_inputs(){
  [[ -n "$SSH_PORT" ]] || prompt SSH_PORT "请输入 SSH 端口号" "22"
  [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || die "SSH 端口必须是数字"
  (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || die "SSH 端口范围 1-65535"

  [[ -n "$NEW_USER" ]] || prompt NEW_USER "请输入要创建/配置的用户名" "ops"
  [[ "$NEW_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "用户名不合法: $NEW_USER"

  if [[ -z "$PUBKEY" ]]; then
    warn "公钥可直接粘贴 ssh-ed25519... 或填公钥文件路径（如 /root/id_ed25519.pub）"
    prompt PUBKEY "请输入公钥(内容或路径)" ""
  fi
  [[ -n "$PUBKEY" ]] || die "必须提供公钥"
}

normalize_pubkey(){
  local input="$1"
  if [[ -f "$input" ]]; then
    cat "$input"
  else
    echo "$input"
  fi
}

check_port_free(){
  local port="$1"
  # 检查端口占用，但排除 sshd 自己（防止用户依旧选 22 端口时被误判退出）
  if ss -lntp "( sport = :${port} )" 2>/dev/null | grep -q ":${port}\b" && ! ss -lntp "( sport = :${port} )" 2>/dev/null | grep -qi "sshd"; then
    warn "端口 ${port} 已被其他服务占用："
    ss -lntp 2>/dev/null | grep -E ":${port}\b" || true
    die "请换一个 SSH 端口后重试"
  fi
  log "端口 ${port} 检查通过"
}

get_public_ip(){
  local ip=""
  ip="$(curl -fsS --max-time 3 https://api.ipify.org 2>/dev/null || true)"
  if [[ -z "$ip" ]]; then
    ip="$(curl -fsS --max-time 3 https://ifconfig.me 2>/dev/null || true)"
  fi
  echo "$ip"
}

ensure_packages(){
  log "安装依赖：sudo/openssh/ufw/fail2ban..."
  apt-get update -y
  apt-get install -y sudo ca-certificates curl openssh-server ufw fail2ban
}

ensure_user_and_key(){
  local u="$1"
  local key_input="$2"
  local key
  key="$(normalize_pubkey "$key_input")"
  [[ "$key" == ssh-* || "$key" == ecdsa-* ]] || die "公钥格式不对（应以 ssh-rsa/ssh-ed25519/ecdsa 开头）"

  if id "$u" >/dev/null 2>&1; then
    log "用户已存在: $u"
  else
    useradd -m -s /bin/bash "$u"
    log "已创建用户: $u"
  fi

  # 配置 sudo 及免密执行 (非常重要，否则纯密钥登录且无密码会导致无法提权)
  if getent group sudo >/dev/null 2>&1; then
    usermod -aG sudo "$u"
    echo "$u ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/$u"
    chmod 0440 "/etc/sudoers.d/$u"
    log "已为 $u 配置免密 sudo"
  fi

  local home_dir
  home_dir="$(getent passwd "$u" | cut -d: -f6)"
  [[ -d "$home_dir" ]] || die "找不到 home: $home_dir"

  local ssh_dir="${home_dir}/.ssh"
  local auth="${ssh_dir}/authorized_keys"
  mkdir -p "$ssh_dir"
  chmod 700 "$ssh_dir"
  touch "$auth"
  chmod 600 "$auth"

  if grep -Fqx "$key" "$auth"; then
    log "authorized_keys 已包含该公钥，跳过写入"
  else
    echo "$key" >> "$auth"
    log "已写入公钥: $auth"
  fi
  chown -R "$u":"$u" "$ssh_dir"
}

configure_sshd(){
  local port="$1"
  # Debian 12 推荐使用 Drop-in 目录配置，避免污染主配置文件导致 apt 升级冲突
  local dropin_file="/etc/ssh/sshd_config.d/99-secure-bootstrap.conf"

  log "写入 SSH 配置文件: $dropin_file"
  cat > "$dropin_file" <<EOF
Port ${port}
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
EOF

  chmod 644 "$dropin_file"

  if sshd -t; then
    log "sshd_config 语法检查通过"
  else
    rm -f "$dropin_file"
    die "sshd_config 语法检查失败，已回滚更改，请检查"
  fi

  systemctl enable ssh
  systemctl restart ssh
  log "SSH 服务已重启（新配置已生效）"
}

configure_ufw(){
  local port="$1"
  log "配置 UFW：仅开放 80/443/SSH(${port})"

  ufw --force reset
  ufw default deny incoming
  ufw default allow outgoing

  ufw allow 80/tcp
  ufw allow 443/tcp
  ufw allow "${port}/tcp"

  ufw --force enable
  ufw status verbose || true
}

configure_fail2ban(){
  local port="$1"
  log "配置 Fail2ban（SSH 端口=${port}）"

  mkdir -p /etc/fail2ban/jail.d
  local jail="/etc/fail2ban/jail.d/sshd.local"
  backup_file "$jail"

  cat > "$jail" <<EOF
[sshd]
enabled = true
port = ${port}
backend = systemd
banaction = ufw
maxretry = 5
findtime = 10m
bantime  = 1h
EOF

  systemctl enable fail2ban
  systemctl restart fail2ban

  fail2ban-client ping >/dev/null 2>&1 && log "fail2ban 运行正常" || warn "fail2ban ping 失败（不一定致命）"
  fail2ban-client status sshd || warn "获取 sshd jail 状态失败（请稍后手动检查）"
}

main(){
  need_root
  collect_inputs

  echo "将执行安全固化："
  echo "  1) 创建/配置用户: ${NEW_USER} (加入 sudo 组并配置免密)，写入 1 把公钥"
  echo "  2) SSH 改端口: ${SSH_PORT}，禁密码登录，禁 root 登录 (写入 drop-in 配置)"
  echo "  3) 安装并配置：ufw + fail2ban（systemd 后端），仅放行 80/443/ssh"
  echo
  warn "强提醒：请保持当前 SSH 会话不要断开；执行完务必新开窗口验证能用新端口登录，再关旧会话。"

  confirm "确认继续？" || die "已取消"

  ensure_packages
  check_port_free "$SSH_PORT"
  ensure_user_and_key "$NEW_USER" "$PUBKEY"

  configure_sshd "$SSH_PORT"

  local pubip
  pubip="$(get_public_ip)"
  if [[ -n "$pubip" ]]; then
    log "检测到公网 IP: ${pubip}"
  else
    warn "未获取到公网 IP（不影响执行）。你用服务器 IP/域名自行替换即可。"
    pubip="<服务器IP或域名>"
  fi

  echo "接下来将启用防火墙。启用后请用下面命令在【新窗口】测试："
  echo "  ssh -p ${SSH_PORT} ${NEW_USER}@${pubip}"
  confirm "确认继续启用 UFW？" || die "你选择不启用 UFW，已退出（SSH 配置已生效）"

  configure_ufw "$SSH_PORT"
  configure_fail2ban "$SSH_PORT"

  log "完成 ✅"
  echo "最终复核建议（可选）："
  echo "  - ufw status verbose"
  echo "  - fail2ban-client status sshd"
  echo "  - ss -lntp | grep -E ':(80|443|${SSH_PORT})\\b'"
}

main "$@"