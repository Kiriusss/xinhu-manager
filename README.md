<p align="center">
  <img src="XinhuManager.png" alt="心狐管理" width="104">
</p>

<h1 align="center">心狐管理</h1>

<p align="center">一枚菜单栏图标，查看 Mac 负载、管理本地推理服务和心狐应用。</p>

<p align="center"><strong>v3.1</strong> · Apple Silicon · macOS 26+ · Swift 6 / C++ / Rust</p>

## 从菜单栏使用

单击心狐图标打开面板，右键可直接访问模型服务、同步快捷面板、输入法设置和保持唤醒。菜单栏支持仅图标、上下行网速、功耗、网速与功耗、解码与内存五种布局。

| 面板 | 常用操作 |
| --- | --- |
| 概览 | 查看 CPU、GPU、统一内存、网络与功耗，按需启停模型 |
| 硬件 | 查看负载曲线、温度、功耗与传感器读数 |
| 模型 | 选择上下文和默认思考强度，查看预填与解码速度、缓存命中率、首词延迟及草稿接受率 |
| 模块 | 查看同步队列、打开项目和同步策略，调整输入法偏好，管理独立图标 |

点击面板左上角的 **心狐 Logo** 可切换保持唤醒。开启时显示太阳标记，显示器仍会按系统设置熄屏。关闭开关或退出管理器会释放本次唤醒请求。

## 心狐应用集成

- [心狐同步](https://github.com/Kiriusss/MoonFoxSync) 提供备份目标、连接、项目、调度和传输汇总。关闭独立图标后，仍可访问原快捷面板。退出管理器时同步会恢复独立图标。
- [心狐输入法](https://github.com/Kiriusss/xinhu-ime) 激活后可以在原图标位置显示中、英或越，并显示云联想标记。管理器可调整常用偏好和十组模糊音。当前模式通过本机通知传递，不包含按键、输入文字或候选词。独立图标选项会保存到输入法配置。
- 本地扩展可使用 JSON 提供状态和应用入口。字段、目录与示例见 [模块接口说明](MODULES.md)。

## 构建

需要 macOS 26 或更高版本、支持 macOS 26 SDK 的 Xcode 工具链、Swift 6、Clang 和 Rust 稳定版。仓库包含 Cargo 锁文件，首次构建可能需要下载依赖。

```sh
git clone https://github.com/Kiriusss/xinhu-manager.git
cd xinhu-manager
./build.sh --build-only
codesign --verify --deep --strict "build-only/心狐管理.app"
```

安装前先退出旧版心狐管理。运行 `./build.sh` 会重新构建并安装至 `/Applications`，已有的同标识应用会移至用户目录下的备份位置。构建脚本采用本地临时签名。首次可执行 `open "/Applications/心狐管理.app" --args --show` 打开面板。

硬件采样使用 AppleSMC、IOReport 等本机接口，传感器可用性随系统和机型而变化。PSVR 在界面中单独显示。当前硬件标题和传感器选择针对 M5 Max、36 GB 统一内存的开发机。

## 可选的本地模型服务

硬件监控可独立运行。模型控制脚本面向已部署的 Qwen4 35B-A3B 与 DFlash2 环境，仅监听本机 `127.0.0.1:8000`。仓库不含模型权重、推理运行时、客户端凭据或运行数据。

| 组件 | 默认位置 |
| --- | --- |
| 启停脚本与 Python 控制程序 | 仓库 `scripts/` 下的文件按同名放入 `~/scripts/` |
| Splash 1.8.1 | `~/.local/opt/splash-1.8.1-arm64-macos26/` |
| 主模型与草稿模型 | `~/.local/share/qwen4-splash/models/` |
| 服务状态与日志 | `~/.local/state/qwen4-splash/` |

窗口有 **128K、256K、384K、512K** 四档，默认为 128K。可按请求覆盖默认思考强度。输入、思考、输出共享窗口，实际可用长度还受内存和客户端设置影响。

`scripts/qwen4-client-context.py` 是针对现有本机 DSH、CC Switch 和 Claude Code 配置的可选适配器。部署该脚本后，服务启动成功会尝试同步窗口。它要求三个 DSH 配置、本机提供者模板与 CC Switch 数据库均已存在。先运行以下命令进行只读检查。

```sh
/usr/bin/python3 -I -B scripts/qwen4-client-context.py 128K --check
```

没有这套客户端配置时，可只部署两个 Shell 启停脚本和 `qwen4-splash-control.py`。适配器只处理指定回环地址上的本机模型。旧数值备份保存在 `~/.local/share/xinhu-manager/context-backups/`。

## 测试

```sh
cargo test --manifest-path input-config/Cargo.toml --locked
/usr/bin/python3 -B tests/test-sync.py
```

输入法组件测试使用隔离配置。窗口同步测试使用临时用户目录和模拟数据库，检查四档窗口、非本机提供者保护、重复执行、并发修改和回滚。

在已安装 DeepSeek Harness 桌面版、Homebrew Node 与 DSH CLI 的开发机上，运行 `/usr/bin/python3 -B tests/test-sync.py --adapters` 还会离线核对桌面端和命令行端准备发送的输出额度。
