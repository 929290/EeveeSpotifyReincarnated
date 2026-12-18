// DownloadsRemote.x.swift — descarga de música directamente en el iPhone (sin PC).
// Búsqueda vía innertube de YouTube (endpoint público, sin API key privada) +
// descarga del mejor audio (itag 140 m4a/AAC, fallback 251 webm/opus) +
// actualización de index.json en el dispositivo para que aparezca en la vista
// "Descargas" y suene en modo avión (AVPlayer del módulo base).
//
// El Makefile no necesita cambios: find recolecta *.swift de Sources/EeveeSpotify.

import Foundation
import SwiftUI

// MARK: - Cliente innertube (YouTube)

@available(iOS 15.0, *)
enum YouTubeInnertube {
    static let endpointSearch = "https://www.youtube.com/youtubei/v1/search"
    static let endpointPlayer = "https://www.youtube.com/youtubei/v1/player"
    static let clientName = "WEB"
    static let clientVersion = "2.20241201.00.00"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    private static func context() -> [String: Any] {
        ["context": ["client": [
            "clientName": clientName,
            "clientVersion": clientVersion,
            "hl": "en",
            "gl": "US",
        ]]]
    }

    private static func post(_ url: String, body: [String: Any]) async throws -> (Data, Int) {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (data, code)
    }

