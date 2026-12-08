#!/usr/bin/env bash
# VS Code 的 Antigravity 插件远程代理配置（Linux/WSL）。
# 唯一修改目标：插件启动的 ~/.gemini/bin/agy --hub。
set -euo pipefail
umask 077

TARGET="${HOME}/.gemini/bin/agy"
# 所有本脚本管理的数据集中放在 agy 同级的隐藏目录，不依赖脚本所在位置。
ANTISSH_DIR="${HOME}/.gemini/bin/.antissh-dir"
BACKUP="${ANTISSH_DIR}/agy.original"
MARKER="# Managed by antissh.sh (VS Code agy hub)"
GRAFTCP=""

# 预编译 graftcp（来自 hmgle/graftcp GitHub Releases）
GRAFTCP_VERSION="${GRAFTCP_VERSION:-v0.9.0}"
GRAFTCP_BIN_DIR="${ANTISSH_DIR}"
# 例如：GRAFTCP_MIRROR=https://ghproxy.net/
GRAFTCP_MIRROR="${GRAFTCP_MIRROR:-}"

# auto | graftcp | env-only
PROXY_MODE="${PROXY_MODE:-auto}"
PROXY_TYPE=""
PROXY_SCHEME=""
PROXY_ADDRESS=""
declare -a PROXY_ARGS=()

fail() {
  printf '错误：%s\n' "$*" >&2
  exit 1
}

warn() {
  printf '警告：%s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
用法：
  bash antissh.sh graftcp                       # 仅检测/下载预编译 graftcp
  bash antissh.sh check   socks5://127.0.0.1:7890
  bash antissh.sh install socks5://127.0.0.1:7890
  bash antissh.sh status
  bash antissh.sh restore
  bash antissh.sh paths

代理支持 socks5://、socks5h:// 和 http://主机:端口；不支持用户名密码。
代理模式（环境变量 PROXY_MODE，默认 auto）：
  auto      优先 graftcp；ptrace 探测失败时自动回退 env-only
  graftcp   强制使用预编译 graftcp（依赖 ptrace）
  env-only  仅设置代理环境变量，不使用 ptrace（适合容器/受限内核）

其他环境变量：
  GRAFTCP_VERSION   预编译包版本，默认 v0.9.0（v0.10.0 需 glibc >= 2.38）
  GRAFTCP_BIN       手动指定 graftcp 可执行文件
  GRAFTCP_MIRROR    下载镜像前缀，例如 https://ghproxy.net/

仅用于 Linux/WSL 中由 VS Code 的 Antigravity 插件管理的 ~/.gemini/bin/agy。
EOF
}

require_linux() {
  [[ "$(uname -s)" == Linux ]] || fail "本脚本只支持 Linux/WSL；Windows 上请使用 Proxifier。"
  [[ "${BASH_VERSINFO[0]}" -ge 4 ]] || fail "需要 Bash >= 4。"
}

is_wrapper() {
  local marker
  [[ -f "$1" ]] || return 1
  [[ "$(od -An -tx1 -N2 "$1" | tr -d '[:space:]')" == 2321 ]] || return 1
  marker="$(sed -n '2p' "$1")"
  [[ "$marker" == "$MARKER" ]]
}

is_elf() {
  [[ -f "$1" && ! -L "$1" ]] || return 1
  [[ "$(od -An -tx1 -N4 "$1" | tr -d '[:space:]')" == 7f454c46 ]]
}

