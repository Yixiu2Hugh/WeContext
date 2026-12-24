import Foundation

struct WorkBuddyFlow {
    enum Step: Equatable { case wait, create, focus, paste, success, stop(String) }
    struct State {
        var trusted = true, active = true, windows = 1
        var selected: Bool?
        var editor = false, occupied = false, focused = false, wrongFocus = false
        var matches = false
        var homeComposer = false, history = false
        var confirmed: Bool { selected == true && homeComposer && !history && editor }
    }
    private(set) var created = false, requestedFocus = false, pasted = false
    private var stable = false, activated = false
    mutating func next(_ s: State) -> Step {
        guard s.trusted else { return .stop("请在系统设置 → 隐私与安全性 → 辅助功能中允许 WeContext") }
        guard s.active else { return activated ? .stop("已切换应用") : .wait }
        activated = true
        guard s.windows <= 1 else { return .stop("请只保留一个 WorkBuddy 任务窗口，关闭无法识别的辅助窗口后重试") }
        guard !s.wrongFocus else { return .stop("焦点已移到其他输入框") }
        if pasted {
            return s.windows == 1 && s.confirmed && s.focused && s.matches ? .success : .wait
        }
        guard !s.occupied else { return .stop("检测到草稿、附件或正在处理的任务") }
        guard s.windows == 1, let home = s.selected else { stable = false; return .wait }
        if (stable || requestedFocus) && !s.confirmed { return .stop("新建页或编辑器已切换") }
        if !home || s.history {
            guard s.editor else { return .wait }
            guard !created, !requestedFocus, !stable else { return .wait }
            created = true
            return .create
        }
        guard s.confirmed else { stable = false; return .wait }
        if !s.focused {
            if stable { return .stop("编辑器失去焦点") }
            guard !requestedFocus else { return .wait }
            requestedFocus = true
            return .focus
        }
        guard stable else { stable = true; return .wait }
        pasted = true
        return .paste
    }
    static func caretAtEnd(_ selection: CFRange, text: String) -> Bool {
        selection.length == 0 && selection.location == text.utf16.count
    }

    static func owns(_ before: Int, _ now: Int) -> Bool { before == now }
}

extension WorkBuddyFlow {
    struct Settings {
        private var labels = Set<String>()
        private var marker = false
        private var valid = true
        private var webAreas = 0
        mutating func include(_ role: String, _ classes: String, _ names: [String]) -> Bool {
            let allowed = ["AXWindow","AXGroup","AXSplitter","AXWebArea","AXStaticText","AXImage","AXButton","AXRadioButton","AXTabGroup","AXComboBox"]
            if role == "AXWebArea" { webAreas += 1 }
            if !allowed.contains(role) || ["conversation-list-tab","composer","send-button","prosemirror","tiptap","contenteditable"].contains(where: classes.contains)
                || names.contains(where: { ["新建任务","发送","New Task","Send"].contains($0) }) { valid = false }
            marker = marker || classes.contains("settings")
            labels.formUnion(names.filter { ["通用","外观","快捷键","关于","模型"].contains($0) })
            return valid
        }
        var confirmed: Bool { valid && marker && webAreas == 1 && labels.count == 5 }
    }
}

extension WorkBuddyFlow {
    static func slateBlank(_ content: String, _ leaves: [String]) -> Bool {
        let hints = ["今天帮你做些什么？@ 添加上下文，/调用技能与指令","今天帮你做些什么？@ 引用对话文件或调用技能"]
        let marker = "\u{feff}"
        guard leaves.count == 2, leaves.contains(marker), let hint = leaves.first(where: hints.contains) else { return false }
        return [hint + marker, marker + hint, hint, hint + "\n" + marker, marker + "\n" + hint].contains(content)
    }
}
