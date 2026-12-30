import AppKit
import Carbon

// Obtain app eligibility off the key-event path. Window titles and content
// are never requested. Hidden and minimized real windows remain selectable.
final class AppChooser {
    private var port:CFMachPort?
    private var source:CFRunLoopSource?
    private var observer:NSObjectProtocol?
    private var timer:Timer?
    private var recent=[pid_t]()
    private var eligible=Set<pid_t>()
    private var checking=false
    private var refreshAgain=false
    private let desktopReader=Desktops()
    private var generation=0
    private var apps=[NSRunningApplication]()
    private var selected=0
    private var panel:NSPanel?
    let picker=WindowPicker()
    private var claimed=false
    private var navigationKeys=Set<Int64>()
    private var expires:Timer?
    private let center=NSWorkspace.shared.notificationCenter
    weak var model:Model?
    var beforeShow:(()->Void)?
    init(_ m:Model){model=m}
    var active:Bool {port != nil}
    var showing:Bool {!apps.isEmpty}
    var selection:pid_t? {apps.indices.contains(selected) ? apps[selected].processIdentifier:nil}
    func choices()->[NSRunningApplication] {
        let running=NSWorkspace.shared.runningApplications.filter{$0.activationPolicy == .regular && !$0.isTerminated}
        let front=NSWorkspace.shared.frontmostApplication?.processIdentifier
        let present=eligible
        let excluded=model?.omitFromTab ?? []
        return running.filter{present.contains($0.processIdentifier) && !excluded.contains($0.bundleIdentifier ?? "")}.sorted { a,b in
            func rank(_ a:NSRunningApplication)->Int {a.processIdentifier==front ? -1:recent.firstIndex(of:a.processIdentifier) ?? Int.max}
            return rank(a)<rank(b)
        }
    }
    func update() {
        guard !checking else{refreshAgain=true;return}
        checking=true
        let snapshot=model?.tabSnapshot()
        let reader=desktopReader
        let pids=NSWorkspace.shared.runningApplications.filter{$0.activationPolicy == .regular && !$0.isTerminated}.map{$0.processIdentifier}
        DispatchQueue.global(qos:.utility).async {
            var found=Set(pids.filter{pid in
                let root=AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(root,0.08)
                let wins=get(root,"AXWindows") as? [AXUIElement] ?? []
                return wins.contains{w in
                    AXUIElementSetMessagingTimeout(w,0.06)
                    guard let role=get(w,"AXSubrole") as? String,role=="AXStandardWindow" || role=="AXDialog",
                          let value=get(w,"AXSize"),CFGetTypeID(value)==AXValueGetTypeID() else{return false}
                    var size=CGSize.zero
                    return AXValueGetValue(value as! AXValue,.cgSize,&size) && size.width>=120 && size.height>=70
                }
            })
            if let (map,managed)=snapshot {
                // AXWindows may be empty for apps on another desktop.
                let rows=CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],0) as? [[String:Any]] ?? []
                let missing=Set(pids).subtracting(found)
                for row in rows {
                    guard row["kCGWindowLayer"] as? Int==0,
                          let pid=row["kCGWindowOwnerPID"] as? Int32,missing.contains(pid),!found.contains(pid),
                          let wid=row["kCGWindowNumber"] as? UInt32,
                          let bounds=row["kCGWindowBounds"] as? [String:Double],
                          (bounds["Width"] ?? 0)>=120,(bounds["Height"] ?? 0)>=70,
                          managed.contains(wid) || (row["kCGWindowAlpha"] as? Double ?? 0)>0 else{continue}
                    let loc=reader.locations(wid)
                    if loc.count==1,map.order.contains(loc[0]),loc[0] != map.active {found.insert(pid)}
                }
            }
            DispatchQueue.main.async{[weak self,found] in
                guard let self=self else{return}
                self.eligible=found;self.checking=false
                if self.refreshAgain {self.refreshAgain=false;if self.active {self.update()}}
            }
        }
    }
    func configure(){
        guard model?.trusted==true && model?.filterTab==true else{stop();return}
        if active{return}
        let mask=[CGEventType.flagsChanged,.keyDown,.keyUp,.leftMouseDown].reduce(CGEventMask(0)){$0 | (1 << $1.rawValue)}
        guard let tap=CGEvent.tapCreate(tap:.cgSessionEventTap,place:.headInsertEventTap,options:.defaultTap,eventsOfInterest:mask,callback:{_,type,e,ctx in
            guard let ctx=ctx else{return Unmanaged.passUnretained(e)}
            let chooser=Unmanaged<AppChooser>.fromOpaque(ctx).takeUnretainedValue()
            return chooser.consume(type,e) ? nil:Unmanaged.passUnretained(e)
        },userInfo:Unmanaged.passUnretained(self).toOpaque()),let source=CFMachPortCreateRunLoopSource(nil,tap,0) else {
            model?.filterTab=false;model?.report("已保留系统 ⌘Tab，请检查辅助功能。",true);return
        }
        port=tap;self.source=source
        CFRunLoopAddSource(CFRunLoopGetMain(),source,.commonModes)
        let stack=CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],0) as? [[String:Any]] ?? []
        recent=[]
        for row in stack where row["kCGWindowLayer"] as? Int==0 {
            if let pid=row["kCGWindowOwnerPID"] as? pid_t,!recent.contains(pid){recent.append(pid)}
        }
        observer=center.addObserver(forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main){[weak self] note in
            guard let self=self,let a=note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,a.activationPolicy == .regular else{return}
            self.recent.removeAll{$0==a.processIdentifier};self.recent.insert(a.processIdentifier,at:0)
            self.recent=Array(self.recent.prefix(128))
            self.update()
        }
        update()
        timer=Timer.scheduledTimer(withTimeInterval:2.5,repeats:true){[weak self] _ in self?.update()}
        timer?.tolerance=0.45
    }
    private func consume(_ type:CGEventType,_ e:CGEvent)->Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            finish(false);claimed=false;navigationKeys.removeAll()
            if let port=port {CGEvent.tapEnable(tap:port,enable:true)}
            return false
        }
        if type == .leftMouseDown {if showing {finish(false)};return false}
        if type == .flagsChanged {
            if showing && !e.flags.contains(.maskCommand){finish(true)}
            return false
        }
        let code=e.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp {
            if navigationKeys.remove(code) != nil {return true}
            if code==kVK_Tab && claimed {claimed=false;return true}
            return false
        }
        if showing && (code==kVK_Escape || code==kVK_DownArrow || code==kVK_LeftArrow || code==kVK_RightArrow || (code==kVK_UpArrow && picker.expanded)) {
            navigationKeys.insert(code)
        }
        if showing && code==kVK_Escape {finish(false);return true}
        if showing && code==kVK_DownArrow {
            if picker.expanded {picker.advance(1)}
            else if let model=model,let frame=panel?.frame,apps.indices.contains(selected) {
                picker.begin(apps[selected],model:model,under:frame)
            }
            return true
        }
        if showing && code==kVK_UpArrow && picker.expanded {picker.cancel();return true}
        if showing && (code==kVK_LeftArrow || code==kVK_RightArrow) {
            if picker.expanded {picker.advance(code==kVK_LeftArrow ? -1:1)}
            else {step(code==kVK_LeftArrow)}
            return true
        }
        guard code==kVK_Tab,e.flags.contains(.maskCommand),e.flags.intersection([.maskAlternate,.maskControl]).isEmpty,
              !IsSecureEventInputEnabled(),model?.previewing != true else{
            if showing {finish(false)}
            return false
        }
        if !showing {
            let running=choices()
            guard !running.isEmpty else{return false}
            generation+=1;model?.endWindowChoice()
            beforeShow?()
            apps=running
            selected=apps.first==NSWorkspace.shared.frontmostApplication ? 0:(e.flags.contains(.maskShift) ? 0:-1)
            expires=Timer.scheduledTimer(withTimeInterval:0.5,repeats:true){[weak self] _ in
                if !CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand){self?.finish(false)}
            }
        }
        if picker.expanded {picker.cancel()}
        claimed=true
        step(e.flags.contains(.maskShift))
        return true
    }
    private func step(_ reverse:Bool){
        selected=(selected+(reverse ? -1:1)+apps.count)%apps.count
        let screen=(NSScreen.screens.first{$0.frame.contains(NSEvent.mouseLocation)} ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:1200,height:800)
        let count=min(apps.count,max(1,Int((screen.width-60)/78)))
        let first=min(max(0,selected-count/2),apps.count-count)
        let width=CGFloat(count*78+26)
        let frame=NSRect(x:round(screen.midX-width/2),y:round(screen.midY-61),width:width,height:122)
        if panel==nil {
            let p=NSPanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            p.isOpaque=false;p.backgroundColor = .clear;p.hidesOnDeactivate=false;p.hasShadow=true;p.animationBehavior = .none
            p.ignoresMouseEvents=true;p.level = .popUpMenu;p.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle,.transient]
            panel=p
        }
        guard let p=panel else{return}
        p.setFrame(frame,display:false)
        let box=NSVisualEffectView(frame:NSRect(origin:.zero,size:frame.size))
        box.material = .popover;box.state = .active;box.wantsLayer=true;box.layer?.cornerRadius=22;box.layer?.masksToBounds=true
        for j in 0..<count {
            let i=first+j
            let cell=NSView(frame:NSRect(x:15+CGFloat(j)*78,y:36,width:74,height:74))
            if i==selected {
                cell.wantsLayer=true;cell.layer?.cornerRadius=15;cell.layer?.backgroundColor=NSColor.controlAccentColor.withAlphaComponent(0.26).cgColor
            }
            let icon=NSImageView(frame:NSRect(x:5,y:5,width:64,height:64))
            icon.image=apps[i].icon;icon.imageScaling = .scaleProportionallyUpOrDown
            cell.addSubview(icon);box.addSubview(cell)
        }
        let label=NSTextField(labelWithString:apps[selected].localizedName ?? "应用")
        label.font = .systemFont(ofSize:13,weight:.medium);label.alignment = .center
        label.frame=NSRect(x:8,y:10,width:width-16,height:20);label.lineBreakMode = .byTruncatingTail
        box.addSubview(label);p.contentView=box;p.orderFrontRegardless()
    }
    func finish(_ commit:Bool) {
        expires?.invalidate();expires=nil
        let target=apps.indices.contains(selected) ? apps[selected]:nil
        apps=[];panel?.orderOut(nil)
        guard commit,let app=target,!app.isTerminated else{picker.cancel();return}
        let choice=generation
        if picker.expanded {
            let released=ProcessInfo.processInfo.systemUptime
            picker.release{[weak self] number in
                DispatchQueue.main.async{[weak self] in
                    guard let self=self,self.active,self.generation==choice,!self.showing else{return}
                    let age=ProcessInfo.processInfo.systemUptime-released
                    guard ![CGEventType.keyDown,.leftMouseDown,.rightMouseDown,.scrollWheel].contains(where:{CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0)<age}) else{return}
                    self.model?.activateWindow(app,number:number)
                }
            }
            return
        }
        DispatchQueue.main.async{[weak self] in
            guard let self=self,self.active,self.generation==choice,!app.isTerminated else{return}
            let stamp=ProcessInfo.processInfo.systemUptime
            self.model?.activateFromTab(app)
            // Fallback for applications that expose their window late.
            DispatchQueue.main.asyncAfter(deadline:.now()+0.32) { [weak self] in
                guard let self=self,self.active,self.generation==choice,!self.showing,!app.isTerminated,
                      NSWorkspace.shared.frontmostApplication==app else{return}
                let age=ProcessInfo.processInfo.systemUptime-stamp
                guard ![CGEventType.keyDown,.leftMouseDown,.rightMouseDown,.scrollWheel].contains(where:{CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0)<age}) else{return}
                self.model?.followUniqueDesktop(app)
            }
        }
    }
    func stop(){
        generation+=1;model?.endWindowChoice();finish(false);claimed=false;navigationKeys.removeAll()
        if let t=observer {center.removeObserver(t);observer=nil}
        timer?.invalidate();timer=nil
        if let s=source {CFRunLoopRemoveSource(CFRunLoopGetMain(),s,.commonModes);source=nil}
        if let p=port {CFMachPortInvalidate(p);port=nil}
    }
    deinit {stop()}
}
