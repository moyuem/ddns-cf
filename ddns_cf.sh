#!/usr/bin/env bash
set -euo pipefail

SCRIPT_VERSION="2.0.0"
DDNS_CF_SCRIPT_ID="moyuem/ddns-cf"
SCRIPT_URL="https://raw.githubusercontent.com/moyuem/ddns-cf/main/ddns_cf.sh"
SCRIPT_SHA_URL="${SCRIPT_URL}.sha256"
CONFIG_FILE="${DDNS_CF_CONFIG:-$HOME/.ddns_cf.conf}"
LOG_FILE="${DDNS_CF_LOG:-$HOME/ddns_cf.log}"
LOCK_FILE="${DDNS_CF_LOCK:-$HOME/.ddns_cf.lock}"
LOG_MAX_BYTES=$((1024 * 1024))
INSTALLED_SCRIPT_PATH=""
ORIGINAL_ARGC=$#
FORCE=false
SETUP=false
RUN_ONLY=false
MENU=false
REPAIR=false
UNINSTALL=false
DID_SETUP=false
CF_HTTP_CODE=""
CF_API_BODY=""
CF_AUTH_HEADERS=()

usage() {
    cat <<EOF
用法: $0 [选项]

选项:
  --setup      进入交互式配置，并自动安装或更新定时任务
  --run        只运行 DDNS 更新，不进入交互式配置
  --menu       打开菜单页
  --repair     修复已安装的 ddns 命令和定时任务，不修改现有配置
  --force      即使公网 IP 没有变化也强制更新 DNS
  --uninstall  卸载 ddns 命令、定时任务、配置与缓存文件
  -v,--version 显示版本号
  -h,--help    显示帮助

首次运行会自动进入交互式配置，不需要使用 vim/nano 编辑配置文件。
配置完成后会尝试安装 ddns 快捷命令，以后输入 ddns 即可打开菜单页。
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --setup)
            SETUP=true
            ;;
        --run)
            RUN_ONLY=true
            ;;
        --menu)
            MENU=true
            ;;
        --repair)
            REPAIR=true
            ;;
        --force)
            FORCE=true
            ;;
        --uninstall)
            UNINSTALL=true
            ;;
        -v|--version)
            echo "ddns_cf.sh ${SCRIPT_VERSION}"
            exit 0
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "未知参数: $1"
            usage
            exit 1
            ;;
    esac
    shift
done

if [ "$ORIGINAL_ARGC" -eq 0 ] && [ "$(basename "$0")" = "ddns" ]; then
    MENU=true
fi

# ======================== 通用工具 ========================
trim_whitespace() {
    local value="${1:-}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

shell_quote() {
    local value="$1"
    printf "'%s'" "${value//\'/\'\\\'\'}"
}

sha256_text() {
    local text="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s' "$text" | sha256sum | awk '{print tolower($1)}'
        return 0
    fi
    if command -v shasum >/dev/null 2>&1; then
        printf '%s' "$text" | shasum -a 256 | awk '{print tolower($1)}'
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$text"
        return 0
    fi
    return 1
}

sha256_file() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print tolower($1)}'
        return 0
    fi
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print tolower($1)}'
        return 0
    fi
    echo "未找到 sha256sum 或 shasum，无法校验文件完整性。" >&2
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
    if [[ "$value" =~ ^[0-9a-f]{64}$ ]]; then
        printf '%s\n' "$value"
    fi
}

extract_sha256_from_file() {
    local checksum_file="$1" target_name="$2"
    local target_lower="${target_name,,}"
    local line lower normalized candidates token

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        lower="${line,,}"
        normalized=$(normalize_sha256 "$lower")
        if [ -n "$normalized" ]; then
            printf '%s\n' "$normalized"
            return 0
        fi
        if [[ "$lower" == *"$target_lower"* || "$lower" == sha* ]]; then
            candidates=$(printf '%s' "$lower" | tr -c '0-9a-f' ' ')
            for token in $candidates; do
                if [[ "$token" =~ ^[0-9a-f]{64}$ ]]; then
                    printf '%s\n' "$token"
                    return 0
                fi
            done
        fi
    done < "$checksum_file"
    return 1
}

verify_script_checksum() {
    local script_path="$1" sha_file expected actual

    sha_file=$(mktemp)
    if ! curl -fsSL --connect-timeout 10 --max-time 20 "${SCRIPT_SHA_URL}?t=$(date +%s)" -o "$sha_file" 2>/dev/null; then
        rm -f "$sha_file"
        echo "无法获取校验文件: $SCRIPT_SHA_URL" >&2
        return 1
    fi

    expected=$(extract_sha256_from_file "$sha_file" "ddns_cf.sh" || true)
    rm -f "$sha_file"
    if [ -z "$expected" ]; then
        echo "校验文件格式无效。" >&2
        return 1
    fi

    actual=$(sha256_file "$script_path") || return 1
    if [ "$actual" != "$expected" ]; then
        echo "脚本 SHA256 校验失败 (期望 $expected, 实际 $actual)" >&2
        return 1
    fi
    return 0
}

script_path() {
    local source_path dir base
    source_path="${BASH_SOURCE[0]:-}"

    if command -v realpath >/dev/null 2>&1; then
        realpath "$source_path"
        return
    fi

    dir=$(cd "$(dirname "$source_path")" && pwd)
    base=$(basename "$source_path")
    printf '%s/%s\n' "$dir" "$base"
}

is_regular_script() {
    [ -n "${BASH_SOURCE[0]:-}" ] \
        && [ -f "${BASH_SOURCE[0]}" ] \
        && [ -r "${BASH_SOURCE[0]}" ]
}

is_managed_ddns_target() {
    local file="$1"
    [ -r "$file" ] || return 1

    grep -q "DDNS_CF_SCRIPT_ID=\"$DDNS_CF_SCRIPT_ID\"" "$file" 2>/dev/null \
        || { grep -q 'ddns_cf.sh auto schedule' "$file" && grep -q 'CFZONE_NAME=' "$file"; }
}

ensure_json_tool() {
    if command -v jq >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1; then
        return 0
    fi
    echo "未找到 jq 或 python3，无法安全解析 Cloudflare JSON 响应。请先安装 jq（例如: apt install -y jq）。" >&2
    return 1
}

