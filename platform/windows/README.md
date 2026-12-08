# Keyhole Windows 客户端

在 Windows 的独立窗口里打开 Mac 上的微信、Telegram、Claude 或其他 Keyhole 目标应用。一个托盘管理多个连接，每个连接有自己的窗口、服务地址、登录状态和图标。

## 使用

1. 启动 `KeyholeClient.exe`，点击「添加应用」。填写名称和 Keyhole 服务的 HTTPS 地址。只填域名会自动补上 HTTPS。
2. 点击「打开」。登录后，Windows 任务栏、Alt+Tab、应用托盘和连接列表都使用 Mac 上该应用的图标。同一个连接再次打开时会激活已有窗口。
3. 点击该连接的「加入开始菜单」。以后按 Win 键搜索连接名称（例如“微信”），或在开始菜单的「所有应用 → Keyhole」里打开它。喜欢桌面入口时，也可点「桌面快捷方式」。两个入口可以同时使用，均只携带连接 ID。应用已经打开时，会激活原有窗口。

管理页的搜索框按名称或域名筛选这台 Windows 电脑已保存的连接。匹配唯一一项时按 Enter 打开。有多个匹配项时按 Enter 或 ↓ 聚焦第一项，再用 Tab 选择具体连接。清空搜索框即可显示全部。

如果电脑上也装了同名应用，可以把连接命名为「微信（Mac）」，在开始菜单里就能直接区分。修改连接名称后，客户端会同步更新自己创建的入口。

「保留此连接的登录状态」会保留当前服务的会话 Cookie，服务端决定过期和撤销时间。「记住 Keyhole 服务密码」是单独的选项，仅支持 HTTPS。密码使用当前 Windows 用户的 DPAPI 加密，并绑定连接 ID 和服务来源。打开连接遇到登录页时客户端尝试登录一次。已连接的新版服务明确报告会话到期或正常停服，且恢复后要求登录时，客户端也会尝试一次。主动退出、撤销会话或密码错误后会停在登录页，可以手动登录或在「编辑」里更换服务密码。

远端窗口默认无边框。把鼠标移到顶部中央，拖动把手可移动窗口，旁边的按钮可最小化、最大化或还原、关闭。键盘上按 F6 可聚焦这些按钮，用 Tab 选择、Enter 执行。按住 Alt 用左键拖动画面也可以移动窗口，拖动边缘可调整大小。F10 显示工具栏，F11 切换全屏。

「窗口跟随画面比例」默认启用。普通窗口贴合远端画面，并在识别出四个圆角时沿远端轮廓显示。全屏时按屏幕空间等比放大，两端比例不同时会留边，以保留完整内容。

按 F10 可查看当前连接的往返耗时、绘制帧率、码率与采集到浏览器绘制的估算耗时。控制者可在「画质」选择「主机默认」「节省流量」或「优先细节」，选择会影响同一服务的所有观看者。旧版服务可能没有这些控件。

需要改变 Mac 应用本身的大小时，在该服务启动参数中添加 `--allow-window-resize`。等第一帧出现，在 F10 工具栏点击「匹配 Mac 窗口」，可随时选择「还原 Mac 窗口尺寸」。如果同一应用的另一个窗口已取得焦点，还原仍作用于原窗口，并保留当前焦点。拖动 Windows 窗口边缘和点击「适应窗口」只调整本地布局。Mac 用户移动或改变过尺寸的窗口保留手动布局。

如果希望 Mac 主窗口随 Windows 窗口边缘一起变化，在 F10 工具栏点击「跟随本地大小」。该会话会临时停用 Windows 窗口的自动比例调整，Mac 只接收合并后的最新尺寸。点击「停止跟随并还原」会恢复最初的 Mac 窗口大小并退出跟随。切换控制者、隐藏窗口或断线结束本次跟随。默认仍然是本地适应画面。

Mac 应用有多个普通窗口时，主控可在 HTTPS 连接点击「独立窗口预览」选择一个单独打开。这需要 macOS 14.2 或更高版本和可用的辅助功能窗口保护。子窗默认用于观看。主连接处于后台输入模式时，可在子窗点「启用点击和滚动」操作所选窗口，输入文字或拖动请使用主窗口。[单应用功能对照、浏览器画中画及验收步骤](../../docs/single-app.md)

要让微信里的控件响应鼠标悬停，在 Mac 的微信服务启动参数里加上 `--allow-takeover`。按 F10 打开工具栏，点击「模式：后台」切换到「模式：接管」。此模式会把目标应用切到 Mac 前台并移动真实光标，默认需要 Mac 本地空闲 3 秒。每次更换控制者或断线重连后需重新选择。

新建的连接默认有独立的应用托盘图标。关掉远端窗口会隐藏到托盘并暂停该窗口的视频，点击图标即可恢复。并排显示的其他应用继续推流。右键应用图标可以断开该连接。关闭管理页后可以从 Keyhole 总托盘重新打开，退出整个客户端请使用总托盘的「退出 Keyhole」。现有连接继续使用各自保存的关闭行为，可在「编辑」中更改。

