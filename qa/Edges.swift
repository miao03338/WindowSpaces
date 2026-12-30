import AppKit
import Carbon
@main struct Edges {
 static func main() {
    var g=CapsGesture()
    let cmd=CGEventFlags.maskCommand
    let down=CGEventFlags(rawValue:cmd.rawValue|CapsGesture.stateless)
    _=g.process(code:kVK_Command,flags:cmd,stamp:1)
    var count=0
    for i in 0..<6 {
       let t=UInt64(i+1)*110000000
       if g.process(code:kVK_CapsLock,flags:down,stamp:t).signal != nil {count+=1}
       if i != 1 && i != 4 {
           _=g.process(code:kVK_CapsLock,flags:cmd,stamp:t+48000000)
       }
    }
    print("6 presses with 2 missing key-up messages:", count)
    if count != 6 {print("FAIL");exit(1)}
    print("PASS")
 }
}