json_success() {
    local body="$1"
    if command -v jq >/dev/null 2>&1; then
        jq -e '.success == true' >/dev/null 2>&1 <<< "$body"
        return $?
    fi
    python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if d.get("success") is True else 1)' 2>/dev/null <<< "$body"
}

json_first_id() {
    local body="$1" expected_name="${2:-}" expected_type="${3:-}"
    if command -v jq >/dev/null 2>&1; then
        jq -r --arg name "$expected_name" --arg rtype "$expected_type" '
            .result[]?
            | select(($name == "" or (.name // "" | ascii_downcase) == ($name | ascii_downcase)))
            | select(($rtype == "" or (.type // "") == $rtype))
            | .id // empty
        ' 2>/dev/null <<< "$body" | sed -n '1p'
        return 0
    fi
    python3 -c '
import json, sys
name, rtype = sys.argv[1].lower(), sys.argv[2]
data = json.loads(sys.stdin.read())
for item in (data.get("result") or []):
    if name and (item.get("name") or "").lower() != name:
        continue
    if rtype and (item.get("type") or "") != rtype:
        continue
    rid = item.get("id") or ""
    if rid:
        print(rid)
        break
' "$expected_name" "$expected_type" 2>/dev/null <<< "$body"
}

json_errors() {
    local body="$1"
    if command -v jq >/dev/null 2>&1; then
        jq -r '(.errors[]? | "[\(.code // "?")] \(.message // "unknown")") // empty' 2>/dev/null <<< "$body" || true
        return 0
    fi
    python3 -c '
import json, sys
try:
    data = json.loads(sys.stdin.read())
    for e in (data.get("errors") or []):
        code = e.get("code", "?")
        msg = e.get("message", "unknown")
        print("[%s] %s" % (code, msg))
except Exception:
    pass
' 2>/dev/null <<< "$body" || true
}

build_patch_payload() {
    local rtype="$1" rname="$2" content="$3" ttl="$4"
    if command -v jq >/dev/null 2>&1; then
        jq -n \
            --arg type "$rtype" \
            --arg name "$rname" \
            --arg content "$content" \
            --argjson ttl "$((10#$ttl))" \
            '{type:$type,name:$name,content:$content,ttl:$ttl}'
        return $?
    fi
    python3 -c '
import json, sys
print(json.dumps({
    "type": sys.argv[1],
    "name": sys.argv[2],
    "content": sys.argv[3],
    "ttl": int(sys.argv[4]),
}))
' "$rtype" "$rname" "$content" "$ttl"
}

# ======================== 日志与并发锁 ========================
rotate_log_if_needed() {
    [ -f "$LOG_FILE" ] || return 0
    local size tmp
    size=$(wc -c < "$LOG_FILE" 2>/dev/null | tr -d '[:space:]' || echo 0)
    if [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt "$LOG_MAX_BYTES" ]; then
        tmp=$(mktemp)
        if tail -n 500 "$LOG_FILE" > "$tmp" 2>/dev/null; then
            mv -f "$tmp" "$LOG_FILE"
        else
            rm -f "$tmp"
        fi
    fi
}

acquire_run_lock() {
    if ! command -v flock >/dev/null 2>&1; then
        return 0
    fi
    local lock_dir
    lock_dir=$(dirname "$LOCK_FILE")
    mkdir -p "$lock_dir" 2>/dev/null || return 0
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        echo "已有另一 DDNS 更新任务正在运行，跳过本次执行。"
        exit 0
    fi
}

# ======================== 交互输入 ========================
prompt_required() {
    local var_name="$1" prompt_text="$2" current_value="${3:-}" input
    while true; do
        if [ -n "$current_value" ]; then
            read -r -p "$prompt_text [$current_value]: " input
            input=$(trim_whitespace "$input")
            input="${input:-$current_value}"
        else
            read -r -p "$prompt_text: " input
            input=$(trim_whitespace "$input")
        fi

        if [ -n "$input" ]; then
            printf -v "$var_name" '%s' "$input"
            return
        fi
        echo "该项不能为空。"
    done
}

prompt_secret() {
    local var_name="$1" prompt_text="$2" current_value="${3:-}" input
    while true; do
        if [ -n "$current_value" ]; then
            read -r -s -p "$prompt_text [已保存，回车保持不变]: " input
            echo
            input=$(trim_whitespace "$input")
            input="${input:-$current_value}"
        else
            read -r -s -p "$prompt_text: " input
            echo
            input=$(trim_whitespace "$input")
        fi

        if [ -n "$input" ]; then
            printf -v "$var_name" '%s' "$input"
            return
        fi
        echo "该项不能为空。"
    done
}

prompt_yes_no() {
    local var_name="$1" prompt_text="$2" default_value="$3" suffix input
    if [ "$default_value" = true ]; then
        suffix="Y/n"
    else
        suffix="y/N"
    fi

    while true; do
        read -r -p "$prompt_text [$suffix]: " input
        input=$(trim_whitespace "$input")
        input="${input:-$default_value}"
        case "${input,,}" in
            y|yes|true|1)
                printf -v "$var_name" '%s' true
                return
                ;;
            n|no|false|0)
                printf -v "$var_name" '%s' false
                return
                ;;
            *)
                echo "请输入 y 或 n。"
                ;;
        esac
    done
}

prompt_auth_mode() {
    local current_value="${1:-token}" default_choice="1" input
    [ "$current_value" = "global" ] && default_choice="2"

    echo "请选择 Cloudflare 认证方式:"
    echo "  1) API Token（推荐，最小权限: Zone:Read + DNS:Edit）"
    echo "  2) Global API Key（兼容旧配置，全账号权限）"
    while true; do
        read -r -p "请选择 [$default_choice]: " input
        input=$(trim_whitespace "$input")
        input="${input:-$default_choice}"
        case "$input" in
            1|token)
                CF_AUTH_MODE="token"
                return
                ;;
            2|global)
                CF_AUTH_MODE="global"
                return
                ;;
            *)
                echo "请输入 1 或 2。"
                ;;
        esac
    done
}

prompt_record_type() {
    local current_value="${1:-A}" input
    while true; do
        read -r -p "DNS 记录类型 A/AAAA [$current_value]: " input
        input=$(trim_whitespace "$input")
        input="${input:-$current_value}"
        input="${input^^}"
        case "$input" in
            A|AAAA)
                CFRECORD_TYPE="$input"
                return
                ;;
            *)
                echo "请输入 A 或 AAAA。"
                ;;
        esac
    done
}

