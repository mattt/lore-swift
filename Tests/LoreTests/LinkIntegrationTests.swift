import Foundation
import Testing

@testable import Lore

/// Tests of links and layers against a local server.
///
/// Run them with `Scripts/run-integration-tests.sh`,
/// which starts a server and sets `LORE_INTEGRATION=1`.
@Suite(.integration) struct LinkIntegrationTests {
    /// Creates a repository on the server with one pushed revision of the given files.
    private func makePublishedRepository(
        _ label: String,
        files: [String: String]
    ) async throws -> (repository: Repository, url: String) {
        let path = temporaryRepositoryPath(label)
        let url = "\(serverURL)/\(URL(filePath: path).lastPathComponent)"
        let repository = try await Repository.create(
            at: path,
            name: url,
            options: Repository.Options(identity: "alice@example.com")
        )
        for (file, text) in files {
            try FileManager.default.createDirectory(
                atPath: URL(filePath: "\(path)/\(file)").deletingLastPathComponent().path,
                withIntermediateDirectories: true
            )
            try repository.write(text, to: file)
        }
        try await repository.stage(["."])
        try await repository.commit(message: "First")
        try await repository.push()
        return (repository, url)
    }

    /// Returns a published library, a published app, and the library's URL.
    private func makeLibraryAndApp() async throws -> (library: Repository, app: Repository, url: String) {
        let (library, url) = try await makePublishedRepository(
            "library",
            files: ["x.txt": "x1\n", "sub/y.txt": "y1\n"]
        )
        let (app, _) = try await makePublishedRepository("app", files: ["a.txt": "a\n"])
        return (library, app, url)
    }

    /// Commits a change to `x.txt` in a repository and pushes it.
    private func commitAndPush(_ text: String, in repository: Repository) async throws -> Revision {
        try repository.write(text, to: "x.txt")
        try await repository.stage(["x.txt"])
        let revision = try await repository.commit(message: "Change x.txt")
        try await repository.push()
        return revision
    }

    @Test func linkedFilesAppearAtTheLinkPath() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let libraryID = try await library.info().id
        let latest = try await library.revision()

        let pin = try await app.addLink(to: url, at: "vendor/library")
        #expect(pin == latest.id)
        #expect(try app.read("vendor/library/x.txt") == "x1\n")
        #expect(try app.read("vendor/library/sub/y.txt") == "y1\n")

        let links = try await app.links()
        #expect(links.map(\.path) == ["vendor/library"])
        let link = try #require(links.first)
        #expect(link.repositoryID == libraryID)
        #expect(link.sourcePath == "/")
        #expect(link.revision == latest.id)
        #expect(link.branchID == (try await app.status().branchID))
        #expect(link.tracksCurrentBranch)
        #expect(link.createsBranches)