    static func search(query: String) async throws -> [YouTubeSearchResult] {
        var body = context()
        body["query"] = query
        let (data, code) = try await post(endpointSearch, body: body)
        guard code == 200 else { throw NSError(domain: "innertube", code: code) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "innertube", code: -1)
        }
        // ruta: contents.search.contents.searchResultsRenderer.tabbedSearchResultsRenderer.tabs[0]
        //        .tabRenderer.content.sectionListRenderer.contents[].itemSectionRenderer.contents[].videoRenderer
        var out: [YouTubeSearchResult] = []
        guard let tabs = (((root["contents"] as? [String: Any])?["search"] as? [String: Any])?["contents"] as? [String: Any])?["searchResultsRenderer"] as? [String: Any],
              let tabbed = tabs["tabbedSearchResultsRenderer"] as? [String: Any],
              let tabsArr = tabbed["tabs"] as? [[String: Any]],
              let first = tabsArr.first,
              let tab = first["tabRenderer"] as? [String: Any],
              let content = tab["content"] as? [String: Any],
              let sectionList = content["sectionListRenderer"] as? [String: Any],
              let sectionsArr = sectionList["contents"] as? [[String: Any]] else {
            return out
        }
        for section in sectionsArr {
            guard let isr = section["itemSectionRenderer"] as? [String: Any],
                  let items = isr["contents"] as? [[String: Any]] else { continue }
            for item in items {
                guard let vr = item["videoRenderer"] as? [String: Any],
                      let vid = vr["videoId"] as? String else { continue }
                let title = (vr["title"] as? [String: Any])?["runs"] as? [[String: Any]]
                let channel = (vr["ownerText"] as? [String: Any])?["runs"] as? [[String: Any]]
                let length = (vr["lengthText"] as? [String: Any])?["simpleText"] as? String
                let thumbs = (vr["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
                out.append(YouTubeSearchResult(
                    id: vid,
                    title: (title?.first?["text"] as? String) ?? vid,
                    channel: (channel?.first?["text"] as? String) ?? "",
                    durationText: length ?? "",
                    thumbnail: thumbs?.last?["url"] as? String
                ))
            }
        }
        return out
    }

    /// Devuelve (url audio, extensión) del mejor formato de audio disponible.
    static func audioStream(videoId: String) async throws -> (String, String) {
        var body = context()
        body["videoId"] = videoId
        let (data, code) = try await post(endpointPlayer, body: body)
        guard code == 200 else { throw NSError(domain: "innertube-player", code: code) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sd = root["streamingData"] as? [String: Any] else {
            throw NSError(domain: "innertube-player", code: -2)
        }
        var formats: [[String: Any]] = []
        if let f = sd["formats"] as? [[String: Any]] { formats += f }
        if let f = sd["adaptiveFormats"] as? [[String: Any]] { formats += f }
        // Preferencia: 140 (m4a/AAC ~128k) > 251 (webm/opus) > 133 (mp4) > 250
        for itag in [140, 251, 133, 250] {
            if let f = formats.first(where: { ($0["itag"] as? Int) == itag }),
               let url = f["url"] as? String {
                return (url, itag == 140 ? "m4a" : "webm")
            }
        }
        if let f = formats.first(where: { $0["url"] != nil }), let url = f["url"] as? String {
            return (url, "webm")
        }
        throw NSError(domain: "innertube-player", code: -3)
    }
}

struct YouTubeSearchResult: Identifiable {
    let id: String
    let title: String
    let channel: String
    let durationText: String
    let thumbnail: String?
}

// MARK: - Guardado de index.json desde el dispositivo

extension DownloadsStore {
    static func save(_ index: DownloadsIndex) throws {
        let enc = JSONEncoder()
        enc.outputFormat = .prettyPrinted
        let data = try enc.encode(index)
        try data.write(to: indexURL(), options: .atomic)
    }
}

// MARK: - Gestor de descargas en el dispositivo

@available(iOS 15.0, *)
@MainActor
final class DownloadsRemoteManager: ObservableObject {
    static let shared = DownloadsRemoteManager()

    @Published var results: [YouTubeSearchResult] = []
    @Published var searching = false
    @Published var searchError: String?
    @Published var downloading: Set<String> = []
    @Published var lastError: String?

    private let playlist = "iPhone"

    func search(_ query: String) async {
        searching = true
        searchError = nil
        defer { searching = false }
        do {
            results = try await YouTubeInnertube.search(query: query)
        } catch {
            searchError = "Búsqueda falló: \(error.localizedDescription)"
            results = []
        }
    }

    func download(_ result: YouTubeSearchResult) async {
        downloading.insert(result.id)
        defer { downloading.remove(result.id) }
        do {
            let (url, ext) = try await YouTubeInnertube.audioStream(videoId: result.id)
            var req = URLRequest(url: URL(string: url)!)
            req.setValue(YouTubeInnertube.userAgent, forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: req)
            let folder = documentsURL().appendingPathComponent(playlist, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let nn = nextNumber(folder: folder)
            let safeTitle = result.title
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: " -")
            let fname = String(format: "%02d - %@.%@", nn, safeTitle, ext)
            let dest = folder.appendingPathComponent(fname)
            try data.write(to: dest, options: .atomic)
            // actualizar index.json (aparece en la vista Descargas y suena offline)
            var idx = DownloadsStore.load() ?? DownloadsIndex(actualizado: nil, pistas: [])
            let rel = "\(playlist)/\(fname)"
            idx.pistas.removeAll { $0.archivo == rel }
            idx.pistas.append(DownloadsIndex.Track(
                archivo: rel,
                titulo: result.title,
                artista: result.channel.isEmpty ? "Desconocido" : result.channel,
                playlist: playlist,
                video_id: result.id,
                score: nil,
                duracion: parseDuration(result.durationText),
                tamano_bytes: Int64(data.count)
            ))
            try DownloadsStore.save(idx)
        } catch {
            lastError = "Descarga falló: \(error.localizedDescription)"
        }
    }

    private func nextNumber(folder: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var mx = 0
        for f in files where ["m4a", "webm"].contains(f.pathExtension.lowercased()) {
            let digits = f.deletingPathExtension().lastPathComponent.prefix(while: { $0.isNumber })
            if let nn = Int(String(digits)) { mx = max(mx, nn) }
        }
        return mx + 1
    }

    private func parseDuration(_ text: String) -> Int? {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        var secs = 0
        for p in parts { secs = secs * 60 + p }
        return secs
    }
}

// MARK: - Vista de búsqueda/descarga remota

@available(iOS 15.0, *)
struct DownloadsRemoteView: View {
    @ObservedObject private var manager = DownloadsRemoteManager.shared
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    var onFinish: () -> Void = {}

    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack {
                        TextField("Buscar en YouTube…", text: $query)
                            .textFieldStyle(.roundedBorder)
                            .submitLabel(.search)
                            .onSubmit { Task { await manager.search(query) } }
                        Button {
                            Task { await manager.search(query) }
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if manager.searching {
                    HStack {
                        ProgressView()
                        Text("Buscando en YouTube…")
                            .foregroundColor(.secondary)
                    }
                }
                if let err = manager.searchError {
                    Text(err).font(.caption).foregroundColor(.red)
                }
                if let err = manager.lastError {
                    Text(err).font(.caption).foregroundColor(.orange)
                }
                ForEach(manager.results) { r in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title)
                            Text("\(r.channel) · \(r.durationText)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if manager.downloading.contains(r.id) {
                            ProgressView()
                        } else {
                            Button {
                                Task {
                                    await manager.download(r)
                                    onFinish()
                                }
                            } label: {
                                Image(systemName: "square.and.arrow.down")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Descargar música")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Listo") {
                        onFinish()
                        dismiss()
                    }
                }
            }
        }
    }
}
