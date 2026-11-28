#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

AUTO_YES=0
DO_DISABLE_CLOUD_INIT=1
DO_APT_MIRROR=1
DO_CN_NTP=1
DO_SYS_OPTIMIZE=1
DO_DOCKER=1
TTY_IN="/dev/stdin"

log() {
  printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -y | --yes) AUTO_YES=1 ;;
    -h | --help)
      printf '用法: %s [-y|--yes]\n  -y, --yes  跳过交互，全部按默认值执行\n' "$0"
      exit 0
      ;;
    *) die "未知参数: $1（使用 -h 查看帮助）" ;;
    esac
    shift
  done
}

ask_yn() {
  local prompt="$1" reply
  while true; do
    printf '%s [Y/n]: ' "${prompt}" >&2
    read -r reply <"${TTY_IN}" || die "已取消执行"
    case "${reply:-Y}" in
    [Yy] | [Yy][Ee][Ss]) return 0 ;;
    [Nn] | [Nn][Oo]) return 1 ;;
    *) printf '请输入 y 或 n\n' >&2 ;;
    esac
  done
}

prompt_flag() {
  local var_name="$1" prompt="$2"
  if ask_yn "${prompt}"; then
    printf -v "${var_name}" '1'
  else
    printf -v "${var_name}" '0'
  fi
}

yn_label() {
  if [[ "$1" -eq 1 ]]; then
    printf '是'
  else
    printf '否'
  fi
}

collect_options() {
  if [[ "${AUTO_YES}" -eq 1 ]]; then
    return 0
  fi

  if [[ ! -t 0 ]]; then
    if { : </dev/tty; } 2>/dev/null; then
      TTY_IN="/dev/tty"
    else
      die "当前为非交互终端，请使用 -y 参数按默认配置执行"
    fi
  fi

  printf '\n请确认初始化选项（直接回车默认为 Y）：\n' >&2
  prompt_flag DO_DISABLE_CLOUD_INIT "禁用 cloud-init？"
  prompt_flag DO_APT_MIRROR "切换国内 APT 源 (USTC)？"
  prompt_flag DO_CN_NTP "配置国内 NTP 对时？"
  prompt_flag DO_SYS_OPTIMIZE "执行系统优化 (THP / sysctl / journald)？"
  prompt_flag DO_DOCKER "安装并配置 Docker？"

  printf '\n即将执行以下配置：\n' >&2
  printf '  1. 禁用 cloud-init: %s\n' "$(yn_label "${DO_DISABLE_CLOUD_INIT}")" >&2
  printf '  2. 切换国内 APT 源 (USTC): %s\n' "$(yn_label "${DO_APT_MIRROR}")" >&2
  printf '  3. 配置国内 NTP 对时: %s\n' "$(yn_label "${DO_CN_NTP}")" >&2
  printf '  4. 系统优化 (THP/sysctl/journald): %s\n' "$(yn_label "${DO_SYS_OPTIMIZE}")" >&2
  printf '  5. 安装并配置 Docker: %s\n' "$(yn_label "${DO_DOCKER}")" >&2
  printf '  必选: 更新软件包并安装常用工具、配置 Vim、设置 Asia/Shanghai 时区\n\n' >&2

  if ! ask_yn "确认开始执行？"; then
    die "已取消执行"
  fi
}

check_env() {
  log "校验运行环境..."
  [[ "${EUID}" -eq 0 ]] || die "请使用 root 或 sudo 运行此脚本"
  [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release"

  # shellcheck source=/dev/null
  source /etc/os-release
  [[ "${ID:-}" == "ubuntu" && "${VERSION_ID:-}" == "26.04" ]] ||
    die "仅支持 Ubuntu 26.04 LTS，当前系统为: ${ID:-unknown} ${VERSION_ID:-unknown}"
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
  log "切换 Ubuntu 26.04 APT 源至 USTC 镜像..."
  local arch ubuntu_mirror sources=/etc/apt/sources.list.d/ubuntu.sources
  arch="$(dpkg --print-architecture)"
  case "${arch}" in
  amd64 | i386) ubuntu_mirror="https://mirrors.ustc.edu.cn/ubuntu/" ;;
  *) ubuntu_mirror="https://mirrors.ustc.edu.cn/ubuntu-ports/" ;;
  esac

  if [[ -f "${sources}" && ! -f "${sources}.bak" ]]; then
    cp -a "${sources}" "${sources}.bak"
  fi

  cat >"${sources}" <<EOF
Types: deb
URIs: ${ubuntu_mirror}
Suites: resolute resolute-updates resolute-backports resolute-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
}

install_common_tools() {
  log "更新系统软件包并安装常用工具..."
  apt-get update
  apt-get upgrade -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold"
  apt-get install -y --no-install-recommends \
    ca-certificates curl wget gnupg git vim tmux jq unzip \
    htop lsof bind9-dnsutils chrony
}

setup_vim() {
  log "配置 Vim 全局默认选项..."
  mkdir -p /etc/vim
  cat >/etc/vim/vimrc.local <<'EOF'
let g:skip_defaults_vim = 1
set mouse=
syntax on
filetype plugin indent on
set backspace=indent,eol,start
set encoding=utf-8
set fileencodings=utf-8,gb18030,gbk,latin1
set incsearch hlsearch ignorecase smartcase
EOF
}

setup_timezone() {
  log "配置 Asia/Shanghai 时区..."
  timedatectl set-timezone Asia/Shanghai
}

setup_ntp() {
  log "启用国内 NTP 对时..."

  # 停用默认 NTS 源，确保普通 NTP 源可被 chrony 选中。
  local default_sources=/etc/chrony/sources.d/ubuntu-ntp-pools.sources
  if [[ -f "${default_sources}" ]]; then
    mv -f "${default_sources}" "${default_sources}.disabled"
  fi

  cat >/etc/chrony/sources.d/china.sources <<'EOF'
server ntp.aliyun.com iburst
server ntp.tencent.com iburst
server time.ustc.edu.cn iburst
EOF
  systemctl enable chrony
  systemctl restart chrony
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
  cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://mirrors.ustc.edu.cn/docker-ce/linux/ubuntu
Suites: resolute
Components: stable
Architectures: ${arch}
Signed-By: /etc/apt/keyrings/docker.asc
EOF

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
  if [[ "${DO_DOCKER}" -eq 1 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    printf '\n提示: 已将 %s 加入 docker 组，请重新登录后免 sudo 使用 docker。\n' "${SUDO_USER}"
  fi
  if [[ -f /var/run/reboot-required ]]; then
    printf '提示: 检测到系统内核或关键包已更新，建议重启服务器一次。\n'
  fi
}

main() {
  parse_args "$@"
  check_env
  collect_options

  if [[ "${DO_DISABLE_CLOUD_INIT}" -eq 1 ]]; then
    disable_cloud_init
  fi
  if [[ "${DO_APT_MIRROR}" -eq 1 ]]; then
    setup_apt_mirror
  fi
  install_common_tools
  setup_vim
  setup_timezone
  if [[ "${DO_CN_NTP}" -eq 1 ]]; then
    setup_ntp
  fi
  if [[ "${DO_SYS_OPTIMIZE}" -eq 1 ]]; then
    disable_thp
    optimize_sysctl
    setup_journald
  fi
  if [[ "${DO_DOCKER}" -eq 1 ]]; then
    install_docker
    configure_docker
  fi
  print_summary
}

main "$@"
