import AppKit
import ApplicationServices

// WindowServer IDs are reused. Accept one only with the same process and launch timestamp.
// This optional system symbol is not a public SDK promise. If absent, keep session-only grouping.
private typealias Lookup = @convention(c) (AXUIElement,UnsafeMutablePointer<CGWindowID>) -> AXError
private let lookupID = dlsym(dlopen(nil,RTLD_NOW),"_AXUIElementGetWindow").map{unsafeBitCast($0,to:Lookup.self)}
func windowNumber(_ el:AXUIElement)->UInt32? {
    var n:UInt32=0
    guard lookupID?(el,&n) == .success, n != 0 else {return nil}
    return n
}
private func processStart(_ pid:pid_t)->UInt64? {
    var info=proc_bsdinfo()
    let count=Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,count)==count else{return nil}
    return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
}
struct Ticket:Codable {
    let pid:Int32
    let launched:UInt64
    let window:UInt32
    let bundle:String?
    let owner:UUID
    let pinned:Bool
    let number:Int
    let saved:CGRect?
    let nickname:String
    let folded:Bool
    init?(_ w:WindowRef) {
        guard !w.app.isTerminated,let time=processStart(w.app.processIdentifier),let num=w.identity else {return nil}
        pid=w.app.processIdentifier;launched=time
        window=num;bundle=w.app.bundleIdentifier;owner=w.owner;pinned=w.pinned
        number=w.number;saved=w.saved;nickname=w.nickname;folded=w.folded
    }
    var liveProcess:Bool {processStart(pid)==launched}
    var running:NSRunningApplication? {
        guard let app=NSRunningApplication(processIdentifier:pid), !app.isTerminated,
              app.bundleIdentifier==bundle,processStart(pid)==launched else {return nil}
        return app
    }
    func find()->WindowRef? {
        guard let app=running else{return nil}
        let root=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.25)
        let all=get(root,"AXWindows") as? [AXUIElement] ?? []
        guard let el=all.first(where:{windowNumber($0)==window}) else{return nil}
        let w=WindowRef(el,app:app,owner:owner,number:number)
        guard w.identity==window else{return nil}
        w.pinned=pinned;w.saved=saved ?? w.saved;w.nickname=nickname
        w.folded=folded && w.minimized==true
        return w
    }
}

