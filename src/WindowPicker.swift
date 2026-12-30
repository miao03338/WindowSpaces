import AppKit
import ScreenCaptureKit

// Only enumerate the selected process when the user expands it. Titles and
// thumbnails belong to this one invocation and never enter window tickets.
struct PickerWindow {
    let number:UInt32
    let title:String
    let desktop:String
    let minimized:Bool
    let frame:CGSize

    static let queue=DispatchQueue(label:"local.teacherdesk.windowList",qos:.userInitiated)
    private static let reader=Desktops()
    static func list(pid:pid_t,labels:[UInt64:String],aliases:[UInt32:String]) -> [Self] {
        let root=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.12)
        let windows=get(root,"AXWindows") as? [AXUIElement] ?? []
        var elements=[UInt32:AXUIElement]()
        var ordering=[UInt32]()
        for element in windows {
            AXUIElementSetMessagingTimeout(element,0.06)
            guard let number=windowNumber(element) else{continue}
            elements[number]=element;ordering.append(number)
        }
        let records=CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],0) as? [[String:Any]] ?? []
        var byID=[UInt32:[String:Any]]()
        var ids=[UInt32]()
        for row in records where row["kCGWindowOwnerPID"] as? Int32==pid && row["kCGWindowLayer"] as? Int==0 {
            guard let number=row["kCGWindowNumber"] as? UInt32 else{continue}
            ids.append(number);byID[number]=row
        }
        ids+=ordering.filter{byID[$0]==nil}
        let current=reader.map()?.active
        var here=[Self](),other=[Self](),folded=[Self]()
        for n in ids {
            let el=elements[n]
            let record=byID[n]
            let location=reader.locations(n)
            let bounds=record?["kCGWindowBounds"] as? [String:Double]
            var size=CGSize(width:bounds?["Width"] ?? 0,height:bounds?["Height"] ?? 0)
            let minimized=el.flatMap{get($0,"AXMinimized") as? Bool}==true
            if let element=el {
                // macOS can temporarily expose an ordinary minimized or
                // off-desktop window as AXDialog, even in an AppKit app.
                let role=get(element,"AXSubrole") as? String
                guard role=="AXStandardWindow" || (role=="AXDialog" && (minimized || aliases[n] != nil)),
                      get(element,"AXModal") as? Bool != true,
                      get(element,"AXFullScreen") as? Bool != true else{continue}
                if let value=get(element,"AXSize"),CFGetTypeID(value)==AXValueGetTypeID(){
                    AXValueGetValue(value as! AXValue,.cgSize,&size)
                }
            } else {
                // AX can omit windows on another desktop. Prefer an exact
                // ticket, otherwise require a named, nontransparent window.
                guard location.count==1,let id=location.first,labels[id] != nil,
                      id != current || record?["kCGWindowIsOnscreen"] as? Bool==true || NSRunningApplication(processIdentifier:pid)?.isHidden==true,
                      aliases[n] != nil || ((record?["kCGWindowAlpha"] as? Double ?? 0)>0 &&
                          !(record?["kCGWindowName"] as? String ?? "").isEmpty) else{continue}
            }
            guard size.width>=120,size.height>=70 else{continue}
            let text=el.flatMap{get($0,"AXTitle") as? String} ?? record?["kCGWindowName"] as? String ?? ""
            let name=[aliases[n] ?? "",text].map{$0.trimmingCharacters(in:.whitespacesAndNewlines)}.first{!$0.isEmpty}
            let desktop=location.first.flatMap{labels[$0]} ?? (location.count>1 ? "多个桌面":"其他桌面")
            let item=Self(number:n,title:name ?? "窗口 \(here.count+other.count+folded.count+1)",desktop:desktop,minimized:minimized,frame:size)
            if minimized {folded.append(item)}
            else if let id=current,location.contains(id) {here.append(item)}
            else {other.append(item)}
        }
        return here+other+folded
    }
}

