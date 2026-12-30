import SwiftUI
import AppKit

let accent=Color(nsColor:NSColor(calibratedRed:0.08,green:0.49,blue:0.52,alpha:1))
struct LightButton: ButtonStyle {
    func makeBody(configuration:Configuration)->some View {
        HoverSurface(label:configuration.label,pressed:configuration.isPressed)
    }
    struct HoverSurface<Content:View>:View {
        let label:Content
        let pressed:Bool
        @State var hover=false
        var body:some View {
            label.padding(5).contentShape(Rectangle()).background(Color.primary.opacity(pressed ? 0.15:hover ? 0.075:0),in:RoundedRectangle(cornerRadius:7)).onHover{hover=$0}
        }
    }
}
struct Board:View {
    @AppStorage("window-pictures") private var pictures=true
    @ObservedObject var m:Model
    @ObservedObject var shelf:FolderShelf
    @State private var folders=false
    var dismiss:()->Void
    var settings:()->Void
    var quit:()->Void
    @FocusState var editing:Bool
    @State var help=false
    @State var rules=false
    @State var hovered:UUID?
    let symbols=["book.closed","doc.text.magnifyingglass","bubble.left.and.bubble.right","square.stack","pencil.and.outline"]
    func shortcut(_ i:Int)->String {
        if m.conflicts.contains(i){return "快捷键冲突"}
        return i>9 ? (i==10 ? "⌃⌥⌘A":i==12 ? "⌃⌥⌘B":"⌃⌥⌘R"):"⌃⌥⌘" + String(i)
    }
    func glyph(_ sf:String,_ description:String,action:@escaping ()->Void)->some View {
        Button(action:action){Image(systemName:sf).frame(width:18,height:18).font(.system(size:13,weight:.medium))}
            .buttonStyle(LightButton()).help(description).accessibilityLabel(description)
    }
    var header:some View {
        HStack(spacing:9){
            ZStack {
                RoundedRectangle(cornerRadius:10).fill(LinearGradient(colors:[Color(red:0.12,green:0.64,blue:0.62),Color(red:0.03,green:0.36,blue:0.44)],startPoint:.topLeading,endPoint:.bottomTrailing))
                Image(systemName:"rectangle.3.group.fill").font(.system(size:19)).foregroundStyle(.white)
            }.frame(width:36,height:36)
            VStack(alignment:.leading,spacing:1) {
                HStack(alignment:.firstTextBaseline,spacing:6){
                    Text("空间").font(.system(size:17,weight:.semibold))
                    if let v=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String {
                        Text(v).font(.system(size:10,weight:.medium).monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text(m.paused ? "已暂停自动归类":m.outside ? "当前为全屏或其他桌面":"原生桌面 · \(m.totalCount) 个窗口").font(.system(size:11)).foregroundStyle(.secondary)
            }
            Spacer()
            if rules || folders {
                glyph("chevron.backward","返回"){rules=false;folders=false}
            } else {
            glyph(help ? "chevron.backward":"questionmark.circle",help ? "返回":"使用帮助"){help.toggle();m.cancelEdit()}
            }
            glyph("xmark","收起面板",action:dismiss)
        }
    }
    var editor:some View {
        VStack(alignment:.leading,spacing:10) {
            Text(m.naming != nil ? "设置窗口别名":m.newSpace ? "新建空间":"重命名空间").font(.headline)
            TextField(m.naming != nil ? "如：教师解析，留空恢复默认名":"空间名称",text:$m.draft).textFieldStyle(.roundedBorder).focused($editing).onSubmit{m.saveName()}.onAppear{DispatchQueue.main.asyncAfter(deadline:.now()+0.12){editing=true}}
            if !m.renameError.isEmpty {Text(m.renameError).font(.caption).foregroundStyle(.orange)}
            HStack{Spacer();Button("取消"){m.cancelEdit()}.keyboardShortcut(.cancelAction);Button("保存"){m.saveName()}.buttonStyle(.borderedProminent)}
        }.padding(12).background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:12))
    }
    func spaceRow(_ space:Space,_ idx:Int)->some View {
        let chosen=space.id==m.current && !m.outside
        let n=m.count(in:space.id)
        return HStack(spacing:4){
            Button {
                m.switchTo(space.id)
                dismiss()
            } label:{
                HStack(spacing:10){
                    Image(systemName:chosen ? "checkmark.circle.fill":symbols[idx%symbols.count]).font(.system(size:15)).foregroundStyle(chosen ? Color.accentColor:Color.secondary).frame(width:19)
                    Text(space.name).font(.system(size:14,weight:chosen ? .semibold:.regular)).lineLimit(1)
                    Text("\(n)").font(.system(size:11).monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    if idx<9 {
                        let conflict=m.conflicts.contains(idx+21)
                        Text(conflict ? "⌃"+String(idx+1)+" 冲突":"送入 ⌃"+String(idx+1))
                            .font(.system(size:11,weight:.medium)).foregroundStyle(conflict ? Color.orange:Color.secondary)
                    }
                }.frame(height:34).padding(.leading,10).contentShape(Rectangle())
            }.buttonStyle(.plain).help("点按切换到"+space.name+(idx<9 ? "，Control + "+String(idx+1)+" 将前台窗口送入这里":""))
            Menu {
                Button("重命名…"){m.beginEdit(space.id)}
                if !m.native {Button("删除空间…",role:.destructive){m.deleting=space.id}.disabled(m.spaces.count<2)}
            } label:{Image(systemName:"ellipsis").frame(width:24,height:24).contentShape(Rectangle())}
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width:26).accessibilityLabel(space.name+" 的操作")
        }.padding(.trailing,6)
        .background(chosen ? Color.accentColor.opacity(0.13):Color.primary.opacity(hovered==space.id ? 0.06:0),in:RoundedRectangle(cornerRadius:9)).onHover{hovered=$0 ? space.id:nil}
    }
    var spaces:some View {
        VStack(alignment:.leading,spacing:5) {
            HStack{Text("我的空间").foregroundStyle(.secondary).font(.system(size:12,weight:.medium)); Spacer()
                if let old=m.previous,let name=m.spaces.first(where:{$0.id==old})?.name {
                    Button {m.returnToPrevious();dismiss()} label:{Label("返回",systemImage:"arrow.uturn.backward").font(.system(size:12))}
                        .buttonStyle(.link).help("返回"+name+"　"+shortcut(12))
                }
                if !m.native {glyph("plus","新建空间"){m.beginEdit()}}}
            ScrollView {
                VStack(spacing:3){
                    ForEach(Array(m.spaces.enumerated()),id:\.element.id){idx,space in spaceRow(space,idx)}
                }
            }.frame(height:min(183,CGFloat(m.spaces.count*37)))
        }
    }
    var grant:some View {
        VStack(alignment:.leading,spacing:9) {
            Label("允许控制窗口",systemImage:"hand.raised").font(.headline)
            Text("在「隐私与安全性 → 辅助功能」中打开「空间」。如果列表中没有它，点 ＋ 从应用程序中添加。").font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
            Text("仅操作你加入的窗口。名称和布局在本机处理。").font(.system(size:11)).foregroundStyle(.secondary)
            HStack {
                Button("打开辅助功能设置",action:settings).buttonStyle(.borderedProminent)
                Button("重新检查"){if m.permission(){m.report("已获得权限。请先点选要加入的窗口。")}}
            }
        }.frame(maxWidth:.infinity,alignment:.leading).padding(13).background(Color.accentColor.opacity(0.09),in:RoundedRectangle(cornerRadius:12))
    }
    func windowRow(_ w:WindowRef)->some View {
        HStack(spacing:8) {
            if let icon=w.app.icon {Image(nsImage:icon).resizable().frame(width:21,height:21)}
            Text(w.label).font(.system(size:12)).lineLimit(1)
            Spacer()
            if w.folded {Image(systemName:"minus.square").foregroundStyle(.secondary).help("已收起")}
            Text(w.pinned ? "常驻":(m.spaces.first{$0.id==w.owner}?.name ?? "")).lineLimit(1).font(.system(size:11)).foregroundStyle(.secondary)
            Menu {
                Button("设置窗口别名…"){m.beginName(w)}
                if let bid=w.app.bundleIdentifier {
                    Menu("主窗口默认空间"){DestinationItems(m:m,key:bid)}
                }
                if !m.native {Button(w.pinned ? "取消常驻，留在当前空间":"在所有空间保留"){m.move(w,to:nil,pin:!w.pinned)}}
                Menu("移到空间") {
                    ForEach(m.spaces){s in Button(s.name){m.move(w,to:s.id)}.disabled(!w.pinned && w.owner==s.id)}
                }
                Divider()
                Button("解除管理"){m.release(w)}
            } label:{Image(systemName:"ellipsis.circle").frame(width:22,height:22)}
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width:26).accessibilityLabel(w.label+" 的操作")
        }.frame(height:28)
    }
    var windows:some View {
        let list=m.viewAll ? m.windows:m.selected
        let remote=m.remote.filter{m.viewAll || $0.owner==m.current}
        let existing=m.candidate.flatMap{ c in m.windows.first(where:{$0.matches(c)})}
        let same=existing?.owner==m.current && existing?.pinned==false
        return VStack(alignment:.leading,spacing:9){
            if let c=m.candidate {
                Button {
                    m.add(c)
                } label:{
                    HStack(spacing:7){
                        Image(systemName:same ? "checkmark":"plus")
                        Text(same ? c.label+" 已在当前空间":(existing==nil ? "加入 "+c.name+" 的当前窗口":"将 "+c.label+" 移到当前空间")).lineLimit(1)
                        Spacer()
                        Text(shortcut(10)).font(.system(size:11)).opacity(0.85)
                    }.frame(maxWidth:.infinity).padding(.vertical,5)
                }.buttonStyle(.borderedProminent).disabled(same)
            } else {
                Text("点选一个窗口，按 Control ＋ 数字归入对应空间。").font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            HStack {
                Text(m.viewAll ? "已管理的窗口":"当前空间 · "+m.currentSpace.name).lineLimit(1).font(.system(size:12)).foregroundStyle(.secondary)
                Spacer()
                Button(m.viewAll ? "只看当前":"查看全部"){m.viewAll.toggle()}.buttonStyle(.link).font(.system(size:12))
            }
            if list.isEmpty && remote.isEmpty {
                Text("未加入的窗口会保持原样。").font(.system(size:12)).foregroundStyle(.secondary).frame(maxWidth:.infinity).padding(.vertical,10)
            } else {
                ScrollView {
                    VStack(spacing:2){
                        ForEach(list){w in windowRow(w)}
                        ForEach(remote){item in
                            HStack(spacing:8) {
                                if let icon=item.app.icon {Image(nsImage:icon).resizable().frame(width:21,height:21)}
                                Text(item.label).font(.system(size:12)).lineLimit(1)
                                Spacer()
                                Text(m.spaces.first{$0.id==item.owner}?.name ?? "").font(.caption).foregroundStyle(.secondary)
                                Button {m.switchTo(item.owner);dismiss()} label:{Image(systemName:"arrow.up.right.square")}
                                    .buttonStyle(.plain).help("前往该桌面后点选窗口进行管理")
                            }.frame(height:28)
                        }
                    }
                }.frame(height:min(CGFloat((list.count+remote.count)*30),100))
            }
        }
    }
    var folderButton:some View {
        Button {shelf.message="";folders=true} label:{
            HStack(spacing:7){
                Image(systemName:"folder").foregroundStyle(accent)
                Text("桌面文件夹").font(.system(size:13,weight:.medium))
                Spacer()
                Text(shelf.enabled ? (m.outside ? "其他桌面":"本空间 \(shelf.entries(m.current).count) 个入口"):"已隐藏").font(.system(size:12)).foregroundStyle(.secondary)
                Image(systemName:"chevron.right").font(.system(size:10)).foregroundStyle(.secondary)
            }.padding(.horizontal,8).frame(height:33).background(Color.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:9))
        }.buttonStyle(.plain)
    }
    var autoButton:some View {
        Button {rules=true} label:{
            HStack(spacing:7){
                Image(systemName:"plus.rectangle.on.rectangle").foregroundStyle(accent)
                Text("应用与窗口归属").font(.system(size:13,weight:.medium))
                Spacer()
                Text(m.allowedApps.isEmpty ? "未开启":"指定 \(m.fixedApps.count) · 跟随 \(m.allowedApps.count-m.fixedApps.count)").font(.system(size:12)).foregroundStyle(.secondary)
                Image(systemName:"chevron.right").font(.system(size:10)).foregroundStyle(.secondary)
            }.padding(.horizontal,8).frame(height:33).background(Color.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:9))
        }.buttonStyle(.plain)
    }
    var rulesBody:some View {
        VStack(alignment:.leading,spacing:10){
            Text("主窗口默认空间").font(.headline)
            Text("第一个普通窗口按默认空间归类。分窗口留在创建它的桌面，可用 ⌃ 数字单独移动。").font(.system(size:12)).fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
            if m.paused {Text("已暂停自动归类。返回后可恢复。").font(.caption).foregroundStyle(.orange)}
            AppChoices(m:m)
            HStack{
                Text("手动归类优先于默认设置").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成"){rules=false}.buttonStyle(.borderedProminent)
            }
        }
    }
    var followControl:some View {
        Toggle(isOn:Binding(get:{m.followEnabled},set:{m.configureFollow($0)})){
            HStack(spacing:7) {
                Image(systemName:"arrow.triangle.swap").foregroundStyle(accent)
                Text("跟随前台窗口").font(.system(size:13,weight:.medium))
                Spacer()
                Text("⌘Tab · 程序坞").font(.system(size:12)).foregroundStyle(.secondary)
            }
        }.toggleStyle(.switch).controlSize(.small).padding(.horizontal,8).frame(minHeight:26)
        .help("切换到已归类的窗口时自动进入它的空间。常驻或未分组的窗口不会触发切换。")
    }
    var capsControl:some View {
        VStack(alignment:.leading,spacing:3){
            Toggle(isOn:Binding(get:{m.capsEnabled},set:{m.enableCaps($0)})){
                HStack(spacing:7){
                    Image(systemName:"capslock").foregroundStyle(accent)
                    Text("切换空间").font(.system(size:13,weight:.medium))
                    Spacer()
                    Text("⌘ + Caps Lock").font(.system(size:12)).foregroundStyle(.secondary)
                }
            }.toggleStyle(.switch).controlSize(.small).help("按住 ⌘，点按大写锁定键循环选择，松开 ⌘ 切换")
            if m.capsEnabled && m.capsAvailable {
                HStack {
                    if m.capsDirect {
                        Label("实体按键已就绪",systemImage:"keyboard").foregroundStyle(.secondary)
                    } else {
                        Button("启用实体按键识别…"){
                            if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"){NSWorkspace.shared.open(url)}
                        }.buttonStyle(.link).help("允许输入监控后，重新打开切换空间开关。")
                    }
                    Spacer()
                    if m.lastSteps>0 {Text("上次移动 \(m.lastSteps) 格").monospacedDigit().foregroundStyle(.secondary)}
                }.font(.system(size:11)).padding(.top,3)
            }
            if m.capsEnabled && !m.capsAvailable {
                Text("快捷键未就绪，请检查辅助功能权限，关闭再打开此开关。").font(.caption).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
        }.padding(.horizontal,8).frame(minHeight:27)
    }
    var tabControl:some View {
        Toggle(isOn:Binding(get:{m.filterTab},set:{value in
            m.filterTab=value
            m.store.set(value,forKey:"filter-tab")
            m.tabChanged?()
        })){
            HStack(spacing:7){
                Image(systemName:"rectangle.stack").foregroundStyle(accent)
                Text("精简 ⌘Tab").font(.system(size:13,weight:.medium))
                Spacer()
                Text("↓ 选窗口").font(.system(size:12)).foregroundStyle(.secondary)
            }
        }.toggleStyle(.switch).controlSize(.small).padding(.horizontal,8).frame(minHeight:24)
         .help("按住 ⌘，Tab 选应用，↓ 展开窗口，← → 选择，松开 ⌘ 打开。")
    }
    var groupControl:some View {
        Toggle(isOn:Binding(get:{m.fastGroups},set:{m.configureFast($0)})) {
            HStack(spacing:7) {
                Image(systemName:"bolt").foregroundStyle(accent)
                Text("快速切换").font(.system(size:13,weight:.medium))
                Spacer()
                Text("同组应用一起收起").font(.system(size:12)).foregroundStyle(.secondary)
            }
        }.toggleStyle(.switch).controlSize(.small).padding(.horizontal,8).frame(minHeight:24)
        .help("当前桌面的普通窗口都在同一个空间时，按应用隐藏。使用多个系统桌面可关闭此项。")
    }
    var helpBody:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("第一次使用").font(.headline)
            Text("1　点选窗口，按 Control ＋ 数字将它送入对应空间。例如 ⌃1 送入第 1 个空间，人留在原处。按 ⌃⌥⌘A 加入当前空间。\n\n2　按住 ⌘，每点一下 Caps Lock 前进一格，松开 ⌘ 切换。按住 ⇧ 可反向选择。也可按 ⌃⌥⌘ 加数字直达。\n\n3　按 ⌃⌥⌘B 返回上一空间。点窗口右侧的 ··· 可以设置别名、移动或解除管理。按 ⌃⌥⌘R 暂停或恢复自动归类。")
            Divider()
            Text("按住 ⌘ 用 Tab 选应用，点 ↓ 展开独立窗口，← → 选择，↑ 返回，松开 ⌘ 打开。按 Esc 可取消。\n\n原生模式使用调度中心的普通桌面。全屏窗口、弹窗和标签页不能单独移动。关闭精简 ⌘Tab 后恢复原生应用列表。退出时保留桌面布局。").foregroundStyle(.secondary)
            Toggle("展开窗口时显示缩略图",isOn:$pictures).toggleStyle(.switch).controlSize(.small)
            if pictures && !CGPreflightScreenCaptureAccess() {
                Text("暂时按标题选窗。允许「空间」录制屏幕后可显示缩略图，画面仅在本机临时使用。").font(.caption).foregroundStyle(.secondary)
                Button("打开屏幕录制设置…"){
                    dismiss()
                    if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"){NSWorkspace.shared.open(url)}
                }.buttonStyle(.link)
            }
            if !m.conflicts.isEmpty {Text("有快捷键被占用，请使用菜单栏操作。").foregroundStyle(.orange)}
            Button("返回空间"){help=false}
        }.font(.system(size:13)).fixedSize(horizontal:false,vertical:true)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            header
            if folders {FolderSettings(shelf:shelf,model:m,dismiss:dismiss,done:{folders=false})}
            else if rules {rulesBody}
            else if help {helpBody}
            else if m.isEditing {editor}
            else if let id=m.deleting,let s=m.spaces.first(where:{$0.id==id}){
                Text("删除「"+s.name+"」？").font(.headline)
                Text("窗口会解除管理，文档保持打开。常驻窗口会保留。").font(.system(size:13)).fixedSize(horizontal:false,vertical:true)
                HStack{Spacer();Button("取消"){m.cancelEdit()};Button("删除",role:.destructive){m.delete(id)}}
            } else {
                spaces
                Divider()
                if m.trusted {windows;VStack(spacing:4){folderButton;autoButton};followControl;tabControl;capsControl} else {grant}
                if !m.notice.isEmpty && m.trusted {
                    Text(m.notice).foregroundStyle(m.problem ? Color.orange:Color.secondary).font(.system(size:11)).lineLimit(3).fixedSize(horizontal:false,vertical:true)
                }
            }
            Divider()
            HStack {
                Button {m.togglePause()} label:{Label(m.disconnected ? "重新连接":m.paused ? "恢复归类":"暂停归类",systemImage:m.paused ? "play.circle":"pause.circle")}.buttonStyle(LightButton()).help("暂停自动归类，已有窗口留在原生桌面。重新连接时按普通桌面顺序绑定。")
                Text(shortcut(11)).font(.system(size:11)).foregroundStyle(.secondary)
                Spacer()
                Button("退出",action:quit).buttonStyle(LightButton())
            }.font(.system(size:13))
        }.frame(width:310).padding(16).tint(accent).fixedSize(horizontal:true,vertical:true)
    }
}

