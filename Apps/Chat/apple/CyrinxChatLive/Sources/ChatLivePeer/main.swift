// The Mac end of the live chat without its window: the same `ChatModel` and
// `LiveChatTransportClient` the Mac app uses, on the default input and output devices.
//
//   chat-live-peer [--send-text TEXT] [--speakers left|right|both] [--capture automatic|mono|stereo]
//                  [--seconds S] [--linger S] [--seed N] [--result PATH]
//   chat-live-peer --dry-run [--send-text TEXT] [--seconds S] [--result PATH]
//
// Once connected it sends TEXT through ChatModel.send, waits until that message is delivered or
// failed and one message has arrived, then stops and writes PATH (JSON: each message's envelope
// SHA-256 and delivery state; no message text). Exit 0 when this end's message was delivered and
// one arrived, 1 when not, 2 for a refused argument or audio route. Without --dry-run this plays
// and records sound: run it only at an acoustic bench you own. --dry-run joins two ends in this
// process through a simulated channel and plays nothing; PATH then gets the first end's result
// and PATH.peer.json the second's.
import Cyrinx
import CyrinxChatApp
import CyrinxChatKit
import CyrinxChatLive
import CyrinxChatLiveLink
import Foundation

struct Arguments {
    var sendText: String?
    var speakers = SpeakerRouting.both
    var capture = CaptureLayout.automatic
    var seconds = 150.0
    var linger: Double?
    var seed: UInt64?
    var result: String?
    var dryRun = false

    init(_ argv: [String]) throws {
        var index = 1
        func value() throws -> String {
            index += 1
            // An option where a value belongs is a missing value (spell such a file ./--name).
            guard index < argv.count, !argv[index].hasPrefix("--") else {
                throw UsageError("missing value for \(argv[index - 1])")
            }
            return argv[index]
        }
        while index < argv.count {
            switch argv[index] {
            case "--send-text": sendText = try value()
            case "--speakers":
                guard let parsed = SpeakerRouting(rawValue: try value()) else {
                    throw UsageError("--speakers left|right|both")
                }
                speakers = parsed
            case "--capture":
                guard let parsed = CaptureLayout(rawValue: try value()) else {
                    throw UsageError("--capture automatic|mono|stereo")
                }
                capture = parsed
            case "--seconds": seconds = try seconds(try value())
            case "--linger": linger = try seconds(try value())
            case "--seed":
                guard let parsed = UInt64(try value()), parsed != 0 else {
                    throw UsageError("--seed needs a nonzero integer")
                }
                seed = parsed
            case "--result": result = try value()
            case "--dry-run": dryRun = true
            default: throw UsageError("unknown argument \(argv[index])")
            }
            index += 1
        }
        if let sendText, sendText.utf8.count > ChatEnvelope.maxBodyLength {
            throw UsageError("--send-text is over the \(ChatEnvelope.maxBodyLength)-byte chat body limit")
        }
    }

    private func seconds(_ text: String) throws -> Double {
        guard let value = Double(text), value.isFinite, value > 0, value <= 3600 else {
            throw UsageError("durations are seconds above zero, at most 3600")
        }
        return value
    }
}

struct UsageError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("chat-live-peer: \(message)\n".utf8))
    exit(code)
}

@MainActor
func runLive(_ args: Arguments) async -> Bool {
    #if os(macOS)
        let port: CLinkPort
        do {
            port = try DeviceLiveLink.makePort(
                .init(speakers: args.speakers, capture: args.capture, seed: args.seed))
        } catch { fail("\(error)", code: 2) }
        let client = LiveChatTransportClient(port: port)
        let model = ChatModel(transport: client)
        model.start()
        do { try await client.start() } catch { fail("link start failed: \(error)", code: 2) }
        print("chat-live-peer: live, speakers \(args.speakers.rawValue)")
        let driver = LiveChatBenchDriver(
            model: model, client: client,
            options: .init(
                sendText: args.sendText, resultPath: args.result, seconds: args.seconds,
                lingerSeconds: args.linger ?? 45),
            label: "mac")
        return await driver.run()
    #else
        fail("live mode needs the Mac's audio devices; use --dry-run", code: 2)
    #endif
}

@MainActor
func runDryRun(_ args: Arguments) async -> Bool {
    let pair: JoinedLinkPair
    do { pair = try JoinedLinkPair(seed: args.seed ?? 1) } catch { fail("\(error)", code: 2) }
    let clientA = LiveChatTransportClient(port: pair.a, pumpInterval: nil)
    let clientB = LiveChatTransportClient(port: pair.b, pumpInterval: nil)
    let modelA = ChatModel(transport: clientA)
    let modelB = ChatModel(transport: clientB)
    modelA.start()
    modelB.start()
    do {
        try await clientA.start()
        try await clientB.start()
    } catch { fail("link start failed: \(error)", code: 2) }
    pair.start {
        clientA.pumpOnce()
        clientB.pumpOnce()
    }
    let driverA = LiveChatBenchDriver(
        model: modelA, client: clientA,
        options: .init(
            sendText: args.sendText ?? "hello from the Mac (dry run)", resultPath: args.result,
            seconds: args.seconds, lingerSeconds: args.linger ?? 4),
        label: "mac")
    let driverB = LiveChatBenchDriver(
        model: modelB, client: clientB,
        options: .init(
            sendText: "hello back (dry run)", resultPath: args.result.map { $0 + ".peer.json" },
            seconds: args.seconds, lingerSeconds: args.linger ?? 4),
        label: "peer")
    async let a = driverA.run()
    async let b = driverB.run()
    let (okA, okB) = await (a, b)
    print(String(format: "chat-live-peer: dry run, simulated %.1f s", pair.simulatedSeconds))
    pair.stop()
    return okA && okB
}

let arguments: Arguments
do { arguments = try Arguments(CommandLine.arguments) } catch let usage as UsageError {
    fail(usage.message, code: 2)
} catch { fail("\(error)", code: 2) }

let passed = await (arguments.dryRun ? runDryRun(arguments) : runLive(arguments))
print("chat-live-peer: result \(passed ? "PASS" : "FAIL")")
exit(passed ? 0 : 1)
