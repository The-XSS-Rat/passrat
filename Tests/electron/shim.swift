import Foundation
@_cdecl("passrat_fill") public func passratFill(_ site: UnsafePointer<CChar>, _ pw: UnsafePointer<CChar>, _ mark: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar> {
    Filler.callOnMainThread = true
    let mark = String(cString: mark)
    if !mark.isEmpty { return strdup("\(Filler().fill(pid: getpid(), site: String(cString: site), newPassword: String(cString: pw), mark: mark))") }
    return strdup("\(Filler().fill(pid: getpid(), site: String(cString: site), password: String(cString: pw)))")
}
