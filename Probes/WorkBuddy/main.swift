typealias F = WorkBuddyFlow
var f = F()
let blank = F.State(selected:true,editor:true,focused:true,homeComposer:true)
precondition(f.next(.init(active:false)) == .wait)
precondition(f.next(.init(selected:false,editor:true)) == .create)
precondition(f.next(.init(selected:false,editor:true)) == .wait)
for _ in 1...20 { precondition(f.next(.init()) == .wait) }
precondition(f.next(.init(selected:true,editor:true,homeComposer:true)) == .focus)
precondition(f.next(blank) == .wait)
precondition(f.next(blank) == .paste)
for _ in 1...20 { precondition(f.next(blank) == .wait) }
precondition(f.next(.init(selected:true,editor:true,occupied:true,focused:true,matches:true,homeComposer:true)) == .success)
for s in [F.State(trusted:false),.init(windows:2),.init(selected:true,occupied:true),.init(selected:false,occupied:true),.init(selected:true,wrongFocus:true),.init(active:false)] {
    var flow = F()
    precondition(flow.next(blank) == .wait)
    guard case .stop = flow.next(s) else { fatalError() }
}
var home = F()
precondition(home.next(blank) == .wait)
precondition(home.next(blank) == .paste)
precondition(!F.owns(1,2) && F.owns(2,2))
print("PASS history, loading, focus, blank, repeated press, readback timeout, success, permission, multiwindow, occupied home/history, search, switch, clipboard generation")
var settings = F.Settings()
precondition(settings.include("AXWebArea","settings",[]) && !settings.confirmed)
precondition(settings.include("AXRadioButton","",["通用","外观","快捷键","关于","模型"]) && settings.confirmed)
for bad in ["AXTextArea","AXTextField","AXUnknown","AXDialog","AXSearchField"] {
    var panel = settings
    precondition(!panel.include(bad,"",[]) && !panel.confirmed)
}
var second = settings
precondition(!second.include("AXButton","",["新建任务"]) && !second.confirmed)
var task = settings
precondition(!task.include("AXGroup","cr-send-button",[]) && !task.confirmed)
print("PASS settings, unknown secondary, extra task, editors, dialog")
let hint = "今天帮你做些什么？@ 添加上下文，/调用技能与指令"
let leaves = ["\u{feff}",hint]
precondition(F.slateBlank(leaves.joined(),leaves))
for draft in [" ",hint+" ", "已有草稿",leaves.joined()+"字"] { precondition(!F.slateBlank(draft,leaves)) }
precondition(!F.slateBlank(hint,[hint]) && !F.slateBlank(hint,leaves+["附件"]))
print("PASS exact placeholder, sentinel, literal hint draft, whitespace, attachments")

var cold = F()
for _ in 0..<10 { precondition(cold.next(.init(selected:false)) == .wait) }
var reused = blank
reused.homeComposer = false
for _ in 0..<10 { precondition(cold.next(reused) == .wait) }
reused.history = true
precondition(cold.next(reused) == .create)
reused.homeComposer = true
for _ in 0..<10 { precondition(cold.next(reused) == .wait) }
reused.history = false
precondition(cold.next(reused) == .wait)
precondition(cold.next(reused) == .paste)
var changed = F()
precondition(changed.next(blank) == .wait)
reused.history = true
guard case .stop = changed.next(reused) else { fatalError() }
print("PASS cold, stale selection, lingering history, reused editor, history returns, single create")
