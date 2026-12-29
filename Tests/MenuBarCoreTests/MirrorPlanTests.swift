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

// MARK: - photos that exist only in the Photos library (mocked library, no PhotoKit)

private func lib(_ id: String, _ name: String, size: Int64? = 100, created: Int64 = 1_700_000_000, hidden: Bool = false) -> LibraryAsset {
    LibraryAsset(localId: id, resources: [LibraryResource(name: name, size: size)], created: created, isHidden: hidden)
}

@Suite struct LibraryMatchTests {
    @Test func sameNameSizeAndDateMatches() {
        let a = asset("AAAA1111", "IMG_7175.PNG", size: 100)
        let r = matchLibrary(icloud: [a], library: [lib("L1", "img_7175.png", created: 1_700_000_090)])
        #expect(r.matches.map(\.library.localId) == ["L1"])
    }

    @Test func differentSizeIsPartialAndNeverMatched() {
        let a = asset("AAAA1111", "IMG_7175.PNG", size: 100)
        let r = matchLibrary(icloud: [a], library: [lib("L1", "IMG_7175.PNG", size: 101)])
        #expect(r.matches.isEmpty && r.partial.count == 1)
        #expect(matchLibrary(icloud: [a], library: [lib("L1", "IMG_7175.PNG", size: nil)]).matches.isEmpty)
    }

    @Test func dateOutsideTheToleranceIsNoMatch() {
        let a = asset("AAAA1111", "IMG_7175.PNG")
        #expect(matchLibrary(icloud: [a], library: [lib("L1", "IMG_7175.PNG", created: 1_700_000_121)]).matches.isEmpty)
    }

    @Test func twoCandidatesAreAmbiguous() {
        let a = asset("AAAA1111", "IMG_7175.PNG")
        let r = matchLibrary(icloud: [a], library: [lib("L1", "IMG_7175.PNG"), lib("L2", "IMG_7175.PNG", created: 1_700_000_010)])
        #expect(r.matches.isEmpty && r.ambiguous.count == 1)
    }

    @Test func oneLibraryPhotoFittingTwoICloudPhotosIsAmbiguousForBoth() {
        let a = asset("AAAA1111", "IMG_7175.PNG"), b = asset("BBBB2222", "IMG_7175.PNG")
        let r = matchLibrary(icloud: [a, b], library: [lib("L1", "IMG_7175.PNG")])
        #expect(r.matches.isEmpty && r.ambiguous.count == 2)
    }

    @Test func id7InTheLibraryNameIsExact() {
        let a = asset("AAAA1111", "IMG_7175.PNG", size: 5)
        let r = matchLibrary(icloud: [a], library: [lib("L1", "IMG_7175_\(a.id7).PNG", size: 9, created: 5)])
        #expect(r.matches.count == 1)
    }

    @Test func aPhotoWithAFileIsHandledOnce() {
        let a = asset("AAAA1111", "IMG_7175.PNG")
        let l = lib("L1", "IMG_7175_\(a.id7).PNG")
        let p = makeLibraryPlan(listing: listing(deleted: [a]), library: [l], handledID7: [a.id7], handledNames: [],
                                bookkeeping: MirrorBookkeeping(), mirrorDeleted: true, mirrorHidden: true)
        #expect(p.isEmpty)
        let q = makeLibraryPlan(listing: listing(deleted: [a]), library: [l], handledID7: [], handledNames: [l.resources[0].name.uppercased()],
                                bookkeeping: MirrorBookkeeping(), mirrorDeleted: true, mirrorHidden: true)
        #expect(q.isEmpty)
    }