// Only apps explicitly selected by the user get a creation observer.
final class NewWindows {
    private var observers:[pid_t:AXObserver]=[:]
    private var notifications:[NSObjectProtocol]=[]
    private var alreadySeen=[pid_t:Set<UInt32>]()
    private weak var model:Model?
    private let nc=NSWorkspace.shared.notificationCenter
    init(_ m:Model){
        model=m
        for event in [NSWorkspace.didLaunchApplicationNotification,NSWorkspace.didActivateApplicationNotification,NSWorkspace.didTerminateApplicationNotification] {
            notifications.append(nc.addObserver(forName:event,object:nil,queue:.main){[weak self] note in
                guard let self=self,let app=note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else{return}
                if event==NSWorkspace.didTerminateApplicationNotification {self.stop(app.processIdentifier)}
                else if let bid=app.bundleIdentifier,self.model?.allowedApps.contains(bid)==true {
                    self.begin(app,launch:event==NSWorkspace.didLaunchApplicationNotification)
                }
            })
        }
    }
    deinit {
        for t in notifications {nc.removeObserver(t)}
        for pid in Array(observers.keys) {stop(pid)}
    }
    func stop(_ pid:pid_t){
        if let o=observers.removeValue(forKey:pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(o),.commonModes)
        }
        alreadySeen.removeValue(forKey:pid)
    }
    func sync(){
        guard let m=model else{return}
        let apps=NSWorkspace.shared.runningApplications.filter{app in
            m.trusted && app.bundleIdentifier.map(m.allowedApps.contains) == true && !app.isTerminated
        }
        let ids=Set(apps.map{$0.processIdentifier})
        for p in Array(observers.keys) where !ids.contains(p) {stop(p)}
        for app in apps {begin(app,launch:false)}
    }
    private func begin(_ app:NSRunningApplication,launch:Bool){
        let pid=app.processIdentifier
        guard observers[pid]==nil,model?.trusted==true,pid != getpid() else{return}
        let root=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.3)
        var ref:AXObserver?
        let result=AXObserverCreate(pid,{_,el,_,ctx in
            guard let ctx=ctx else {return}
            let owner=Unmanaged<NewWindows>.fromOpaque(ctx).takeUnretainedValue()
            owner.created(el)
        },&ref)
        guard result == .success,let observer=ref,
              AXObserverAddNotification(observer,root,kAXWindowCreatedNotification as CFString,Unmanaged.passUnretained(self).toOpaque()) == .success else {
            model?.report("暂时无法识别"+(app.localizedName ?? "此应用")+"的新窗口，可手动加入。",true)
            return
        }
        observers[pid]=observer
        CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
        let wins=get(root,"AXWindows") as? [AXUIElement] ?? []
        alreadySeen[pid]=launch ? []:Set(wins.compactMap(windowNumber))
        if launch {for w in wins {created(w)}}
    }
    func created(_ el:AXUIElement){
        var pid:pid_t=0
        guard let m=model, !m.paused, AXUIElementGetPid(el,&pid) == .success,observers[pid] != nil else{return}
        guard let key=NSRunningApplication(processIdentifier:pid)?.bundleIdentifier,
              let owner=m.destination(key) else{return}
        check(el,pid,owner,retry:2)
    }
    private func check(_ el:AXUIElement,_ pid:pid_t,_ owner:UUID,retry:Int){
        DispatchQueue.main.asyncAfter(deadline:.now()+(retry==2 ? 0.16:0.35)){[weak self] in
            guard let self=self,let m=self.model,!m.paused,self.observers[pid] != nil,
                  let app=NSRunningApplication(processIdentifier:pid),!app.isTerminated,
                  let bid=app.bundleIdentifier,m.allowedApps.contains(bid),!app.isHidden else{return}
            if let key=windowNumber(el),self.alreadySeen[pid]?.contains(key)==true{return}
            if let ref=m.adoptCreated(el,app:app,requested:owner){
                if let key=ref.identity {self.alreadySeen[pid,default:[]].insert(key)}
            }else if retry>0 {self.check(el,pid,owner,retry:retry-1)}
        }
    }
}

