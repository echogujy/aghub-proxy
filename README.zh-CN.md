# aghub-proxy

为 **VS Code 的 Antigravity 插件**在 Linux/WSL 上提供免编译远程代理：用预编译 graftcp 包装 `agy --hub`，支持 ptrace 检测与 env-only 回退。

它只做一件事：包装插件启动的 `~/.gemini/bin/agy --hub`，让它的出站流量走你的代理。

[English](./README.md)

## 工作方式

- 检测架构与运行兼容性，从 `hmgle/graftcp` GitHub Releases 下载预编译包，用官方 `SHA256SUMS` 校验后安装到 `~/.gemini/bin/.aghub-proxy/graftcp`。默认 `v0.9.0`（兼容 glibc 2.35）；`v0.10.0` 要求 glibc >= 2.38，检测到无法运行会自动回退到 `v0.9.0`。
- 用 `graftcp ... /bin/true` 探测 ptrace；失败时打印诊断并自动切换到 `env-only`。
- 将 `~/.gemini/bin/agy` 替换为 wrapper，原始 ELF 备份到 `~/.gemini/bin/.aghub-proxy/agy.original`。
- `--version` 直接透传给原始二进制，避免 IDE 版本检查被代理逻辑拖慢。

目录结构：

```text
~/.gemini/bin/
├── agy                         # wrapper
├── agy.version.json            # 只读元数据
└── .aghub-proxy/
    ├── aghub-proxy.sh          # 本脚本
    ├── agy.original            # 原始 ELF 备份
    └── graftcp                 # 预编译二进制
```

wrapper 里写死了 graftcp 和备份的绝对路径，运行时不依赖脚本。脚本建议保留，用于 `status`、`restore`、修改代理或 IDE 更新后重装。

## 使用

```bash
mkdir -p ~/.gemini/bin/.aghub-proxy
curl -fL https://raw.githubusercontent.com/echogujy/antissh/main/aghub-proxy.sh \
  -o ~/.gemini/bin/.aghub-proxy/aghub-proxy.sh
chmod +x ~/.gemini/bin/.aghub-proxy/aghub-proxy.sh

S=~/.gemini/bin/.aghub-proxy/aghub-proxy.sh
bash "$S" graftcp                              # 仅检测/下载预编译 graftcp
bash "$S" check   socks5://127.0.0.1:7890      # 检查目标与代理连通性
bash "$S" install socks5://127.0.0.1:7890      # 关闭 VS Code 远程窗口后执行
bash "$S" status
bash "$S" restore                              # 恢复原始 agy
```

| 命令 | 作用 |
| --- | --- |
| `graftcp` | 检测架构并下载/校验预编译 graftcp，不修改 `agy`。 |
| `check` | 只读检查：目标是否合法、ptrace 是否可用、代理能否连通。 |
| `install` | 备份原始 `agy` 并安装 wrapper。执行前先关闭远程窗口。 |
| `status` | 只读查看：wrapper/原生、原始版本、代理模式、运行中的 hub。 |
| `restore` | 把 `agy.original` 放回。执行前先关闭远程窗口。 |

代理格式：`socks5://主机:端口`、`socks5h://主机:端口`、`http://主机:端口`。代理地址必须能从 Linux/WSL 内部访问。WSL 非 Mirrored 模式下需使用宿主机虚拟网卡地址，而不是 `127.0.0.1`。

### 代理模式

通过 `PROXY_MODE` 选择，默认 `auto`：

| 模式 | 行为 |
| --- | --- |
| `auto` | 探测 ptrace，可用则走 graftcp，否则回退 `env-only`。 |
| `graftcp` | 强制使用预编译 graftcp（依赖 ptrace）。 |
| `env-only` | 不使用 ptrace，仅导出 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY`（含小写）后启动原始 `agy`；支持 `socks5h://`。 |

```bash
PROXY_MODE=env-only bash "$S" install socks5://127.0.0.1:7890
```

### ptrace 受限时

`auto` 模式会打印诊断（`kernel.yama.ptrace_scope`、是否容器、`CAP_SYS_PTRACE`）并回退到 `env-only`。若强制 `PROXY_MODE=graftcp` 且 ptrace 被拒绝：

- 普通 Linux：`sudo sysctl kernel.yama.ptrace_scope=1`（`2`/`3` 会拒绝追踪）
- Docker：加 `--cap-add=SYS_PTRACE --security-opt seccomp=unconfined`
- 无法提权：直接用 `PROXY_MODE=env-only`

`env-only` 只在目标程序读取标准代理环境变量时有效；否则请用 TUN 模式或 Proxifier。

### 环境变量

| 变量 | 说明 |
| --- | --- |
| `GRAFTCP_VERSION` | 预编译包版本，默认 `v0.9.0` |
| `GRAFTCP_BIN` | 手动指定 graftcp 可执行文件，跳过下载 |
| `GRAFTCP_MIRROR` | 下载镜像前缀，例如 `https://ghproxy.net/` |

## 依赖

Bash >= 4、`curl`（建议 >= 7.71，支持 `--retry-all-errors`）、`tar`、`sha256sum`。不需要 Go、Git、Make 或 GCC。

## 致谢

- [hmgle/graftcp](https://github.com/hmgle/graftcp)：预编译包来源与代理核心
- [ccpopy/antissh](https://github.com/ccpopy/antissh)：上游思路
- [EmorZz1G/antigravity-agy-proxy](https://github.com/EmorZz1G/antigravity-agy-proxy)：`env-only` 模式参考