    @Test func fileBasedPlanReportsWhatItHandles() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        let p = plan(listing(deleted: [a]), [f])
        #expect(p.handledID7 == [a.id7] && p.handledNames == [f.name.uppercased()])
    }

    @Test func deletedHiddenAndUnhidePlan() {
        let d = asset("DDDD1111", "IMG_1.PNG"), h = asset("HHHH2222", "IMG_2.PNG"), both = asset("BBBB3333", "IMG_3.PNG")
        let library = [lib("L1", "IMG_1.PNG"), lib("L2", "IMG_2.PNG"), lib("L3", "IMG_3.PNG")]
        let p = makeLibraryPlan(listing: listing(deleted: [d, both], hidden: [h, both]), library: library, handledID7: [],
                                handledNames: [], bookkeeping: MirrorBookkeeping(), mirrorDeleted: true, mirrorHidden: true)
        #expect(p.deletions.map(\.library.localId) == ["L1", "L3"])
        #expect(p.hides.map(\.library.localId) == ["L2"])
    }

    @Test func switchesAndAlreadyHiddenAreRespected() {
        let h = asset("HHHH2222", "IMG_2.PNG")
        let hiddenAlready = [lib("L2", "IMG_2.PNG", hidden: true)]
        #expect(makeLibraryPlan(listing: listing(hidden: [h]), library: hiddenAlready, handledID7: [], handledNames: [],
                                bookkeeping: MirrorBookkeeping(), mirrorDeleted: true, mirrorHidden: true).isEmpty)
        #expect(makeLibraryPlan(listing: listing(hidden: [h]), library: [lib("L2", "IMG_2.PNG")], handledID7: [], handledNames: [],
                                bookkeeping: MirrorBookkeeping(), mirrorDeleted: true, mirrorHidden: false).isEmpty)
    }

    @Test func libraryUnhideNeedsTwoPassesAndOnlyForWhatTheAppHid() {
        var book = MirrorBookkeeping()
        book.markLibraryHidden([("HHHH", "L2", "IMG_2.PNG")])
        let first = makeLibraryPlan(listing: listing(hidden: []), library: [], handledID7: [], handledNames: [],
                                    bookkeeping: book, mirrorDeleted: true, mirrorHidden: true)
        #expect(first.unhides.isEmpty && first.bookkeeping.libraryAbsentOnce == ["HHHH"])
        let second = makeLibraryPlan(listing: listing(hidden: []), library: [], handledID7: [], handledNames: [],
                                     bookkeeping: first.bookkeeping, mirrorDeleted: true, mirrorHidden: true)
        #expect(second.unhides.map(\.localId) == ["L2"])
    }

    @Test func oldBookkeepingFilesStillLoad() throws {
        let old = #"{"hiddenByApp": {}, "absentOnce": ["x"]}"#
        let book = try JSONDecoder().decode(MirrorBookkeeping.self, from: Data(old.utf8))
        #expect(book.absentOnce == ["x"] && book.libraryHidden.isEmpty)
    }
}

// MARK: - cool-down of the helper

private func saved(age: TimeInterval, now: Date, deleted: [ICloudAsset] = [], hidden: [ICloudAsset] = []) -> ICloudListing {
    ICloudListing(ok: true, complete: true, deleted: deleted, hidden: hidden, generated: now.timeIntervalSince1970 - age)
}

private let coolDown = ICloudListing(ok: false, error: "backoff", message: "The last run was 29 seconds ago; not asking iCloud again so soon.")

