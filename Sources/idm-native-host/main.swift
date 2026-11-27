// Native Messaging host for the IDM browser extension.
//
// Chrome starts this process when the extension calls
// `chrome.runtime.sendNativeMessage("com.idm.bridge", …)`, writes one framed
// JSON message to stdin and reads one framed reply from stdout. The host relays
// the request to the running app over its Unix socket, launching the app first
// if needed. Nothing else may be written to stdout: Chrome would treat it as a
// corrupt message. Diagnostics go to stderr, which Chrome logs.

import Foundation
import IDMBridge

func relay(_ request: BridgeRequest) -> BridgeReply {
    do {
        return try BridgeClient.send(request)
    } catch BridgeError.appNotRunning where request.type == .download {
        guard launchApp() else {
            return BridgeReply(accepted: false, error: "The IDM app is not installed. Run Scripts/install-browser-bridge.sh.")
        }
        // Wait for the freshly launched app to open its socket.
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 0.25)
            if let reply = try? BridgeClient.send(request) { return reply }
        }
        return BridgeReply(accepted: false, error: "The IDM app did not start in time.")
    } catch {
        return BridgeReply(accepted: false, error: error.localizedDescription)
    }
}

func launchApp() -> Bool {
    let open = Process()
    open.executableURL = URL(filePath: "/usr/bin/open")
    open.arguments = ["-b", Bridge.appBundleIdentifier]
    open.standardOutput = FileHandle.nullDevice
    open.standardError = FileHandle.nullDevice
    do {
        try open.run()
        open.waitUntilExit()
        return open.terminationStatus == 0
    } catch {
        return false
    }
}

// If Chrome or the app hangs up mid-write, fail the write instead of dying.
signal(SIGPIPE, SIG_IGN)

let input = FileHandle.standardInput
let output = FileHandle.standardOutput
do {
    while let message = try NativeMessaging.read(from: input) {
        let reply: BridgeReply
        if let request = try? JSONDecoder().decode(BridgeRequest.self, from: message) {
            reply = relay(request)
        } else {
            reply = BridgeReply(accepted: false, error: "Unreadable request.")
        }
        try NativeMessaging.write(JSONEncoder().encode(reply), to: output)
    }
} catch {
    FileHandle.standardError.write(Data("idm-native-host: \(error)\n".utf8))
    exit(1)
}
