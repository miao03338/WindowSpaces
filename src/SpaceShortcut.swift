import AppKit
import Carbon
import IOKit.hidsystem
import IOKit.hid

enum SwitchSignal: Equatable {
    case advance(Bool), commit, cancel
}
struct SwitchOrder {
    private(set) var ids:[UUID]=[]
    private(set) var index=0
    var selected:UUID? {ids.indices.contains(index) ? ids[index]:nil}
    mutating func step(spaces:[Space],current:UUID,reverse:Bool) {
        let values=spaces.map(\.id)
        guard !values.isEmpty else { self=SwitchOrder();return }
        if ids != values {
            let origin=selected ?? current
            ids=values
            index=ids.firstIndex(of:origin) ?? ids.firstIndex(of:current) ?? 0
        }
        index=(index + (reverse ? ids.count-1 : 1)) % ids.count
    }
    mutating func finish()->UUID? {
        let id=selected
        self=SwitchOrder()
        return id
    }
}

// This state machine sees modifier changes only. For stateless Caps Lock, its
// press and release are separate. Traditional keyboards send lock transitions.
struct CapsGesture {
    struct Decision {
        var consume=false
        var signal:SwitchSignal?
        var restore:Bool?
    }
    static let stateless:UInt64=0x01000000 | 0x00000080
    private var command=false
    private var savedLock=false
    private var active=false
    private var waitingForUp=false
    private var lastPress:UInt64?
    mutating func process(code:Int,flags:CGEventFlags,stamp:UInt64,initialLock:Bool?=nil)->Decision {
        let cmd=flags.contains(.maskCommand)
        var d=Decision()
        if !cmd && command {
            command=false
            if active {d.signal = .commit;active=false}
            lastPress=nil
        }
        if code==kVK_CapsLock && waitingForUp && (flags.rawValue & Self.stateless)==0 {
            waitingForUp=false
            lastPress=nil
            d.consume=true
            return d
        }
        if cmd && !command {
            waitingForUp=false
            command=true
            savedLock=initialLock ?? flags.contains(.maskAlphaShift)
        }
        guard code==kVK_CapsLock,cmd,!flags.contains(.maskControl),!flags.contains(.maskAlternate) else{return d}
        d.consume=true
        let pressed=(flags.rawValue & Self.stateless) != 0
        if pressed && waitingForUp,let previous=lastPress,stamp>=previous,stamp-previous<24_000_000 {return d}
        waitingForUp=pressed
        // A genuine up/down pair is always a new tap. Filter only very close
        // duplicate lock transitions on keyboards without separate up events.
        if !pressed,let previous=lastPress,stamp>=previous,stamp-previous<8_000_000 {return d}
        lastPress=stamp
        active=true
        d.restore=savedLock
        let reverse=flags.contains(.maskShift)
        d.signal = .advance(reverse)
        return d
    }
}

// Keep the physical LED and the lock bit at their pre-combination state.
// Never set the lock on a standalone Caps Lock press.
private final class LockState {
    private var port:io_connect_t=0
    init() {
        let service=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("IOHIDSystem"))
        guard service != 0 else{return}
        defer {IOObjectRelease(service)}
        if IOServiceOpen(service,mach_task_self_,UInt32(kIOHIDParamConnectType),&port) != KERN_SUCCESS {port=0}
    }
    func read()->Bool? {
        var state=false
        guard port != 0,IOHIDGetModifierLockState(port,Int32(kIOHIDCapsLockState),&state)==KERN_SUCCESS else{return nil}
        return state
    }
    func restore(_ state:Bool) {
        if let now=read(),now != state {
            _=IOHIDSetModifierLockState(port,Int32(kIOHIDCapsLockState),state)
        }
    }
    deinit {if port != 0 {IOServiceClose(port)}}
}

// Route both callbacks on a single input run loop. Once a physical Caps
// press is seen, count each up-to-down edge once for the rest of this chord.
struct ComboGate {
    private var fallback=CapsGesture()
    private var commands=Set<UInt32>()
    private var isDown=false
    private var direct=false
    private var selecting=false
    private var flagCommand=false
    private var currentFlags=CGEventFlags()
    mutating func physical(_ usage:UInt32,_ on:Bool,flags:CGEventFlags)->SwitchSignal? {
        if usage==227 || usage==231 {
            if on {commands.insert(usage)}
            else {
                commands.remove(usage)
                if commands.isEmpty {
                    isDown=false
                    if direct && selecting {
                        selecting=false
                        return .commit
                    }
                }
            }
            return nil
        }
        guard usage==57,on != isDown else{return nil}
        isDown=on
        guard on,!commands.isEmpty || flagCommand,
              flags.intersection([.maskControl,.maskAlternate]).isEmpty,
              currentFlags.intersection([.maskControl,.maskAlternate]).isEmpty else{return nil}
        let duplicate = !direct && selecting
        direct=true
        if duplicate {return nil}
        selecting=true
        return .advance(flags.contains(.maskShift) || currentFlags.contains(.maskShift))
    }
    mutating func modifier(_ code:Int,flags:CGEventFlags,stamp:UInt64,initialLock:Bool?=nil)->CapsGesture.Decision{
        let cmd=flags.contains(.maskCommand)
        currentFlags=flags
        var r=fallback.process(code:code,flags:flags,stamp:stamp,initialLock:initialLock)
        if !cmd && flagCommand {
            r.signal=selecting ? .commit:nil
            direct=false;selecting=false;isDown=false
            commands.removeAll()
        } else if case .advance = r.signal {
            if direct {r.signal=nil}
            else {selecting=true}
        }
        flagCommand=cmd
        return r
    }
}

