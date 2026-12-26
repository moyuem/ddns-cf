#!/usr/bin/env bash
#
# Shadowsocks 代理一键管理脚本
# 支持：安装 / 卸载 / 启停 / 更新 / 配置修改 / 多加密方式选择
# 后端：Xray-core
#

set -euo pipefail
umask 077

# ======================== 全局变量 ========================
SCRIPT_VERSION="1.0.0"
SCRIPT_URL="https://raw.githubusercontent.com/moyuem/ddns-cf/main/ss.sh"
SCRIPT_SHA_URL="${SCRIPT_URL}.sha256"
RUN_USER="xray-ss"
LOGROTATE_FILE="/etc/logrotate.d/xray-ss"
CLI_MODE=0
XRAY_UPDATED=0
SCRIPT_PATH="/usr/local/bin/ssproxy"
INSTALL_DIR="/usr/local/etc/xray-ss"
CONFIG_FILE="${INSTALL_DIR}/config.json"
XRAY_BIN="/usr/local/bin/xray"
XRAY_API_PORT="10086"
SERVICE_NAME="xray-ss"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
LOG_DIR="/var/log/${SERVICE_NAME}"
DATA_FILE="${INSTALL_DIR}/.user_data"
DEFAULT_METHOD="2022-blake3-aes-128-gcm"

SUPPORTED_METHODS=(
  "2022-blake3-aes-128-gcm"
  "2022-blake3-aes-256-gcm"
  "2022-blake3-chacha20-poly1305"
  "aes-256-gcm"
  "aes-128-gcm"
  "chacha20-ietf-poly1305"
  "xchacha20-ietf-poly1305"
)

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ======================== 工具函数 ========================
msg()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERROR]${NC} $*"; }

check_root() {
  if [[ ${EUID} -ne 0 ]]; then
    err "请使用 root 用户运行此脚本"
    exit 1
  fi
}

check_os() {
  if [[ ! -f /etc/os-release ]]; then
    err "不支持的操作系统"
    exit 1
  fi
  . /etc/os-release
  OS_ID="${ID,,}"

  if ! command -v systemctl &>/dev/null || [[ ! -d /run/systemd/system ]]; then
    err "未检测到 systemd，本脚本仅支持使用 systemd 的系统"
    exit 1
  fi
}

press_any_key() {
  [[ "${CLI_MODE:-0}" -eq 1 ]] && return 0
  echo ""
  read -rp "按回车键返回菜单..." _ || true
}

require_cmds() {
  local missing=() c
  for c in "$@"; do
    command -v "${c}" &>/dev/null || missing+=("${c}")
  done
  if (( ${#missing[@]} > 0 )); then
    err "缺少依赖命令: ${missing[*]}"
    return 1
  fi
  return 0
}

sha256_file() {
  local file="$1"

  if command -v sha256sum &>/dev/null; then
    sha256sum "${file}" | awk '{print tolower($1)}'
    return 0
  fi

  if command -v shasum &>/dev/null; then
    shasum -a 256 "${file}" | awk '{print tolower($1)}'
    return 0
  fi

  err "未找到 sha256sum 或 shasum，无法校验文件完整性"
  return 1
}

normalize_sha256() {
  local value="${1,,}"

  value="${value//$'\r'/}"
  value="${value//$'\n'/}"
  value="${value//[[:space:]]/}"
  value="${value#sha256:}"
  value="${value#sha256=}"
  value="${value#sha-256=}"
  value="${value#sha2-256=}"

  if [[ "${value}" =~ ^[0-9a-f]{64}$ ]]; then
    printf '%s\n' "${value}"
  fi
}

is_sha256() {
  [[ "${1,,}" =~ ^[0-9a-f]{64}$ ]]
}

extract_sha256_from_file() {
  local checksum_file="$1" target_name="$2"
  local target_lower="${target_name,,}"
  local line lower normalized candidates token

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    lower="${line,,}"

    normalized="$(normalize_sha256 "${lower}")"
    if [[ -n "${normalized}" ]]; then
      printf '%s\n' "${normalized}"
      return 0
    fi

    if [[ "${lower}" == *"${target_lower}"* || "${lower}" == sha* ]]; then
      candidates="$(printf '%s' "${lower}" | tr -c '0-9a-f' ' ')"
      for token in ${candidates}; do
        if is_sha256 "${token}"; then
          printf '%s\n' "${token}"
          return 0
        fi
      done
    fi
  done < "${checksum_file}"
}

validate_script_file() {
  local script_path="$1"

  [[ -s "${script_path}" ]] || {
    err "脚本文件为空: ${script_path}"
    return 1
  }

  grep -q '^#!/usr/bin/env bash$' "${script_path}" || {
    err "脚本缺少预期的 shebang"
    return 1
  }

  grep -q '^SCRIPT_URL=' "${script_path}" || {
    err "脚本缺少关键常量 SCRIPT_URL"
    return 1
  }

  grep -q '^main() {$' "${script_path}" || {
    err "脚本缺少主入口 main()"
    return 1
  }

  if ! bash -n "${script_path}"; then
    err "脚本语法检查失败"
    return 1
  fi

  return 0
}

# 从 SCRIPT_SHA_URL 获取发布的 SHA256 并比对下载的脚本
verify_script_checksum() {
  local script_path="$1" expected actual sha_file

  sha_file="$(mktemp /tmp/ss_sha.XXXXXX)"
  if ! curl -fsL --max-time 15 "${SCRIPT_SHA_URL}?t=$(date +%s)" -o "${sha_file}" 2>/dev/null; then
    rm -f "${sha_file}"
    err "无法获取脚本校验文件: ${SCRIPT_SHA_URL}"
    return 1
  fi

  expected="$(extract_sha256_from_file "${sha_file}" "ss.sh" || true)"
  rm -f "${sha_file}"
  if [[ -z "${expected}" ]]; then
    err "校验文件格式无效"
    return 1
  fi

  actual="$(sha256_file "${script_path}")" || return 1
  if [[ "${actual}" != "${expected}" ]]; then
    err "脚本 SHA256 校验失败 (期望 ${expected}, 实际 ${actual})"
    return 1
  fi

  return 0
}

validate_port() {
  local port="$1"

  if [[ ! "${port}" =~ ^[0-9]+$ ]]; then
    err "端口必须是数字"
    return 1
  fi

  if [[ "${port}" =~ ^0[0-9]+$ ]]; then
    err "端口不能包含前导零"
    return 1
  fi

  if (( ${#port} > 5 )) || (( 10#${port} < 1 || 10#${port} > 65535 )); then
    err "端口必须在 1-65535 之间"
    return 1
  fi

  return 0
}

# ======================== 加密方式与密钥工具 ========================
is_ss2022_method() {
  [[ "${1,,}" == 2022-blake3-* ]]
}

ss2022_key_bytes() {
  case "${1,,}" in
    2022-blake3-aes-128-gcm)       echo "16" ;;
    2022-blake3-aes-256-gcm)       echo "32" ;;
    2022-blake3-chacha20-poly1305) echo "32" ;;
    *)                             echo "" ;;
  esac
}

normalize_method() {
  local raw="${1:-}"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  local lower="${raw,,}"

  case "${lower}" in
    1|2022-blake3-aes-128-gcm)
      echo "2022-blake3-aes-128-gcm"
      ;;
    2|2022-blake3-aes-256-gcm)
      echo "2022-blake3-aes-256-gcm"
      ;;
    3|2022-blake3-chacha20-poly1305)
      echo "2022-blake3-chacha20-poly1305"
      ;;
    4|aes-256-gcm)
      echo "aes-256-gcm"
      ;;
    5|aes-128-gcm)
      echo "aes-128-gcm"
      ;;
    6|chacha20-ietf-poly1305|chacha20-poly1305)
      echo "chacha20-ietf-poly1305"
      ;;
    7|xchacha20-ietf-poly1305|xchacha20-poly1305)
      echo "xchacha20-ietf-poly1305"
      ;;
    *)
      return 1
      ;;
  esac
}