@Suite struct CoolDownTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func coolDownWithoutASavedListIsSkippedAndNoFailure() {
        let r = resolveListing(answer: coolDown, saved: nil, now: now)
        #expect(r.listing == nil)
        if case .skipped = r.source {} else { Issue.record("expected skipped, got \(r.source)") }
    }

    @Test func coolDownUsesTheSavedListWhenYoungerThanTwoHours() {
        let s = saved(age: 600, now: now)
        let r = resolveListing(answer: coolDown, saved: s, now: now)
        #expect(r.source == .saved(ageSeconds: 600))
        #expect(r.listing?.isUsable == true)
    }

    @Test func aSavedListOlderThanTwoHoursIsNotUsed() {
        let r = resolveListing(answer: coolDown, saved: saved(age: 7300, now: now), now: now)
        #expect(r.listing == nil)
        if case .skipped = r.source {} else { Issue.record("expected skipped") }
    }

    @Test func aRealFailureIsAFailureAndNeverUsesTheSavedList() {
        let r = resolveListing(answer: ICloudListing(ok: false, error: "unavailable", message: "503"), saved: saved(age: 10, now: now), now: now)
        #expect(r.listing == nil)
        #expect(r.source == .failed(message: "503", needsSignIn: false))
        let s = resolveListing(answer: ICloudListing(ok: false, error: "sign_in_needed", message: "x"), saved: nil, now: now)
        #expect(s.source == .failed(message: "x", needsSignIn: true))
    }

    @Test func aFreshAnswerWins() {
        let fresh = saved(age: 0, now: now)
        #expect(resolveListing(answer: fresh, saved: saved(age: 5000, now: now), now: now).source == .fresh)
    }

    /// A switch turned on after the last run: the saved list (both lists were read) gives the plan without iCloud.
    @Test func aSwitchTurnedOnLaterTakesEffectFromTheSavedList() {
        let a = asset("HHHH2222")
        let f = file("IMG_2_\(a.id7).HEIC")
        let s = saved(age: 120, now: now, hidden: [a])
        let r = resolveListing(answer: coolDown, saved: s, now: now)
        let before = plan(r.listing!, [f], hidden: false)
        #expect(before.hides.isEmpty)
        let after = plan(r.listing!, [f], hidden: true)  // the switch is on now
        #expect(after.hides.map(\.id7) == [a.id7])
    }

    /// Sync now right after a skip: the same saved list gives the same plan again.
    @Test func syncNowAfterASkipRunsThePlanFromTheSavedListAgain() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        let s = saved(age: 30, now: now, deleted: [a])
        let first = resolveListing(answer: coolDown, saved: s, now: now)
        let second = resolveListing(answer: coolDown, saved: s, now: now.addingTimeInterval(60))
        #expect(plan(first.listing!, [f]).deletions.count == 1)
        #expect(plan(second.listing!, [f]).deletions.count == 1)
    }

    /// The same saved list seen twice is still one observation: it must never unhide.
    @Test func aSavedListNeverCountsAsASecondAbsence() {
        let a = asset("AAAA1111")
        let f = file("IMG_1_\(a.id7).HEIC")
        var book = MirrorBookkeeping()
        book.markHidden([(a.id7, TrashCandidate(name: f.name, size: 100, createdUnix: 1, trashedUnix: 0, path: f.path))])
        book.absentOnce = [a.id7]
        let empty = saved(age: 60, now: now)
        let p = makeMirrorPlan(listing: empty, files: LocalFileIndex(files: [f]), useID7: true, alreadyMirrored: [],
                               bookkeeping: book, mirrorDeleted: true, mirrorHidden: true, observe: false)
        #expect(p.unhides.isEmpty)
        #expect(p.bookkeeping.absentOnce == [a.id7])
        let fresh = makeMirrorPlan(listing: empty, files: LocalFileIndex(files: [f]), useID7: true, alreadyMirrored: [],
                                   bookkeeping: book, mirrorDeleted: true, mirrorHidden: true)
        #expect(fresh.unhides.count == 1)
    }
}

// MARK: - photos gone from iCloud entirely

private func activeListing(active: [String], deleted: [ICloudAsset] = [], hidden: [ICloudAsset] = [], complete: Bool = true) -> ICloudListing {
    var l = ICloudListing(ok: true, complete: true, deleted: deleted, hidden: hidden)
    l.active = complete ? active : nil
    l.activeComplete = complete
    return l
}

private func goneFile(_ id7: String, created: Int64 = 100, in name: String = "IMG_7155") -> LocalFile {
    LocalFile(path: "/d/\(name)_\(id7).HEIC", name: "\(name)_\(id7).HEIC", size: 10, modified: 5, created: created)
}

@Suite struct GoneTests {
    let day: Double = 24 * 3600