// macOS HID keyboard page 7: Caps Lock (57), left and right Command (227/231).
// Do not request input monitoring on launch or open devices exclusively.
private final class PhysicalCombo {
    let manager=IOHIDManagerCreate(kCFAllocatorDefault,0)
    let hit:(UInt32,Bool)->Void
    init(_ hit:@escaping(UInt32,Bool)->Void){self.hit=hit}
    func start()->Bool {
        guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)==kIOHIDAccessTypeGranted else {return false}
        IOHIDManagerSetDeviceMatching(manager,[kIOHIDDeviceUsagePageKey:1,kIOHIDDeviceUsageKey:6] as CFDictionary)
        let match=[57,227,231].map{[kIOHIDElementUsagePageKey:7,kIOHIDElementUsageKey:$0]}
        IOHIDManagerSetInputValueMatchingMultiple(manager,match as CFArray)
        IOHIDManagerRegisterInputValueCallback(manager,{p,result,_,value in
            guard let p=p,result==kIOReturnSuccess else{return}
            let el=IOHIDValueGetElement(value),key=IOHIDElementGetUsage(el)
            guard IOHIDElementGetUsagePage(el)==7,key==57 || key==227 || key==231 else{return}
            let physical=Unmanaged<PhysicalCombo>.fromOpaque(p).takeUnretainedValue()
            physical.hit(key,IOHIDValueGetIntegerValue(value) != 0)
        },Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(manager,CFRunLoopGetCurrent(),CFRunLoopMode.commonModes.rawValue)
        guard IOHIDManagerOpen(manager,0)==kIOReturnSuccess else {stop();return false}
        return true
    }
    func stop(){
        IOHIDManagerUnscheduleFromRunLoop(manager,CFRunLoopGetCurrent(),CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager,0)
    }
}

final class SpaceShortcut {
    private var mach:CFMachPort?
    private var runSource:CFRunLoopSource?
    private var worker:Thread?
    private var state=ComboGate()
    var onMode:((Bool)->Void)?
    private let lock=LockState()
    private let receive:(SwitchSignal)->Void
    var running:Bool {mach != nil}
    init(_ receive:@escaping(SwitchSignal)->Void) {self.receive=receive}
    func start()->Bool {
        if running {return true}
        let mask=CGEventMask(1)<<CGEventType.flagsChanged.rawValue
        guard let port=CGEvent.tapCreate(tap:.cghidEventTap,place:.headInsertEventTap,options:.defaultTap,
            eventsOfInterest:mask,callback:{_,kind,event,pointer in
                guard let pointer=pointer else{return Unmanaged.passUnretained(event)}
                let handler=Unmanaged<SpaceShortcut>.fromOpaque(pointer).takeUnretainedValue()
                return handler.handle(kind,event) ? nil:Unmanaged.passUnretained(event)
            },userInfo:Unmanaged.passUnretained(self).toOpaque()),
            let source=CFMachPortCreateRunLoopSource(nil,port,0) else {return false}
        mach=port;runSource=source
        let thread=Thread { [self] in
            CFRunLoopAddSource(CFRunLoopGetCurrent(),source,.commonModes)
            let physical=PhysicalCombo { [weak self] key,on in
                guard let self=self,!IsSecureEventInputEnabled() else{return}
                let flags=CGEventSource.flagsState(.hidSystemState)
                if let signal=self.state.physical(key,on,flags:flags){self.send(signal)}
            }
            let direct=physical.start()
            DispatchQueue.main.async{[weak self] in if self?.running==true {self?.onMode?(direct)}}
            while !Thread.current.isCancelled && CFMachPortIsValid(port) {
                CFRunLoopRunInMode(.defaultMode,1.0,false)
            }
            if direct {physical.stop()}
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(),source,.commonModes)
            withExtendedLifetime(self){}
        }
        thread.qualityOfService = .userInteractive;thread.name="SpaceSwitch.Modifiers";worker=thread;thread.start()
        return true
    }
    private func send(_ s:SwitchSignal){
        DispatchQueue.main.async{[weak self] in
            guard let self=self,self.running else{return}
            self.receive(s)
        }
    }
    private func handle(_ kind:CGEventType,_ event:CGEvent)->Bool {
        if kind == .tapDisabledByTimeout || kind == .tapDisabledByUserInput {
            state=ComboGate()
            if let port=mach {CGEvent.tapEnable(tap:port,enable:true)}
            DispatchQueue.main.async{[weak self] in self?.receive(.cancel)}
            return false
        }
        guard kind == .flagsChanged else{return false}
        let code=Int(event.getIntegerValueField(.keyboardEventKeycode))
        let base=(code==kVK_Command || code==kVK_RightCommand) && event.flags.contains(.maskCommand) ? lock.read():nil
        let r=state.modifier(code,flags:event.flags,stamp:event.timestamp,initialLock:base)
        if let signal=r.signal {send(signal)}
        if let value=r.restore {lock.restore(value)}
        return r.consume
    }
    func stop(){
        worker?.cancel()
        if let port=mach {CFMachPortInvalidate(port)}
        if let source=runSource {CFRunLoopSourceInvalidate(source)}
        worker=nil;mach=nil;runSource=nil
    }
}
