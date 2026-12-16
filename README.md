<p align="center"><img src="XinhuManager.png" width="96" alt="心狐管理"></p>
<h1 align="center">心狐管理 · 公开预览版</h1>
<p align="center"><strong>0.1.0</strong>　·　Apple Silicon　·　macOS 26 及以上　·　简体中文</p>

在菜单栏查看 Mac 的实时负载，在主窗口检查进程、温度、功耗和磁盘空间。基础功能无需登录，也无需安装其他应用。首次启动会打开系统概览。关闭主窗口后，点击菜单栏的资源读数可以继续使用。

[下载预览版与 SHA-256 校验文件](https://github.com/Kiriusss/xinhu-manager/releases/tag/public-v0.1.0) · [版本计划](RELEASES.md) · [个人版分支](https://github.com/Kiriusss/xinhu-manager/tree/main)

## 安装与校验

1. 从同一条预发布记录下载 ZIP 和同名的 `.sha256` 文件。在下载目录中执行以下命令，确认结果为 `OK`。
2. 解压并将「心狐管理公开版.app」拖到「应用程序」目录。公开版拥有独立的应用标识和偏好设置，可以和个人版共存。
3. 预览包采用本地临时签名，未经 Apple Developer ID 签名或公证。签名校验只检查包内容的一致性，无法证明开发者身份。如果系统阻止启动，建议按下方步骤自行构建。请保留系统安全保护。

```sh
shasum -a 256 -c XinhuManager-Public-0.1.0-macOS-arm64.zip.sha256
```

## 常用功能

| 位置 | 可以做什么 |
| --- | --- |
| 菜单栏 | 查看 CPU、内存、上传下载和功耗，调整显示方式与页面顺序。点狐狸图标保持唤醒，显示器仍可熄屏 |
| 系统概览与传感器 | 查看负载、温度、功耗、内存、网络、磁盘和风扇趋势。按分组搜索、收藏读数或导出 CSV |
| 硬件档案 | 查看本机芯片、核心与缓存、内存、Metal、存储和显示信息，按需导出报告 |
| 进程管理 | 按 CPU、内存、磁盘和网络排序，查看连接详情，确认后请求本人运行的普通应用退出 |
| 性能测试 | 单项或组合跑分，限时进行稳定性测试，设置温度上限，查看本机测试记录 |
| 空间清理 | 先扫描再勾选，经确认后将符合条件的缓存和日志移至废纸篓。大文件分析只查看元数据 |

传感器可用性随芯片和系统变化。缺失或无法确认的读数显示为横线或隐藏。压力测试会提高负载，运行时请留意散热和其他任务。分数仅供相同测试版本间比较。扫描受限目录时，macOS 可能询问文件访问权限。扫描不完整时请留意界面提示。

## 按需启用

从主窗口「维护 → 功能设置」或齿轮菜单进入。以下三项**默认全部关闭**，可以独立启用。启用一个集成不会自动打开系统代理或 TUN，也不会自动修复配置。

- **Clash Verge**　在快捷面板查看本机 Mihomo 的实时流量和当前模式。手动切换代理时只处理当前主网络服务中已经指向本机混合端口的代理。遇到其他代理、PAC 或代理守卫时停止。TUN 通过本机套接字切换，配置重载后原应用可能恢复自己的偏好。
- **CC Switch**　在用量页只读本机 SQLite 数据库，按时间范围统计费用、Token 和请求量。面板显示最近五条已入库请求，约每秒刷新。首字和速度旁的「≈」表示估算，缺失时显示横线。离开该页后停止查询，不读取会话正文。
- **Codex 连接修复**　在「Codex 修复」页主动读取配置。「备份并修复」只备份并调整当前用户 `~/.codex/config.toml` 的 `features.respect_system_proxy`。单独选择联网检测才调用已安装桌面端的诊断工具。停用此集成保留用户已确认的配置变更和备份。

### 原应用的菜单栏图标

接管 Clash Verge 或 CC Switch 后，默认尝试隐藏该应用的菜单栏图标，原窗口与服务继续运行。「功能设置」中可分别取消自动隐藏。正常退出或取消接管时，只恢复心狐管理曾隐藏的图标。两个版本同时接管时，最后一个解除接管的实例负责恢复。

自动隐藏依赖 macOS 的菜单栏偏好格式。系统拒绝访问时，可以自行在「系统设置 → 菜单栏」中调整。若选择自动处理，请了解完全磁盘访问权限会扩大应用可访问的数据范围，再决定是否为所用版本单独授权并重新启动。其他集成与基本监控无需为隐藏图标而授权。异常退出后若图标未恢复，可从访达重新打开管理器并关闭接管，或在系统设置中手动恢复。

## 本地构建

在 Apple Silicon Mac 上准备含 macOS 26 或更新 SDK 的 Xcode、Swift 6 和稳定版 Rust/Cargo。首次构建可能需要联网下载 Cargo.lock 固定的依赖。

```sh
git clone --branch public --single-branch https://github.com/Kiriusss/xinhu-manager.git
cd xinhu-manager
./build.sh
codesign --verify --deep --strict 'build-only/心狐管理公开版.app'
```

构建脚本只写入项目的 `build-only/`。运行 `./package.sh` 可执行完整构建、隔离测试和压缩包回读检查，产物写入 `dist/`。测试使用临时配置、模拟数据库和短时负载，默认不改动系统代理、菜单栏图标或真实 Codex 配置。

硬件采样使用 AppleSMC 和 IOReport 等系统接口。部分温度键的选取参考了 [Stats 的传感器资料](https://github.com/exelban/stats/blob/master/Modules/Sensors/values.swift)。菜单栏图标管理的技术背景见 [Tuck 的 macOS 27 记录](https://github.com/beaugunderson/tuck/blob/main/CLAUDE.md#macos-27-the-window-model-does-not-apply)。
