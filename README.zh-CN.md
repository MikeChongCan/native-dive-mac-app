# Skydive Mac

> **状态：早期版本，请谨慎使用。** 单元测试已通过，但真实界面中的点击、打字、滚动、拖动、MCP 控制和语音都还没有测试。

本项目是 Valen Team 的 [Open Skydive](https://github.com/Valen-Team/open-skydive) 的原生 Swift 重写版，与 Valen Team 无隶属关系。Apache-2.0 许可，见 `NOTICE`。

通过文字或本机语音控制前台窗口。试试「向下滚动」「点击“保存”」「圈出 500,500 标题」。坐标以主屏幕或选区左上角为原点，范围为 0 到 1000。将浮动面板拖离目标。⌥⌘S 显示面板，⌥⌘X 停止任务。

每次输入都需单独点「允许」。按 Escape、在面板外操作或改变焦点会取消确认。仅标注模式禁止输入。继续任务需要重新确认，中断正在执行的输入会结束任务。修订可替换目标并保留最近六个动作。每项任务最多 24 步。

## 隐私与权限

- 练习和本地指令无需模型。首次设置桌面控制只需屏幕录制、辅助功能和输入监控权限。面板会列出缺失的权限，可直接前往「设置 → 权限」。授权后自动重试输入监控。窗口不明确、控件不可访问或安全输入开启时可能无法操作。
- 文字和 MCP 无需麦克风或语音识别权限。首次点击麦克风时才会请求这两项权限。在「语音（可选）」中选择中英文，点击安装后 macOS 才可下载语音模型。点击麦克风开始，再点一次提交。音频留在本机。
- 模型规划会将目标、自定义指令、最近动作、OCR 和辅助功能标签及 JPEG 截图发送到保存的地址。仅文字模式不向服务发送图片。双重检查还会向决策服务发送目标、拟执行的输入和屏幕信息，包括本地输入。目标和意图概率需高于 0.5，风险概率需低于 0.5。服务不能代替用户批准。
- 使用 HTTPS 地址，只有回环地址可用 HTTP。设置保存在本机偏好中。每个连接的密钥单独保存在不同步的钥匙串项目中，由本机安全隔区加密。截图和活动记录仅保留在内存。无内置服务、遥测或自动更新。

## 构建

需要 Apple 芯片、macOS 26 或更高版本、Xcode 27.3、Swift 6.4 和 XcodeGen。无第三方包依赖。

```sh
swift test
xcodegen generate
xcodebuild -project SkydiveMac.xcodeproj -scheme SkydiveMac -configuration Debug -derivedDataPath .build/xcode build
```

产物位于 `.build/xcode/Build/Products/Debug/Skydive Mac.app`。默认临时签名，重新构建后权限可能失效。团队已有稳定签名时，在构建命令后追加 `CODE_SIGN_IDENTITY="Apple Development: Name (TEAMID)"` 并替换为实际签名。已启用强化运行时，桌面控制和本机套接字需要关闭应用沙盒。

## MCP

默认关闭。在连接页启用并保存，保持应用运行。将 stdio 客户端命令设为 `Skydive Mac.app/Contents/MacOS/skydive-mcp` 的绝对路径。套接字 `~/Library/Application Support/SkydiveMac/mcp.sock` 权限为 0600。**启用 MCP 后，在练习模式以外，同一用户下的任何进程均可观察屏幕。** UID 检查无法识别具体程序。面板显示连接数及观察次数。

练习模式会拒绝 observe、locate 和 decide，因为它们会截取真实桌面。

工具包括 observe（截图与标签）、locate（target）、decide（goal 和 action，需双重检查）、annotate（action）、act（command 或 action）和 stop。用 `{"command":"全选"}` 预演，添加 `"live":true` 后仍需确认输入。标注示例为 `{"name":"mark","x":500,"y":500}`。

## 在另一台 Mac 上验收

1. 不授权，进入练习，依次试用「松林」「把标题改成远山」「收藏」「圈出 500,500」，确认每次输入并清除标注。
2. 用临时文档测试焦点、选区、中英文语音、暂停、修订、拒绝及拖动时接管。等待确认时移动指针、切换窗口，再检查安全输入与撤销权限。
3. 用测试服务核对目标地址、仅文字模式和决策否决。验证 MCP 预演、观察计数、实时确认以及关闭后断开连接。
