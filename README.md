# aghub-proxy

Zero-build proxy for the **VS Code Antigravity extension** on Linux/WSL: wraps `agy --hub` with prebuilt graftcp, ptrace detection, and an env-only fallback.

It does one thing: wrap the `~/.gemini/bin/agy --hub` binary that the extension launches on the remote machine, so its outbound traffic goes through your proxy.

[中文文档](./README.zh-CN.md)

## How it works

- Detects CPU architecture and runtime compatibility, then downloads a prebuilt `graftcp` from `hmgle/graftcp` GitHub Releases. The archive is verified with the official `SHA256SUMS` and installed to `~/.gemini/bin/.aghub-proxy/graftcp`. Default version is `v0.9.0` (works with glibc 2.35); `v0.10.0` needs glibc >= 2.38 and automatically falls back to `v0.9.0` if it cannot run.
- Probes ptrace with `graftcp ... /bin/true`. On failure it prints diagnostics and switches to `env-only`.
- Replaces `~/.gemini/bin/agy` with a wrapper. The original ELF is backed up to `~/.gemini/bin/.aghub-proxy/agy.original`.
- `--version` is passed straight to the original binary so IDE version checks stay fast.

Data layout:

```text
~/.gemini/bin/
├── agy                         # wrapper
├── agy.version.json            # read-only metadata
└── .aghub-proxy/
    ├── aghub-proxy.sh          # this script
    ├── agy.original            # original ELF backup
    └── graftcp                 # prebuilt binary
```

The wrapper hardcodes absolute paths for graftcp and the backup, so it does not depend on this script at runtime. Keep the script for `status`, `restore`, changing the proxy, or reinstalling after an IDE update.

## Usage

```bash
mkdir -p ~/.gemini/bin/.aghub-proxy
curl -fL https://raw.githubusercontent.com/echogujy/antissh/main/aghub-proxy.sh \
  -o ~/.gemini/bin/.aghub-proxy/aghub-proxy.sh
chmod +x ~/.gemini/bin/.aghub-proxy/aghub-proxy.sh

S=~/.gemini/bin/.aghub-proxy/aghub-proxy.sh
bash "$S" graftcp                              # detect/download prebuilt graftcp only
bash "$S" check   socks5://127.0.0.1:7890      # check target and proxy connectivity
bash "$S" install socks5://127.0.0.1:7890      # close the VS Code remote window first
bash "$S" status
bash "$S" restore                              # restore the original agy
```

| Command | What it does |
| --- | --- |
| `graftcp` | Detect architecture and download/verify prebuilt graftcp. Does not touch `agy`. |
| `check` | Read-only check: valid ELF/wrapper, ptrace availability, proxy reachability. |
| `install` | Back up the original `agy` and install the wrapper. Close the remote window first. |
| `status` | Read-only view: wrapper/native, original version, proxy mode, running hub. |
| `restore` | Put `agy.original` back. Close the remote window first. |

Proxy formats: `socks5://host:port`, `socks5h://host:port`, `http://host:port`. The address must be reachable from inside Linux/WSL. For WSL without Mirrored mode, use the host's virtual network address instead of `127.0.0.1`.

### Proxy modes

Controlled by `PROXY_MODE` (default `auto`):

| Mode | Behaviour |
| --- | --- |
| `auto` | Probe ptrace; use graftcp if available, otherwise fall back to `env-only`. |
| `graftcp` | Force prebuilt graftcp (requires ptrace). |
| `env-only` | No ptrace; only export `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` (and lowercase) before launching the original `agy`. Supports `socks5h://`. |

```bash
PROXY_MODE=env-only bash "$S" install socks5://127.0.0.1:7890
```

### When ptrace is restricted

`auto` prints diagnostics (`kernel.yama.ptrace_scope`, container detection, `CAP_SYS_PTRACE`) and falls back to `env-only`. If you force `PROXY_MODE=graftcp` and ptrace is denied:

- Plain Linux: `sudo sysctl kernel.yama.ptrace_scope=1` (`2`/`3` deny tracing).
- Docker: add `--cap-add=SYS_PTRACE --security-opt seccomp=unconfined`.
- No privilege escalation: use `PROXY_MODE=env-only`.

`env-only` only works if the target program honours standard proxy environment variables. Otherwise use TUN mode or Proxifier.

### Environment variables

| Variable | Description |
| --- | --- |
| `GRAFTCP_VERSION` | Prebuilt package version, default `v0.9.0`. |
| `GRAFTCP_BIN` | Explicit path to a graftcp executable; skips download. |
| `GRAFTCP_MIRROR` | Download mirror prefix, e.g. `https://ghproxy.net/`. |

## Requirements

Bash >= 4, `curl` (>= 7.71 recommended for `--retry-all-errors`), `tar`, `sha256sum`. No Go, Git, Make or GCC needed.

## Credits

- [hmgle/graftcp](https://github.com/hmgle/graftcp) — prebuilt binaries and proxy core
- [ccpopy/antissh](https://github.com/ccpopy/antissh) — upstream idea
- [EmorZz1G/antigravity-agy-proxy](https://github.com/EmorZz1G/antigravity-agy-proxy) — `env-only` reference
