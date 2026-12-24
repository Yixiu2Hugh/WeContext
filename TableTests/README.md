# 对话表格回归

在项目根目录运行以下命令。测试只取 Brand.swift 的 WS 配色，直接编译实际阅读组件。使用合成消息和不显示的 NSWindow，禁止访问剪贴板。输出浅色、深色、窄屏、窄屏滚到最右侧四张 PNG。

```sh
d=$(mktemp -d /private/tmp/table122.XXXXXXXX)
sed '/^import SyncCore/,$d' Sources/App/Brand.swift > "$d/Brand.swift"
swiftc -module-cache-path "$d/cache" "$d/Brand.swift" Sources/App/ReadingText.swift Sources/App/ReadingTable.swift TableTests/TableCheck.swift -o "$d/check" && "$d/check" "$d"
echo "$d"
```

核对三列跟进计划的列首和分隔线、代码中的原样标签、空行和空列、长文本末字及表后正文。窄屏下四列表可横滚，测试会检查滚动后的位置。
