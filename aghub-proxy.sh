#!/usr/bin/env bash
# aghub-proxy: zero-build proxy for the VS Code Antigravity extension on Linux/WSL.
# Wraps agy --hub with prebuilt graftcp, ptrace detection, and an env-only fallback.
set -euo pipefail
umask 077

TARGET="${HOME}/.gemini/bin/agy"
# All managed data lives in one hidden directory next to agy, independent of where this script is placed.
DATA_DIR="${HOME}/.gemini/bin/.aghub-proxy"
BACKUP="${DATA_DIR}/agy.original"
MARKER="# Managed by aghub-proxy (VS Code agy hub)"
GRAFTCP=""

# Prebuilt graftcp from hmgle/graftcp GitHub Releases
GRAFTCP_VERSION="${GRAFTCP_VERSION:-v0.9.0}"
GRAFTCP_BIN_DIR="${DATA_DIR}"
# Example: GRAFTCP_MIRROR=https://ghproxy.net/
GRAFTCP_MIRROR="${GRAFTCP_MIRROR:-}"

# auto | graftcp | env-only
PROXY_MODE="${PROXY_MODE:-auto}"
PROXY_TYPE=""
PROXY_SCHEME=""
PROXY_ADDRESS=""
declare -a PROXY_ARGS=()

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

warn() {
  printf 'Warning: %s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage:
  bash aghub-proxy.sh graftcp                       # detect/download prebuilt graftcp only
  bash aghub-proxy.sh check   socks5://127.0.0.1:7890
  bash aghub-proxy.sh install socks5://127.0.0.1:7890
  bash aghub-proxy.sh status
  bash aghub-proxy.sh restore

Proxy formats: socks5://host:port, socks5h://host:port, http://host:port.
Username/password authentication is not supported.
Proxy mode (PROXY_MODE, default: auto):
  auto      Prefer graftcp; fall back to env-only if the ptrace probe fails.
  graftcp   Force prebuilt graftcp (requires ptrace).
  env-only  Only set proxy environment variables; no ptrace (containers/restricted kernels).

Other environment variables:
  GRAFTCP_VERSION   Prebuilt package version, default v0.9.0 (v0.10.0 needs glibc >= 2.38).
  GRAFTCP_BIN       Explicit path to a graftcp executable.
  GRAFTCP_MIRROR    Download mirror prefix, e.g. https://ghproxy.net/

For Linux/WSL only. Targets ~/.gemini/bin/agy managed by the VS Code Antigravity extension.
EOF
}

require_linux() {
  [[ "$(uname -s)" == Linux ]] || fail "This script supports Linux/WSL only; use Proxifier on Windows."
  [[ "${BASH_VERSINFO[0]}" -ge 4 ]] || fail "Bash >= 4 is required."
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
  is_elf "$1" || fail "Not a native Linux ELF executable: $1"
  [[ -x "$1" ]] || fail "File is not executable: $1"
  version="$(binary_version "$1")" || fail "Cannot read a version from agy --version: $1"
  printf '%s\n' "$version"
}