struct DestinationItems:View {
    @ObservedObject var m:Model
    let key:String
    private func entry(_ label:String,on:Bool,action:@escaping ()->Void)->some View {
        Button(action:action){
            if on {Label(label,systemImage:"checkmark")} else {Text(label)}
        }
    }
    var body:some View{
        entry("不自动加入",on:!m.allowedApps.contains(key)){m.setAuto(key,enabled:false)}
        entry("跟随当前空间",on:m.allowedApps.contains(key) && m.fixedApps[key]==nil){m.setAuto(key,enabled:true)}
        Divider()
        ForEach(Array(m.spaces.enumerated()),id:\.element.id){i,s in
            entry("\(i+1)　"+s.name,on:m.fixedApps[key]==s.id){m.setAuto(key,enabled:true,target:s.id)}
        }
        if m.fixedApps[key] != nil {
            Divider()
            entry("分窗口留在当前桌面",on:!m.linkedApps.contains(key)){m.linkChildren(key,false)}
            entry("分窗口也按默认归类",on:m.linkedApps.contains(key)){m.linkChildren(key,true)}
        }
        Divider()
        entry("从精简 ⌘Tab 隐藏",on:m.omitFromTab.contains(key)){m.omit(key,!m.omitFromTab.contains(key))}
    }
}