prompt_number() {
    local var_name="$1" prompt_text="$2" default_value="$3" min_value="$4" max_value="$5" input
    while true; do
        read -r -p "$prompt_text [$default_value]: " input
        input=$(trim_whitespace "$input")
        input="${input:-$default_value}"
        if [[ ! "$input" =~ ^[0-9]+$ ]]; then
            echo "请输入 $min_value 到 $max_value 之间的整数。"
            continue
        fi
        if [[ "$input" =~ ^0[0-9]+$ ]]; then
            echo "数值不能包含前导零。"
            continue
        fi
        if [ "${#input}" -le 9 ] && (( 10#$input >= min_value && 10#$input <= max_value )); then
            printf -v "$var_name" '%s' "$((10#$input))"
            return
        fi
        echo "请输入 $min_value 到 $max_value 之间的整数。"
    done
}

prompt_ttl() {
    local current_value="${1:-120}" input
    while true; do
        read -r -p "TTL 秒数 (1=Auto 或 60-86400) [$current_value]: " input
        input=$(trim_whitespace "$input")
        input="${input:-$current_value}"
        if [[ ! "$input" =~ ^[0-9]+$ ]] || [[ "$input" =~ ^0[0-9]+$ ]] || [ "${#input}" -gt 5 ]; then
            echo "请输入 1（Auto）或 60 到 86400 之间的整数（不含前导零）。"
            continue
        fi
        local ttl_num=$((10#$input))
        if [ "$ttl_num" -eq 1 ] || { [ "$ttl_num" -ge 60 ] && [ "$ttl_num" -le 86400 ]; }; then
            CFTTL="$ttl_num"
            return
        fi
        echo "请输入 1（Auto）或 60 到 86400 之间的整数。"
    done
}

# ======================== 配置读写 ========================
normalize_auth_mode() {
    if [ -z "${CF_AUTH_MODE:-}" ]; then
        if [ -n "${CFAPI_TOKEN:-}" ]; then
            CF_AUTH_MODE="token"
        elif [ -n "${CFKEY:-}" ]; then
            CF_AUTH_MODE="global"
        fi
    fi
}

load_config() {
    [ -f "$CONFIG_FILE" ] || return 0

    local perm owner_uid my_uid
    my_uid="${EUID:-$(id -u)}"
    perm=$(stat -c '%a' "$CONFIG_FILE" 2>/dev/null || echo "")
    owner_uid=$(stat -c '%u' "$CONFIG_FILE" 2>/dev/null || echo "$my_uid")

    if [ "$owner_uid" != "$my_uid" ] && [ "$my_uid" -ne 0 ]; then
        echo "警告: 配置文件属主不是当前用户 ($CONFIG_FILE)，拒绝加载。" >&2
        return 1
    fi

    if [ -n "$perm" ] && [ "$(( 8#$perm & 8#022 ))" -ne 0 ]; then
        echo "警告: 配置文件权限过宽 ($perm)，其他用户可写入，拒绝加载: $CONFIG_FILE" >&2
        return 1
    fi
    if [ -n "$perm" ] && [ "$(( 8#$perm & 8#044 ))" -ne 0 ]; then
        chmod 600 "$CONFIG_FILE" 2>/dev/null || echo "警告: 配置文件权限过宽 ($perm): $CONFIG_FILE" >&2
    fi

    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    normalize_auth_mode
}

save_config() {
    local config_dir tmp
    config_dir=$(dirname "$CONFIG_FILE")
    mkdir -p "$config_dir"
    tmp=$(mktemp "$config_dir/.ddns_cf.conf.XXXXXX")

    (
        umask 077
        {
            printf 'CF_AUTH_MODE=%q\n' "${CF_AUTH_MODE:-token}"
            printf 'CFAPI_TOKEN=%q\n' "${CFAPI_TOKEN:-}"
            printf 'CFKEY=%q\n' "${CFKEY:-}"
            printf 'CFUSER=%q\n' "${CFUSER:-}"
            printf 'CFZONE_NAME=%q\n' "$CFZONE_NAME"
            printf 'CFRECORD_NAME=%q\n' "$CFRECORD_NAME"
            printf 'CFRECORD_TYPE=%q\n' "$CFRECORD_TYPE"
            printf 'CFTTL=%q\n' "$CFTTL"
            printf 'TG_ENABLED=%q\n' "$TG_ENABLED"
            printf 'TG_BOT_TOKEN=%q\n' "${TG_BOT_TOKEN:-}"
            printf 'TG_CHAT_ID=%q\n' "${TG_CHAT_ID:-}"
            printf 'SCHEDULE_ENABLED=%q\n' "$SCHEDULE_ENABLED"
            printf 'SCHEDULE_MINUTES=%q\n' "$SCHEDULE_MINUTES"
        } > "$tmp"
    )
    chmod 600 "$tmp"
    mv -f "$tmp" "$CONFIG_FILE"
    echo "配置已保存到 $CONFIG_FILE"
}

# ======================== 定时任务 ========================
cron_command() {
    local script
    script="${INSTALLED_SCRIPT_PATH:-}"
    if [ -z "$script" ]; then
        script=$(script_path)
    fi

    if [ ! -f "$script" ]; then
        echo "无法为定时任务找到持久化脚本，请先安装 ddns 快捷命令。" >&2
        return 1
    fi
    printf 'bash %s --run >> %s 2>&1' "$(shell_quote "$script")" "$(shell_quote "$LOG_FILE")"
}

install_cron() {
    if ! command -v crontab >/dev/null 2>&1; then
        echo "未找到 crontab 命令，无法自动安装定时任务。请先安装 cron/cronie。"
        return 1
    fi

    local minutes cron_expr command marker tmp current_cron
    minutes="$((10#$1))"
    marker="# ddns_cf.sh auto schedule"
    command=$(cron_command)

    if [ "$minutes" -eq 1 ]; then
        cron_expr="* * * * *"
    else
        cron_expr="*/$minutes * * * *"
    fi

    tmp=$(mktemp)
    current_cron=$(crontab -l 2>/dev/null || true)
    if [ -n "$current_cron" ]; then
        printf '%s\n' "$current_cron" | awk -v marker="$marker" \
            'index($0, marker) == 0 { print }' > "$tmp"
    fi
    printf '%s %s %s\n' "$cron_expr" "$command" "$marker" >> "$tmp"
    crontab "$tmp"
    rm -f "$tmp"

    echo "定时任务已自动安装: 每 $minutes 分钟运行一次。"
    echo "日志文件: $LOG_FILE"
}

remove_cron() {
    if ! command -v crontab >/dev/null 2>&1; then
        return 0
    fi

    local marker tmp current_cron
    marker="# ddns_cf.sh auto schedule"
    current_cron=$(crontab -l 2>/dev/null || true)
    if [ -z "$current_cron" ]; then
        echo "当前无定时任务。"
        return 0
    fi

    tmp=$(mktemp)
    printf '%s\n' "$current_cron" | awk -v marker="$marker" \
        'index($0, marker) == 0 { print }' > "$tmp"
    if grep -q '[^[:space:]]' "$tmp"; then
        crontab "$tmp"
    else
        crontab -r 2>/dev/null || true
    fi
    rm -f "$tmp"
    echo "已移除本脚本自动安装的定时任务。"
}

# ======================== 快捷命令安装与卸载 ========================
ddns_install_target() {
    local owner_id
    owner_id="${EUID:-$(id -u)}"
    if [ "$owner_id" -eq 0 ]; then
        printf '/usr/local/bin/ddns'
    else
        printf '%s/.local/bin/ddns' "$HOME"
    fi
}

install_ddns_command() {
    local source_path install_dir target replace_existing tmp
    source_path="${BASH_SOURCE[0]:-}"
    target=$(ddns_install_target)
    install_dir=$(dirname "$target")

    mkdir -p "$install_dir"
    tmp=$(mktemp "$install_dir/.ddns.XXXXXX")

    # README 推荐使用 bash <(curl ...)，此时 BASH_SOURCE 是随进程消失的
    # /dev/fd 路径，不能创建软链接。下载或复制成真正的可执行文件。
    if is_regular_script; then
        cp -- "$source_path" "$tmp"
    else
        if ! command -v curl >/dev/null 2>&1; then
            echo "未找到 curl，无法从临时脚本安装 ddns 快捷命令。"
            rm -f -- "$tmp"
            return 1
        fi
        if ! curl -fsSL --connect-timeout 10 --max-time 60 \
            "${SCRIPT_URL}?t=$(date +%s)" -o "$tmp"; then
            echo "下载 ddns_cf.sh 失败。"
            rm -f -- "$tmp"
            return 1
        fi
        if ! verify_script_checksum "$tmp"; then
            echo "远程脚本校验失败，已取消安装。"
            rm -f -- "$tmp"
            return 1
        fi
    fi

    if ! grep -q "DDNS_CF_SCRIPT_ID=\"$DDNS_CF_SCRIPT_ID\"" "$tmp" || ! bash -n "$tmp"; then
        echo "下载或复制的文件不是有效的 ddns_cf.sh，已取消安装。"
        rm -f -- "$tmp"
        return 1
    fi

    if [ -e "$target" ] && ! cmp -s "$tmp" "$target" \
        && ! is_managed_ddns_target "$target"; then
        if [ ! -t 0 ]; then
            echo "$target 已存在且无法识别为本脚本，非交互模式下已跳过覆盖。"
            rm -f -- "$tmp"
            return 1
        fi
        prompt_yes_no replace_existing "$target 已存在，是否覆盖为本脚本的 ddns 菜单入口" false
        if [ "$replace_existing" != true ]; then
            echo "已跳过 ddns 快捷命令安装。"
            rm -f -- "$tmp"
            return 1
        fi
    fi

    chmod 0755 "$tmp"
    if mv -f -- "$tmp" "$target"; then
        INSTALLED_SCRIPT_PATH="$target"
        echo "ddns 快捷命令已安装: $target"
        if [[ ":$PATH:" != *":$install_dir:"* ]]; then
            echo "提示: $install_dir 不在当前 PATH 中。当前终端可运行: $target"
            echo "重新登录后 Debian 通常会自动把该目录加入 PATH；否则请将它加入 PATH。"
        fi
    else
        echo "ddns 快捷命令安装失败，请检查 $install_dir 是否可写。"
        rm -f -- "$tmp"
        return 1
    fi
}

uninstall_all() {
    if [ -t 0 ]; then
        local confirm
        read -r -p "确认卸载 ddns 命令、定时任务、配置与缓存文件？输入 YES 继续: " confirm
        if [ "$confirm" != "YES" ]; then
            echo "已取消卸载。"
            return 0
        fi
    fi

    remove_cron

    local target
    target=$(ddns_install_target)
    if [ -f "$target" ] && is_managed_ddns_target "$target"; then
        rm -f -- "$target"
        echo "已删除快捷命令: $target"
    fi

    rm -f -- "$CONFIG_FILE" "$LOG_FILE" "$LOCK_FILE"
    rm -f -- "$HOME"/.cf-wan_ip_*.txt "$HOME"/.cf-id_*.txt
    echo "已删除配置、日志、锁文件和缓存。"
    echo "卸载完成。"
}

# ======================== 状态与菜单 ========================
show_config_summary() {
    load_config

    echo ""
    echo "当前配置"
    echo "----------------------------------------"
    echo "脚本版本: $SCRIPT_VERSION"
    echo "配置文件: $CONFIG_FILE"
    echo "日志文件: $LOG_FILE"
    echo "认证方式: ${CF_AUTH_MODE:-未配置}"
    if [ "${CF_AUTH_MODE:-}" = "token" ]; then
        echo "API Token: $( [ -n "${CFAPI_TOKEN:-}" ] && echo '已隐藏' || echo '未配置' )"
    elif [ "${CF_AUTH_MODE:-}" = "global" ]; then
        echo "Cloudflare 邮箱: ${CFUSER:-未配置}"
        echo "Global API Key: $( [ -n "${CFKEY:-}" ] && echo '已隐藏' || echo '未配置' )"
    fi
    echo "根域名: ${CFZONE_NAME:-未配置}"
    echo "记录名: ${CFRECORD_NAME:-未配置}"
    echo "记录类型: ${CFRECORD_TYPE:-未配置}"
    if [ "${CFTTL:-}" = "1" ]; then
        echo "TTL: Auto (1)"
    else
        echo "TTL: ${CFTTL:-未配置}"
    fi
    echo "Telegram 通知: ${TG_ENABLED:-false}"
    if [ "${TG_ENABLED:-false}" = true ]; then
        echo "Telegram Bot Token: 已隐藏"
        echo "Telegram Chat ID: ${TG_CHAT_ID:-未配置}"
    fi
    echo "自动定时: ${SCHEDULE_ENABLED:-false}"
    if [ "${SCHEDULE_ENABLED:-false}" = true ]; then
        echo "定时间隔: ${SCHEDULE_MINUTES:-2} 分钟"
    fi
    echo "----------------------------------------"
}

show_cron_summary() {
    if ! command -v crontab >/dev/null 2>&1; then
        echo "未找到 crontab 命令。"
        return 0
    fi

    local marker current_cron matched
    marker="# ddns_cf.sh auto schedule"
    current_cron=$(crontab -l 2>/dev/null || true)
    matched=$(printf '%s\n' "$current_cron" | awk -v marker="$marker" 'index($0, marker) > 0 { print }')

    if [ -n "$matched" ]; then
        echo "当前自动定时任务:"
        printf '%s\n' "$matched"
    else
        echo "当前未安装本脚本的自动定时任务。"
    fi
}

show_recent_log() {
    if [ ! -f "$LOG_FILE" ]; then
        echo "日志文件不存在: $LOG_FILE"
        return 0
    fi

    echo "最近 50 行日志:"
    echo "----------------------------------------"
    tail -n 50 "$LOG_FILE"
    echo "----------------------------------------"
}

pause_menu() {
    local _
    echo ""
    read -r -p "按回车返回菜单..." _ || true
}

show_menu() {
    if [ ! -t 0 ]; then
        echo "当前环境不是交互式终端，菜单无法显示。"
        exit 1
    fi

    while true; do
        if [[ -t 1 && -n "${TERM:-}" ]]; then
            clear 2>/dev/null || true
        fi

        cat <<EOF
Cloudflare DDNS 菜单 (v${SCRIPT_VERSION})
========================================
1) 立即运行 DDNS 更新
2) 强制更新 DNS
3) 交互式配置 / 修改 Telegram / 修改定时
4) 查看当前配置
5) 查看定时任务
6) 移除定时任务
7) 查看最近日志
8) 发送当前 DDNS 信息到 Telegram
9) 安装或修复 ddns 快捷命令
10) 卸载 ddns 与配置
0) 退出
========================================
EOF

        local choice
        read -r -p "请选择: " choice || exit 0
        echo ""

        case "$choice" in
            1)
                require_config
                FORCE=false
                update_dns || true
                pause_menu
                ;;
            2)
                require_config
                FORCE=true
                update_dns || true
                FORCE=false
                pause_menu
                ;;
            3)
                interactive_setup
                pause_menu
                ;;
            4)
                show_config_summary
                pause_menu
                ;;
            5)
                show_cron_summary
                pause_menu
                ;;
            6)
                remove_cron
                pause_menu
                ;;
            7)
                show_recent_log
                pause_menu
                ;;
            8)
                send_current_ddns_info || true
                pause_menu
                ;;
            9)
                install_ddns_command || true
                pause_menu
                ;;
            10)
                uninstall_all
                exit 0
                ;;
            0)
                exit 0
                ;;
            *)
                echo "无效选项，请重新选择。"
                pause_menu
                ;;
        esac
    done
}

