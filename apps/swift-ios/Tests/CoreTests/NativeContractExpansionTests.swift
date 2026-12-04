import XCTest
@testable import T3Code

@MainActor
final class NativeContractExpansionTests: XCTestCase {
    func testAdministrativeClientSessionContractsAndRequests() async throws {
        let environment = Environment(
            id: "environment-1",
            label: "Studio",
            httpBaseURL: URL(string: "https://studio.example")!,
            webSocketBaseURL: URL(string: "wss://studio.example")!
        )
        let credentials = InMemoryCredentialStore(credentials: [
            environment.id: EnvironmentCredential(
                accessToken: "bearer",
                scopes: ["access:read", "access:write"]
            ),
        ])
        let transport = AccessHTTPTransport()
        let api = EnvironmentAPI(transport: transport, credentials: credentials)

        let sessions = try await api.clientSessions(for: environment)
        let revoked = try await api.revokeClientSession(
            id: "session-2",
            environment: environment
        )
        let others = try await api.revokeOtherClientSessions(for: environment)

        XCTAssertEqual(sessions.first?.client.label, "Big O")
        XCTAssertEqual(sessions.first?.client.deviceType, "mobile")
        XCTAssertFalse(sessions.first?.current ?? true)
        XCTAssertTrue(revoked.revoked)
        XCTAssertEqual(others.revokedCount, 2)

        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path }, [
            "/api/auth/clients",
            "/api/auth/clients/revoke",
            "/api/auth/clients/revoke-others",
        ])
        XCTAssertTrue(requests.allSatisfy {
            $0.value(forHTTPHeaderField: "Authorization") == "Bearer bearer"
        })
        XCTAssertTrue(requests.allSatisfy {
            $0.value(forHTTPHeaderField: "Accept-Encoding") == "gzip"
        })
        let revokeBody = try JSONDecoder.t3.decode(
            [String: String].self,
            from: try XCTUnwrap(requests[1].httpBody)
        )
        XCTAssertEqual(revokeBody, ["sessionId": "session-2"])
    }

    func testClientSessionsUsesSubscribeAuthAccessAndFallsBackOnlyWhenUnsupported() async throws {
        let environment = Environment(
            id: "environment-1",
            label: "Studio",
            httpBaseURL: URL(string: "https://studio.example")!,
            webSocketBaseURL: URL(string: "wss://studio.example")!
        )
        let credentials = InMemoryCredentialStore(credentials: [
            environment.id: EnvironmentCredential(
                accessToken: "bearer",
                scopes: ["access:read", "access:write"]
            ),
        ])

        // 1. Modern HEAD server: reads snapshot from subscribeAuthAccess without GET /api/auth/clients.
        let modernTransport = AccessHTTPTransport()
        let modernSocket = AuthAccessTestConnection(unsupported: false)
        let modernClient = T3Client(
            environment: environment,
            credentialStore: credentials,
            httpTransport: modernTransport,
            webSocketConnector: AuthAccessTestConnector(connection: modernSocket)
        )
        let modernSessions = try await modernClient.clientSessions()
        await modernClient.disconnect()

        XCTAssertEqual(modernSessions.map(\.sessionId), ["session-ws"])
        XCTAssertEqual(modernSessions.first?.client.label, "iPad Air")
        let modernMethods = await modernSocket.methods
        XCTAssertEqual(modernMethods, ["subscribeAuthAccess"])
        let modernHTTPPaths = await modernTransport.requests.compactMap { $0.url?.path }
        XCTAssertFalse(modernHTTPPaths.contains("/api/auth/clients"))

        // 2. Older server without subscribeAuthAccess: falls back to GET /api/auth/clients.
        let legacyTransport = AccessHTTPTransport()
        let legacySocket = AuthAccessTestConnection(unsupported: true)
        let legacyClient = T3Client(
            environment: environment,
            credentialStore: credentials,
            httpTransport: legacyTransport,
            webSocketConnector: AuthAccessTestConnector(connection: legacySocket)
        )
        let legacySessions = try await legacyClient.clientSessions()
        await legacyClient.disconnect()

        XCTAssertEqual(legacySessions.map(\.sessionId), ["session-2"])
        let legacyHTTPPaths = await legacyTransport.requests.compactMap { $0.url?.path }
        XCTAssertTrue(legacyHTTPPaths.contains("/api/auth/clients"))
    }

    func testImageAttachmentBuildsExactTurnUploadShape() throws {
        let image = try UploadChatImageAttachment(
            data: Data([0x89, 0x50, 0x4e, 0x47]),
            name: "screenshot.png",
            mimeType: "image/png"
        )
        let command = try OrchestrationCommands.sendTurn(
            threadID: "thread-1",
            text: "What is in this image?",
            runtimeMode: .fullAccess,
            model: ModelSelection(instanceId: "codex", model: "gpt-5.6-sol"),
            attachments: [image],
            commandID: "command-1",
            messageID: "message-1",
            createdAt: "2026-07-30T12:00:00.000Z"
        )

        guard case let .array(attachments)? = command["message"]?["attachments"] else {
            return XCTFail("Expected an attachment array")
        }
        let attachment = try XCTUnwrap(attachments.first)
        XCTAssertEqual(attachment["type"]?.stringValue, "image")
        XCTAssertEqual(attachment["name"]?.stringValue, "screenshot.png")
        XCTAssertEqual(attachment["mimeType"]?.stringValue, "image/png")
        guard case let .number(sizeBytes)? = attachment["sizeBytes"] else {
            return XCTFail("Expected numeric attachment size")
        }
        XCTAssertEqual(sizeBytes, 4)
        XCTAssertEqual(
            attachment["dataUrl"]?.stringValue,
            "data:image/png;base64,iVBORw=="
        )
        XCTAssertEqual(command["modelSelection"]?["instanceId"]?.stringValue, "codex")
    }

    func testImageAttachmentRejectsOversizedInput() {
        XCTAssertThrowsError(
            try UploadChatImageAttachment(
                data: Data(count: UploadChatImageAttachment.maximumBytes + 1),
                name: "huge.png",
                mimeType: "image/png"
            )
        ) { error in
            guard case ImageAttachmentError.tooLarge = error else {
                return XCTFail("Expected size validation, got \(error)")
            }
        }
    }

    func testUploadedImageAttachmentUsesPersistedReferenceInsteadOfInlineBytes() throws {
        let image = try UploadChatImageAttachment(
            data: Data([0x89, 0x50, 0x4e, 0x47]),
            name: "screenshot.png",
            mimeType: "image/png"
        )
        let command = try OrchestrationCommands.sendTurn(
            threadID: "thread-1",
            text: "Review the screenshot",
            runtimeMode: .fullAccess,
            attachments: [image],
            uploadedAttachments: [image.uploadedJSONValue(id: "attachment-1")]
        )

        guard case let .array(attachments)? = command["message"]?["attachments"],
              let attachment = attachments.first else {
            return XCTFail("Expected an uploaded attachment reference")
        }
        XCTAssertEqual(attachment["id"]?.stringValue, "attachment-1")
        XCTAssertEqual(attachment["mimeType"]?.stringValue, "image/png")
        XCTAssertNil(attachment["dataUrl"])
    }

    func testSignedAttachmentUploadPostsImageBytesWithoutCredentials() async throws {
        let transport = AccessHTTPTransport()
        let api = EnvironmentAPI(transport: transport, credentials: InMemoryCredentialStore())
        let data = Data([0x89, 0x50, 0x4e, 0x47])

        try await api.uploadAttachment(
            data,
            mimeType: "image/png",
            to: URL(string: "https://studio.example/api/attachments/upload/signed-token")!
        )

        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, data)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), "4")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testEnvironmentDescriptorDecodesAttachmentUploadCapability() throws {
        let descriptor = try JSONDecoder.t3.decode(
            EnvironmentDescriptor.self,
            from: Data(
                """
                {
                  "environmentId": "environment-1",
                  "label": "Studio",
                  "platform": {"os": "darwin", "arch": "arm64"},
                  "serverVersion": "1.0.0", "orchestrationProtocolVersion": 2,
                  "capabilities": {
                    "repositoryIdentity": true,
                    "attachmentUploads": true,
                    "fileAttachments": {"maxUploadBytes": 123456}
                  }
                }
                """.utf8
            )
        )

        XCTAssertEqual(descriptor.capabilities.attachmentUploads, true)
        XCTAssertEqual(descriptor.capabilities.fileAttachments?.maxUploadBytes, 123_456)
        XCTAssertEqual(RPCMethod.attachmentsCreateUploadURL.rawValue, "attachments.createUploadUrl")
        XCTAssertEqual(RPCMethod.attachmentsDelete.rawValue, "attachments.delete")
    }

    func testReorderCapabilitiesAndPinOrderKeyDecode() throws {
        let descriptor = try JSONDecoder.t3.decode(
            EnvironmentDescriptor.self,
            from: Data(
                """
                {
                  "environmentId": "environment-1",
                  "label": "Studio",
                  "platform": {"os": "darwin", "arch": "arm64"},
                  "serverVersion": "1.0.0", "orchestrationProtocolVersion": 2,
                  "capabilities": {
                    "repositoryIdentity": true,
                    "threadPinning": true,
                    "threadPinReorder": true,
                    "threadActiveReorder": false
                  }
                }
                """.utf8
            )
        )
        XCTAssertEqual(descriptor.capabilities.threadPinReorder, true)
        XCTAssertEqual(descriptor.capabilities.threadActiveReorder, false)

        // Servers that predate reordering omit both flags: decode to nil,
        // treated as unsupported everywhere downstream.
        let legacy = try JSONDecoder.t3.decode(
            EnvironmentDescriptor.self,
            from: Data(
                """
                {
                  "environmentId": "environment-2",
                  "label": "Legacy",
                  "platform": {"os": "darwin", "arch": "arm64"},
                  "serverVersion": "0.9.0", "orchestrationProtocolVersion": 2,
                  "capabilities": {"repositoryIdentity": true}
                }
                """.utf8
            )
        )
        XCTAssertNil(legacy.capabilities.threadPinReorder)
        XCTAssertNil(legacy.capabilities.threadActiveReorder)

        let snapshot = try JSONDecoder.t3.decode(
            OrchestrationShellSnapshot.self,
            from: Data(
                """
                {
                  "snapshotSequence": 1,
                  "updatedAt": "2026-09-12T00:00:00.000Z",
                  "projects": [],
                  "threads": [{
                    "id": "thread-1",
                    "projectId": "project-1",
                    "title": "Task",
                    "modelSelection": {"instanceId": "codex", "model": "gpt-5.6-sol"},
                    "runtimeMode": "full-access",
                    "interactionMode": "default",
                    "createdAt": "2026-09-12T00:00:00.000Z",
                    "updatedAt": "2026-09-12T00:00:00.000Z",
                    "pinnedAt": "2026-09-12T00:00:00.000Z",
                    "pinOrderKey": "mn",
                    "hasPendingApprovals": false,
                    "hasPendingUserInput": false,
                    "hasActionableProposedPlan": false
                  }]
                }
                """.utf8
            )
        )
        XCTAssertEqual(snapshot.threads.count, 1)
        XCTAssertEqual(snapshot.threads.first?.pinOrderKey, "mn")
        XCTAssertNil(snapshot.threads.first?.activeOrderKey)
    }

    func testCodexFeedbackContractMatchesTheServerRPC() throws {
        let result = try JSONDecoder.t3.decode(
            ProviderUploadFeedbackResult.self,
            from: Data(#"{"feedbackId":"codex-thread-1"}"#.utf8)
        )

        XCTAssertEqual(result.feedbackId, "codex-thread-1")
        XCTAssertEqual(RPCMethod.providerUploadFeedback.rawValue, "provider.uploadFeedback")
    }

    func testAssetContractUsesExactTagsAndResultFields() throws {
        XCTAssertEqual(RPCMethod.assetsCreateURL.rawValue, "assets.createUrl")
        let legacyAttachment = AssetResource.attachment(id: "attachment-1").jsonValue
        XCTAssertEqual(
            legacyAttachment["_tag"]?.stringValue,
            "attachment"
        )
        XCTAssertNil(legacyAttachment["fileName"])
        XCTAssertNil(legacyAttachment["mimeType"])
        XCTAssertEqual(
            AssetResource.attachment(
                id: "attachment-2",
                fileName: "report.pdf",
                mimeType: "application/pdf"
            ).jsonValue,
            .object([
                "_tag": .string("attachment"),
                "attachmentId": .string("attachment-2"),
                "fileName": .string("report.pdf"),
                "mimeType": .string("application/pdf"),
            ])
        )
        XCTAssertEqual(
            AssetResource.workspaceFile(
                threadID: "thread-1",
                path: "screenshots/app.png"
            ).jsonValue["threadId"]?.stringValue,
            "thread-1"
        )
        XCTAssertEqual(
            AssetResource.mediaFile(
                threadID: "thread-2",
                path: "uploads/report.pdf"
            ).jsonValue,
            .object([
                "_tag": .string("media-file"),
                "threadId": .string("thread-2"),
                "path": .string("uploads/report.pdf"),
            ])
        )
        let result = try JSONDecoder.t3.decode(
            AssetCreateURLResult.self,
            from: Data(
                """
                {
                  "relativeUrl": "/api/assets/signed/image.png",
                  "expiresAt": 1785466800000
                }
                """.utf8
            )
        )
        XCTAssertEqual(result.relativeUrl, "/api/assets/signed/image.png")
        XCTAssertEqual(result.expiresAt, 1_785_466_800_000)
        XCTAssertEqual(
            RPCMethod.reviewDiffFileContents.rawValue,
            "review.getDiffFileContents"
        )
        let contents = try JSONDecoder.t3.decode(
            ReviewDiffFileContents.self,
            from: Data(#"{"oldContents":"before\n","newContents":"after\n"}"#.utf8)
        )
        XCTAssertEqual(contents.oldContents, "before\n")
        XCTAssertEqual(contents.newContents, "after\n")
    }

    func testServerConfigDecodesFullModelPickerCatalogue() throws {
        let config = try JSONDecoder.t3.decode(
            ServerConfigSnapshot.self,
            from: Data(
                """
                {
                  "settings": {
                    "defaultThreadEnvMode": "worktree",
                    "newWorktreesStartFromOrigin": false
                  },
                  "providers": [{
                    "instanceId": "codex-work",
                    "driver": "codex",
                    "displayName": "Codex",
                    "accentColor": "#10a37f",
                    "badgeLabel": "OpenAI",
                    "showInteractionModeToggle": true,
                    "requiresNewThreadForModelChange": false,
                    "enabled": true,
                    "installed": true,
                    "version": "1.2.3",
                    "status": "ready",
                    "auth": {
                      "status": "authenticated",
                      "type": "chatgpt",
                      "label": "ChatGPT",
                      "email": "theo@example.com"
                    },
                    "checkedAt": "2026-07-30T12:00:00.000Z",
                    "availability": "available",
                    "models": [{
                      "slug": "gpt-5.6-sol",
                      "name": "GPT-5.6 Sol",
                      "shortName": "Sol",
                      "isCustom": false,
                      "isDefault": true,
                      "capabilities": {
                        "optionDescriptors": [{
                          "id": "effort",
                          "type": "select",
                          "label": "Reasoning",
                          "description": "How hard the model thinks.",
                          "options": [{
                            "id": "high",
                            "label": "High",
                            "isDefault": true
                          }],
                          "currentValue": "high"
                        }, {
                          "id": "fastMode",
                          "type": "boolean",
                          "label": "Fast mode",
                          "currentValue": true
                        }]
                      }
                    }, {
                      "slug": "gpt-5.6-terra",
                      "name": "GPT-5.6 Terra",
                      "shortName": "Terra",
                      "isCustom": false,
                      "isDefault": false,
                      "isLegacy": true,
                      "capabilities": null
                    }],
                    "slashCommands": [{
                      "name": "review",
                      "description": "Review the current changes",
                      "input": { "hint": "focus" }
                    }],
                    "skills": [{
                      "name": "gh-fix-ci",
                      "description": "Fix CI failures",
                      "path": "/skills/gh-fix-ci/SKILL.md",
                      "scope": "user",
                      "enabled": true,
                      "displayName": "Fix CI",
                      "shortDescription": "Debug GitHub Actions"
                    }]
                  }]
                }
                """.utf8
            )
        )

        let provider = try XCTUnwrap(config.providers.first)
        XCTAssertEqual(provider.instanceId, "codex-work")
        XCTAssertEqual(provider.auth.status, "authenticated")
        XCTAssertEqual(provider.models.map(\.slug), ["gpt-5.6-sol", "gpt-5.6-terra"])
        XCTAssertEqual(provider.slashCommands?.first?.name, "review")
        XCTAssertEqual(provider.slashCommands?.first?.input?.hint, "focus")
        XCTAssertEqual(provider.skills?.first?.displayName, "Fix CI")
        XCTAssertEqual(config.settings?.defaultThreadEnvMode, .worktree)
        XCTAssertEqual(config.settings?.newWorktreesStartFromOrigin, false)
        let model = try XCTUnwrap(provider.models.first)
        XCTAssertEqual(model.slug, "gpt-5.6-sol")
        XCTAssertNil(model.isLegacy)
        XCTAssertEqual(provider.models[1].isLegacy, true)
        let descriptors = try XCTUnwrap(model.capabilities?.optionDescriptors)
        guard case let .select(effort) = descriptors[0],
              case let .boolean(fastMode) = descriptors[1]
        else {
            return XCTFail("Expected typed select and boolean descriptors")
        }
        XCTAssertEqual(effort.options.first?.label, "High")
        XCTAssertEqual(effort.currentValue, "high")
        XCTAssertEqual(fastMode.currentValue, true)
    }

    func testServerConfigSettingsUpdateDecodesEnvironmentPreferences() throws {
        let event = try JSONDecoder.t3.decode(
            ServerConfigStreamEvent.self,
            from: Data(
                """
                {
                  "version": 1,
                  "type": "settingsUpdated",
                  "payload": {
                    "settings": {
                      "defaultThreadEnvMode": "worktree",
                      "newWorktreesStartFromOrigin": false
                    }
                  }
                }
                """.utf8
            )
        )

        guard case let .settingsUpdated(settings) = event else {
            return XCTFail("Expected a settings update")
        }
        XCTAssertEqual(settings.defaultThreadEnvMode, .worktree)
        XCTAssertFalse(settings.newWorktreesStartFromOrigin)
    }

    func testProviderArraysDropOnlyUnknownProviderEntries() throws {
        let providers = """
        [{
          "instanceId": "future-provider",
          "driver": "future",
          "enabled": true,
          "installed": true,
          "status": "ready",
          "auth": { "status": "authenticated" },
          "checkedAt": "2026-08-04T12:00:00.000Z",
          "models": [{
            "slug": "future-model",
            "name": "Future",
            "isCustom": false,
            "capabilities": {
              "optionDescriptors": [{ "type": "future-option" }]
            }
          }]
        }, {
          "instanceId": "codex",
          "driver": "codex",
          "enabled": true,
          "installed": true,
          "status": "ready",
          "auth": { "status": "authenticated" },
          "checkedAt": "2026-08-04T12:00:00.000Z",
          "models": [{
            "slug": "gpt-5.6-sol",
            "name": "GPT-5.6 Sol",
            "isCustom": false,
            "isLegacy": false
          }]
        }]
        """
        let snapshot = try JSONDecoder.t3.decode(
            ServerConfigSnapshot.self,
            from: Data(
                """
                {
                  "providers": \(providers),
                  "settings": {
                    "defaultThreadEnvMode": "worktree",
                    "newWorktreesStartFromOrigin": false
                  }
                }
                """.utf8
            )
        )

        XCTAssertEqual(snapshot.providers.map(\.instanceId), ["codex"])
        XCTAssertEqual(snapshot.settings?.defaultThreadEnvMode, .worktree)

        let event = try JSONDecoder.t3.decode(
            ServerConfigStreamEvent.self,
            from: Data(
                """
                {
                  "type": "providerStatuses",
                  "payload": { "providers": \(providers) }
                }
                """.utf8
            )
        )
        guard case let .providerStatuses(decodedProviders) = event else {
            return XCTFail("Expected provider statuses")
        }
        XCTAssertEqual(decodedProviders.map(\.instanceId), ["codex"])
    }
}

private actor AccessHTTPTransport: HTTPTransport {
    private(set) var requests: [URLRequest] = []

    func data(for request: URLRequest) -> (Data, HTTPURLResponse) {
        requests.append(request)
        let body: String
        switch request.url?.path {
        case "/.well-known/t3/environment":
            body = """
            {
              "environmentId": "environment-1",
              "label": "Studio",
              "platform": { "os": "darwin", "arch": "arm64" },
              "serverVersion": "1.0.0",
              "orchestrationProtocolVersion": 2,
              "capabilities": {}
            }
            """
        case "/api/auth/websocket-ticket/rpc", "/api/auth/websocket-ticket":
            body = #"{"ticket":"auth-access-ticket","expiresAt":"2099-01-01T00:00:00.000Z"}"#
        case "/api/auth/clients":
            body = """
            [{
              "sessionId": "session-2",
              "subject": "paired-client",
              "scopes": ["orchestration:read"],
              "method": "bearer-access-token",
              "client": {
                "label": "Big O",
                "ipAddress": "192.168.1.10",
                "deviceType": "mobile",
                "os": "iOS"
              },
              "issuedAt": "2026-07-30T12:00:00.000Z",
              "expiresAt": "2026-08-30T12:00:00.000Z",
              "lastConnectedAt": "2026-07-30T12:05:00.000Z",
              "connected": true,
              "current": false
            }]
            """
        case "/api/auth/clients/revoke":
            body = #"{"revoked":true}"#
        case "/api/auth/clients/revoke-others":
            body = #"{"revokedCount":2}"#
        default:
            body = "{}"
        }
        return (
            Data(body.utf8),
            HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
        )
    }
}

private struct AuthAccessTestConnector: WebSocketConnecting {
    let connection: AuthAccessTestConnection
    func connect(to _: URL) async throws -> any WebSocketConnection { connection }
}

private actor AuthAccessTestConnection: WebSocketConnection {
    private let unsupported: Bool
    private(set) var methods: [String] = []
    private var responses: [Data] = []
    private var receiver: CheckedContinuation<Data, Error>?

    init(unsupported: Bool) {
        self.unsupported = unsupported
    }

    func send(_ data: Data) throws {
        let request = try JSONDecoder.t3.decode(JSONValue.self, from: data)
        guard let method = request["tag"]?.stringValue,
              case let .number(rawID) = request["id"] else { return }
        methods.append(method)
        let id = Int(rawID)
        if unsupported {
            try enqueue(.object([
                "_tag": .string("Exit"),
                "requestId": .number(Double(id)),
                "exit": .object([
                    "_tag": .string("Failure"),
                    "cause": .array([.object([
                        "_tag": .string("Die"),
                        "defect": .string("Unknown request tag: subscribeAuthAccess"),
                    ])]),
                ]),
            ]))
            return
        }
        try enqueue(.object([
            "_tag": .string("Chunk"),
            "requestId": .number(Double(id)),
            "values": .array([
                .object([
                    "version": .number(1),
                    "revision": .number(1),
                    "type": .string("snapshot"),
                    "payload": .object([
                        "pairingLinks": .array([]),
                        "clientSessions": .array([
                            .object([
                                "sessionId": .string("session-ws"),
                                "subject": .string("paired-client"),
                                "scopes": .array([.string("access:read")]),
                                "method": .string("bearer-access-token"),
                                "client": .object([
                                    "label": .string("iPad Air"),
                                    "deviceType": .string("tablet"),
                                    "os": .string("iPadOS"),
                                ]),
                                "issuedAt": .string("2026-07-30T12:00:00.000Z"),
                                "expiresAt": .string("2026-08-30T12:00:00.000Z"),
                                "lastConnectedAt": .string("2026-07-30T12:05:00.000Z"),
                                "connected": .bool(true),
                                "current": .bool(true),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
        ]))
    }

    func receive() async throws -> Data {
        if !responses.isEmpty { return responses.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func close() {
        receiver?.resume(throwing: CancellationError())
        receiver = nil
    }

    private func enqueue(_ value: JSONValue) throws {
        let data = try JSONEncoder.t3.encode(value)
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: data)
        } else {
            responses.append(data)
        }
    }
}
