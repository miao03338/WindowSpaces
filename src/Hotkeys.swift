import Carbon
import AppKit

private let signatureID:UInt32=0x53435031
final class Hotkeys {
    var refs=[EventHotKeyRef]()
    var eventRef:EventHandlerRef?
    var bound=Set<Int>()
    private var held=Set<Int>()
    var action: (Int)->Void
    init(action:@escaping (Int)->Void){
        self.action=action
        var specs=[kEventHotKeyPressed,kEventHotKeyReleased].map{EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32($0))}
        InstallEventHandler(GetApplicationEventTarget(),{ _,event,data in
            guard let event=event,let data=data else {return OSStatus(eventNotHandledErr)}
            var hot=EventHotKeyID()
            guard GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),nil,MemoryLayout<EventHotKeyID>.size,nil,&hot)==noErr,hot.signature==signatureID else{return OSStatus(eventNotHandledErr)}
            let handler=Unmanaged<Hotkeys>.fromOpaque(data).takeUnretainedValue()
            let id=Int(hot.id)
            if GetEventKind(event)==UInt32(kEventHotKeyReleased) {handler.held.remove(id);return noErr}
            // The frontmost window changes after a move. Never send a second
            // window just because the same digit is still held.
            if (21...29).contains(id) && !handler.held.insert(id).inserted {return noErr}
            handler.action(id);return noErr
        },2,&specs,Unmanaged.passUnretained(self).toOpaque(),&eventRef)
    }
    func update(_ count:Int, allowed:Bool)->Set<Int> {
        let slots=Array(1...min(max(count,1),9))
        let want:Set<Int> = allowed && count>0 ? Set(slots+slots.map{$0+20}+[10,11,12]):[]
        if want==bound {return []}
        clear()
        let codes=[0,kVK_ANSI_1,kVK_ANSI_2,kVK_ANSI_3,kVK_ANSI_4,kVK_ANSI_5,kVK_ANSI_6,kVK_ANSI_7,kVK_ANSI_8,kVK_ANSI_9,kVK_ANSI_A,kVK_ANSI_R,kVK_ANSI_B]
        for i in want.sorted() {
            var ref:EventHotKeyRef?
            let key=EventHotKeyID(signature:signatureID,id:UInt32(i))
            let move=(21...29).contains(i)
            let mods=move ? controlKey:(controlKey|optionKey|cmdKey)
            let status=RegisterEventHotKey(UInt32(codes[move ? i-20:i]),UInt32(mods),key,GetApplicationEventTarget(),0,&ref)
            if status==noErr,let ref=ref{refs.append(ref);bound.insert(i)}
        }
        return want.subtracting(bound)
    }
    func clear(){for r in refs {UnregisterEventHotKey(r)};refs=[];bound=[];held=[]}
    deinit {clear();if let r=eventRef {RemoveEventHandler(r)}}
}
