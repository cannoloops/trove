import Foundation
import Testing
@testable import Trove

@Suite struct DiskAccessTests {
    @Test func accessIsReadFromTheSharedClipboardFolder() {
        #expect(DiskAccess.granted(openErrno: 0) == true)
        #expect(DiskAccess.granted(openErrno: EPERM) == false)
        #expect(DiskAccess.granted(openErrno: EACCES) == false)
        #expect(DiskAccess.granted(openErrno: ENOENT) == nil) // Mac senza Appunti condivisi: niente da chiedere
    }

    @Test func onlyAPhotoFromTheSharedClipboardIsBlocked() {
        let photo = DiskAccess.folder.appendingPathComponent("items/X/IMG_1.jpeg")
        #expect(DiskAccess.blocks([photo], granted: false))
        #expect(!DiskAccess.blocks([photo], granted: true))
        #expect(!DiskAccess.blocks([photo], granted: nil))
        #expect(!DiskAccess.blocks([URL(fileURLWithPath: "/tmp/IMG_1.jpeg")], granted: false))
        #expect(!DiskAccess.blocks([], granted: false))
    }
}