    @Test func nameParsing() {
        #expect(goneID7(fileName: "IMG_7155_QVhLYnZ.HEIC") == "QVhLYnZ")
        #expect(goneID7(fileName: "IMG_7155_QVhLYnZ.HEIC.xmp") == nil)  // a sidecar is not a photo
        #expect(goneID7(fileName: "Screen_Capture.png") == nil)  // 7 letters, but not an id7 (no "Q")
        #expect(goneID7(fileName: "IMG_7155.HEIC") == nil)
        #expect(goneID7(fileName: "QVhLYnZ.HEIC") == nil)  // no "_" before it
    }

    @Test func absentInTwoCompleteRunsADayApartIsACandidate() {
        var s = GoneState()
        let f = [goneFile("QVhLYnZ")]
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000)
        #expect(goneCandidates(state: s, files: f).isEmpty)  // once is not enough
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000 + day + 1)
        #expect(goneCandidates(state: s, files: f).map(\.id7) == ["QVhLYnZ"])
    }

    @Test func twoRunsLessThanADayApartCountOnce() {
        var s = GoneState()
        let f = [goneFile("QVhLYnZ")]
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000)
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000 + 3600)
        #expect(goneCandidates(state: s, files: f).isEmpty)
    }

    @Test func oneRunWhereItIsPresentResets() {
        var s = GoneState()
        let f = [goneFile("QVhLYnZ")]
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000)
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11", "QVhLYnZ"]), files: f, now: 1000 + day)
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000 + 2 * day + 10)
        #expect(goneCandidates(state: s, files: f).isEmpty)  // one absence again, not two
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000 + 3 * day + 20)
        #expect(goneCandidates(state: s, files: f).count == 1)
    }

    @Test func presentInDeletedOrHiddenIsPresent() {
        var s = GoneState()
        let f = [goneFile("QVhLYnZ")]
        let d = ICloudAsset(id: "x", id7: "QVhLYnZ", name: "", size: 0, date: 0)
        for i in 0..<3 {
            recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"], deleted: [d]), files: f, now: 1000 + Double(i) * (day + 1))
        }
        #expect(goneCandidates(state: s, files: f).isEmpty)
    }

    @Test func partialOrIncompleteRunsChangeNothing() {
        var s = GoneState()
        let f = [goneFile("QVhLYnZ")]
        #expect(!recordGoneRun(state: &s, listing: activeListing(active: [], complete: false), files: f, now: 1000))
        #expect(!recordGoneRun(state: &s, listing: ICloudListing(ok: false, error: "unavailable"), files: f, now: 1000))
        var noActive = ICloudListing(ok: true, complete: true, deleted: [], hidden: [])
        noActive.activeSkipped = "last run was 3 hours ago"
        #expect(!recordGoneRun(state: &s, listing: noActive, files: f, now: 1000))
        #expect(s == GoneState())
        // an empty "complete" active list is not believed either
        #expect(!recordGoneRun(state: &s, listing: activeListing(active: []), files: f, now: 1000))
    }

    @Test func idCollisionMeansPresentNeverGone() {
        // another iCloud photo has the same id7 as this file: the file looks present
        var s = GoneState()
        let f = [goneFile("QVhLYnZ")]
        for i in 0..<3 {
            recordGoneRun(state: &s, listing: activeListing(active: ["QVhLYnZ"]), files: f, now: 1000 + Double(i) * (day + 1))
        }
        #expect(goneCandidates(state: s, files: f).isEmpty)
    }

    @Test func aFileNeverSeenPresentNeedsToHaveBeenDownloadedBeforeTheFirstRun() {
        var s = GoneState()
        let old = goneFile("QOld001", created: 500)       // downloaded before the first run
        let new = goneFile("QNew001", created: 5000, in: "IMG_1")  // arrived after it
        let files = [old, new]
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: files, now: 1000)
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: files, now: 1000 + day + 1)
        #expect(goneCandidates(state: s, files: files).map(\.id7) == ["QOld001"])
    }

    @Test func aFileSeenPresentOnceQualifiesWhateverItsAge() {
        var s = GoneState()
        let f = [goneFile("QNew001", created: 5000)]
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11", "QNew001"]), files: f, now: 1000)
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000 + day + 1)
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000 + 2 * day + 2)
        #expect(goneCandidates(state: s, files: f).count == 1)
    }

    @Test func aRunWhereMostFilesAreAbsentCountsNoAbsence() {
        var s = GoneState()
        let files = (0..<12).map { goneFile(String(format: "QF%05d", $0), in: "IMG_\($0)") }
        for i in 0..<3 {
            recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: files, now: 1000 + Double(i) * (day + 1))
        }
        #expect(goneCandidates(state: s, files: files).isEmpty)
    }

    @Test func filesThatLeftTheDiskAreForgotten() {
        var s = GoneState()
        let f = [goneFile("QVhLYnZ")]
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: f, now: 1000)
        recordGoneRun(state: &s, listing: activeListing(active: ["QOther11"]), files: [], now: 1000 + day + 1)
        #expect(s.entries.isEmpty)
    }
}