// Activation covers Command-Tab even if all of an app's windows are in the Dock.
// Focus changes cover a Dock window selection within the already-active app.
final class FocusFollow {
    private weak var model:Model?
    private var activated:NSObjectProtocol?
    private var shown:NSObjectProtocol?
    private var observers=[pid_t:AXObserver]()
    private var last=[pid_t:UUID]()
    private var ticket=0
    private var activationPID:pid_t?
    private let center=NSWorkspace.shared.notificationCenter
    init(_ m:Model) {
        model=m
        activated=center.addObserver(forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main){ [weak self] note in
            guard let self=self,let app=note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else{return}
            let pid=app.processIdentifier
            if let key=app.bundleIdentifier,self.model?.fixedApps[key] != nil,self.observers[pid]==nil {self.sync()}
            self.model?.refreshOnActivation(pid)
            self.activationPID=pid
            self.enqueue(pid)
            // A previously minimized window may enter AXWindows only after
            // activation. Reconnect only the exact saved instance.
            DispatchQueue.main.asyncAfter(deadline:.now()+0.32){[weak self] in
                guard let self=self,let model=self.model,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else{return}
                let count=model.windows.count
                model.refreshOnActivation(pid)
                if count<model.windows.count {self.activationPID=pid;self.enqueue(pid)}
            }
        }
        shown=center.addObserver(forName:NSWorkspace.didUnhideApplicationNotification,object:nil,queue:.main){[weak self] note in
            guard let self=self,let app=note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier==app.processIdentifier else{return}
            self.activationPID=app.processIdentifier
            self.enqueue(app.processIdentifier)
        }
        m.onLayoutChange={ [weak self] in self?.cancel() }
        sync()
    }
    deinit {
        if let token=activated {center.removeObserver(token)}
        if let token=shown {center.removeObserver(token)}
        for pid in Array(observers.keys) {stop(pid)}
    }
    private func cancel(){ticket+=1;activationPID=nil}
    private func stop(_ pid:pid_t){
        if let observer=observers.removeValue(forKey:pid){
            CFRunLoopRemoveSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
        }
        last.removeValue(forKey:pid)
    }
    func sync(){
        guard let m=model else{return}
        var wanted=Set(m.windows.filter{m.trusted && m.followEnabled && !$0.app.isTerminated && !$0.pinned}.map{$0.app.processIdentifier})
        if m.trusted && m.followEnabled && !m.fixedApps.isEmpty {
            for app in NSWorkspace.shared.runningApplications where !app.isTerminated && app.processIdentifier != getpid() {
                if let bid=app.bundleIdentifier,m.fixedApps[bid] != nil {wanted.insert(app.processIdentifier)}
            }
        }
        for pid in Array(observers.keys) where !wanted.contains(pid) {stop(pid)}
        if !m.followEnabled || !m.trusted {cancel();return}
        for pid in wanted where observers[pid]==nil {
            var raw:AXObserver?
            let result=AXObserverCreate(pid,{_,el,_,ctx in
                guard let ctx=ctx else{return}
                let owner=Unmanaged<FocusFollow>.fromOpaque(ctx).takeUnretainedValue()
                var pid:pid_t=0
                if AXUIElementGetPid(el,&pid) == .success && NSWorkspace.shared.frontmostApplication?.processIdentifier==pid {
                    owner.enqueue(pid)
                }
            },&raw)
            guard result == .success,let observer=raw else{continue}
            let root=AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root,0.20)
            let ctx=Unmanaged.passUnretained(self).toOpaque()
            for name in [kAXFocusedWindowChangedNotification,kAXMainWindowChangedNotification,kAXWindowDeminiaturizedNotification,kAXWindowCreatedNotification] {
                AXObserverAddNotification(observer,root,name as CFString,ctx)
            }
            observers[pid]=observer
            CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
        }
    }
    private func enqueue(_ pid:pid_t){
        if model?.exactPID==pid || model?.restoringCompanion(pid)==true {return}
        ticket+=1
        guard let m=model,m.followEnabled,m.trusted,!m.previewing,
              (observers[pid] != nil || m.windows.contains(where:{$0.app.processIdentifier==pid && !$0.pinned}) || NSRunningApplication(processIdentifier:pid)?.bundleIdentifier.flatMap({m.fixedApps[$0]}) != nil) else{activationPID=nil;return}
        // A minimize can shift focus to a sibling before the Dock animation ends.
        if activationPID != pid && ProcessInfo.processInfo.systemUptime<m.quietUntil {return}
        resolve(pid,serial:ticket,attempt:0)
    }
    private func resolve(_ pid:pid_t,serial:Int,attempt:Int){
        DispatchQueue.main.asyncAfter(deadline:.now()+[0.055,0.105,0.22][attempt]){[weak self] in
            guard let self=self,self.ticket==serial,let m=self.model,m.followEnabled,m.trusted,
                  !m.previewing,!m.isEditing,m.deleting==nil,!m.paused || m.waitingForActivation,
                  m.switchOrigin==m.current,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else{return}
            let root=AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root,0.14)
            let refs=m.windows.filter{$0.app.processIdentifier==pid && !$0.app.isTerminated}
            guard let app=NSRunningApplication(processIdentifier:pid) else{return}
            let target=app.bundleIdentifier.flatMap{m.fixedApps[$0]}
            guard !refs.isEmpty || target != nil else{return}
            let focused=get(root,"AXFocusedWindow") ?? get(root,"AXMainWindow")
            if let focused=focused,CFGetTypeID(focused)==AXUIElementGetTypeID(){
                let w=focused as! AXUIElement
                // An actual window always wins over application-level inference.
                let number=windowNumber(w)
                let known=refs.first{CFEqual($0.element,w) || (number != nil && $0.identity==number)}
                if let known=known,known.pinned {self.activationPID=nil;return}
                if known==nil {
                    // During a manual send the next sibling can receive focus at
                    // the end of the Dock animation without a new app activation.
                    if self.activationPID != pid && ProcessInfo.processInfo.systemUptime < m.quietUntil+0.65 {return}
                    guard let target=target,!m.skipAuto(w,app:app) else{self.activationPID=nil;return}
                    if let ref=m.adoptCreated(w,app:app,requested:target,activated:true) {
                        self.follow(ref,m)
                        return
                    }
                    if attempt<2 {self.resolve(pid,serial:serial,attempt:attempt+1);return}
                    // Chat and notification surfaces can have a dialog role. Follow
                    // the app rule, but never add or minimize a transient dialog.
                    if !m.native,self.activationPID==pid,get(w,"AXModal") as? Bool != true,
                       get(w,"AXFullScreen") as? Bool != true,refs.allSatisfy({!$0.pinned && $0.owner==target}) {
                        self.enterDefault(target,m,app)
                    }
                    self.activationPID=nil;return
                }
                guard let ref=known else{return}
                if !CFEqual(ref.element,w){ref.reconnect(w)}
                if ref.minimized==false {
                    guard get(w,"AXModal") as? Bool != true,get(w,"AXFullScreen") as? Bool != true else{return}
                    self.follow(ref,m)
                    return
                }
            }
            guard self.activationPID==pid else{return}
            if attempt<2 && (attempt==0 || focused != nil || target != nil) {self.resolve(pid,serial:serial,attempt:attempt+1);return}
            self.activationPID=nil
            if let target=target,refs.allSatisfy({!$0.pinned && $0.owner==target}),
               !((get(root,"AXWindows") as? [AXUIElement] ?? []).contains(where:{m.skipAuto($0,app:app)})) {
                self.enterDefault(target,m,app)
                return
            }
            // A user-minimized window or an unassigned sibling vetoes guessing.
            guard let all=get(root,"AXWindows") as? [AXUIElement],!all.isEmpty,
                  all.allSatisfy({el in refs.contains{CFEqual(el,$0.element) && !$0.pinned && $0.folded}}) else{return}
            let candidates=refs.filter{ref in ref.folded && !ref.pinned && all.contains(where:{CFEqual($0,ref.element)})}
            guard let first=candidates.first else{return}
            let owners=Set(candidates.map{$0.owner})
            let recent=candidates.first{$0.id==self.last[pid]}
            guard let chosen=recent ?? (owners.count==1 ? first:nil) else{return}
            self.follow(chosen,m)
        }
    }
    private func enterDefault(_ target:UUID,_ m:Model,_ app:NSRunningApplication){
        if m.native {
            let candidates=m.windows.filter{$0.app==app && !$0.pinned}
            if candidates.count==1 {m.nativeFollow(candidates[0])}
            else if candidates.isEmpty {m.followUniqueDesktop(app)}
            return
        }
        if target != m.current || m.waitingForActivation {m.switchTo(target,activatedApp:app)}
    }
    private func follow(_ w:WindowRef,_ m:Model){
        activationPID=nil
        last[w.app.processIdentifier]=w.id
        if m.native {m.nativeFollow(w);return}
        guard w.owner != m.current || m.waitingForActivation else{return}
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier==w.app.processIdentifier else{return}
        m.switchTo(w.owner,preferred:w)
    }
}
