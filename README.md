# VS Code Antigravity 插件远程代理

只做一件事：为 **VS Code 的 Antigravity 插件**在远程 Linux/WSL 上启动的 `~/.gemini/bin/agy --hub` 配置代理。

不处理：Antigravity CLI、旧版 `language_server`、server 手动安装、Windows/macOS 原生客户端。

## 目录归属：哪些才是插件的内容

| 路径 | 是什么 | 本仓库是否修改 |
| --- | --- | --- |
| `~/.vscode-server/extensions/google.google-antigravity-*/` | VS Code 端插件本体（扩展代码） | 否 |
| `~/.antigravity-ide-server/bin/<版本>-<commit>/` | 插件 2.x 下载到远端的 server bundle，含 `extensions/agy` 和旧版 `extensions/antigravity/bin/language_server_linux_x64` | 否，仅用 `paths` 展示 |
| `~/.antigravity-server/bin/<版本>-<commit>/` | 1.x 遗留 server bundle，含 `language_server_linux_x64` | 否 |
| `~/.gemini/bin/agy` | 2.6+ 的 Hub 后端二进制，由 `~/.gemini/bin/agy.version.json` 中记录的自动更新器下载，插件以 `agy --hub` 启动 | **是，唯一修改目标** |
| `~/.gemini/bin/agy.version.json` | agy 的版本/更新元数据 | 否，只读 |
| `~/.gemini/bin/.antissh-dir/` | 本脚本的统一数据目录，存放备份和 graftcp | 是，由脚本管理 |

目录结构：

```text
~/.gemini/bin/
├── agy                         # wrapper
├── agy.version.json            # 只读元数据
└── .antissh-dir/
    ├── antissh.sh              # 本脚本（建议放这里）
    ├── agy.original            # 原始 ELF 备份
    └── graftcp                 # 预编译二进制
```

运行 `bash antissh.sh paths` 可查看当前机器上实际存在的目录及其角色。

## 工作方式

- 检测架构与运行兼容性，从 `hmgle/graftcp` GitHub Releases 下载预编译包，用官方 `SHA256SUMS` 校验后安装到 `~/.gemini/bin/.antissh-dir/graftcp`。默认 `v0.9.0`（兼容 glibc 2.35）；`v0.10.0` 要求 glibc >= 2.38，检测到无法运行会自动回退到 `v0.9.0`。
- 用 `graftcp ... /bin/true` 探测 ptrace；失败时打印诊断并自动切换到 `env-only`。
- 将 `~/.gemini/bin/agy` 替换为 wrapper，原始 ELF 备份到 `~/.gemini/bin/.antissh-dir/agy.original`。
- `--version` 直接透传给原始二进制，避免 IDE 版本检查被代理逻辑拖慢。

## 使用

建议把脚本也放进统一数据目录，之后所有操作都只用这一条路径：

```bash
mkdir -p ~/.gemini/bin/.antissh-dir
curl -fL https://raw.githubusercontent.com/echogujy/antissh/main/antissh.sh \
  -o ~/.gemini/bin/.antissh-dir/antissh.sh
chmod +x ~/.gemini/bin/.antissh-dir/antissh.sh

S=~/.gemini/bin/.antissh-dir/antissh.sh
bash "$S" paths                                # 看清目录归属
bash "$S" graftcp                              # 仅检测/下载预编译 graftcp
bash "$S" check   socks5://127.0.0.1:7890      # 检查目标与代理连通性
bash "$S" install socks5://127.0.0.1:7890      # 关闭 VS Code 远程窗口后安装
bash "$S" status
bash "$S" restore                              # 恢复原始 agy
```

`install` 完成后，`~/.gemini/bin/agy` 这个 wrapper 已经写死了 graftcp 和备份的绝对路径，**运行时不再依赖 `antissh.sh`**。脚本建议保留，用于后续 `status`、`restore`、修改代理或 IDE 更新后重新 `install`。

### 各命令做什么

| 命令 | 作用 |
| --- | --- |
| `paths` | 只读展示目录归属：插件本体、server bundle、唯一修改目标、统一数据目录 |
| `graftcp` | 只检测架构并下载/校验预编译 graftcp，不修改 `agy` |
| `check` | 只读检查目标是否为合法 ELF/wrapper、ptrace 是否可用、代理能否连通 Google 端点 |
| `install` | 实际安装：备份原始 `agy` → 生成 wrapper → 后续启动插件时自动走代理 |
| `status` | 只读查看：目标是 wrapper 还是原生、原始版本、代理模式、是否有 `agy --hub` 在跑 |
| `restore` | 卸载代理：把 `.antissh-dir/agy.original` 放回 `~/.gemini/bin/agy`（需先关闭远程窗口） |

代理格式：`socks5://主机:端口`、`socks5h://主机:端口`、`http://主机:端口`。代理地址必须能从 Linux/WSL 内部访问。WSL 非 Mirrored 模式下需使用宿主机虚拟网卡地址，可参考 `%USERPROFILE%\.wslconfig` 的 `networkingMode=mirrored`。

### 代理模式

通过环境变量 `PROXY_MODE` 选择，默认 `auto`：

| 模式 | 行为 |
| --- | --- |
| `auto` | 探测 ptrace，可用则走 graftcp，否则自动回退 `env-only` |
| `graftcp` | 强制使用预编译 graftcp（依赖 ptrace） |
| `env-only` | 不调用 ptrace，仅导出 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY`（含小写）后启动原始 `agy`；支持 `socks5h://` |

```bash
PROXY_MODE=env-only bash antissh.sh install socks5://127.0.0.1:7890
```

### ptrace 受限时

`auto` 模式探测失败会打印 `kernel.yama.ptrace_scope`、是否容器、`CAP_SYS_PTRACE` 诊断，并自动切换到 `env-only`。若强制 `PROXY_MODE=graftcp` 且 ptrace 被拒绝：

- 普通 Linux：`sudo sysctl kernel.yama.ptrace_scope=1`（`2`/`3` 会拒绝追踪）
- Docker 容器：加 `--cap-add=SYS_PTRACE --security-opt seccomp=unconfined`
- 无法提权：直接用 `PROXY_MODE=env-only`

`env-only` 依赖目标程序读取标准代理环境变量；对不读取这些变量的连接无效，此时请用 TUN 模式或 Proxifier。

### 其他环境变量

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
