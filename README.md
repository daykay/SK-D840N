# ZWRT 自用固件构建仓库

本仓库用于维护基于 [fxfall/ZWRT](https://github.com/fxfall/ZWRT) `next` 分支的全机型固件编译配置，支持通过 GitHub Actions 云端编译，也提供兼容 Debian / Ubuntu 的本地编译脚本，并可自动发布到 GitHub Releases。

## 支持机型

机型清单由 `configs/targets.json` 统一维护，共 39 款（含上游 `docs/flashing/README.md` 所列 32 款、上游新增机型及 AC2100）。其中支持 FTTR 下行 mini-OLT 的 8 款机型已在对应配置中开启 `CONFIG_PACKAGE_zte-fttrd=y` 与 `CONFIG_PACKAGE_luci-app-zte-fttr=y`：

`dcmg150`、`fxm6000`、`g7615av5`、`g7615v2`、`g7715v5`、`g7611v2`、`g100s-17n3`、`g7606v6`

> 注：`f7615uv3b`、`g1615-cmcc` 在上游标注无下行 mini-OLT/FTTR，因此未启用 `zte-fttrd`。

## 目录结构

```text
.
├── .github/workflows/build-firmware.yml  # GitHub Actions 云端构建流程
├── build.sh                              # Debian / Ubuntu 本地编译脚本
├── configs/
│   ├── targets.json                      # 全机型清单（含平台、产物、FTTR 标记）
│   ├── base.config                       # 所有机型共用的基础编译选项
│   ├── <key>.config                      # 各机型的目标设备选择与 FTTR 开关
│   └── ac2100.config                     # AC2100 独立完整配置（ramips/mt7621）
└── files/                                # 编译时覆盖到固件 rootfs 的自定义文件
    └── etc/
        ├── apk/repositories.d/customfeeds.list
        └── uci-defaults/zzzz-vantage-theme
```

编译时会按 `configs/base.config` + `configs/<key>.config`（AC2100 仅 `configs/ac2100.config`）生成 `.config`，再执行 `make defconfig`。

## GitHub Actions 云编译

工作流文件：`.github/workflows/build-firmware.yml`

### 触发方式

- 定时触发：每天北京时间 `04:07` 自动编译全部机型。
- 手动触发：`Actions` → `Build Firmware` → `Run workflow`，可填写 `targets`（`all` 或逗号分隔的机型 key，如 `sk-d840n,g7615av5`）。

### 构建流程

1. 安装 Debian / Ubuntu 构建依赖。
2. 完整克隆 `fxfall/ZWRT` 的 `next` 分支（保留完整提交历史，保证固件版本号正确）。
3. 恢复并保存 `zwrt/.ccache` 与 `zwrt/dl` 缓存；每个目标独立缓存键，ccache 始终启用。
4. 添加 Vantage feed、自定义 rootfs 文件、Vantage 官方签名公钥以及 `fwupdate` 配置。
5. 更新并安装 feeds，按机型合并 `.config`（自动确保 `CONFIG_DEVEL=y` 与 `CONFIG_CCACHE=y`）。
6. 下载源码并编译固件；各 matrix 任务上传产物与机型发布说明。
7. `release` 任务合并所有机型产物到**同一个 GitHub Release**：
   - `tag_name` 为 `ZWRT-BUILD-YYYYMMDD`（北京时间日期）；
   - 发布前删除旧的 `ZWRT-BUILD-*` Release 与标签；
   - 上传全部 sysupgrade、initramfs 与软件包清单。

### 产物命名

每个机型的产物以 `<image_prefix>-<model>-...` 命名，例如：

- `zwrt-zte-zx279133-skyworth_sk-d840n-squashfs-sysupgrade-<rev>.bin`
- `zwrt-zte-zx279133-skyworth_sk-d840n-initramfs.itb`
- `packages-skyworth_sk-d840n.txt`

`ZX279132` DTS 机型使用 `zwrt-zte-zx279132` 前缀，`ZX279128` / `ZX279131` 分别使用 `zwrt-zx279128-generic` / `zwrt-zx279131-generic`，AC2100 使用 `zwrt-ramips-mt7621`；部分仅内存版机型按上游设置只输出 initramfs 镜像。

## 本地编译（Debian / Ubuntu）

根目录的 `build.sh` 复刻云端工作流逻辑，默认每次运行都会拉取上游最新 `next` 提交，并复用已有 `.ccache`、`dl`、`build_dir`、`staging_dir` 以加快增量编译。

### 基本用法

```bash
# 默认编译全部 39 款机型
./build.sh

# 只编译单个或多个机型
./build.sh sk-d840n
./build.sh g7615av5 g7615v2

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

所有机型的固件产物平铺在 `release/`，汇总发布说明为 `release/release-notes.md`，各机型详情见 `release/.notes/`。

使用默认参数（未加 `--no-upload`）时，脚本会先删除旧的 `ZWRT-BUILD-*` Release 与标签，再创建 `ZWRT-BUILD-YYYYMMDD` 并一次性上传全部产物。

## 配置维护说明

- 新增机型：在 `configs/targets.json` 增加条目，并新建 `configs/<key>.config`（写入 `CONFIG_TARGET_*_DEVICE_*`；FTTR 机型再写入 `CONFIG_PACKAGE_zte-fttrd=y` 与 `CONFIG_PACKAGE_luci-app-zte-fttr=y`）。
- 通用选项统一维护在 `configs/base.config`；AC2100 使用独立 `configs/ac2100.config`。
- 所有配置均已包含 `CONFIG_DEVEL=y` 与 `CONFIG_CCACHE=y`，云编译和本地脚本也会自动检查补全。
- `files/` 目录会在编译前复制进上游 `zwrt/files/`，用于放置首次启动脚本、apk 源配置等；Vantage 签名公钥和 `fwupdate` 配置由构建流程自动生成。

## 刷机说明与风险提示

- `squashfs-sysupgrade` 镜像用于系统内升级；`initramfs` 镜像用于首次刷入或救援。
- 刷机前请确认机型与固件匹配，并备份原厂固件及设备关键分区。
- 首次启动后建议立即修改默认登录密码。
- 注意：固件内 `luci-app-fwupdate` 会按修订号从 Release 附件中选取第一个匹配的 `sysupgrade` 镜像；由于所有机型共用同一个 Release，在线升级时请务必核对附件机型，避免误刷其他型号固件。

## 上游与依赖

- 固件源码：[fxfall/ZWRT](https://github.com/fxfall/ZWRT)（`next` 分支）
- Vantage 主题：[anothaDev/luci-theme-vantage](https://github.com/anothaDev/luci-theme-vantage)
