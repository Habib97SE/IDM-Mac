// Benchmarks the download engine against a throttled local server, or a real URL.
//
//   swift run -c release idm-bench [--size MB] [--rate MB/s] [--connections 1,4,8,16]
//                                  [--slow-every N] [--compare-splitting] [--runs N] [--url URL]
//
// The local server caps each TCP connection at --rate, imitating servers that
// throttle per connection. --slow-every N makes every Nth connection 10x slower.
// With --runs N each configuration runs N times and the median time is reported.

import Foundation
import IDMCore
import IDMTestServer

struct Arguments {
    var sizeMB = 200
    var rateMB = 4.0
    var connections = [1, 4, 8, 16]
    var slowEvery: Int?
    var compareSplitting = false
    var runs = 1
    var url: URL?

    init() {
        var args = CommandLine.arguments.dropFirst().makeIterator()
        while let arg = args.next() {
            switch arg {
            case "--size": sizeMB = Int(args.next() ?? "") ?? sizeMB
            case "--rate": rateMB = Double(args.next() ?? "") ?? rateMB
            case "--connections": connections = (args.next() ?? "").split(separator: ",").compactMap { Int($0) }
            case "--slow-every": slowEvery = Int(args.next() ?? "")
            case "--compare-splitting": compareSplitting = true
            case "--runs": runs = max(1, Int(args.next() ?? "") ?? 1)
            case "--url": url = URL(string: args.next() ?? "")
            default:
                print("Unknown argument \(arg)")
                exit(2)
            }
        }
    }
}

let args = Arguments()
let directory = FileManager.default.temporaryDirectory.appending(path: "idm-bench-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }

var server: TestHTTPServer?
let target: URL
let size = args.sizeMB * 1_000_000
if let url = args.url {
    target = url
    print("Target: \(url)")
} else {
    let s = try TestHTTPServer(
        .init(
            fileSize: size,
            bytesPerSecondPerConnection: Int(args.rateMB * 1_000_000),
            slowConnectionEvery: args.slowEvery
        ))
    try await s.start()
    server = s
    target = s.url
    print(
        "Local server: \(args.sizeMB) MB file, \(args.rateMB) MB/s per connection"
            + (args.slowEvery.map { ", every \($0)th connection 10x slower" } ?? ""))
}

let downloader = Downloader()
let strategies: [(String, Bool)] = args.compareSplitting ? [("halving", false), ("adaptive", true)] : [("adaptive", true)]

func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
print(
    pad("conns", 7) + pad("splitting", 11) + pad("time (median, range)", 22) + pad("MB/s", 9) + pad("TCP", 6) + pad("protocol", 12)
        + "verified")

for connections in args.connections {
    for (name, adaptive) in strategies {
        let options = DownloadOptions(connections: connections, adaptiveSplitting: adaptive)
        var times: [Double] = []
        var tcp = 0
        var protocols: [String] = []
        var bytes: Int64 = 0
        var verified = server == nil ? "n/a" : "yes"
        for _ in 0..<args.runs {
            let result = try await downloader.download(from: target, to: directory, options: options)
            times.append(Double(result.duration.components.seconds) + Double(result.duration.components.attoseconds) / 1e18)
            tcp = max(tcp, result.tcpConnections)
            protocols = result.httpProtocols
            bytes = result.bytes
            if server != nil, try TestHTTPServer.firstMismatch(in: result.fileURL, size: size) != nil {
                verified = "NO — CORRUPT"
            }
            try? FileManager.default.removeItem(at: result.fileURL)
        }
        times.sort()
        let seconds = times[times.count / 2]
        let mbps = Double(bytes) / 1_000_000 / seconds
        let spread = args.runs > 1 ? String(format: " (%.1f–%.1f)", times.first!, times.last!) : ""
        print(
            pad("\(connections)", 7) + pad(name, 11) + pad(String(format: "%.2fs", seconds) + spread, 22)
                + pad(String(format: "%.1f", mbps), 9) + pad("\(tcp)", 6)
                + pad(protocols.joined(separator: ","), 12) + verified
        )
    }
}
server?.stop()
