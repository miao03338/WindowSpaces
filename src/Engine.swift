import AppKit
import ApplicationServices
import Combine

struct Space: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
}
private struct Saved: Codable { let spaces:[Space]; let current:UUID }

func get(_ e: AXUIElement, _ key:String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e,key as CFString,&v) == .success ? v : nil
}
func canSet(_ e:AXUIElement,_ key:String) -> Bool {
    var result:DarwinBoolean = false
    return AXUIElementIsAttributeSettable(e,key as CFString,&result) == .success && result.boolValue
}

final class WindowRef: Identifiable {
    let id = UUID()
    let app:NSRunningApplication
    private(set) var element:AXUIElement
    let number:Int
    let identity:UInt32?
    var nickname=""
    var owner:UUID
    var pinned = false
    var folded = false
    var group:AppFold?
    var saved:CGRect?
    var name:String { app.localizedName ?? "窗口" }
    var label:String { if !nickname.isEmpty {return nickname};return "\(name) · \(number)" }
    var minimized:Bool? { return get(element,"AXMinimized") as? Bool }
    var expired:Bool {
        if app.isTerminated {return true}
        var v:CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,"AXRole" as CFString,&v) == .invalidUIElement else{return false}
        // Some apps detach AX elements while hidden. Keep the exact live
        // WindowServer instance until it closes or the original process ends.
        guard let number=identity else{return true}
        let list=CGWindowListCopyWindowInfo(.optionAll,0) as? [[String:Any]]
        return list?.contains{($0["kCGWindowOwnerPID"] as? Int32)==app.processIdentifier && ($0["kCGWindowNumber"] as? UInt32)==number} == false
    }
    var usable: Bool {
        guard !app.isTerminated,
              get(element,"AXRole") as? String == "AXWindow",
              get(element,"AXSubrole") as? String == "AXStandardWindow",
              get(element,"AXFullScreen") as? Bool != true,
              get(element,"AXModal") as? Bool != true,
              (get(element,"AXSheets") as? [AXUIElement] ?? []).isEmpty,
              canSet(element,"AXMinimized") else {return false}
        return true
    }
    var frame:CGRect? {
        guard let xy=get(element,"AXPosition"),CFGetTypeID(xy)==AXValueGetTypeID(),
              let wh=get(element,"AXSize"),CFGetTypeID(wh)==AXValueGetTypeID() else {return nil}
        var p=CGPoint.zero, s=CGSize.zero
        guard AXValueGetValue(xy as! AXValue,.cgPoint,&p), AXValueGetValue(wh as! AXValue,.cgSize,&s) else {return nil}
        return CGRect(origin:p,size:s)
    }

    init(_ e:AXUIElement, app:NSRunningApplication, owner:UUID, number:Int) {
        self.app=app; element=e;identity=windowNumber(e); self.owner=owner; self.number=number
        AXUIElementSetMessagingTimeout(e,0.45)
        saved=frame
    }

    func matches(_ other: WindowRef) -> Bool {
        guard app.processIdentifier==other.app.processIdentifier,!app.isTerminated else{return false}
        if CFEqual(element,other.element) {return true}
        guard let id=identity,other.identity==id else{return false}
        reconnect(other.element)
        return true
    }
    func reconnect(_ el:AXUIElement) {
        guard let id=identity,windowNumber(el)==id,!app.isTerminated else{return}
        var pid:pid_t=0
        guard AXUIElementGetPid(el,&pid) == .success,pid==app.processIdentifier else{return}
        element=el
        AXUIElementSetMessagingTimeout(el,0.45)
    }
    func setFold(_ flag:Bool) -> Bool {
        let err=AXUIElementSetAttributeValue(element,"AXMinimized" as CFString,flag ? kCFBooleanTrue:kCFBooleanFalse)
        if err == .success || minimized == flag { folded=flag; return true }
        return false
    }
    func hideForSwitch() -> Bool {
        guard group==nil else {return true}
        guard let now=minimized else {return false}
        if now {return true} // A window minimized by the user stays minimized.
        folded=false
        guard !app.isHidden else {return true}
        guard usable else {return false}
        if let rect=frame {saved=rect}
        return setFold(true)
    }
    func reveal() -> Bool {
        if let group=group {return group.show()}
        guard folded else {return true}
        guard let now=minimized else {return false}
        if !now {folded=false;return true}
        return setFold(false)
    }
    func restoreFrame() -> Bool {
        guard !app.isHidden, minimized==false else {return true}
        guard let r=saved, let old=frame, usable else {return false}
        if old.equalTo(r) {return true}
        // AX coordinates use the top left of the primary display.
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let visible=NSScreen.screens.map { s -> CGRect in
            let f=s.visibleFrame
            return CGRect(x:f.minX,y:top-f.maxY,width:f.width,height:f.height)
        }
        guard visible.contains(where: { $0.intersects(CGRect(x:r.minX,y:r.minY,width:min(80,r.width),height:24)) }) else {return false}
        var size=r.size, pos=r.origin
        if size != old.size && canSet(element,"AXSize"),let v=AXValueCreate(.cgSize,&size) {
            AXUIElementSetAttributeValue(element,"AXSize" as CFString,v)
        }
        if canSet(element,"AXPosition"), let v=AXValueCreate(.cgPoint,&pos) {
            AXUIElementSetAttributeValue(element,"AXPosition" as CFString,v)
        }
        guard let actual=frame else {return false}
        return abs(actual.minX-r.minX)<3 && abs(actual.minY-r.minY)<3 && abs(actual.width-r.width)<3 && abs(actual.height-r.height)<3
    }
}

// Hide an app only if ALL of its windows can safely leave together.
// A different space, a system panel or an unassigned window vetoes the fast path.
final class AppFold {
    private let root:AXUIElement
    private let app:NSRunningApplication
    private let members=NSHashTable<WindowRef>.weakObjects()
    private init(_ app:NSRunningApplication) {
        self.app=app
        root=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.2)
    }
    var stillHidden:Bool {return get(root,"AXHidden") as? Bool != false}
    static func hide(_ ws:[WindowRef],allCG:[[String:Any]]) {
        guard let w=ws.first,w.app.activationPolicy == .regular,w.app.bundleIdentifier != "com.apple.finder",
              ws.allSatisfy({$0.owner==w.owner && !$0.pinned && !$0.folded && $0.identity != nil}),
              !w.app.isTerminated,!w.app.isHidden else{return}
        let fold=AppFold(w.app)
        guard !fold.stillHidden,canSet(fold.root,"AXHidden"),
              let ax=get(fold.root,"AXWindows") as? [AXUIElement],
              ax.count==ws.count,ax.allSatisfy({el in ws.contains{CFEqual($0.element,el)}}) else{return}
        let ids=Set(ws.compactMap{$0.identity})
        let cg=allCG.filter{($0["kCGWindowOwnerPID"] as? Int32)==w.app.processIdentifier && ($0["kCGWindowLayer"] as? Int)==0}
        let visible=Set(cg.filter{($0["kCGWindowIsOnscreen"] as? Bool)==true}.compactMap{$0["kCGWindowNumber"] as? UInt32})
        guard visible==ids,
              ws.allSatisfy({$0.minimized==false && $0.usable}) else{return}
        for ref in ws {if let r=ref.frame {ref.saved=r}}
        guard AXUIElementSetAttributeValue(fold.root,"AXHidden" as CFString,kCFBooleanTrue) == .success else{return}
        for ref in ws {fold.members.add(ref);ref.group=fold;ref.folded=true}
    }
    func show()->Bool {
        if !app.isTerminated && stillHidden {
            guard AXUIElementSetAttributeValue(root,"AXHidden" as CFString,kCFBooleanFalse) == .success else{return false}
        }
        clear()
        return true
    }
    func clear() {
        for w in members.allObjects where w.group===self {w.group=nil;w.folded=false}
    }
}