binary_version() {
  local output
  output="$(timeout 15 "$1" --version 2>&1)" || return 1
  [[ "$output" =~ [0-9]+\.[0-9]+\.[0-9]+ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[0]}"
}

validate_binary() {
  local version
  is_elf "$1" || fail "不是原生 Linux ELF 可执行文件：$1"
  [[ -x "$1" ]] || fail "文件不可执行：$1"
  version="$(binary_version "$1")" || fail "无法从 agy --version 读取版本：$1"
  printf '%s\n' "$version"
}

target_state() {
  [[ -f "$TARGET" ]] || fail "未找到 $TARGET；请先在 Linux/WSL 中打开一次 VS Code 的 Antigravity 远程窗口。"
  [[ ! -L "$TARGET" && ! -L "$BACKUP" ]] || fail "目标或备份是符号链接，请先手动检查。"
  if is_wrapper "$TARGET"; then
    [[ -f "$BACKUP" ]] || fail "发现 antissh wrapper，但原始文件备份不存在：$BACKUP"
    validate_binary "$BACKUP" >/dev/null
    printf '%s\n' wrapper
  elif is_elf "$TARGET"; then
    validate_binary "$TARGET" >/dev/null
    if [[ -e "$BACKUP" ]]; then
      validate_binary "$BACKUP" >/dev/null
      printf '%s\n' updated
    else
      printf '%s\n' native
    fi
  else
    fail "目标不是原生 agy，也不是本脚本的 wrapper：$TARGET"
  fi
}

hub_running() {
  # After installation, Linux reports the backup's name (truncated to 15 bytes)
  # as the process name, rather than "agy".
  ps -ww -u "$(id -u)" -o comm=,args= | awk \
    '($1 == "agy" || $1 ~ /^agy\.original/) && /(^|[[:space:]])--hub([[:space:]=]|$)/ { found=1 } END { exit !found }'
}

parse_proxy() {
  local raw="$1" port
  [[ "$raw" =~ ^(socks5h|socks5|http)://([A-Za-z0-9._-]+):([0-9]{1,5})$ ]] ||
    fail "代理格式应为 socks5://、socks5h:// 或 http://主机:端口"
  PROXY_TYPE="${BASH_REMATCH[1]}"
  port="${BASH_REMATCH[3]}"
  (( 10#$port >= 1 && 10#$port <= 65535 )) || fail "代理端口超出范围：$port"
  PROXY_ADDRESS="${BASH_REMATCH[2]}:$port"
  case "$PROXY_TYPE" in
    socks5h) PROXY_SCHEME=socks5h ;;
    socks5)  PROXY_SCHEME=socks5 ;;
    http)    PROXY_SCHEME=http ;;
  esac
}

proxy_args() {
  if [[ "$PROXY_TYPE" == http ]]; then
    PROXY_ARGS=("--http_proxy=$PROXY_ADDRESS" --select_proxy_mode=only_http_proxy)
  else
    # socks5h 只在 env-only 下用于远程 DNS；graftcp 仍使用 socks5。
    PROXY_ARGS=("--socks5=$PROXY_ADDRESS" --select_proxy_mode=only_socks5)
  fi
}

arch_name() {
  case "$(uname -m)" in
    x86_64|amd64)        printf 'amd64' ;;
    aarch64|arm64)       printf 'arm64' ;;
    armv7l|armv7|armhf)  printf 'armv7' ;;
    i386|i486|i586|i686) printf '386' ;;
    *) return 1 ;;
  esac
}

mirror_url() {
  if [[ -n "$GRAFTCP_MIRROR" ]]; then
    printf '%s%s' "${GRAFTCP_MIRROR%/}" "$1"
  else
    printf '%s' "$1"
  fi
}