// MARK: - the window of the newest photos, and deleting in iCloud without full-library reads

private let t0: Int64 = 1_800_000_000
private let dayS: Int64 = 86_400

private func windowListing(ids: [String], dates: [Int64], deleted: [ICloudAsset] = [], hidden: [ICloudAsset] = [],
                           generated: Double = Double(t0), complete: Bool = true) -> ICloudListing {
    var l = ICloudListing(ok: true, complete: true, deleted: deleted, hidden: hidden, generated: generated)
    l.recentActive = zip(ids, dates).map { ICloudRecent(id: "id-\($0)", id7: $0, date: $1) }
    l.recentActiveComplete = complete
    return l
}

/// a window of 6 photos, one every two days, newest at `t0`
private let windowDates: [Int64] = (0..<6).map { t0 - Int64($0) * 2 * dayS }
private let windowIDs = ["QWin000", "QWin001", "QWin002", "QWin003", "QWin004", "QWin005"]

private func fileAt(_ id7: String, date: Int64, name: String = "IMG_9") -> LocalFile {
    LocalFile(path: "/d/\(name)_\(id7).HEIC", name: "\(name)_\(id7).HEIC", size: 1, modified: date, created: 1)
}

@Suite struct RecentWindowTests {
    @Test func aFileInsideTheWindowThatIsAbsentBecomesACandidateAfterTwoObservationsFortyFiveMinutesApart() {
        var s = GoneState()
        let f = [fileAt("QGone01", date: t0 - 3 * dayS)]
        let l = windowListing(ids: windowIDs, dates: windowDates)
        recordRecentGoneRun(state: &s, listing: l, files: f, now: 1000)
        #expect(recentGoneCandidates(state: s, files: f).isEmpty)
        recordRecentGoneRun(state: &s, listing: l, files: f, now: 1000 + 30 * 60)  // too soon: counts as the same
        #expect(recentGoneCandidates(state: s, files: f).isEmpty)
        recordRecentGoneRun(state: &s, listing: l, files: f, now: 1000 + 46 * 60)
        let c = recentGoneCandidates(state: s, files: f)
        #expect(c.map(\.id7) == ["QGone01"])
        #expect(c[0].reason == goneReasonRecent)
    }