# ======================== 配置向导与修复 ========================
interactive_setup() {
    load_config
    DID_SETUP=true

    echo "开始交互式配置 Cloudflare DDNS。"
    echo "直接回车会沿用方括号中的已保存值。"

    prompt_auth_mode "${CF_AUTH_MODE:-token}"
    if [ "$CF_AUTH_MODE" = "token" ]; then
        prompt_secret CFAPI_TOKEN "Cloudflare API Token" "${CFAPI_TOKEN:-}"
        CFKEY=""
        CFUSER=""
    else
        prompt_secret CFKEY "Cloudflare Global API Key" "${CFKEY:-}"
        prompt_required CFUSER "Cloudflare 账号邮箱" "${CFUSER:-}"
        CFAPI_TOKEN=""
    fi

    prompt_required CFZONE_NAME "根域名，例如 example.com" "${CFZONE_NAME:-}"
    prompt_required CFRECORD_NAME "解析记录名，例如 home 或 home.example.com" "${CFRECORD_NAME:-}"
    prompt_record_type "${CFRECORD_TYPE:-A}"
    prompt_ttl "${CFTTL:-120}"

    prompt_yes_no TG_ENABLED "是否开启 Telegram 通知" "${TG_ENABLED:-false}"
    if [ "$TG_ENABLED" = true ]; then
        prompt_secret TG_BOT_TOKEN "Telegram Bot Token" "${TG_BOT_TOKEN:-}"
        prompt_required TG_CHAT_ID "Telegram Chat ID" "${TG_CHAT_ID:-}"
    else
        TG_BOT_TOKEN=""
        TG_CHAT_ID=""
    fi

    prompt_yes_no SCHEDULE_ENABLED "是否自动设置定时重新运行本脚本" "${SCHEDULE_ENABLED:-true}"
    if [ "$SCHEDULE_ENABLED" = true ]; then
        prompt_number SCHEDULE_MINUTES "定时运行间隔，单位分钟" "${SCHEDULE_MINUTES:-2}" 1 59
    else
        SCHEDULE_MINUTES="2"
    fi

    save_config

    local command_installed=true
    if ! install_ddns_command; then
        command_installed=false
        echo "ddns 快捷命令安装失败；不会安装指向临时脚本的定时任务。"
    fi

    if [ "$SCHEDULE_ENABLED" = true ]; then
        if [ "$command_installed" != true ] || ! install_cron "$SCHEDULE_MINUTES"; then
            echo "定时任务未安装，本次 DDNS 更新仍会继续。"
        fi
    else
        remove_cron
    fi

    if [ "$TG_ENABLED" = true ]; then
        send_telegram_test
    fi
}