final class Model:ObservableObject {
    @Published private(set) var spaces:[Space]
    @Published private(set) var current:UUID
    @Published private(set) var windows:[WindowRef]=[]
    @Published var candidate:WindowRef?
    @Published var trusted=AXIsProcessTrusted()
    @Published var notice=""
    @Published var problem=false
    @Published var paused=false
    @Published var editing:UUID?
    @Published var deleting:UUID?
    @Published var draft=""
    @Published var renameError=""
    @Published var newSpace=false
    @Published var viewAll=false
    @Published var conflicts=Set<Int>()
    let store:UserDefaults
    var onStatus:(()->Void)?
    private var nextNumber=1
    private var revision=0
    @Published var naming:UUID?
    @Published var previous:UUID?
    @Published var allowedApps=Set<String>()
    @Published var fastGroups=true
    func configureFast(_ active:Bool) {
        if !active {
            for w in windows where w.group != nil {
                if !w.reveal() {report("有应用暂时无法展开，稍后再试。",true);return}
            }
        }
        fastGroups=active
        store.set(active,forKey:"fastGroups")
        if !paused {switchTo(current)}
    }
    @Published private(set) var fixedApps=[String:UUID]()
    @Published var capsEnabled=true
    @Published var capsAvailable=false
    @Published var capsDirect=false
    @Published var lastSteps=0
    var onCapsChanged:(()->Void)?
    func enableCaps(_ enabled:Bool){
        capsEnabled=enabled
        store.set(enabled,forKey:"cmd-caps-enabled")
        onCapsChanged?()
    }
    @Published private(set) var followEnabled=true
    var onLayoutChange:(()->Void)?
    private(set) var quietUntil=0.0
    private(set) var waitingForActivation=false
    func configureFollow(_ value:Bool){
        followEnabled=value
        store.set(value,forKey:"follow-activation")
        onLayoutChange?()
        report(value ? "切换应用时跟随已归类的窗口。":"已关闭自动跟随。")
    }
    private func userLayoutChange(){
        focusRequest=nil
        quietUntil=ProcessInfo.processInfo.systemUptime+0.55
        onLayoutChange?()
    }
    var didUpdateRules:(()->Void)?
    private var ignored=[WindowRef]()
    func skipAuto(_ el:AXUIElement,app:NSRunningApplication)->Bool {
        ignored.removeAll{$0.app.isTerminated}
        return ignored.contains { $0.app.processIdentifier==app.processIdentifier && CFEqual($0.element,el) }
    }
    private var pending=[Ticket]()
    private var loaded=false
    private var queued:DispatchWorkItem?
    private var pendingID:UUID?
    private var focusRequest:FocusRequest?
    // Count another chord even while the previous window animation is coalescing.
    var previewing=false
    @Published private(set) var native=false
    @Published private(set) var outside=false
    @Published private(set) var linkedApps=Set<String>()
    @Published var filterTab=true
    @Published private(set) var omitFromTab=Set<String>()
    struct RemoteItem:Identifiable {
        let id:UInt32
        let owner:UUID
        let app:NSRunningApplication
        let label:String
    }
    @Published private(set) var remote=[RemoteItem]()
    var totalCount:Int {windows.count+remote.count}
    func count(in space:UUID)->Int {
        windows.filter{!$0.pinned && $0.owner==space}.count+remote.filter{$0.owner==space}.count
    }
    func omit(_ key:String,_ value:Bool){
        if value {omitFromTab.insert(key)}else{omitFromTab.remove(key)}
        store.set(omitFromTab.sorted(),forKey:"tab-excluded")
    }
    private func refreshRemote(_ map:DesktopMap){
        // A valid saved ID remains countable while AXWindows is empty.
        let attached=Set(windows.compactMap{$0.identity})
        remote=pending.compactMap{ticket in
            guard !attached.contains(ticket.window),!ticket.pinned,let app=ticket.running else{return nil}
            let loc=desktops.locations(ticket.window)
            guard loc.count==1,let space=owner(loc[0],map) else{return nil}
            let label=ticket.nickname.isEmpty ? (app.localizedName ?? "应用")+" · "+String(ticket.number):ticket.nickname
            return RemoteItem(id:ticket.window,owner:space,app:app,label:label)
        }
    }
    var tabChanged:(()->Void)?
    private let desktops=Desktops.system
    private var bindings=[String:String]()
    private var moving=Set<UUID>()
    private var spaceMonitor:NSObjectProtocol?
    private var switchSeq=0
    private var desired:UUID?
    private var nativeMap:DesktopMap? {
        guard let first=spaces.first,let key=bindings[first.id.uuidString],let map=desktops.map(key),
              spaces.allSatisfy({s in bindings[s.id.uuidString].flatMap(map.id) != nil}) else{return nil}
        return map
    }
    private func nativeID(_ space:UUID,_ map:DesktopMap)->UInt64? {
        bindings[space.uuidString].flatMap(map.id)
    }
    private func owner(_ id:UInt64,_ map:DesktopMap)->UUID? {
        spaces.first{nativeID($0.id,map)==id}?.id
    }
    func setupNative() {
        guard !native else{return}
        native=true
        bindings=store.dictionary(forKey:"desktop-uuids") as? [String:String] ?? [:]
        linkedApps=Set(store.stringArray(forKey:"linked-windows") ?? [])
        omitFromTab=Set(store.stringArray(forKey:"tab-excluded") ?? [])
        filterTab=(store.object(forKey:"filter-tab") as? Bool) ?? true
        spaceMonitor=NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.activeSpaceDidChangeNotification,object:nil,queue:.main){[weak self] _ in
            self?.syncDesktop()
        }
        guard trusted else{return}
        connectDesktops()
    }
    deinit {
        if let token=spaceMonitor {NSWorkspace.shared.notificationCenter.removeObserver(token)}
    }
    func connectDesktops(rebind:Bool=false){
        guard trusted,desktops.supported else {paused=true;report("当前系统暂不支持原生窗口移动。",true);return}
        let first=bindings.isEmpty || rebind
        if first {
            guard let map=desktops.map(),map.keys.count>=spaces.count else {
                paused=true;report("请在调度中心补足 \(spaces.count) 个普通桌面，再点重新连接。",true);return
            }
            bindings=Dictionary(uniqueKeysWithValues:zip(spaces.map{$0.id.uuidString},map.keys))
            store.set(bindings,forKey:"desktop-uuids")
        }
        guard let map=nativeMap else {paused=true;report("原桌面已变化。请核对顺序后重新连接。",true);return}
        paused=store.bool(forKey:"native-paused");waitingForActivation=false
        quietUntil=ProcessInfo.processInfo.systemUptime+0.8
        if first && !paused {
            // Migrate only exact window tickets recovered from 2.0.
            for w in windows where !w.pinned && !w.folded {
                guard let n=w.identity,let target=nativeID(w.owner,map),desktops.locations(n) != [target] else{continue}
                _=place(w,in:w.owner,follow:false)
            }
        }
        syncDesktop()
        if !problem {report("已连接 \(spaces.count) 个原生桌面。")}
    }
    func togglePause(){
        guard nativeMap != nil else{connectDesktops(rebind:true);return}
        paused.toggle();store.set(paused,forKey:"native-paused")
        userLayoutChange();syncDesktop();report(paused ? "已暂停自动归类，窗口留在原桌面。":"已恢复自动归类。")
    }
    var disconnected:Bool {native && nativeMap==nil}
    func linkChildren(_ key:String,_ value:Bool) {
        if value {linkedApps.insert(key)} else {linkedApps.remove(key)}
        store.set(linkedApps.sorted(),forKey:"linked-windows")
        report(value ? "新分窗口沿用应用默认空间。":"新分窗口留在创建时的桌面。")
    }
    func syncDesktop(){
        guard native else{return}
        guard let map=nativeMap else {outside=true;paused=true;report("请检查原生桌面数量和顺序，再重新连接。",true);return}
        let actual=owner(map.active,map)
        outside=actual==nil
        if let id=actual,current != id {
            previous=current;current=id;viewAll=false
            quietUntil=ProcessInfo.processInfo.systemUptime+0.32
        }
        if desired==actual {desired=nil}
        syncLocations(map)
        refreshRemote(map)
        saveSession();onStatus?()
    }
    private func syncLocations(_ map:DesktopMap) {
        for w in windows where !moving.contains(w.id) && !w.pinned {
            guard let n=w.identity,!w.app.isTerminated else{continue}
            let ids=desktops.locations(n)
            if ids.count==1,let actual=owner(ids[0],map) {w.owner=actual}
        }
    }
    private func go(_ id:UUID){
        guard let map=nativeMap,let dest=nativeID(id,map) else{report("目标桌面不可用。",true);return}
        userLayoutChange()
        guard desktops.select(dest,on:map) else{report("macOS 未切换桌面。",true);return}
        desired=id;switchSeq+=1
        let serial=switchSeq
        // Dock can ignore the first press during a Space animation. Retry
        // once only if the original desktop is still active and the user
        // hasn't supplied any new input since our shortcut was delivered.
        let started=ProcessInfo.processInfo.systemUptime
        for delay in [0.04,0.22,0.55,1.25] {
            DispatchQueue.main.asyncAfter(deadline:.now()+delay){[weak self] in
                guard let self=self,self.switchSeq==serial,self.desired==id else{return}
                // Space notifications normally finish the switch. A poll while
                // the old desktop is still active must not scan and save all windows.
                if self.nativeMap?.active==dest {
                    self.syncDesktop()
                    return
                }
                if delay==0.55,let live=self.nativeMap,live.active==map.active,
                        !self.previewing,!self.isEditing,self.deleting==nil {
                    let age=ProcessInfo.processInfo.systemUptime-started
                    let changed=[CGEventType.leftMouseDown,.rightMouseDown,.otherMouseDown,.scrollWheel,.keyDown,.flagsChanged].contains{
                        CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0) < age - 0.04
                    }
                    if !changed {_=self.desktops.select(dest,on:live)}
                } else if delay==1.25 {self.desired=nil;self.report("切换未完成，请再试一次。",true)}
            }
        }
    }
    @discardableResult private func place(_ w:WindowRef,in id:UUID,follow:Bool)->Bool {
        guard !moving.contains(w.id),let map=nativeMap,let target=nativeID(id,map),let num=w.identity else{
            report("窗口正在移动或桌面不可用。",true);return false
        }
        let before=desktops.locations(num)
        let stamp=ProcessInfo.processInfo.systemUptime
        guard desktops.send(w,to:target,on:map) else{
            report("未移动。请选择当前显示器上的普通窗口。",true);return false
        }
        moving.insert(w.id)
        if !windows.contains(where:{$0.id==w.id}) {
            if let first=before.first,let original=owner(first,map){w.owner=original}
            windows.append(w);nextNumber=max(nextNumber,w.number+1)
        }
        verifyMove(w,id,target,follow,stamp,0)
        return true
    }
    private func verifyMove(_ w:WindowRef,_ id:UUID,_ target:UInt64,_ follow:Bool,_ stamp:Double,_ attempt:Int){
        guard let n=w.identity,!w.app.isTerminated,windows.contains(where:{$0.id==w.id}) else{moving.remove(w.id);return}
        if desktops.locations(n) != [target] {
            if attempt<4 {
                DispatchQueue.main.asyncAfter(deadline:.now()+[0.04,0.1,0.2,0.4][attempt]){[weak self] in
                    self?.verifyMove(w,id,target,follow,stamp,attempt+1)
                }
            } else {
                moving.remove(w.id);syncDesktop();report(w.name+" 未移到目标桌面，保留实际归属。",true)
            }
            return
        }
        moving.remove(w.id)
        w.owner=id;w.pinned=false;w.folded=false
        ignored.removeAll{$0.matches(w)}
        saveSession();report(w.name+" 已在「"+(spaces.first{$0.id==id}?.name ?? "")+"」。")
        let age=ProcessInfo.processInfo.systemUptime-stamp
        if follow && followEnabled && !paused && !previewing && !isEditing && age<0.8 &&
           ![CGEventType.keyDown,.leftMouseDown,.rightMouseDown,.scrollWheel].contains(where:{CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0)<age}) {
            go(id)
        }
    }
    // Window selection is explicit. A desktop move here changes the view,
    // never the saved owner of the selected window.
    private var exactChoice=0
    private(set) var exactPID:pid_t?
    func endWindowChoice(){
        exactChoice+=1;exactPID=nil
    }
    func pickerInfo(_ pid:pid_t)->([UInt64:String],[UInt32:String]){
        var labels=[UInt64:String](),aliases=[UInt32:String]()
        if let map=nativeMap {
            for (i,space) in spaces.enumerated(){
                if let n=nativeID(space.id,map) {labels[n]="\(i+1) · "+space.name}
            }
        }
        for w in windows where w.app.processIdentifier==pid && !w.app.isTerminated {
            if let n=w.identity {aliases[n]=w.nickname}
        }
        for t in pending where t.pid==pid && t.running != nil {aliases[t.window]=t.nickname}
        return (labels,aliases)
    }
    func activateWindow(_ app:NSRunningApplication,number:UInt32){
        guard trusted,!app.isTerminated,!previewing,!isEditing,deleting==nil else{return}
        let pid=app.processIdentifier
        let rows=CGWindowListCopyWindowInfo(.optionAll,0) as? [[String:Any]] ?? []
        let root=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.09)
        func element()->AXUIElement? {
            (get(root,"AXWindows") as? [AXUIElement])?.first{windowNumber($0)==number}
        }
        guard rows.contains(where:{$0["kCGWindowOwnerPID"] as? Int32==pid && $0["kCGWindowNumber"] as? UInt32==number}) || element() != nil else{
            report("所选窗口已关闭。",true);return
        }
        let locations=desktops.locations(number)
        // Apps may keep a closed NSWindow object alive for reuse.
        if !app.isHidden && (locations.isEmpty || locations.contains(nativeMap?.active ?? 0)) && element()==nil {
            report("所选窗口已关闭。",true);return
        }
        var destination:UInt64?
        if locations.count==1,let id=locations.first,let map=nativeMap,id != map.active {
            guard let space=owner(id,map) else {report("所选窗口在未绑定的桌面。",true);return}
            destination=id;go(space)
        }
        endWindowChoice()
        let choice=exactChoice,seq=switchSeq
        exactPID=pid
        onLayoutChange?()
        let stamp=ProcessInfo.processInfo.systemUptime
        if app.isHidden {_=app.unhide()}
        func attempt(_ i:Int) {
            guard exactChoice==choice else{return}
            let elapsed=ProcessInfo.processInfo.systemUptime-stamp
            let interrupted=[CGEventType.keyDown,.leftMouseDown,.rightMouseDown,.otherMouseDown,.scrollWheel].contains{
                CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0)<elapsed-0.035
            }
            guard !interrupted,seq==switchSeq,!app.isTerminated,!previewing else{endWindowChoice();return}
            let arrived=destination==nil || nativeMap?.active==destination
            let currentElement=arrived ? element():nil
            if arrived && destination==nil && currentElement==nil && i>=2 {
                endWindowChoice();report("所选窗口已关闭。",true);return
            }
            if let el=currentElement {
                AXUIElementSetMessagingTimeout(el,0.09)
                guard get(el,"AXModal") as? Bool != true,get(el,"AXFullScreen") as? Bool != true else{endWindowChoice();return}
                let focused=get(root,"AXFocusedWindow")
                if focused.map({CFEqual($0,el)})==true && NSWorkspace.shared.frontmostApplication?.processIdentifier==pid && get(el,"AXMinimized") as? Bool==false {
                    AXUIElementPerformAction(el,kAXRaiseAction as CFString)
                    endWindowChoice();return
                }
                if get(el,"AXMinimized") as? Bool==true {AXUIElementSetAttributeValue(el,"AXMinimized" as CFString,kCFBooleanFalse)}
                AXUIElementSetAttributeValue(el,"AXMain" as CFString,kCFBooleanTrue)
                AXUIElementPerformAction(el,kAXRaiseAction as CFString)
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                    _=app.activate()
                    AXUIElementSetAttributeValue(root,"AXFrontmost" as CFString,kCFBooleanTrue)
                }
                AXUIElementSetAttributeValue(el,"AXFocused" as CFString,kCFBooleanTrue)
                AXUIElementPerformAction(el,kAXRaiseAction as CFString)
            }
            guard i<15 else {endWindowChoice();report("未能聚焦所选窗口。",true);return}
            DispatchQueue.main.asyncAfter(deadline:.now()+0.065){[weak self] in
                guard self?.exactChoice==choice else{return}
                attempt(i+1)
            }
        }
        attempt(0)
    }
    // Only numeric IDs are needed for the ordinary app chooser.
    func tabSnapshot()->(DesktopMap,Set<UInt32>)? {
        guard let map=nativeMap else{return nil}
        let managed=Set(windows.compactMap{$0.identity}+pending.compactMap{$0.running != nil ? $0.window:nil})
        return (map,managed)
    }
    // Activate first. A uniquely assigned remote app can begin its native
    // desktop transition in the same turn, without waiting for AX focus.
    func activateFromTab(_ app:NSRunningApplication) {
        if app.isHidden {_=app.unhide()}
        guard app.activate() || app.isActive else{return}
        guard native,followEnabled,!paused,!previewing,!isEditing,deleting==nil,
              let map=nativeMap,owner(map.active,map) != nil else{return}
        let pid=app.processIdentifier
        let refs=windows.filter{$0.app==app}
        let waiting=pending.filter{$0.pid==pid && $0.running != nil}
        guard !refs.contains(where:{$0.pinned || moving.contains($0.id)}),
              !waiting.contains(where:{$0.pinned}) else{return}
        let known=refs.compactMap{$0.identity}+waiting.map{$0.window}
        guard !known.isEmpty else{return}
        let ids=Set(known.flatMap{desktops.locations($0)})
        if ids.contains(map.active) {
            if ids.count>1 {preferLocalWindow(app)}
            return
        }
        guard ids.count==1,let id=ids.first,let target=owner(id,map),desired != target else{return}
        guard !hasLocalWindow(pid) else{return}
        go(target)
    }
    // Include exempt and newly created local windows even before AX knows them.
    private func hasLocalWindow(_ pid:pid_t)->Bool {
        guard let rows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]] else{return true}
        return rows.contains{ row in
            guard row["kCGWindowOwnerPID"] as? Int32==pid,
                  row["kCGWindowLayer"] as? Int==0,
                  let size=row["kCGWindowBounds"] as? [String:Double] else{return false}
            return (size["Height"] ?? 0)>=70 && (size["Width"] ?? 0)>=120
        }
    }
    func followUniqueDesktop(_ app:NSRunningApplication) {
        guard native,followEnabled,!paused,!previewing,desired==nil,let map=nativeMap else{return}
        let pid=app.processIdentifier
        let known=windows.filter{$0.app==app && !$0.pinned}.compactMap{$0.identity} +
            pending.filter{$0.pid==pid && !$0.pinned && $0.running != nil}.map{$0.window}
        let ids=Set(known.flatMap{desktops.locations($0)})
        guard ids.count==1,let id=ids.first,id != map.active,let target=owner(id,map) else{return}
        guard !hasLocalWindow(pid) else{return}
        let ax=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax,0.08)
        if let f=get(ax,"AXFocusedWindow"),CFGetTypeID(f)==AXUIElementGetTypeID(),
           let n=windowNumber(f as! AXUIElement),!known.contains(n){return}
        go(target)
    }
    private func preferLocalWindow(_ app:NSRunningApplication){
        guard native,followEnabled,!paused,let map=nativeMap else{return}
        let refs=windows.filter{$0.app==app && !$0.pinned}
        let candidates=refs.filter{w in
            guard let n=w.identity else{return false}
            return desktops.locations(n)==[map.active] && w.minimized==false
        }
        guard !candidates.isEmpty else{return}
        let root=AXUIElementCreateApplication(app.processIdentifier)
        if let focused=get(root,"AXFocusedWindow"),candidates.contains(where:{CFEqual($0.element,focused)}) {return}
        guard let w=candidates.first,w.usable else{return}
        AXUIElementSetAttributeValue(w.element,"AXMain" as CFString,kCFBooleanTrue)
        AXUIElementPerformAction(w.element,kAXRaiseAction as CFString)
    }
    func nativeFollow(_ w:WindowRef){
        guard !moving.contains(w.id),!paused,!w.pinned,let n=w.identity,let map=nativeMap else{return}
        let ids=desktops.locations(n)
        guard ids.count==1,let actual=owner(ids[0],map) else{return}
        w.owner=actual
        if map.active != ids[0] && ProcessInfo.processInfo.systemUptime>quietUntil {go(actual)}
        else if current != actual && map.active==ids[0] {syncDesktop()}
    }
    private func adoptNative(_ el:AXUIElement,_ app:NSRunningApplication,_ key:String,_ requested:UUID,_ activated:Bool)->WindowRef? {
        let w=WindowRef(el,app:app,owner:requested,number:nextNumber)
        if let old=windows.first(where:{$0.matches(w)}) {return old}
        guard w.usable,w.minimized==false,let rect=w.frame,rect.width>=240,rect.height>=140,
              let n=w.identity,let map=nativeMap else{return nil}
        let ids=desktops.locations(n)
        guard ids.count==1,let original=owner(ids[0],map) else{return nil}
        // The first normal window anchors the default. Independent windows keep
        // the desktop on which macOS actually created them, even on fast switches.
        prune()
        let sibling=windows.contains{$0.app.processIdentifier==app.processIdentifier} ||
            pending.contains{$0.pid==app.processIdentifier && $0.running != nil && $0.window != n && !desktops.locations($0.window).isEmpty}
        let dest=(sibling && !linkedApps.contains(key)) ? original:(fixedApps[key] ?? original)
        w.owner=original
        let active=app.isActive && (activated || get(AXUIElementCreateApplication(app.processIdentifier),"AXFocusedWindow").map{CFEqual($0,el)}==true)
        guard place(w,in:dest,follow:active && dest != original) else{return nil}
        return w
    }
    var switchOrigin:UUID {desired ?? pendingID ?? current}
    var isEditing:Bool {newSpace || editing != nil || naming != nil}
    var currentIndex:Int {spaces.firstIndex(where:{$0.id==current}) ?? 0}
    var currentSpace:Space {spaces[currentIndex]}
    var foldedCount:Int {windows.filter{$0.folded}.count}
    var selected:[WindowRef] {windows.filter{$0.owner==current || $0.pinned}}
    init(_ store: UserDefaults = .standard) {
        self.store=store
        fastGroups=(store.object(forKey:"fastGroups") as? Bool) ?? true
        followEnabled=(store.object(forKey:"follow-activation") as? Bool) ?? true
        capsEnabled=(store.object(forKey:"cmd-caps-enabled") as? Bool) ?? true
        if let raw=store.data(forKey:"groups-v1"), let saved=try? JSONDecoder().decode(Saved.self,from:raw),
           !saved.spaces.isEmpty, saved.spaces.contains(where:{$0.id==saved.current}) {
            spaces=saved.spaces;current=saved.current
        } else {
            let defaults=["数学备课","试卷分析","课后反馈"].map{Space(name:$0)}
            spaces=defaults;current=defaults[0].id
        }
        allowedApps=Set(store.stringArray(forKey:"auto-v1") ?? [])
        let map=store.dictionary(forKey:"auto-targets-v1") as? [String:String] ?? [:]
        for (key,value) in map where allowedApps.contains(key) {
            if let id=UUID(uuidString:value),spaces.contains(where:{$0.id==id}) {fixedApps[key]=id}
        }
        if let raw=store.data(forKey:"windows-v1"),let tickets=try? JSONDecoder().decode([Ticket].self,from:raw) {pending=tickets}
        loadSession()
    }
    func refreshOnActivation(_ pid:pid_t){
        guard trusted,followEnabled,pending.contains(where:{$0.pid==pid}) else{return}
        loadSession(only: native ? pid:nil)
    }
    func loadSession(only activatedPID:pid_t?=nil) {
        guard trusted, !loaded || !pending.isEmpty else {return}
        loaded=true
        let oldCount=windows.count
        var remaining=[Ticket]()
        for t in pending where spaces.contains(where:{$0.id==t.owner}) && t.liveProcess {
            nextNumber=max(nextNumber,t.number+1)
            if let pid=activatedPID,t.pid != pid {
                remaining.append(t)
                continue
            }
            if let w=t.find() {
                if !windows.contains(where:{$0.matches(w)}) {windows.append(w)}
            } else {remaining.append(t)}
        }
        pending=remaining
        if native,let map=nativeMap {refreshRemote(map)}
        if windows.count>oldCount {
            if oldCount==0 && !native {paused=true;waitingForActivation=true}
            report("已找回 \(windows.count-oldCount) 个窗口。点空间名称开始切换。")
        }
    }
    func saveSession() {
        if let data=try? JSONEncoder().encode(Saved(spaces:spaces,current:current)) {store.set(data,forKey:"groups-v1")}
        let all=windows.compactMap(Ticket.init)+pending.filter{t in spaces.contains{$0.id==t.owner} && t.liveProcess && !windows.contains(where:{$0.identity==t.window && $0.app.processIdentifier==t.pid})}
        if let data=try? JSONEncoder().encode(all) {store.set(data,forKey:"windows-v1")}
    }
    private func writeRules(){
        store.set(Array(allowedApps).sorted(),forKey:"auto-v1")
        store.set(fixedApps.mapValues{$0.uuidString},forKey:"auto-targets-v1")
        didUpdateRules?()
    }
    func setAuto(_ key:String,enabled:Bool,target:UUID?=nil){
        if let id=target,!spaces.contains(where:{$0.id==id}) {return}
        if enabled {allowedApps.insert(key)} else {allowedApps.remove(key)}
        fixedApps[key]=enabled ? target:nil
        saveSession()
        writeRules()
        report("已保存新窗口规则。现有窗口保持原样。")
    }
    func ruleLabel(_ key:String)->String {
        guard allowedApps.contains(key) else{return "不自动加入"}
        if let id=fixedApps[key],let space=spaces.first(where:{$0.id==id}) {return space.name}
        return "跟随当前空间"
    }
    func destination(_ key:String)->UUID? {
        guard allowedApps.contains(key) else{return nil}
        return fixedApps[key] ?? switchOrigin
    }
    func adoptCreated(_ e:AXUIElement,app:NSRunningApplication,requested:UUID?=nil,activated:Bool=false)->WindowRef? {
        guard trusted,(!paused || (activated && waitingForActivation)),!skipAuto(e,app:app),let bid=app.bundleIdentifier,let fallback=destination(bid),
              !app.isHidden,app.processIdentifier != getpid() else {return nil}
        if native {return adoptNative(e,app,bid,requested ?? fallback,activated)}
        let dest=requested ?? fallback
        guard let scene=spaces.first(where:{$0.id==dest}) else{return nil}
        let w=WindowRef(e,app:app,owner:dest,number:nextNumber)
        if let old=windows.first(where:{$0.matches(w)}) {return old}
        guard w.usable,w.minimized==false,let f=w.frame,f.width>=240,f.height>=140 else {return nil}
        var selectNew=false
        if dest != switchOrigin && !activated {
            let ax=AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax,0.16)
            let front=NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
            let focused=front && get(ax,"AXFocusedWindow").map{CFEqual($0,e)}==true
            selectNew=focused && followEnabled && !isEditing && deleting==nil && !previewing && switchOrigin==current
            if !selectNew && !w.hideForSwitch() {
                report("暂时无法收起新窗口，请用 Control ＋ 数字归类。",true)
                return nil
            }
        }
        windows.append(w);nextNumber+=1;saveSession()
        if let c=candidate,w.matches(c){candidate=w}
        report(w.name+" 已自动加入「"+scene.name+"」。")
        if selectNew {switchTo(dest,preferred:w)}
        return w
    }
    func returnToPrevious(){
        if let p=previous,spaces.contains(where:{$0.id==p}) { switchTo(p) }
        else {report("先切换一次空间，就能快速返回。")}
    }
    func persist() {
        saveSession()
        onStatus?()
    }
    func report(_ s:String,_ bad:Bool=false) {
        problem=bad;notice=s;objectWillChange.send();onStatus?()
    }
    func prune() {
        let count=windows.count
        var visited=Set<ObjectIdentifier>()
        for w in windows {
            if let group=w.group, visited.insert(ObjectIdentifier(group)).inserted, !group.stillHidden {group.clear()}
        }
        windows.removeAll{$0.expired}
        if count != windows.count {saveSession()}
        if candidate?.expired == true {candidate=nil}
    }
    func permission(reconnect:Bool=true)->Bool {
        let allowed=AXIsProcessTrusted()
        if trusted != allowed {trusted=allowed}
        guard allowed else {report("需在系统设置中允许「空间」使用辅助功能。",true);return false}
        if reconnect {loadSession()}
        if native && bindings.isEmpty {connectDesktops()}
        return true
    }
    func capture() {
        candidate=nil
        guard permission() else {return}
        prune()
        guard let app=NSWorkspace.shared.frontmostApplication,app.processIdentifier != getpid() else {return}
        let ax=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax,0.45)
        guard let w=get(ax,"AXFocusedWindow"),CFGetTypeID(w)==AXUIElementGetTypeID() else {return}
        let ref=WindowRef(w as! AXUIElement,app:app,owner:current,number:nextNumber)
        guard ref.usable,ref.minimized==false else {return}
        candidate=windows.first{$0.matches(ref)} ?? ref
    }
    func add(_ ref:WindowRef?) {
        guard permission() else {return}
        guard let ref=ref,ref.usable,ref.minimized==false else {
            report("请先点选一个可最小化的普通窗口。",true);return
        }
        if native {userLayoutChange();_=place(ref,in:current,follow:false);return}
        ignored.removeAll{$0.matches(ref)}
        if let old=windows.first(where:{$0.matches(ref)}) {
            old.owner=current;old.pinned=false;old.folded=false;old.saved=old.frame;candidate=old
        } else {
            ref.owner=current;windows.append(ref);nextNumber+=1;candidate=ref
        }
        saveSession()
        report("\(ref.name) 已加入「\(currentSpace.name)」。")
    }
    // Assign exactly one standard window and leave the current space selected.
    @discardableResult func fileWindow(_ ref:WindowRef?,slot:Int)->Bool {
        guard (1...9).contains(slot),spaces.indices.contains(slot-1),permission() else {return false}
        guard let ref=ref,ref.usable,ref.minimized==false else {
            report("请先选中一个普通窗口，再按 Control 和对应的数字。",true)
            return false
        }
        userLayoutChange()
        let dest=spaces[slot-1]
        let existing=windows.first{$0.matches(ref)}
        let target=existing ?? ref
        if native {return place(target,in:dest.id,follow:false)}
        if dest.id != current && !paused {
            guard target.hideForSwitch() else {
                report("无法收起该窗口，已保留原来的归属。",true)
                return false
            }
        } else {
            target.folded=false
            target.saved=target.frame
        }
        ignored.removeAll{$0.matches(target)}
        target.owner=dest.id
        target.pinned=false
        if existing==nil {
            windows.append(target)
            nextNumber=max(nextNumber+1,target.number+1)
        }
        candidate=target.folded ? nil:target
        saveSession()
        report(target.name+" 已归入「"+dest.name+"」。"+(paused ? "当前已展开全部窗口。":""))
        return true
    }
    @discardableResult func sendFocused(to slot:Int)->Bool {
        capture()
        guard let c=candidate,NSWorkspace.shared.frontmostApplication?.processIdentifier==c.app.processIdentifier else {
            report("请先选中要归类的普通窗口。",true)
            return false
        }
        let source=AXUIElementCreateApplication(c.app.processIdentifier)
        AXUIElementSetMessagingTimeout(source,0.3)
        guard let live=get(source,"AXFocusedWindow"),CFEqual(live,c.element) else {
            report("焦点已变化，请重新点选要归类的窗口。",true)
            return false
        }
        return fileWindow(c,slot:slot)
    }
    func beginEdit(_ id:UUID?=nil) {
        deleting=nil;editing=id;newSpace=id==nil;draft=spaces.first{$0.id==id}?.name ?? "";renameError=""
    }
    func beginName(_ w:WindowRef) {
        cancelEdit();naming=w.id;draft=w.nickname
    }
    func cancelEdit(){naming=nil;editing=nil;newSpace=false;deleting=nil;draft="";renameError=""}
    func saveName(){
        let name=draft.trimmingCharacters(in:.whitespacesAndNewlines)
        if let id=naming,let w=windows.first(where:{$0.id==id}) {
            if name.count>14 {renameError="别名最多 14 个字。";return}
            w.nickname=name;saveSession();cancelEdit();report("窗口名称已更新。");return
        }
        if name.isEmpty || name.count>14 {renameError="请输入 1 至 14 个字。";return}
        if spaces.contains(where:{$0.name==name && $0.id != editing}) {renameError="这个名字已经用过了。";return}
        if let id=editing,let i=spaces.firstIndex(where:{$0.id==id}) {spaces[i].name=name}
        else if newSpace {spaces.append(Space(name:name))}
        cancelEdit();persist();report("已保存「\(name)」。")
    }
    func delete(_ id:UUID){
        guard spaces.count>1,spaces.contains(where:{$0.id==id}) else {return}
        let removed=windows.filter{$0.owner==id && !$0.pinned}
        if removed.contains(where:{!$0.expired && !$0.reveal()}) {
            report("有窗口未能恢复，已保留空间。",true);deleting=nil;return
        }
        windows.removeAll{$0.owner==id && !$0.pinned}
        cancelSwitch();spaces.removeAll{$0.id==id}
        if previous==id {previous=nil}
        if fixedApps.values.contains(id) {
            fixedApps=fixedApps.filter{$0.value != id}
            writeRules()
        }
        let next=current==id ? spaces[0].id:current
        for w in windows where w.owner==id {w.owner=next}
        cancelEdit()
        if current==id {current=next;_ = recover()} else {report("已删除空间，原窗口已解除管理。")}
        persist()
    }
    func release(_ w:WindowRef){
        let grouped=w.group != nil
        guard w.expired || w.reveal() else {report("窗口未恢复，已保留归属。",true);return}
        if !w.expired {ignored.append(w)}
        windows.removeAll{$0.id==w.id};if candidate?.id==w.id {candidate=nil}
        saveSession()
        if grouped && !paused {switchTo(current)}
        report("已移出「\(w.name)」，原窗口保留。")
    }
    func move(_ w:WindowRef,to id:UUID?,pin:Bool=false) {
        guard let space=spaces.first(where:{$0.id==(id ?? current)}) else {return}
        guard !w.expired else {prune();return}
        userLayoutChange()
        if native {_=place(w,in:space.id,follow:false);return}
        let grouped=w.group != nil
        if grouped && !w.reveal() {report("该窗口暂时不能恢复。",true);return}
        if pin || space.id==current || paused {
            guard w.reveal() else {report("该窗口暂时不能恢复。",true);return}
        } else if !w.hideForSwitch() {report("该窗口暂时不能收起。",true);return}
        w.owner=space.id;w.pinned=pin
        saveSession()
        if grouped && !paused {switchTo(current)}
        report(pin ? "切换空间时将保留此窗口。":"已移至「\(space.name)」。")
    }
    private func cancelSwitch() {
        revision+=1;queued?.cancel();queued=nil;pendingID=nil;focusRequest=nil
    }
    func switchTo(_ id:UUID,preferred:WindowRef?=nil,activatedApp:NSRunningApplication?=nil) {
        guard spaces.contains(where:{$0.id==id}) else{return}
        if native {
            // Desktop selection only needs permission and a valid binding.
            // Reconnect individual windows on activation, outside the key path.
            if permission(reconnect:false) {go(id)}
            return
        }
        if !windows.isEmpty && !permission(){return}
        userLayoutChange()
        cancelSwitch()
        let stamp=revision
        let requested=preferred?.app ?? activatedApp
        let started=ProcessInfo.processInfo.systemUptime
        pendingID=id
        let job=DispatchWorkItem{ [weak self] in
            guard let self=self,self.revision==stamp,self.pendingID==id else{return}
            self.queued=nil;self.pendingID=nil
            if let w=preferred {
                guard self.followEnabled,!w.pinned,w.owner==id,!w.expired,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier==w.app.processIdentifier,
                      self.windows.contains(where:{$0.id==w.id}) else{return}
            }
            if let requested=requested {
                guard self.followEnabled,!requested.isTerminated,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier==requested.processIdentifier else{return}
                self.focusRequest=FocusRequest(app:requested,window:preferred,space:id,started:started)
            }
            self.performSwitch(id,stamp:stamp,preferred:preferred)
        }
        queued=job
        DispatchQueue.main.async(execute:job)
    }
    private func performSwitch(_ id:UUID,stamp:Int,preferred:WindowRef?){
        waitingForActivation=false
        if current != id {previous=current}
        current=id;paused=false;viewAll=false
        prune()
        let requested=focusRequest?.app.processIdentifier
        let ordinary=windows.filter{!$0.pinned}
        // Restore the selected app after its siblings in both restore paths.
        let refs=ordinary.filter{$0.app.processIdentifier != requested}+ordinary.filter{$0.app.processIdentifier==requested}
        focusRequest?.restored=Set(refs.filter{$0.owner==id && $0.folded}.map{$0.app.processIdentifier})
        var check=[WindowRef](),restoring=Set<UUID>()
        let buckets=Dictionary(grouping:windows,by:{$0.app.processIdentifier})
        for w in refs where w.owner==id && w.group != nil {
            if !w.reveal() {check.append(w);restoring.insert(w.id)}
        }
        let leaving=buckets.values.filter { group in
            group.allSatisfy{$0.owner != id && !$0.pinned && !$0.folded}
        }
        if fastGroups,!leaving.isEmpty,
           let cg=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] {
            for ws in leaving {AppFold.hide(ws,allCG:cg)}
        }
        for w in refs where w.owner != id && w.group==nil {
            if !w.hideForSwitch() || w.folded {check.append(w)}
        }
        let incoming=refs.filter{$0.owner==id && $0.folded}
        for w in incoming.filter({$0.id != preferred?.id}) + incoming.filter({$0.id == preferred?.id}) {
            restoring.insert(w.id)
            _=w.reveal();check.append(w)
        }
        if let request=focusRequest {
            keepForeground(request,stamp:stamp)
        }
        persist()
        report(selected.isEmpty ? "选中普通窗口，按 ⌃⌥⌘A 加入。":"已切换到「\(currentSpace.name)」。")
        settle(check,restoring:restoring,stamp:stamp,attempt:0)
    }
    // Restoring a sibling is asynchronous. Only correct a handoff caused
    // by that restore, and relinquish control on any later user input.
    private func keepForeground(_ request:FocusRequest,stamp:Int){
        let delays=[0.0,0.065,0.18,0.34,0.66,1.22]
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline:.now()+delay){[weak self,weak request] in
                guard let self=self,let request=request,self.focusRequest===request else{return}
                guard self.revision==stamp,self.followEnabled,!self.paused,!self.previewing,!self.isEditing,
                      self.current==request.space,request.correctIfNeeded(self.windows) else {
                    self.focusRequest=nil;return
                }
                if delay==delays.last {self.focusRequest=nil}
            }
        }
    }
    func restoringCompanion(_ pid:pid_t)->Bool{
        guard let r=focusRequest,!r.hasNewInput else{return false}
        return pid != r.app.processIdentifier && r.restored.contains(pid)
    }
    private func settle(_ refs:[WindowRef],restoring:Set<UUID>,stamp:Int,attempt:Int){
        guard !refs.isEmpty else{return}
        DispatchQueue.main.asyncAfter(deadline:.now()+[0.4,0.5,0.75][attempt]){[weak self] in
            guard let self=self,self.revision==stamp,!self.paused else{return}
            // Avoid synchronous accessibility reads while the user is choosing.
            if self.previewing {
                self.settle(refs,restoring:restoring,stamp:stamp,attempt:attempt)
                return
            }
            var retry=[WindowRef]()
            for w in refs where self.windows.contains(where:{$0.id==w.id}) && !w.pinned && !w.expired {
                if let fold=w.group {
                    if w.owner==self.current && !fold.show() {retry.append(w)}
                    continue
                }
                if restoring.contains(w.id) && w.owner==self.current {
                    guard let isMin=w.minimized else { retry.append(w);continue }
                    if isMin {
                        w.folded=true
                        if attempt<2 {_=w.reveal()}
                        retry.append(w)
                    } else {
                        w.folded=false
                        if !w.restoreFrame() {retry.append(w)}
                    }
                } else if w.owner != self.current {
                    if w.minimized==false {
                        if attempt<2 {_=w.hideForSwitch()}
                        retry.append(w)
                    } else if w.minimized==nil {retry.append(w)}
                }
            }
            if attempt<2 && !retry.isEmpty {
                self.settle(retry,restoring:restoring,stamp:stamp,attempt:attempt+1)
            } else if !retry.isEmpty {self.report("有 \(retry.count) 个窗口未到位，点空间重试或全部恢复。",true)}
            self.saveSession();self.objectWillChange.send()
        }
    }
    @discardableResult func recover()->Bool {
        if native {saveSession();return true}
        waitingForActivation=false;userLayoutChange();cancelSwitch();prune()
        var failed=0
        for w in windows where w.folded {if !w.reveal(){failed+=1}}
        paused=true;saveSession()
        report(failed>0 ? "仍有 \(failed) 个窗口未恢复，可从程序坞打开。":"已全部展开。点空间名称继续。",failed>0)
        return failed==0
    }
}