    @Test func presentInTheWindowResets() {
        var s = GoneState()
        let f = [fileAt("QGone01", date: t0 - 3 * dayS)]
        recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: windowDates), files: f, now: 0)
        recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: windowDates, hidden: [ICloudAsset(id: "x", id7: "QGone01", name: "", size: 0, date: 0)]), files: f, now: 3600)
        recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: windowDates), files: f, now: 7200)
        #expect(recentGoneCandidates(state: s, files: f).isEmpty)  // reset: only one absence again
    }

    @Test func recentlyDeletedAndHiddenCountAsPresent() {
        var s = GoneState()
        let f = [fileAt("QGone01", date: t0 - 3 * dayS)]
        let d = ICloudAsset(id: "x", id7: "QGone01", name: "", size: 0, date: 0)
        for i in 0..<3 {
            recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: windowDates, deleted: [d]), files: f, now: Double(i) * 3600)
        }
        #expect(recentGoneCandidates(state: s, files: f).isEmpty)
    }

    @Test func idCollisionMeansPresent() {
        var s = GoneState()
        let f = [fileAt("QWin002", date: t0 - 3 * dayS)]  // same id7 as a photo of the window
        for i in 0..<3 { recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: windowDates), files: f, now: Double(i) * 3600) }
        #expect(recentGoneCandidates(state: s, files: f).isEmpty)
    }

    @Test func theBoundaryMarginAndOutsideOfTheWindow() {
        let oldest = windowDates.last!
        var s = GoneState()
        let atMargin = fileAt("QEdge01", date: oldest + dayS)          // not strictly newer than oldest + 1 day
        let justInside = fileAt("QEdge02", date: oldest + dayS + 1)
        let older = fileAt("QEdge03", date: oldest - 5 * dayS)
        let newer = fileAt("QEdge04", date: t0 + 10)
        let files = [atMargin, justInside, older, newer]
        for i in 0..<3 { recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: windowDates), files: files, now: Double(i) * 3600) }
        #expect(recentGoneCandidates(state: s, files: files).map(\.id7) == ["QEdge02"])
    }

    @Test func unorderedIncompleteOrUndatedWindowsAreRejected() {
        var s = GoneState()
        let f = [fileAt("QGone01", date: t0 - 3 * dayS)]
        var unordered = windowDates; unordered.swapAt(1, 3)
        #expect(!recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: unordered), files: f, now: 0))
        #expect(!recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: windowDates, complete: false), files: f, now: 0))
        #expect(!recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: [0, 0, 0, 0, 0, 0]), files: f, now: 0))
        var noLists = windowListing(ids: windowIDs, dates: windowDates); noLists.deleted = nil
        #expect(!recordRecentGoneRun(state: &s, listing: noLists, files: f, now: 0))
        #expect(s == GoneState())
    }

    @Test func aWindowThatMissesMostFilesJudgesNothing() {
        var s = GoneState()
        let files = (0..<12).map { fileAt(String(format: "QM%05d", $0), date: t0 - dayS * 3 / 2, name: "IMG_\($0)") }
        for i in 0..<3 { recordRecentGoneRun(state: &s, listing: windowListing(ids: windowIDs, dates: windowDates), files: files, now: Double(i) * 3600) }
        #expect(recentGoneCandidates(state: s, files: files).isEmpty)
    }

    @Test func theFourFilesOfTheRealAccountShapeBecomeCandidates() {
        var s = GoneState()
        let gone = ["QVhNWjY", "QVdDUmN", "QVNUTEV", "QVhLYnZ"]
        let files = gone.enumerated().map { fileAt($0.element, date: t0 - Int64($0.offset) * 600 - dayS * 3 / 2, name: "IMG_715\($0.offset + 2)") }
            + [fileAt("QWin001", date: windowDates[1])]
        let l = windowListing(ids: windowIDs, dates: windowDates)
        recordRecentGoneRun(state: &s, listing: l, files: files, now: 0)
        #expect(allGoneCandidates(state: s, files: files).isEmpty)
        recordRecentGoneRun(state: &s, listing: l, files: files, now: 46 * 60)
        #expect(Set(allGoneCandidates(state: s, files: files).map(\.id7)) == Set(gone))
    }

    @Test func oldStateFilesStillLoad() throws {
        let old = #"{"firstRun": 5, "entries": {}}"#
        let s = try JSONDecoder().decode(GoneState.self, from: Data(old.utf8))
        #expect(s.firstRun == 5 && s.recent.isEmpty)
    }
}

private func trash(_ id7: String, date: Int64) -> TrashCandidate {
    TrashCandidate(name: "IMG_1_\(id7).HEIC", size: 1, createdUnix: date, trashedUnix: 0, path: "/d/IMG_1_\(id7).HEIC")
}

@Suite struct ICloudDeleteClassificationTests {
    let now = Date(timeIntervalSince1970: Double(t0) + 600)