repair_installation() {
    local minutes

    echo "正在修复 ddns 命令和定时任务，不会修改现有 DDNS 配置。"
    if ! install_ddns_command; then
        echo "ddns 命令修复失败。"
        return 1
    fi

    if [ ! -f "$CONFIG_FILE" ]; then
        echo "未找到配置文件 $CONFIG_FILE；ddns 命令已修复，请运行 ddns 完成配置。"
        return 0
    fi

    load_config
    if [ "${SCHEDULE_ENABLED:-false}" = true ]; then
        minutes="${SCHEDULE_MINUTES:-2}"
        if [[ ! "$minutes" =~ ^[0-9]+$ ]] || [[ "$minutes" =~ ^0[0-9]+$ ]] || [ "${#minutes}" -gt 2 ] || [ "$((10#$minutes))" -lt 1 ] || [ "$((10#$minutes))" -gt 59 ]; then
            echo "配置中的定时间隔无效: $minutes（应为 1-59 分钟）。"
            return 1
        fi
        install_cron "$((10#$minutes))"
    else
        remove_cron
    fi

    echo "修复完成。现在可以运行: ${INSTALLED_SCRIPT_PATH:-ddns}"
}

require_config() {
    load_config
    local missing=false name

    if [ "${CF_AUTH_MODE:-}" = "token" ]; then
        [ -z "${CFAPI_TOKEN:-}" ] && { echo "缺少配置项: CFAPI_TOKEN"; missing=true; }
    elif [ "${CF_AUTH_MODE:-}" = "global" ]; then
        [ -z "${CFKEY:-}" ] && { echo "缺少配置项: CFKEY"; missing=true; }
        [ -z "${CFUSER:-}" ] && { echo "缺少配置项: CFUSER"; missing=true; }
    else
        echo "缺少认证配置: 请设置 CFAPI_TOKEN（推荐）或 CFKEY + CFUSER"
        missing=true
    fi

    for name in CFZONE_NAME CFRECORD_NAME CFRECORD_TYPE CFTTL; do
        if [ -z "${!name:-}" ]; then
            echo "缺少配置项: $name"
            missing=true
        fi
    done

    if [ "$missing" = true ]; then
        if [ "$RUN_ONLY" = true ] || [ ! -t 0 ]; then
            echo "请先运行: $0 --setup"
            exit 1
        fi
        interactive_setup
        load_config
    fi
}

