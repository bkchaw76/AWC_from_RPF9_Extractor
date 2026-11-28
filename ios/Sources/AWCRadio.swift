import SwiftUI
import AVKit
import MediaPlayer
import Security

struct Station: Codable, Identifiable {
    let name: String
    var id: String { name }
}
struct Now: Codable {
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
    @AppStorage("album") var album = true
    @AppStorage("favorites") var favoriteJSON = "[]"
    @Published var password = ""
    @Published var stations: [Station] = []
    @Published var selected: Station?
    @Published var now: Now?
    @Published var art: UIImage?
    @Published var status = "Offline"
    @Published var playing = false
    @Published var base = ""
    private var player: AVPlayer?
    private var observation: NSKeyValueObservation?
    private var poll: Task<Void,Never>?
    private var revision = 0
    private var artURL: URL?
    var favorites: [String] { (try? JSONDecoder().decode([String].self, from: Data(favoriteJSON.utf8))) ?? [] }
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
    func connect() async {
        status = "Connecting"
        for root in [local,remote] {
            guard let u = url(root,"/api/stations") else { continue }
            if let d = try? await data(u), let list = try? JSONDecoder().decode([Station].self,from:d), !list.isEmpty {
                base = root; stations = list; status = "Ready"; return
            }
        }
        status = "Server unavailable"
    }
    func path(_ s:Station) -> String {
        "/api/stations/"+(s.name.addingPercentEncoding(withAllowedCharacters:.alphanumerics) ?? "")
    }
    func play(_ s:Station) {
        guard let u = url(base,path(s)+"/stream?codec="+codec+"&bitrate="+String(rate)) else { return }
        revision += 1; selected = s; now = nil; art = nil; artURL = nil
        poll?.cancel(); player?.pause()
        do { try AVAudioSession.sharedInstance().setCategory(.playback,mode:.default); try AVAudioSession.sharedInstance().setActive(true) } catch { status = error.localizedDescription }
        let asset = AVURLAsset(url:u,options:["AVURLAssetHTTPHeaderFieldsKey":headers(u)])
        let p = AVPlayer(playerItem:AVPlayerItem(asset:asset))
        player = p; playing = true; status = "Buffering"
        observation = p.observe(\.timeControlStatus,options:[.initial,.new]) { [weak self] p,_ in
            let state = p.timeControlStatus
            Task { @MainActor in guard let self, self.player === p else { return }; self.status = state == .playing ? "LIVE" : state == .waitingToPlayAtSpecifiedRate ? "Buffering" : "Paused" }
        }
        p.play()
        let token = revision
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
        let target = album ? (now?.artwork ?? logo) : logo
        if let u = url(base,target), u != artURL {
            let d = try? await data(u)
            guard token == revision else { return }
            if let d, let image = UIImage(data:d) { art = image; artURL = u }
            else if let fallback = url(base,logo), let d = try? await data(fallback), token == revision { art = UIImage(data:d) }
        }
        guard token == revision else { return }
        var info:[String:Any] = [MPMediaItemPropertyTitle:now?.title ?? s.name,MPMediaItemPropertyArtist:now?.artist ?? "",MPMediaItemPropertyAlbumTitle:s.name,MPNowPlayingInfoPropertyIsLiveStream:true,MPNowPlayingInfoPropertyPlaybackRate:playing ? 1.0 : 0.0]
        if let art { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize:art.size){_ in art} }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    func toggleArt() { album.toggle(); artURL = nil; Task { await refresh(revision) } }
    func pause() { player?.pause(); playing = false; status = "Paused" }
    func resume() { if let selected { play(selected) } }
    func step(_ delta:Int) { guard !stations.isEmpty else { return }; let i = stations.firstIndex(where:{$0.name == selected?.name}) ?? 0; play(stations[(i+delta+stations.count)%stations.count]) }
    func favorite() { guard let name = selected?.name else { return }; var f = favorites; if f.contains(name) { f.removeAll{$0 == name} } else { f.append(name) }; favoriteJSON = String(decoding:(try? JSONEncoder().encode(f)) ?? Data(),as:UTF8.self) }
}
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context:Context) -> AVRoutePickerView { let v = AVRoutePickerView(); v.tintColor = .white; v.activeTintColor = .systemOrange; return v }
    func updateUIView(_ uiView:AVRoutePickerView,context:Context) {}
}
struct ContentView: View {
    @StateObject private var r = Radio()
    @State private var settings = false
    @State private var onlyFavorites = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing:14) {
                    Text(r.status+" · "+r.codec.uppercased()+" · "+String(r.rate)+" kbps").font(.caption).foregroundStyle(.orange)
                    Button { r.toggleArt() } label: {
                        Group { if let art = r.art { Image(uiImage:art).resizable().scaledToFit() } else { Image(systemName:"radio").resizable().scaledToFit().padding(50) } }.frame(width:220,height:220).background(.white.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius:18))
                    }.buttonStyle(.plain).accessibilityLabel("Switch artwork")
                    Text(r.selected?.name ?? "Choose a station").font(.title2).bold()
                    Text(r.now?.title ?? "").font(.headline)
                    Text(r.now?.artist ?? "").foregroundStyle(.secondary)
                    HStack(spacing:28) {
                        Button { r.step(-1) } label: { Image(systemName:"backward.end.fill") }
                        Button { if r.playing { r.pause() } else { r.resume() } } label: { Image(systemName:r.playing ? "pause.circle.fill":"play.circle.fill").font(.system(size:56)) }
                        Button { r.step(1) } label: { Image(systemName:"forward.end.fill") }
                        Button { r.favorite() } label: { Image(systemName:r.favorites.contains(r.selected?.name ?? "") ? "star.fill":"star") }
                        RoutePicker().frame(width:36,height:36)
                    }.font(.title2).foregroundStyle(.orange)
                    Toggle("Favorites only",isOn:$onlyFavorites)
                    LazyVStack { ForEach(r.stations.filter{ !onlyFavorites || r.favorites.contains($0.name) }) { s in Button { r.play(s) } label: { HStack { Text(s.name); Spacer(); if r.selected?.name == s.name { Image(systemName:"speaker.wave.2") } }.padding(12).background(.white.opacity(0.06)).cornerRadius(8) }.buttonStyle(.plain) } }
                }.padding()
            }.navigationTitle("AWC Radio").toolbar { Button { settings = true } label: { Image(systemName:"gearshape") } }
            .sheet(isPresented:$settings) {
                NavigationStack { Form {
                    TextField("Local URL",text:$r.local).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Remote URL",text:$r.remote).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Username",text:$r.user).textInputAutocapitalization(.never)
                    SecureField("Password",text:$r.password)
                    Picker("Format",selection:$r.codec) { Text("MP3").tag("mp3"); Text("AAC").tag("aac") }.onChange(of:r.codec){ _ in if !(r.codec == "aac" ? [128,192,256,384]:[128,192,256,320]).contains(r.rate) { r.rate = 128 } }
                    Picker("Bitrate",selection:$r.rate) { ForEach(r.codec == "aac" ? [128,192,256,384]:[128,192,256,320],id:\.self){ Text("\($0) kbps").tag($0) } }
                    Button("Connect and apply") { r.savePassword(); settings = false; Task { await r.connect(); if r.playing, let s = r.selected { r.play(s) } } }
                }.navigationTitle("Settings") }
            }.task { await r.connect() }
        }.preferredColorScheme(.dark).tint(.orange)
    }
}
@main struct AWCRadioApp: App { var body: some Scene { WindowGroup { ContentView() } } }
