import Foundation
import Testing
@testable import MenuBarCore

private func asset(_ id: String, _ name: String = "IMG_0001.HEIC", size: Int64 = 100) -> ICloudAsset {
    let id7 = String(Data(id.utf8).base64EncodedString().prefix(7))
    return ICloudAsset(id: id, id7: id7, name: name, size: size, date: 1_700_000_000)
}

private func file(_ name: String, size: Int64 = 100, in folder: String = "/d/2026/12/01") -> LocalFile {
    LocalFile(path: "\(folder)/\(name)", name: name, size: size, modified: 1_700_000_000)
}

private func listing(deleted: [ICloudAsset]? = [], hidden: [ICloudAsset]? = [], complete: Bool = true, ok: Bool = true) -> ICloudListing {
    ICloudListing(ok: ok, complete: complete, deleted: deleted, hidden: hidden)
}

private func plan(_ l: ICloudListing, _ files: [LocalFile], useID7: Bool = true, mirrored: Set<String> = [],
                  book: MirrorBookkeeping = MirrorBookkeeping(), deleted: Bool = true, hidden: Bool = true) -> MirrorPlan {
    makeMirrorPlan(listing: l, files: LocalFileIndex(files: files), useID7: useID7, alreadyMirrored: mirrored,
                   bookkeeping: book, mirrorDeleted: deleted, mirrorHidden: hidden)
}

@Suite struct ParseTests {
    @Test func parsesTheHelperAnswer() {
        let out = #"{"version": 1, "ok": true, "complete": true, "generated": 1, "deleted": [{"id": "A1", "id7": "QTE=", "name": "IMG_1.HEIC", "size": 5, "date": 7}], "hidden": []}"#
        let l = parseICloudListing("some warning\n" + out + "\n")
        #expect(l.isUsable)
        #expect(l.deleted?.first?.name == "IMG_1.HEIC")
        #expect(l.hidden?.isEmpty == true)
    }

    @Test func garbageIsNeverUsable() {
        #expect(!parseICloudListing("Traceback (most recent call last)").isUsable)
        #expect(!parseICloudListing("").isUsable)
        #expect(!parseICloudListing(#"{"ok": true}"#).isUsable)  // not complete
        #expect(!parseICloudListing(#"{"ok": false, "error": "unavailable", "message": "503"}"#).isUsable)
    }
}

@Suite struct MatchTests {
    @Test func matchesByID7AtTheEndOfTheName() {
        let a = asset("AbCdEfGhIj")
        let files = [file("IMG_0001_\(a.id7).HEIC"), file("IMG_0001_\(a.id7).HEIC.xmp"), file("IMG_0001_ZZZZZZZ.HEIC")]
        let found = LocalFileIndex(files: files).files(for: a, useID7: true)
        #expect(found.map(\.name).sorted() == ["IMG_0001_\(a.id7).HEIC", "IMG_0001_\(a.id7).HEIC.xmp"])
    }

    @Test func id7InTheMiddleOfAWordIsNotAMatch() {
        let a = asset("AbCdEfGhIj")
        // "xx<id7>" is not a separate part of the name
        #expect(LocalFileIndex(files: [file("IMG_xx\(a.id7).HEIC")]).files(for: a, useID7: true).isEmpty)
    }

    @Test func matchesByNameAndSizeWithoutID7() {
        let a = asset("X1", "IMG_7.HEIC", size: 42)
        let idx = LocalFileIndex(files: [file("IMG_7.HEIC", size: 42), file("IMG_7.HEIC", size: 43, in: "/d/other"),
                                         file("IMG_7.HEIC.xmp", size: 3), file("IMG_7-42.HEIC", size: 42, in: "/d/dup")])
        let found = idx.files(for: a, useID7: false).map(\.path)
        #expect(found == ["/d/2026/12/01/IMG_7.HEIC", "/d/2026/12/01/IMG_7.HEIC.xmp", "/d/dup/IMG_7-42.HEIC"])
    }

    @Test func nameWithForbiddenCharactersIsCleanedLikeIcloudpd() {
        let a = asset("X1", "a:b.HEIC", size: 1)
        #expect(LocalFileIndex(files: [file("a_b.HEIC", size: 1)]).files(for: a, useID7: false).count == 1)
    }
}

