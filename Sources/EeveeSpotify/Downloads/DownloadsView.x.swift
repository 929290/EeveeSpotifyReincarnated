// Ruta B (fase 7): vista "Descargas" — reproduce .m4a locales de Documents
// vía AVPlayer sin internet. Lee index.json (escrito por el buscador en el PC
// y copiado al sandbox en fase 6). Archivo ausente = "no disponible" sin romper.
// El Makefile NO necesita cambios: EeveeSpotify_FILES recolecta *.swift de
// Sources/EeveeSpotify con find (Makefile:18).
import Orion
import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer

struct DownloadsOfflineGroup: HookGroup {}

// MARK: - Modelo de index.json (compatible con downloads/index.json del buscador)
struct DownloadsIndex: Codable {
    struct Track: Codable {
        let archivo: String
        let titulo: String
        let artista: String
        let playlist: String?
        let video_id: String?
        let score: Int?
        let duracion: Int?
        let tamano_bytes: Int64?
    }
    let actualizado: String?
    let pistas: [Track]
}

enum DownloadsStore {
    static func documentsURL() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }
    static func indexURL() -> URL {
        documentsURL().appendingPathComponent("index.json")
    }
    static func load() -> DownloadsIndex? {
        guard let data = try? Data(contentsOf: indexURL()) else { return nil }
        return try? JSONDecoder().decode(DownloadsIndex.self, from: data)
    }
    /// Resuelve rutas relativas a Documents; omite archivos ausentes (no rompe).
    static func availableTracks() -> [(track: DownloadsIndex.Track, url: URL)] {
        guard let index = load() else { return [] }
        let docs = documentsURL()
        return index.pistas.compactMap { t in
            let url = docs.appendingPathComponent(t.archivo)
            return FileManager.default.fileExists(atPath: url.path) ? (t, url) : nil
        }
    }
}

// MARK: - Player: AVAudioSession .playback + controles en bloqueo
@available(iOS 15.0, *)
final class DownloadsPlayer: ObservableObject {
    static let shared = DownloadsPlayer()
    @Published private(set) var nowPlaying: DownloadsIndex.Track?
    private var player: AVPlayer?
    private var tracks: [(track: DownloadsIndex.Track, url: URL)] = []
    private var currentIndex = 0

    // ObservableObject es un protocolo (sin superclase): init sin super.init()
    private init() {}

    func loadTracks() { tracks = DownloadsStore.availableTracks() }

    func play(index: Int) {
        guard tracks.indices.contains(index) else { return }
        currentIndex = index
        let (track, url) = tracks[index]
        configureSession()
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        nowPlaying = track
        updateRemoteCommands()
        player?.play()
        updateNowPlayingInfo(track)
    }

