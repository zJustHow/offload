import XCTest
@testable import OffloadCore

final class RuntimeTests: XCTestCase {
    var home: URL!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("offload-home-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    func testLaunchAgentPlistIsValidAndSchedulesTheCycle() throws {
        let data = try LaunchAgent.plist(executable: "/usr/local/bin/offload", hour: 3, minute: 15, logDir: "/tmp/logs", environment: ["OFFLOAD_HOME": "/tmp/x"])
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, "dev.offload.cycle")
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["/usr/local/bin/offload", "cycle", "--quiet", "--require-ac"])
        XCTAssertEqual(plist["StartCalendarInterval"] as? [String: Int], ["Hour": 3, "Minute": 15])
        XCTAssertEqual((plist["EnvironmentVariables"] as? [String: String])?["OFFLOAD_HOME"], "/tmp/x")
        XCTAssertEqual(plist["ProcessType"] as? String, "Background")
        XCTAssertEqual(LaunchAgent.wakeCommand(hour: 3), "sudo pmset repeat wakeorpoweron MTWRFSU 02:55:00")
        XCTAssertEqual(LaunchAgent.wakeCommand(hour: 0, minute: 2), "sudo pmset repeat wakeorpoweron MTWRFSU 23:57:00", "wraps past midnight")
        _ = Power.isOnACPower()
    }

    func testConfigRoundTripsWithRestrictedPermissionsAndNoSecrets() throws {
        let paths = AppPaths(support: home)
        var cfg = OffloadConfig()
        cfg.folders = ["~/Notes"]
        cfg.assistant = ModelProfile(provider: .anthropic, model: "claude-sonnet-5-5", keyAccount: "anthropic-main")
        try paths.save(cfg)
        XCTAssertEqual(try paths.loadConfig(), cfg)
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.config.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        let text = try String(contentsOf: paths.config, encoding: .utf8)
        XCTAssertTrue(text.contains("anthropic-main"), "only the Keychain account name is stored")
        XCTAssertEqual(try AppPaths(support: home.appendingPathComponent("nothing")).loadConfig(), OffloadConfig(), "missing config means defaults")
    }

    func testDefaultLocationIsOwnDirectoryAndARelocatedHomeIsNeverEscaped() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let expected = home.appendingPathComponent("Library/Application Support/Offload").path
        let standard = AppPaths()
        if ProcessInfo.processInfo.environment["OFFLOAD_HOME"] == nil {
            XCTAssertEqual(standard.support.path, expected, "the default data directory is Offload's own")
            XCTAssertTrue(standard.database.path.hasPrefix(expected))
        }
        // An explicitly relocated installation keeps everything inside itself: tests and dev runs
        // must never write into the real home directory.
        let relocated = AppPaths(support: self.home)
        XCTAssertTrue(relocated.writingStyle.path.hasPrefix(self.home.path))
        XCTAssertTrue(relocated.database.path.hasPrefix(self.home.path))
        XCTAssertEqual(LaunchAgent.label, "dev.offload.cycle")
    }

    func testConfigFromAnOlderVersionStillLoads() throws {
        // Written before notes/SiYuan/Gmail existed: the newer keys are simply absent. Retired keys
        // ("egress", and the "triage"/"knowledge" models and "vaultPath" of the knowledge base) are
        // still present in such files and must be ignored, not rejected.
        let old = ##"{"folders":["/Users/x/Notes"],"mailEnabled":true,"triage":{"provider":"apple"},"knowledge":{"provider":"claudeCLI"},"vaultPath":"~/Offload Knowledge","egress":{"rawSnippetsToHostedModels":true},"scheduleHour":4}"##
        let cfg = try JSONDecoder().decode(OffloadConfig.self, from: Data(old.utf8))
        XCTAssertEqual(cfg.folders, ["/Users/x/Notes"])
        XCTAssertTrue(cfg.mailEnabled)
        XCTAssertEqual(cfg.scheduleHour, 4)
        XCTAssertFalse(cfg.appleNotesEnabled); XCTAssertFalse(cfg.gmailEnabled); XCTAssertNil(cfg.siyuanPath)
        XCTAssertEqual(try JSONDecoder().decode(OffloadConfig.self, from: Data("{}".utf8)), OffloadConfig())
    }

    func testEverySourceGetsItsOwnBucketSoSourcesCannotDeleteEachOther() throws {
        var cfg = OffloadConfig()
        cfg.folders = ["/tmp/a", "/tmp/b"]; cfg.imessageChats = ["x"]; cfg.whatsappChats = ["y"]
        cfg.mailEnabled = true; cfg.calendarEnabled = true; cfg.appleNotesEnabled = true
        cfg.siyuanPath = "/tmp/siyuan/data"; cfg.gmailEnabled = true; cfg.googleCalendarEnabled = true
        cfg.embedding = EmbeddingProfile(kind: .hashing)
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg)
        let buckets = rt.connectors().map(\.bucket)
        XCTAssertEqual(buckets.count, 10)
        XCTAssertEqual(Set(buckets).count, buckets.count, "duplicate bucket names: \(buckets)")
        XCTAssertTrue(buckets.contains("calendar:apple") && buckets.contains("calendar:google") && buckets.contains("gmail") && buckets.contains("applenotes"))
    }

    func testSubscriptionProfilesBuildHostedModels() throws {
        if Subprocess.locate("claude") != nil {
            let m = try Runtime.makeModel(ModelProfile(provider: .claudeCLI, model: "sonnet"))
            XCTAssertFalse(m.capabilities.isLocal)
            XCTAssertEqual(m.name, "claude-cli:sonnet")
        } else { XCTAssertThrowsError(try Runtime.makeModel(ModelProfile(provider: .claudeCLI))) }
        if Subprocess.locate("codex") == nil { XCTAssertThrowsError(try Runtime.makeModel(ModelProfile(provider: .codexCLI))) }
    }

    func testAnUnusableConfiguredModelFallsBackInsteadOfBreakingEverything() throws {
        var cfg = OffloadConfig()
        cfg.assistant = ModelProfile(provider: .anthropic, model: "m", keyAccount: "no-such-\(UUID().uuidString)")
        cfg.embedding = EmbeddingProfile(kind: .openaiCompatible)      // no URL or model: cannot be built
        let rt = try Runtime(paths: AppPaths(support: home), config: cfg)
        XCTAssertEqual(rt.assistantModel.name, "apple.on-device")
        XCTAssertEqual(rt.fallbackNotes.count, 2, "\(rt.fallbackNotes)")
        XCTAssertTrue(rt.fallbackNotes[0].hasPrefix("Assistant model unavailable"))
        XCTAssertEqual(try Runtime(paths: AppPaths(support: home), config: OffloadConfig()).fallbackNotes, [])
    }

    func testHostedProfilesFailClearlyWithoutKeys() {
        XCTAssertThrowsError(try Runtime.makeModel(ModelProfile(provider: .anthropic, model: "m", keyAccount: "no-such-account-\(UUID().uuidString)")))
        XCTAssertThrowsError(try Runtime.makeModel(ModelProfile(provider: .openaiCompatible)))
        XCTAssertNoThrow(try Runtime.makeModel(ModelProfile(provider: .openaiCompatible, baseURL: "http://localhost:11434/v1", model: "qwen")))
        let local = try? Runtime.makeModel(ModelProfile(provider: .openaiCompatible, baseURL: "http://localhost:11434/v1", model: "qwen"))
        XCTAssertEqual(local?.capabilities.isLocal, true, "localhost servers count as local")
        let remote = try? Runtime.makeModel(ModelProfile(provider: .openaiCompatible, baseURL: "https://api.openai.com/v1", model: "gpt"))
        XCTAssertEqual(remote?.capabilities.isLocal, false)
    }

    /// The whole system, offline: a folder goes in, everything with text comes out searchable, and no model reads it.
    func testFullCycleIndexesEverythingWithoutAModel() async throws {
        let docs = home.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "# Lease\nSigned the Mission Street lease with Mr. Alvarez. Deposit reference LD-55821. Rent is $3,400.".write(to: docs.appendingPathComponent("lease.md"), atomically: true, encoding: .utf8)
        try "# Acme\nOrion Capital sent the Series A term sheet; legal reviews the liquidation preference.".write(to: docs.appendingPathComponent("acme.md"), atomically: true, encoding: .utf8)
        try "BUY NOW limited offer on everything in the shop this weekend only".write(to: docs.appendingPathComponent("promo.txt"), atomically: true, encoding: .utf8)
        try "ok".write(to: docs.appendingPathComponent("empty.txt"), atomically: true, encoding: .utf8)

        var cfg = OffloadConfig()
        cfg.folders = [docs.path]
        cfg.embedding = EmbeddingProfile(kind: .hashing)
        // The only model is the assistant's, which prepares suggestions; it must never be shown an item to judge or summarize.
        let assistant = MockModel { _ in ##"{"candidates":[]}"## }
        let live = try Runtime(paths: AppPaths(support: home), config: cfg, assistant: assistant)

        let report = await live.runCycle()
        XCTAssertEqual(report.warnings, [])
        XCTAssertEqual(report.ingest.survivors, 3, "a promotion is indexed like anything else")
        XCTAssertEqual(report.ingest.junk, 1, "only an item without text is skipped")
        XCTAssertGreaterThan(try live.store.counts()["vectors"] ?? 0, 0)
        XCTAssertLessThanOrEqual(assistant.requests.count, 1, "at most the suggestions judge, once; never once per item")

        var opts = SearchOptions(); opts.limit = 5
        let hits = try await live.memory.search("LD-55821", options: opts)
        XCTAssertTrue(try XCTUnwrap(hits.first).text.contains("LD-55821"), "the exact reference is found in the raw text")
        let paraphrase = try await live.memory.search("Mr. Alvarez Mission Street rent", options: opts)
        XCTAssertEqual(paraphrase.first?.source?.title, "lease")

        // A second cycle is a no-op: nothing new to read.
        let again = await live.runCycle(skipProactive: true)
        XCTAssertEqual(again.ingest.survivors + again.ingest.junk, 0)
    }

    /// A database written by the version with a knowledge base: its notes tables go, and what its model turned
    /// away is read again.
    func testADatabaseFromTheKnowledgeBaseVersionIsMigrated() throws {
        // Everything else in the database is as this version leaves it; only what version 1 had on top is put back.
        let db = try Database.inMemory()
        _ = try KnowledgeStore(db: db)
        try db.exec("""
            CREATE INDEX items_pending ON items(verdict, merged_at);
            CREATE TABLE notes(path TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL, seg TEXT NOT NULL, hash TEXT NOT NULL, mtime REAL NOT NULL);
            CREATE VIRTUAL TABLE note_fts USING fts5(seg, content='notes', content_rowid='rowid');
            CREATE TRIGGER notes_ai AFTER INSERT ON notes BEGIN INSERT INTO note_fts(rowid, seg) VALUES (new.rowid, new.seg); END;
            CREATE TABLE note_evidence(note_path TEXT NOT NULL, item_id TEXT NOT NULL, PRIMARY KEY(note_path, item_id));
            INSERT INTO items VALUES('kept','b','file','/k','K',NULL,'1','a summary','survivor','kept','saved',0,0,NULL,0);
            INSERT INTO items VALUES('promo','b','mail','/p','P',NULL,'1',NULL,'junk','modelJunk','correspondence',0,0,NULL,0);
            INSERT INTO items VALUES('medical','b','file','/m','M',NULL,'1',NULL,'sensitive','modelSensitive','saved',0,0,NULL,0);
            INSERT INTO items VALUES('blank','b','file','/e','E',NULL,'1',NULL,'junk','empty','saved',0,0,NULL,0);
            INSERT INTO notes VALUES('Home/A.md','A','body','body','h',0);
            PRAGMA user_version = 1;
            """)
        let store = try KnowledgeStore(db: db)
        XCTAssertEqual(try db.scalarInt("PRAGMA user_version;"), 2)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name LIKE 'note%'"), 0, "the knowledge base tables are gone")
        XCTAssertEqual(Set(try store.items(bucket: "b").map(\.id)), ["kept", "blank"], "what the model turned away will be read again")
        XCTAssertTrue(try store.isUpToDate(id: "kept", fingerprint: "1"), "what was indexed is not read a second time")
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM items WHERE summary IS NOT NULL"), 0, "no summary is kept")
    }
}
