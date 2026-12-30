import AppKit
import SwiftUI

final class Agent:NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let m=Model()
    let item=NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
    let pop=NSPopover()
    var timer:Timer?
    lazy var shelf=FolderShelf(m.store,spaces:m.spaces)
    lazy var follower=FocusFollow(m)
    lazy var watcher=NewWindows(m)
    var lastTrusted=false
    lazy var switcher=SpaceSwitcher(m)
    lazy var chooser=AppChooser(m)
    lazy var keys=Hotkeys{[weak self] in self?.hit($0)}
    func applicationDidFinishLaunching(_ note:Notification) {
        guard let b=item.button else{return}
        b.imagePosition = .imageLeading
        b.target=self;b.action=#selector(toggle)
        pop.behavior = .transient;pop.animates=false;pop.delegate=self
        m.setupNative()
        switcher.beforeShow={ [weak self] in self?.chooser.finish(false);self?.close() }
        chooser.beforeShow={ [weak self] in self?.switcher.handle(.cancel);self?.close() }
        m.tabChanged={ [weak self] in self?.chooser.configure() }
        m.onCapsChanged={ [weak self] in self?.updateShortcut() }
        m.didUpdateRules={ [weak self] in self?.watcher.sync() }
        m.onStatus={ [weak self] in self?.refresh() }
        refresh()
        NSWorkspace.shared.notificationCenter.addObserver(self,selector:#selector(willEnd),name:NSWorkspace.sessionDidResignActiveNotification,object:nil)
        if !UserDefaults.standard.bool(forKey:"seenPanel") || !m.trusted {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.45){[weak self] in self?.show()}
        }
    }
    func updateShortcut(){
        if m.trusted && m.capsEnabled {m.capsAvailable=switcher.start()}
        else {switcher.stop();m.capsAvailable=false}
    }
    func refresh(){
        if m.trusted != lastTrusted { lastTrusted=m.trusted;watcher.sync();updateShortcut();chooser.configure() }
        shelf.display(m.native && !m.outside && m.trusted ? m.current:nil,spaces:m.spaces)
        follower.sync()
        let misses=keys.update(m.spaces.count,allowed:m.trusted)
        if m.conflicts != misses {m.conflicts=misses}
        let image=NSImage(systemSymbolName:m.problem && m.trusted ? "exclamationmark.circle":"rectangle.3.group",accessibilityDescription:"空间")
        image?.isTemplate=true
        item.button?.image=image
        item.button?.title=m.native && m.outside ? " –":m.paused ? " Ⅱ":" \(m.currentIndex+1)"
        item.button?.toolTip="空间 · "+m.currentSpace.name+"\n"+m.notice
    }
    @objc func willEnd(){switcher.handle(.cancel);_ = m.recover()}
    @objc func toggle(){if pop.isShown {close()} else {show()}}
    func show(){
        guard !pop.isShown,let b=item.button else {return}
        m.cancelEdit();m.capture();if m.native && m.trusted {m.syncDesktop()};refresh()
        let panel=Board(m:m,shelf:shelf,dismiss:{[weak self] in self?.close()},settings:{[weak self] in self?.openSettings()},quit:{NSApp.terminate(nil)})
        let host=NSHostingController(rootView:panel)
        host.sizingOptions=[.preferredContentSize]
        pop.contentViewController=host
        pop.contentSize=host.view.fittingSize
        pop.show(relativeTo:b.bounds,of:b,preferredEdge:.minY)
        host.view.window?.makeKey()
        UserDefaults.standard.set(true,forKey:"seenPanel")
        if !m.trusted {watchPermission()}
    }
    func watchPermission() {
        timer?.invalidate()
        var ticks=0
        timer=Timer.scheduledTimer(withTimeInterval:1,repeats:true) { [weak self] t in
            ticks+=1
            guard let self=self, ticks<181 else {t.invalidate();return}
            if AXIsProcessTrusted(){
                t.invalidate();self.m.trusted=true;self.m.loadSession();self.m.connectDesktops()
                if self.m.windows.isEmpty {self.m.report("辅助功能已就绪。点选窗口后按 ⌃⌥⌘A。")}
                self.refresh()
            }
        }
    }
    func close(){pop.performClose(nil)}
    func popoverDidClose(_ n:Notification) {m.cancelEdit();m.candidate=nil}
    func openSettings(){
        close()
        let opts=["AXTrustedCheckOptionPrompt":true] as CFDictionary
        _=AXIsProcessTrustedWithOptions(opts)
        if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"){NSWorkspace.shared.open(url)}
        watchPermission()
    }
    func hit(_ k:Int) {
        if (m.isEditing || m.deleting != nil) && k != 11{return}
        switcher.handle(.cancel)
        if (21...29).contains(k) {
            let slot=k-20
            if m.sendFocused(to:slot) {
                item.button?.title=" → "+String(slot)
                DispatchQueue.main.asyncAfter(deadline:.now()+0.8){[weak self] in self?.refresh()}
                if pop.isShown {close()}
            } else if !pop.isShown {show()}
            return
        }
        if k==12 {m.returnToPrevious()}
        else if k==11 {m.togglePause()}
        else if k==10 {m.capture();m.add(m.candidate)}
        else if k>0 && k<=m.spaces.count {m.switchTo(m.spaces[k-1].id)}
        if m.problem {show()}
        else {
            if k==10 {item.button?.title=" ✓"}
            DispatchQueue.main.asyncAfter(deadline:.now()+0.55){[weak self] in self?.refresh()}
        }
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        show();return true
    }
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        if !m.recover() {
            let alert=NSAlert()
            alert.messageText="部分窗口还在程序坞中"
            alert.informativeText="可取消退出，恢复辅助功能权限后再点「全部恢复」，或从程序坞手动展开窗口。"
            alert.addButton(withTitle:"取消退出");alert.addButton(withTitle:"仍然退出")
            if alert.runModal() == .alertFirstButtonReturn {return .terminateCancel}
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ n:Notification){Desktops.system.releaseShortcut();switcher.stop();chooser.stop();keys.clear();timer?.invalidate()}
}
let app=NSApplication.shared
app.setActivationPolicy(.accessory)
let agent=Agent()
app.delegate=agent
app.run()
