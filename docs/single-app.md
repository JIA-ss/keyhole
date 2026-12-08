# 在 Windows 上使用 Mac 的单个应用

Keyhole 的发布单位是一个 Mac 应用。Mac 为每个目标运行一个服务，Windows 为每个已保存的连接创建独立窗口。微信与 Telegram 可以并排打开，也可以来自不同的 Mac。一个应用内的多个窗口默认合成一幅画面，符合条件的普通窗口还可以单独打开。

## Mac 发布与 Windows 连接

1. 在 Mac 仓库根目录运行 `swift build -c release`，用 `.build/release/keyhole list-apps` 找到目标的 bundle ID。首次运行 `.build/release/keyhole set-password` 设置服务密码。`.build/release/keyhole doctor` 可检查屏幕录制、辅助功能与事件投递权限。[权限说明](permissions.md)
2. 将 HTTPS 反向代理指向 Mac 的回环监听端口，公开域名填入 `--allowed-host`。例如下面的命令发布文本编辑。替换示例域名。希望控制者调整 Mac 窗口大小时才加入 `--allow-window-resize`。[代理设置](../README.zh-CN.md) · [多个应用分别发布](../platform/windows/README.md#一台-mac-提供多个应用)

   ```sh
   .build/release/keyhole serve --target com.apple.TextEdit --port 8787 \
     --behind-proxy --allowed-host text.example.com --allow-window-resize
   ```

3. 在 Windows 的 `KeyholeClient.exe` 里点「添加应用」，填写名称及服务的 HTTPS 地址。连接管理页可按名称或域名筛选。匹配唯一一项时按 Enter 打开。有多个结果时按 Enter 或 ↓ 移到第一项，再用 Tab 选择。常用连接可以加入开始菜单。浏览器用户直接访问同一 HTTPS 地址。[Windows 使用说明](../platform/windows/README.md)
4. 在 Windows 应用窗口按 F10 打开工具栏。「适应窗口」只调整本地画面。「匹配 Mac 窗口」会调整此刻画面对应的 Mac 主窗口一次。「还原 Mac 窗口尺寸」按原窗口身份恢复之前的大小。此后即使同一应用的另一个窗口取得焦点，也无需把焦点切回去。Mac 锁屏、原窗口关闭或受到对话框保护、用户在 Mac 上移动或改过原窗口尺寸时，服务放弃还原。[尺寸协议](protocol.md#56-limits-wirelimitsswift)

要按本地可用空间连续调整，先在主窗口点击「跟随本地大小」，再拖动窗口边缘。快速拖动会合并，Mac 每秒最多接受一次尺寸更新。「停止跟随并还原」恢复跟随前的原始尺寸。在 Mac 上手动调整原窗口会终止跟随。新版 Mac 服务和支持该功能的 Windows 客户端或浏览器才显示此入口。

日常办公可保留「主机默认」。细字偏糊时选「优先细节」，Mac 会请求当前显示器和服务上限允许的最高采集比例。流量受限时选「节省流量」，用 1× 采集和一半的配置帧率，最低 5 fps。原先固定的 H.264 码率随之减半，原先自动的码率仍按新的像素数和帧率计算。切回默认即可恢复发布者的初始设置。[Keyhole 画质协议](protocol.md#55-text-messages-server---client)

单独打开某个窗口后，先在子窗观看。主连接持有控制权且处于后台输入模式时，子窗可点「启用点击和滚动」，对选中的窗口使用无修饰的左键单击、双击及滚轮。键盘、中文输入、拖动及文件传输留在主连接。隐藏子窗会撤销这次授权，主连接失去控制权或被选窗口消失时结束预览。[子窗会话与输入处理](../Sources/KeyholeHost/Session/Hub.swift)

## 与 OpenUU v0.9.3 对照

macOS 的 Dock 可登记一张全屏窗口。独立子窗和接管模式会在这种情况下查询系统鼠标实际命中的窗口编号，并核对目标进程和窗口。即使能看到被其他应用完全盖住的独立预览，也只有命中目标的点击才能送达。[Apple 鼠标命中规则](https://developer.apple.com/documentation/appkit/nswindow/windownumber(at:belowwindowwithwindownumber:))

若刚打开就看到旧版「干扰了 Mac」提示，可从 F10 工具栏查看「输入状态」。新版服务分别报告目标配置、前台切换保护和接管失败。运行期保护属于 Mac 上该应用的服务实例。[输入限制与恢复](../platform/windows/README.md#打开窗口时看到输入限制)

对照对象是 OpenUU 已发布的单应用模式。表中「已有」指 Keyhole 原有能力，「新增」指本次改动。「待补」列出会影响同一使用场景的具体差异。[OpenUU v0.9.3 单应用清单](https://github.com/onekb/OpenUU/blob/v0.9.3/README.md#single-app-window-mode)

| 场景 | Keyhole 的行为 | 与 OpenUU 的差异 |
| --- | --- | --- |
| 找到应用、跨 Mac 并排使用 | **已有** 每个连接有应用图标、任务栏入口、开始菜单快捷方式及独立登录偏好。**新增** 按已保存的名称或域名筛选。 | OpenUU 可列出远端运行中及已安装应用，按最近使用排序，并带应用的窗口清单。Windows 管理器列出本机已保存的连接。Mac 所有者可用 `list-apps` 查找还要发布的应用。[OpenUU 应用清单协议](https://github.com/onekb/OpenUU/blob/v0.9.3/proto/openuu.proto#L77-L96) |
| 一个应用开多个窗口 | **已有** 主窗口显示目标应用的窗口组合。**新增** 主控在 HTTPS 工具栏点「独立窗口预览」，选择窗口序号与尺寸，浏览器弹出单窗，Windows 用独立原生窗口承载。候选为目标主进程、通过保护检查的可见普通窗口，需要 macOS 14.2 或更高版本。 | OpenUU 会跟踪新生、关闭的窗口及其父子关系，并单独处理菜单或弹层。Keyhole 用户手动选择，菜单及临时浮层沿用主画面，文件面板受既有保护规则约束。[OpenUU 多窗口捕获](https://github.com/onekb/OpenUU/blob/v0.9.3/apps/macos/Sources/OpenUUApp/Host/MultiWindowCaptureManager.swift) |
| 置顶、独立小窗 | **新增** Windows 主窗口的图钉按连接保存，原窗口可继续操作。支持 Document Picture-in-Picture 的浏览器可点「画中画」观看。点击和输入留在原页面。 | 浏览器独立窗口选择与画中画是两个入口，前者选择 Mac 应用中的特定窗口，后者展示当前已连接画面。OpenUU 还提供可安装的浏览器 PWA。[OpenUU 浏览器模式](https://github.com/onekb/OpenUU/blob/v0.9.3/README.md#browser-web-client) |
| 尺寸与文字 | **已有** 本地等比适应与 1:1、Windows 普通窗口位置和大小记忆、本地中文输入法。**新增** 一次性匹配主窗口，或显式开启跟随本地拖边，两种方式均保留原尺寸。 | OpenUU 支持连续拖边改变远端尺寸。Keyhole 限定到开启跟随时记录的窗口，合并尺寸更新，所有者本地修改优先。回执随服务进程存活。[OpenUU 尺寸协议](https://github.com/onekb/OpenUU/blob/v0.9.3/proto/openuu.proto#L144-L154) · [Transom 写入后回读实际尺寸](https://github.com/aydinmrnv/transom/blob/v0.5.0/host/Sources/TransomKit/ResizeService.swift#L98-L112) |
| 鼠标、快捷键、通知 | **已有** 有控制权的主窗口转发指针、滚轮、键盘及允许的快捷键，Windows Ctrl 与 Mac Command 按策略映射。开启 Dock 提醒后可按应用唤回 Windows 窗口。**新增** 在允许接管、鼠标确属目标窗口时向主控映射标准光标形状。 | Keyhole 当前传标准形状，不传应用自定义位图、热点或全局光标坐标。普通后台模式沿用本地光标。Glass 的光标流可独立发送光标图像与热点。[Glass 光标实现](https://github.com/Ntarasiuk/glass/blob/4b5fd6f91e924c974f2d589e88778af28eaceff4/crates/glass-host/src/macos/cursor.rs#L20-L47) |
| 画质、延迟与断线 | **已有** H.264 硬件编码、JPEG 回退、网络拥塞时自动降码率。**新增** 控制者选择「主机默认」「节省流量」「优先细节」，并分别查看连接 RTT、实际绘制帧率、接收码率和估算的采集到绘制耗时。连接后等待首帧，重连时重新采样。 | OpenUU 提供多级画质、HEVC 和链路诊断。Keyhole 的 RTT 是往返测量，采集到绘制是到浏览器 Canvas 的估算。没有屏幕实际呈现或输入到像素的测量。[OpenUU 画质协议](https://github.com/onekb/OpenUU/blob/v0.9.3/proto/openuu.proto#L167-L174) · [OpenUU 链路诊断](https://github.com/onekb/OpenUU/blob/v0.9.3/apps/windows/OpenUUApp/Shared/LinkDiagnosisEvaluator.cs) |
| 剪贴板与文件 | **已有** 按 Mac 配置分别授权上传后粘贴、目标应用复制后的文字／图片／文件回传。浏览器或 Windows 会提示保存或复制结果。 | OpenUU 有持续双向剪贴板同步。Keyhole 按操作传递，目录、富文本和从远程画面向本地直接拖文件仍待补。[Keyhole 传输协议](transfer.md) |
| 只听这个应用 | **暂缓** 本轮维持纯画面与输入，未提供应用音频。 | OpenUU v0.9.3 支持 48 kHz 立体声应用音频和可选宿主静音。[OpenUU 应用音频实现](https://github.com/onekb/OpenUU/blob/v0.9.3/apps/macos/Sources/OpenUUApp/Host/HostAudioStreamer.swift) |

Xpra 的原生窗口客户端会显式设置临时窗口的父窗口，这种关系可让临时窗口跟随父窗口。Xpra 的 seamless 服务端运行在受支持的显示环境，macOS 可作为客户端。Transom 在 Mac 上把窗口排到独立显示器后捕获合成画面。Keyhole 直接使用目标应用和窗口的 ScreenCaptureKit 过滤条件，多应用部署无需单独的虚拟显示器。[Xpra 父窗口处理](https://github.com/Xpra-org/xpra/blob/master/xpra/client/gtk3/window/base.py#L1501-L1517) · [Xpra seamless 平台范围](https://github.com/Xpra-org/xpra/blob/master/docs/Usage/Seamless.md) · [Transom 显示器捕获](https://github.com/aydinmrnv/transom/blob/v0.5.0/host/Sources/TransomKit/DisplayCapture.swift#L84-L105)

## 在自己的应用上验收

| 操作 | 应看到的结果 |
| --- | --- |
| Windows 管理器按名称或域名搜索，打开两个连接并切换置顶 | 结果随输入变化。两个应用分别进入任务栏，置顶只影响所选连接。 |
| 在同一 Mac 应用打开两个普通窗口，在主控工具栏选择一个窗口，再启用点击和滚动 | 独立窗口只显示所选对象，点击和滚轮只作用于该窗口。关闭独立窗口后主连接继续。系统版本、权限和 HTTPS 部署都影响是否出现这个入口。 |
| 匹配窗口 A，在同一应用切到 B，再断开。另测一次，先在 Mac 上手动改变 A 的位置或大小 | 前一次 A 恢复原尺寸，B 保持焦点与尺寸。后一次 A 保留用户手动设置的布局。原生全屏、固定大小或受保护窗口可能拒绝调整。 |
| 对窗口 A 开启「跟随本地大小」，快速拖动几次后停下，再关闭跟随 | A 最终尺寸匹配最后的可用视图。关闭后还原到第一次开启跟随前的尺寸。独立预览窗口没有这个开关。 |
| 两个客户端连同一服务，一端切换画质。临时断开再连 | 只有主控能调整共享画质。重连读回宿主当前档位。静止时允许降至 0 帧。RTT 与采集到绘制分别显示。 |
| 在支持画中画的浏览器从已出画的活动会话打开小窗 | 小窗中可继续观看。关掉画中画即可返回原页面。Windows 独立客户端使用顶部图钉置顶。 |

针对这些入口，仓库提供 Chrome 的真实页面测试、Swift 的窗口身份和还原规则测试，以及 Windows 窗口标志检查。真实应用是否暴露标准、可设置大小的 AX 主窗口，需要按应用验收。统计口径参考 Moonlight 的链路、解码和呈现区分。画质档位沿用 Keyhole 已有的自适应码率，未移植上游算法。[浏览器测试](../e2e/client-browser.test.mjs) · [窗口还原测试](../Tests/KeyholeHostTests/WindowResizeTests.swift) · [Moonlight 统计](https://github.com/moonlight-stream/moonlight-qt/blob/master/app/streaming/video/ffmpeg.cpp) · [RustDesk 画质调节](https://github.com/rustdesk/rustdesk/blob/master/src/server/video_qos.rs)
