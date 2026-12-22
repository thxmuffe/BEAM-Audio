import AVFAudio
import AVKit  // the shell shows the system's speaker list
import Foundation

/// One OS session for independent input/output bindings. Releasing the speaker
/// must not deactivate an active microphone (or the reverse).
final class IOSAudioSession {
    static let shared = IOSAudioSession()
    private let lock = NSLock()
    private var clients: [UUID: (microphone: Bool, mixing: Bool)] = [:]
    /// mixing: other apps keep playing. Broadcasting their audio needs it, and
    /// it stays on while any binding asks for it.
    func acquire(microphone: Bool, mixing: Bool = false) throws -> UUID {
        lock.lock(); defer { lock.unlock() }
        let token = UUID()
        clients[token] = (microphone, mixing)
        do { try activate() } catch { clients.removeValue(forKey: token); throw error }
        return token
    }
    /// After an interruption: the OS deactivated the session under its bindings.
    func resume() throws {
        lock.lock(); defer { lock.unlock() }
        if !clients.isEmpty { try activate() }
    }
    private func activate() throws {
        let session = AVAudioSession.sharedInstance()
        let recording = clients.values.contains { $0.microphone }
        let mixed = clients.values.contains { $0.mixing }
        // Recording uses play-and-record, which keeps the built-in speaker
        // unless Bluetooth is allowed. A2DP sends output to a Bluetooth speaker
        // in stereo and keeps the iPhone's own microphone (.allowBluetooth would
        // switch both to the 16 kHz headset profile). iOS then follows the
        // speaker connecting and disconnecting; the shell reads the new latency.
        var options: AVAudioSession.CategoryOptions = recording ? [.defaultToSpeaker, .allowBluetoothA2DP] : []
        if mixed { options.insert(.mixWithOthers) }
        try session.setCategory(recording ? .playAndRecord : .playback, mode: .default, options: options)
        do { try session.setActive(true) } catch let error as NSError
            where error.code == AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue && !recording && !mixed {
            // In the background iOS lets an app play beside the others, not
            // instead of them. The next activation in front plays alone again.
            try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
            try session.setActive(true)
        }
    }
    func release(_ token: UUID?) {
        guard let token else { return }
        lock.lock(); defer { lock.unlock() }
        clients.removeValue(forKey: token)
        // Keep the category stable while another binding is using it. Changing
        // a route/category invalidates its time mapping and requires OTP recovery.
        if clients.isEmpty { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}

// C entry points let the audio engine's iOS shell share the OS-session owner
// with other bindings. Stopping its output releases only its own token.
private final class EngineSessionToken {
    let value: UUID
    init(_ value: UUID) { self.value = value }
}
/// The app asks for permission before submitting capture. The control thread
/// can reject an unapproved request immediately and move on to other commands.
@_cdecl("ba_engine_audio_acquire")
func baEngineAudioAcquire(_ microphone: Bool, _ mixing: Bool) -> UnsafeMutableRawPointer? {
    guard !microphone || AVAudioApplication.shared.recordPermission == .granted else {
        acquireFailure.set("microphone unavailable; allow OpenSound in Settings > Privacy & Security > Microphone")
        return nil
    }
    do {
        let token = try IOSAudioSession.shared.acquire(microphone: microphone, mixing: mixing)
        return Unmanaged.passRetained(EngineSessionToken(token)).toOpaque()
    } catch {
        acquireFailure.set(plain(error, microphone: microphone))
        return nil
    }
}
/// 0, or the OS's reason why the session is still not ours.
@_cdecl("ba_engine_audio_resume")
func baEngineAudioResume() -> Int {
    do { try IOSAudioSession.shared.resume(); return 0 } catch { return (error as NSError).code }
}
/// Why the last acquire failed, in words for the person, for the shell's error.
@_cdecl("ba_engine_audio_failure")
func baEngineAudioFailure(_ buffer: UnsafeMutablePointer<CChar>, _ size: Int) {
    let text = Array(acquireFailure.get().utf8CString.prefix(size - 1)) + [0]
    text.withUnsafeBufferPointer { buffer.update(from: $0.baseAddress!, count: text.count) }
}
private final class Failure {
    private let lock = NSLock()
    private var text = ""
    func set(_ value: String) { lock.lock(); text = value; lock.unlock() }
    func get() -> String { lock.lock(); defer { lock.unlock() }; return text }
}
private let acquireFailure = Failure()
/// iOS refuses to start recording, or to take the audio from other apps, while
/// this app is in the background: the person has to open it. Anything else is
/// iOS's own words.
private func plain(_ error: Error, microphone: Bool) -> String {
    let code = AVAudioSession.ErrorCode(rawValue: (error as NSError).code)
    switch code {
    case .cannotStartRecording?, .cannotInterruptOthers?:
        return "Open OpenSound on this iPhone: iOS starts the \(microphone ? "microphone" : "speaker") only while the app is in front"
    case .insufficientPriority?:
        return "a phone call or another app is using the iPhone's audio"
    default:
        let e = error as NSError
        return "iOS would not open the \(microphone ? "microphone" : "speaker"): \(e.localizedDescription) (\(e.code))"
    }
}
@_cdecl("ba_engine_audio_release")
func baEngineAudioRelease(_ pointer: UnsafeMutableRawPointer?) {
    guard let pointer else { return }
    IOSAudioSession.shared.release(Unmanaged<EngineSessionToken>.fromOpaque(pointer).takeRetainedValue().value)
}