    @Test func inRecentlyDeletedIsAlreadyDeleted() {
        let d = ICloudAsset(id: "x", id7: "QDel001", name: "", size: 0, date: 0)
        let l = windowListing(ids: windowIDs, dates: windowDates, deleted: [d])
        #expect(classifyForICloudDelete(trash("QDel001", date: t0 - dayS), snapshot: l, goneState: GoneState(), now: now) == .alreadyDeleted)
    }

    @Test func hiddenCannotBeReachedByDeleteList() {
        let h = ICloudAsset(id: "x", id7: "QHid001", name: "", size: 0, date: 0)
        let l = windowListing(ids: windowIDs, dates: windowDates, hidden: [h])
        #expect(classifyForICloudDelete(trash("QHid001", date: t0 - dayS), snapshot: l, goneState: GoneState(), now: now) == .hidden)
    }

    @Test func presentInTheWindowIsSent() {
        let l = windowListing(ids: windowIDs, dates: windowDates)
        #expect(classifyForICloudDelete(trash("QWin002", date: windowDates[2]), snapshot: l, goneState: GoneState(), now: now) == .send)
    }

    @Test func absentFromTheWindowWhileInsideItIsGone() {
        let l = windowListing(ids: windowIDs, dates: windowDates)
        if case .gone = classifyForICloudDelete(trash("QGone01", date: t0 - 3 * dayS), snapshot: l, goneState: GoneState(), now: now) {} else {
            Issue.record("expected gone")
        }
    }

    @Test func olderThanTheWindowIsSentUnlessTheLibraryReadSaysGone() {
        let l = windowListing(ids: windowIDs, dates: windowDates)
        let old = trash("QOld001", date: windowDates.last! - 30 * dayS)
        #expect(classifyForICloudDelete(old, snapshot: l, goneState: GoneState(), now: now) == .send)
        var s = GoneState()
        var e = GoneObservation(); e.absentRuns = [1, 2]
        s.entries["QOld001"] = e
        if case .gone = classifyForICloudDelete(old, snapshot: l, goneState: s, now: now) {} else { Issue.record("expected gone") }
    }

    @Test func noUsableSnapshotMeansWait() {
        let t = trash("QWin002", date: windowDates[2])
        #expect(classifyForICloudDelete(t, snapshot: nil, goneState: GoneState(), now: now) == .noSnapshot)
        let stale = windowListing(ids: windowIDs, dates: windowDates, generated: Double(t0) - 3 * 3600)
        #expect(classifyForICloudDelete(t, snapshot: stale, goneState: GoneState(), now: now) == .noSnapshot)
        #expect(classifyForICloudDelete(t, snapshot: ICloudListing(ok: false, error: "backoff"), goneState: GoneState(), now: now) == .noSnapshot)
    }

    @Test func aNameWithoutAnID7IsSentAsBefore() {
        let t = TrashCandidate(name: "IMG_1.HEIC", size: 1, createdUnix: t0, trashedUnix: 0, path: "/d/IMG_1.HEIC")
        #expect(classifyForICloudDelete(t, snapshot: nil, goneState: GoneState(), now: now) == .send)
    }
}

@Suite struct DeleteRetryTests {
    @Test func onlyRealFailuresAreRetried() {
        #expect(deleteListShouldRetry(exitCode: 2, output: "boom"))
        #expect(deleteListShouldRetry(exitCode: 1, output: "Delete list summary: deleted=0 not_found=0 failed=1 ambiguous=0"))
    }

    @Test func onlyNotFoundIsDoneAndNotRetried() {
        #expect(!deleteListShouldRetry(exitCode: 1, output: "Delete list summary: deleted=0 not_found=2 failed=0 ambiguous=0"))
    }

    @Test func aRunKilledByOurOwnStopIsNotRetried() {
        #expect(!deleteListShouldRetry(exitCode: 15, output: "Scanned 16000 assets"))
        #expect(!deleteListShouldRetry(exitCode: 143, output: ""))
    }
}

// MARK: - deletions on the Mac seen through the change history, and purging in iCloud

private func known(_ name: String, size: Int64 = 10, created: Int64 = 100) -> KnownAsset { KnownAsset(name: name, size: size, created: created) }

