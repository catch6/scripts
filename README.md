# scripts

各类实用脚本集合。

## Ubuntu 服务器初始化

以下脚本面向国内网络环境，请按系统版本选择。

| Ubuntu 版本 | 脚本 |
| --- | --- |
| 22.04 LTS | [u22.sh](u22.sh) |
| 24.04 LTS | [u24.sh](u24.sh) |
| 26.04 LTS | [u26.sh](u26.sh) |

### 使用方法

在交互式终端中，按系统版本复制对应命令。

**Ubuntu 22.04 LTS**

```bash
curl -fsSL https://fastly.jsdelivr.net/gh/catch6/scripts/u22.sh | sudo bash
```

**Ubuntu 24.04 LTS**

```bash
curl -fsSL https://fastly.jsdelivr.net/gh/catch6/scripts/u24.sh | sudo bash
```

**Ubuntu 26.04 LTS**

```bash
curl -fsSL https://fastly.jsdelivr.net/gh/catch6/scripts/u26.sh | sudo bash
```

默认逐项确认，直接回车表示启用；确认配置摘要后才开始执行。使用 `-y` 或 `--yes` 跳过确认并启用全部选项；使用 `-h` 或 `--help` 查看帮助。

### 初始化内容

- 固定执行：更新系统软件包、安装常用工具、设置 Vim 全局默认选项和 `Asia/Shanghai` 时区。
- 可选（默认启用）：禁用 cloud-init、切换至中科大 APT 镜像、配置国内 NTP 对时、调整 THP / sysctl / journald、安装并配置 Docker Engine 和 Compose 插件。

脚本会修改系统配置。依赖 cloud-init 的服务器应跳过禁用选项；已有 Docker 配置的服务器应先备份 `/etc/docker/daemon.json` 或跳过 Docker 步骤。

## 许可证

[木兰宽松许可证第 2 版](LICENSE)
