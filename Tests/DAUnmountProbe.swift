// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import DiskArbitration
@main struct DAUnmountProbe {
    static func main() {
        guard CommandLine.arguments.count==2,validDevice(CommandLine.arguments[1]),let d=diskDescription(CommandLine.arguments[1]),d["VirtualOrPhysical"] as? String=="Virtual" else {exit(2)}
        let result=unmountWithArbitration(CommandLine.arguments[1],timeout:10)
        print("code=\(result.code) timedOut=\(result.timedOut) busy=\(busyResult(result))")
        exit(result.code==0 && !result.timedOut ? 0 : busyResult(result) ? 3 : 4)
    }
}
