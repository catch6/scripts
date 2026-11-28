#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

log() {
  printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

check_env() {
  log "校验运行环境..."
  [[ "${EUID}" -eq 0 ]] || die "请使用 root 或 sudo 运行此脚本"
  [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release"

  # shellcheck source=/dev/null
  source /etc/os-release
  [[ "${ID:-}" == "ubuntu" && "${VERSION_ID:-}" == "22.04" ]] ||
    die "仅支持 Ubuntu 22.04 LTS，当前系统为: ${ID:-unknown} ${VERSION_ID:-unknown}"
}

disable_cloud_init() {
  log "禁用 cloud-init..."
  if [[ -d /etc/cloud ]]; then
    touch /etc/cloud/cloud-init.disabled
    log "已创建 /etc/cloud/cloud-init.disabled"
  else
    log "未检测到 /etc/cloud，跳过禁用 cloud-init"
  fi
}

setup_apt_mirror() {
  log "切换 Ubuntu 22.04 APT 源至 USTC 镜像..."
  local arch ubuntu_mirror
  arch="$(dpkg --print-architecture)"
  case "${arch}" in
  amd64 | i386) ubuntu_mirror="https://mirrors.ustc.edu.cn/ubuntu/" ;;
  *) ubuntu_mirror="https://mirrors.ustc.edu.cn/ubuntu-ports/" ;;
  esac

  if [[ -f /etc/apt/sources.list && ! -f /etc/apt/sources.list.bak ]]; then
    cp -a /etc/apt/sources.list /etc/apt/sources.list.bak
  fi

  cat >/etc/apt/sources.list <<EOF
deb ${ubuntu_mirror} jammy main restricted universe multiverse
deb ${ubuntu_mirror} jammy-updates main restricted universe multiverse
deb ${ubuntu_mirror} jammy-backports main restricted universe multiverse
deb ${ubuntu_mirror} jammy-security main restricted universe multiverse
EOF

  apt-get update
}

install_common_tools() {
  log "更新系统软件包并安装常用工具..."
  apt-get upgrade -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold"
  apt-get install -y --no-install-recommends \
    ca-certificates curl wget gnupg git vim tmux jq unzip \
    htop lsof dnsutils
}

setup_time() {
  log "配置 Asia/Shanghai 时区并启用国内 NTP 对时..."
  timedatectl set-timezone Asia/Shanghai
  mkdir -p /etc/systemd/timesyncd.conf.d
  cat >/etc/systemd/timesyncd.conf.d/50-china.conf <<'EOF'
[Time]
NTP=ntp.aliyun.com ntp.tencent.com time.ustc.edu.cn
EOF
  systemctl enable systemd-timesyncd
  systemctl restart systemd-timesyncd
}

disable_thp() {
  log "禁用透明大页 (THP)..."
  cat >/etc/tmpfiles.d/disable-thp.conf <<'EOF'
w /sys/kernel/mm/transparent_hugepage/enabled - - - - never
EOF
  systemd-tmpfiles --create /etc/tmpfiles.d/disable-thp.conf
}

optimize_sysctl() {
  log "配置内核 sysctl 参数 (Redis 8 / PostgreSQL / Caddy HTTP3)..."
  modprobe -q tcp_bbr 2>/dev/null || true

  local enable_bbr=0
  if [[ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]] &&
    grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control &&
    modprobe -q sch_fq 2>/dev/null; then
    enable_bbr=1
    printf 'tcp_bbr\nsch_fq\n' >/etc/modules-load.d/bbr.conf
  else
    rm -f /etc/modules-load.d/bbr.conf
  fi

  cat >/etc/sysctl.d/99-zz-server.conf <<'EOF'
# 内存管理（Redis 持久化 fork / PostgreSQL / JVM）
vm.overcommit_memory = 1
vm.swappiness = 1
vm.dirty_background_bytes = 67108864
vm.dirty_bytes = 536870912

# 网络缓冲区（Caddy HTTP/3 QUIC）
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216

# inotify（Docker / 日志 / 配置监听）
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
EOF

  if [[ "${enable_bbr}" -eq 1 ]]; then
    cat >>/etc/sysctl.d/99-zz-server.conf <<'EOF'

# TCP BBR 拥塞控制（已存在网卡需重启后切换为 fq）
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  fi

  sysctl -p /etc/sysctl.d/99-zz-server.conf
}