target_state() {
  [[ -f "$TARGET" ]] || fail "Target not found: $TARGET. Open the VS Code Antigravity remote window once first."
  [[ ! -L "$TARGET" && ! -L "$BACKUP" ]] || fail "Target or backup is a symlink; please inspect it manually."
  if is_wrapper "$TARGET"; then
    [[ -f "$BACKUP" ]] || fail "Wrapper detected but the original backup is missing: $BACKUP"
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
    fail "Target is neither a native agy nor a wrapper from this script: $TARGET"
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
    fail "Proxy must be socks5://host:port, socks5h://host:port or http://host:port"
  PROXY_TYPE="${BASH_REMATCH[1]}"
  port="${BASH_REMATCH[3]}"
  (( 10#$port >= 1 && 10#$port <= 65535 )) || fail "Proxy port out of range: $port"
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
    # socks5h is only used for remote DNS in env-only mode; graftcp still uses socks5.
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
  arch="$(arch_name)" || fail "Unsupported CPU architecture: $(uname -m)"
  command -v curl >/dev/null || fail "curl is required to download prebuilt graftcp."
  command -v sha256sum >/dev/null || fail "sha256sum is required to verify downloads."
  # v0.10.0 prebuilt binaries require glibc >= 2.38; older systems fall back to v0.9.0.
  [[ "$GRAFTCP_VERSION" == v0.9.0 ]] || versions+=(v0.9.0)
  mkdir -p "$GRAFTCP_BIN_DIR"

  for ver in "${versions[@]}"; do
    base="https://github.com/hmgle/graftcp/releases/download/${ver}"
    asset="graftcp_${ver}_linux-${arch}.tar.gz"
    tmpdir="$(mktemp -d "${GRAFTCP_BIN_DIR}/.download.XXXXXX")"

    printf 'Downloading prebuilt graftcp %s (%s)...\n' "$ver" "$arch" >&2
    if ! curl -fsSL --retry 3 --retry-all-errors --connect-timeout 10 "$(mirror_url "${base}/${asset}")" \
      -o "${tmpdir}/${asset}"; then
      warn "Download failed: ${base}/${asset}"
      rm -rf "$tmpdir"
      continue
    fi
    if ! curl -fsSL --retry 3 --retry-all-errors --connect-timeout 10 "$(mirror_url "${base}/SHA256SUMS")" \
      -o "${tmpdir}/SHA256SUMS"; then
      warn "Failed to download SHA256SUMS for $ver"
      rm -rf "$tmpdir"
      continue
    fi

    expected="$(awk -v name="$asset" '$2 == name {print $1}' "${tmpdir}/SHA256SUMS")"
    [[ -n "$expected" ]] || fail "No checksum entry for $asset in SHA256SUMS."
    actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
    [[ "$actual" == "$expected" ]] || fail "graftcp checksum mismatch; discarding download."

    tar -xzf "${tmpdir}/${asset}" -C "$tmpdir" || fail "Failed to extract graftcp."
    [[ -f "${tmpdir}/usr/bin/graftcp" ]] || fail "Archive is missing usr/bin/graftcp."
    install -m 700 "${tmpdir}/usr/bin/graftcp" "${GRAFTCP_BIN_DIR}/graftcp"
    rm -rf "$tmpdir"

    if "${GRAFTCP_BIN_DIR}/graftcp" --help 2>&1 | grep -q -- '--socks5'; then
      ok=1
      GRAFTCP_VERSION="$ver"
      break
    fi
    warn "Prebuilt package $ver cannot run on this system (often due to old glibc); trying another version."
  done

  (( ok )) || fail "No usable prebuilt graftcp. Set GRAFTCP_BIN to a working binary or build from source."
  printf 'Installed prebuilt graftcp %s: %s\n' "$GRAFTCP_VERSION" "${GRAFTCP_BIN_DIR}/graftcp" >&2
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
  [[ -x "$candidate" ]] || fail "graftcp is not executable: $candidate"
  help="$("$candidate" --help 2>&1 || true)"
  [[ "$help" == *select_proxy_mode* && "$help" == *--socks5* ]] ||
    fail "graftcp is missing --socks5 or --select_proxy_mode: $candidate"
  GRAFTCP="$candidate"
}

ptrace_report() {
  local scope="unknown" container="no" cap="" cap_dec="" result=""
  if [[ -r /proc/sys/kernel/yama/ptrace_scope ]]; then
    scope="$(< /proc/sys/kernel/yama/ptrace_scope)"
  fi
  if [[ -f /.dockerenv ]] || grep -qaE '(docker|containerd|kubepods)' /proc/1/cgroup 2>/dev/null; then
    container="yes"
  fi
  if [[ -r /proc/self/status ]]; then
    cap="$(awk '/^CapEff:/{print $2}' /proc/self/status)"
  fi
  if [[ -n "$cap" ]]; then
    cap_dec=$((16#${cap: -8}))
    if (( (cap_dec & (1<<19)) != 0 )); then result="yes"; else result="no"; fi
  fi

  printf 'ptrace diagnostics:\n' >&2
  printf '  kernel.yama.ptrace_scope = %s (0/1 usually allow tracing child processes; 2/3 deny)\n' "$scope" >&2
  printf '  Container = %s\n' "$container" >&2
  printf '  CAP_SYS_PTRACE = %s\n' "$result" >&2
  printf '  Fix: as root set sysctl kernel.yama.ptrace_scope=1, or for Docker add\n' >&2
  printf '       --cap-add=SYS_PTRACE --security-opt seccomp=unconfined;\n' >&2
  printf '       alternatively use PROXY_MODE=env-only (no ptrace required).\n' >&2
}

probe_ptrace() {
  local out
  [[ -n "$GRAFTCP" && -x "$GRAFTCP" ]] || return 1
  if out="$("$GRAFTCP" "${PROXY_ARGS[@]}" /bin/true 2>&1)"; then
    return 0
  fi
  warn "graftcp ptrace probe failed: ${out:-no error output}"
  ptrace_report
  return 1
}

check_proxy() {
  local code
  command -v curl >/dev/null || fail "curl is required for the proxy connectivity check."
  proxy_args
  if [[ "$PROXY_MODE" == env-only ]]; then
    code="$(env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      -u http_proxy -u https_proxy -u all_proxy \
      curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
      --proxy "${PROXY_SCHEME}://${PROXY_ADDRESS}" \
      --connect-timeout 8 --max-time 15 \
      https://oauth2.googleapis.com/token 2>/dev/null)" ||
      fail "Cannot reach oauth2.googleapis.com via ${PROXY_SCHEME} proxy."
  else
    code="$("$GRAFTCP" "${PROXY_ARGS[@]}" env \
      -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      -u http_proxy -u https_proxy -u all_proxy \
      curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
      --connect-timeout 8 --max-time 15 \
      https://oauth2.googleapis.com/token 2>/dev/null)" ||
      fail "Cannot reach oauth2.googleapis.com via graftcp and the specified proxy."
  fi
  [[ "$code" =~ ^[1-5][0-9][0-9]$ ]] || fail "Proxy probe received no HTTP response ($code)."
  printf 'Proxy connectivity OK (HTTP %s).\n' "$code"
}

wrapper_mode() {
  local mode=""
  [[ -f "$TARGET" ]] && mode="$(sed -n 's/^PROXY_MODE=//p' "$TARGET" | head -1)"
  [[ "$mode" == auto ]] && mode=graftcp
  printf '%s\n' "${mode:-graftcp}"
}

status() {
  local state original
  state="$(target_state)"
  original="$TARGET"
  [[ "$state" == wrapper ]] && original="$BACKUP"
  printf 'Target: %s\nStatus: %s\nOriginal agy version: %s\n' \
    "$TARGET" "$state" "$(binary_version "$original")"
  [[ "$state" != updated ]] || printf 'IDE update overwrote the wrapper; a fresh install will keep the previous backup.\n'
  [[ "$state" != wrapper ]] || printf 'Proxy mode: %s\n' "$(wrapper_mode)"
  if hub_running; then
    printf 'Detected a running agy --hub.\n'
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

# env-only: no graftcp/ptrace; only set proxy environment variables.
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
  mkdir -p "$DATA_DIR"
  state="$(target_state)"
  hub_running && fail "agy --hub is running; close the VS Code remote window first."
  original="$TARGET"
  [[ "$state" == wrapper ]] && original="$BACKUP"
  version="$(binary_version "$original")"
  checksum="$(sha256sum "$original" | awk '{print $1}')"

  temp="$(mktemp "${TARGET}.aghub-tmp.XXXXXX")"
  write_wrapper "$temp"
  if [[ "$state" == wrapper ]]; then
    previous="$(mktemp "${TARGET}.aghub-prev.XXXXXX")"
    cp -p "$TARGET" "$previous"
  else
    if [[ "$state" == updated ]]; then
      rotated="${BACKUP}.previous.$(date -u +%Y%m%dT%H%M%SZ).$$"
      mv "$BACKUP" "$rotated"
    fi
    if ! mv "$TARGET" "$BACKUP"; then
      [[ -z "$rotated" ]] || mv "$rotated" "$BACKUP"
      rm -f "$temp"
      fail "Failed to back up the original agy."
    fi
    backup_moved=1
    if [[ "$(sha256sum "$BACKUP" | awk '{print $1}')" != "$checksum" ]]; then
      mv "$BACKUP" "$TARGET"
      [[ -z "$rotated" ]] || mv "$rotated" "$BACKUP"
      rm -f "$temp"
      fail "Backup verification failed; original agy has been restored."
    fi
  fi

  if ! mv -f "$temp" "$TARGET"; then
    if (( backup_moved )); then
      mv "$BACKUP" "$TARGET"
      [[ -z "$rotated" ]] || mv "$rotated" "$BACKUP"
    fi
    [[ -z "$previous" ]] || rm -f "$previous"
    fail "Failed to install the wrapper."
  fi
  if [[ "$(binary_version "$TARGET" || true)" != "$version" ]]; then
    if (( backup_moved )); then
      mv -f "$BACKUP" "$TARGET"
      [[ -z "$rotated" ]] || mv "$rotated" "$BACKUP"
    else
      mv -f "$previous" "$TARGET"
    fi
    fail "Wrapper version check failed; rolled back."
  fi
  [[ -z "$previous" ]] || rm -f "$previous"
  printf 'Installed proxy wrapper: %s\n' "$TARGET"
  printf 'Proxy mode: %s\n' "$PROXY_MODE"
  printf 'Original binary backup: %s\n' "$BACKUP"
  [[ -z "$rotated" ]] || printf 'Previous backup: %s\n' "$rotated"
  printf 'Reconnect the VS Code remote window. Re-run this script after agy updates.\n'
}

restore_wrapper() {
  local temp
  [[ -f "$TARGET" ]] || fail "Target file not found: $TARGET"
  is_wrapper "$TARGET" || fail "Current target is not a wrapper from this script; refusing to overwrite."
  validate_binary "$BACKUP" >/dev/null
  hub_running && fail "agy --hub is running; close the VS Code remote window first."
  temp="$(mktemp "${TARGET}.aghub-restore.XXXXXX")"
  mv "$TARGET" "$temp"
  if ! mv "$BACKUP" "$TARGET"; then
    mv "$temp" "$TARGET"
    fail "Restore failed; wrapper has been put back."
  fi
  rm -f "$temp"
  printf 'Restored original agy: %s\n' "$TARGET"
}

main() {
  local command="${1:-}"
  require_linux
  case "$command" in
    graftcp)
      [[ $# -eq 1 ]] || fail "graftcp takes no extra arguments."
      find_graftcp
      printf 'graftcp: %s\n' "$GRAFTCP"
      printf 'Version: %s\n' "$("$GRAFTCP" --version 2>&1 | head -1)"
      ;;
    status)
      [[ $# -eq 1 ]] || fail "status takes no extra arguments."
      status
      ;;
    restore)
      [[ $# -eq 1 ]] || fail "restore takes no extra arguments."
      restore_wrapper
      ;;
    check|install)
      [[ $# -eq 2 ]] || { usage; exit 2; }
      [[ "$PROXY_MODE" == auto || "$PROXY_MODE" == graftcp || "$PROXY_MODE" == env-only ]] ||
        fail "PROXY_MODE must be auto, graftcp or env-only."
      parse_proxy "$2"
      status
      if [[ "$PROXY_MODE" != env-only ]]; then
        find_graftcp
        proxy_args
        if ! probe_ptrace; then
          if [[ "$PROXY_MODE" == auto ]]; then
            warn "Automatically falling back to env-only mode."
            PROXY_MODE=env-only
          else
            fail "ptrace is unavailable; set PROXY_MODE=env-only or fix permissions as described above."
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
