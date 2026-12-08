# Keyhole Windows 客户端

在 Windows 的独立窗口里打开 Mac 上的微信、Telegram、Claude 或其他 Keyhole 目标应用。一个托盘管理多个连接，每个连接有自己的窗口、服务地址、登录状态和图标。

## 使用

1. 启动 `KeyholeClient.exe`，点击「添加应用」。填写名称和 Keyhole 服务的 HTTPS 地址。只填域名会自动补上 HTTPS。
2. 点击「打开」。登录后，窗口和应用列表会显示 Mac 上该应用的原图标。同一个连接再次打开时会激活已有窗口。
3. 需要一键打开时，在应用列表点击「桌面快捷方式」。快捷方式保存连接 ID，可以在客户端运行中或关闭时直接打开对应的应用。创建前请将 exe 放在打算长期使用的位置。

「保留此连接的登录状态」会保留当前服务的会话 Cookie；服务端的过期和撤销规则仍生效。「记住 Keyhole 服务密码」是单独的选项，仅支持 HTTPS。密码使用当前 Windows 用户的 DPAPI 加密，并绑定连接 ID 和服务来源。打开连接遇到登录页时客户端尝试登录一次；密码失效可以手动登录或在「编辑」里替换。这里填写的是 Keyhole 服务密码。

远端窗口默认无边框，登录后收起工具栏，画面按比例完整显示。按 F10 临时显示工具栏，可以接管控制或退出登录。按 F11 切换全屏。按住 Alt 用左键拖动画面可移动窗口，拖动边缘或角落可调整大小。托盘可调出工具栏、恢复标准窗口边框或重新连接。「关闭窗口时隐藏到托盘」和「窗口跟随画面比例」可逐个设置。旧版 Mac 服务未提供图标时使用默认图标。升级旧 Windows 客户端时，会将原有服务地址和窗口偏好导入为第一条连接；首次连接需要重新登录。

## 一台 Mac 提供多个应用

每个 `keyhole serve` 实例只采集一个目标。要同时提供三个应用，在 Mac 分别启动三个实例，每个实例使用自己的状态目录、监听端口和对外域名。Windows 连接名称只用于识别，服务端的 `--target` 决定实际打开哪个应用。

例如，给 Telegram 配置服务时，在它自己的终端中执行下面的命令。将示例域名替换为自己的域名，把对应的 HTTPS 反向代理指向该实例的回环端口。

```sh
export KEYHOLE_STATE_DIR="$HOME/Library/Application Support/Keyhole-Telegram"
keyhole set-password
keyhole serve --target Telegram --port 8788 --behind-proxy \
  --allowed-host telegram.example.com --log-dir "$HOME/Library/Logs/Keyhole-Telegram"
```

| 应用 | 目标示例 | 示例端口 | 部署注意 |
| --- | --- | --- | --- |
| 微信 | `WeChat` | 8787 | 可沿用原有微信服务 |
| Telegram | `Telegram` | 8788 | 独立目录、密码、端口和代理站点 |
| Claude | `Claude` | 8789 | 独立实例；主机所有者接受该目标的完整访问权限后，按服务端提示显式指定 `--i-understand-full-access` |

安装名称不同时可用实际 bundle identifier 作为目标。服务要求的 macOS 屏幕录制和辅助功能权限，以及应用自身的后台输入兼容性，见[主项目说明](../../README.zh-CN.md)。域名、TLS 和代理转发配置见[Caddy 部署说明](../../docs/caddy.md)。

## 构建与测试

需要 Windows x64、Rust MSVC 工具链、Visual Studio C++ Build Tools 和 Windows SDK。运行时需要 Microsoft Edge WebView2 Runtime。

```powershell
cargo test --locked --manifest-path platform/windows/Cargo.toml
cargo build --release --locked --manifest-path platform/windows/Cargo.toml
```

产物为 `platform/windows/target/release/KeyholeClient.exe`。窗口和 WebView 由 Tao、Wry 承载，网页端的解码、按键和输入法逻辑与浏览器版本共用。Windows DPAPI、ShellLink 和 WebView2 扩展在本目录实现。macOS 主机服务位于仓库根目录的 Swift Package 中。

Windows 图形集成测试在 `tools/verify/` 中。它们启动实际 EXE，使用独立的临时配置和合成画面。`borderless.py` 验证全幅画面和 F10/F11；`login.py` 验证凭据提交、失败处理与证书错误。运行所需的 Python 包见各脚本开头。
