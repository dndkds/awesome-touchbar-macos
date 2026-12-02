import Foundation
import AppKit
import CoreAudio
import AudioToolbox
import AVFoundation

struct NowPlayingState {
    var title: String = "Нет воспроизведения"
    var artist: String = ""
    var artwork: NSImage? = nil
    var duration: Double = 0
    var elapsed: Double = 0
    var isPlaying: Bool = false
}

final class MediaController: NSObject, AVAudioPlayerDelegate {
    var onUpdate: ((NowPlayingState) -> Void)?
    private(set) var state = NowPlayingState()

    private var localPlayer: AVAudioPlayer?
    private var localTrackTitle: String?
    private var isLocalPlaying = false
    private let sharePath = "/Volumes/SHARE"
    private let homeMusicPath = "/Volumes/SHARE/HomeMusic"

    override init() {
        super.init()
        ATBRegisterForNowPlayingNotifications()
        let center = NotificationCenter.default
        let names = [
            "kMRMediaRemoteNowPlayingInfoDidChangeNotification",
            "kMRMediaRemoteNowPlayingPlaybackQueueDidChangeNotification",
            "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification"
        ]
        for name in names {
            center.addObserver(
                self,
                selector: #selector(handleNotification),
                name: NSNotification.Name(name),
                object: nil
            )
        }
        refresh()
    }

    @objc private func handleNotification() {
        refresh()
    }

    func refresh() {
        ATBGetNowPlayingInfo { [weak self] dict in
            guard let self = self else { return }
            let rate = (dict?["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? Double) ?? 0
            let extTitle = dict?["kMRMediaRemoteNowPlayingInfoTitle"] as? String
            let extPlaying = (rate > 0.01) && (extTitle != nil && !extTitle!.isEmpty)

            if extPlaying {
                if self.isLocalPlaying {
                    self.localPlayer?.stop()
                    self.isLocalPlaying = false
                }
                var next = NowPlayingState()
                next.title = extTitle ?? "Воспроизведение"
                next.artist = (dict?["kMRMediaRemoteNowPlayingInfoArtist"] as? String) ?? ""
                next.duration = (dict?["kMRMediaRemoteNowPlayingInfoDuration"] as? Double) ?? 0
                next.elapsed = (dict?["kMRMediaRemoteNowPlayingInfoElapsedTime"] as? Double) ?? 0
                next.isPlaying = true
                if let artData = dict?["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data {
                    next.artwork = NSImage(data: artData)
                }
                self.state = next
                self.onUpdate?(next)
                return
            }

            var next = NowPlayingState()
            if let lp = self.localPlayer, self.isLocalPlaying || lp.currentTime > 0 {
                next.title = self.localTrackTitle ?? "HomeMusic"
                next.artist = "HomeMusic"
                next.duration = lp.duration
                next.elapsed = lp.currentTime
                next.isPlaying = self.isLocalPlaying
            } else if !FileManager.default.fileExists(atPath: self.sharePath) {
                next.title = "Подключите диск"
            } else {
                next.title = "HomeMusic (Play)"
            }
            self.state = next
            self.onUpdate?(next)
        }
    }

    private func playRandomLocalTrack() {
        guard FileManager.default.fileExists(atPath: sharePath),
              FileManager.default.fileExists(atPath: homeMusicPath),
              let enumerator = FileManager.default.enumerator(atPath: homeMusicPath) else {
            refresh()
            return
        }
        var mp3s: [String] = []
        while let file = enumerator.nextObject() as? String {
            if file.lowercased().hasSuffix(".mp3") && !file.hasPrefix("._") && !file.contains("/._") {
                mp3s.append("\(homeMusicPath)/\(file)")
            }
        }
        guard let picked = mp3s.randomElement() else {
            refresh()
            return
        }
        let url = URL(fileURLWithPath: picked)
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            player.play()
            self.localPlayer = player
            self.localTrackTitle = url.deletingPathExtension().lastPathComponent
            self.isLocalPlaying = true
            refresh()
        } catch {
            refresh()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if flag {
            playRandomLocalTrack()
        }
    }

    func togglePlayPause() {
        if state.isPlaying && localPlayer == nil {
            ATBSendMediaCommand(.togglePlayPause)
            return
        }
        if let lp = localPlayer {
            if isLocalPlaying {
                lp.pause()
                isLocalPlaying = false
            } else {
                lp.play()
                isLocalPlaying = true
            }
            refresh()
        } else {
            playRandomLocalTrack()
        }
    }

    func stop() {
        if let lp = localPlayer {
            lp.stop()
            lp.currentTime = 0
            localPlayer = nil
            localTrackTitle = nil
            isLocalPlaying = false
            refresh()
        } else {
            ATBSendMediaCommand(.stop)
        }
    }

    func next() {
        if localPlayer != nil || !state.isPlaying {
            playRandomLocalTrack()
        } else {
            ATBSendMediaCommand(.nextTrack)
        }
    }

    func previous() {
        if localPlayer != nil {
            playRandomLocalTrack()
        } else {
            ATBSendMediaCommand(.previousTrack)
        }
    }

    func seek(to seconds: Double) { ATBSetElapsedTime(max(0, seconds)) }
    func skip(by delta: Double) {
        let target = max(0, min(state.duration > 0 ? state.duration : state.elapsed + delta, state.elapsed + delta))
        ATBSetElapsedTime(target)
    }
}

enum SystemAudio {
    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        return status == noErr ? deviceID : nil
    }

    static func getVolume() -> Float {
        guard let dev = defaultOutputDeviceID() else { return 0.5 }
        var vol: Float32 = 0.5
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &vol) == noErr {
            return vol
        }
        return 0.5
    }

    static func setVolume(_ volume: Float) {
        guard let dev = defaultOutputDeviceID() else { return }
        var vol = max(0.0, min(1.0, volume))
        let size = UInt32(MemoryLayout<Float32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &vol)
    }

    static func isMuted() -> Bool {
        guard let dev = defaultOutputDeviceID() else { return false }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &muted) == noErr {
            return muted != 0
        }
        return false
    }

    static func toggleMute() {
        guard let dev = defaultOutputDeviceID() else { return }
        var muted: UInt32 = isMuted() ? 0 : 1
        let size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &muted)
    }
}