setup_journald() {
  log "配置 journald 日志上限..."
  mkdir -p /etc/systemd/journald.conf.d
  cat >/etc/systemd/journald.conf.d/99-limit.conf <<'EOF'
[Journal]
SystemMaxUse=500M
EOF

  systemctl restart systemd-journald
}

install_docker() {
  log "安装 Docker Engine 与 Compose Plugin..."
  local pkg old_pkgs=()
  for pkg in docker.io docker-doc docker-compose docker-compose-v2 docker-buildx podman-docker containerd runc; do
    if dpkg-query -W -f='${Status}\n' "${pkg}" 2>/dev/null | grep -q '^install ok installed$'; then
      old_pkgs+=("${pkg}")
    fi
  done
  if [[ "${#old_pkgs[@]}" -gt 0 ]]; then
    apt-get remove -y "${old_pkgs[@]}"
  fi

  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://mirrors.ustc.edu.cn/docker-ce/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc

  local arch
  arch="$(dpkg --print-architecture)"
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://mirrors.ustc.edu.cn/docker-ce/linux/ubuntu %s stable\n' \
    "${arch}" "${VERSION_CODENAME}" >/etc/apt/sources.list.d/docker.list

  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

configure_docker() {
  log "配置 Docker daemon 与用户权限..."
  mkdir -p /etc/docker
  local tmp_daemon changed=0
  tmp_daemon="$(mktemp)"
  cat >"${tmp_daemon}" <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "5"
  },
  "live-restore": true,
  "registry-mirrors": [
    "https://docker.1ms.run",
    "https://docker.m.daocloud.io",
    "https://docker.xuanyuan.me"
  ]
}
EOF

  if [[ ! -f /etc/docker/daemon.json ]] || ! cmp -s "${tmp_daemon}" /etc/docker/daemon.json; then
    install -m 0644 "${tmp_daemon}" /etc/docker/daemon.json
    changed=1
  fi
  rm -f "${tmp_daemon}"

  systemctl enable --now docker
  if [[ "${changed}" -eq 1 ]]; then
    systemctl restart docker
  fi

  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] && id "${SUDO_USER}" >/dev/null 2>&1; then
    usermod -aG docker "${SUDO_USER}"
  fi
}

print_summary() {
  log "初始化完成，当前关键配置摘要："
  printf '时区: %s\n' "$(timedatectl show -p Timezone --value 2>/dev/null || date +%Z)"
  if [[ -f /etc/cloud/cloud-init.disabled ]]; then
    printf 'cloud-init: 已禁用\n'
  else
    printf 'cloud-init: 未禁用或未安装\n'
  fi
  printf 'Docker: %s\n' "$(docker --version 2>/dev/null || echo '未安装')"
  printf 'Docker Compose: %s\n' "$(docker compose version 2>/dev/null || echo '未安装')"
  if [[ -r /sys/kernel/mm/transparent_hugepage/enabled ]]; then
    printf 'THP enabled: %s\n' "$(cat /sys/kernel/mm/transparent_hugepage/enabled)"
  fi
  printf 'vm.overcommit_memory = %s\n' "$(sysctl -n vm.overcommit_memory)"
  printf 'net.core.rmem_max = %s\n' "$(sysctl -n net.core.rmem_max)"
  printf 'net.ipv4.tcp_congestion_control = %s\n' "$(sysctl -n net.ipv4.tcp_congestion_control)"
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    printf '\n提示: 已将 %s 加入 docker 组，请重新登录后免 sudo 使用 docker。\n' "${SUDO_USER}"
  fi
  if [[ -f /var/run/reboot-required ]]; then
    printf '提示: 检测到系统内核或关键包已更新，建议重启服务器一次。\n'
  fi
}

main() {
  check_env
  disable_cloud_init
  setup_apt_mirror
  install_common_tools
  setup_time
  disable_thp
  optimize_sysctl
  setup_journald
  install_docker
  configure_docker
  print_summary
}

main "$@"