# ======================== Telegram ========================
telegram_ready() {
    [ "${TG_ENABLED:-false}" = true ] && [ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_CHAT_ID:-}" ]
}

html_escape() {
    local value="${1:-}"
    value="${value//&/&amp;}"
    value="${value//</&lt;}"
    value="${value//>/&gt;}"
    printf '%s' "$value"
}

tg_timestamp() {
    date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || printf 'unknown'
}

send_telegram_message() {
    local message="$1"
    if ! telegram_ready; then
        echo "Telegram 通知未开启或配置不完整。"
        return 1
    fi

    curl -fsS --connect-timeout 10 --max-time 30 \
        -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
        -d chat_id="$TG_CHAT_ID" \
        --data-urlencode "text=$message" \
        -d parse_mode="HTML" >/dev/null
}

send_telegram_test() {
    local message record record_type zone ttl when
    record=$(html_escape "${CFRECORD_NAME:-未配置}")
    record_type=$(html_escape "${CFRECORD_TYPE:-未配置}")
    zone=$(html_escape "${CFZONE_NAME:-未配置}")
    ttl=$(html_escape "${CFTTL:-未配置}")
    when=$(html_escape "$(tg_timestamp)")

    message=$(cat <<EOF
✅ <b>DDNS 通知测试成功</b>

🌐 <b>域名:</b> <code>$zone</code>
📌 <b>记录:</b> <code>$record</code>
🧩 <b>类型:</b> <code>$record_type</code>
⏱ <b>TTL:</b> <code>$ttl</code>
🕒 <b>发送时间:</b> <code>$when</code>
EOF
)

    if send_telegram_message "$message"; then
        echo "Telegram 测试消息已发送。"
    else
        echo "Telegram 测试消息发送失败，请检查 Bot Token 和 Chat ID。"
    fi
}

send_telegram() {
    if ! telegram_ready; then
        return 0
    fi

    local display_old_ip display_ttl message record record_type old_ip new_ip when
    display_old_ip=${OLD_WAN_IP:-"无"}
    display_ttl="$([ "${CFTTL:-}" = "1" ] && echo "Auto (1)" || echo "${CFTTL}s")"
    record=$(html_escape "$CFRECORD_NAME")
    record_type=$(html_escape "$CFRECORD_TYPE")
    display_ttl=$(html_escape "$display_ttl")
    old_ip=$(html_escape "$display_old_ip")
    new_ip=$(html_escape "$WAN_IP")
    when=$(html_escape "$(tg_timestamp)")

    message=$(cat <<EOF
✅ <b>DDNS 更新成功</b>

🌐 <b>域名:</b> <code>$record</code>
🔴 <b>旧 IP:</b> <code>$old_ip</code>
🟢 <b>新 IP:</b> <code>$new_ip</code>
🧩 <b>类型:</b> <code>$record_type</code>
⏱ <b>TTL:</b> <code>$display_ttl</code>
🕒 <b>发送时间:</b> <code>$when</code>
EOF
)

    if send_telegram_message "$message"; then
        echo "Telegram 通知已发送。"
    else
        echo "Telegram 通知发送失败，DDNS 更新结果不受影响。"
    fi
}

# ======================== 网络与 Cloudflare API ========================
normalize_record_name() {
    CFZONE_NAME="${CFZONE_NAME%.}"
    CFRECORD_NAME="${CFRECORD_NAME%.}"

    if [ "$CFRECORD_NAME" = "@" ] || [ "$CFRECORD_NAME" = "$CFZONE_NAME" ]; then
        CFRECORD_NAME="$CFZONE_NAME"
    elif [[ "${CFRECORD_NAME,,}" != *."${CFZONE_NAME,,}" ]]; then
        CFRECORD_NAME="$CFRECORD_NAME.$CFZONE_NAME"
        echo "解析记录已补全为 FQDN: $CFRECORD_NAME"
    fi
}

