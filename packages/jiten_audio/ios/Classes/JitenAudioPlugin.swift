import AVFoundation
import Flutter

public final class JitenAudioPlugin: NSObject, FlutterPlugin, AVAudioPlayerDelegate,
    AVSpeechSynthesizerDelegate {
    private let channel: FlutterMethodChannel
    private let session = AVAudioSession.sharedInstance()
    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var utterance: AVSpeechUtterance?
    private var currentID: String?

    private init(channel: FlutterMethodChannel) {
        self.channel = channel
        super.init()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "jiten/audio", binaryMessenger: registrar.messenger())
        let plugin = JitenAudioPlugin(channel: channel)
        registrar.addMethodCallDelegate(plugin, channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        let id = args["id"] as? String
        switch call.method {
        case "play", "speak":
            guard let id = id else { result(false); return }
            stop()
            do {
                let volume = min(max(args["volume"] as? Double ?? 1, 0), 1)
                let rate = args["rate"] as? Double ?? 1
                if call.method == "play" {
                    guard let data = (args["bytes"] as? FlutterStandardTypedData)?.data else {
                        result(false)
                        return
                    }
                    let clip = try AVAudioPlayer(data: data)
                    clip.delegate = self
                    clip.volume = Float(volume)
                    clip.enableRate = true
                    clip.rate = Float(min(max(rate, 0.5), 2))
                    clip.numberOfLoops = (args["loop"] as? Bool == true) ? -1 : 0
                    try activateSession()
                    currentID = id
                    player = clip
                    guard clip.play() else {
                        stop()
                        result(false)
                        return
                    }
                } else {
                    guard let text = args["text"] as? String, !text.isEmpty else {
                        result(false)
                        return
                    }
                    let speech = AVSpeechUtterance(string: text)
                    speech.voice = AVSpeechSynthesisVoice(language: args["lang"] as? String ?? "ja-JP")
                    speech.volume = Float(volume)
                    speech.pitchMultiplier = Float(min(max(args["pitch"] as? Double ?? 1, 0.5), 2))
                    speech.rate = min(max(Float(rate) * AVSpeechUtteranceDefaultSpeechRate,
                                          AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
                    try activateSession()
                    currentID = id
                    utterance = speech
                    synthesizer.speak(speech)
                }
                result(true)
            } catch {
                result(false)
            }
        case "stop":
            if id == nil || currentID == id { stop() }
            result(nil)
        case "volume":
            if currentID == id, let volume = args["volume"] as? Double {
                player?.volume = Float(min(max(volume, 0), 1))
            }
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func activateSession() throws {
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
    }

    private func stop() {
        let id = currentID
        currentID = nil
        player?.stop()
        player = nil
        if utterance != nil {
            utterance = nil
            synthesizer.stopSpeaking(at: .immediate)
        }
        if id != nil { try? session.setActive(false) }
    }

    private func finish(_ outcome: String) {
        guard let id = currentID else { return }
        stop()
        channel.invokeMethod("finished", arguments: ["id": id, "outcome": outcome])
    }

    public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            if self.player === player { self.finish(flag ? "ended" : "error") }
        }
    }

    public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        audioPlayerDidFinishPlaying(player, successfully: false)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            if self.utterance === utterance { self.finish("ended") }
        }
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            if self.utterance === utterance { self.finish("error") }
        }
    }
}