download_graftcp() {
  local arch base asset tmpdir expected actual ver ok=0
  local -a versions=("$GRAFTCP_VERSION")
  arch="$(arch_name)" || fail "不支持的 CPU 架构：$(uname -m)"
  command -v curl >/dev/null || fail "缺少 curl，无法下载预编译 graftcp。"
  command -v sha256sum >/dev/null || fail "缺少 sha256sum，无法校验下载文件。"
  # v0.10.0 的预编译包要求 glibc >= 2.38；老系统自动回退到 v0.9.0。
  [[ "$GRAFTCP_VERSION" == v0.9.0 ]] || versions+=(v0.9.0)
  mkdir -p "$GRAFTCP_BIN_DIR"

  for ver in "${versions[@]}"; do
    base="https://github.com/hmgle/graftcp/releases/download/${ver}"
    asset="graftcp_${ver}_linux-${arch}.tar.gz"
    tmpdir="$(mktemp -d "${GRAFTCP_BIN_DIR}/.download.XXXXXX")"

    printf '正在下载预编译 graftcp %s（%s）...\n' "$ver" "$arch" >&2
    if ! curl -fsSL --retry 3 --retry-all-errors --connect-timeout 10 "$(mirror_url "${base}/${asset}")" \
      -o "${tmpdir}/${asset}"; then
      warn "下载失败：${base}/${asset}"
      rm -rf "$tmpdir"
      continue
    fi
    if ! curl -fsSL --retry 3 --retry-all-errors --connect-timeout 10 "$(mirror_url "${base}/SHA256SUMS")" \
      -o "${tmpdir}/SHA256SUMS"; then
      warn "下载 SHA256SUMS 失败：$ver"
      rm -rf "$tmpdir"
      continue
    fi

    expected="$(awk -v name="$asset" '$2 == name {print $1}' "${tmpdir}/SHA256SUMS")"
    [[ -n "$expected" ]] || fail "SHA256SUMS 中找不到 $asset。"
    actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
    [[ "$actual" == "$expected" ]] || fail "graftcp 校验和不匹配，已丢弃下载文件。"

    tar -xzf "${tmpdir}/${asset}" -C "$tmpdir" || fail "解压 graftcp 失败。"
    [[ -f "${tmpdir}/usr/bin/graftcp" ]] || fail "预编译包中缺少 usr/bin/graftcp。"
    install -m 700 "${tmpdir}/usr/bin/graftcp" "${GRAFTCP_BIN_DIR}/graftcp"
    rm -rf "$tmpdir"

    if "${GRAFTCP_BIN_DIR}/graftcp" --help 2>&1 | grep -q -- '--socks5'; then
      ok=1
      GRAFTCP_VERSION="$ver"
      break
    fi
    warn "预编译包 $ver 无法在当前系统运行（常见原因：glibc 版本过低），尝试其他版本。"
  done

  (( ok )) || fail "预编译 graftcp 无法运行；请设置 GRAFTCP_BIN 指向可用的 graftcp，或从源码编译。"
  printf '已安装预编译 graftcp %s：%s\n' "$GRAFTCP_VERSION" "${GRAFTCP_BIN_DIR}/graftcp" >&2
}

find_graftcp() {
  local candidate help
  if [[ -n "${GRAFTCP_BIN:-}" ]]; then
    candidate="$GRAFTCP_BIN"
  elif [[ -x "${GRAFTCP_BIN_DIR}/graftcp" ]]; then
    candidate="${GRAFTCP_BIN_DIR}/graftcp"
  else
    candidate="$(command -v graftcp || true)"
  fi
  if [[ -z "$candidate" || ! -x "$candidate" ]]; then
    download_graftcp
    candidate="${GRAFTCP_BIN_DIR}/graftcp"
  fi
  [[ -x "$candidate" ]] || fail "graftcp 不可执行：$candidate"
  help="$("$candidate" --help 2>&1 || true)"
  [[ "$help" == *select_proxy_mode* && "$help" == *--socks5* ]] ||
    fail "graftcp 缺少 --socks5 或 --select_proxy_mode 参数：$candidate"
  GRAFTCP="$candidate"
}