每个应用会记住普通窗口的位置和大小。最大化后退出，再打开时会恢复最大化状态；点击还原会回到原来的位置。在连接管理页只改「窗口跟随画面比例」或关闭到托盘的偏好，可以直接保存并继续使用当前会话。

要一边查看资料一边回复消息，把鼠标移到窗口顶部中央，点击图钉「窗口置顶」。置顶时图钉高亮，再点一次即可取消。每个连接单独记住这个选择，切换全屏或重开窗口后仍然生效。

用中文输入法时，本地预编辑框跟随你上次点击的画面位置。调整窗口大小或在 1:1 模式下滚动后，正在输入的文字仍会留在可见区域；选定文字后才发送到 Mac。

旧版 Mac 服务未提供图标时使用默认图标。升级旧 Windows 客户端时，会将原有服务地址和窗口偏好导入为第一条连接；首次连接需要重新登录。

### 文件、图片与剪贴板

两个方向由 Mac 服务分别开启，默认都关闭。Windows 和浏览器共用服务端的传输页面，使用当前连接的登录会话和控制权。

| 方向 | Mac 启动参数 | Windows 操作 |
| --- | --- | --- |
| Windows → Mac | `--allow-upload` | 在目标应用中点好要粘贴的位置，再把文件拖到远端画面，或用 Ctrl+V 粘贴图片。上传结束后，页面显示 Mac 是否接受了粘贴。 |
| Mac → Windows | `--allow-clipboard-out` | 在远端目标应用里执行复制。页面会尝试把文字或图片写入 Windows 剪贴板，未成功时提供「复制」或「保存」按钮。文件会出现在接收卡片里，点击文件名可选择本机保存位置。 |

要用 Windows 的 Ctrl+C 触发 Mac 的 Cmd+C，还需要该实例开启 `--allow-copy`。上传文件和截图不需要额外开启 `--allow-paste`。单个文件的默认上限为 100 MiB，实际限制以服务器下发的配置为准。旧服务、只读服务以及没有控制权的连接均不会获得相应的传输权限。[服务端传输说明](../../docs/transfer.md)

## 一台 Mac 提供多个应用

每个 `keyhole serve` 实例只采集一个目标。要同时提供三个应用，在 Mac 分别启动三个实例，每个实例使用自己的状态目录、监听端口和对外域名。Windows 连接名称只用于识别，服务端的 `--target` 决定实际打开哪个应用。

