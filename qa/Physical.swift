import AppKit
import Carbon
@main struct PhysicalCheck {
 static func main(){
    var failures=0
    for mode in 0...4 {
        var gate=ComboGate()
        var downCount=0,commitCount=0
        var reverseCount=0
        func record(_ s:SwitchSignal?){
            if case .advance(let reverse)=s {downCount+=1;if reverse {reverseCount+=1}}
            if s == .commit {commitCount+=1}
        }
        let cmd=CGEventFlags.maskCommand
        record(gate.physical(227,true,flags:cmd))
        record(gate.modifier(kVK_Command,flags:cmd,stamp:1,initialLock:false).signal)
        for i in 0..<25 {
            let t=UInt64(i+1)*65000000
            let held:CGEventFlags=i<20 ? cmd:cmd.union(.maskShift)
            let hit=held.union(.maskAlphaShift)
            let deliver=(mode != 3 && ![2,7,11,19].contains(i))
            func cg(){if deliver {record(gate.modifier(kVK_CapsLock,flags:hit,stamp:t).signal)}}
            if mode==1 {cg()}
            if mode != 4 {
                record(gate.physical(57,true,flags:held))
                record(gate.physical(57,true,flags:held))
            }
            if mode != 1 {cg()}
            if deliver {record(gate.modifier(kVK_CapsLock,flags:held,stamp:t+1_000_000).signal)}
            if mode != 4 {record(gate.physical(57,false,flags:held))}
        }
        if mode==2 {record(gate.physical(227,false,flags:[]))}
        record(gate.modifier(kVK_Command,flags:[],stamp:2500000000).signal)
        if mode != 2 {record(gate.physical(227,false,flags:[]))}
        print("route",mode,"steps",downCount,"reverse",reverseCount,"commits",commitCount)
        if downCount != (mode==4 ? 21:25) || reverseCount != 5 || commitCount != 1 {failures+=1}
        record(gate.physical(57,true,flags:[]))
        if gate.modifier(kVK_CapsLock,flags:.maskAlphaShift,stamp:2700000000).consume || downCount != (mode==4 ? 21:25) {failures+=1}
    }
    guard failures==0 else{print("FAIL",failures);exit(1)}
    print("PASS")
 }
}
