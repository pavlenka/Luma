#if !LUMA_INTEGRATION
import SwiftUI
import CryptoKit
import AppKit

@MainActor final class Updates: ObservableObject {
    struct Envelope: Decodable { let payload, signature: Data }
    struct Release: Decodable {
        let bundle, version, sha256, notes, arch: String
        let build, bytes, minimum: Int
    }
    @Published var busy = false
    private let defaults = UserDefaults.standard
    nonisolated private let base = "https://apps.prasoft.es/"
    nonisolated private let session = URLSession(configuration: .ephemeral)
    func schedule(_ library: LibraryModel) async {
        while !Task.isCancelled {
            if defaults.bool(forKey:"checkUpdates"), Date().timeIntervalSince1970 - defaults.double(forKey:"lastCheck") >= 86400 {
                await check(library, manual:false)
            }
            do { try await Task.sleep(for:.seconds(3600)) } catch { return }
        }
    }
    func alert(_ title:String,_ message:String,_ buttons:[String] = ["Aceptar"]) -> Int {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        buttons.forEach { a.addButton(withTitle:$0) }
        return a.runModal().rawValue - 1000
    }
    nonisolated func fetch(_ path:String, limit:Int) async throws -> Data {
        guard let url = URL(string:base+path) else { throw URLError(.badURL) }
        let (stream,response) = try await session.bytes(from:url)
        guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var result = Data()
        for try await byte in stream {
            guard result.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            result.append(byte)
        }
        return result
    }
    func check(_ library:LibraryModel, manual:Bool = true) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        defaults.set(Date().timeIntervalSince1970,forKey:"lastCheck")
        do {
            let decoder = JSONDecoder()
            let envelope = try decoder.decode(Envelope.self,from:await fetch("updates/luma/stable.json",limit:65536))
            let key = try Curve25519.Signing.PublicKey(rawRepresentation:Data(base64Encoded:"Yb2DDIdQ29FtNWz2iV2uto9FgzgvB4ZloA20tlkoQXY=")!)
            guard key.isValidSignature(envelope.signature,for:envelope.payload) else { throw URLError(.cannotDecodeContentData) }
            let r = try decoder.decode(Release.self,from:envelope.payload)
            guard r.bundle == Bundle.main.bundleIdentifier, r.arch == "arm64", (1...52428800).contains(r.bytes),
                  let current = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") else { throw URLError(.badServerResponse) }
            guard r.build > current else {
                if manual { _ = alert("Luma está al día","Tienes la versión más reciente disponible.") }
                return
            }
            guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= r.minimum else {
                if manual { _ = alert("macOS incompatible","Esta versión requiere macOS \(r.minimum) o posterior.") }
                return
            }
            if !manual && defaults.integer(forKey:"skipBuild") == r.build { return }
            let choice = alert("Luma \(r.version)",r.notes+"\n\nSe descargará el DMG verificado. Cierra Luma antes de arrastrarla a Aplicaciones.",["Descargar","Más tarde","Omitir versión"])
            if choice == 2 { defaults.set(r.build, forKey:"skipBuild") }
            guard choice == 0 else { return }
            let name = "Luma-\(r.version)-arm64.dmg"
            let data = try await fetch("releases/luma/\(r.version)/"+name,limit:r.bytes)
            guard data.count == r.bytes, SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined() == r.sha256 else { throw URLError(.cannotDecodeContentData) }
            guard !library.devices.importing, !library.importing, library.pendingTrashCount == 0, !library.trashing, !library.changingExclusions else {
                _ = alert("Hay tareas pendientes","Vuelve a buscar actualizaciones cuando terminen.")
                return
            }
            let save = NSSavePanel()
            save.nameFieldStringValue = name
            if save.runModal() == .OK, let url = save.url, url.pathExtension == "dmg" {
                do { try await library.protectUpdate(build:r.build) }
                catch {
                    _ = alert("Actualización detenida",error.localizedDescription)
                    return
                }
                try data.write(to:url,options:.atomic)
                if !NSWorkspace.shared.open(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        } catch {
            if manual { _ = alert("No se pudo verificar la actualización",error.localizedDescription) }
        }
    }
}
#endif