private final class WindowCards:NSView {
    override var isFlipped:Bool {true}
    var entries=[PickerWindow]()
    var images=[UInt32:NSImage]()
    var appIcon:NSImage?
    var appName=""
    var hint=""
    var index=0
    var first=0
    var capacity=1
    var width:CGFloat=234
    var visibleRange:Range<Int>{first..<min(first+capacity,entries.count)}
    func line(_ value:String,_ rect:CGRect,_ font:NSFont,_ ink:NSColor,align:NSTextAlignment = .left) {
        let style=NSMutableParagraphStyle();style.alignment=align;style.lineBreakMode = .byTruncatingMiddle
        (value as NSString).draw(in:rect,withAttributes:[.font:font,.foregroundColor:ink,.paragraphStyle:style])
    }
    override func draw(_ dirtyRect:NSRect) {
        let dark=effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
        NSColor(white:dark ? 0.105:0.985,alpha:0.90).setFill()
        bounds.fill()
        let secondary=NSColor(white:dark ? 0.80:0.29,alpha:1)
        let accent=NSColor(srgbRed:dark ? 0.26:0.02,green:dark ? 0.83:0.46,blue:dark ? 0.79:0.49,alpha:1)
        line(appName,CGRect(x:20,y:14,width:bounds.width-135,height:23),.systemFont(ofSize:15,weight:.semibold),.labelColor)
        if !entries.isEmpty {
            line("\(index+1) / \(entries.count)",CGRect(x:bounds.width-110,y:15,width:90,height:20),.monospacedDigitSystemFont(ofSize:12,weight:.medium),secondary,align:.right)
        } else {
            line(hint,CGRect(x:16,y:103,width:bounds.width-32,height:38),.systemFont(ofSize:14),secondary,align:.center)
        }
        for i in visibleRange {
            let item=entries[i],selected=i==index
            let cell=CGRect(x:14+CGFloat(i-first)*(width+10),y:44,width:width,height:183)
            let path=NSBezierPath(roundedRect:cell,xRadius:13,yRadius:13)
            (selected ? accent.withAlphaComponent(0.14):NSColor.labelColor.withAlphaComponent(0.055)).setFill();path.fill()
            if selected {path.lineWidth=2.5;accent.setStroke();path.stroke()}
            let slot=CGRect(x:cell.minX+10,y:cell.minY+10,width:cell.width-20,height:116)
            NSColor.black.withAlphaComponent(dark ? 0.25:0.055).setFill()
            NSBezierPath(roundedRect:slot,xRadius:7,yRadius:7).fill()
            if let image=images[item.number] {
                let scale=min(slot.width/image.size.width,slot.height/image.size.height)
                let w=image.size.width*scale,h=image.size.height*scale
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect:slot,xRadius:7,yRadius:7).addClip()
                image.draw(in:CGRect(x:slot.midX-w/2,y:slot.midY-h/2,width:w,height:h),from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:nil)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                appIcon?.draw(in:CGRect(x:slot.midX-23,y:slot.midY-29,width:46,height:46),from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:nil)
                line("\(Int(item.frame.width)) × \(Int(item.frame.height))",CGRect(x:slot.minX,y:slot.midY+22,width:slot.width,height:17),.systemFont(ofSize:11),secondary,align:.center)
            }
            line(item.title,CGRect(x:cell.minX+12,y:cell.minY+133,width:cell.width-24,height:20),.systemFont(ofSize:13,weight:.semibold),.labelColor)
            line(item.desktop+(item.minimized ? " · 已最小化":""),CGRect(x:cell.minX+12,y:cell.minY+155,width:cell.width-24,height:19),.systemFont(ofSize:12,weight:.medium),selected ? accent:secondary)
        }
        line("← → 选窗口     ↑ 返回应用     松开 ⌘ 打开",CGRect(x:10,y:242,width:bounds.width-20,height:20),.systemFont(ofSize:12),secondary,align:.center)
    }
}

final class WindowPicker {
    private let cards=WindowCards()
    private var panel:NSPanel?
    private var loading=false
    private var pendingSteps=0
    private var serial=0
    private var target:NSRunningApplication?
    private var pendingRelease:((UInt32)->Void)?
    private var shared=[UInt32:SCWindow]()
    private var requested=Set<UInt32>()
    private var screen=CGRect.zero
    private var anchor=CGRect.zero
    var expanded:Bool {target != nil}
    var count:Int {cards.entries.count}
    var selected:UInt32? {cards.entries.indices.contains(cards.index) ? cards.entries[cards.index].number:nil}
    var previews:Int {cards.images.count}
    var panelNumber:Int? {panel?.windowNumber}