// A Command-Tab / Dock choice remains the target while the rest of the
// workspace expands. This records neither keystrokes nor window titles.
private final class FocusRequest {
    let app:NSRunningApplication
    let space:UUID
    let started:TimeInterval
    private var window:WindowRef?
    var restored=Set<pid_t>()
    init(app:NSRunningApplication,window:WindowRef?,space:UUID,started:TimeInterval) {
        self.app=app;self.window=window;self.space=space;self.started=started
    }
    var hasNewInput:Bool {
        let age=ProcessInfo.processInfo.systemUptime-started
        return age>1.8 || [CGEventType.leftMouseDown,.rightMouseDown,.otherMouseDown,.keyDown,.scrollWheel].contains{
            CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:$0) < age
        }
    }
    func correctIfNeeded(_ registered:[WindowRef])->Bool {
        guard !app.isTerminated,!hasNewInput else{return false}
        let pid=app.processIdentifier
        let front=NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard front==pid || front.map(restored.contains)==true || front==nil else{return false}
        let root=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.12)
        let peers=registered.filter{$0.owner==space && $0.app.processIdentifier==pid && !$0.pinned}
        if let chosen=window, !peers.contains(where:{$0.id==chosen.id}) {return false}
        let value=get(root,"AXFocusedWindow") ?? get(root,"AXMainWindow")
        let focused=value.flatMap{CFGetTypeID($0)==AXUIElementGetTypeID() ? ($0 as! AXUIElement):nil}
        if let f=focused, isDialogOrFullScreen(f) {return false}

        // Prefer the specific window selected by the user. If AX was empty
        // at activation, wait for its window to reappear after unhide.
        if window==nil,focused==nil,peers.count==1 {window=peers.first}
        var target=focused
        if let chosen=window {
            if let f=focused,CFEqual(f,chosen.element) {target=f}
            else {
                let all=get(root,"AXWindows") as? [AXUIElement] ?? []
                target=all.first{CFEqual(chosen.element,$0) || (chosen.identity != nil && windowNumber($0)==chosen.identity)}
                if let t=target,!CFEqual(t,chosen.element){chosen.reconnect(t)}
            }
        } else if focused==nil {
            let all=get(root,"AXWindows") as? [AXUIElement] ?? []
            let standard=all.filter{get($0,"AXSubrole") as? String=="AXStandardWindow"}
            if standard.count==1 {target=standard[0]}
        }
        guard !hasNewInput,NSWorkspace.shared.frontmostApplication?.processIdentifier==front else{return false}
        if app.isHidden { _=app.unhide() }
        if front != pid { _=app.activate() }
        guard let t=target else{return true}
        let needsFocus=front != pid || focused.map{!CFEqual(t,$0)} != false
        if needsFocus && isDialogOrFullScreen(t) {return false}
        if get(t,"AXMinimized") as? Bool == true {
            if let w=window,CFEqual(t,w.element),w.folded {_=w.reveal()}
            return true
        }
        // A key window can still be underneath a restored sibling.
        if !needsFocus && !covered(t,registered) {return true}
        guard !hasNewInput else{return false}
        if needsFocus {
            if canSet(t,"AXMain"){AXUIElementSetAttributeValue(t,"AXMain" as CFString,kCFBooleanTrue)}
            if canSet(t,"AXFocused"){AXUIElementSetAttributeValue(t,"AXFocused" as CFString,kCFBooleanTrue)}
        }
        AXUIElementPerformAction(t,kAXRaiseAction as CFString)
        return true
    }
    private func isDialogOrFullScreen(_ w:AXUIElement)->Bool {
        get(w,"AXModal") as? Bool == true || get(w,"AXFullScreen") as? Bool == true ||
        !((get(w,"AXSheets") as? [AXUIElement]) ?? []).isEmpty
    }
    private func covered(_ target:AXUIElement,_ registered:[WindowRef])->Bool {
        let siblings=Set(registered.filter{$0.owner==space && !$0.pinned && restored.contains($0.app.processIdentifier)}.compactMap{$0.identity})
        guard !siblings.isEmpty,let id=windowNumber(target),
              let above=CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow,.excludeDesktopElements],id) as? [[String:Any]] else{return false}
        return above.contains{ row in
            guard let n=row["kCGWindowNumber"] as? UInt32,let pid=row["kCGWindowOwnerPID"] as? Int32 else{return false}
            return siblings.contains(n) && restored.contains(pid)
        }
    }
}
