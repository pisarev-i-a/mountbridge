// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

#if !HELPER_TEST
@main struct Helper {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        guard getuid() == 0 else {
            fputs("Root service only\n", stderr)
            exit(1)
        }
        umask(0o077)

        let fm = FileManager.default
        do {
            try fm.createDirectory(
                atPath: "/var/run/local.mountbridge",
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o755]
            )
        } catch {
            var st = stat()
            guard lstat("/var/run/local.mountbridge", &st) == 0,
                  st.st_uid == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  (st.st_mode & 0o022) == 0 else {
                exit(2)
            }
        }

        // Stage and verify SMAppService payload tools into root-owned storage before serving IPC.
        _ = stageVerifiedHelperToolsIfNeeded()

        // launchd owns singleton lifetime; no untrusted directory is used.
        unlink(socketPath)
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { exit(3) }
        _ = fcntl(server, F_SETFD, FD_CLOEXEC)

        var address = socketAddress()
        guard withAddress(&address, { Darwin.bind(server, $0, $1) }) == 0 else { exit(4) }
        chmod(socketPath, 0o666)
        guard listen(server, 16) == 0 else { exit(5) }

        let clientQueue = DispatchQueue(label: "io.github.mountbridge.helper.clients", attributes: .concurrent)
        let maxConcurrentClients = DispatchSemaphore(value: 8)

        while true {
            let client = accept(server, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                exit(6)
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)

            if maxConcurrentClients.wait(timeout: .now() + 10) == .timedOut {
                close(client)
                continue
            }

            clientQueue.async {
                defer {
                    close(client)
                    maxConcurrentClients.signal()
                }
                autoreleasepool {
                    setSocketTimeout(client, 5)
                    guard let peer = verifyHelperPeer(fd: client, allowAdHocTestPath: false) else {
                        return
                    }
                    guard let data = receiveLine(client, limit: 8192, totalTimeout: 5.0),
                          let request = try? JSONDecoder().decode(Request.self, from: data) else {
                        return
                    }
                    setSocketTimeout(client, 15)
                    let reply = withNTFSOperationLock(request.action) {
                        handle(request, peer)
                    }
                    if let encoded = try? JSONEncoder().encode(reply) {
                        _ = sendData(encoded + Data([10]), client)
                    }
                }
            }
        }
    }
}
#endif