valid_wan_ip() {
    local ip="$1" octet
    local -a octets

    if [ "$CFRECORD_TYPE" = "A" ]; then
        [[ "$ip" =~ ^((0|[1-9][0-9]{0,2})\.){3}(0|[1-9][0-9]{0,2})$ ]] || return 1
        IFS=. read -r -a octets <<< "$ip"
        for octet in "${octets[@]}"; do
            [ "$octet" -le 255 ] || return 1
        done
        if [ "$ip" = "0.0.0.0" ] || [ "$ip" = "255.255.255.255" ]; then
            return 1
        fi
        return 0
    fi

    # AAAA
    [[ "$ip" == *:* ]] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import ipaddress, sys
addr = ipaddress.IPv6Address(sys.argv[1])
sys.exit(1 if addr.is_unspecified else 0)
' "$ip" 2>/dev/null
        return $?
    fi

    [ "$ip" != "::" ] || return 1
    [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$ip" != *:::* ]] || return 1
    local colons="${ip//[^:]/}"
    local stripped="${ip/::/}"
    [[ "$stripped" != *::* ]] || return 1
    [[ "$ip" =~ ^:|:$ ]] && [[ ! "$ip" =~ ^::|::$ ]] && return 1
    [ "${#colons}" -le 7 ] || return 1
    local part
    local -a parts
    IFS=: read -r -a parts <<< "$ip"
    for part in "${parts[@]}"; do
        [ "${#part}" -le 4 ] || return 1
    done
    return 0
}

get_wan_ip() {
    local curl_family="-4" url candidate
    local -a urls
    if [ "$CFRECORD_TYPE" = "AAAA" ]; then
        curl_family="-6"
        urls=(
            "https://ipv6.icanhazip.com"
            "https://api6.ipify.org"
            "https://ifconfig.me"
            "https://ip.sb"
        )
    else
        urls=(
            "https://ipv4.icanhazip.com"
            "https://api.ipify.org"
            "https://ifconfig.me"
            "https://ip.sb"
        )
    fi

    for url in "${urls[@]}"; do
        candidate=$(curl "$curl_family" -fsS --connect-timeout 5 --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [ -n "$candidate" ] && valid_wan_ip "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    return 1
}

cf_prepare_auth_headers() {
    if [ "${CF_AUTH_MODE:-}" = "token" ]; then
        CF_AUTH_HEADERS=(-H "Authorization: Bearer ${CFAPI_TOKEN}")
    else
        CF_AUTH_HEADERS=(-H "X-Auth-Email: ${CFUSER}" -H "X-Auth-Key: ${CFKEY}")
    fi
}

cf_auth_scope() {
    local raw
    raw="${CF_AUTH_MODE:-}:${CFUSER:-}:${CFAPI_TOKEN:-${CFKEY:-}}"
    if sha256_text "$raw" 2>/dev/null | cut -c1-12; then
        return 0
    fi
    printf '%s' "${CF_AUTH_MODE:-unknown}"
}

cf_api_request() {
    local raw curl_rc=0
    CF_HTTP_CODE=""
    CF_API_BODY=""
    cf_prepare_auth_headers

    raw=$(curl -sS --connect-timeout 10 --max-time 30 \
        -w $'\n%{http_code}' \
        "${CF_AUTH_HEADERS[@]}" \
        -H "Content-Type: application/json" \
        "$@") || curl_rc=$?

    if [ "$curl_rc" -ne 0 ]; then
        echo "Cloudflare API 请求失败 (curl exit=$curl_rc)。" >&2
        return 1
    fi

    CF_HTTP_CODE="${raw##*$'\n'}"
    CF_API_BODY="${raw%$'\n'*}"
    return 0
}

print_cf_api_error() {
    local prefix="$1" details
    details=$(json_errors "$CF_API_BODY")
    echo "$prefix (HTTP ${CF_HTTP_CODE:-?})"
    if [ -n "$details" ]; then
        printf '%s\n' "$details"
    elif [ -n "$CF_API_BODY" ]; then
        printf '%s\n' "$CF_API_BODY"
    fi
}

fetch_cf_ids() {
    local id_file="$1" scope="$2"

    echo "正在获取 Cloudflare Zone ID 和 Record ID ..."
    if ! cf_api_request -G "https://api.cloudflare.com/client/v4/zones" \
        --data-urlencode "name=$CFZONE_NAME"; then
        return 1
    fi

    if ! [[ "$CF_HTTP_CODE" =~ ^2 ]] || ! json_success "$CF_API_BODY"; then
        print_cf_api_error "获取 Zone ID 失败，请检查 Cloudflare 凭据和域名。"
        return 1
    fi

    CFZONE_ID=$(json_first_id "$CF_API_BODY" "$CFZONE_NAME" "")
    if [ -z "$CFZONE_ID" ]; then
        print_cf_api_error "未找到域名 $CFZONE_NAME 对应的 Zone ID。"
        return 1
    fi

    if ! cf_api_request -G "https://api.cloudflare.com/client/v4/zones/$CFZONE_ID/dns_records" \
        --data-urlencode "type=$CFRECORD_TYPE" \
        --data-urlencode "name=$CFRECORD_NAME"; then
        return 1
    fi

    if ! [[ "$CF_HTTP_CODE" =~ ^2 ]] || ! json_success "$CF_API_BODY"; then
        print_cf_api_error "获取 Record ID 失败，请确认 API 权限和记录配置。"
        return 1
    fi

    CFRECORD_ID=$(json_first_id "$CF_API_BODY" "$CFRECORD_NAME" "$CFRECORD_TYPE")
    if [ -z "$CFRECORD_ID" ]; then
        echo "获取 Record ID 失败，请确认 DNS 记录 ($CFRECORD_TYPE $CFRECORD_NAME) 已在 Cloudflare 创建。"
        return 1
    fi

    (
        umask 077
        {
            echo "$CFZONE_ID"
            echo "$CFRECORD_ID"
            echo "$CFZONE_NAME"
            echo "$CFRECORD_NAME"
            echo "$CFRECORD_TYPE"
            echo "$scope"
        } > "$id_file"
    )
    return 0
}

send_current_ddns_info() {
    require_config

    if ! telegram_ready; then
        echo "Telegram 通知未开启或配置不完整，请先在菜单中进入交互式配置。"
        return 0
    fi

    normalize_record_name

    local current_ip wan_ip_file cached_ip schedule_text message record record_type ttl current_ip_html cached_ip_html schedule_text_html when
    if ! current_ip=$(get_wan_ip); then
        echo "获取当前公网 IP 失败，未发送 Telegram 信息。"
        return 1
    fi

    wan_ip_file="$HOME/.cf-wan_ip_${CFRECORD_TYPE}_$CFRECORD_NAME.txt"
    cached_ip="无"
    if [ -f "$wan_ip_file" ]; then
        cached_ip=$(cat "$wan_ip_file")
    fi

    if [ "${SCHEDULE_ENABLED:-false}" = true ]; then
        schedule_text="开启，每 ${SCHEDULE_MINUTES:-2} 分钟"
    else
        schedule_text="关闭"
    fi

    record=$(html_escape "$CFRECORD_NAME")
    record_type=$(html_escape "$CFRECORD_TYPE")
    ttl=$(html_escape "$CFTTL")
    current_ip_html=$(html_escape "$current_ip")
    cached_ip_html=$(html_escape "$cached_ip")
    schedule_text_html=$(html_escape "$schedule_text")
    when=$(html_escape "$(tg_timestamp)")

    message=$(cat <<EOF
ℹ️ <b>DDNS 当前信息</b>

🌐 <b>域名:</b> <code>$record</code>
🔵 <b>当前 IP:</b> <code>$current_ip_html</code>
🟢 <b>上次 IP:</b> <code>$cached_ip_html</code>
🧩 <b>类型:</b> <code>$record_type</code>
⏱ <b>TTL:</b> <code>${ttl}s</code>
🔁 <b>自动定时:</b> <code>$schedule_text_html</code>
🕒 <b>发送时间:</b> <code>$when</code>
EOF
)

    if send_telegram_message "$message"; then
        echo "当前 DDNS 信息已发送到 Telegram。"
    else
        echo "当前 DDNS 信息发送失败，请检查 Telegram 配置。"
    fi
}

update_dns() {
    normalize_record_name

    if ! command -v curl >/dev/null 2>&1; then
        echo "未找到 curl，请先安装: apt install -y curl"
        return 1
    fi
    ensure_json_tool || return 1

    if [[ ! "$CFTTL" =~ ^[0-9]+$ ]] || [[ "$CFTTL" =~ ^0[0-9]+$ ]]; then
        echo "TTL 配置无效: $CFTTL（应为 1 或 60-86400，且不含前导零）"
        return 1
    fi
    local ttl_num=$((10#$CFTTL))
    if [ "$ttl_num" -ne 1 ] && { [ "$ttl_num" -lt 60 ] || [ "$ttl_num" -gt 86400 ]; }; then
        echo "TTL 配置无效: $CFTTL（应为 1 或 60-86400）"
        return 1
    fi

    if ! WAN_IP=$(get_wan_ip) || [ -z "$WAN_IP" ]; then
        echo "获取公网 IP 失败，请检查网络连接。"
        return 1
    fi

    WAN_IP_FILE="$HOME/.cf-wan_ip_${CFRECORD_TYPE}_$CFRECORD_NAME.txt"
    OLD_WAN_IP=""
    if [ -f "$WAN_IP_FILE" ]; then
        OLD_WAN_IP=$(cat "$WAN_IP_FILE")
    fi

    if [ "$WAN_IP" = "$OLD_WAN_IP" ] && [ "$FORCE" = false ]; then
        echo "公网 IP 未变化，无需更新: $WAN_IP"
        return 0
    fi

    echo "检测到公网 IP 变化: ${OLD_WAN_IP:-无} -> $WAN_IP"

    local id_file scope used_cache=false payload
    scope=$(cf_auth_scope)
    id_file="$HOME/.cf-id_${CFRECORD_TYPE}_$CFRECORD_NAME.txt"

    if [ -f "$id_file" ] && [ "$(wc -l < "$id_file")" -eq 6 ] \
        && [ "$(sed -n '3p' "$id_file")" = "$CFZONE_NAME" ] \
        && [ "$(sed -n '4p' "$id_file")" = "$CFRECORD_NAME" ] \
        && [ "$(sed -n '5p' "$id_file")" = "$CFRECORD_TYPE" ] \
        && [ "$(sed -n '6p' "$id_file")" = "$scope" ]; then
        CFZONE_ID=$(sed -n '1p' "$id_file")
        CFRECORD_ID=$(sed -n '2p' "$id_file")
        used_cache=true
    else
        fetch_cf_ids "$id_file" "$scope" || return 1
    fi

    payload=$(build_patch_payload "$CFRECORD_TYPE" "$CFRECORD_NAME" "$WAN_IP" "$ttl_num") || return 1

    echo "正在更新 DNS 到 $WAN_IP ..."
    # PATCH 只修改指定字段，避免 PUT 省略 proxied 等属性后意外关闭代理。
    if ! cf_api_request -X PATCH \
        "https://api.cloudflare.com/client/v4/zones/$CFZONE_ID/dns_records/$CFRECORD_ID" \
        --data "$payload"; then
        return 1
    fi

    # 若命中缓存后失败（如记录被删除重建），清空缓存并重试一次
    if { ! [[ "$CF_HTTP_CODE" =~ ^2 ]] || ! json_success "$CF_API_BODY"; } && [ "$used_cache" = true ]; then
        echo "缓存的 Zone/Record ID 可能已失效，正在刷新后重试一次..."
        rm -f "$id_file"
        fetch_cf_ids "$id_file" "$scope" || return 1
        if ! cf_api_request -X PATCH \
            "https://api.cloudflare.com/client/v4/zones/$CFZONE_ID/dns_records/$CFRECORD_ID" \
            --data "$payload"; then
            return 1
        fi
    fi

    if [[ "$CF_HTTP_CODE" =~ ^2 ]] && json_success "$CF_API_BODY"; then
        echo "DNS 更新成功。"
        ( umask 077; printf '%s\n' "$WAN_IP" > "$WAN_IP_FILE" )
        send_telegram
    else
        print_cf_api_error "DNS 更新失败"
        return 1
    fi
}

maybe_offer_setup() {
    if [ "$DID_SETUP" = true ] || [ "$RUN_ONLY" = true ] || [ ! -t 0 ]; then
        return 0
    fi

    local RECONFIGURE
    prompt_yes_no RECONFIGURE "是否重新进入交互式配置或修改定时任务" false
    if [ "$RECONFIGURE" = true ]; then
        interactive_setup
    fi
}

# ======================== 主入口 ========================
if [ "$UNINSTALL" = true ]; then
    uninstall_all
    exit 0
fi

if [ "$REPAIR" = true ]; then
    repair_installation
    exit 0
fi

if [ "$MENU" = true ]; then
    show_menu
    exit 0
fi

if [ "$RUN_ONLY" = true ]; then
    acquire_run_lock
    rotate_log_if_needed
fi

if [ "$SETUP" = true ] || [ ! -f "$CONFIG_FILE" ]; then
    if [ ! -t 0 ]; then
        echo "当前环境不是交互式终端，请在终端中运行: $0 --setup"
        exit 1
    fi
    interactive_setup
fi

require_config
update_dns
maybe_offer_setup