    func next() { play(index: min(currentIndex + 1, tracks.count - 1)) }
    func previous() { play(index: max(currentIndex - 1, 0)) }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default,
                                 options: [.mixWithOthers, .allowAirPlay])
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func updateRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.addTarget { [weak self] _ in self?.player?.play(); return .success }
        cc.pauseCommand.addTarget { [weak self] _ in self?.player?.pause(); return .success }
        cc.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        cc.previousTrackCommand.addTarget { [weak self] _ in self?.previous(); return .success }
    }

    private func updateNowPlayingInfo(_ track: DownloadsIndex.Track) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.titulo,
            MPMediaItemPropertyArtist: track.artista,
        ]
        if let album = track.playlist { info[MPMediaItemPropertyAlbumTitle] = album }
        if let dur = track.duracion, dur > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = dur
        }
        // Carátula: AVAssetImageGenerator (API estable desde iOS 4; evita
        // AVAsset.items, inexistente en el SDK del CI -> error de compilación)
        if let match = tracks.first(where: { $0.track.titulo == track.titulo }) {
            let asset = AVURLAsset(url: match.url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            if let cgImage = try? generator.copyCGImage(at: CMTime.zero, actualTime: nil) {
                let artwork = MPMediaItemArtwork(
                    boundsSize: CGSize(width: cgImage.width, height: cgImage.height)
                ) { _ in UIImage(cgImage: cgImage) }
                info[MPMediaItemPropertyArtwork] = artwork
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

// MARK: - Vista SwiftUI "Descargas"
@available(iOS 15.0, *)
struct DownloadsView: View {
    enum Sort: String, CaseIterable, Identifiable {
        case titulo, artista, playlist, duracion
        var id: String { rawValue }
    }
    @StateObject private var player = DownloadsPlayer.shared
    @State private var search = ""
    @State private var sort: Sort = .titulo
    @State private var rows: [(track: DownloadsIndex.Track, url: URL)] = []
    @State private var showRemote = false

    var body: some View {
        NavigationView {
            Group {
                if rows.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "music.note.list")
                            .font(.largeTitle).foregroundStyle(.secondary)
                        Text("Sin descargas disponibles").foregroundStyle(.secondary)
                        Text("Ejecuta el buscador en tu PC y copia los .m4a más index.json a Archivos > En mi iPhone > Spotify (o usa la ruta de transferencia de fase 6).")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                    }
                } else {
                    List {
                        ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                            Button { player.play(index: idx) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(row.track.titulo)
                                        Text(row.track.artista).font(.caption).foregroundStyle(.secondary)
                                        if let pl = row.track.playlist {
                                            Text(pl).font(.caption2).foregroundStyle(.tertiary)
                                        }
                                    }
                                    Spacer()
                                    if let d = row.track.duracion {
                                        Text(formatted(d)).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "Buscar en descargas")
            .navigationTitle("Descargas")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showRemote = true
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Picker("Ordenar", selection: $sort) {
                            ForEach(Sort.allCases) { Text($0.rawValue.capitalized).tag($0) }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                }
            }
            .sheet(isPresented: $showRemote) {
                DownloadsRemoteView(onFinish: { reload() })
            }
        }
        .onAppear { reload() }
    }

    private var filtered: [(track: DownloadsIndex.Track, url: URL)] {
        let base = rows.filter {
            search.isEmpty
                || $0.track.titulo.localizedCaseInsensitiveContains(search)
                || $0.track.artista.localizedCaseInsensitiveContains(search)
        }
        switch sort {
        case .titulo:   return base.sorted { $0.track.titulo < $1.track.titulo }
        case .artista:  return base.sorted { $0.track.artista < $1.track.artista }
        case .playlist: return base.sorted { ($0.track.playlist ?? "") < ($1.track.playlist ?? "") }
        case .duracion: return base.sorted { ($0.track.duracion ?? 0) < ($1.track.duracion ?? 0) }
        }
    }

    private func reload() {
        rows = DownloadsStore.availableTracks()
        player.loadTracks()
    }

    private func formatted(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - Presentación modal
@available(iOS 15.0, *)
enum DownloadsPresenter {
    static func present() {
        let hosting = UIHostingController(rootView: DownloadsView())
        hosting.overrideUserInterfaceStyle = .dark
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        top.present(hosting, animated: true)
    }
}

// MARK: - Botón inyectado en el footer del reproductor (mismo patrón que Karaoke)
struct DownloadsFooterGroup: HookGroup {}

class DownloadsFooterHook: ClassHook<UIViewController> {
    typealias Group = DownloadsFooterGroup
    static let targetName = "_TtC20NowPlaying_ModesImpl18FooterElementsUnit"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard #available(iOS 15.0, *), let root = target.viewIfLoaded else { return }
        DownloadsFooterButton.attach(to: root)
    }
}

@available(iOS 15.0, *)
enum DownloadsFooterButton {
    private static let button: UIButton = {
        var config = UIButton.Configuration.plain()
        config.background.backgroundColor = UIColor(white: 1, alpha: 0.15)
        config.title = "descargas"
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 13, weight: .semibold)
            return attributes
        }
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
        let button = UIButton(configuration: config)
        button.overrideUserInterfaceStyle = .dark
        button.addAction(UIAction { _ in DownloadsPresenter.present() }, for: .primaryActionTriggered)
        return button
    }()

    private static weak var row: UIStackView?

    static func attach(to root: UIView) {
        if row?.isDescendant(of: root) != true {
            row = root.eeveeFirst(UIStackView.self, where: { $0.arrangedSubviews.count >= 2 })
        }
        guard let row else { return }
        let rowFrame = row.convert(row.bounds, to: root)
        if button.superview !== root { root.addSubview(button) }
        else if root.subviews.last !== button { root.bringSubviewToFront(button) }
        let size = button.intrinsicContentSize
        // Lado derecho del footer para no solapar el botón de karaoke (centro).
        let frame = CGRect(x: root.bounds.maxX - size.width - 16,
                           y: rowFrame.midY - size.height / 2,
                           width: size.width, height: size.height)
        if button.frame != frame { button.frame = frame }
    }
}

func activateDownloadsButton() {
    guard #available(iOS 15.0, *) else { return }
    guard NSClassFromString(DownloadsFooterHook.targetName) != nil else {
        eeveeLog("[EeveeSpotify][Downloads] footer unit missing — botón Descargas omitido")
        return
    }
    DownloadsFooterGroup().activate()
    eeveeLog("[EeveeSpotify][Downloads] botón Descargas activado (footer del reproductor)")
}
