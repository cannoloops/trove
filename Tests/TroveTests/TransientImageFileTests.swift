import AppKit
import Foundation
import Testing
import TroveCore
@testable import Trove

/// Un'immagine che arriva come file in una cartella provvisoria (Appunti condivisi da iPhone, cache di un'app) va
/// salvata come immagine: il file sparisce poco dopo e del percorso non resta né anteprima né incolla.
@MainActor @Suite struct TransientImageFileTests {
    private func png(at url: URL) throws {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    @Test func imageFileInATransientFolderIsStoredAsAnImage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trove-img-\(UUID().uuidString)")
        let store = try Store(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("IMG_0001.PNG")
        try png(at: file)
        let pb = NSPasteboard(name: .init("trove-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.writeObjects([file as NSURL])
        let capture = try #require(Capture(pb))
        let item = try #require(capture.makeItem(store: store, app: nil, bundle: nil))
        #expect(item.kind == .image)
        #expect(item.text == "4×3")
        try FileManager.default.removeItem(at: file) // il file provvisorio sparisce: l'immagine resta
        let blob = try #require(item.blobPath.flatMap(store.blobURL))
        #expect(FileManager.default.fileExists(atPath: blob.path))
    }

    @Test func onlyFoldersTheUserDoesNotManageAreTransient() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(Capture.isTransient("\(home)/Library/Group Containers/group.com.apple.coreservices.useractivityd/shared-pasteboard/items/X/IMG_1.JPG"))
        #expect(Capture.isTransient("/private/var/folders/ab/T/x.png"))
        #expect(Capture.isTransient("/tmp/x.png"))
        #expect(!Capture.isTransient("\(home)/Desktop/foto.png")) // dal Finder: resta un file, incollarlo lo copia
        #expect(!Capture.isTransient("/Volumes/CHIAVETTA/foto.png"))
    }
}
