# ZWRT 自用固件构建仓库

本仓库用于维护基于 [fxfall/ZWRT](https://github.com/fxfall/ZWRT) `next` 分支的固件编译配置，支持通过 GitHub Actions 云端编译，也提供兼容 Debian / Ubuntu 的本地编译脚本，并可自动发布到 GitHub Releases。

## 支持机型

| 目标 key | 机型 | 平台 | 配置文件 | 固件 model |
| --- | --- | --- | --- | --- |
| `sk-d840n` | Skyworth SK-D840N | `zte/zx279133` | `configs/sk-d840n.config` | `skyworth_sk-d840n` |
| `ac2100` | Xiaomi Mi Router AC2100 | `ramips/mt7621` | `configs/ac2100.config` | `xiaomi_mi-router-ac2100` |

## 目录结构

```text
.
├── .github/workflows/build-firmware.yml  # GitHub Actions 云端构建流程
├── build.sh                              # Debian / Ubuntu 本地编译脚本
├── configs/
│   ├── sk-d840n.config                   # SK-D840N 精简编译配置
│   └── ac2100.config                     # AC2100 精简编译配置
└── files/                                # 编译时覆盖到固件 rootfs 的自定义文件
    └── etc/
        ├── apk/repositories.d/customfeeds.list
        └── uci-defaults/zzzz-vantage-theme
```

## GitHub Actions 云编译

工作流文件：`.github/workflows/build-firmware.yml`

### 触发方式

- 定时触发：每天北京时间 `04:07` 自动编译全部目标。
- 手动触发：`Actions` → `Build Firmware` → `Run workflow`，选择编译目标：
  - `all`（默认）：同时编译 SK-D840N 与 AC2100
  - `sk-d840n`
  - `ac2100`

### 构建流程

1. 安装 Debian / Ubuntu 构建依赖。
2. 完整克隆 `fxfall/ZWRT` 的 `next` 分支（保留完整提交历史，保证固件版本号正确）。
3. 恢复并保存 `zwrt/.ccache` 与 `zwrt/dl` 缓存；ccache 与 dl 缓存始终启用。
4. 添加 Vantage feed、自定义 rootfs 文件、Vantage 官方签名公钥以及 `fwupdate` 配置。
5. 更新并安装 feeds，应用对应 `.config`（自动确保 `CONFIG_DEVEL=y` 与 `CONFIG_CCACHE=y`）。
6. 下载源码并编译固件。
7. 汇总所有机型的产物并生成发布说明，合并发布到同一个 GitHub Release：
   - `tag_name` 与 `name` 均为北京时间日期（`YYYY-MM-DD`，如 `2026-12-26`）；
   - 保留所有历史 Release；当天已有 Release 时，仅删除其中本次机型对应的旧固件镜像（`.bin` / `.itb`）并上传新镜像；
   - 上传当天所有机型的 sysupgrade、initramfs 与软件包清单。

### 产物命名

- SK-D840N：
  - `zwrt-zte-zx279133-skyworth_sk-d840n-squashfs-sysupgrade-<rev>.bin`
  - `zwrt-zte-zx279133-skyworth_sk-d840n-initramfs.itb`
  - `packages-skyworth_sk-d840n.txt`
- AC2100：
  - `zwrt-ramips-mt7621-xiaomi_mi-router-ac2100-squashfs-sysupgrade-<rev>.bin`
  - `zwrt-ramips-mt7621-xiaomi_mi-router-ac2100-initramfs-kernel.bin`
  - `packages-xiaomi_mi-router-ac2100.txt`

## 本地编译（Debian / Ubuntu）

根目录的 `build.sh` 复刻云端工作流逻辑，默认每次运行都会拉取上游最新 `next` 提交，并复用已有 `.ccache`、`dl`、`build_dir`、`staging_dir` 以加快增量编译。

### 基本用法

```bash
# 默认编译全部目标（sk-d840n + ac2100）
./build.sh

# 只编译单个目标
./build.sh sk-d840n
./build.sh ac2100

# 只本地编译，不上传 Release
./build.sh --no-upload

# 指定并行编译任务数
./build.sh -j 8
```

### 选项

| 选项 | 说明 |
| --- | --- |
| `-j, --jobs N` | 并行编译任务数，默认 `nproc` |
| `--no-upload` | 只编译，不发布 GitHub Release |
| `--skip-deps` | 跳过 Debian / Ubuntu 依赖检查与安装 |
| `-h, --help` | 显示帮助 |

### 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `GITHUB_TOKEN` / `GH_TOKEN` | 空 | GitHub 上传 Token，需要 `contents: write` 权限；未设置时会尝试 `gh auth token` |
| `GITHUB_REPOSITORY` | 从当前仓库 `origin` 推断 | `owner/repo`，用于发布 Release 与生成 `fwupdate` 配置 |
| `ZWRT_DIR` | `$HOME/ZWRT` | 上游源码目录；存在时会 fetch + reset 到最新 `next` |
| `RELEASE_DIR` | `<脚本目录>/release` | 本地产物输出目录 |
| `JOBS` | `nproc` | 并行编译任务数 |

### 上传 Release 的认证方式

```bash
# 方式一：环境变量
export GITHUB_TOKEN=ghp_xxxxxxxxxxxxxxxx

# 方式二：已安装并登录 gh CLI
gh auth login
./build.sh
```

### 本地输出

产物位于 `release/<model>/`：

```text
release/
├── skyworth_sk-d840n/          # SK-D840N 的 sysupgrade / initramfs / manifest / release-notes.md
└── xiaomi_mi-router-ac2100/    # AC2100 的 sysupgrade / initramfs / manifest / release-notes.md
```

使用默认参数（未加 `--no-upload`）时，脚本会按北京时间日期（`YYYY-MM-DD`）创建或更新 Release，保留所有历史 Release；当天已有 Release 时仅替换本次机型的旧镜像包并上传新产物；合并后的发布说明位于 `release/release-notes.md`。

## 配置维护说明

- 编译配置为精简版 `.config`，仅保留实际生效的选项；新增或删除功能时直接修改 `configs/sk-d840n.config` 或 `configs/ac2100.config`。
- 两个配置均已包含 `CONFIG_DEVEL=y` 与 `CONFIG_CCACHE=y`，云编译和本地脚本也会自动检查补全。
- `files/` 目录会在编译前复制进上游 `zwrt/files/`，用于放置首次启动脚本、apk 源配置等；Vantage 签名公钥和 `fwupdate` 配置由构建流程自动生成。

## 刷机说明与风险提示

- `squashfs-sysupgrade` 镜像用于系统内升级；`initramfs` 镜像用于首次刷入或救援。
- 刷机前请确认机型与固件匹配，并备份原厂固件及设备关键分区。
- 首次启动后建议立即修改默认登录密码。

## 上游与依赖

- 固件源码：[fxfall/ZWRT](https://github.com/fxfall/ZWRT)（`next` 分支）
- Vantage 主题：[anothaDev/luci-theme-vantage](https://github.com/anothaDev/luci-theme-vantage)