        // The link is staged until the next commit.
        let staged = try await app.linkInfo(at: "vendor/library")
        #expect(staged.link == link)
        #expect(staged.stagedChange == .added)
        #expect(staged.stagedFileCount == 0)
        #expect(staged.remoteRevision == latest.id)
        let status = try await app.status()
        #expect(status.files.filter(\.isStaged).map(\.path) == ["vendor", "vendor/library"])
        let update = await #expect(throws: LoreError.self) {
            try await app.updateLink(at: "vendor/library")
        }
        #expect(update?.code == .internal)

        try await app.commit(message: "Link the library")
        #expect(try await app.linkInfo(at: "vendor/library").stagedChange == nil)
        let push = try await app.push()
        #expect(push.revisionCount == 1)

        let clone = try await Repository.clone(
            from: "\(serverURL)/\(URL(filePath: app.path).lastPathComponent)",
            to: temporaryRepositoryPath("clone"),
            options: Repository.Options(identity: "bob@example.com")
        )
        #expect(try clone.read("vendor/library/x.txt") == "x1\n")
        #expect(try await clone.links() == links)
    }

    @Test func updateMovesALinkToANewerRevision() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let first = try await library.revision()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link the library")
        #expect(try await app.updateLink(at: "vendor/library") == nil)

        let second = try await commitAndPush("x2\n", in: library)
        #expect(try await app.linkInfo(at: "vendor/library").remoteRevision == second.id)
        #expect(try await app.updateLink(at: "vendor/library") == second.id)
        #expect(try app.read("vendor/library/x.txt") == "x2\n")
        let updated = try await app.linkInfo(at: "vendor/library")
        #expect(updated.link.revision == second.id)
        #expect(updated.stagedChange == .modified)
        // An update to a revision on the current branch keeps following it.
        #expect(updated.link.tracksCurrentBranch)
        try await app.commit(message: "Update the library")

        #expect(try await app.updateLink(at: "vendor/library", to: .number(1, on: "main")) == first.id)
        #expect(try app.read("vendor/library/x.txt") == "x1\n")
        try await app.commit(message: "Pin the library")
        #expect(try await app.links().first?.revision == first.id)

        let error = await #expect(throws: LoreError.self) {
            try await app.updateLink(at: "vendor/library", to: "main")
        }
        #expect(error?.code == .revisionNotFound)
    }

    @Test func committingInsideALinkCommitsTheLinkedRepository() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let libraryID = try await library.info().id
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link the library")

        try app.write("x from app\n", to: "vendor/library/x.txt")
        try app.write("a2\n", to: "a.txt")
        try await app.stage(["."])
        #expect(
            try await app.stagedLinks()
                == [StagedLink(path: "vendor/library", repositoryID: libraryID, stagedFileCount: 1)]
        )
        let info = try await app.linkInfo(at: "vendor/library")
        #expect(info.stagedChange == .modified)
        #expect(info.stagedFileCount == 1)

        let revision = try await app.commit(
            message: "Change the app and the library",
            linkMessages: ["vendor/library": "Change the library from the app"]
        )
        #expect(revision.message == "Change the app and the library")
        #expect(revision.number == 3)
        #expect(try await app.revision() == revision)
        #expect(try await app.stagedLinks().isEmpty)
        // The push also pushes the linked revision; the result describes the app.
        let push = try await app.push()
        #expect(push.revision == revision.id)
        #expect(push.revisionNumber == 3)

        try await library.sync()
        #expect(try library.read("x.txt") == "x from app\n")
        let history = try await library.history(limit: 1)
        #expect(history.first?.message == "Change the library from the app")
        #expect(history.first?.number == 2)
        #expect(try await app.links().first?.revision == history.first?.id)

        // Without a message for the link, the linked revision gets the commit message.
        try app.write("x again\n", to: "vendor/library/x.txt")
        try await app.stage(["vendor/library/x.txt"])
        try await app.commit(message: "Change the library again")
        try await app.push()
        try await library.sync()
        #expect(try await library.history(limit: 1).first?.message == "Change the library again")
    }

    @Test func removingALink() async throws {
        let (_, app, url) = try await makeLibraryAndApp()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link the library")

        try await app.removeLink(at: "vendor/library")
        #expect(!FileManager.default.fileExists(atPath: "\(app.path)/vendor/library/x.txt"))
        #expect(try await app.links().isEmpty)
        #expect(try await app.linkInfo(at: "vendor/library").stagedChange == .removed)
        #expect(try await app.status().files.map(\.action) == [.delete])
        try await app.commit(message: "Remove the library")
        try await app.push()

        let clone = try await Repository.clone(
            from: "\(serverURL)/\(URL(filePath: app.path).lastPathComponent)",
            to: temporaryRepositoryPath("clone"),
            options: Repository.Options(identity: "bob@example.com")
        )
        #expect(!FileManager.default.fileExists(atPath: "\(clone.path)/vendor/library"))
        #expect(try await clone.links().isEmpty)
    }

    @Test func removingAStagedLinkUnstagesIt() async throws {
        let (_, app, url) = try await makeLibraryAndApp()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.removeLink(at: "vendor/library")
        #expect(!FileManager.default.fileExists(atPath: "\(app.path)/vendor/library/x.txt"))
        #expect(try await app.links().isEmpty)
        let info = await #expect(throws: LoreError.self) {
            try await app.linkInfo(at: "vendor/library")
        }
        #expect(info?.code == .nodeNotFound)
        // The directories that the addition created stay, and the parent stays staged.
        let files = try await app.status().files
        #expect(files.map(\.path) == ["vendor", "vendor/library"])
        #expect(files.map(\.isStaged) == [true, false])
    }

    @Test func linkASubdirectoryPinnedToARevision() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let first = try await library.revision()
        try await commitAndPush("x2\n", in: library)
        let name = try #require(URL(string: url)?.lastPathComponent)

        let pin = try await app.addLink(
            to: name,
            at: "vendor/sub",
            sourcePath: "sub",
            pinnedTo: .id(first.id),
            creatingBranches: false
        )
        #expect(pin == first.id)
        #expect(try app.read("vendor/sub/y.txt") == "y1\n")
        #expect(!FileManager.default.fileExists(atPath: "\(app.path)/vendor/sub/x.txt"))

        let link = try #require(try await app.links().first)
        #expect(link.sourcePath == "sub")
        #expect(link.revision == first.id)
        #expect(!link.createsBranches)
        #expect(!link.tracksCurrentBranch)

        let branch = try await app.branchInfo(named: "main", inLinkAt: "vendor/sub")
        #expect(branch.id == link.branchID)
        #expect(branch.latestRevision != first.id)

        let overlap = await #expect(throws: LoreError.self) {
            try await app.addLink(to: url, at: "vendor/library")
        }
        #expect(overlap?.code == .invalidArguments)
        let missing = await #expect(throws: LoreError.self) {
            try await app.addLink(to: "\(serverURL)/no-such-repository", at: "vendor/none")
        }
        #expect(missing?.code == .notFound)
    }

    @Test func mergingABranchMergesItsLinks() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link the library")
        try await app.push()

        // Creating a branch creates the matching branch in the linked repository.
        try await app.createBranch(named: "feature")
        try await app.switchBranch(to: "feature")
        #expect(try await library.remoteBranches().contains { $0.name == "feature" })
        try app.write("x feature\n", to: "vendor/library/x.txt")
        try app.write("a feature\n", to: "a.txt")
        try await app.stage(["."])
        let feature = try await app.commit(message: "Feature")
        try await app.push()

        try await app.switchBranch(to: "main")
        #expect(try app.read("vendor/library/x.txt") == "x1\n")
        let result = try await app.mergeBranch(
            named: "feature",
            message: "Merge feature",
            linkMessages: ["vendor/library": "Merge feature into the library"]
        )
        #expect(result.sourceRevision == feature.id)
        #expect(result.conflicts.isEmpty)
        #expect(result.revision?.message == "Merge feature")
        #expect(result.revision?.metadata["merged-by"] == .string("alice@example.com"))
        #expect(try await app.revision() == result.revision)
        #expect(try app.read("a.txt") == "a feature\n")
        #expect(try app.read("vendor/library/x.txt") == "x feature\n")
        try await app.push()
        try await library.sync()
        #expect(try library.read("x.txt") == "x feature\n")
        #expect(try await library.history(limit: 1).first?.message == "Merge feature into the library")

        try await app.archiveBranch(named: "feature", includingLinks: true)
        // Lore 0.16.0 asks the server of the linked repository to archive the branch,
        // and the server answers without an error,
        // but in some runs its listing still holds the branch.
        await withKnownIssue(
            "Lore 0.16.0 can keep the branch on the server of a linked repository",
            isIntermittent: true
        ) {
            let branches = try await library.remoteBranches()
            #expect(branches.allSatisfy { $0.name != "feature" })
        }
    }

    @Test func mergingABranchWithoutItsLinks() async throws {
        let (_, app, url) = try await makeLibraryAndApp()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link the library")
        try await app.push()
        let pin = try await app.links().first?.revision

        try await app.createBranch(named: "feature")
        try await app.switchBranch(to: "feature")
        try app.write("x feature\n", to: "vendor/library/x.txt")
        try app.write("a feature\n", to: "a.txt")
        try await app.stage(["."])
        try await app.commit(message: "Feature")
        try await app.push()

        try await app.switchBranch(to: "main")
        try await app.mergeBranch(named: "feature", message: "Merge feature", ignoringLinks: true)
        #expect(try app.read("a.txt") == "a feature\n")
        #expect(try app.read("vendor/library/x.txt") == "x1\n")
        #expect(try await app.links().first?.revision == pin)

        // Creating a branch makes it current,
        // and the library refuses to archive the current branch,
        // with or without links.
        try await app.createBranch(named: "unused")
        try await app.push(branch: "unused")
        let alone = await #expect(throws: LoreError.self) {
            try await app.archiveBranch(named: "unused")
        }
        #expect(alone?.code == .deleteCurrent)
        let inLinks = await #expect(throws: LoreError.self) {
            try await app.archiveBranch(named: "unused", includingLinks: true)
        }
        #expect(inLinks?.code == .deleteCurrent)
        try await app.switchBranch(to: "main")
        try await app.archiveBranch(named: "unused", includingLinks: true)
        #expect(try await app.remoteBranches().allSatisfy { $0.name != "unused" })
    }

    @Test func aMergeWithAConflictInThisRepositoryAndNotInALink() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link the library")
        try await app.push()
        try await app.createBranch(named: "feature")
        try await app.switchBranch(to: "feature")
        try app.write("a feature\n", to: "a.txt")
        try app.write("x feature\n", to: "vendor/library/x.txt")
        try await app.stage(["."])
        let feature = try await app.commit(message: "Feature")
        try await app.push()
        try await app.switchBranch(to: "main")
        try app.write("a main\n", to: "a.txt")
        try await app.stage(["a.txt"])
        try await app.commit(message: "Main")

        // The library merges the link first, without a conflict, and doesn't commit it.
        let result = try await app.mergeBranch(named: "feature", message: "Merge feature")
        #expect(result.sourceRevision == feature.id)
        #expect(result.conflicts == ["a.txt"])
        #expect(result.revision == nil)
        #expect(try app.read("vendor/library/x.txt") == "x feature\n")

        try await app.resolveConflicts(in: ["a.txt"], keeping: .theirs)
        let merge = try await app.commit(message: "Merge feature")
        #expect(merge.parents.last == feature.id)
        #expect(try await app.revision() == merge)
        let push = try await app.push()
        #expect(push.revision == merge.id)
        try await library.sync()
        #expect(try library.read("x.txt") == "x feature\n")
    }

    /// Returns an app whose `feature` branch adds `b.txt`
    /// and changes `x.txt` in a link that `main` also changes,
    /// after a clean merge of `earlier` into `main` if `mergingEarlier` is `true`.
    private func appWithAConflictInALink(
        mergingEarlier: Bool = false
    ) async throws -> (app: Repository, feature: Revision) {
        let (_, app, url) = try await makeLibraryAndApp()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link the library")
        try await app.push()
        if mergingEarlier {
            try await app.createBranch(named: "earlier")
            try await app.switchBranch(to: "earlier")
            try app.write("e\n", to: "e.txt")
            try await app.stage(["e.txt"])
            let earlier = try await app.commit(message: "Earlier")
            try await app.push()
            try await app.switchBranch(to: "main")
            let merge = try await app.mergeBranch(named: "earlier", message: "Merge earlier")
            #expect(merge.sourceRevision == earlier.id)
            #expect(merge.revision != nil)
        }
        try await app.createBranch(named: "feature")
        try await app.switchBranch(to: "feature")
        try app.write("b feature\n", to: "b.txt")
        try app.write("x feature\n", to: "vendor/library/x.txt")
        try await app.stage(["."])
        let feature = try await app.commit(message: "Feature")
        try await app.push()
        try await app.switchBranch(to: "main")
        try app.write("x main\n", to: "vendor/library/x.txt")
        try await app.stage(["."])
        try await app.commit(message: "Main")
        return (app, feature)
    }

    @Test func aMergeStoppedInALinkAfterAnEarlierMerge() async throws {
        let (app, _) = try await appWithAConflictInALink(mergingEarlier: true)
        let result = try await app.mergeBranch(named: "feature", message: "Merge feature")
        #expect(result.sourceRevision == nil)
        #expect(result.revision == nil)
        #expect(result.conflicts == ["vendor/library/x.txt"])
    }

    @Test func abortAMergeStoppedInALink() async throws {
        let (app, _) = try await appWithAConflictInALink()
        try await app.mergeBranch(named: "feature", message: "Merge feature")
        try await app.abortMerge()
        #expect(try app.read("vendor/library/x.txt") == "x main\n")
        let status = try await app.status()
        #expect(status.files.filter { $0.isStaged || $0.isConflicted }.isEmpty)
        let again = try await app.mergeBranch(named: "feature", message: "Merge feature")
        #expect(again.conflicts == ["vendor/library/x.txt"])
    }

    @Test func resolveAMergeStoppedInALinkWithTheMergedFile() async throws {
        let (app, _) = try await appWithAConflictInALink()
        try await app.mergeBranch(named: "feature", message: "Merge feature")
        try app.write("x merged\n", to: "vendor/library/x.txt")
        #expect(try await app.resolveConflicts(in: ["vendor/library/x.txt"]) == ["vendor/library/x.txt"])
        #expect(try await app.status(ofFile: "vendor/library/x.txt")?.isConflicted == false)
        let pin = try await app.commit(message: "Merge feature into the library")
        #expect(pin.parents.count == 1)
        #expect(try app.read("vendor/library/x.txt") == "x merged\n")
    }

    @Test func unresolveAndRestartAMergeStoppedInALink() async throws {
        let (app, _) = try await appWithAConflictInALink()
        try await app.mergeBranch(named: "feature", message: "Merge feature")
        #expect(
            try await app.resolveConflicts(in: ["vendor/library/x.txt"], keeping: .mine) == ["vendor/library/x.txt"]
        )
        #expect(try app.read("vendor/library/x.txt") == "x main\n")

        // Lore 0.12.0 can't unresolve or restart a file in a linked repository.
        let unresolve = await #expect(throws: LoreError.self) {
            try await app.unresolveConflicts(in: ["vendor/library/x.txt"])
        }
        #expect(unresolve?.code == .internal)
        let restart = await #expect(throws: LoreError.self) {
            try await app.restartMerge(of: ["vendor/library/x.txt"])
        }
        #expect(restart?.code == .invalidArguments)
        #expect(try await app.status(ofFile: "vendor/library/x.txt")?.isConflicted == false)
    }

    @Test func aMergeWithAConflictInALinkAndNotInThisRepository() async throws {
        let (_, app, url) = try await makeLibraryAndApp()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link the library")
        try await app.push()
        try await app.createBranch(named: "feature")
        try await app.switchBranch(to: "feature")
        try app.write("b feature\n", to: "b.txt")
        try app.write("x feature\n", to: "vendor/library/x.txt")
        try await app.stage(["."])
        let feature = try await app.commit(message: "Feature")
        try await app.push()
        try await app.switchBranch(to: "main")
        try app.write("x main\n", to: "vendor/library/x.txt")
        try await app.stage(["."])
        try await app.commit(message: "Main")

        // Lore 0.12.0 stops at the conflict in the link
        // before it merges this repository.
        let result = try await app.mergeBranch(named: "feature", message: "Merge feature")
        #expect(result.sourceRevision == nil)
        #expect(result.conflicts == ["vendor/library/x.txt"])
        #expect(result.revision == nil)
        #expect(!FileManager.default.fileExists(atPath: "\(app.path)/b.txt"))

        #expect(try await app.resolveConflicts(in: ["vendor/library/x.txt"], keeping: .theirs).count == 1)
        #expect(try app.read("vendor/library/x.txt") == "x feature\n")
        let pin = try await app.commit(message: "Merge feature into the library")
        #expect(pin.parents.count == 1)
        #expect(try await app.revision() == pin)

        // Merging again merges this repository.
        let again = try await app.mergeBranch(named: "feature", message: "Merge feature")
        #expect(again.sourceRevision == feature.id)
        #expect(again.conflicts.isEmpty)
        #expect(again.revision?.parents == [pin.id, feature.id])
        #expect(try app.read("b.txt") == "b feature\n")
    }

    @Test func layerFilesStayOnThisMachine() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let libraryID = try await library.info().id
        let latest = try await library.revision()
        let name = try #require(URL(string: url)?.lastPathComponent)

        let layer = try await app.addLayer(from: name, at: "overlay")
        #expect(layer.path == "overlay")
        #expect(layer.repositoryID == libraryID)
        #expect(layer.sourcePath == "")
        #expect(layer.metadataKey == nil)
        #expect(layer.revision == latest.id)
        #expect(try await app.layers() == [layer])
        #expect(try app.read("overlay/x.txt") == "x1\n")
        #expect(try app.read("overlay/sub/y.txt") == "y1\n")
        // The layer isn't part of this repository.
        #expect(try await app.status().files.isEmpty)

        let again = await #expect(throws: LoreError.self) {
            try await app.addLayer(from: name, at: "overlay")
        }
        #expect(again?.code == .alreadyLinked)
        let byURL = await #expect(throws: LoreError.self) {
            try await app.addLayer(from: url, at: "other")
        }
        #expect(byURL?.code == .notFound)

        let missingSource = await #expect(throws: LoreError.self) {
            try await app.addLayer(from: name, at: "other", sourcePath: "missing")
        }
        #expect(missingSource?.code == .nodeNotFound)

        let sub = try await app.addLayer(from: libraryID.description, at: "overlay-sub", sourcePath: "sub")
        #expect(sub.sourcePath == "sub")
        #expect(try app.read("overlay-sub/y.txt") == "y1\n")
        #expect(try await app.layers() == [layer, sub])

        try app.write("a2\n", to: "a.txt")
        try await app.stage(["a.txt"])
        try await app.commit(message: "Change the app")
        try await app.push()
        let clone = try await Repository.clone(
            from: "\(serverURL)/\(URL(filePath: app.path).lastPathComponent)",
            to: temporaryRepositoryPath("clone"),
            options: Repository.Options(identity: "bob@example.com")
        )
        #expect(try clone.read("a.txt") == "a2\n")
        #expect(!FileManager.default.fileExists(atPath: "\(clone.path)/overlay"))
        #expect(try await clone.layers().isEmpty)
    }

    @Test func committingInALayerCommitsItsRepository() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let name = try #require(URL(string: url)?.lastPathComponent)
        try await app.addLayer(from: name, at: "overlay")
        let appRevision = try await app.revision()

        try app.write("x from the layer\n", to: "overlay/x.txt")
        try await app.stage(["overlay/x.txt"])
        // With only files of a layer staged, this repository gets no revision.
        let revision = try await app.commit(message: "Change the layer")
        #expect(revision == appRevision)
        let push = try await app.push()
        #expect(push.revision == nil)
        #expect(push.wasAlreadyPushed)

        try await library.sync()
        #expect(try library.read("x.txt") == "x from the layer\n")
        let history = try await library.history(limit: 1)
        #expect(history.first?.message == "Change the layer")
        #expect(try await app.layers().first?.revision == history.first?.id)
    }

    @Test func committingInThisRepositoryAndALayer() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let name = try #require(URL(string: url)?.lastPathComponent)
        try await app.addLayer(from: name, at: "overlay")

        // The library reports the layer's revision after this repository's.
        try app.write("a2\n", to: "a.txt")
        try app.write("x from the layer\n", to: "overlay/x.txt")
        try await app.stage(["."])
        let revision = try await app.commit(message: "Change the app and the layer")
        #expect(revision.number == 2)
        #expect(revision.message == "Change the app and the layer")
        #expect(try await app.revision() == revision)
        let push = try await app.push()
        #expect(push.revision == revision.id)
        #expect(push.revisionNumber == 2)

        try await library.sync()
        #expect(try library.read("x.txt") == "x from the layer\n")
    }

    @Test func aLayerMatchesRevisionsByMetadata() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let name = try #require(URL(string: url)?.lastPathComponent)
        try await library.setRevisionMetadata(["build": .string("7")])
        let matching = try await commitAndPush("x for build 7\n", in: library)
        try await library.setRevisionMetadata(["build": .string("8")])
        try await commitAndPush("x for build 8\n", in: library)
        try await app.setRevisionMetadata(["build": .string("7")])
        try app.write("a for build 7\n", to: "a.txt")
        try await app.stage(["a.txt"])
        try await app.commit(message: "Build 7")

        let layer = try await app.addLayer(from: name, at: "overlay", matchingMetadataKey: "build")
        #expect(layer.metadataKey == "build")
        #expect(layer.revision == matching.id)
        #expect(try await app.layers() == [layer])
        #expect(try app.read("overlay/x.txt") == "x for build 7\n")
    }

    @Test func archivingABranchInLayers() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let name = try #require(URL(string: url)?.lastPathComponent)
        try await app.addLayer(from: name, at: "overlay")
        try await app.createBranch(named: "feature")
        try await app.switchBranch(to: "feature")
        try app.write("x on feature\n", to: "overlay/x.txt")
        try await app.stage(["overlay/x.txt"])
        try await app.commit(message: "Change the layer on feature")
        // After the commit and the push,
        // the layer's repository has the branch on the server.
        try await app.push()
        #expect(try await library.remoteBranches().contains { $0.name == "feature" })
        try await app.switchBranch(to: "main")

        try await app.archiveBranch(named: "feature", includingLayers: true)
        // Lore 0.16.0 asks the server of the layer's repository to archive the branch,
        // and the server answers without an error,
        // but in some runs its listing still holds the branch.
        await withKnownIssue(
            "Lore 0.16.0 can keep the branch on the server of a layer's repository",
            isIntermittent: true
        ) {
            let branches = try await library.remoteBranches()
            #expect(branches.allSatisfy { $0.name != "feature" })
        }
    }

    @Test func removingALayer() async throws {
        let (_, app, url) = try await makeLibraryAndApp()
        let name = try #require(URL(string: url)?.lastPathComponent)
        try await app.addLayer(from: name, at: "overlay")
        try await app.addLayer(from: name, at: "overlay-sub", sourcePath: "sub")

        try app.write("changed\n", to: "overlay/x.txt")
        let modified = await #expect(throws: LoreError.self) {
            try await app.removeLayer(at: "overlay")
        }
        #expect(modified?.code == .localModifications)
        #expect(try app.read("overlay/x.txt") == "changed\n")
        try await app.removeLayer(at: "overlay", discardingLocalChanges: true)
        #expect(!FileManager.default.fileExists(atPath: "\(app.path)/overlay"))

        try app.write("untracked\n", to: "overlay-sub/untracked.txt")
        try await app.removeLayer(at: "overlay-sub", sourceRepository: name)
        #expect(!FileManager.default.fileExists(atPath: "\(app.path)/overlay-sub/y.txt"))
        #expect(try app.read("overlay-sub/untracked.txt") == "untracked\n")
        #expect(try await app.layers().isEmpty)

        try await app.addLayer(from: name, at: "overlay-sub", sourcePath: "sub")
        try await app.removeLayer(at: "overlay-sub", deletingUntrackedFiles: true)
        #expect(!FileManager.default.fileExists(atPath: "\(app.path)/overlay-sub"))

        let missing = await #expect(throws: LoreError.self) {
            try await app.removeLayer(at: "overlay")
        }
        #expect(missing?.code == .layerNotFound)
    }

    @Test func bisectAndAuditWithALink() async throws {
        let (library, app, url) = try await makeLibraryAndApp()
        let libraryID = try await library.info().id
        let appID = try await app.state().repositoryID
        let libraryFirst = try await library.revision()
        try await app.addLink(to: url, at: "vendor/library")
        try await app.commit(message: "Link")
        try app.write("a2\n", to: "a.txt")
        try await app.stage(["a.txt"])
        let three = try await app.commit(message: "A2")
        try app.write("x2\n", to: "vendor/library/x.txt")
        try await app.stage(["vendor/library/x.txt"])
        let four = try await app.commit(message: "X2")
        #expect(four.number == 4)

        // The bisect syncs the link to the revision that app@3 pins.
        let step = try await app.bisect(between: "main@1", and: "main@4")
        #expect(step.revision == three)
        #expect(step.startNumber == 1 && step.endNumber == 4 && !step.isFinished)
        #expect(try app.read("vendor/library/x.txt") == "x1\n")

        // The lines of a linked file come from the linked repository.
        #expect(
            try await app.audit("vendor/library/x.txt") == [
                LineAttribution(
                    lines: 1 ... 1,
                    revision: libraryFirst.id,
                    repositoryID: libraryID,
                    outcome: .attributed
                )
            ]
        )
        #expect(
            try await app.audit("a.txt") == [
                LineAttribution(lines: 1 ... 1, revision: three.id, repositoryID: appID, outcome: .attributed)
            ]
        )
        try await app.sync()
        let pinned = try #require(try await app.links().first?.revision)
        #expect(pinned != libraryFirst.id)
        #expect(
            try await app.audit("vendor/library/x.txt") == [
                LineAttribution(lines: 1 ... 1, revision: pinned, repositoryID: libraryID, outcome: .attributed)
            ]
        )
    }
}
