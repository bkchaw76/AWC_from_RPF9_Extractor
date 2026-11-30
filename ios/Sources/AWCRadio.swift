import LNPopupUI
import SwiftUI
import UIKit
import AVKit
import MediaPlayer
import Security

import MediaToolbox
import AudioToolbox

// Score-only meter. Audio callback never publishes SwiftUI state.
final class ScoreMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var levels: [Float] = [0,0,0,0,0]
    private var format = AudioStreamBasicDescription()
    private var low: Float = 0
    private var mid: Float = 0
    private var high: Float = 0
    private var upper: Float = 0
    private var d: Float = 0
    private var a: Float = 0
    private var b: Float = 0
    private var c: Float = 0
    func prepare(_ f: AudioStreamBasicDescription) {
        format = f
        let rate = max(1, f.mSampleRate)
        a = Float(1 - exp(-2 * Double.pi * 180 / rate))
        b = Float(1 - exp(-2 * Double.pi * 900 / rate))
        c = Float(1 - exp(-2 * Double.pi * 4000 / rate))
        d = Float(1 - exp(-2 * Double.pi * 8000 / rate))
        low = 0; mid = 0; high = 0; upper = 0
    }
    func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard frames > 0, format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard let buffer = buffers.first, let raw = buffer.mData else { return }
        let stride = max(1, Int(buffer.mNumberChannels))
        let count = min(frames, Int(buffer.mDataByteSize) / (4 * stride))
        guard count > 0 else { return }
        let samples = raw.assumingMemoryBound(to: Float.self)
        var e0: Float = 0, e1: Float = 0, e2: Float = 0, e3: Float = 0, e4: Float = 0
        for i in 0..<count {
            let x = samples[i * stride]
            low += a * (x - low); mid += b * (x - mid); high += c * (x - high); upper += d * (x - upper)
            let y = mid - low, z = high - mid, w = upper - high, v = x - upper
            e0 += low * low; e1 += y * y; e2 += z * z; e3 += w * w; e4 += v * v
        }
        guard lock.try() else { return }
        let n = Float(count)
        levels[0] = max(min(1, sqrt(e0/n)*5), levels[0]*0.65)
        levels[1] = max(min(1, sqrt(e1/n)*7), levels[1]*0.65)
        levels[2] = max(min(1, sqrt(e2/n)*9), levels[2]*0.65)
        levels[3] = max(min(1, sqrt(e3/n)*12), levels[3]*0.65)
        levels[4] = max(min(1, sqrt(e4/n)*16), levels[4]*0.65)
        lock.unlock()
    }
    func snapshot() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return levels
    }
    func makeTap() -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, info, storage in
                if let info { _ = Unmanaged<ScoreMeter>.fromOpaque(info).retain() }
                storage.pointee = info
            },
            finalize: { tap in
                Unmanaged<ScoreMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                Unmanaged<ScoreMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, outFrames, outFlags in
                let result = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, outFlags, nil, outFrames)
                if result == noErr {
                    Unmanaged<ScoreMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().process(buffers, frames: Int(outFrames.pointee))
                }
            })
        var tap: Unmanaged<MTAudioProcessingTap>?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr else { return nil }
        return tap?.takeRetainedValue()
    }
}
struct ScoreMeterBars: View {
    let meter: ScoreMeter
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0/30.0)) { _ in
            let values = meter.snapshot()
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<5) { i in
                    Capsule().frame(width: 3, height: 3 + CGFloat(values[i]) * 15)
                }
            }.frame(width: 25, height: 20)
        }
    }
}

