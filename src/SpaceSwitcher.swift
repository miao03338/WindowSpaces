import AppKit

private struct TileData: Equatable {
    let name:String
    let number:Int
    let count:Int
}

// No focus transfer, implicit transition, or SwiftUI re-layout on each tap.
// Render just the old and new tile when the visible range is unchanged.
private final class SwitchStrip:NSView {
    static let stride:CGFloat=128
    private var cards=[TileData]()
    private var hot = -1
    private var total=0
    override var isFlipped:Bool {true}
    override var isOpaque:Bool {false}
    private let titleFont=NSFont.systemFont(ofSize:13,weight:.medium)
    private let nameFont=NSFont.systemFont(ofSize:15,weight:.semibold)
    private let numberFont=NSFont.monospacedDigitSystemFont(ofSize:19,weight:.semibold)
    private let captionFont=NSFont.systemFont(ofSize:12)
    private let activeFill=NSColor(srgbRed:0.025,green:0.435,blue:0.47,alpha:1)
    private func slot(_ index:Int)->NSRect {
        NSRect(x:16+CGFloat(index)*Self.stride,y:44,width:120,height:104)
    }
    func set(_ cards:[TileData],index:Int,total:Int) {
        if self.cards != cards || self.total != total {
            self.cards=cards;self.total=total;hot=index
            needsDisplay=true
        } else { select(index) }
    }
    func select(_ index:Int){
        guard index != hot else{return}
        if hot>=0 {setNeedsDisplay(slot(hot).insetBy(dx:-1,dy:-1))}
        hot=index
        setNeedsDisplay(slot(index).insetBy(dx:-1,dy:-1))
    }
    private func text(_ value:String,_ rect:NSRect,_ font:NSFont,_ color:NSColor,_ align:NSTextAlignment = .center) {
        let style=NSMutableParagraphStyle()
        style.alignment=align;style.lineBreakMode = .byTruncatingTail
        (value as NSString).draw(in:rect,withAttributes:[.font:font,.foregroundColor:color,.paragraphStyle:style])
    }
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();needsDisplay=true}
    override func draw(_ dirtyRect:NSRect){
        let dark=effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
        let outline=NSBezierPath(roundedRect:bounds.insetBy(dx:0.5,dy:0.5),xRadius:22,yRadius:22)
        NSColor(white:dark ? 0.135:0.985,alpha:1).setFill();outline.fill()
        NSColor.labelColor.withAlphaComponent(0.14).setStroke();outline.stroke()
        if dirtyRect.minY<44 {
            text("切换空间",NSRect(x:20,y:14,width:98,height:23),titleFont,.labelColor,.left)
            text("松开 ⌘ 切换",NSRect(x:bounds.width-155,y:15,width:135,height:20),captionFont,.secondaryLabelColor,.right)
        }
        for (i,card) in cards.enumerated(){
            let r=slot(i)
            if !needsToDraw(r){continue}
            let selected=i==hot
            let ink=selected ? NSColor.white:NSColor.labelColor
            (selected ? activeFill:NSColor(white:dark ? 0.215:0.932,alpha:1)).setFill()
            NSBezierPath(roundedRect:r,xRadius:15,yRadius:15).fill()
            let n=NSRect(x:r.midX-17,y:r.minY+11,width:34,height:32)
            ink.withAlphaComponent(selected ? 0.18:0.07).setFill()
            NSBezierPath(roundedRect:n,xRadius:10,yRadius:10).fill()
            text(String(card.number),n.offsetBy(dx:0,dy:3),numberFont,ink)
            text(card.name,NSRect(x:r.minX+4,y:r.minY+49,width:r.width-8,height:23),nameFont,ink)
            text(card.count==0 ? "空闲":"\(card.count) 个窗口",NSRect(x:r.minX+4,y:r.minY+75,width:r.width-8,height:20),captionFont,selected ? NSColor.white.withAlphaComponent(0.88):NSColor.secondaryLabelColor)
        }
        if total>cards.count {
            text("共 \(total) 个空间 · 点按 ⇪ 继续",NSRect(x:15,y:158,width:bounds.width-30,height:22),captionFont,.secondaryLabelColor)
        }
    }
}
final class SpaceSwitcher {
    private let model:Model
    private var order=SwitchOrder()
    private var panel:NSPanel?
    private let strip=SwitchStrip(frame:.zero)
    private var expiry:Timer?
    private var screenFrame=NSRect.zero
    private var firstIndex = -1
    private var steps=0
    private var limit=1
    var highlighted:UUID? {order.selected}
    var showing:Bool {panel?.isVisible==true}
    private var hot=Optional<SpaceShortcut>.none
    var ready:Bool {hot?.running==true}
    var beforeShow:(()->Void)?
    init(_ model:Model){self.model=model}
    func start()->Bool {
        if ready{return true}
        preparePanel()
        let tap=SpaceShortcut{[weak self] signal in self?.handle(signal)}
        tap.onMode={ [weak self] ready in self?.model.capsDirect=ready }
        hot=tap
        return tap.start()
    }
    func stop(){
        model.capsDirect=false;hot?.stop();hot=nil;handle(.cancel)
    }
    func handle(_ signal:SwitchSignal){
        switch signal {
        case .advance(let reverse):
            guard model.trusted,!model.isEditing,model.deleting==nil,model.spaces.count>1 else {
                handle(.cancel);return
            }
            let first=order.ids.isEmpty
            if first {
                steps=0
                model.previewing=true
                beforeShow?()
                preparePanel()
                screenFrame=(NSScreen.screens.first(where:{$0.frame.contains(NSEvent.mouseLocation)}) ?? NSScreen.main)?.visibleFrame ?? .zero
                limit=max(1,min(6,Int((screenFrame.width-60)/SwitchStrip.stride)))
                firstIndex = -1
                // Only a watchdog for a missed Command release, never a repeat timer.
                let timer=Timer(timeInterval:12,repeats:true){[weak self] timer in
                    guard let self=self,self.showing else {timer.invalidate();return}
                    if !CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand){self.handle(.cancel)}
                }
                RunLoop.main.add(timer,forMode:.common);expiry=timer
            }
            steps+=1
            order.step(spaces:model.spaces,current:model.switchOrigin,reverse:reverse)
            show(first:first)
        case .commit,.cancel:
            model.previewing=false
            expiry?.invalidate();expiry=nil
            guard let id=order.finish() else{return}
            panel?.orderOut(nil)
            if signal == .commit {model.lastSteps=steps}
            if signal == .commit,model.trusted,id != model.switchOrigin || model.paused || model.outside {
                model.switchTo(id)
            }
        }
    }
    private func preparePanel(){
        guard panel==nil else{return}
        let p=NSPanel(contentRect:NSRect(x:0,y:0,width:408,height:164),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        p.isReleasedWhenClosed=false;p.level = .popUpMenu
        p.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle,.transient]
        p.ignoresMouseEvents=true;p.hidesOnDeactivate=false
        p.backgroundColor = .clear;p.isOpaque=false;p.hasShadow=true;p.animationBehavior = .none
        strip.autoresizingMask=[.width,.height];strip.wantsLayer=true
        p.contentView=strip
        panel=p
    }
    private func show(first:Bool){
        guard let p=panel,order.selected != nil else{return}
        let count=order.ids.count
        let start=max(0,min(count-limit,order.index-limit/2))
        if firstIndex != start {
            firstIndex=start
            let end=min(start+limit,count)
            let items=(start..<end).map{i -> TileData in
                let space=model.spaces[i]
                return TileData(name:space.name,number:i+1,count:model.count(in:space.id))
            }
            let w=24+SwitchStrip.stride*CGFloat(items.count)
            let h:CGFloat=count>limit ? 188:164
            let frame=NSRect(x:round(screenFrame.midX-w/2),y:round(screenFrame.midY-h/2),width:w,height:h)
            if p.frame != frame {p.setFrame(frame,display:false)}
            strip.set(items,index:order.index-start,total:count)
        }else{
            strip.select(order.index-start)
        }
        if first {p.orderFrontRegardless()}
        strip.displayIfNeeded()
    }
}
