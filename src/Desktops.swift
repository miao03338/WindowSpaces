import AppKit
import Carbon

// Desktop UUIDs survive reordering. IDs are resolved again on each operation.
// A missing display, full-screen Space or a multi-Space window is never a move target.
struct DesktopMap {
    let display:String
    let ordinary:[(key:String,id:UInt64)]
    let active:UInt64
    let order:[UInt64]
    var keys:[String]{ordinary.map{$0.key}}
    func id(_ key:String)->UInt64? {ordinary.first{$0.key==key}?.id}
}
final class Desktops {
    static let system=Desktops()
    private let handle=dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",RTLD_NOW)
    private func function<T>(_ name:String,_ kind:T.Type)->T? {
        guard let handle=handle,let address=dlsym(handle,"SLS"+name) else{return nil}
        return unsafeBitCast(address,to:T.self)
    }
    private lazy var connection=function("MainConnectionID",(@convention(c)()->Int32).self)?()
    private lazy var displays=function("CopyManagedDisplaySpaces",(@convention(c)(Int32)->Unmanaged<CFArray>?).self)
    private lazy var location=function("CopySpacesForWindows",(@convention(c)(Int32,Int32,CFArray)->Unmanaged<CFArray>?).self)
    private var selection=0
    var supported:Bool {connection != nil && displays != nil && location != nil && deskMove(0,0)==1}
    func map(_ anchor:String?=nil)->DesktopMap? {
        guard let c=connection,let list=displays?(c)?.takeRetainedValue() as? [[String:Any]] else{return nil}
        for d in list {
            guard let name=d["Display Identifier"] as? String,let a=d["Current Space"] as? [String:Any],
                  let active=a["ManagedSpaceID"] as? UInt64,let spaces=d["Spaces"] as? [[String:Any]] else{continue}
            let ordinary=spaces.compactMap{ row->(String,UInt64)? in
                guard row["type"] as? Int==0,let key=row["uuid"] as? String,!key.isEmpty,
                      let id=row["ManagedSpaceID"] as? UInt64,id>0 else{return nil}
                return (key,id)
            }
            let result=DesktopMap(display:name,ordinary:ordinary,active:active,order:spaces.compactMap{$0["ManagedSpaceID"] as? UInt64})
            if let key=anchor,!result.keys.contains(key){continue}
            return result
        }
        return nil
    }
    func locations(_ window:UInt32)->[UInt64] {
        guard let c=connection else{return []}
        return location?(c,7,[window] as CFArray)?.takeRetainedValue() as? [UInt64] ?? []
    }
    // macOS symbolic shortcuts 118...126 select numbered ordinary desktops.
    // Use a session-only chord for a disabled shortcut. Never synthesize
    // Control + a digit, which is reserved for moving the focused window.
    private struct Binding:Equatable {
        var character:UInt16
        var code:UInt16
        var modifiers:UInt32
    }
    private lazy var readKey=function("GetSymbolicHotKeyValue",(@convention(c)(Int32,UnsafeMutablePointer<UInt16>,UnsafeMutablePointer<UInt16>,UnsafeMutablePointer<UInt32>)->Int32).self)
    private lazy var writeKey=function("SetSymbolicHotKeyValue",(@convention(c)(Int32,UInt16,UInt16,UInt32)->Int32).self)
    private lazy var enabled=function("IsSymbolicHotKeyEnabled",(@convention(c)(Int32)->Bool).self)
    private lazy var enable=function("SetSymbolicHotKeyEnabled",(@convention(c)(Int32,Bool)->Int32).self)
    private let transientKey=Binding(character:65535,code:UInt16(kVK_F18),modifiers:UInt32(CGEventFlags([.maskControl,.maskAlternate,.maskCommand,.maskShift,.maskSecondaryFn]).rawValue))
    private var restore:(key:Int32,original:Binding)?
    private func binding(_ key:Int32)->Binding? {
        var ch:UInt16=0,code:UInt16=0,flags:UInt32=0
        guard readKey?(key,&ch,&code,&flags)==0 else{return nil}
        return Binding(character:ch,code:code,modifiers:flags)
    }
    @discardableResult func releaseShortcut()->Bool {
        guard let saved=restore else{return true}
        let key=saved.key,old=saved.original
        guard let active=binding(key) else{return false}
        // Leave any simultaneous change in System Settings alone.
        if active != transientKey {restore=nil;return true}
        if enabled?(key)==true && enable?(key,false) != 0 {return false}
        guard writeKey?(key,old.character,old.code,old.modifiers)==0,
              binding(key)==old,enabled?(key)==false else{return false}
        restore=nil
        return true
    }
    func select(_ id:UInt64,on map:DesktopMap)->Bool {
        guard let index=map.ordinary.firstIndex(where:{$0.id==id}),index<9 else{return false}
        if map.active==id {return true}
        guard NSScreen.screens.count==1,!IsSecureEventInputEnabled(),releaseShortcut(),
              let live=self.map(map.keys.first),live.keys==map.keys,live.ordinary[index].id==id else{return false}
        let key=Int32(118+index)
        guard let original=binding(key),let isEnabled=enabled?(key) else{return false}
        let chord:Binding
        if isEnabled {
            let digits=[kVK_ANSI_1,kVK_ANSI_2,kVK_ANSI_3,kVK_ANSI_4,kVK_ANSI_5,kVK_ANSI_6,kVK_ANSI_7,kVK_ANSI_8,kVK_ANSI_9]
            guard !digits.contains(Int(original.code)),original.code<128,original.modifiers != 0 else{return false}
            chord=original
        } else {
            chord=transientKey
            guard writeKey?(key,chord.character,chord.code,chord.modifiers)==0 else{return false}
            restore=(key,original)
            guard enable?(key,true)==0,enabled?(key)==true,binding(key)==chord else {
                releaseShortcut();return false
            }
        }
        guard let down=CGEvent(keyboardEventSource:nil,virtualKey:chord.code,keyDown:true),
              let up=CGEvent(keyboardEventSource:nil,virtualKey:chord.code,keyDown:false) else {
            releaseShortcut();return false
        }
        let flags=CGEventFlags(rawValue:UInt64(chord.modifiers))
        down.flags=flags;up.flags=flags
        down.post(tap:.cgSessionEventTap)
        up.post(tap:.cgSessionEventTap)
        selection+=1
        let serial=selection
        if !isEnabled {
            // Keep the transient mapping until WindowServer consumes both events.
            DispatchQueue.main.asyncAfter(deadline:.now()+0.1){[weak self] in
                guard let self=self,self.selection==serial else{return}
                if !self.releaseShortcut() {
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.25){
                        if self.selection==serial {self.releaseShortcut()}
                    }
                }
            }
        }
        return true
    }
    func send(_ w:WindowRef,to id:UInt64,on map:DesktopMap)->Bool {
        guard let wid=w.identity,!w.app.isTerminated,windowNumber(w.element)==wid,
              w.usable,w.minimized==false,map.ordinary.contains(where:{$0.id==id}) else{return false}
        let existing=locations(wid)
        guard existing.count==1,map.ordinary.contains(where:{$0.id==existing[0]}) else{return false}
        return existing==[id] || deskMove(wid,id)==1
    }
}
