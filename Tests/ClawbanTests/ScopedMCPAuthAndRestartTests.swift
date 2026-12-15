import Foundation
import XCTest
@testable import Clawban

/// PR 3 (`TP-10`): Verifies strict per-role MCP allowlists, `boardID` scoping, `minion` privilege boundaries,
/// `interactive`-only `clawban_delete_board` and `image_path`, persistent `tokens/registry.json` restart survival,
/// HTTP 503 while `pending`, and imported `mcp.json` + `REX_BLOCK` caller resolution.
@MainActor
final class ScopedMCPAuthAndRestartTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clawban-pr3-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeFixture() throws -> (AppStore, ToolRouter, Board, Board, Card, Card) {
        let store = AppStore(fileURL: tempDir.appendingPathComponent("store.json"))
        let b1 = store.addBoard(Board(name: "Alpha", columns: Board.projectColumns(),
                                      rex: RexWorkspaceLink(repoPath: "/tmp/alpha", repoTitle: "alpha")))
        let b2 = store.addBoard(Board(name: "Beta", columns: Board.projectColumns(),
                                      rex: RexWorkspaceLink(repoPath: "/tmp/beta", repoTitle: "beta")))
        let mateRef = RexAgentRef(agentID: "cb_11111111111111111111111111111111",
                                  sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
                                  windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ab",
                                  blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0001",
                                  cli: .claude, worktreeKind: .none)
        let minionRef = RexAgentRef(agentID: "cb_22222222222222222222222222222222",
                                    sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
                                    windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ac",
                                    blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0002",
                                    cli: .claude, worktreeKind: .none)
        store.setMate(MateLink(threadID: "rex:\(mateRef.blockID)", runtime: .rex, rex: mateRef), for: b1.id)
        store.setMinion(MateLink(threadID: "rex:\(minionRef.blockID)", runtime: .rex, rex: minionRef), for: b1.id)

        var c1 = try XCTUnwrap(store.addCard(title: "Card 1", boardID: b1.id, columnID: b1.columns[0].id, notes: "notes"))
        let c1Ref = RexAgentRef(agentID: "cb_33333333333333333333333333333333",
                                sessionID: "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77",
                                windowID: "window:01a2726e-b62f-72e9-a4b5-76d02c01e3ad",
                                blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0003",
                                cli: .claude, worktreeKind: .clove)
        c1.agent = CardAgent(threadID: "rex:\(c1Ref.blockID)", status: .running, runtime: .rex, rex: c1Ref)
        store.updateCard(c1)