并行运行命令行服务时，为每个目标准备一份位于独立路径的可执行文件。项目在 macOS 27 上观察到，从同一个可执行文件启动的两个进程可能抢到对方的采集队列，导致其中一个窗口没有画面。独立文件副本在该机器的四次测试中均正常，硬链接仍会出现冲突。[多实例实测](../../docs/deviations.md#capture-and-video-m2)

例如，给 Telegram 配置服务时，在它自己的终端中执行下面的命令。将示例域名替换为自己的域名，把对应的 HTTPS 反向代理指向该实例的回环端口。

```sh
export KEYHOLE_STATE_DIR="$HOME/Library/Application Support/Keyhole-Telegram"
mkdir -p -m 700 "$KEYHOLE_STATE_DIR/bin"
# 首次部署，在仓库根目录完成 swift build -c release 后执行。升级前先停止该实例。
cp -p .build/release/keyhole "$KEYHOLE_STATE_DIR/bin/keyhole"
"$KEYHOLE_STATE_DIR/bin/keyhole" set-password
"$KEYHOLE_STATE_DIR/bin/keyhole" serve --target Telegram --port 8788 --behind-proxy --notify-badges \
  --allowed-host telegram.example.com --log-dir "$HOME/Library/Logs/Keyhole-Telegram"
```

| 应用 | 目标示例 | 示例端口 | 部署注意 |
| --- | --- | --- | --- |
| 微信 | `WeChat` | 8787 | 可沿用原有微信服务 |
| Telegram | `Telegram` | 8788 | 独立目录、密码、端口和代理站点 |
| Claude | `Claude` | 8789 | 独立实例；主机所有者接受该目标的完整访问权限后，按服务端提示显式指定 `--i-understand-full-access` |

安装名称不同时可用实际 bundle identifier 作为目标。服务要求的 macOS 屏幕录制和辅助功能权限，以及应用自身的后台输入兼容性，见[主项目说明](../../README.zh-CN.md)。域名、TLS 和代理转发配置见[Caddy 部署说明](../../docs/caddy.md)。

### 托盘新动态提醒

在希望发提醒的 Mac 实例启动参数里加上 `--notify-badges`，并允许该实例使用 macOS 辅助功能。只要 Windows 保持登录和连接，即使窗口已隐藏、视频已暂停，Mac 也会检查目标应用的 Dock 角标。当未读数增加或从无标记变成有标记时，Windows 显示该应用名和「有新动态」，对应托盘图标短暂闪烁，随后保留红点。打开窗口会清除本地提醒。横幅的展示遵循 Windows 通知设置。

右键某个应用的托盘图标，选择「静音提醒 1 小时」。这段时间内，该应用的后台新动态只留静态红点，Windows 不弹系统通知，图标也不闪。其他应用继续正常提醒。可以从同一菜单提前恢复，重启客户端仍按原定时间到期。恢复时不补发静音期间的通知。

该提醒只有一个事件，不包含发送者、消息正文或未读数量。只弹 macOS 系统横幅、从不改变 Dock 角标的应用，需要通过应用自己的通知钩子触发同一事件。在钩子中设置与服务一致的 `KEYHOLE_STATE_DIR`，运行 `keyhole notify` 即可。首次连接只记录当前角标，断线期间的事件不会补发。

要先验证托盘链路，可在 Windows 登录后把 Telegram 窗口藏到托盘，然后在 Mac 的另一个终端运行下面的命令。成功后应只有 Telegram 的图标闪烁，点击提醒会恢复该窗口。

```sh
export KEYHOLE_STATE_DIR="$HOME/Library/Application Support/Keyhole-Telegram"
"$KEYHOLE_STATE_DIR/bin/keyhole" notify
```

服务的空闲会话默认 10 分钟过期，心跳和提醒都不会延长登录时间。需要更长后台监听时，可以按实例设置已有的 `--idle-timeout-min`，例如 `--idle-timeout-min 480`。这样会同时延长该实例闲置控制会话的有效期。`--session-hours` 仍限制绝对有效期。

## 打开窗口时看到输入限制

按 F10 打开工具栏。有输入限制时，「输入状态」会列出受影响的是点击、滚动、按键还是文字。Mac 服务观测到前台应用切换后暂停的后台输入，可以通过重启这个应用对应的 Keyhole 服务恢复。由目标配置关闭的输入需要在 Mac 上修改对应配置。接管时一次未能确认目标在前台，可以等 Mac 空闲后再操作。真实的还原失败会停用这一轮服务的接管。

旧版 Mac 服务只报告通用原因。新版页面会把这类历史提示放进「输入状态」。打开或从托盘恢复窗口时，不会把旧提示显示成刚发生的一次操作。

出现具体的后台输入暂停提示时，也可以直接点提示里的「查看恢复方法」。这是 Windows 本地操作，微信不会收到这次点击。如果工具栏没有模式切换按钮，当前连接没有可用的接管通道。重启 Mac 上该应用对应的 Keyhole 服务可清除前台切换触发的运行期暂停。

## 构建与测试

需要 Windows x64、Rust MSVC 工具链、Visual Studio C++ Build Tools 和 Windows SDK。运行时需要 Microsoft Edge WebView2 Runtime。

```powershell
cargo test --locked --manifest-path platform/windows/Cargo.toml
cargo build --release --locked --manifest-path platform/windows/Cargo.toml
```

产物为 `platform/windows/target/release/KeyholeClient.exe`。窗口和 WebView 由 Tao、Wry 承载，网页端的解码、按键和输入法逻辑与浏览器版本共用。Windows DPAPI、ShellLink 和 WebView2 扩展在本目录实现。macOS 主机服务位于仓库根目录的 Swift Package 中。

Windows 图形集成测试在 `tools/verify/` 中，使用真实 EXE、独立的临时配置和合成画面。`borderless.py` 验证拖动把手、等比显示和 F10/F11。`window_placement.py <exe>` 验证最大化、全屏、隐藏和显示器移除后的窗口恢复。`multi_window_pause.py <exe> --attention` 验证双窗口各自暂停、恢复和托盘提醒，使用 `--preferences` 可验证编辑窗口偏好时连接继续播放。`login.py` 验证凭据提交、失败处理与证书错误。运行所需的 Python 包见各脚本开头。

`start_menu.py` 在临时目录生成应用快捷方式，并由 Windows Shell 验证首次启动和再次唤回窗口。`snooze.py` 验证两个应用的提醒独立，以及手动恢复、重启和到期恢复。

`multi_window_pause.py <exe> --pin` 读取两个合成应用窗口的 Windows 置顶标志，验证鼠标切换、全屏、页面刷新和客户端重启。

`multi_window_pause.py <exe> --follow-size` 在开启原有比例调整的真实 Windows 窗口中测试两次连续尺寸变化、最终发给回环宿主的可用画面尺寸，以及停止时的单次还原。具备图形权限的测试 Mac 可运行 `KEYHOLE_INPUT=1 node --test e2e/window-follow-fixture.test.mjs` 对独立的 KeyholeFixture 验证实际窗口尺寸。

`transfer.py <exe>` 使用真实 WebView2、系统「另存为」对话框和回环服务，校验上传与下载的字节、取消后重试、图片缓存和控制权变化。剪贴板复制测试使用隔离的替身，测试数据都在临时目录。