ptrace_report() {
  local scope="未知" container="否" cap="" cap_dec="" result=""
  if [[ -r /proc/sys/kernel/yama/ptrace_scope ]]; then
    scope="$(< /proc/sys/kernel/yama/ptrace_scope)"
  fi
  if [[ -f /.dockerenv ]] || grep -qaE '(docker|containerd|kubepods)' /proc/1/cgroup 2>/dev/null; then
    container="是"
  fi
  if [[ -r /proc/self/status ]]; then
    cap="$(awk '/^CapEff:/{print $2}' /proc/self/status)"
  fi
  if [[ -n "$cap" ]]; then
    cap_dec=$((16#${cap: -8}))
    if (( (cap_dec & (1<<19)) != 0 )); then result="有"; else result="无"; fi
  fi

  printf 'ptrace 诊断：\n' >&2
  printf '  kernel.yama.ptrace_scope = %s（0/1 通常允许追踪子进程；2/3 会拒绝）\n' "$scope" >&2
  printf '  容器环境 = %s\n' "$container" >&2
  printf '  CAP_SYS_PTRACE = %s\n' "$result" >&2
  printf '  处理方式：以 root 设置 sysctl kernel.yama.ptrace_scope=1，或容器加 --cap-add=SYS_PTRACE --security-opt seccomp=unconfined；\n' >&2
  printf '            也可直接改用 PROXY_MODE=env-only（不依赖 ptrace）。\n' >&2
}

probe_ptrace() {
  local out
  [[ -n "$GRAFTCP" && -x "$GRAFTCP" ]] || return 1
  if out="$("$GRAFTCP" "${PROXY_ARGS[@]}" /bin/true 2>&1)"; then
    return 0
  fi
  warn "graftcp 的 ptrace 探测失败：${out:-无错误输出}"
  ptrace_report
  return 1
}

check_proxy() {
  local code
  command -v curl >/dev/null || fail "缺少 curl，无法进行代理连通性校验。"
  proxy_args
  if [[ "$PROXY_MODE" == env-only ]]; then
    code="$(env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      -u http_proxy -u https_proxy -u all_proxy \
      curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
      --proxy "${PROXY_SCHEME}://${PROXY_ADDRESS}" \
      --connect-timeout 8 --max-time 15 \
      https://oauth2.googleapis.com/token 2>/dev/null)" ||
      fail "无法通过 ${PROXY_SCHEME} 代理连接 oauth2.googleapis.com。"
  else
    code="$("$GRAFTCP" "${PROXY_ARGS[@]}" env \
      -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      -u http_proxy -u https_proxy -u all_proxy \
      curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
      --connect-timeout 8 --max-time 15 \
      https://oauth2.googleapis.com/token 2>/dev/null)" ||
      fail "无法通过 graftcp 和指定代理连接 oauth2.googleapis.com。"
  fi
  [[ "$code" =~ ^[1-5][0-9][0-9]$ ]] || fail "代理探测未收到 HTTP 响应（$code）。"
  printf '代理连通性校验通过（HTTP %s）。\n' "$code"
}

wrapper_mode() {
  local mode=""
  [[ -f "$TARGET" ]] && mode="$(sed -n 's/^PROXY_MODE=//p' "$TARGET" | head -1)"
  [[ "$mode" == auto ]] && mode=graftcp
  printf '%s\n' "${mode:-graftcp}"
}

paths() {
  local d found=0
  printf 'VS Code 插件本体（不修改）：\n'
  for d in "${HOME}/.vscode-server/extensions"/google.google-antigravity-* \
           "${HOME}/.vscode-server-insiders/extensions"/google.google-antigravity-*; do
    [[ -d "$d" ]] || continue
    printf '  %s\n' "$d"
    found=1
  done
  (( found )) || printf '  （未找到）\n'

  printf '远端 server bundle（仅上下文，不修改）：\n'
  for d in "${HOME}/.antigravity-ide-server/bin" "${HOME}/.antigravity-server/bin"; do
    [[ -d "$d" ]] && printf '  %s\n' "$d"
  done

  printf '唯一修改目标：%s\n' "$TARGET"
  printf '统一数据目录：%s\n' "$ANTISSH_DIR"
  printf '  原始 agy 备份：%s\n' "$BACKUP"
  printf '  预编译 graftcp：%s\n' "${GRAFTCP_BIN_DIR}/graftcp"
}

status() {
  local state original
  state="$(target_state)"
  original="$TARGET"
  [[ "$state" == wrapper ]] && original="$BACKUP"
  printf '目标：%s\n状态：%s\n原始 agy 版本：%s\n' \
    "$TARGET" "$state" "$(binary_version "$original")"
  [[ "$state" != updated ]] || printf '检测到 IDE 更新覆盖了 wrapper；重新 install 前会保留旧备份。\n'
  [[ "$state" != wrapper ]] || printf '代理模式：%s\n' "$(wrapper_mode)"
  if hub_running; then
    printf '检测到运行中的 agy --hub。\n'
  fi
}

write_wrapper() {
  local destination="$1" quoted_graftcp quoted_backup quoted_proxy quoted_type quoted_scheme quoted_mode
  printf -v quoted_graftcp '%q' "$GRAFTCP"
  printf -v quoted_backup '%q' "$BACKUP"
  printf -v quoted_proxy '%q' "$PROXY_ADDRESS"
  printf -v quoted_type '%q' "$PROXY_TYPE"
  printf -v quoted_scheme '%q' "$PROXY_SCHEME"
  printf -v quoted_mode '%q' "$PROXY_MODE"
  cat > "$destination" <<EOF
#!/usr/bin/env bash
$MARKER
set -e
GRAFTCP_BIN=$quoted_graftcp
ORIGINAL_BIN=$quoted_backup
PROXY_ADDRESS=$quoted_proxy
PROXY_TYPE=$quoted_type
PROXY_SCHEME=$quoted_scheme
PROXY_MODE=$quoted_mode

# IDE startup checks the binary version; no network is needed for that check.
if [[ "\${1:-}" == --version ]]; then
  exec "\$ORIGINAL_BIN" "\$@"
fi

# env-only: 不调用 graftcp / ptrace，仅设置代理环境变量。
if [[ "\$PROXY_MODE" == env-only ]]; then
  export NO_PROXY="localhost,127.0.0.1,::1\${NO_PROXY:+,\$NO_PROXY}"
  export no_proxy="localhost,127.0.0.1,::1\${no_proxy:+,\$no_proxy}"
  export HTTP_PROXY="\$PROXY_SCHEME://\$PROXY_ADDRESS"
  export HTTPS_PROXY="\$PROXY_SCHEME://\$PROXY_ADDRESS"
  export ALL_PROXY="\$PROXY_SCHEME://\$PROXY_ADDRESS"
  export http_proxy="\$PROXY_SCHEME://\$PROXY_ADDRESS"
  export https_proxy="\$PROXY_SCHEME://\$PROXY_ADDRESS"
  export all_proxy="\$PROXY_SCHEME://\$PROXY_ADDRESS"
  exec "\$ORIGINAL_BIN" "\$@"
fi

# graftcp ignores localhost by default, preserving the IDE's loopback hub.
if [[ "\$PROXY_TYPE" == http ]]; then
  proxy_args=("--http_proxy=\$PROXY_ADDRESS" --select_proxy_mode=only_http_proxy)
else
  proxy_args=("--socks5=\$PROXY_ADDRESS" --select_proxy_mode=only_socks5)
fi
exec "\$GRAFTCP_BIN" "\${proxy_args[@]}" env \\
  -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \\
  -u http_proxy -u https_proxy -u all_proxy \\
  "\$ORIGINAL_BIN" "\$@"
EOF
  chmod 700 "$destination"
}

install_wrapper() {
  local state version checksum temp original previous="" rotated="" backup_moved=0
  mkdir -p "$ANTISSH_DIR"
  state="$(target_state)"
  hub_running && fail "agy --hub 正在运行；请先关闭对应的 VS Code 远程窗口。"
  original="$TARGET"
  [[ "$state" == wrapper ]] && original="$BACKUP"
  version="$(binary_version "$original")"
  checksum="$(sha256sum "$original" | awk '{print $1}')"

  temp="$(mktemp "${TARGET}.antiagy-tmp.XXXXXX")"
  write_wrapper "$temp"
  if [[ "$state" == wrapper ]]; then
    previous="$(mktemp "${TARGET}.antiagy-prev.XXXXXX")"
    cp -p "$TARGET" "$previous"
  else
    if [[ "$state" == updated ]]; then
      rotated="${BACKUP}.previous.$(date -u +%Y%m%dT%H%M%SZ).$$"
      mv "$BACKUP" "$rotated"
    fi
    if ! mv "$TARGET" "$BACKUP"; then
      [[ -z "$rotated" ]] || mv "$rotated" "$BACKUP"
      rm -f "$temp"
      fail "无法备份原始 agy。"
    fi
    backup_moved=1
    if [[ "$(sha256sum "$BACKUP" | awk '{print $1}')" != "$checksum" ]]; then
      mv "$BACKUP" "$TARGET"
      [[ -z "$rotated" ]] || mv "$rotated" "$BACKUP"
      rm -f "$temp"
      fail "备份校验失败，原始 agy 已恢复。"
    fi
  fi

  if ! mv -f "$temp" "$TARGET"; then
    if (( backup_moved )); then
      mv "$BACKUP" "$TARGET"
      [[ -z "$rotated" ]] || mv "$rotated" "$BACKUP"
    fi
    [[ -z "$previous" ]] || rm -f "$previous"
    fail "无法写入 wrapper。"
  fi
  if [[ "$(binary_version "$TARGET" || true)" != "$version" ]]; then
    if (( backup_moved )); then
      mv -f "$BACKUP" "$TARGET"
      [[ -z "$rotated" ]] || mv "$rotated" "$BACKUP"
    else
      mv -f "$previous" "$TARGET"
    fi
    fail "wrapper 版本校验失败，已回滚。"
  fi
  [[ -z "$previous" ]] || rm -f "$previous"
  printf '已安装代理 wrapper：%s\n' "$TARGET"
  printf '代理模式：%s\n' "$PROXY_MODE"
  printf '原始二进制备份：%s\n' "$BACKUP"
  [[ -z "$rotated" ]] || printf '上一个版本的备份：%s\n' "$rotated"
  printf '请重新连接 VS Code 远程窗口；更新 agy 后可重运行本脚本。\n'
}

restore_wrapper() {
  local temp
  [[ -f "$TARGET" ]] || fail "未找到目标文件：$TARGET"
  is_wrapper "$TARGET" || fail "当前目标不是 antissh wrapper，不会覆盖它。"
  validate_binary "$BACKUP" >/dev/null
  hub_running && fail "agy --hub 正在运行；请先关闭对应的 VS Code 远程窗口。"
  temp="$(mktemp "${TARGET}.antiagy-restore.XXXXXX")"
  mv "$TARGET" "$temp"
  if ! mv "$BACKUP" "$TARGET"; then
    mv "$temp" "$TARGET"
    fail "恢复失败，wrapper 已放回原位。"
  fi
  rm -f "$temp"
  printf '已恢复原始 agy：%s\n' "$TARGET"
}

main() {
  local command="${1:-}"
  require_linux
  case "$command" in
    graftcp)
      [[ $# -eq 1 ]] || fail "graftcp 不接受其他参数。"
      find_graftcp
      printf 'graftcp：%s\n' "$GRAFTCP"
      printf '版本：%s\n' "$("$GRAFTCP" --version 2>&1 | head -1)"
      ;;
    status)
      [[ $# -eq 1 ]] || fail "status 不接受其他参数。"
      status
      ;;
    restore)
      [[ $# -eq 1 ]] || fail "restore 不接受其他参数。"
      restore_wrapper
      ;;
    paths)
      [[ $# -eq 1 ]] || fail "paths 不接受其他参数。"
      paths
      ;;
    check|install)
      [[ $# -eq 2 ]] || { usage; exit 2; }
      [[ "$PROXY_MODE" == auto || "$PROXY_MODE" == graftcp || "$PROXY_MODE" == env-only ]] ||
        fail "PROXY_MODE 只能是 auto、graftcp 或 env-only。"
      parse_proxy "$2"
      status
      if [[ "$PROXY_MODE" != env-only ]]; then
        find_graftcp
        proxy_args
        if ! probe_ptrace; then
          if [[ "$PROXY_MODE" == auto ]]; then
            warn "已自动回退到 env-only 模式。"
            PROXY_MODE=env-only
          else
            fail "ptrace 不可用；请设置 PROXY_MODE=env-only 或按上面的提示修复权限。"
          fi
        fi
      fi
      check_proxy
      [[ "$command" != install ]] || install_wrapper
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      usage
      exit 2
      ;;
  esac
}

main "$@"
