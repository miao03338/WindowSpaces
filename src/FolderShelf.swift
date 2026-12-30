import AppKit
import SwiftUI

// Only references and positions are persisted. The Finder desktop is untouched.
struct FolderLink:Codable, Identifiable {
    var id=UUID()
    var url:URL
    var positions=[String:CGPoint]()
    var title:String {url.lastPathComponent}
    func belongs(to space:UUID)->Bool {positions[space.uuidString] != nil}
}

final class FolderShelf:ObservableObject {
    static let key="desktop-folder-links-v1"
    static let size=CGSize(width:118,height:100)
    private struct Layout:Codable {
        var enabled=true
        var links=[FolderLink]()
    }
    @Published private var layout=Layout()
    @Published var message=""
    private let store:UserDefaults
    private var panels=[UUID:NSPanel]()
    private(set) var current:UUID?
    private var observer:NSObjectProtocol?
    private var area=CGRect.zero
    private var canSave=true
    var spaces:[Space]
    var enabled:Bool {layout.enabled}
    var links:[FolderLink] {layout.links}
    var visible:[FolderLink] {current.map(entries) ?? []}
    init(_ store:UserDefaults,spaces:[Space]){
        self.store=store;self.spaces=spaces
        if let data=store.data(forKey:Self.key) {
            do {layout=try JSONDecoder().decode(Layout.self,from:data)}
            catch {canSave=false;message="入口配置暂时无法读取，已保留原记录。"}
        }
        widgetRects=Self.widgets()
        observer=NotificationCenter.default.addObserver(forName:NSApplication.didChangeScreenParametersNotification,object:nil,queue:.main){[weak self] _ in
            self?.draw();self?.refreshObstacles()
        }
    }
    deinit {if let observer=observer{NotificationCenter.default.removeObserver(observer)}}
    func entries(_ space:UUID)->[FolderLink] {links.filter{$0.belongs(to:space)}}
    func display(_ id:UUID?,spaces:[Space]) {
        self.spaces=spaces
        guard id != current else{return}
        current=id;draggingID=nil
        draw();refreshObstacles()
    }
    private func save(){
        guard canSave else{return}
        do {store.set(try JSONEncoder().encode(layout),forKey:Self.key)}
        catch {message="这次布局未保存。"}
        draw()
    }
    func toggle(_ on:Bool){layout.enabled=on;save();refreshObstacles()}
    static func valid(_ url:URL)->Bool {
        guard url.isFileURL,let info=try? url.resolvingSymlinksInPath().resourceValues(forKeys:[.isDirectoryKey,.isPackageKey]) else{return false}
        return info.isDirectory==true && info.isPackage != true
    }
    private var bounds:CGRect {(NSScreen.screens.first?.visibleFrame ?? CGRect(x:0,y:0,width:1024,height:720)).insetBy(dx:8,dy:8)}
    private func constrain(_ p:CGPoint)->CGPoint{
        CGPoint(x:round(max(0,min(p.x,area.width-Self.size.width))),y:round(max(0,min(p.y,area.height-Self.size.height))))
    }
    // Desktop items use Quartz coordinates (origin at the top left).
    // Query geometry only. No names, widget content or screen captures.
    private static func widgets()->[CGRect] {
        let pids=Set(NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.notificationcenterui").map{$0.processIdentifier})
        let iconLevel=Int(CGWindowLevelForKey(.desktopIconWindow))
        let list=CGWindowListCopyWindowInfo(.optionOnScreenOnly,0) as? [[String:Any]] ?? []
        return list.compactMap { row in
            guard let pid=row["kCGWindowOwnerPID"] as? Int32,pids.contains(pid),
                  let level=row["kCGWindowLayer"] as? Int,level>iconLevel,level<0,
                  let b=row["kCGWindowBounds"] as? [String:Double],
                  let x=b["X"],let y=b["Y"],let w=b["Width"],let h=b["Height"],w>0,h>0 else{return nil}
            return CGRect(x:x,y:y,width:w,height:h).insetBy(dx:-12,dy:-12)
        }
    }
    private static func finderIcons()->[CGRect]? {
        guard AXIsProcessTrusted(),let finder=NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.finder").first else{return nil}
        func children(_ e:AXUIElement)->[AXUIElement] {
            AXUIElementSetMessagingTimeout(e,0.08)
            return get(e,"AXChildren") as? [AXUIElement] ?? []
        }
        let root=AXUIElementCreateApplication(finder.processIdentifier)
        guard let desktop=children(root).first(where:{get($0,"AXRole") as? String=="AXScrollArea"}),
              let group=children(desktop).first(where:{get($0,"AXRole") as? String=="AXGroup"}) else{return nil}
        return children(group).compactMap{element in
            AXUIElementSetMessagingTimeout(element,0.08)
            guard get(element,"AXRole") as? String=="AXImage",
                  let position=get(element,"AXPosition"),let dimensions=get(element,"AXSize"),
                  CFGetTypeID(position)==AXValueGetTypeID(),CFGetTypeID(dimensions)==AXValueGetTypeID() else{return nil}
            var p=CGPoint.zero,s=CGSize.zero
            guard AXValueGetValue(position as! AXValue,.cgPoint,&p),AXValueGetValue(dimensions as! AXValue,.cgSize,&s) else{return nil}
            return CGRect(x:p.x-24,y:p.y-7,width:s.width+48,height:s.height+43)
        }
    }
    private var widgetRects=[CGRect]()
    private var iconRects=[CGRect]()
    private var checking=false
    private var draggingID:UUID?
    private func refreshObstacles(){
        guard !checking,enabled,current != nil else{return}
        checking=true
        DispatchQueue.global(qos:.utility).async {
            let icons=FolderShelf.finderIcons()
            let widgets=FolderShelf.widgets()
            DispatchQueue.main.async { [weak self] in
                guard let self=self else{return}
                self.checking=false
                let files=icons ?? self.iconRects
                if self.widgetRects != widgets || self.iconRects != files {
                    self.widgetRects=widgets;self.iconRects=files
                    if self.draggingID==nil {self.draw()}
                }
            }
        }
    }
    private var obstacles:[CGRect] {
        guard let screen=NSScreen.screens.first else{return []}
        let top=screen.frame.maxY-area.maxY
        return (widgetRects+iconRects).map{$0.offsetBy(dx:-area.minX,dy:-top)}
    }
    // Use the first free vertical interval in each column. If there is no
    // room, keep the entry in the menu instead of piling it on top of another.
    private func vacant(_ used:[CGRect])->CGPoint? {
        let occupied=obstacles+used
        let size=Self.size
        var x:CGFloat=0
        while x+size.width<=area.width {
            var y:CGFloat=0
            while y+size.height<=area.height {
                let frame=CGRect(x:x,y:y,width:size.width,height:size.height)
                guard let hit=occupied.first(where:{$0.intersects(frame)}) else{return frame.origin}
                y=max(y+1,ceil(hit.maxY))
            }
            x+=size.width+6
        }
        return nil
    }
    private func reserved(_ point:CGPoint)->CGRect {
        CGRect(origin:point,size:Self.size).insetBy(dx:-6,dy:-12)
    }
    private func arranged(_ space:UUID)->[UUID:CGPoint] {
        let items=entries(space),blocked=obstacles
        var used=[CGRect](),result=[UUID:CGPoint]()
        // Reserve user's unobstructed positions before assigning replacements.
        for link in items {
            guard let raw=link.positions[space.uuidString] else{continue}
            let p=constrain(raw),rect=CGRect(origin:p,size:Self.size)
            guard !(blocked+used).contains(where:{$0.intersects(rect)}) else{continue}
            used.append(reserved(p));result[link.id]=p
        }
        for link in items where result[link.id]==nil {
            guard let point=vacant(used) else{break}
            result[link.id]=point;used.append(reserved(point))
        }
        return result
    }
    private func next(_ space:UUID)->CGPoint?{
        area=bounds
        return vacant(arranged(space).values.map(reserved))
    }
    func add(_ urls:[URL],to space:UUID){
        guard canSave,spaces.contains(where:{$0.id==space}) else{return}
        widgetRects=Self.widgets()
        var count=0
        for input in urls where Self.valid(input) {
            let url=input.standardizedFileURL
            var link=links.first{$0.url.path==url.path} ?? FolderLink(url:url)
            if link.belongs(to:space) {continue}
            guard let p=next(space) else{message="桌面空位不足。";save();return}
            link.positions[space.uuidString]=p
            if let i=links.firstIndex(where:{$0.id==link.id}) {layout.links[i]=link}
            else {layout.links.append(link)}
            count+=1
        }
        message=count==0 ? "请选择尚未添加的普通文件夹。":"已添加 \(count) 个入口。"
        save()
    }
    func choose(_ space:UUID) {
        let picker=NSOpenPanel()
        picker.canChooseDirectories=true;picker.canChooseFiles=false;picker.allowsMultipleSelection=true
        picker.prompt="添加入口";picker.message="选择要放在「"+(spaces.first{$0.id==space}?.name ?? "当前空间")+"」的文件夹"
        NSApp.activate(ignoringOtherApps:true)
        picker.begin{[weak self] response in
            if response == .OK {self?.add(picker.urls,to:space)}
        }
    }
    func share(_ link:FolderLink,from space:UUID,all:Bool){
        guard let i=links.firstIndex(where:{$0.id==link.id}),let pos=links[i].positions[space.uuidString] else{return}
        widgetRects=Self.widgets()
        var locations=[space.uuidString:pos]
        if all {
            for s in spaces where s.id != space {
                guard let p=links[i].positions[s.id.uuidString] ?? next(s.id) else{message="桌面空位不足。";return}
                locations[s.id.uuidString]=p
            }
        }
        layout.links[i].positions=locations
        message=all ? "已在所有空间显示。":"已改为仅在这个空间显示。"
        save()
    }
    func remove(_ id:UUID,from space:UUID){
        guard let i=links.firstIndex(where:{$0.id==id}) else{return}
        layout.links[i].positions.removeValue(forKey:space.uuidString)
        if links[i].positions.isEmpty {layout.links.remove(at:i)}
        message="已移除入口，原文件夹保留。";save()
    }
    func reset(_ space:UUID) {
        area=bounds;widgetRects=Self.widgets();refreshObstacles()
        var used=[CGRect]()
        for i in layout.links.indices where links[i].belongs(to:space) {
            guard let p=vacant(used) else{message="部分入口仅在菜单中显示。";save();return}
            layout.links[i].positions[space.uuidString]=p
            used.append(reserved(p))
        }
        message="已沿左侧排列。";save()
    }
    func open(_ link:FolderLink){
        guard Self.valid(link.url),NSWorkspace.shared.open(link.url) else{
            let alert=NSAlert()
            alert.messageText="无法打开「"+link.title+"」"
            alert.informativeText="请检查文件夹是否已移动或改名。可移除旧入口后重新添加。"
            alert.addButton(withTitle:"知道了")
            NSApp.activate(ignoringOtherApps:true)
            alert.runModal()
            return
        }
    }
    private func frame(_ point:CGPoint)->CGRect{
        let p=constrain(point)
        return CGRect(x:area.minX+p.x,y:area.maxY-Self.size.height-p.y,width:Self.size.width,height:Self.size.height)
    }
    func move(_ id:UUID,space:UUID,origin:CGPoint,commit:Bool){
        guard current==space,let i=links.firstIndex(where:{$0.id==id}),let panel=panels[id] else{return}
        let pos=constrain(CGPoint(x:origin.x-area.minX,y:area.maxY-Self.size.height-origin.y))
        panel.setFrameOrigin(frame(pos).origin)
        draggingID=commit ? nil:id
        if commit {
            widgetRects=Self.widgets();refreshObstacles()
            if obstacles.contains(where:{$0.intersects(CGRect(origin:pos,size:Self.size))}) {draw();return}
            if panels.contains(where:{$0.key != id && $0.value.frame.insetBy(dx:-6,dy:-12).intersects(panel.frame)}) {
                draw();return
            }
            layout.links[i].positions[space.uuidString]=pos
            save()
        }
    }
    private func draw(){
        area=bounds
        let items=enabled ? visible:[]
        let placement=enabled ? current.map(arranged) ?? [:]:[:]
        let wanted=Set(placement.keys)
        for key in Array(panels.keys) where !wanted.contains(key) {
            panels.removeValue(forKey:key)?.orderOut(nil)
        }
        guard let space=current else{return}
        for link in items {
            guard let point=placement[link.id] else{continue}
            let rect=frame(point)
            let panel:NSPanel
            if let old=panels[link.id] {panel=old}
            else {
                panel=NSPanel(contentRect:rect,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                panel.isReleasedWhenClosed=false;panel.isOpaque=false;panel.hasShadow=false
                panel.backgroundColor = .clear;panel.hidesOnDeactivate=false;panel.animationBehavior = .none
                panel.level=NSWindow.Level(rawValue:Int(CGWindowLevelForKey(.desktopIconWindow))+1)
                panel.collectionBehavior=[.canJoinAllSpaces,.stationary,.ignoresCycle]
                panel.isMovable=false
                panel.contentView=FolderTile(link,self,space)
                panels[link.id]=panel
            }
            if let tile=panel.contentView as? FolderTile {tile.update(link,space)}
            panel.setFrame(rect,display:true)
            if !panel.isVisible {panel.orderFrontRegardless()}
        }
    }
}

final class FolderTile:NSView {
    private weak var shelf:FolderShelf?
    private(set) var link:FolderLink
    private var owner:UUID
    private var icon:NSImage
    private var down:CGPoint?
    private var original=CGPoint.zero
    private var dragging=false
    private var hover=false {didSet{needsDisplay=true}}
    init(_ link:FolderLink,_ shelf:FolderShelf,_ owner:UUID){
        self.link=link;self.shelf=shelf;self.owner=owner
        icon=NSWorkspace.shared.icon(forFile:link.url.path)
        super.init(frame:NSRect(origin:.zero,size:FolderShelf.size))
        setAccessibilityElement(true);setAccessibilityRole(.button);setAccessibilityLabel(link.title)
        toolTip=link.url.path
    }
    required init?(coder:NSCoder){nil}
    func update(_ link:FolderLink,_ owner:UUID){
        if self.owner != owner {down=nil;dragging=false;hover=false}
        self.link=link;self.owner=owner;needsDisplay=true
    }
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
    override func accessibilityPerformPress()->Bool {shelf?.open(link);return true}
    override func updateTrackingAreas(){
        super.updateTrackingAreas()
        for item in trackingAreas {removeTrackingArea(item)}
        addTrackingArea(NSTrackingArea(rect:bounds,options:[.activeAlways,.mouseEnteredAndExited,.inVisibleRect],owner:self,userInfo:nil))
    }
    override func mouseEntered(with e:NSEvent){hover=true}
    override func mouseExited(with e:NSEvent){hover=false}
    override func mouseDown(with e:NSEvent){
        if e.modifierFlags.contains(.control) {rightMouseDown(with:e);return}
        down=window?.convertPoint(toScreen:e.locationInWindow);original=window?.frame.origin ?? .zero;dragging=false;needsDisplay=true
    }
    override func mouseDragged(with e:NSEvent){
        guard let down=down else{return}
        guard let now=window?.convertPoint(toScreen:e.locationInWindow) else{return}
        let dx=now.x-down.x,dy=now.y-down.y
        guard dragging || hypot(dx,dy)>3 else{return}
        dragging=true
        shelf?.move(link.id,space:owner,origin:CGPoint(x:original.x+dx,y:original.y+dy),commit:false)
    }
    override func mouseUp(with e:NSEvent){
        guard down != nil else{return}
        down=nil;needsDisplay=true
        if dragging {
            dragging=false
            if let p=window?.frame.origin {shelf?.move(link.id,space:owner,origin:p,commit:true)}
        }else if e.clickCount==2 {shelf?.open(link)}
    }
    override func menu(for event:NSEvent)->NSMenu?{
        guard let shelf=shelf else{return nil}
        let menu=NSMenu()
        func add(_ title:String,_ action:Selector){
            let item=NSMenuItem(title:title,action:action,keyEquivalent:"");item.target=self;menu.addItem(item)
        }
        add("打开「"+link.title+"」",#selector(openFolder))
        if link.positions.count<shelf.spaces.count {add("在所有空间显示",#selector(showEverywhere))}
        if link.positions.count>1 {add("仅在本空间显示",#selector(onlyHere))}
        menu.addItem(.separator())
        add("添加文件夹…",#selector(choose))
        add("在左侧重新排列",#selector(tidy))
        add("移除本空间的入口",#selector(removeLink))
        return menu
    }
    @objc func openFolder(){shelf?.open(link)}
    @objc func showEverywhere(){shelf?.share(link,from:owner,all:true)}
    @objc func onlyHere(){shelf?.share(link,from:owner,all:false)}
    @objc func choose(){shelf?.choose(owner)}
    @objc func tidy(){shelf?.reset(owner)}
    @objc func removeLink(){shelf?.remove(link.id,from:owner)}
    override func draw(_ dirtyRect:NSRect){
        if hover || down != nil {
            NSColor.white.withAlphaComponent(down != nil ? 0.24:0.13).setFill()
            NSBezierPath(roundedRect:bounds.insetBy(dx:3,dy:1),xRadius:12,yRadius:12).fill()
        }
        icon.draw(in:NSRect(x:27,y:30,width:64,height:64))
        let badge=NSRect(x:27,y:32,width:18,height:18)
        NSColor.white.setFill();NSBezierPath(ovalIn:badge).fill()
        let symbol=NSImage(systemSymbolName:link.positions.count>1 ? "globe":"arrow.up.right",accessibilityDescription:nil)?
            .withSymbolConfiguration(.init(pointSize:11,weight:.bold))?.withSymbolConfiguration(.init(paletteColors:[NSColor(calibratedRed:0.04,green:0.34,blue:0.39,alpha:1)]))
        symbol?.draw(in:badge.insetBy(dx:3,dy:3))
        let style=NSMutableParagraphStyle();style.alignment = .center;style.lineBreakMode = .byTruncatingMiddle
        let attr:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:13,weight:.semibold),.foregroundColor:NSColor.white,.paragraphStyle:style]
        let text=link.title as NSString
        let w=min(bounds.width-6,ceil(text.size(withAttributes:attr).width)+14)
        let label=CGRect(x:floor((bounds.width-w)/2),y:6,width:w,height:21)
        NSColor.black.withAlphaComponent(0.48).setFill()
        NSBezierPath(roundedRect:label,xRadius:6,yRadius:6).fill()
        text.draw(in:label.insetBy(dx:5,dy:2),withAttributes:attr)
    }
}

struct FolderSettings:View {
    @ObservedObject var shelf:FolderShelf
    @ObservedObject var model:Model
    var dismiss:()->Void
    var done:()->Void
    @State private var chosen:UUID?
    var body:some View {
        let space=chosen ?? model.current
        let entries=shelf.entries(space)
        VStack(alignment:.leading,spacing:12){
            Toggle("桌面文件夹入口",isOn:Binding(get:{shelf.enabled},set:{shelf.toggle($0)}))
                .font(.headline).toggleStyle(.switch)
            Text("双击打开，拖动换位置。各个桌面分别记住布局，原文件夹和访达图标会保留。")
                .font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Picker("空间",selection:Binding(get:{space},set:{chosen=$0;shelf.message=""})){
                ForEach(model.spaces){s in Text(s.name).tag(s.id)}
            }.labelsHidden().pickerStyle(.segmented)
            ScrollView {
                if entries.isEmpty {
                    VStack(spacing:8){
                        Image(systemName:"folder.badge.plus").font(.title2)
                        Text("在这里添加这个空间的常用文件夹。").font(.caption)
                    }.foregroundStyle(.secondary).frame(maxWidth:.infinity).padding(.top,50)
                }
                VStack(spacing:3) {
                    ForEach(entries){item in
                        HStack(spacing:8){
                            Image(nsImage:NSWorkspace.shared.icon(forFile:item.url.path)).resizable().frame(width:26,height:26)
                            Button(item.title){dismiss();shelf.open(item)}.buttonStyle(.plain).lineLimit(1).truncationMode(.middle).help(item.url.path)
                            Spacer()
                            if item.positions.count>1 {Image(systemName:"globe").foregroundStyle(.secondary).help("多个空间共用")}
                            Menu {
                                Button("打开文件夹"){dismiss();shelf.open(item)}
                                if item.positions.count<model.spaces.count {Button("在所有空间显示"){shelf.share(item,from:space,all:true)}}
                                if item.positions.count>1 {Button("仅在本空间显示"){shelf.share(item,from:space,all:false)}}
                                Divider()
                                Button("移除本空间的入口"){shelf.remove(item.id,from:space)}
                            } label:{Image(systemName:"ellipsis.circle")}
                              .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width:26)
                              .accessibilityLabel(item.title+" 的操作")
                        }.padding(.horizontal,7).frame(height:37)
                    }
                }
            }.frame(height:174).background(Color.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:10))
            HStack {
                Button {dismiss();shelf.choose(space)} label:{Label("添加文件夹…",systemImage:"plus")}
                Spacer()
                Button("在左侧重新排列"){shelf.reset(space)}.disabled(entries.isEmpty).buttonStyle(.link)
            }
            HStack {
                Text(shelf.enabled ? (shelf.message.isEmpty ? "本空间共 \(entries.count) 个入口":shelf.message):"已隐藏，布局仍保留。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成",action:done).buttonStyle(.borderedProminent)
            }
        }
    }
}