validate_method() {
  local method="$1" m
  for m in "${SUPPORTED_METHODS[@]}"; do
    [[ "${method}" == "${m}" ]] && return 0
  done
  err "不支持的加密方式: ${method}"
  return 1
}

generate_ss2022_key() {
  local bytes="$1"
  head -c "${bytes}" /dev/urandom | base64 | tr -d '\n'
}

generate_password_for_method() {
  local method="$1"
  if is_ss2022_method "${method}"; then
    local bytes
    bytes="$(ss2022_key_bytes "${method}")"
    generate_ss2022_key "${bytes}"
  else
    random_string 24
  fi
}

validate_password_for_method() {
  local method="$1" value="$2"

  if [[ -z "${value}" ]]; then
    err "密码/密钥不能为空"
    return 1
  fi

  if [[ "${value}" == *$'\n'* || "${value}" == *$'\r'* ]]; then
    err "密码/密钥不能包含换行"
    return 1
  fi

  if is_ss2022_method "${method}"; then
    local expected_bytes decoded_bytes
    expected_bytes="$(ss2022_key_bytes "${method}")"

    if [[ ! "${value}" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || (( ${#value} % 4 != 0 )); then
      err "Shadowsocks 2022 密钥必须是合法的标准 Base64 字符串（留空可自动生成）"
      return 1
    fi

    if ! printf '%s' "${value}" | base64 -d >/dev/null 2>&1; then
      err "Shadowsocks 2022 密钥 Base64 解码失败（留空可自动生成）"
      return 1
    fi

    decoded_bytes="$(printf '%s' "${value}" | base64 -d 2>/dev/null | wc -c | tr -d '[:space:]')"
    if [[ "${decoded_bytes}" != "${expected_bytes}" ]]; then
      err "${method} 要求恰好 ${expected_bytes} 字节的 Base64 密钥（当前为 ${decoded_bytes} 字节，留空可自动生成）"
      return 1
    fi

    return 0
  fi

  if [[ "${value}" =~ [[:space:][:cntrl:]] ]]; then
    err "密码不能包含空白字符或控制字符"
    return 1
  fi

  return 0
}

is_password_compatible_with_method() {
  local method="$1" value="$2"
  validate_password_for_method "${method}" "${value}" >/dev/null 2>&1
}

print_method_choices() {
  echo ""
  echo -e "  ${BOLD}可选加密方式:${NC}"
  echo -e "  ${CYAN}── Shadowsocks 2022（推荐，BLAKE3 + 防重放）──${NC}"
  echo "  1) 2022-blake3-aes-128-gcm        [默认，16 字节 Base64 密钥，AES-NI 加速]"
  echo "  2) 2022-blake3-aes-256-gcm        [32 字节 Base64 密钥，256 位高强度]"
  echo "  3) 2022-blake3-chacha20-poly1305  [32 字节 Base64 密钥，适合无 AES-NI 设备]"
  echo -e "  ${CYAN}── 传统 AEAD（兼容旧版客户端）────────────────${NC}"
  echo "  4) aes-256-gcm                    [通用兼容，AES-NI 加速]"
  echo "  5) aes-128-gcm                    [轻量高效，AES-NI 加速]"
  echo "  6) chacha20-ietf-poly1305         [移动端 / 无 AES-NI 设备推荐]"
  echo "  7) xchacha20-ietf-poly1305        [24 字节大 Nonce，防碰撞更佳]"
  echo ""
}

select_method() {
  local default_method="${1:-${DEFAULT_METHOD}}"
  local prompt_hint="${2:-留空默认 ${default_method}}"
  local input_choice normalized

  print_method_choices >&2
  read -rp "请选择加密方式 [1-7 或算法名] (${prompt_hint}): " input_choice

  if [[ -z "${input_choice}" ]]; then
    printf '%s\n' "${default_method}"
    return 0
  fi

  if ! normalized="$(normalize_method "${input_choice}")"; then
    err "无效的加密方式选项: ${input_choice}" >&2
    return 1
  fi

  printf '%s\n' "${normalized}"
  return 0
}

base64url_encode() {
  printf '%s' "$1" | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '='
}

url_encode() {
  jq -nr --arg v "$1" '$v | @uri'
}

restore_file_or_remove() {
  local backup_path="$1" target_path="$2"

  if [[ -n "${backup_path}" && -f "${backup_path}" ]]; then
    mv -f "${backup_path}" "${target_path}"
  else
    rm -f "${target_path}"
  fi
}

restore_config_backups() {
  local config_backup="$1" data_backup="$2" service_backup="${3:-}"

  restore_file_or_remove "${config_backup}" "${CONFIG_FILE}"
  restore_file_or_remove "${data_backup}" "${DATA_FILE}"
  if [[ -n "${service_backup}" ]]; then
    if [[ -f "${service_backup}" ]]; then
      mv -f "${service_backup}" "${SERVICE_FILE}"
      systemctl daemon-reload 2>/dev/null || true
    else
      rm -f "${service_backup}"
    fi
  fi
  if [[ -f "${CONFIG_FILE}" || -f "${DATA_FILE}" ]]; then
    apply_permissions
  fi
}

# ======================== 网络工具 ========================
get_public_ip() {
  local ip=""
  # 强制 IPv4
  local url
  for url in https://api.ipify.org https://ifconfig.me https://ipv4.icanhazip.com https://ip.sb; do
    ip="$(curl -4 -fsS --max-time 3 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "${ip}"
      return 0
    fi
  done

  # 纯 IPv6 机器回退
  ip="$(curl -6 -fsS --max-time 3 https://api64.ipify.org 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ "${ip}" == *:* ]]; then
    echo "${ip}"
    return 0
  fi
  echo ""
}

format_host_for_url() {
  local host="$1"
  if [[ "${host}" == *:* ]]; then
    printf '[%s]' "${host}"
  else
    printf '%s' "${host}"
  fi
}

ipv6_available() {
  [[ -s /proc/net/if_inet6 ]] && [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" == "0" ]]
}

get_arch() {
  local arch
  arch="$(uname -m)"
  case "${arch}" in
    x86_64|amd64)      echo "64" ;;
    aarch64|arm64)     echo "arm64-v8a" ;;
    armv7l|armhf)      echo "arm32-v7a" ;;
    *)                 echo "" ;;
  esac
}

random_string() {
  local len="${1:-16}" value=""

  while [[ ${#value} -lt ${len} ]]; do
    value+="$(head -c $(( len * 4 )) /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' || true)"
  done

  printf '%s' "${value:0:len}"
}

port_in_use() {
  local port="$1"

  if command -v ss &>/dev/null; then
    [[ -n "$(ss -Htlnu "sport = :${port}" 2>/dev/null)" ]]
    return $?
  fi

  return 1
}

# 检查端口可用: 不能是 API 端口，也不能被其它进程占用（当前代理自身端口除外）
check_port_available() {
  local port="$1" current="${2:-}"

  if [[ "${port}" == "${XRAY_API_PORT}" ]]; then
    err "端口 ${XRAY_API_PORT} 为内部统计 API 保留，请换一个端口"
    return 1
  fi

  if [[ "${port}" != "${current}" ]] && port_in_use "${port}"; then
    err "端口 ${port} 已被占用"
    return 1
  fi

  return 0
}

random_port() {
  local port
  while true; do
    port=$(( RANDOM % 40000 + 20000 ))
    if [[ "${port}" != "${XRAY_API_PORT}" ]] && ! port_in_use "${port}"; then
      echo "${port}"
      return
    fi
  done
}

format_bytes() {
  local bytes="${1:-0}"

  awk -v bytes="${bytes}" '
    BEGIN {
      split("B KB MB GB TB PB", units, " ")
      value = bytes + 0
      idx = 1
      while (value >= 1024 && idx < 6) {
        value = value / 1024
        idx++
      }
      if (idx == 1) {
        printf "%.0f %s", value, units[idx]
      } else {
        printf "%.2f %s", value, units[idx]
      }
    }
  '
}

format_duration() {
  local seconds="${1:-0}"
  local days hours minutes

  if ! [[ "${seconds}" =~ ^[0-9]+$ ]]; then
    seconds=0
  fi

  days=$(( seconds / 86400 ))
  seconds=$(( seconds % 86400 ))
  hours=$(( seconds / 3600 ))
  seconds=$(( seconds % 3600 ))
  minutes=$(( seconds / 60 ))
  seconds=$(( seconds % 60 ))

  if (( days > 0 )); then
    printf '%d天 %02d小时 %02d分钟 %02d秒' "${days}" "${hours}" "${minutes}" "${seconds}"
  elif (( hours > 0 )); then
    printf '%d小时 %02d分钟 %02d秒' "${hours}" "${minutes}" "${seconds}"
  elif (( minutes > 0 )); then
    printf '%d分钟 %02d秒' "${minutes}" "${seconds}"
  else
    printf '%d秒' "${seconds}"
  fi
}

get_service_uptime_seconds() {
  local pid uptime

  pid="$(systemctl show "${SERVICE_NAME}" --property=MainPID --value 2>/dev/null || true)"
  if [[ "${pid}" =~ ^[0-9]+$ && "${pid}" -gt 0 ]]; then
    uptime="$(ps -o etimes= -p "${pid}" 2>/dev/null | awk '{print $1; exit}')"
    if [[ "${uptime}" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "${uptime}"
      return 0
    fi
  fi

  return 1
}

# ======================== 快捷命令安装 ========================
install_self_cmd() {
  local src=""
  if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    src="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
  fi
  # 已经是从快捷命令运行
  [[ "${src}" == "${SCRIPT_PATH}" ]] && return 0

  # 本地文件可用 → 直接复制
  if [[ -n "${src}" && -f "${src}" ]]; then
    install -m 0755 "${src}" "${SCRIPT_PATH}" 2>/dev/null || true
    return 0
  fi

  # 通过 bash <(curl ...) 运行，从远程下载
  local tmp_script
  tmp_script="$(mktemp /tmp/ss_self.XXXXXX)"
  if curl -fsL --max-time 15 "${SCRIPT_URL}" -o "${tmp_script}" 2>/dev/null; then
    if validate_script_file "${tmp_script}" && verify_script_checksum "${tmp_script}"; then
      install -m 0755 "${tmp_script}" "${SCRIPT_PATH}"
      msg "已安装快捷命令: ssproxy"
    else
      warn "下载的快捷命令校验失败，已跳过安装"
    fi
    rm -f "${tmp_script}"
  else
    warn "快捷命令安装失败，可手动运行脚本"
  fi
  return 0
}

# ======================== 依赖安装 ========================
install_deps() {
  msg "安装基础依赖..."
  case "${OS_ID}" in
    ubuntu|debian)
      apt-get update -qq || warn "apt-get update 失败，继续尝试安装"
      apt-get install -y -qq curl unzip jq iproute2 logrotate || true
      ;;
    centos|rhel|rocky|alma)
      yum install -y -q curl unzip jq iproute logrotate || true
      ;;
    fedora)
      dnf install -y -q curl unzip jq iproute logrotate || true
      ;;
    *)
      warn "未知发行版，请确保已安装 curl unzip jq base64"
      ;;
  esac

  require_cmds curl unzip jq base64
}

# ======================== Xray 安装 / 更新 ========================
xray_installed_version() {
  [[ -x "${XRAY_BIN}" ]] || return 1
  "${XRAY_BIN}" version 2>/dev/null | sed -n '1s/^Xray \([0-9][0-9.]*\).*/\1/p'
}

fetch_latest_release_json() {
  local i json
  for i in 1 2 3; do
    json="$(curl -fsSL --max-time 15 "https://api.github.com/repos/XTLS/Xray-core/releases/latest" 2>/dev/null || true)"
    if [[ -n "${json}" ]] && jq -e '.tag_name' <<< "${json}" &>/dev/null; then
      printf '%s' "${json}"
      return 0
    fi
    sleep 2
  done
  return 1
}

install_xray() {
  local mode="${1:-install}"
  XRAY_UPDATED=0

  if [[ -f "${XRAY_BIN}" && "${mode}" != "update" ]]; then
    msg "Xray 已存在，跳过下载"
    return 0
  fi

  local arch
  arch="$(get_arch)"
  if [[ -z "${arch}" ]]; then
    err "不支持的系统架构: $(uname -m)"
    return 1
  fi

  msg "获取 Xray 最新版本..."
  local release_json latest_ver
  if ! release_json="$(fetch_latest_release_json)"; then
    err "获取 Xray 版本失败（可能触发 GitHub API 限流，请稍后重试）"
    return 1
  fi
  latest_ver="$(jq -r '.tag_name // empty' <<< "${release_json}" 2>/dev/null || true)"

  if [[ -z "${latest_ver}" || "${latest_ver}" == "null" ]]; then
    err "获取 Xray 版本失败"
    return 1
  fi

  if [[ "${mode}" == "update" ]]; then
    local cur_ver
    cur_ver="$(xray_installed_version || true)"
    if [[ -n "${cur_ver}" && "v${cur_ver}" == "${latest_ver}" ]]; then
      msg "Xray 已是最新版本 (${latest_ver})"
      return 0
    fi
    msg "当前版本: ${cur_ver:-未知}，最新版本: ${latest_ver}"
  fi

  local zip_name="Xray-linux-${arch}.zip"
  local checksum_name="${zip_name}.dgst"
  local dl_url checksum_url api_digest

  dl_url="$(jq -r --arg name "${zip_name}" '.assets[]? | select(.name == $name) | .browser_download_url' <<< "${release_json}" 2>/dev/null | sed -n '1p')"
  checksum_url="$(jq -r --arg name "${checksum_name}" '.assets[]? | select(.name == $name) | .browser_download_url' <<< "${release_json}" 2>/dev/null | sed -n '1p')"
  api_digest="$(jq -r --arg name "${zip_name}" '.assets[]? | select(.name == $name) | .digest // empty' <<< "${release_json}" 2>/dev/null | sed -n '1p')"

  if [[ -z "${dl_url}" ]]; then
    err "未找到 Xray 安装包: ${zip_name}"
    return 1
  fi

  if [[ -z "${checksum_url}" && -z "$(normalize_sha256 "${api_digest}")" ]]; then
    err "未找到 Xray 校验文件: ${checksum_name}"
    return 1
  fi

  msg "下载 Xray ${latest_ver} (${arch})..."
  local tmp_zip tmp_checksum tmp_dir
  tmp_zip="$(mktemp /tmp/xray.XXXXXX.zip)"
  tmp_checksum="$(mktemp /tmp/xray.XXXXXX.dgst)"
  tmp_dir="$(mktemp -d /tmp/xray.XXXXXX)"

  if ! curl -fsSL --max-time 120 "${dl_url}" -o "${tmp_zip}"; then
    err "下载 Xray 失败"
    rm -rf "${tmp_zip}" "${tmp_checksum}" "${tmp_dir}"
    return 1
  fi

  if [[ -z "$(normalize_sha256 "${api_digest}")" ]] && ! curl -fsSL --max-time 30 "${checksum_url}" -o "${tmp_checksum}"; then
    err "下载 Xray 校验文件失败"
    rm -rf "${tmp_zip}" "${tmp_checksum}" "${tmp_dir}"
    return 1
  fi

  local expected_sha actual_sha
  expected_sha="$(normalize_sha256 "${api_digest}")"
  [[ -z "${expected_sha}" ]] && expected_sha="$(extract_sha256_from_file "${tmp_checksum}" "${zip_name}")"
  if [[ -z "${expected_sha}" ]]; then
    [[ -s "${tmp_checksum}" ]] && sed -n '1,5p' "${tmp_checksum}" 2>/dev/null || true
    err "无法从校验文件中提取 ${zip_name} 的 SHA256"
    rm -rf "${tmp_zip}" "${tmp_checksum}" "${tmp_dir}"
    return 1
  fi

  actual_sha="$(sha256_file "${tmp_zip}")" || {
    rm -rf "${tmp_zip}" "${tmp_checksum}" "${tmp_dir}"
    return 1
  }

  if [[ "${actual_sha}" != "${expected_sha}" ]]; then
    err "Xray 安装包校验失败"
    rm -rf "${tmp_zip}" "${tmp_checksum}" "${tmp_dir}"
    return 1
  fi

  if ! unzip -qo "${tmp_zip}" -d "${tmp_dir}" || [[ ! -f "${tmp_dir}/xray" ]]; then
    err "解压 Xray 安装包失败"
    rm -rf "${tmp_zip}" "${tmp_checksum}" "${tmp_dir}"
    return 1
  fi

  local bin_backup=""
  if [[ -f "${XRAY_BIN}" ]]; then
    bin_backup="${XRAY_BIN}.bak"
    cp -f "${XRAY_BIN}" "${bin_backup}"
  fi

  install -m 0755 "${tmp_dir}/xray" "${XRAY_BIN}"
  rm -rf "${tmp_zip}" "${tmp_checksum}" "${tmp_dir}"

  if [[ "${mode}" == "update" && -n "${bin_backup}" ]]; then
    if [[ -f "${CONFIG_FILE}" ]] && ! validate_xray_config >/dev/null 2>&1; then
      mv -f "${bin_backup}" "${XRAY_BIN}"
      err "新版本无法加载现有配置，已回滚到旧版本"
      return 1
    fi
    rm -f "${bin_backup}"
  fi

  XRAY_UPDATED=1
  msg "Xray ${latest_ver} 安装完成"
}

# ---- 更新 Xray 内核 ----
update_xray() {
  echo ""
  if [[ ! -f "${XRAY_BIN}" ]]; then
    warn "未安装 Xray，请先安装"
    press_any_key
    return
  fi

  if ! require_cmds curl unzip jq; then
    press_any_key
    return
  fi

  if install_xray update && [[ "${XRAY_UPDATED:-0}" -eq 1 ]]; then
    if systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
      systemctl restart "${SERVICE_NAME}" 2>/dev/null || true
      sleep 1
      if systemctl is-active --quiet "${SERVICE_NAME}"; then
        msg "✅ 服务已重启"
      else
        err "服务重启失败，请查看日志: journalctl -u ${SERVICE_NAME}"
      fi
    fi
  fi
  press_any_key
}

# ======================== 配置生成 ========================
write_user_data() {
  local port="$1" method="$2" pass="$3"
  local data_tmp="${DATA_FILE}.tmp.$$"

  mkdir -p "${INSTALL_DIR}"
  if ! jq -n \
    --argjson port "${port}" \
    --arg method "${method}" \
    --arg pass "${pass}" \
    '{port:$port,method:$method,pass:$pass}' > "${data_tmp}"; then
    rm -f "${data_tmp}"
    err "写入用户数据失败"
    return 1
  fi

  chmod 600 "${data_tmp}"
  mv -f "${data_tmp}" "${DATA_FILE}"
}

# 创建专用非 root 用户和组
ensure_run_user() {
  if ! getent group "${RUN_USER}" &>/dev/null; then
    groupadd --system "${RUN_USER}"
  fi
  if ! id -u "${RUN_USER}" &>/dev/null; then
    local nologin="/usr/sbin/nologin"
    [[ -x "${nologin}" ]] || nologin="/sbin/nologin"
    [[ -x "${nologin}" ]] || nologin="/bin/false"
    useradd --system --no-create-home --gid "${RUN_USER}" --shell "${nologin}" "${RUN_USER}"
  fi
}

# 设置配置/日志目录权限（密码所在文件仅 root 及服务用户可读）
apply_permissions() {
  ensure_run_user
  mkdir -p "${INSTALL_DIR}" "${LOG_DIR}"
  chown root:"${RUN_USER}" "${INSTALL_DIR}"
  chmod 750 "${INSTALL_DIR}"
  if [[ -f "${CONFIG_FILE}" ]]; then
    chown root:"${RUN_USER}" "${CONFIG_FILE}"
    chmod 640 "${CONFIG_FILE}"
  fi
  if [[ -f "${DATA_FILE}" ]]; then
    chown root:root "${DATA_FILE}"
    chmod 600 "${DATA_FILE}"
  fi
  chown -R "${RUN_USER}:${RUN_USER}" "${LOG_DIR}"
  chmod 750 "${LOG_DIR}"
  return 0
}

generate_config() {
  local port="$1" method="$2" pass="$3"
  local config_tmp="${CONFIG_FILE}.tmp.$$"
  local listen_addr="0.0.0.0"

  mkdir -p "${INSTALL_DIR}" "${LOG_DIR}"

  # 支持 IPv6 时使用双栈监听
  if ipv6_available; then
    listen_addr="::"
  fi

  if ! jq -n \
    --arg access "${LOG_DIR}/access.log" \
    --arg error_log "${LOG_DIR}/error.log" \
    --argjson port "${port}" \
    --argjson api_port "${XRAY_API_PORT}" \
    --arg method "${method}" \
    --arg pass "${pass}" \
    --arg listen "${listen_addr}" \
    '{
      log: {
        access: $access,
        error: $error_log,
        loglevel: "warning"
      },
      api: {
        tag: "api",
        services: [
          "StatsService"
        ]
      },
      policy: {
        system: {
          statsInboundUplink: true,
          statsInboundDownlink: true
        }
      },
      stats: {},
      inbounds: [
        {
          tag: "ss-in",
          port: $port,
          listen: $listen,
          protocol: "shadowsocks",
          settings: {
            method: $method,
            password: $pass,
            network: "tcp,udp"
          }
        },
        {
          tag: "api",
          port: $api_port,
          listen: "127.0.0.1",
          protocol: "dokodemo-door",
          settings: {
            rewriteAddress: "127.0.0.1"
          }
        }
      ],
      outbounds: [
        {
          tag: "direct",
          protocol: "freedom",
          settings: {}
        },
        {
          tag: "api",
          protocol: "freedom",
          settings: {}
        }
      ],
      routing: {
        rules: [
          {
            type: "field",
            inboundTag: [
              "api"
            ],
            outboundTag: "api"
          }
        ]
      }
    }' > "${config_tmp}"; then
    rm -f "${config_tmp}"
    err "生成配置文件失败"
    return 1
  fi

  mv -f "${config_tmp}" "${CONFIG_FILE}"

  if ! write_user_data "${port}" "${method}" "${pass}"; then
    return 1
  fi

  apply_permissions
  msg "配置文件已生成: ${CONFIG_FILE}"
}

validate_xray_config() {
  if [[ ! -x "${XRAY_BIN}" ]]; then
    err "未找到 Xray 可执行文件: ${XRAY_BIN}"
    return 1
  fi

  local output="" rc=0
  if id -u "${RUN_USER}" &>/dev/null && command -v runuser &>/dev/null; then
    output="$(runuser -u "${RUN_USER}" -- "${XRAY_BIN}" run -test -config "${CONFIG_FILE}" 2>&1)" || rc=$?
  elif id -u "${RUN_USER}" &>/dev/null && command -v su &>/dev/null; then
    output="$(su -s /bin/sh "${RUN_USER}" -c 'exec "$1" run -test -config "$2"' -- "${XRAY_BIN}" "${CONFIG_FILE}" 2>&1)" || rc=$?
  else
    output="$("${XRAY_BIN}" run -test -config "${CONFIG_FILE}" 2>&1)" || rc=$?
    if id -u "${RUN_USER}" &>/dev/null; then
      apply_permissions
    fi
  fi

  if (( rc != 0 )); then
    err "Xray 配置校验失败"
    [[ -n "${output}" ]] && echo "${output}"
    return 1
  fi

  return 0
}

# ======================== systemd 服务 ========================
create_service() {
  ensure_run_user
  cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=Xray Shadowsocks Proxy Service
Documentation=https://xtls.github.io
After=network.target nss-lookup.target

[Service]
Type=simple
User=${RUN_USER}
Group=${RUN_USER}
ExecStart=${XRAY_BIN} run -config ${CONFIG_FILE}
Restart=on-failure
RestartSec=5s
LimitNOFILE=65535
UMask=0027
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
ReadWritePaths=${LOG_DIR}

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "${SERVICE_FILE}"

  systemctl daemon-reload
  systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1

  # 日志轮转
  if [[ -d /etc/logrotate.d ]]; then
    cat > "${LOGROTATE_FILE}" <<EOF
${LOG_DIR}/*.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
EOF
    chmod 644 "${LOGROTATE_FILE}"
  fi

  msg "systemd 服务已创建"
}

# ======================== 防火墙 ========================
# ufw / firewalld 已接管时，不再直接操作 iptables，避免重复规则
firewall_managed() {
  if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    return 0
  fi
  if command -v firewall-cmd &>/dev/null && systemctl is-active --quiet firewalld; then
    return 0
  fi
  return 1
}

save_iptables_rules() {
  if command -v netfilter-persistent &>/dev/null; then
    netfilter-persistent save >/dev/null 2>&1 || true
  elif command -v service &>/dev/null && [[ -f /etc/sysconfig/iptables ]]; then
    service iptables save >/dev/null 2>&1 || true
  fi
}

open_firewall() {
  local port="$1"

  # ufw
  if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${port}/tcp" >/dev/null 2>&1 || true
    ufw allow "${port}/udp" >/dev/null 2>&1 || true
    msg "ufw 已放行端口 ${port}"
  fi

  # firewalld
  if command -v firewall-cmd &>/dev/null && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="${port}/udp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    msg "firewalld 已放行端口 ${port}"
  fi

  firewall_managed && return 0

  # iptables（兜底）
  if command -v iptables &>/dev/null; then
    iptables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null \
      || iptables -I INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || true
    iptables -C INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null \
      || iptables -I INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || true
  fi
  if command -v ip6tables &>/dev/null; then
    ip6tables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null \
      || ip6tables -I INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || true
    ip6tables -C INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null \
      || ip6tables -I INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || true
  fi
  save_iptables_rules
}

close_firewall() {
  local port="$1"
  [[ -z "${port}" ]] && return 0

  if command -v ufw &>/dev/null; then
    ufw --force delete allow "${port}/tcp" >/dev/null 2>&1 || true
    ufw --force delete allow "${port}/udp" >/dev/null 2>&1 || true
  fi

  if command -v firewall-cmd &>/dev/null && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --remove-port="${port}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --remove-port="${port}/udp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi

  if command -v iptables &>/dev/null; then
    iptables -D INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || true
    iptables -D INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || true
  fi
  if command -v ip6tables &>/dev/null; then
    ip6tables -D INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || true
    ip6tables -D INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || true
  fi
  save_iptables_rules
}

# ======================== 读取现有配置 ========================
load_user_data_from_config() {
  [[ -f "${CONFIG_FILE}" ]] || return 1

  CURRENT_PORT="$(jq -r '
    .inbounds[]?
    | select(.protocol == "shadowsocks" and (.tag == "ss-in" or (.settings.method? != null)))
    | .port // empty
  ' "${CONFIG_FILE}" 2>/dev/null | sed -n '1p' || true)"
  CURRENT_METHOD="$(jq -r '
    .inbounds[]?
    | select(.protocol == "shadowsocks" and (.tag == "ss-in" or (.settings.method? != null)))
    | .settings.method // empty
  ' "${CONFIG_FILE}" 2>/dev/null | sed -n '1p' || true)"
  CURRENT_PASS="$(jq -r '
    .inbounds[]?
    | select(.protocol == "shadowsocks" and (.tag == "ss-in" or (.settings.method? != null)))
    | .settings.password // empty
  ' "${CONFIG_FILE}" 2>/dev/null | sed -n '1p' || true)"

  if [[ -z "${CURRENT_PORT}" || -z "${CURRENT_METHOD}" || -z "${CURRENT_PASS}" ]]; then
    CURRENT_PORT=""
    CURRENT_METHOD=""
    CURRENT_PASS=""
    return 1
  fi

  if ! [[ "${CURRENT_PORT}" =~ ^[0-9]+$ ]]; then
    CURRENT_PORT=""
    CURRENT_METHOD=""
    CURRENT_PASS=""
    return 1
  fi

  if write_user_data "${CURRENT_PORT}" "${CURRENT_METHOD}" "${CURRENT_PASS}" 2>/dev/null; then
    msg "已从 ${CONFIG_FILE} 恢复用户数据记录"
  else
    warn "已从配置文件读取连接信息，但无法重建用户数据文件"
  fi

  return 0
}

load_user_data() {
  CURRENT_PORT=""
  CURRENT_METHOD=""
  CURRENT_PASS=""

  if [[ ! -f "${DATA_FILE}" ]]; then
    load_user_data_from_config
    return $?
  fi

  CURRENT_PORT="$(jq -r '.port // empty' "${DATA_FILE}" 2>/dev/null || true)"
  CURRENT_METHOD="$(jq -r '.method // empty' "${DATA_FILE}" 2>/dev/null || true)"
  CURRENT_PASS="$(jq -r '.pass // empty' "${DATA_FILE}" 2>/dev/null || true)"

  if [[ -z "${CURRENT_PORT}" || -z "${CURRENT_METHOD}" || -z "${CURRENT_PASS}" ]]; then
    warn "用户数据文件损坏或缺少必要字段: ${DATA_FILE}"
    CURRENT_PORT=""
    CURRENT_METHOD=""
    CURRENT_PASS=""
    load_user_data_from_config
    return $?
  fi

  return 0
}

# ======================== 核心功能 ========================

# ---- 安装 ----
install_proxy() {
  echo ""
  msg "========== 安装 Shadowsocks 代理 =========="

  # 如果已安装，询问是否重装
  if [[ -f "${XRAY_BIN}" && -f "${CONFIG_FILE}" ]]; then
    warn "检测到已安装，继续将覆盖现有配置"
    read -rp "是否继续？[y/N]: " yn
    [[ "${yn,,}" != "y" ]] && return 0
  fi

  install_deps || { press_any_key; return; }
  install_xray || { press_any_key; return; }

  echo ""
  read -rp "设置端口 (留空随机): " input_port
  local port="${input_port:-$(random_port)}"

  local method
  if ! method="$(select_method "${DEFAULT_METHOD}")"; then
    press_any_key
    return
  fi

  local input_pass pass
  if is_ss2022_method "${method}"; then
    local key_bytes
    key_bytes="$(ss2022_key_bytes "${method}")"
    read -rsp "设置密钥 (${key_bytes} 字节 Base64，留空自动生成，输入不回显): " input_pass
  else
    read -rsp "设置密码 (留空自动生成，输入不回显): " input_pass
  fi
  echo ""
  pass="${input_pass:-$(generate_password_for_method "${method}")}"

  local cur_port=""
  if load_user_data; then
    cur_port="${CURRENT_PORT}"
  fi

  if ! validate_port "${port}" \
    || ! check_port_available "${port}" "${cur_port}" \
    || ! validate_method "${method}" \
    || ! validate_password_for_method "${method}" "${pass}"; then
    press_any_key
    return
  fi

  local config_backup="" data_backup=""
  if [[ -f "${CONFIG_FILE}" ]]; then
    config_backup="${CONFIG_FILE}.bak.$$"
    cp -pf "${CONFIG_FILE}" "${config_backup}"
  fi
  if [[ -f "${DATA_FILE}" ]]; then
    data_backup="${DATA_FILE}.bak.$$"
    cp -pf "${DATA_FILE}" "${data_backup}"
  fi

  if ! generate_config "${port}" "${method}" "${pass}"; then
    restore_config_backups "${config_backup}" "${data_backup}"
    press_any_key
    return
  fi

  if ! validate_xray_config; then
    restore_config_backups "${config_backup}" "${data_backup}"
    press_any_key
    return
  fi

  rm -f "${config_backup}" "${data_backup}"

  create_service

  if ! systemctl restart "${SERVICE_NAME}"; then
    err "服务启动失败，请查看日志: journalctl -u ${SERVICE_NAME}"
    press_any_key
    return
  fi

  sleep 1

  if systemctl is-active --quiet "${SERVICE_NAME}"; then
    if [[ -n "${cur_port}" && "${cur_port}" != "${port}" ]]; then
      close_firewall "${cur_port}"
    fi
    open_firewall "${port}"
    msg "✅ Shadowsocks 代理安装并启动成功！"
    echo ""
    show_connection_info "${port}" "${method}" "${pass}"
  else
    err "服务启动失败，请查看日志: journalctl -u ${SERVICE_NAME}"
  fi

  press_any_key
}

# ---- 启动 ----
start_service() {
  if ! systemctl is-enabled --quiet "${SERVICE_NAME}" 2>/dev/null; then
    warn "服务未安装，请先安装"
    press_any_key
    return
  fi
  systemctl start "${SERVICE_NAME}"
  sleep 1
  if systemctl is-active --quiet "${SERVICE_NAME}"; then
    msg "✅ 服务已启动"
  else
    err "启动失败"
  fi
  press_any_key
}

# ---- 停止 ----
stop_service() {
  systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
  msg "✅ 服务已停止"
  press_any_key
}

# ---- 重启 ----
restart_service() {
  systemctl restart "${SERVICE_NAME}" 2>/dev/null || true
  sleep 1
  if systemctl is-active --quiet "${SERVICE_NAME}"; then
    msg "✅ 服务已重启"
  else
    err "重启失败"
  fi
  press_any_key
}

# ---- 状态 ----
show_status() {
  echo ""
  if systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
    echo -e "  服务状态: ${GREEN}● 运行中${NC}"
  else
    echo -e "  服务状态: ${RED}● 已停止${NC}"
  fi
  echo ""
  systemctl status "${SERVICE_NAME}" --no-pager 2>/dev/null || warn "服务未安装"
  press_any_key
}

# ---- 连接信息 ----
show_connection_info() {
  local port="${1:-}" method="${2:-}" pass="${3:-}"

  if [[ -z "${port}" ]]; then
    if load_user_data; then
      port="${CURRENT_PORT}"
      method="${CURRENT_METHOD}"
      pass="${CURRENT_PASS}"
    else
      warn "未找到配置信息，请先安装"
      return
    fi
  fi

  local ip host ss_b64 ss_url_b64 ss_url_sip022=""
  ip="$(get_public_ip)"
  [[ -z "${ip}" ]] && ip="<服务器IP>"
  host="$(format_host_for_url "${ip}")"

  ss_b64="$(base64url_encode "${method}:${pass}")"
  ss_url_b64="ss://${ss_b64}@${host}:${port}#Shadowsocks"
  if is_ss2022_method "${method}"; then
    ss_url_sip022="ss://${method}:$(url_encode "${pass}")@${host}:${port}#Shadowsocks"
  fi

  echo -e "${CYAN}${BOLD}"
  echo "  ╔══════════════════════════════════════════════╗"
  echo "  ║        Shadowsocks 代理连接信息              ║"
  echo "  ╠══════════════════════════════════════════════╣"
  echo -e "  ║  地址:     ${ip}"
  echo -e "  ║  端口:     ${port}"
  echo -e "  ║  加密方式: ${method}"
  echo -e "  ║  密码:     ${pass}"
  echo -e "  ║  传输协议: TCP + UDP"
  echo "  ╠══════════════════════════════════════════════╣"
  if [[ -n "${ss_url_sip022}" ]]; then
    echo -e "  ║  SIP022 链接: ${ss_url_sip022}"
    echo -e "  ║  Base64 链接: ${ss_url_b64}"
  else
    echo -e "  ║  SS 链接:     ${ss_url_b64}"
  fi
  echo "  ╚══════════════════════════════════════════════╝"
  echo -e "${NC}"

  if is_ss2022_method "${method}"; then
    echo -e "  ${YELLOW}提示:${NC} Shadowsocks 2022 要求客户端与服务端系统时间误差不超过 30 秒。"
  fi
}

show_info() {
  echo ""
  show_connection_info
  press_any_key
}

# ---- 流量统计 ----
config_has_traffic_stats() {
  [[ -f "${CONFIG_FILE}" ]] || return 1

  jq -e --argjson api_port "${XRAY_API_PORT}" '
    (.stats? | type == "object")
    and (.api?.tag == "api")
    and (any(.api?.services[]?; . == "StatsService"))
    and (any(.inbounds[]?; .tag == "api" and .listen == "127.0.0.1" and .port == $api_port))
    and (any(.routing?.rules[]?; .outboundTag == "api"))
    and (.policy?.system?.statsInboundUplink == true)
    and (.policy?.system?.statsInboundDownlink == true)
  ' "${CONFIG_FILE}" >/dev/null 2>&1
}

enable_traffic_stats_for_existing_config() {
  if config_has_traffic_stats; then
    return 0
  fi

  warn "当前配置未启用流量统计，需要更新配置并重启服务。"
  if ! load_user_data; then
    warn "无法读取现有端口、加密方式和密码，请先重新安装或修改配置。"
    return 1
  fi

  if [[ "${CLI_MODE:-0}" -eq 1 ]]; then
    warn "非交互模式下不会自动修改配置，请运行 ssproxy 并通过菜单启用流量统计。"
    return 1
  fi

  read -rp "是否立即启用流量统计？[y/N]: " yn
  [[ "${yn,,}" == "y" ]] || return 1

  local config_backup=""
  local data_backup=""
  if [[ -f "${CONFIG_FILE}" ]]; then
    config_backup="${CONFIG_FILE}.bak.$$"
    cp -pf "${CONFIG_FILE}" "${config_backup}"
  fi
  if [[ -f "${DATA_FILE}" ]]; then
    data_backup="${DATA_FILE}.bak.$$"
    cp -pf "${DATA_FILE}" "${data_backup}"
  fi

  if ! generate_config "${CURRENT_PORT}" "${CURRENT_METHOD}" "${CURRENT_PASS}"; then
    restore_config_backups "${config_backup}" "${data_backup}"
    return 1
  fi

  if ! validate_xray_config; then
    restore_config_backups "${config_backup}" "${data_backup}"
    return 1
  fi

  if systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
    if ! systemctl restart "${SERVICE_NAME}" 2>/dev/null; then
      restore_config_backups "${config_backup}" "${data_backup}"
      systemctl restart "${SERVICE_NAME}" 2>/dev/null || true
      err "启用流量统计失败，已恢复原配置。"
      return 1
    fi

    sleep 1
    if ! systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
      restore_config_backups "${config_backup}" "${data_backup}"
      systemctl restart "${SERVICE_NAME}" 2>/dev/null || true
      err "启用流量统计后服务未能正常运行，已恢复原配置。"
      return 1
    fi
  fi

  rm -f "${config_backup}" "${data_backup}"
  msg "流量统计已启用"
  return 0
}

query_traffic_stats() {
  "${XRAY_BIN}" api statsquery \
    --server="127.0.0.1:${XRAY_API_PORT}" 2>/dev/null
}

stat_value_from_output() {
  local output="$1" stat_name="$2"
  local value=""

  if command -v jq &>/dev/null; then
    value="$(jq -r --arg name "${stat_name}" '.stat[]? | select(.name == $name) | .value // empty' <<< "${output}" 2>/dev/null | sed -n '1p' || true)"
    if [[ "${value}" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "${value}"
      return 0
    fi
  fi

  awk -v target="${stat_name}" '
    function extract_val(text, val) {
      if (match(text, /"?value"?[[:space:]]*:[[:space:]]*"?[0-9]+/)) {
        val = substr(text, RSTART, RLENGTH)
        sub(/^.*:[[:space:]]*"?/, "", val)
        print val + 0
        exit
      }
    }

    {
      pos = index($0, target)
      if (pos > 0 && $0 ~ /"?name"?[[:space:]]*:/) {
        rest = substr($0, pos + length(target))
        if (match(rest, /}/)) {
          # 单行对象（如压缩 JSON），只截断到当前对象结尾，避免串到下一项
          rest = substr(rest, 1, RSTART - 1)
          extract_val(rest)
          exit
        }
        extract_val(rest)
        found = 1
        next
      }
      if (found) {
        if ($0 ~ /}/ || $0 ~ /"?name"?[[:space:]]*:/) {
          exit
        }
        extract_val($0)
      }
    }
  ' <<< "${output}"
}

show_traffic_stats() {
  echo ""

  if [[ ! -x "${XRAY_BIN}" || ! -f "${CONFIG_FILE}" ]]; then
    warn "未找到 Xray 配置，请先安装 Shadowsocks 代理。"
    press_any_key
    return
  fi

  if ! enable_traffic_stats_for_existing_config; then
    press_any_key
    return
  fi

  if ! systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
    warn "服务未运行，启动服务后才能读取流量统计。"
    press_any_key
    return
  fi

  local output=""
  if ! output="$(query_traffic_stats)"; then
    err "读取流量统计失败，请确认 Xray Stats API 正常运行。"
    press_any_key
    return
  fi

  local uplink downlink total uptime_seconds uptime_text
  uplink="$(stat_value_from_output "${output}" "inbound>>>ss-in>>>traffic>>>uplink")"
  downlink="$(stat_value_from_output "${output}" "inbound>>>ss-in>>>traffic>>>downlink")"
  uplink="${uplink:-0}"
  downlink="${downlink:-0}"
  total=$(( uplink + downlink ))
  uptime_seconds="$(get_service_uptime_seconds || true)"
  if [[ -n "${uptime_seconds}" ]]; then
    uptime_text="$(format_duration "${uptime_seconds}")"
  else
    uptime_text="未知"
  fi

  echo -e "${CYAN}${BOLD}"
  echo "  ╔══════════════════════════════════════════════╗"
  echo "  ║            Shadowsocks 流量统计              ║"
  echo "  ╚══════════════════════════════════════════════╝"
  echo -e "${NC}"
  echo "  统计范围: 当前服务运行期间"
  echo "  已运行时间: ${uptime_text}"
  echo ""
  echo "  上行流量: $(format_bytes "${uplink}") (${uplink} B)"
  echo "  下行流量: $(format_bytes "${downlink}") (${downlink} B)"
  echo "  总计流量: $(format_bytes "${total}") (${total} B)"

  press_any_key
}

# ---- 修改配置 ----
modify_config() {
  echo ""
  if ! load_user_data; then
    warn "未找到现有配置，请先安装"
    press_any_key
    return
  fi

  echo "  当前配置:"
  echo "    端口:     ${CURRENT_PORT}"
  echo "    加密方式: ${CURRENT_METHOD}"
  echo "    密码:     ********（留空不变；可在「查看连接信息」中查看）"
  echo ""

  read -rp "新端口 (留空不变): " new_port
  local port="${new_port:-${CURRENT_PORT}}"

  local method
  if ! method="$(select_method "${CURRENT_METHOD}" "留空保持 ${CURRENT_METHOD}")"; then
    press_any_key
    return
  fi

  local new_pass pass need_regen=0
  if ! is_password_compatible_with_method "${method}" "${CURRENT_PASS}"; then
    need_regen=1
    warn "加密方式已变更为 ${method}，原密码格式/长度不兼容，留空将自动生成匹配的新密钥"
    if is_ss2022_method "${method}"; then
      local key_bytes
      key_bytes="$(ss2022_key_bytes "${method}")"
      read -rsp "新密钥 (${key_bytes} 字节 Base64，留空自动生成，输入不回显): " new_pass
    else
      read -rsp "新密码 (留空自动生成，输入不回显): " new_pass
    fi
  else
    read -rsp "新密码 (留空不变，输入 auto 重新随机生成，输入不回显): " new_pass
  fi
  echo ""

  if [[ -z "${new_pass}" ]]; then
    if (( need_regen == 1 )); then
      pass="$(generate_password_for_method "${method}")"
    else
      pass="${CURRENT_PASS}"
    fi
  elif [[ "${new_pass,,}" == "auto" ]]; then
    pass="$(generate_password_for_method "${method}")"
  else
    pass="${new_pass}"
  fi

  if ! validate_port "${port}" \
    || ! check_port_available "${port}" "${CURRENT_PORT}" \
    || ! validate_method "${method}" \
    || ! validate_password_for_method "${method}" "${pass}"; then
    press_any_key
    return
  fi

  local config_backup=""
  local data_backup=""
  local service_backup=""
  if [[ -f "${CONFIG_FILE}" ]]; then
    config_backup="${CONFIG_FILE}.bak.$$"
    cp -pf "${CONFIG_FILE}" "${config_backup}"
  fi
  if [[ -f "${DATA_FILE}" ]]; then
    data_backup="${DATA_FILE}.bak.$$"
    cp -pf "${DATA_FILE}" "${data_backup}"
  fi
  if [[ -f "${SERVICE_FILE}" ]]; then
    service_backup="${SERVICE_FILE}.bak.$$"
    cp -pf "${SERVICE_FILE}" "${service_backup}"
  fi

  if ! generate_config "${port}" "${method}" "${pass}"; then
    restore_config_backups "${config_backup}" "${data_backup}" "${service_backup}"
    press_any_key
    return
  fi

  if ! validate_xray_config; then
    restore_config_backups "${config_backup}" "${data_backup}" "${service_backup}"
    press_any_key
    return
  fi

  create_service >/dev/null

  if ! systemctl restart "${SERVICE_NAME}" 2>/dev/null; then
    restore_config_backups "${config_backup}" "${data_backup}" "${service_backup}"
    systemctl restart "${SERVICE_NAME}" 2>/dev/null || true
    err "重启失败，已恢复旧配置"
    press_any_key
    return
  fi

  sleep 1
  if systemctl is-active --quiet "${SERVICE_NAME}"; then
    if [[ "${port}" != "${CURRENT_PORT}" ]]; then
      open_firewall "${port}"
      close_firewall "${CURRENT_PORT}"
    fi
    rm -f "${config_backup}" "${data_backup}" "${service_backup}"
    msg "✅ 配置已更新并重启成功"
    echo ""
    show_connection_info "${port}" "${method}" "${pass}"
  else
    restore_config_backups "${config_backup}" "${data_backup}" "${service_backup}"
    systemctl restart "${SERVICE_NAME}" 2>/dev/null || true
    err "重启失败，已恢复旧配置"
  fi

  press_any_key
}

# ---- 更新脚本 ----
update_script() {
  echo ""
  msg "正在检查更新..."
  local tmp
  tmp="$(mktemp /tmp/ss_update.XXXXXX)"

  if curl -fsL --max-time 15 "${SCRIPT_URL}?t=$(date +%s)" -o "${tmp}" 2>/dev/null; then
    if validate_script_file "${tmp}" && verify_script_checksum "${tmp}"; then
      local new_ver new_sha cur_sha=""
      new_ver="$(sed -n 's/^SCRIPT_VERSION="\(.*\)"$/\1/p' "${tmp}" | sed -n '1p')"
      new_sha="$(sha256_file "${tmp}" || true)"
      [[ -f "${SCRIPT_PATH}" ]] && cur_sha="$(sha256_file "${SCRIPT_PATH}" || true)"

      if [[ -n "${new_sha}" && "${new_sha}" == "${cur_sha}" ]]; then
        rm -f "${tmp}"
        msg "脚本已是最新版本 (${SCRIPT_VERSION})"
        press_any_key
        return
      fi

      msg "当前版本: ${SCRIPT_VERSION}，远程版本: ${new_ver:-未知}"
      install -m 0755 "${tmp}" "${SCRIPT_PATH}"
      rm -f "${tmp}"
      if [[ "${CLI_MODE:-0}" -eq 1 ]]; then
        msg "✅ 更新成功 (${new_ver:-未知})"
        return
      fi
      msg "✅ 更新成功，即将重新加载..."
      sleep 1
      exec "${SCRIPT_PATH}"
    else
      rm -f "${tmp}"
      err "下载的文件校验失败，更新已取消"
    fi
  else
    err "下载失败，请检查网络连接"
  fi

  press_any_key
}

# 检查是否有其它 systemd 服务引用共享的 Xray 二进制（例如 xray-socks）
other_service_uses_xray() {
  local unit
  shopt -s nullglob
  for unit in /etc/systemd/system/*.service; do
    [[ "${unit}" == "${SERVICE_FILE}" ]] && continue
    if grep -qF "${XRAY_BIN}" "${unit}" 2>/dev/null; then
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

# ---- 完整卸载 ----
full_uninstall() {
  echo ""
  echo -e "${RED}${BOLD}"
  echo "  ╔══════════════════════════════════════════════╗"
  echo "  ║            ⚠️  完整卸载警告                   ║"
  echo "  ╠══════════════════════════════════════════════╣"
  echo "  ║  将执行以下操作:                             ║"
  echo "  ║    1. 停止并删除代理服务                     ║"
  echo "  ║    2. 删除 Xray 程序文件(无其它服务共用时)   ║"
  echo "  ║    3. 删除所有配置和日志                     ║"
  echo "  ║    4. 清理防火墙规则                         ║"
  echo "  ║    5. 删除快捷命令 ssproxy                   ║"
  echo "  ║    6. 保留系统依赖包(curl/jq/unzip)          ║"
  echo "  ╚══════════════════════════════════════════════╝"
  echo -e "${NC}"

  read -rp "确认完整卸载？输入 YES 继续: " confirm
  if [[ "${confirm}" != "YES" ]]; then
    msg "已取消卸载"
    press_any_key
    return
  fi

  msg "开始卸载..."

  # 1. 读取端口用于清理防火墙
  local saved_port=""
  if load_user_data; then
    saved_port="${CURRENT_PORT}"
  fi

  # 2. 停止并禁用服务
  if systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
    systemctl stop "${SERVICE_NAME}" 2>/dev/null
    msg "  ✔ 已停止服务: ${SERVICE_NAME}"
  fi
  if systemctl is-enabled --quiet "${SERVICE_NAME}" 2>/dev/null; then
    systemctl disable "${SERVICE_NAME}" 2>/dev/null
    msg "  ✔ 已禁用服务: ${SERVICE_NAME}"
  fi
  if [[ -f "${SERVICE_FILE}" ]]; then
    rm -f "${SERVICE_FILE}"
    msg "  ✔ 已删除服务文件: ${SERVICE_FILE}"
  fi
  systemctl daemon-reload 2>/dev/null

  # 3. 删除 Xray 二进制（若有其它如 xray-socks 共用则保留）
  if [[ -f "${XRAY_BIN}" ]]; then
    if other_service_uses_xray; then
      warn "  ⓘ 检测到其他 systemd 服务正在使用 ${XRAY_BIN}，已保留程序文件"
    else
      rm -f "${XRAY_BIN}"
      msg "  ✔ 已删除程序: ${XRAY_BIN}"
    fi
  fi

  # 4. 删除配置和日志目录（路径为固定常量，先做非空检查）
  local dirs=("${INSTALL_DIR}" "${LOG_DIR}")
  for d in "${dirs[@]}"; do
    if [[ -n "${d}" && "${d}" != "/" && -d "${d}" ]]; then
      rm -rf "${d}"
      msg "  ✔ 已删除目录: ${d}"
    fi
  done

  rm -f "${LOGROTATE_FILE}" "${XRAY_BIN}.bak"
  if id -u "${RUN_USER}" &>/dev/null; then
    userdel "${RUN_USER}" 2>/dev/null || true
    msg "  ✔ 已删除用户: ${RUN_USER}"
  fi
  if getent group "${RUN_USER}" &>/dev/null; then
    groupdel "${RUN_USER}" 2>/dev/null || true
  fi

  # 5. 清理防火墙
  if [[ -n "${saved_port}" ]]; then
    close_firewall "${saved_port}"
    msg "  ✔ 已清理防火墙规则: 端口 ${saved_port}"
  fi

  # 6. 删除快捷命令（脚本自身）
  # 先判断当前是否从 SCRIPT_PATH 运行，是的话最后删
  local self_path=""
  self_path="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"

  if [[ -f "${SCRIPT_PATH}" ]]; then
    rm -f "${SCRIPT_PATH}"
    msg "  ✔ 已删除快捷命令: ${SCRIPT_PATH}"
  fi

  # 如果用户用本地脚本跑的，也提示
  if [[ -n "${self_path}" && -f "${self_path}" && "${self_path}" != "${SCRIPT_PATH}" ]]; then
    echo ""
    warn "当前脚本文件: ${self_path}"
    read -rp "  是否也删除此文件？[y/N]: " del_self
    if [[ "${del_self,,}" == "y" ]]; then
      rm -f "${self_path}"
      msg "  ✔ 已删除: ${self_path}"
    fi
  fi

  echo ""
  echo -e "${GREEN}${BOLD}"
  echo "  ╔══════════════════════════════════════════════╗"
  echo "  ║       ✅ 卸载完成（依赖包未删除）            ║"
  echo "  ╚══════════════════════════════════════════════╝"
  echo -e "${NC}"

  exit 0
}

# ======================== 菜单 ========================
show_menu() {
  if [[ -t 1 && -n "${TERM:-}" ]]; then
    clear 2>/dev/null || true
  fi

  # 服务状态
  local status_text
  if systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null; then
    status_text="${GREEN}● 运行中${NC}"
  elif [[ -f "${SERVICE_FILE}" ]]; then
    status_text="${RED}● 已停止${NC}"
  else
    status_text="${YELLOW}● 未安装${NC}"
  fi

  echo -e "${CYAN}${BOLD}"
  echo "  ╔══════════════════════════════════════════════╗"
  echo "  ║       Shadowsocks 代理管理面板               ║"
  echo "  ╚══════════════════════════════════════════════╝"
  echo -e "${NC}"
  echo -e "  当前状态: ${status_text}"
  echo ""
  echo -e "  ${BOLD}── 代理管理 ──────────────────────────${NC}"
  echo "  1) 安装 Shadowsocks 代理"
  echo "  2) 启动服务"
  echo "  3) 停止服务"
  echo "  4) 重启服务"
  echo ""
  echo -e "  ${BOLD}── 信息查看 ──────────────────────────${NC}"
  echo "  5) 查看服务状态"
  echo "  6) 查看连接信息"
  echo "  7) 查看流量统计"
  echo ""
  echo -e "  ${BOLD}── 配置维护 ──────────────────────────${NC}"
  echo "  8) 修改配置 (端口/加密方式/密码)"
  echo "  9) 更新脚本"
  echo "  10) 完整卸载"
  echo "  11) 更新 Xray 内核"
  echo ""
  echo "  0) 退出"
  echo ""
  read -rp "  请选择 [0-11]: " choice

  case "${choice}" in
    1) install_proxy   ;;
    2) start_service   ;;
    3) stop_service    ;;
    4) restart_service ;;
    5) show_status     ;;
    6) show_info       ;;
    7) show_traffic_stats ;;
    8) modify_config   ;;
    9) update_script   ;;
    10) full_uninstall ;;
    11) update_xray    ;;
    0) echo ""; msg "再见！"; exit 0 ;;
    *) warn "无效选项，已退出管理面板"; exit 1 ;;
  esac
}

# ======================== 主入口 ========================
main() {
  local cmd="${1:-}"
  case "${cmd}" in
    -v|--version) echo "ss.sh ${SCRIPT_VERSION}"; exit 0 ;;
    ""|start|stop|restart|status|info|stats|update|update-xray) ;;
    *) err "未知参数: ${cmd} (可用: start|stop|restart|status|info|stats|update|update-xray|--version)"; exit 1 ;;
  esac

  check_root
  check_os
  install_self_cmd

  # 非交互子命令（便于自动化）
  case "${cmd}" in
    start)       CLI_MODE=1; start_service;      exit 0 ;;
    stop)        CLI_MODE=1; stop_service;       exit 0 ;;
    restart)     CLI_MODE=1; restart_service;    exit 0 ;;
    status)      CLI_MODE=1; show_status;        exit 0 ;;
    info)        CLI_MODE=1; show_info;          exit 0 ;;
    stats)       CLI_MODE=1; show_traffic_stats; exit 0 ;;
    update)      CLI_MODE=1; update_script;      exit 0 ;;
    update-xray) CLI_MODE=1; update_xray;        exit 0 ;;
  esac

  while true; do
    show_menu
  done
}

main "$@"