struct ScoreTrack: Codable, Identifiable {
    let id: String
    let title: String
    let category: String
    let collection: String
    let duration: Double
}
struct ScoreCatalog: Codable { let tracks: [ScoreTrack] }
struct Station: Codable, Identifiable {
    let name: String
    var id: String { name }
}
struct RadioShow: Codable, Identifiable {
    let name: String
    let episodes: [ShowEpisode]
    var id: String { name }
}
struct ShowEpisode: Codable, Identifiable {
    let id: Int
    let title: String
    let duration: Double
}
struct NextSong: Codable { let title: String?; let artist: String? }
struct Now: Codable {
    let kind: String?
    var isMusic: Bool { ["song","music","track"].contains((kind ?? "song").lowercased()) }
    var displayTitle: String? { if isMusic { return title }; switch (kind ?? "").lowercased() { case "talk": return "Talk"; case "ad","ads","advertisement": return "Advertisement"; case "jingle","jingles": return "Station jingle"; case "dj","voice","voiceover": return "DJ voice-over"; case "news": return "News"; default: return kind?.replacingOccurrences(of:"_",with:" ").capitalized } }
    var displayArtist: String? { isMusic ? artist : nil }
    let start: Double?
    let end: Double?
    let next_song: NextSong?
    let title: String?
    let artist: String?
    let artwork: String?
}
@MainActor final class Radio: ObservableObject {
    @AppStorage("local") var local = "http://192.168.8.8:8088"
    @AppStorage("remote") var remote = "https://radio.jdemak.com"
    @AppStorage("user") var user = "awcradio"
    @AppStorage("codec") var codec = "mp3"
    @AppStorage("rate") var rate = 128
    @Published var password = ""
    @Published var djBoost = false
    @Published var djAvailable = false
    @Published var djMessage = "Reading server setting…"
    @Published var stations: [Station] = []
    @Published var shows: [RadioShow] = []
    @Published var showLogos: [String:UIImage] = [:]
    @Published var episode: ShowEpisode?
    @Published var episodePosition: Double = 0
    @Published var episodeLoading = false
    private var restoringEpisode = false
    private var episodeObserver: Any?
    private var episodeEndObserver: NSObjectProtocol?
    private var episodePositions: [String:Double] = UserDefaults.standard.dictionary(forKey:"episodePositions") as? [String:Double] ?? [:]
    private var showEpisodes: [String:Int] = UserDefaults.standard.dictionary(forKey:"showEpisodes") as? [String:Int] ?? [:]
    private func episodeKey(_ show:String,_ id:Int) -> String { "\(show)/\(id)" }
    func savedPosition(_ show:RadioShow,_ item:ShowEpisode) -> Double { episodePositions[episodeKey(show.name,item.id)] ?? 0 }
    func preferredEpisode(_ show:RadioShow) -> ShowEpisode? { show.episodes.first(where:{$0.id == showEpisodes[show.name]}) ?? show.episodes.first }
    private func saveEpisodePosition() {
        guard !restoringEpisode, let episode, let name = selected?.name else { return }
        let pos = player?.currentTime().seconds ?? episodePosition
        guard pos.isFinite, pos >= 0 else { return }
        episodePositions[episodeKey(name,episode.id)] = pos
        UserDefaults.standard.set(episodePositions,forKey:"episodePositions")
    }
    private func detachEpisodeObservers() {
        if let observer = episodeObserver { player?.removeTimeObserver(observer); episodeObserver = nil }
        if let observer = episodeEndObserver { NotificationCenter.default.removeObserver(observer); episodeEndObserver = nil }
        restoringEpisode = false
    }
    @Published var showsStatus = "Loading shows…"
    func loadShows() async {
        guard let u = url(base,"/api/podcasts") else { showsStatus = "Connect to server first"; return }
        do { shows = try JSONDecoder().decode([RadioShow].self,from:try await data(u)); showsStatus = shows.isEmpty ? "No shows available" : ""; let root = base; for show in shows { if let u = url(root,"/api/logo/"+(show.name.addingPercentEncoding(withAllowedCharacters:.alphanumerics) ?? "")), let d = try? await data(u), let image = UIImage(data:d), base == root { showLogos[show.name] = image } } } catch { showsStatus = "Unable to load shows" }
    }
    @Published var scoreTracks: [ScoreTrack] = []
    @Published var scoreStatus = "Loading score…"
    @Published var scoreTrack: ScoreTrack?
    @Published var scorePosition: Double = 0
    private var scoreQueue: [ScoreTrack] = []
    private var scoreIndex = 0
    func loadScore() async {
        guard let u = url(base,"/api/score/catalog") else { scoreStatus = "Connect to server first"; return }
        do { scoreTracks = try JSONDecoder().decode(ScoreCatalog.self,from:try await data(u)).tracks; scoreStatus = scoreTracks.isEmpty ? "No tracks" : "" }
        catch { scoreStatus = "Unable to load score" }
    }
    func startScore(_ tracks: [ScoreTrack], at index: Int = 0) {
        guard tracks.indices.contains(index) else { return }
        scoreQueue = tracks; scoreIndex = index; playScore(tracks[index])
    }
    private func updateScoreInfo() {
        guard let track = scoreTrack else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle:track.title, MPMediaItemPropertyArtist:track.collection,
            MPMediaItemPropertyPlaybackDuration:track.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime:scorePosition,
            MPNowPlayingInfoPropertyPlaybackRate:playing ? 1.0 : 0.0]
    }
    func seekScore(_ position: Double) {
        guard let track = scoreTrack else { return }
        scorePosition = min(track.duration,max(0,position))
        player?.seek(to:CMTime(seconds:scorePosition,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero)
        updateScoreInfo()
    }
    private(set) var scoreMeter = ScoreMeter()
    private func playScore(_ track: ScoreTrack) {
        guard let u = url(base,"/api/score/stream/"+track.id) else { return }
        saveEpisodePosition(); detachEpisodeObservers()
        recovery?.cancel(); recovery = nil; watchdog?.cancel(); poll?.cancel(); revision += 1
        observation = nil; player?.pause(); episode = nil
        scoreTrack = track; scorePosition = 0; selected = Station(name:"Score")
        art = nil; artURL = nil; health = 0
        let next = scoreQueue.indices.contains(scoreIndex+1) ? scoreQueue[scoreIndex+1] : nil
        now = Now(kind:"song",start:nil,end:nil,next_song:next.map { NextSong(title:$0.title,artist:$0.collection) },title:track.title,artist:track.collection,artwork:nil)
        try? AVAudioSession.sharedInstance().setCategory(.playback,mode:.default)
        try? AVAudioSession.sharedInstance().setActive(true)
        let asset = AVURLAsset(url:u,options:["AVURLAssetHTTPHeaderFieldsKey":headers(u)])
        let item = AVPlayerItem(asset:asset)
        let p = AVPlayer(playerItem:item)
        scoreMeter = ScoreMeter()
        let meter = scoreMeter
        player = p; playing = true; status = "Playing"
        let token = revision
        Task { @MainActor [weak self] in
            guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first,
                  let self, self.revision == token, let tap = meter.makeTap() else { return }
            let parameters = AVMutableAudioMixInputParameters(track: audioTrack)
            parameters.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            item.audioMix = mix
        }
        episodeEndObserver = NotificationCenter.default.addObserver(forName:.AVPlayerItemDidPlayToEndTime,object:p.currentItem,queue:.main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.revision == token else { return }
                if self.scoreQueue.indices.contains(self.scoreIndex+1) { self.step(1) }
                else { self.playing = false; self.scorePosition = track.duration; self.updateScoreInfo() }
            }
        }
        p.play(); updateScoreInfo()
    }
    @Published var selected: Station?
    @Published var now: Now?
    @Published var art: UIImage?
    @Published var status = "Offline"
    @Published var playing = false
    @Published var base = ""
    @Published var logos: [String:UIImage] = [:]
    private var player: AVPlayer?
    @Published var health = 0
    @Published var healthDetail = "Offline"
    @Published var streamRoute = "Not connected"
    @Published var streamServer = ""
    var streamDiagnostics: String {
        healthDetail + "\nFormat: " + codec.uppercased() + "\nBitrate: " + String(rate) + " kbps" + "\n\nConnection: " + streamRoute + (streamServer.isEmpty ? "" : "\nServer: " + streamServer)
    }
    private var recovery: Task<Void,Never>?
    private var lastRecovery = Date.distantPast
    private var watchdog: Task<Void,Never>?
    private var healthySince: Date?
    private var lastAdvance = Date()
    private var lastPosition = -1.0
    func checkHealth() {
        if scoreTrack != nil { let pos = player?.currentTime().seconds ?? 0; if pos.isFinite { scorePosition = max(0,pos) }; if player?.currentItem?.status == .failed { playing = false; status = "Score playback failed" }; updateScoreInfo(); return }
        if let episode { if restoringEpisode { return }; let position = player?.currentTime().seconds ?? 0; if position.isFinite { episodePosition = max(0,position) }; episodeLoading = player?.timeControlStatus == .waitingToPlayAtSpecifiedRate || player?.currentItem?.status == .unknown; if episodePosition >= episode.duration - 0.2 && episode.duration > 0 && !episodeLoading { playing = false }; return }
        let t = Date(); let pos = player?.currentTime().seconds ?? 0
        if pos.isFinite && pos != lastPosition { lastPosition = pos; lastAdvance = t }
        let item = player?.currentItem
        let buffer = item?.loadedTimeRanges.map { max(0,CMTimeRangeGetEnd($0.timeRangeValue).seconds-pos) }.max() ?? 0
        let raw = !playing || player == nil || item?.status == .failed ? 0 : player?.timeControlStatus == .waitingToPlayAtSpecifiedRate || t.timeIntervalSince(lastAdvance)>2.5 ? 1 : item?.isPlaybackLikelyToKeepUp != true || buffer < 0.5 ? 2 : 3
        if raw == 3 { if healthySince == nil { healthySince=t }; if t.timeIntervalSince(healthySince ?? t)>=5 { health=3 } else if health==0 { health=2 } } else { healthySince=nil;health=raw }
        if playing, player != nil, (item?.status == .failed || t.timeIntervalSince(lastAdvance) >= 6), recovery == nil, t.timeIntervalSince(lastRecovery) >= 10 { recoverStream() }
        healthDetail = ["Offline","Buffering or stalled","Low buffer or recovering","Healthy"][health]+"\nBuffered: "+String(format:"%.1f s",buffer)
    }
    private func recoverStream() {
        guard playing, let station = selected, recovery == nil else { return }
        let token = revision
        let oldBase = base
        let candidates = oldBase == local ? [remote, local] : [local, remote]
        lastRecovery = Date()
        status = "Reconnecting"
        recovery = Task { [weak self] in
            guard let self else { return }
            defer { if self.revision == token { self.recovery = nil } }
            for root in candidates {
                guard !Task.isCancelled, self.playing, self.revision == token else { return }
                guard let endpoint = self.url(root,"/api/stations"), let d = try? await self.data(endpoint), let list = try? JSONDecoder().decode([Station].self,from:d), list.contains(where:{$0.name == station.name}) else { continue }
                guard !Task.isCancelled, self.playing, self.revision == token else { return }
                self.recovery = nil
                self.base = root
                self.play(station)
                return
            }
        }
    }
    private var observation: NSKeyValueObservation?
    private var poll: Task<Void,Never>?
    private var revision = 0
    private var artURL: URL?
    init() {
        let q: [String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"AWCRadio",kSecAttrAccount as String:"server",kSecReturnData as String:true]
        var result: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary,&result) == errSecSuccess, let data = result as? Data { password = String(decoding:data,as:UTF8.self) }
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        commands.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        commands.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.step(1) }; return .success }
        commands.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.step(-1) }; return .success }
    }
    func savePassword() {
        let q: [String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"AWCRadio",kSecAttrAccount as String:"server"]
        SecItemDelete(q as CFDictionary)
        var entry = q
        entry[kSecValueData as String] = Data(password.utf8)
        SecItemAdd(entry as CFDictionary,nil)
    }
    func url(_ root:String,_ path:String) -> URL? { URL(string:root.trimmingCharacters(in:CharacterSet(charactersIn:"/"))+path) }
    func headers(_ u:URL) -> [String:String] {
        guard u.scheme == "https", u.host == URL(string:remote)?.host, !password.isEmpty else { return [:] }
        return ["Authorization":"Basic "+Data((user+":"+password).utf8).base64EncodedString()]
    }
    func data(_ u:URL) async throws -> Data {
        var req = URLRequest(url:u,timeoutInterval:5)
        for (k,v) in headers(u) { req.setValue(v,forHTTPHeaderField:k) }
        let (d,r) = try await URLSession.shared.data(for:req)
        guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return d
    }
    func loadDJ() async {
        djAvailable = false
        guard let u = url(base,"/api/settings") else { djMessage = "Connect to server first"; return }
        do {
            let d = try await data(u)
            guard let obj = try JSONSerialization.jsonObject(with:d) as? [String:Any], let gain = obj["dj_gain_db"] as? Int else { throw URLError(.cannotParseResponse) }
            djBoost = gain == 4; djAvailable = true; djMessage = "Shared server setting · applies to all listeners"
        } catch { djMessage = "DJ boost unavailable on server" }
    }
    func setDJ(_ enabled:Bool) async {
        guard djAvailable, let u = url(base,"/api/settings/dj-gain?gain_db="+(enabled ? "4":"0")) else { return }
        djAvailable = false
        do {
            var req = URLRequest(url:u,timeoutInterval:5)
            req.httpMethod = "POST"; req.setValue(base.trimmingCharacters(in:CharacterSet(charactersIn:"/")),forHTTPHeaderField:"Origin")
            for (k,v) in headers(u) { req.setValue(v,forHTTPHeaderField:k) }
            let (d,response) = try await URLSession.shared.data(for:req)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let obj = try JSONSerialization.jsonObject(with:d) as? [String:Any], let gain = obj["dj_gain_db"] as? Int else { throw URLError(.badServerResponse) }
            djBoost = gain == 4; djAvailable = true; djMessage = djBoost ? "DJ boost enabled (+4 dB)" : "DJ boost off"
        } catch { djMessage = "Update failed; reopen settings to retry" }
    }
    func connect() async {
        status = "Connecting"
        for root in [local,remote] {
            guard let u = url(root,"/api/stations") else { continue }
            if let d = try? await data(u), let list = try? JSONDecoder().decode([Station].self,from:d), !list.isEmpty {
                base = root; stations = list; status = "Ready"; logos = [:];
                if selected == nil, let last = UserDefaults.standard.string(forKey:"lastRadioStation") { selected = list.first(where: { $0.name == last }) }
                Task { for station in list { guard self.base == root else { return }; if let u = self.url(root,"/api/logo/"+(station.name.addingPercentEncoding(withAllowedCharacters:.alphanumerics) ?? "")), let d = try? await self.data(u), let image = UIImage(data:d), self.base == root { self.logos[station.name] = image } } }; return
            }
        }
        status = "Server unavailable"
    }
    func path(_ s:Station) -> String {
        "/api/stations/"+(s.name.addingPercentEncoding(withAllowedCharacters:.alphanumerics) ?? "")
    }
    func play(_ s:Station) {
        guard let u = url(base,path(s)+"/stream?codec="+codec+"&bitrate="+String(rate)) else { return }
        saveEpisodePosition(); detachEpisodeObservers(); scoreTrack = nil
        streamRoute = base == local ? "Local streaming" : base == remote ? "Remote streaming" : "Unknown connection"
        streamServer = u.host.map { host in host + (u.port.map { ":\($0)" } ?? "") } ?? ""
        recovery?.cancel(); recovery = nil
        watchdog?.cancel()
        let retainArtwork = episode == nil && selected?.name == s.name
        revision += 1; episode = nil; selected = s
        if !retainArtwork { now = nil; art = nil; artURL = nil }
        UserDefaults.standard.set(s.name, forKey:"lastRadioStation")
        poll?.cancel(); player?.pause()
        do { try AVAudioSession.sharedInstance().setCategory(.playback,mode:.default); try AVAudioSession.sharedInstance().setActive(true) } catch { status = error.localizedDescription }
        let asset = AVURLAsset(url:u,options:["AVURLAssetHTTPHeaderFieldsKey":headers(u)])
        let p = AVPlayer(playerItem:AVPlayerItem(asset:asset))
        player = p; playing = true; status = "Buffering"; health=0;healthySince=nil;lastPosition = -1;lastAdvance=Date()
        observation = p.observe(\.timeControlStatus,options:[.initial,.new]) { [weak self] p,_ in
            let state = p.timeControlStatus
            Task { @MainActor in guard let self, self.player === p else { return }; self.status = state == .playing ? "LIVE" : state == .waitingToPlayAtSpecifiedRate ? "Buffering" : "Paused" }
        }
        p.play()
        let token = revision
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds:1_000_000_000)
                guard !Task.isCancelled, let self, self.revision == token else { return }
                self.checkHealth()
            }
        }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh(token)
                try? await Task.sleep(nanoseconds:5_000_000_000)
            }
        }
    }
    func refresh(_ token:Int) async {
        guard token == revision, let s = selected else { return }
        if let u = url(base,path(s)+"/now"), let d = try? await data(u), let n = try? JSONDecoder().decode(Now.self,from:d), token == revision { now = n }
        guard token == revision else { return }
        let logo = "/api/logo/"+(s.name.addingPercentEncoding(withAllowedCharacters:.alphanumerics) ?? "")
        let target = (now?.isMusic ?? false) ? (now?.artwork ?? logo) : logo
        if let u = url(base,target), u != artURL {
            let d = try? await data(u)
            guard token == revision else { return }
            if let d, let image = UIImage(data:d) { art = image; artURL = u }
            else {
                art = logos[s.name]; artURL = nil
                if let fallback = url(base,logo), let d = try? await data(fallback), token == revision { art = UIImage(data:d) ?? logos[s.name] }
            }
        }
        guard token == revision else { return }
        var info:[String:Any] = [MPMediaItemPropertyTitle:now?.displayTitle ?? s.name,MPMediaItemPropertyArtist:now?.displayArtist ?? "",MPMediaItemPropertyAlbumTitle:s.name,MPNowPlayingInfoPropertyIsLiveStream:true,MPNowPlayingInfoPropertyPlaybackRate:playing ? 1.0 : 0.0]
        if let art { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize:art.size){_ in art} }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func pause() { saveEpisodePosition(); recovery?.cancel(); recovery = nil; watchdog?.cancel(); player?.pause(); playing = false; status = "Paused"; if scoreTrack != nil { updateScoreInfo() } }
    func resume() { if let track = scoreTrack { if scorePosition >= track.duration - 0.2 { seekScore(0) }; player?.play(); playing = true; status = "Playing"; updateScoreInfo(); return }; if episode != nil { if let episode, episodePosition >= episode.duration - 0.2 { player?.seek(to:.zero); episodePosition = 0 }; if !restoringEpisode { player?.play() }; playing = true; status = "Playing" } else if let selected { play(selected) } }
    func playEpisode(_ show: RadioShow, _ item: ShowEpisode) {
        guard let u = url(base,"/api/podcasts/"+(show.name.addingPercentEncoding(withAllowedCharacters:.alphanumerics) ?? "")+"/\(item.id)/audio") else { return }
        saveEpisodePosition(); detachEpisodeObservers(); scoreTrack = nil
        recovery?.cancel(); recovery = nil; watchdog?.cancel(); poll?.cancel(); revision += 1
        observation = nil; player?.pause()
        selected = Station(name:show.name); episode = item; episodePosition = savedPosition(show,item); episodeLoading = true
        showEpisodes[show.name] = item.id; UserDefaults.standard.set(showEpisodes,forKey:"showEpisodes")
        now = Now(kind:"song",start:nil,end:nil,next_song:nil,title:item.title,artist:show.name,artwork:nil)
        art = showLogos[show.name]; artURL = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback,mode:.default)
        try? AVAudioSession.sharedInstance().setActive(true)
        let asset = AVURLAsset(url:u,options:["AVURLAssetHTTPHeaderFieldsKey":headers(u)])
        let p = AVPlayer(playerItem:AVPlayerItem(asset:asset))
        player = p; playing = true; status = "Playing"; health = 0
        let token = revision
        let resumeAt = episodePosition >= item.duration - 1 ? 0 : episodePosition
        restoringEpisode = resumeAt > 0
        episodePosition = resumeAt
        episodeObserver = p.addPeriodicTimeObserver(forInterval:CMTime(seconds:1,preferredTimescale:600),queue:.main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.revision == token, !self.restoringEpisode else { return }
                self.checkHealth(); self.saveEpisodePosition()
            }
        }
        episodeEndObserver = NotificationCenter.default.addObserver(forName:.AVPlayerItemDidPlayToEndTime,object:p.currentItem,queue:.main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.revision == token else { return }
                self.playing = false; self.episodeLoading = false; self.episodePosition = item.duration
                self.episodePositions[self.episodeKey(show.name,item.id)] = item.duration
                if let i = show.episodes.firstIndex(where:{$0.id == item.id}), show.episodes.indices.contains(i+1) { self.showEpisodes[show.name] = show.episodes[i+1].id }
                UserDefaults.standard.set(self.episodePositions,forKey:"episodePositions")
                UserDefaults.standard.set(self.showEpisodes,forKey:"showEpisodes")
            }
        }
        if restoringEpisode {
            p.seek(to:CMTime(seconds:resumeAt,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.revision == token else { return }
                    self.restoringEpisode = false
                    if self.playing { self.player?.play() }
                }
            }
        } else { p.play() }
        var info: [String:Any] = [MPMediaItemPropertyTitle:item.title,MPMediaItemPropertyArtist:show.name,MPMediaItemPropertyPlaybackDuration:item.duration,MPNowPlayingInfoPropertyPlaybackRate:1.0]
        if let art { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize:art.size){_ in art} }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    func step(_ delta:Int) { if scoreTrack != nil { let i = scoreIndex + delta; if scoreQueue.indices.contains(i) { scoreIndex = i; playScore(scoreQueue[i]) }; return }; if let episode, let show = shows.first(where:{$0.name == selected?.name}), let i = show.episodes.firstIndex(where:{$0.id == episode.id}) { let j = i+delta; if show.episodes.indices.contains(j) { playEpisode(show,show.episodes[j]) }; return }; guard !stations.isEmpty else { return }; let i = stations.firstIndex(where:{$0.name == selected?.name}) ?? 0; play(stations[(i+delta+stations.count)%stations.count]) }
}
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context:Context) -> AVRoutePickerView { let v = AVRoutePickerView(); v.tintColor = .white; v.activeTintColor = .systemOrange; return v }
    func updateUIView(_ uiView:AVRoutePickerView,context:Context) {}
}
private struct RadioGlass: ViewModifier {
    var radius: CGFloat
    var tint: Color
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(tint).interactive(), in: .rect(cornerRadius: radius))
        } else {
            content.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius))
        }
    }
}
private struct MiniPlayerGlass: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.clear.interactive(), in: .capsule)
        } else {
            content.background(Color.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.15)))
        }
    }
}
struct ContentView: View {
    @StateObject private var r = Radio()
    @AppStorage("appearance") private var appearance = "system"
    @Environment(\.colorScheme) private var systemScheme
    private var chosenScheme: ColorScheme? { appearance == "light" ? .light : appearance == "dark" ? .dark : nil }
    private var dark: Bool { (chosenScheme ?? systemScheme) == .dark }
    @State private var settings = false
    @State private var mainTab = "Radio"
    @State private var expanded = false
    private func settle(_ open: Bool) { expanded = open }
    private var playerScreen: some View {
        GeometryReader { geo in
            Group {
                if UIDevice.current.userInterfaceIdiom == .pad {
                    tabletExpandedPlayer(width: geo.size.width, height: geo.size.height)
                } else {
                    expandedPlayer(width: geo.size.width, height: geo.size.height, topInset: geo.safeAreaInsets.top)
                }
            }
            .background { artworkGradient.ignoresSafeArea() }
        }
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .alert("Stream health",isPresented:$diagnostics){Button("OK",role:.cancel){}} message:{Text(r.streamDiagnostics)}
        .confirmationDialog("Sleep timer",isPresented:$sleepMenu){ sleepOptions }
    }
    @ViewBuilder private var sleepOptions: some View {
        ForEach([0,15,30,60,90],id:\.self){minutes in Button(minutes==0 ? "Off":"\(minutes) minutes"){sleepTask?.cancel();sleepDeadline=nil;if minutes>0 {sleepDeadline=Date().addingTimeInterval(Double(minutes)*60);sleepTask=Task {try? await Task.sleep(nanoseconds:UInt64(minutes)*60_000_000_000);if !Task.isCancelled {r.pause();sleepDeadline=nil}}}}}
    }
    @State private var selectedShow: RadioShow?
    @State private var reverseEpisodes = false
    @State private var search = ""
    @State private var sleepMenu = false
    @State private var diagnostics = false
    private var healthColor: Color { [Color.gray,Color.red,Color.yellow,Color.green][r.health] }
    @State private var sleepTask: Task<Void,Never>?
    @State private var sleepDeadline: Date?
    private func sleepLabel(at now: Date) -> String {
        guard let deadline = sleepDeadline else { return "Sleep timer" }
        let remaining = max(0, Int(ceil(deadline.timeIntervalSince(now) / 60)))
        return "Sleep in \(remaining) min"
    }
    private var magenta: Color { dark ? Color(red:224.0/255,green:64.0/255,blue:176.0/255) : Color(red:0.68,green:0.13,blue:0.52) }
    private var background: Color { dark ? Color(red:0.063,green:0.063,blue:0.078) : Color(red:0.96,green:0.96,blue:0.98) }
    private var tile: Color { dark ? Color(red:0.125,green:0.125,blue:0.141) : .white }
    private var selectedTile: Color { dark ? Color(red:0.22,green:0.12,blue:0.20) : Color(red:1,green:0.89,blue:0.96) }
    @State private var artworkTint = Color(red:224.0/255,green:64.0/255,blue:176.0/255)
    @State private var artworkSecondaryTint = Color(red:0.25,green:0.13,blue:0.23)
    private var currentArtwork: UIImage? { (r.episode != nil || r.now?.isMusic == true ? r.art : nil) ?? r.selected.flatMap{r.logos[$0.name]} }
    private func updateArtworkTint(_ image: UIImage?) {
        let fallback = Color(red:224.0/255,green:64.0/255,blue:176.0/255)
        guard let cg = image?.cgImage else { artworkTint = fallback; artworkSecondaryTint = Color(red:0.25,green:0.13,blue:0.23); return }
        let side = 24
        var pixels = [UInt8](repeating:0,count:side*side*4)
        let sampled = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data:bytes.baseAddress,width:side,height:side,bitsPerComponent:8,bytesPerRow:side*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg,in:CGRect(x:0,y:0,width:side,height:side))
            return true
        }
        guard sampled else { artworkTint = fallback; artworkSecondaryTint = Color(red:0.25,green:0.13,blue:0.23); return }
        var bins = [Int:(weight:Double,r:Double,g:Double,b:Double)]()
        for i in stride(from:0,to:pixels.count,by:4) {
            let alpha = Double(pixels[i+3])/255
            guard alpha > 0.5 else { continue }
            let red = min(1,Double(pixels[i])/255/alpha)
            let green = min(1,Double(pixels[i+1])/255/alpha)
            let blue = min(1,Double(pixels[i+2])/255/alpha)
            let hi = max(red,max(green,blue)), lo = min(red,min(green,blue))
            let saturation = hi > 0 ? (hi-lo)/hi : 0
            guard hi > 0.12, saturation > 0.12 else { continue }
            let key = Int(red*5)*36 + Int(green*5)*6 + Int(blue*5)
            let weight = alpha * (0.2+saturation) * (0.3+hi)
            let old = bins[key] ?? (weight:0,r:0,g:0,b:0)
            bins[key] = (old.weight+weight,old.r+red*weight,old.g+green*weight,old.b+blue*weight)
        }
        guard let best = bins.values.max(by:{$0.weight < $1.weight}), best.weight > 0 else { artworkTint = fallback; artworkSecondaryTint = Color(red:0.25,green:0.13,blue:0.23); return }
        func shaded(_ red: Double, _ green: Double, _ blue: Double, level: Double) -> Color {
            let hi = max(0.001,max(red,max(green,blue)))
            return Color(red:0.07 + level * red/hi,green:0.07 + level * green/hi,blue:0.07 + level * blue/hi)
        }
        let red = best.r/best.weight, green = best.g/best.weight, blue = best.b/best.weight
        let tint = shaded(red,green,blue,level:0.43)
        let alternate = bins.values.filter { item in
            let dr = item.r/item.weight-red, dg = item.g/item.weight-green, db = item.b/item.weight-blue
            return dr*dr+dg*dg+db*db > 0.09
        }.max(by:{$0.weight < $1.weight})
        let secondary = alternate.map { shaded($0.r/$0.weight,$0.g/$0.weight,$0.b/$0.weight,level:0.26) } ?? shaded(red,green,blue,level:0.26)
        withAnimation(.easeInOut(duration:0.45)) { artworkTint = tint; artworkSecondaryTint = secondary }
    }
    private var artworkGradient: some View {
        ZStack {
            LinearGradient(colors:[artworkTint,artworkSecondaryTint],startPoint:.topLeading,endPoint:.bottomTrailing)
            RadialGradient(colors:[artworkTint.opacity(0.65),.clear],center:.topTrailing,startRadius:0,endRadius:480)
        }
    }
    private func artwork(_ image:UIImage?,size:CGFloat) -> some View {
        Group { if let image { Image(uiImage:image).resizable().scaledToFit() } else { Image(systemName:r.scoreTrack != nil ? "music.note" : "radio").font(.system(size:size*0.35)).foregroundStyle(.secondary) } }.frame(width:size,height:size)
    }
    private let navNames = ["Radio","Shows","Score","Search"]
    private let navSymbols = ["dot.radiowaves.left.and.right","mic.fill","music.note.square.stack.fill","magnifyingglass"]
    @State private var navDragX: CGFloat?
    private func selectTab(_ name: String) {
        let changed = mainTab != name
        withAnimation(.spring(response:0.32,dampingFraction:0.82)) { mainTab = name; navDragX = nil }
        if changed && name == "Shows" { Task { await r.loadShows() } }
        if changed && name == "Score" { Task { await r.loadScore() } }
    }
    private var bottomNavigation: some View {
        Group {
            if #available(iOS 26.0, *) {
                TabView(selection: Binding(get: { mainTab }, set: { selectTab($0) })) {
                    ForEach(navNames.indices,id:\.self) { i in
                        Color.clear
                            .toolbarBackground(.hidden, for: .tabBar)
                            .tabItem { Label(navNames[i],systemImage:navSymbols[i]) }
                            .tag(navNames[i])
                    }
                }
                .tabBarMinimizeBehavior(.never)
                .background(Color.clear)
                .frame(height:72)
            } else {
                legacyBottomNavigation
            }
        }
    }
    private var legacyBottomNavigation: some View {
        GeometryReader { geo in
            let cell = geo.size.width / 4
            let index = navNames.firstIndex(of:mainTab) ?? 0
            let center = navDragX ?? (CGFloat(index)+0.5)*cell
            ZStack(alignment:.leading) {
                Color.clear
                    .frame(width:cell,height:52)
                    .modifier(MiniPlayerGlass())
                    .position(x:center,y:26)
                    .allowsHitTesting(false)
                HStack(spacing:0) {
                    ForEach(0..<4,id:\.self) { i in
                        Button { selectTab(navNames[i]) } label: {
                            VStack(spacing:4) {
                                Image(systemName:navSymbols[i]).font(.system(size:23,weight:.medium))
                                Text(navNames[i]).font(.caption.weight(.medium))
                            }.frame(width:cell,height:52)
                                .foregroundStyle(mainTab == navNames[i] ? magenta : Color.primary)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(mainTab == navNames[i] ? .isSelected : [])
                    }
                }
            }.contentShape(Rectangle())
                .coordinateSpace(name:"bottomNavigation")
                .highPriorityGesture(DragGesture(minimumDistance:8,coordinateSpace:.named("bottomNavigation"))
                    .onChanged { value in
                        navDragX = min(geo.size.width-cell/2,max(cell/2,value.location.x))
                    }
                    .onEnded { value in
                        let target = min(3,max(0,Int(value.location.x / max(1,cell))))
                        selectTab(navNames[target])
                    })
        }.frame(height:52).padding(5).modifier(MiniPlayerGlass()).padding(.horizontal,18).padding(.bottom,8)
    }
    private func mainContent(_ section: String) -> some View {
        ScrollView {
            VStack(alignment:.leading,spacing:12) {
                HStack {
                    Text(section == "Score" ? "Score" : "Radio").font(.largeTitle.bold()).foregroundStyle(dark ? Color.white : Color.black)
                    Spacer()
                    Button { settings = true } label: {
                        Image(systemName:"gearshape").font(.system(size:22,weight:.medium)).foregroundStyle(Color.primary).frame(width:44,height:44).modifier(RadioGlass(radius:22,tint:.clear))
                    }.buttonStyle(.plain).accessibilityLabel("Settings")
                }
                if section != "Score" { Text(r.status == "Ready" ? "\(r.stations.count) stations ready" : r.status).font(.subheadline).foregroundStyle(.secondary) }
                if section == "Search" { TextField("Find a station",text:$search).padding(12).modifier(RadioGlass(radius:12,tint:.clear)) }
                if section == "Shows" {
                    if let show = selectedShow { showDetail(show) } else {
                        Text("Talk Shows").font(.title2.bold()).foregroundStyle(.primary)
                        showGrid
                    }
                } else if section == "Score" {
                    scoreLibrary
                } else {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:137),spacing:12)],spacing:12) {
                        ForEach(r.stations.filter{ (section != "Search" || search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }) { s in
                            Button { r.play(s) } label: {
                                VStack(spacing:9) { artwork(r.logos[s.name],size:90);Text(s.name).font(.subheadline).lineLimit(2).multilineTextAlignment(.center) }.frame(maxWidth:.infinity).frame(height:150).background(r.selected?.name == s.name ? selectedTile : tile).clipShape(RoundedRectangle(cornerRadius:13)).overlay(RoundedRectangle(cornerRadius:13).stroke(r.selected?.name == s.name ? magenta : Color.primary.opacity(0.12)))
                            }.buttonStyle(.plain)
                        }
                    }.padding(.bottom,160)
                }
            }.padding(.horizontal,18).padding(.top,18)
        }.ignoresSafeArea(.container,edges:.bottom)
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
        .background(background.ignoresSafeArea())
    }
    @State private var scoreCategory: String?
    @State private var scoreCollection: String?
    @State private var scoreSearch = ""
    private var scoreLibrary: some View {
        let scoped = r.scoreTracks.filter { (scoreCategory == nil || $0.category == scoreCategory) && (scoreCollection == nil || $0.collection == scoreCollection) }
        let tracks = scoped.filter { scoreSearch.isEmpty || $0.title.localizedCaseInsensitiveContains(scoreSearch) || $0.collection.localizedCaseInsensitiveContains(scoreSearch) }
        return LazyVStack(alignment:.leading,spacing:12) {
            Text("\(r.scoreTracks.count) tracks").foregroundStyle(.secondary)
            if !r.scoreStatus.isEmpty {
                Text(r.scoreStatus).foregroundStyle(.secondary)
                Button("Retry") { Task { await r.loadScore() } }
            }
            TextField("Search score",text:$scoreSearch).padding(12).modifier(RadioGlass(radius:12,tint:.clear))
            if scoreCategory != nil {
                Button { if scoreCollection != nil { scoreCollection = nil } else { scoreCategory = nil } } label: { Label(scoreCollection ?? scoreCategory ?? "Score",systemImage:"chevron.left") }.buttonStyle(.plain)
            }
            HStack {
                Button { r.startScore(tracks) } label: { Label("Play",systemImage:"play.fill").frame(maxWidth:.infinity).padding(12).background(tile,in:RoundedRectangle(cornerRadius:12)) }
                Button { r.startScore(tracks.shuffled()) } label: { Label("Shuffle",systemImage:"shuffle").frame(maxWidth:.infinity).padding(12).background(tile,in:RoundedRectangle(cornerRadius:12)) }
            }.buttonStyle(.plain).foregroundStyle(magenta).disabled(tracks.isEmpty)
            if scoreSearch.isEmpty && scoreCollection == nil {
                let groups = Dictionary(grouping:scoped,by:{ scoreCategory == nil ? $0.category : $0.collection })
                ForEach(groups.keys.sorted(),id:\.self) { name in
                    Button { if scoreCategory == nil { scoreCategory = name } else { scoreCollection = name } } label: {
                        HStack { Image(systemName:"music.note.list").foregroundStyle(magenta).frame(width:36); VStack(alignment:.leading) { Text(name).font(.headline); Text("\(groups[name]?.count ?? 0) tracks").font(.caption).foregroundStyle(.secondary) }; Spacer(); Image(systemName:"chevron.right").foregroundStyle(.secondary) }.padding(12).background(tile,in:RoundedRectangle(cornerRadius:12))
                    }.buttonStyle(.plain)
                }
            } else {
                ForEach(tracks) { track in
                    Button { if r.scoreTrack?.id == track.id { if r.playing { r.pause() } else { r.resume() } } else if let i = tracks.firstIndex(where:{$0.id == track.id}) { r.startScore(tracks,at:i) } } label: {
                        HStack { Group { if r.scoreTrack?.id == track.id && r.playing { ScoreMeterBars(meter:r.scoreMeter) } else { Image(systemName:"music.note") } }.foregroundStyle(magenta).frame(width:36); VStack(alignment:.leading) { Text(track.title).lineLimit(1); Text(track.collection).font(.caption).foregroundStyle(.secondary) }; Spacer(); Text(time(track.duration)).font(.caption).foregroundStyle(.secondary) }.padding(10)
                    }.buttonStyle(.plain)
                    Divider()
                }
            }
        }.padding(.bottom,160)
    }
    private var showGrid: some View {
        VStack(alignment:.leading,spacing:12) {
            if !r.showsStatus.isEmpty { Text(r.showsStatus).foregroundStyle(.secondary) }
            LazyVGrid(columns:[GridItem(.flexible(),spacing:12),GridItem(.flexible(),spacing:12)],spacing:12) {
                ForEach(r.shows) { show in
                    Button { withAnimation(.smooth) { selectedShow = show; reverseEpisodes = false } } label: {
                        VStack(spacing:9) {
                            artwork(r.showLogos[show.name],size:90)
                            Text(show.name).font(.subheadline).lineLimit(2).multilineTextAlignment(.center)
                        }.frame(maxWidth:.infinity).frame(height:150).background(tile).clipShape(RoundedRectangle(cornerRadius:13)).overlay(RoundedRectangle(cornerRadius:13).stroke(Color.primary.opacity(0.12)))
                    }.buttonStyle(.plain)
                }
            }.padding(.bottom,160)
        }
    }
    private func episodeActive(_ show: RadioShow, _ ep: ShowEpisode) -> Bool {
        r.selected?.name == show.name && r.episode?.id == ep.id
    }
    private func toggleEpisode(_ show: RadioShow, _ ep: ShowEpisode) {
        if episodeActive(show,ep) { if r.playing { r.pause() } else { r.resume() } }
        else { r.playEpisode(show,ep) }
    }
    private func episodeButton(_ show: RadioShow, _ ep: ShowEpisode, featured: Bool = false) -> some View {
        let active = episodeActive(show,ep)
        let remaining = max(0,ep.duration - (active ? r.episodePosition : r.savedPosition(show,ep)))
        return Button { toggleEpisode(show,ep) } label: {
            HStack(spacing:8) {
                if active && r.episodeLoading { ProgressView().controlSize(.mini) }
                else if active && r.playing {
                    if #available(iOS 17.0, *) {
                        Image(systemName:"waveform").symbolEffect(.variableColor.iterative,options:.repeating)
                    } else {
                        Image(systemName:"waveform")
                    }
                }
                else { Image(systemName:"play.fill") }
                if active {
                    ProgressView(value:min(1,r.episodePosition / max(1,ep.duration))).frame(width:featured ? 84 : 44)
                }
                Text(featured && !active ? (r.savedPosition(show,ep) > 0 ? "Continue Episode" : "Play Episode") : "\(Int(ceil(remaining/60)))m")
                    .monospacedDigit()
            }.font(.subheadline.weight(.semibold))
            .padding(.horizontal,featured ? 26 : 14).padding(.vertical,featured ? 14 : 8)
            .foregroundStyle(featured ? background : magenta)
            .background(featured ? Color.primary : tile,in:Capsule())
        }.buttonStyle(.plain)
    }
    private func showDetail(_ show: RadioShow) -> some View {
        VStack {
            VStack(alignment:.leading,spacing:18) {
                HStack {
                    Button { withAnimation(.smooth) { selectedShow = nil } } label: { Image(systemName:"chevron.left").frame(width:44,height:44).modifier(RadioGlass(radius:22,tint:.clear)) }
                    Spacer()
                    Button { reverseEpisodes.toggle() } label: { Image(systemName:"arrow.up.arrow.down").frame(width:44,height:44).modifier(RadioGlass(radius:22,tint:.clear)) }
                }.buttonStyle(.plain)
                VStack(spacing:14) {
                    artwork(r.showLogos[show.name],size:240).clipShape(RoundedRectangle(cornerRadius:18))
                    Text(show.name).font(.title.bold()).multilineTextAlignment(.center)
                    if let first = r.preferredEpisode(show) { episodeButton(show,first,featured:true) }
                    Text("\(show.episodes.count) episodes").foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity).padding(.vertical,18).background(tile,in:RoundedRectangle(cornerRadius:24))
                Text("Episodes").font(.title2.bold())
                ForEach(reverseEpisodes ? Array(show.episodes.reversed()) : show.episodes) { ep in
                    VStack(alignment:.leading,spacing:10) {
                        Text(ep.title).font(.headline)
                        episodeButton(show,ep)
                        Divider()
                    }
                }
            }.padding(.bottom,160)
        }
    }
    private var nativeMiniPlayer: some View {
        HStack(spacing:12) {
            Button { if r.selected != nil { settle(true) } } label: {
                HStack(spacing:12) {
                    artwork(currentArtwork,size:40).clipShape(RoundedRectangle(cornerRadius:7))
                    VStack(alignment:.leading,spacing:3) {
                        Text(r.episode != nil && r.episodeLoading ? "Loading…" : (r.now?.isMusic == true ? (r.now?.displayTitle ?? r.selected?.name ?? "Choose a station") : (r.selected?.name ?? "Choose a station"))).font(.headline.weight(.semibold)).lineLimit(1)
                        Text(r.now?.isMusic == true ? (r.now?.displayArtist ?? r.selected?.name ?? "Live radio") : (r.now?.displayTitle ?? "Live radio")).font(.subheadline).foregroundStyle(Color.primary).lineLimit(1)
                    }
                    Spacer(minLength:0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { if r.playing { r.pause() } else { r.resume() } } label: {
                Image(systemName:r.playing ? (r.scoreTrack != nil ? "pause.fill" : "stop.fill") : "play.fill").foregroundStyle(dark ? Color.white : Color.black).font(.title2).frame(width:44,height:44)
            }.buttonStyle(.plain)
        }.padding(.horizontal,16).padding(.vertical,4)
    }
    @ViewBuilder private var mainNavigation: some View {
        if #available(iOS 26.0, *) {
            TabView(selection: Binding(get:{mainTab},set:{selectTab($0)})) {
                ForEach(navNames.indices,id:\.self) { i in
                    mainContent(navNames[i])
                        .tabItem { Label(navNames[i],systemImage:navSymbols[i]) }
                        .tag(navNames[i])
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
        } else {
            VStack(spacing:8) {
                mainContent(mainTab)
                legacyBottomNavigation
            }
        }
    }
    private var popupTitleText: String {
        if r.now?.isMusic == true { return r.now?.displayTitle ?? r.selected?.name ?? "Choose a station" }
        return r.selected?.name ?? "Choose a station"
    }
    private var popupSubtitleText: String {
        if r.now?.isMusic == true { return r.now?.displayArtist ?? "Live radio" }
        return r.now?.displayTitle ?? "Live radio"
    }
    private var popupArtwork: Image {
        if let image = currentArtwork { return Image(uiImage: image) }
        return Image(systemName: r.scoreTrack != nil ? "music.note" : "radio")
    }
    private var popupContent: some View {
        playerScreen
            .popupTitle(popupTitleText, subtitle: popupSubtitleText)
            .popupImage(popupArtwork)
            .popupBarButtons {
                ToolbarItemGroup(placement: .popupBar) {
                    Button { if r.playing { r.pause() } else { r.resume() } } label: {
                        Image(systemName: r.playing ? (r.scoreTrack != nil ? "pause.fill" : "stop.fill") : "play.fill").foregroundStyle(dark ? Color.white : Color.black).tint(dark ? Color.white : Color.black)
                    }
                }
            }
    }
    private var popupNavigation: some View {
        mainNavigation
            .popup(isBarPresented: .constant(true), isPopupOpen: $expanded) {
                popupContent
            }
            .popupInteractionStyle(.automatic)
            .popupCloseButtonStyle(.none)
    }
    var body: some View {
        popupNavigation
        .preferredColorScheme(chosenScheme).tint(magenta)
        .onAppear { updateArtworkTint(currentArtwork) }
        .onChange(of:currentArtwork) { image in updateArtworkTint(image) }
        .task { await r.connect() }
        .task { while !Task.isCancelled { r.checkHealth();try? await Task.sleep(nanoseconds:1_000_000_000) } }
        .sheet(isPresented:$settings){
            settingsView.preferredColorScheme(chosenScheme ?? ((UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first(where: { $0.activationState == .foregroundActive })?.screen.traitCollection.userInterfaceStyle ?? .light) == .dark ? .dark : .light))
        }

    }
    private func time(_ seconds:Double)->String { let n=Int(max(0,min(seconds,864000)));return String(format:"%d:%02d",n/60,n%60) }
    private func tabletArtwork(size: CGFloat) -> some View {
                        artwork(currentArtwork,size:size).clipShape(RoundedRectangle(cornerRadius:24)).scaleEffect(r.playing ? 1.0 : 0.74).animation(.spring(response:0.42,dampingFraction:0.86),value:r.playing).accessibilityLabel("Now playing artwork")
    }
    private var tabletLiveStatus: some View {
                            Button {diagnostics=true} label:{VStack(spacing:6){HStack(spacing:8){if r.health>0 {HStack(alignment:.bottom,spacing:4){ForEach(0..<3){i in RoundedRectangle(cornerRadius:1).fill(i<r.health ? healthColor : Color.gray.opacity(0.25)).frame(width:14,height:CGFloat(4+i*4))}};Text("LIVE")} else {Text(r.scoreTrack != nil ? "SCORE" : "OFFLINE")}}.foregroundStyle(healthColor)}}.buttonStyle(.plain)
    }
    private var tabletPlaybackControls: some View {
        VStack(spacing: 14) {
                        Text(r.selected?.name ?? "").font(.system(size:32,weight:.regular)).lineLimit(1).minimumScaleFactor(0.7).frame(height:34)
                        VStack(spacing: 2) {
                            Text(r.now?.displayTitle ?? "").font(.system(size:24,weight:.semibold)).lineLimit(1).minimumScaleFactor(0.75).frame(height:30)
                            Text(r.now?.displayArtist ?? "").font(.system(size:24,weight:.regular)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75).frame(height:30)
                        }
                        TimelineView(.periodic(from:.now,by:1)){ context in
                            let duration = max(0, r.episode?.duration ?? ((r.now?.end ?? 0) - (r.now?.start ?? 0)))
                            let elapsed = min(duration, max(0, r.episode != nil ? r.episodePosition : context.date.timeIntervalSince1970 - (r.now?.start ?? 0)))
                            if let track = r.scoreTrack { VStack { Slider(value:Binding(get:{min(track.duration,r.scorePosition)},set:{r.seekScore($0)}),in:0...max(1,track.duration)); HStack { Text(time(r.scorePosition)); Spacer(); Text(time(track.duration)) }.font(.caption).foregroundStyle(.secondary) } } else { VStack {ProgressView(value:elapsed,total:max(1,duration)).tint(Color.primary);HStack{Text(time(elapsed));Spacer();Text(time(duration))}.font(.caption).foregroundStyle(.secondary)} }
                        }
                        HStack(spacing:32){
                            Button {r.step(-1)} label:{Image(systemName:"backward.end.fill").font(.system(size:25,weight:.medium)).frame(width:60,height:60)}
                            Button {if r.playing {r.pause()} else {r.resume()}} label:{Image(systemName:r.playing ? (r.scoreTrack != nil ? "pause.fill" : "stop.fill") : "play.fill").font(.system(size:44,weight:.semibold)).foregroundStyle(Color.white).contentTransition(.symbolEffect(.replace)).animation(.easeInOut(duration:0.22),value:r.playing).frame(width:76,height:76).contentShape(Rectangle())}.accessibilityLabel(r.playing ? "Stop" : "Play")
                            Button {r.step(1)} label:{Image(systemName:"forward.end.fill").font(.system(size:25,weight:.medium)).frame(width:60,height:60)}
                        }.buttonStyle(.plain).padding(.bottom,4)
                        Button {sleepMenu=true} label:{HStack(spacing:8){Image(systemName:"timer");TimelineView(.periodic(from: sleepDeadline.map { $0.addingTimeInterval(-5400) } ?? .now, by: 60)) { _ in Text(sleepLabel(at: Date())).monospacedDigit() }.id(sleepDeadline)}.frame(maxWidth:.infinity).padding(10).contentShape(Rectangle()).modifier(RadioGlass(radius:16,tint:.clear))}.buttonStyle(.plain)
                        Text("Next up: "+([r.now?.next_song?.title,r.now?.next_song?.artist].compactMap{$0}.filter{ !$0.isEmpty }.joined(separator:" — ").isEmpty ? "Not available" : [r.now?.next_song?.title,r.now?.next_song?.artist].compactMap{$0}.filter{ !$0.isEmpty }.joined(separator:" — "))).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        RoutePicker().frame(width:36,height:36)
        }
    }
    private func tabletExpandedPlayer(width: CGFloat, height: CGFloat) -> some View {
        let wide = width > height && width >= 700
        let artSize = wide ? min(480, min(width * 0.43, height - 110)) : min(560, min(width - 64, max(80, height - 450)))
        return ScrollView {
            VStack(spacing: 16) {
                if !wide {
                    Button { settle(false) } label: {
                        Capsule().fill(Color.primary.opacity(0.42)).frame(width:60,height:4).frame(height:16)
                    }.buttonStyle(.plain).accessibilityLabel("Close player")
                } else {
                    Color.clear.frame(height:16).accessibilityHidden(true)
                }
                if wide {
                    HStack(spacing: 36) {
                        tabletArtwork(size: max(80, artSize))
                        VStack(spacing: 18) {
                            tabletLiveStatus
                            tabletPlaybackControls
                        }.frame(maxWidth: 480)
                    }.padding(.horizontal, 32)
                } else {
                    tabletLiveStatus
                    tabletArtwork(size: max(80, artSize))
                    tabletPlaybackControls.frame(maxWidth: 520).padding(.horizontal, 24)
                }
            }.frame(maxWidth: .infinity).frame(minHeight: max(0, height - 24), alignment: wide ? .center : .top)
                .padding(.bottom, 24)
        }.scrollIndicators(.hidden)
            .overlay(alignment: .top) {
                if wide {
                    Button { settle(false) } label: {
                        Capsule().fill(Color.primary.opacity(0.42)).frame(width:60,height:4)
                            .frame(width:100,height:24).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Close player")
                        .padding(.top, 4)
                }
            }
    }
    private func expandedPlayer(width:CGFloat,height:CGFloat,topInset:CGFloat) -> some View {
        let spacing: CGFloat = 2
        let contentSpacing: CGFloat = height < 750 ? 6 : 8
        let contentWidth = min(width, 488)
        let artworkSize = min(max(1, contentWidth - 48), max(80, min(height * 0.46, height - 390)))
        let needsScroll = height < 510
        return ZStack {
            ZStack {
                Color.clear
                ScrollView {
                VStack(spacing: spacing) {
                    Button { settle(false) } label: { Capsule().fill(Color.primary.opacity(0.42)).frame(width:60,height:4).frame(height:16) }.buttonStyle(.plain).accessibilityLabel("Close player").padding(.top,0)
                    VStack(spacing: contentSpacing) {
                        HStack {
                            Color.clear.frame(width:48,height:20).accessibilityHidden(true)
                            Spacer()
                            Button {diagnostics=true} label:{VStack(spacing:6){HStack(spacing:8){if r.health>0 {HStack(alignment:.bottom,spacing:4){ForEach(0..<3){i in RoundedRectangle(cornerRadius:1).fill(i<r.health ? healthColor : Color.gray.opacity(0.25)).frame(width:14,height:CGFloat(4+i*4))}};Text("LIVE")} else {Text(r.scoreTrack != nil ? "SCORE" : "OFFLINE")}}.foregroundStyle(healthColor)}}.buttonStyle(.plain)
                            Spacer()
                            Color.clear.frame(width:48,height:48).accessibilityHidden(true)
                        }.buttonStyle(.plain)
                        artwork(currentArtwork,size:artworkSize).clipShape(RoundedRectangle(cornerRadius:24)).scaleEffect(r.playing ? 1.0 : 0.74).animation(.spring(response:0.42,dampingFraction:0.86),value:r.playing).accessibilityLabel("Now playing artwork")
                        Text(r.selected?.name ?? "").font(.system(size:28,weight:.regular)).lineLimit(1).minimumScaleFactor(0.7).frame(height:34)
                        VStack(spacing: 2) {
                            Text(r.now?.displayTitle ?? "").font(.system(size:20,weight:.semibold)).lineLimit(1).minimumScaleFactor(0.75).frame(height:25)
                            Text(r.now?.displayArtist ?? "").font(.system(size:20,weight:.regular)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75).frame(height:25)
                        }
                        TimelineView(.periodic(from:.now,by:1)){ context in
                            let duration = max(0, r.episode?.duration ?? ((r.now?.end ?? 0) - (r.now?.start ?? 0)))
                            let elapsed = min(duration, max(0, r.episode != nil ? r.episodePosition : context.date.timeIntervalSince1970 - (r.now?.start ?? 0)))
                            if let track = r.scoreTrack { VStack { Slider(value:Binding(get:{min(track.duration,r.scorePosition)},set:{r.seekScore($0)}),in:0...max(1,track.duration)); HStack { Text(time(r.scorePosition)); Spacer(); Text(time(track.duration)) }.font(.caption).foregroundStyle(.secondary) } } else { VStack {ProgressView(value:elapsed,total:max(1,duration)).tint(Color.primary);HStack{Text(time(elapsed));Spacer();Text(time(duration))}.font(.caption).foregroundStyle(.secondary)} }
                        }
                        HStack(spacing:32){
                            Button {r.step(-1)} label:{Image(systemName:"backward.end.fill").font(.system(size:25,weight:.medium)).frame(width:60,height:60)}
                            Button {if r.playing {r.pause()} else {r.resume()}} label:{Image(systemName:r.playing ? (r.scoreTrack != nil ? "pause.fill" : "stop.fill") : "play.fill").font(.system(size:44,weight:.semibold)).foregroundStyle(Color.white).contentTransition(.symbolEffect(.replace)).animation(.easeInOut(duration:0.22),value:r.playing).frame(width:76,height:76).contentShape(Rectangle())}.accessibilityLabel(r.playing ? "Stop" : "Play")
                            Button {r.step(1)} label:{Image(systemName:"forward.end.fill").font(.system(size:25,weight:.medium)).frame(width:60,height:60)}
                        }.buttonStyle(.plain).padding(.bottom,4)
                        Button {sleepMenu=true} label:{HStack(spacing:8){Image(systemName:"timer");TimelineView(.periodic(from: sleepDeadline.map { $0.addingTimeInterval(-5400) } ?? .now, by: 60)) { _ in Text(sleepLabel(at: Date())).monospacedDigit() }.id(sleepDeadline)}.frame(maxWidth:.infinity).padding(10).contentShape(Rectangle()).modifier(RadioGlass(radius:16,tint:.clear))}.buttonStyle(.plain)
                        Text("Next up: "+([r.now?.next_song?.title,r.now?.next_song?.artist].compactMap{$0}.filter{ !$0.isEmpty }.joined(separator:" — ").isEmpty ? "Not available" : [r.now?.next_song?.title,r.now?.next_song?.artist].compactMap{$0}.filter{ !$0.isEmpty }.joined(separator:" — "))).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        RoutePicker().frame(width:36,height:36)
                    }.padding(.horizontal,24).padding(.vertical,0).frame(maxWidth:440).frame(maxWidth:.infinity).fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength:0)
                }.frame(width:width).frame(minHeight:height,alignment:.top)
                }.scrollDisabled(!needsScroll)
                .scrollIndicators(.hidden)
            }

        }
    }
    private var settingsView: some View {
        NavigationStack { Form {
            Section("Appearance") {
                Picker("Theme",selection:$appearance) {
                    Text("Follow System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
            }
            TextField("Local URL",text:$r.local).textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("Remote URL",text:$r.remote).textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("Username",text:$r.user).textInputAutocapitalization(.never)
            SecureField("Password",text:$r.password)
            Picker("Format",selection:$r.codec) { Text("MP3").tag("mp3"); Text("AAC").tag("aac") }.onChange(of:r.codec){ _ in if !(r.codec == "aac" ? [128,192,256,384]:[128,192,256,320]).contains(r.rate) { r.rate = 128 } }
            Picker("Bitrate",selection:$r.rate) { ForEach(r.codec == "aac" ? [128,192,256,384]:[128,192,256,320],id:\.self){ Text("\($0) kbps").tag($0) } }
            Toggle("DJ voice-over boost (+4 dB)",isOn:Binding(get:{r.djBoost},set:{value in Task {await r.setDJ(value)}})).disabled(!r.djAvailable)
            Text(r.djMessage).font(.caption).foregroundStyle(.secondary)
            Button("Connect and apply") { r.savePassword(); settings=false;Task {await r.connect();if r.playing,r.scoreTrack == nil,r.episode == nil,let s=r.selected {r.play(s)}} }
        }.navigationTitle("Settings").task {await r.loadDJ()} }
    }
}
@main struct AWCRadioApp: App { var body: some Scene { WindowGroup { ContentView() } } }