struct AppChoices:View {
    @ObservedObject var m:Model
    @State private var options=[String]()
    @State private var names=[String:String]()
    @State private var icons=[String:NSImage]()
    @State private var query=""
    private var filtered:[String] {
        let value=query.trimmingCharacters(in:.whitespacesAndNewlines)
        if value.isEmpty {return options}
        return options.filter{(names[$0] ?? $0).localizedCaseInsensitiveContains(value) || $0.localizedCaseInsensitiveContains(value)}
    }
    var body:some View {
        VStack(spacing:7){
            HStack(spacing:6){
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索应用",text:$query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button {query=""} label:{Image(systemName:"xmark.circle.fill")}.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")
                }
            }.padding(.horizontal,9).frame(height:30).background(Color.primary.opacity(0.055),in:RoundedRectangle(cornerRadius:8))
            ScrollView {
                if filtered.isEmpty {
                    Text("未找到应用。先打开应用，再重新进入此页。").font(.caption).foregroundStyle(.secondary).padding(.top,14)
                }
                VStack(spacing:2){
                    ForEach(filtered,id:\.self){key in
                        let fixed=m.fixedApps[key] != nil
                        let enabled=m.allowedApps.contains(key)
                        HStack(spacing:7){
                            if let icon=icons[key] {Image(nsImage:icon).resizable().frame(width:22,height:22)}
                            Text(names[key] ?? key).lineLimit(1).truncationMode(.middle).help(names[key] ?? key)
                            if m.omitFromTab.contains(key){Image(systemName:"eye.slash").foregroundStyle(.secondary).help("已从精简 ⌘Tab 隐藏")}
                            Spacer(minLength:0)
                            Menu {DestinationItems(m:m,key:key)} label:{
                                HStack(spacing:5){
                                    if fixed {Image(systemName:"pin.fill").font(.system(size:10))}
                                    Text(m.ruleLabel(key)).lineLimit(1).truncationMode(.tail)
                                    Spacer(minLength:0)
                                    Image(systemName:"chevron.down").font(.system(size:9,weight:.semibold))
                                }
                                .font(.system(size:12,weight:fixed ? .semibold:.regular))
                                .foregroundStyle(fixed ? Color.accentColor:enabled ? Color.primary:Color.secondary)
                                .padding(.horizontal,8).frame(width:126,height:26)
                                .background(fixed ? Color.accentColor.opacity(0.14):Color.primary.opacity(0.052),in:RoundedRectangle(cornerRadius:7))
                            }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                             .help(m.ruleLabel(key)).accessibilityLabel((names[key] ?? key)+"，"+m.ruleLabel(key))
                        }.frame(height:35).padding(.horizontal,3)
                    }
                }
            }.frame(height:295)
        }.onAppear {
            var keys=m.allowedApps.union(m.omitFromTab).union(["com.tencent.xinWeChat","com.tencent.WeWorkMac","com.apple.Safari","com.apple.finder","com.kingsoft.wpsoffice.mac","com.openai.codex"])
            let recommended=["com.apple.Safari","com.apple.finder","com.kingsoft.wpsoffice.mac","com.openai.codex"]
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != getpid() {
                if let id=app.bundleIdentifier {keys.insert(id);names[id]=app.localizedName;icons[id]=app.icon}
            }
            for key in keys where names[key]==nil {
                if let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:key){
                    names[key]=FileManager.default.displayName(atPath:url.path).replacingOccurrences(of:".app",with:"")
                    icons[key]=NSWorkspace.shared.icon(forFile:url.path)
                }
            }
            options=keys.sorted { l,r in
                let a=m.fixedApps[l] != nil ? -2:m.allowedApps.contains(l) ? (recommended.firstIndex(of:l) ?? 10):20
                let b=m.fixedApps[r] != nil ? -2:m.allowedApps.contains(r) ? (recommended.firstIndex(of:r) ?? 10):20
                return a==b ? (names[l] ?? l)<(names[r] ?? r):a<b
            }
        }
    }
}
