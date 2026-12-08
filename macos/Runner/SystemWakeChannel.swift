import AppKit
import FlutterMacOS

/// Back on the same network macOS raises no network event, yet the Core's
/// QUIC and WireGuard sockets may have died during the sleep.
final class SystemWakeChannel {
    private static var instance: SystemWakeChannel?

    private let channel: FlutterMethodChannel
    private var sleptAt: Date?
    private var observers: [NSObjectProtocol] = []

    static func register(messenger: FlutterBinaryMessenger) {
        instance = SystemWakeChannel(messenger: messenger)
    }

    private init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(
            name: "com.layoute.flash/system_wake", binaryMessenger: messenger)
        let center = NSWorkspace.shared.notificationCenter
        observers.append(
            center.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.sleptAt = Date()
            })
        observers.append(
            center.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.didWake()
            })
    }

    deinit {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    }

    private func didWake() {
        var arguments: [String: Any] = [:]
        if let sleptAt {
            arguments["sleptMs"] = Int(Date().timeIntervalSince(sleptAt) * 1000)
        }
        sleptAt = nil
        channel.invokeMethod("didWake", arguments: arguments)
    }
}
