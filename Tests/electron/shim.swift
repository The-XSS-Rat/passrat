import Foundation
@_cdecl("passrat_fill") public func passratFill(_ site: UnsafePointer<CChar>, _ pw: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar> {
    Filler.callOnMainThread = true
    return strdup("\(Filler().fill(pid: getpid(), site: String(cString: site), password: String(cString: pw)))")
}
