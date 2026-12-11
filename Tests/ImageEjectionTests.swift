// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// Test-only harness. Production inventory deliberately excludes disk images.
@main struct ImageEjectionTests {
    static func main() {
        guard CommandLine.arguments.count == 3 else { fatalError("Expected fixture device and mount") }
        let device=CommandLine.arguments[1], mount=CommandLine.arguments[2]
        guard validDevice(device), device.range(of:"^disk[0-9]+\\z",options:.regularExpression) != nil,
              mount.hasPrefix("/Volumes/MountBridge-Test-"),
              let info=plist(["info","-plist",device]), info["BusProtocol"] as? String == "Disk Image",
              FileManager.default.fileExists(atPath:mount+"/fixture.txt") else { fatalError("Only disposable disk images are allowed") }
        let token=EjectCancellation()
        var attempts=0, sawBlocker=false
        let env=EjectEnvironment(snapshot:{
            if !FileManager.default.fileExists(atPath:"/dev/"+device) { return .absent }
            guard let current=plist(["info","-plist",device]), current["BusProtocol"] as? String == "Disk Image" else { return .unavailable }
            return .present(fingerprint:physicalFingerprint(current),mounts:[mount])
        },command:{timeout in
            // Validate again immediately before each test mutation.
            guard let current=plist(["info","-plist",device]), current["BusProtocol"] as? String == "Disk Image" else { return .init(code:1,text:"Fixture disappeared") }
            attempts += 1
            return run("/usr/sbin/diskutil",["eject",device],timeout:timeout)
        },blockers:{mounts,result in
            let detail=blockerSummary(mounts,result)
            sawBlocker=detail.contains("PID")
            print("BLOCKED: "+detail);fflush(stdout)
            return detail
        },wait:{token.wait($0)})
        let result=EjectEngine(maxWait:45,retryInterval:1).perform(environment:env,cancellation:token) {progress in
            print(progress.message);fflush(stdout)
        }
        precondition(result.outcome == .ejected,"\(result.outcome): \(result.message)")
        precondition(attempts >= 2 && sawBlocker,"The busy-disk path must be exercised")
        print("PASS: actual macOS busy rejection, process discovery, retry and verified eject")
    }
}