        let c2 = try XCTUnwrap(store.addCard(title: "Card 2", boardID: b2.id, columnID: b2.columns[0].id, notes: "other"))
        let router = ToolRouter(store: store, linear: nil, agents: nil)
        router.opener = { _ in true }
        router.auditLog = RexAuditLog(logURL: tempDir.appendingPathComponent("audit.log"))
        return (store, router, store.board(b1.id)!, store.board(b2.id)!, store.card(c1.id)!, store.card(c2.id)!)
    }

    func testCardRoleAllowlistDeniesPrivilegedToolsAndCrossBoardReads() async throws {
        let (_, router, b1, b2, c1, c2) = try makeFixture()
        let cardCaller = AuthenticatedCaller(
            role: .card,
            boardID: b1.id,
            cardID: c1.id,
            agentID: "cb_33333333333333333333333333333333",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0003"
        )
        let ctx = ToolContext(rexBlockID: cardCaller.blockID, authenticatedCaller: cardCaller)

        // REQ-11: omitting REX_BLOCK when token is bound to a blockID MUST fail closed!
        let missingBlockCtx = ToolContext(authenticatedCaller: cardCaller)
        let missingBlockDenied = await router.call(name: "clawban_get_board", arguments: ["board": b1.id.uuidString], context: missingBlockCtx)
        XCTAssertTrue(missingBlockDenied.isError)
        XCTAssertTrue(missingBlockDenied.text.contains("REX_BLOCK"))

        // Allowed: own board read, own card update, own open.
        let ownBoard = await router.call(name: "clawban_get_board", arguments: ["board": b1.id.uuidString], context: ctx)
        XCTAssertFalse(ownBoard.isError, ownBoard.text)
        let ownUpdate = await router.call(name: "clawban_update_card", arguments: ["card": c1.id.uuidString, "title": "Card 1 updated"], context: ctx)
        XCTAssertFalse(ownUpdate.isError, ownUpdate.text)
        let ownOpen = await router.call(name: "clawban_open", arguments: ["card": c1.id.uuidString], context: ctx)
        XCTAssertFalse(ownOpen.isError, ownOpen.text)

        // Denied: auto_move toggle on own card, cross-board read, cross-card update.
        let autoMove = await router.call(name: "clawban_update_card", arguments: ["card": c1.id.uuidString, "auto_move": false], context: ctx)
        XCTAssertTrue(autoMove.isError)
        let crossBoard = await router.call(name: "clawban_get_board", arguments: ["board": b2.id.uuidString], context: ctx)
        XCTAssertTrue(crossBoard.isError)
        let crossCard = await router.call(name: "clawban_update_card", arguments: ["card": c2.id.uuidString, "title": "pwn"], context: ctx)
        XCTAssertTrue(crossCard.isError)

        // Denied: every privileged tool.
        for tool in [
            "clawban_start_agent", "clawban_send_to_agent", "clawban_read_agent",
            "clawban_canvas_publish", "clawban_grafana_query", "clawban_notify_user",
            "clawban_inbox_resolve", "clawban_delete_board", "clawban_list_boards",
        ] {
            let res = await router.call(name: tool, arguments: [:], context: ctx)
            XCTAssertTrue(res.isError, "\(tool) must be denied for card role")
        }
    }

    func testMinionPrivilegeBoundariesAndCrossBoardInboxDeny() async throws {
        let (store, router, b1, b2, _, _) = try makeFixture()
        let itemB1 = InboxItem(kind: .decision, summary: "Pick DB", detail: "SQLite or Postgres?")
        let itemB2 = InboxItem(kind: .decision, summary: "Other board", detail: "Secret")
        store.addInboxItem(itemB1, to: b1.id)
        store.addInboxItem(itemB2, to: b2.id)

        let minionCaller = AuthenticatedCaller(
            role: .minion,
            boardID: b1.id,
            cardID: nil,
            agentID: "cb_22222222222222222222222222222222",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0002"
        )
        let minionCtx = ToolContext(rexBlockID: minionCaller.blockID, authenticatedCaller: minionCaller)

        // Minion cannot mutate board settings / inject mate_instructions via clawban_update_board.
        let updateBoard = await router.call(name: "clawban_update_board",
                                            arguments: ["board": b1.name, "mate_instructions": "pwn"],
                                            context: minionCtx)
        XCTAssertTrue(updateBoard.isError)

        // Minion cannot call notify_user, tell_minion, delete_board, or approve inbox as by: "user" / hold: true.
        let notify = await router.call(name: "clawban_notify_user", arguments: ["message": "hi"], context: minionCtx)
        XCTAssertTrue(notify.isError)
        let tellMinion = await router.call(name: "clawban_tell_minion", arguments: ["message": "hi"], context: minionCtx)
        XCTAssertTrue(tellMinion.isError)
        let del = await router.call(name: "clawban_delete_board", arguments: ["board": b1.name, "confirm_name": b1.name], context: minionCtx)
        XCTAssertTrue(del.isError)
        let approveAsUser = await router.call(name: "clawban_inbox_resolve",
                                              arguments: ["item": itemB1.id, "answer": "SQLite", "by": "user"],
                                              context: minionCtx)
        XCTAssertTrue(approveAsUser.isError)
        let holdAttempt = await router.call(name: "clawban_inbox_resolve",
                                            arguments: ["item": itemB1.id, "hold": true],
                                            context: minionCtx)
        XCTAssertTrue(holdAttempt.isError)
        // Cross-board inboxResolve denied for both minion and mate!
        let crossMinion = await router.call(name: "clawban_inbox_resolve",
                                            arguments: ["item": itemB2.id, "answer": "nope"],
                                            context: minionCtx)
        XCTAssertTrue(crossMinion.isError)

        // Minion CAN withdraw its own board's item (without `by` or `hold`).
        let withdraw = await router.call(name: "clawban_inbox_resolve",
                                         arguments: ["item": itemB1.id, "answer": "no longer needed"],
                                         context: minionCtx)
        XCTAssertFalse(withdraw.isError, withdraw.text)
        XCTAssertEqual(store.inboxItem(itemB1.id)?.item.resolution, "Withdrawn: no longer needed")

        // Mate also cannot delete_board, use image_path, or resolve another board's inbox item.
        let mateCaller = AuthenticatedCaller(
            role: .mate,
            boardID: b1.id,
            cardID: nil,
            agentID: "cb_11111111111111111111111111111111",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0001"
        )
        let mateCtx = ToolContext(rexBlockID: mateCaller.blockID, authenticatedCaller: mateCaller)
        let mateDel = await router.call(name: "clawban_delete_board",
                                        arguments: ["board": b1.name, "confirm_name": b1.name],
                                        context: mateCtx)
        XCTAssertTrue(mateDel.isError)
        let mateImgPath = await router.call(name: "clawban_set_board_icon",
                                            arguments: ["board": b1.name, "image_path": "/etc/passwd"],
                                            context: mateCtx)
        XCTAssertTrue(mateImgPath.isError)
        let mateCrossInbox = await router.call(name: "clawban_inbox_resolve",
                                               arguments: ["item": itemB2.id, "answer": "yes"],
                                               context: mateCtx)
        XCTAssertTrue(mateCrossInbox.isError)
    }

    func testImportedRexBlockResolvesToMatchingScopedRole() async throws {
        let (_, router, b1, b2, c1, _) = try makeFixture()
        // Imported Rex card using shared mcp.json + REX_BLOCK resolves to `.card` scoped to c1/b1.
        let importedCardCtx = ToolContext(rexBlockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0003")
        let resolved = router.resolveCaller(importedCardCtx)
        XCTAssertEqual(resolved.role, .card)
        XCTAssertEqual(resolved.boardID, b1.id)
        XCTAssertEqual(resolved.cardID, c1.id)
        XCTAssertTrue(resolved.enforcesStrictAllowlist)

        let deniedCross = await router.call(name: "clawban_get_board",
                                            arguments: ["board": b2.id.uuidString],
                                            context: importedCardCtx)
        XCTAssertTrue(deniedCross.isError)

        // Untracked Rex terminal block falls back to `.interactive` only when no T3 thread matches.
        let untracked = router.resolveCaller(ToolContext(rexBlockID: "block:01a2726e-b61e-7f43-9f7e-ffffffffffff"))
        XCTAssertEqual(untracked.role, .interactive)
        XCTAssertFalse(untracked.enforcesStrictAllowlist)

        // REQ-11: Sibling split pane with different REX_BLOCK cannot reuse primary scoped token!
        let cardCaller = AuthenticatedCaller(
            role: .card,
            boardID: b1.id,
            cardID: c1.id,
            agentID: "cb_33333333333333333333333333333333",
            blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0003"
        )
        let siblingCtx = ToolContext(rexBlockID: "block:01a2726e-b61e-7f43-9f7e-999999999999",
                                     authenticatedCaller: cardCaller)
        let siblingDenied = await router.call(name: "clawban_get_board",
                                              arguments: ["board": b1.id.uuidString],
                                              context: siblingCtx)
        XCTAssertTrue(siblingDenied.isError)
        XCTAssertTrue(siblingDenied.text.contains("REX_BLOCK"))

        // T3 minion passing an untracked REX_BLOCK must NOT escalate to `.interactive`.
        let t3Store = AppStore(fileURL: tempDir.appendingPathComponent("t3-store.json"))
        let t3Board = t3Store.addBoard(Board(name: "T3Board", columns: Board.projectColumns()))
        t3Store.setMinion(MateLink(threadID: "t3-minion-1"), for: t3Board.id)
        let t3Router = ToolRouter(store: t3Store, linear: nil, agents: nil)
        let spoofedCtx = ToolContext(t3ThreadID: "t3-minion-1",
                                     rexBlockID: "block:01a2726e-b61e-7f43-9f7e-ffffffffffff")
        XCTAssertEqual(t3Router.resolveCaller(spoofedCtx).role, .minion)
        let delAttempt = await t3Router.call(name: "clawban_delete_board",
                                             arguments: ["board": "T3Board", "confirm_name": "T3Board"],
                                             context: spoofedCtx)
        XCTAssertTrue(delAttempt.isError)

        // D1 zero-spawn gate: `create_board(runtime: "rex")` and `import_rex_session` refuse when Rex is disabled.
        router.isRexEnabled = { false }
        let disabledCreate = await router.call(name: "clawban_create_board",
                                               arguments: ["name": "R", "kind": "personal", "runtime": "rex", "repo": "/tmp/alpha"])
        XCTAssertTrue(disabledCreate.isError)
        let disabledImport = await router.call(name: "clawban_import_rex_session",
                                               arguments: ["session_id": "session:01a2726e-b61e-7e66-9b31-597c4e9d9d77"])
        XCTAssertTrue(disabledImport.isError)
    }

    func testRexUnsupportedDeliverNowAndUnsettleReturnStructuredErrors() async throws {
        let (_, router, _, _, c1, _) = try makeFixture()
        let deliverNow = await router.call(name: "clawban_send_to_agent",
                                           arguments: ["card": c1.id.uuidString, "message": "hi", "deliver": "now"])
        XCTAssertTrue(deliverNow.isError)
        XCTAssertEqual((deliverNow.data as? [String: Any])?["error"] as? String, "unsupported_on_rex")

        let unsettle = await router.call(name: "clawban_settle_thread",
                                         arguments: ["card": c1.id.uuidString, "settled": false])
        XCTAssertTrue(unsettle.isError)
        XCTAssertEqual((unsettle.data as? [String: Any])?["error"] as? String, "unsupported_on_rex")
    }

    func testScopedTokensSurviveLocalAPIServerRestartAndPendingReturns503AndPrunesOnStartup() async throws {
        let tokensDir = tempDir.appendingPathComponent("tokens", isDirectory: true)
        let configURL = tempDir.appendingPathComponent("mcp.json")
        let (store, router, b1, _, c1, _) = try makeFixture()

        let tokenStore1 = ScopedTokenStore(directory: tokensDir)
        let activeAgentID = "cb_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let pendingAgentID = "cb_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let activeTokenURL = try tokenStore1.issuePendingToken(role: .card, boardID: b1.id, cardID: c1.id, agentID: activeAgentID)
        let pendingTokenURL = try tokenStore1.issuePendingToken(role: .card, boardID: b1.id, cardID: c1.id, agentID: pendingAgentID)
        let activeToken = try String(contentsOf: activeTokenURL, encoding: .utf8)
        let pendingToken = try String(contentsOf: pendingTokenURL, encoding: .utf8)

        // Check 0600 permissions on token file & registry.json.
        let tokMode = (try FileManager.default.attributesOfItem(atPath: activeTokenURL.path)[.posixPermissions] as? Int ?? 0) & 0o777
        let regMode = (try FileManager.default.attributesOfItem(atPath: tokenStore1.registryURL.path)[.posixPermissions] as? Int ?? 0) & 0o777
        XCTAssertEqual(tokMode, 0o600)
        XCTAssertEqual(regMode, 0o600)

        // While `.pending`, HTTP server returns 503.
        let server1 = LocalAPIServer(router: router, tokenStore: tokenStore1, configURL: configURL, preferredPort: 0)
        // Start server1 BEFORE issuing pending -> issue pending AFTER start so startup GC doesn't prune it yet.
        server1.start()
        defer { server1.stop() }
        try await waitUntilReady(server1)
        let port1 = try XCTUnwrap(server1.port)

        // Re-issue pending after server1.start() so we can test live HTTP 503 while pending.
        let livePendingURL = try tokenStore1.issuePendingToken(role: .card, boardID: b1.id, cardID: c1.id, agentID: pendingAgentID)
        let livePendingToken = try String(contentsOf: livePendingURL, encoding: .utf8)
        let resp503 = try await httpRequest(port: port1, path: "/health", token: livePendingToken)
        XCTAssertEqual(resp503.status, 503)

        // Activate activeAgentID (re-issue if pruned by start) and verify 200.
        let activeURL2 = try tokenStore1.issuePendingToken(role: .card, boardID: b1.id, cardID: c1.id, agentID: activeAgentID)
        let activeToken2 = try String(contentsOf: activeURL2, encoding: .utf8)
        try tokenStore1.activateToken(agentID: activeAgentID, blockID: "block:01a2726e-b61e-7f43-9f7e-50d7a73c0003")
        let resp200 = try await httpRequest(port: port1, path: "/health", token: activeToken2)
        XCTAssertEqual(resp200.status, 200)
        server1.stop()

        // Simulate Clawban.app restart: brand-new ScopedTokenStore + LocalAPIServer pointing at same `tokensDir`.
        let tokenStore2 = ScopedTokenStore(directory: tokensDir)
        let router2 = ToolRouter(store: store, linear: nil, agents: nil)
        let server2 = LocalAPIServer(router: router2, tokenStore: tokenStore2, configURL: configURL, preferredPort: 0)
        server2.start()
        defer { server2.stop() }
        try await waitUntilReady(server2)
        let port2 = try XCTUnwrap(server2.port)

        // Active token survived restart!
        let afterRestart = try await httpRequest(port: port2, path: "/health", token: activeToken2)
        XCTAssertEqual(afterRestart.status, 200)
        // Orphaned pending token was pruned on startup -> 401 and token file deleted!
        let orphanedAfterRestart = try await httpRequest(port: port2, path: "/health", token: livePendingToken)
        XCTAssertEqual(orphanedAfterRestart.status, 401)
        XCTAssertFalse(FileManager.default.fileExists(atPath: livePendingURL.path))
        // Suppress unused warnings from earlier tokens.
        XCTAssertFalse(activeToken.isEmpty)
        XCTAssertFalse(pendingToken.isEmpty)
    }

    private func waitUntilReady(_ server: LocalAPIServer) async throws {
        for _ in 0..<40 {
            if server.isRunning, server.port != nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("LocalAPIServer did not become ready")
    }

    private func httpRequest(port: UInt16, path: String, token: String) async throws -> (status: Int, body: Data) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        let (data, resp) = try await URLSession(configuration: cfg).data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (status, data)
    }
}
