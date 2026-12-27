# WeContext

**换 AI，换电脑，接着聊。**

[**⬇ 下载 Mac 版（1.6.0 · DMG）**](https://help.wshoto.com/resource/a84df9823acf49e4b88bf9012a78e36a/200c0ffd.dmg)　·　[体验任务交接](https://help.wshoto.com/resource/2f8f537e8d5a4952a4bb52b883a6e39d/02f684f2.html#demo)　·　[查看接入图解](https://help.wshoto.com/resource/2f8f537e8d5a4952a4bb52b883a6e39d/02f684f2.html#guide)　·　[官网](https://help.wshoto.com/resource/2f8f537e8d5a4952a4bb52b883a6e39d/02f684f2.html)

适用于 macOS 13 及以上版本，支持 Apple 芯片和 Intel 芯片。

WeContext 把这台 Mac 上 **WorkBuddy、Codex、豆包和豆包工作** 的可用对话归到一个资料库。你可以自己搜原文，也可以接入本地连接器，让一个 AI 查阅另一个 AI 参与过的讨论。

[![WeContext 产品短片，点击播放](https://help.wshoto.com/resource/761b7394f40148d9978ce5c7a05f3bff/dc0d095a.jpg)](https://help.wshoto.com/resource/2f8f537e8d5a4952a4bb52b883a6e39d/02f684f2.html#video)

[▶ 观看产品短片（80 秒）](https://help.wshoto.com/resource/2f8f537e8d5a4952a4bb52b883a6e39d/02f684f2.html#video) · [直接打开 MP4](https://help.wshoto.com/resource/b7986874c8fd4fe7a92a1cb6d39b1aef/47274db9.mp4)

## 昨天在 Codex 定方案，今天交给 WorkBuddy 写验收用例

假设你在 Codex 里讨论过客户列表导出。第二天要写验收用例，你只记得讨论过筛选条件，却忘了最后怎么定的。

**自己找原话。** 在 WeContext 的「全部会话」搜「导出」，就能同时查找已归档的标题、正文和文件名。打开对话，按 `⇧⌘O` 调出提问目录，跳到当时那一问。即使忘了用的是哪个 AI，也能从关键词找起。

**让 AI 帮你查。** 给 WorkBuddy 接入 WeContext 连接器后，直接在 WorkBuddy 里问。

> 查一下昨天在 Codex 里定的导出规则。导出全部客户，还是只导出筛选结果？请引用原话，标明出处。

例如，查到的原话可能是「只导出筛选后的客户，用 Excel 格式，列顺序与当前列表一致」。这样，连容易遗漏的列顺序也能一起找回来。

**把任务交给另一个 AI。** 在 WeContext 的阅读页选择用 WorkBuddy 继续，核对新对话里预填的交接说明，补上这句话再发送。

> 按这份方案写验收用例，覆盖筛选结果为空、筛选出部分客户和调整列顺序三种情况。

只想交接一段对话时，可以自己核对并复制交接说明，无需授权 AI 查询整个资料库。

## 下班合上电脑，回家接着做

两台 Mac 在 WeContext 里选择同一个 **iCloud 云盘资料库**。办公室的 Mac 完成归档并上传后就可以关机。等文件同步到家里的 Mac，打开 WeContext 就能读到原文，继续写验收用例。

如果还想让家里的 AI 工作台帮你查历史，需要在这台 Mac 上单独授权连接器。

## 如何更新

**还在使用 1.5.6 或更早版本？** 请先手动下载安装一次。退出 WeContext，把新版拖入「应用程序」替换旧版。如提示确认原资料库，请核对文件夹和归档范围，也可以选择「仅浏览资料库」。

**从 1.6.0 起**，WeContext 启动时会检查更新，也可在 WeContext 菜单中选择「检查更新…」。有兼容且通过签名验证的新版时，可选择「立即更新并重启」或「稍后」。安装前会等待资料库操作完成。

## 第一次使用

1. [下载安装包](https://help.wshoto.com/resource/a84df9823acf49e4b88bf9012a78e36a/200c0ffd.dmg)，打开 DMG，把 WeContext 拖入「应用程序」，再双击打开。
2. 选择资料库。只在本机查阅可选本地文件夹，需要跨 Mac 同步就选 iCloud 云盘。
3. 选择要归档的工作台和时间范围。第一次可以先选最近 7 天，保存并归档。
4. 打开「全部会话」，搜一个项目名、文件名或你记得的半句话。

到这里就可以自己搜索和阅读了。想让 AI 也能查，再按下面的步骤接入。

## 各 AI 工作台支持哪些功能，如何接入连接器

四个工作台都支持归档、搜索和阅读本机可用记录。在 WeContext 的「AI 记忆互通」中选择工作台，分别授权并配置本地 MCP 连接器。

| AI 工作台 | 从阅读页接着聊 | 连接器接入方式 |
| --- | --- | --- |
| WorkBuddy | 可预填交接说明，需辅助功能权限 | 支持本地技能的版本可一键配置连接器和技能 |
| Codex | 可预填交接说明 | 默认配置目录可一键配置，保存后重启 Codex。自定义目录按面板提示手动接入 |
| 豆包 | 手动粘贴交接说明 | 在「设置」添加 HTTP 自定义连接器，填入面板提供的地址和请求头，在「个人」中启用 |
| 豆包工作 | 手动粘贴交接说明 | 在「插件·技能·伙伴」添加 HTTP 自定义连接器，填入地址和请求头，在本机任务中选择 |

豆包和豆包工作需要支持本机 HTTP 及自定义请求头的版本。接入后保持 WeContext 运行，在工作台刷新工具或重新连接。是否调用检索由工作台和模型决定，重要结论可以回到资料库核对原文。

续聊会尝试打开新对话。请先保存已有草稿，确认目标窗口和交接内容后自行发送。预填失败时，可以复制说明手动粘贴。

## 数据与权限

- **存储位置**　WeContext 只读采集选定的原始会话，归档保存在你选择的目录，搜索索引留在本机。选择 iCloud 云盘后，Apple 会在设备间同步资料库。请限制资料库及备份的访问权限。
- **授权范围**　连接器通过本机回环地址提供只读查询，要求授权凭据。获授权的工作台能查询当前资料库在这台 Mac 上可见的全部历史，包括其他设备同步来的对话。授权可随时撤销。连接器的启用状态和授权按资料库分别保存。首次切换到新库时请重新确认。
- **云端模型**　本地归档和搜索不调用云端模型。AI 工作台可能将检索结果或交接内容发给云端模型。检索会尝试遮盖可识别的密钥和认证凭据，电话、邮箱、路径等个人信息仍可能保留。
- **文件与清理**　输入文件和产物文件的归档默认关闭，可分别开启。清理归档副本会保留原文件，共享资料库中的删除会同步到其他 Mac。旧版本含有独有内容或新版尚未确认上传时，旧版会暂时保留。

想核对数据如何处理，可以从 [读取范围](Sources/SyncCore/Import/ImportCoordinator.swift)、[归档清理](Sources/SyncCore/Archive/Retention.swift)、[查询授权](Sources/SyncCore/Memory/MemoryAuth.swift) 和 [交接内容](Sources/SyncCore/Handoff/HandoffComposer.swift) 开始。反馈问题时，请用虚构示例替代真实对话、客户资料和凭据。

## 在 Mac 上构建

安装带 Swift 5.9 或更高版本的 Xcode 或 Command Line Tools。在源码根目录运行以下命令。

```sh
bash Scripts/build.sh
```

脚本为当前 Mac 的处理器架构编译 Release 版本，最后一行给出 `build/local.*/WeContext.app` 的路径。开源构建使用新绘制的几何和字母占位图标，与官网正式分发版的应用图标及客户端图标不同。开源构建不使用正式版的开发者证书签名，也不进行 Apple 公证。默认构建只依赖随源码提供的 ImporterKit 和系统库，无需联网下载，也不会检查或安装更新。

用合成数据检查导入解析器，可运行 `swift test --package-path ImporterKit`。如果工具链缺少 XCTest，可运行 `swift run --package-path ImporterKit importerkit-selfcheck`。

### 可选的更新模块

正式版的更新功能使用 Sparkle 2.11.1。仅编译这一分支时，在干净的临时源码副本根目录执行以下命令。首次解析需要下载依赖。不要覆盖已有的根目录锁文件。

~~~sh
test ! -e Package.resolved && cp Packaging/Sparkle/Package.resolved Package.resolved && \
  WECONTEXT_ENABLE_SPARKLE=1 swift build --force-resolved-versions --product AIConversationSync
~~~

这条命令只编译和链接。常规发布脚本会将应用和 DMG 送交 Apple 公证。本次改为分步构建，**WeContext 1.6.0（22）应用和 DMG 已用 Developer ID 签名，未经 Apple 公证**。

分发版内置 Sparkle 2.11.1。应用签名不能替代更新签名，应用内安装还需要经过验证的更新清单和 ZIP 签名。公开仓库不含签发资料。

## 许可

本项目采用 [GNU 通用公共许可证第 3 版](LICENSE)（SPDX 标识为 `GPL-3.0-only`），仅适用第 3 版。

ImporterKit 内置 Zstandard 解码代码，保留原始版权声明和 [BSD 许可](ImporterKit/Sources/CZstd/LICENSE.zstd)。可选更新模块的 [Sparkle 许可及第三方声明](Resources/LICENSE.Sparkle) 随源码提供。默认构建会将三份许可一并复制到应用资源目录。各客户端名称归相应权利人所有。