    func begin(_ app:NSRunningApplication,model:Model,under frame:CGRect) {
        cancel()
        let token=serial
        target=app;loading=true
        screen=(NSScreen.screens.first{$0.visibleFrame.contains(CGPoint(x:frame.midX,y:frame.midY))} ?? NSScreen.main)?.visibleFrame ?? frame
        anchor=frame
        cards.appName=app.localizedName ?? "窗口";cards.appIcon=app.icon
        cards.hint="正在读取窗口…"
        let pid=app.processIdentifier
        let allowPictures=(model.store.object(forKey:"window-pictures") as? Bool) ?? true
        let (labels,aliases)=model.pickerInfo(pid)
        DispatchQueue.main.asyncAfter(deadline:.now()+0.10){[weak self] in
            guard let self=self,self.serial==token,self.loading,self.pendingRelease==nil else{return}
            self.show()
        }
        PickerWindow.queue.async{[weak self] in
            let items=PickerWindow.list(pid:pid,labels:labels,aliases:aliases)
            DispatchQueue.main.async{[weak self] in
                guard let self=self,self.serial==token else{return}
                self.loading=false;self.cards.entries=items
                self.cards.hint="没有可选的普通窗口"
                self.advance(self.pendingSteps)
                if let commit=self.pendingRelease {
                    let id=self.selected;self.cancel()
                    if let id=id {commit(id)}
                    return
                }
                self.show()
                guard allowPictures,!items.isEmpty,CGPreflightScreenCaptureAccess() else{return}
                self.loadPreviews(pid,token)
            }
        }
    }
    private func show(){
        let capacity=min(max(1,cards.entries.count),max(1,Int((screen.width-60)/244)))
        let width=min(screen.width-24,max(358,CGFloat(capacity)*244+18))
        let height:CGFloat=268
        let y=anchor.minY-height-10
        let frame=CGRect(x:round(screen.midX-width/2),y:round(y>=screen.minY+6 ? y:screen.midY-height/2),width:width,height:height)
        cards.capacity=capacity;cards.width=(width-18)/CGFloat(capacity)-10
        if panel==nil {
            let p=NSPanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            p.isOpaque=false;p.backgroundColor = .clear;p.hidesOnDeactivate=false;p.hasShadow=true;p.animationBehavior = .none
            p.ignoresMouseEvents=true;p.level = .popUpMenu;p.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle,.transient]
            let box=NSVisualEffectView(frame:CGRect(origin:.zero,size:frame.size))
            box.material = .popover;box.state = .active;box.wantsLayer=true
            box.layer?.cornerRadius=19;box.layer?.masksToBounds=true
            cards.autoresizingMask=[.width,.height];box.addSubview(cards);p.contentView=box
            panel=p
        }
        panel?.setFrame(frame,display:false)
        cards.frame=CGRect(origin:.zero,size:frame.size)
        advance(0);panel?.orderFrontRegardless()
    }
    func advance(_ delta:Int){
        if loading {pendingSteps+=delta;return}
        let n=cards.entries.count
        if n>0 {
            cards.index=((cards.index+delta)%n+n)%n
            cards.first=min(max(0,cards.index-cards.capacity/2),max(0,n-cards.capacity))
        }
        cards.needsDisplay=true
        if !shared.isEmpty {requestVisible(serial)}
    }
    private func loadPreviews(_ pid:pid_t,_ token:Int){
        SCShareableContent.getExcludingDesktopWindows(true,onScreenWindowsOnly:false){[weak self] content,_ in
            DispatchQueue.main.async{[weak self] in
                guard let self=self,self.serial==token,let content=content else{return}
                let ids=Set(self.cards.entries.map{$0.number})
                for w in content.windows where w.owningApplication?.processID==pid && ids.contains(w.windowID) {
                    self.shared[w.windowID]=w
                }
                self.requestVisible(token)
            }
        }
    }
    private func requestVisible(_ token:Int){
        for i in cards.visibleRange {
            let id=cards.entries[i].number
            guard let w=shared[id],requested.insert(id).inserted,w.frame.width>0,w.frame.height>0 else{continue}
            let scale=min(540/w.frame.width,300/w.frame.height)
            let config=SCStreamConfiguration()
            config.showsCursor=false;config.width=max(2,Int(w.frame.width*scale));config.height=max(2,Int(w.frame.height*scale))
            SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:w),configuration:config){[weak self] cg,_ in
                DispatchQueue.main.async{[weak self] in
                    guard let self=self,self.serial==token,let cg=cg else{return}
                    self.cards.images[id]=NSImage(cgImage:cg,size:NSSize(width:cg.width,height:cg.height))
                    self.cards.needsDisplay=true
                }
            }
        }
    }
    func release(_ commit:@escaping(UInt32)->Void){
        panel?.orderOut(nil)
        if loading {
            pendingRelease=commit
            let token=serial
            DispatchQueue.main.asyncAfter(deadline:.now()+0.5){[weak self] in
                if let self=self,self.serial==token {self.cancel()}
            }
        } else {
            let id=selected;cancel()
            if let id=id {commit(id)}
        }
    }
    func cancel(){
        serial+=1;target=nil;pendingSteps=0;pendingRelease=nil;loading=false
        cards.entries=[];cards.images=[:];cards.appIcon=nil;cards.appName="";cards.index=0;cards.first=0
        shared=[:];requested=[];panel?.orderOut(nil)
    }
}