@Suite struct PlanTests {
    @Test func deletedFilesAreOffered_andHandledOnesAreNot() {
        let a = asset("AAAA1111"), b = asset("BBBB2222")
        let fa = file("IMG_1_\(a.id7).HEIC"), fb = file("IMG_2_\(b.id7).HEIC")
        let p = plan(listing(deleted: [a, b]), [fa, fb], mirrored: [fb.path])
        #expect(p.deletions.map(\.path) == [fa.path])
        #expect(p.photoCount == 1)
    }

    @Test func sidecarsGoWithTheirPhotoButDoNotCount() {
        let a = asset("AAAA1111")
        let p = plan(listing(deleted: [a]), [file("IMG_1_\(a.id7).HEIC"), file("IMG_1_\(a.id7).HEIC.xmp")])
        #expect(p.deletions.count == 2)
        #expect(p.photoCount == 1)
    }

    @Test func nothingHappensForAnUnusableListing() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        #expect(plan(listing(deleted: [a], complete: false), [f]).isEmpty)
        #expect(plan(listing(deleted: [a], ok: false), [f]).isEmpty)
    }

    @Test func hiddenPhotoIsHiddenOnce_andTheFileStays() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        let p = plan(listing(hidden: [a]), [f])
        #expect(p.hides.map(\.id7) == [a.id7])
        #expect(p.deletions.isEmpty)
        var book = MirrorBookkeeping()
        book.markHidden(p.hides)
        #expect(plan(listing(hidden: [a]), [f], book: book).isEmpty)
    }

    @Test func hiddenPhotoWithoutLocalFileIsIgnored() {
        #expect(plan(listing(hidden: [asset("AAAA1111")]), []).isEmpty)
    }

    @Test func deletedBeatsHidden() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        let p = plan(listing(deleted: [a], hidden: [a]), [f])
        #expect(p.deletions.count == 1)
        #expect(p.hides.isEmpty)
    }

    @Test func unhideNeedsTwoPassesInARow() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        var book = MirrorBookkeeping()
        book.markHidden([(a.id7, TrashCandidate(name: f.name, size: 100, createdUnix: 1, trashedUnix: 0, path: f.path))])

        let first = plan(listing(hidden: []), [f], book: book)
        #expect(first.unhides.isEmpty)  // missing once: only noted
        #expect(first.bookkeeping.absentOnce == [a.id7])

        let second = plan(listing(hidden: []), [f], book: first.bookkeeping)
        #expect(second.unhides.map(\.id7) == [a.id7])
    }

    @Test func aPhotoThatComesBackIntoTheHiddenListIsNotUnhidden() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        var book = MirrorBookkeeping()
        book.markHidden([(a.id7, TrashCandidate(name: f.name, size: 100, createdUnix: 1, trashedUnix: 0, path: f.path))])
        book.absentOnce = [a.id7]
        let p = plan(listing(hidden: [a]), [f], book: book)
        #expect(p.unhides.isEmpty)
        #expect(p.bookkeeping.absentOnce.isEmpty)
    }

    @Test func onlyPhotosTheAppHidItselfAreUnhidden() {
        // nothing in the bookkeeping: an empty Hidden list unhides nothing
        let a = asset("AAAA1111")
        #expect(plan(listing(hidden: []), [file("IMG_1_\(a.id7).HEIC")]).unhides.isEmpty)
    }

    @Test func hiddenThenDeletedLeavesTheBookkeeping() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        var book = MirrorBookkeeping()
        book.markHidden([(a.id7, TrashCandidate(name: f.name, size: 100, createdUnix: 1, trashedUnix: 0, path: f.path))])
        let p = plan(listing(deleted: [a], hidden: []), [f], book: book)
        #expect(p.unhides.isEmpty)
        #expect(p.bookkeeping.hiddenByApp.isEmpty)
        #expect(p.deletions.count == 1)
    }

    @Test func switchesTurnThePartsOff() {
        let a = asset("AAAA1111"), b = asset("BBBB2222")
        let files = [file("IMG_1_\(a.id7).HEIC"), file("IMG_2_\(b.id7).HEIC")]
        let l = listing(deleted: [a], hidden: [b])
        #expect(plan(l, files, deleted: false, hidden: true).deletions.isEmpty)
        #expect(plan(l, files, deleted: true, hidden: false).hides.isEmpty)
    }
}