@Suite struct MacDeletionTests {
    @Test func aDeletedKnownPhotoIsReportedEvenIfItWasNeverSeenInTheTrash() {
        var index = AssetIndex()
        index.assets["L1"] = known("IMG_1_QAAAAAA.HEIC")
        let gone = applyHistory(index: &index, delta: HistoryDelta(inserted: [], deleted: ["L1", "L-not-ours"]))
        #expect(gone == [known("IMG_1_QAAAAAA.HEIC")])
        #expect(index.assets.isEmpty)
    }

    @Test func aPhotoAddedAndDeletedBetweenTwoLooksIsStillReported() {
        var index = AssetIndex()
        let gone = applyHistory(index: &index, delta: HistoryDelta(inserted: [("L2", known("IMG_2.HEIC")), ("L3", nil)], deleted: ["L2", "L3"]))
        #expect(gone == [known("IMG_2.HEIC")])
    }

    @Test func aPhotoThatIsNotOursIsNeverKept() {
        var index = AssetIndex()
        _ = applyHistory(index: &index, delta: HistoryDelta(inserted: [("L4", nil)], deleted: []))
        #expect(index.assets.isEmpty)
    }

    @Test func theLogKeepsEntriesForThirtyFiveDaysAndNoDuplicates() {
        var log: [MacDeleted] = []
        recordMacDeleted(&log, assets: [known("IMG_1_QAAAAAA.HEIC")], now: 0)
        recordMacDeleted(&log, assets: [known("IMG_1_QAAAAAA.HEIC")], now: 10)
        #expect(log.count == 1)
        recordMacDeleted(&log, assets: [], now: 36 * 86400)
        #expect(log.isEmpty)
    }

    private func snapshot(deleted: [String], age: Double = 60) -> ICloudListing {
        ICloudListing(ok: true, complete: true,
                      deleted: deleted.map { ICloudAsset(id: "id-\($0)", id7: $0, name: "", size: 0, date: 0) }, hidden: [],
                      generated: Date().timeIntervalSince1970 - age)
    }

    @Test func purgeNeedsBothDeletedOnTheMacAndInICloudsRecentlyDeleted() {
        let log = [MacDeleted(name: "IMG_1_QAAAAAA.HEIC", size: 1, created: 1, at: 0), MacDeleted(name: "IMG_2_QBBBBBB.HEIC", size: 1, created: 1, at: 0)]
        let c = purgeCandidates(log: log, snapshot: snapshot(deleted: ["QAAAAAA", "QCCCCCC"]))
        #expect(c.map(\.name) == ["IMG_1_QAAAAAA.HEIC"])  // QBBBBBB is not in iCloud's Recently Deleted; QCCCCCC was not deleted on the Mac
    }

    @Test func noPurgeWithoutAUsableFreshSnapshot() {
        let log = [MacDeleted(name: "IMG_1_QAAAAAA.HEIC", size: 1, created: 1, at: 0)]
        #expect(purgeCandidates(log: log, snapshot: nil).isEmpty)
        #expect(purgeCandidates(log: log, snapshot: snapshot(deleted: ["QAAAAAA"], age: 3 * 3600)).isEmpty)
        #expect(purgeCandidates(log: log, snapshot: ICloudListing(ok: false, error: "unavailable")).isEmpty)
    }

    @Test func aNameWithoutAnID7OrWithASharedID7IsNeverPurged() {
        let plain = [MacDeleted(name: "IMG_1.HEIC", size: 1, created: 1, at: 0)]
        #expect(purgeCandidates(log: plain, snapshot: snapshot(deleted: ["QAAAAAA"])).isEmpty)
        let twice = [MacDeleted(name: "IMG_1_QAAAAAA.HEIC", size: 1, created: 1, at: 0), MacDeleted(name: "IMG_9_QAAAAAA.HEIC", size: 2, created: 1, at: 0)]
        #expect(purgeCandidates(log: twice, snapshot: snapshot(deleted: ["QAAAAAA"])).isEmpty)
    }
}
