import Cocoa
import CoreAudio

func micPID()->pid_t? {
    let matches=NSRunningApplication.runningApplications(withBundleIdentifier:"com.bytedance.inputmethod.doubaoime").filter{
        $0.executableURL?.path == "/Library/Input Methods/DoubaoIme.app/Contents/MacOS/DoubaoIme"
    }
    return matches.count==1 ? matches.first!.processIdentifier : nil
}
func readNum(_ obj: AudioObjectID,_ key:AudioObjectPropertySelector)->UInt32? {
    var a=AudioObjectPropertyAddress(mSelector:key,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var size:UInt32=4, num:UInt32=0
    guard AudioObjectGetPropertyData(obj,&a,0,nil,&size,&num)==noErr else {return nil}
    return num
}
func recording(_ pid:pid_t)->Bool? {
    var a=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyProcessObjectList,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var size:UInt32=0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&size)==noErr, size>0,size<65536 else{return nil}
    var objects=[AudioObjectID](repeating:0,count:Int(size)/4)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&size,&objects)==noErr else{return nil}
    for obj in objects.prefix(Int(size)/4) where readNum(obj,kAudioProcessPropertyPID)==UInt32(pid) {
        guard let n=readNum(obj,kAudioProcessPropertyIsRunningInput) else{return nil}
        if n==1{return true}
    }
    return false
}
struct Panel:Hashable {
    let id,level,width,height:Int
}
func panels(_ pid:pid_t)->Set<Panel>? {
    guard let info=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] else{return nil}
    var result=Set<Panel>()
    for d in info where d["kCGWindowOwnerPID"] as? Int32 == pid {
        guard let rect=d["kCGWindowBounds"] as? [String:Any],
           let width=rect["Width"] as? Int, let height=rect["Height"] as? Int,let level=d["kCGWindowLayer"] as? Int,
           let id=d["kCGWindowNumber"] as? Int,width>0,height>0 else{continue}
        result.insert(Panel(id:id,level:level,width:width,height:height))
    }
    return result
}
