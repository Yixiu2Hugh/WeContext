# WeContext

WeContext 1.5.6（构建号 20）是 macOS 13 及以上版本的 AI 对话归档与检索工具。它从本机读取 WorkBuddy、Codex、豆包及豆包工作的可用记录，支持搜索历史对话和整理续聊上下文。

[WeContext 官网](https://help.wshoto.com/resource/2f8f537e8d5a4952a4bb52b883a6e39d/02f684f2.html)

## 在 Mac 上构建

安装带 Swift 5.9 或更高版本的 Xcode 或 Command Line Tools。在源码根目录运行以下命令。

```sh
bash Scripts/build.sh
```

脚本为当前 Mac 的处理器架构编译 Release 版本，最后一行给出 `build/local.*/WeContext.app` 的路径。开源构建使用新绘制的几何和字母占位图标，与官网正式分发版的应用图标及客户端图标不同。开源构建不使用正式版的开发者证书签名，也不进行 Apple 公证。SwiftPM 依赖随源码提供，无需下载其他软件包。

用合成数据检查导入解析器，可运行 `swift test --package-path ImporterKit`。如果工具链缺少 XCTest，可运行 `swift run --package-path ImporterKit importerkit-selfcheck`。

## 数据与权限

- 选择本地目录时，归档写入该目录。选择 iCloud 云盘时，Apple 会在你的设备间同步资料库。搜索索引保存在本机。请限制资料库及备份的访问权限。
- 输入文件和产物归档默认关闭。开启后，符合条件的引用文件会复制到资料库。正文、文件名、路径和附件都可能含敏感信息。
- 可选的 MCP 服务通过本机回环地址提供只读查询，并要求授权凭据。返回内容只遮盖可识别的密钥和认证凭据，可能含个人信息。获授权的客户端可能把结果发送给云端模型。
- 续聊会把选定内容交给目标客户端。WorkBuddy 自动预填需要辅助功能权限。发送前请检查草稿和目标窗口。

## 许可

本项目采用 [GNU 通用公共许可证第 3 版](LICENSE)（SPDX 标识为 `GPL-3.0-only`），仅适用第 3 版。

ImporterKit 内置 Zstandard 解码代码，保留原始版权声明和 [BSD 许可](ImporterKit/Sources/CZstd/LICENSE.zstd)。构建脚本会将 `LICENSE` 和 `LICENSE.zstd` 一并复制到应用资源目录。各客户端名称归相应权利人所有。
