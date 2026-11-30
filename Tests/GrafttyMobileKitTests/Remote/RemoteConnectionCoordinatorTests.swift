#if canImport(UIKit)
import CryptoKit
import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import Testing
import WebRTC
@testable import GrafttyMobileKit

/// Tests for `RemoteConnectionCoordinator` — negotiate-on-demand, in-flight
/// dedup, registry, and eviction. Stubs `SignalingClient.Transport` (no
/// real network) and the `connectionFactory` test seam (to count/capture
/// constructed connections), but the negotiation body itself still drives
/// a REAL `RemoteHostConnection` through `createOffer()`/`applyAnswer()`
/// against an in-process WebRTC-only `TestAnswerer` (copied from
/// `RemoteHostConnectionLoopbackTests.swift` per that suite's
/// copy-don't-extract precedent) — there's no protocol seam for the SDK
/// layer itself.
@MainActor
@Suite("RemoteConnectionCoordinator — negotiate-on-demand, dedup, registry, eviction (W3 Task 2).", .serialized)
struct RemoteConnectionCoordinatorTests {
    @Test("@spec REMOTE-13.61: When mobile opens a host that is reachable directly or through a paired Mac, the application shall prefer direct access and fall back to the intermediary's worktree identifiers when direct access fails.", arguments: [false, true])
    func mobileWorktreeUsesDirectOrGateway(directAvailable: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let gateway = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(directory: dir)
        let owner = try #require(destination.remoteDeviceID)
        let peer = try #require(coordinator.pairedPeerIdentity(for: destination))
        let direct = WorktreePanes(path: "/repo/feature", displayName: "feature", repoDisplayName: "Project", displayBranch: "feature", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: .init(deviceID: owner, deviceLabel: "LAN Mac", relayDepth: 0),
            sidebar: .init(id: "lan:feature", projectID: "lan:project"))
        let relayed = direct.with(path: "relay-worktree-lan-feature", origin: .init(deviceID: owner, deviceLabel: "LAN Mac", relayDepth: 1))
        var attempts: [UUID] = []
        let operations = HostRouteResolver<UUID>.Operations(connect: { host in
            attempts.append(host.id)
            if host.id == destination.id && !directAvailable { throw URLError(.cannotConnectToHost) }
        }, send: { _, request in
            #expect(request == .listRemoteMacConnections)
            return .remoteMacConnections([.init(deviceID: owner, fingerprint: peer.fingerprint, label: "LAN Mac", lastKnownHost: nil, state: .connected)])
        }, fetch: { host in host.id == destination.id ? [direct] : [relayed] })
        let feed = MultiHostFeed(coordinator: coordinator, routeOperations: operations)
        feed.setHosts([gateway, destination])
        let resolved = try await feed.resolveWorktreeRoute(direct, from: destination)
        #expect(attempts.first == destination.id)
        #expect(resolved.host.id == (directAvailable ? destination.id : gateway.id))
        #expect(resolved.worktree.path == (directAvailable ? direct.path : relayed.path))
        #expect(feed.state.hostID(for: resolved.worktree) == resolved.host.id)
    }

    @Test("@spec REMOTE-13.63: When the selected mobile worktree loses its direct or relayed path, the application shall reconnect through an available route without replacing a newer selection, and shall keep a healthy relayed session when direct access returns.", arguments: ["lost-feed", "terminal-only", "new-selection", "back", "same-gateway"])
    func mobileSelectedSessionRecoversAndStaysOnHealthyRelay(scenario: String) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let gateway = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(directory: dir)
        let owner = try #require(destination.remoteDeviceID)
        let peer = try #require(coordinator.pairedPeerIdentity(for: destination))
        let direct = WorktreePanes(path: "/repo/feature", displayName: "feature", repoDisplayName: "Project", displayBranch: "feature", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "direct-pane", title: "Terminal", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: owner, deviceLabel: "LAN Mac", relayDepth: 0),
            sidebar: .init(id: "lan:feature", projectID: "lan:project", paneIDs: ["direct-pane": "pane-slot"]))
        let relayed = direct.with(path: "relay-worktree-feature",
            layout: .leaf(sessionName: "relay-pane", title: "Terminal", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: owner, deviceLabel: "LAN Mac", relayDepth: 1),
            sidebar: .init(id: "lan:feature", projectID: "lan:project", paneIDs: ["relay-pane": "pane-slot"]))
        var calls = 0
        var onFetch: () -> Void = {}
        defer { onFetch = {} }
        var canRecover = true
        let operations = HostRouteResolver<UUID>.Operations(connect: { host in
            calls += 1
            if host.id == destination.id { throw URLError(.cannotConnectToHost) }
        }, send: { _, _ in
            .remoteMacConnections([.init(deviceID: owner, fingerprint: peer.fingerprint, label: "LAN Mac", lastKnownHost: nil, state: .connected)])
        }, fetch: { _ in onFetch(); return [relayed] })
        let feed = MultiHostFeed(coordinator: coordinator, routeOperations: operations)
        feed.setHosts([destination, gateway])
        let state = IPadAppState()
        let original = scenario == "same-gateway" ? direct.with(path: "old-relay-alias",
            origin: .init(deviceID: owner, deviceLabel: "LAN Mac", relayDepth: 1)) : direct
        state.latestWorktrees = [original]
        state.select(hostID: scenario == "same-gateway" ? gateway.id : destination.id,
                     worktreePath: original.path, paneID: "direct-pane")
        if scenario == "same-gateway" {
            onFetch = {
                feed.receive(.frame(.snapshot([relayed])), from: gateway)
                #expect(feed.shouldRecoverSelection(state), "A fresh frame must not cancel recovery before alias adoption")
            }
        }
        if scenario == "terminal-only" {
            feed.receive(.frame(.snapshot([direct])), from: destination)
            #expect(!feed.shouldRecoverSelection(state))
            feed.terminalConnectionChanged(host: destination.id, worktree: direct.path, pane: "direct-pane", reconnecting: true)
            #expect(!feed.permitsTerminalDial(host: destination.id, worktree: direct.path, pane: "direct-pane"))
        }
        if scenario == "new-selection" {
            onFetch = {
                let intent = feed.beginRouteSelection()
                feed.endRouteSelection(intent)
            }
        } else if scenario == "back" { onFetch = { canRecover = false } }
        #expect(feed.shouldRecoverSelection(state))
        let adopted = try await feed.recoverSelection(state, isCurrent: { canRecover })
        if scenario == "new-selection" || scenario == "back" {
            #expect(!adopted)
            #expect(state.selectedHostId == destination.id)
            #expect(state.selectedWorktreePath == direct.path)
            return
        }
        #expect(adopted)
        #expect(state.selectedHostId == gateway.id)
        #expect(state.selectedWorktreePath == relayed.path)
        #expect(state.focusedPaneId == "relay-pane")
        #expect(feed.permitsTerminalDial(host: destination.id, worktree: direct.path, pane: "direct-pane"))
        let before = calls
        feed.receive(.frame(.snapshot([direct])), from: destination)
        #expect(!feed.shouldRecoverSelection(state))
        #expect(try await !feed.recoverSelection(state))
        #expect(calls == before)
        #expect(state.selectedHostId == gateway.id)
    }



    @Test("Forgetting the destination during establishment prevents downstream reconnect")
    func forgottenDestinationCannotReconnectThroughGateway() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let gateway = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(directory: dir)
        let owner = try #require(destination.remoteDeviceID)
        var requests = 0
        let operations = HostRouteResolver<UUID>.Operations(connect: { host in
            if host.id == destination.id { throw URLError(.cannotConnectToHost) }
            try PinnedHostStore(directory: dir).remove(id: owner)
        }, send: { _, _ in requests += 1; return .ok }, fetch: { _ in [] })
        let feed = MultiHostFeed(coordinator: coordinator, routeOperations: operations)
        feed.setHosts([destination, gateway])
        await #expect(throws: (any Error).self) { _ = try await feed.resolveHostRoute(destination) }
        #expect(requests == 0)
    }

    @Test("Recent and notification host resolution falls back when the direct feed fails", arguments: [false, true])
    func hostOpenFallsBackAfterDirectFeedFailure(failsAfterEstablishment: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let gateway = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(directory: dir)
        let peer = try #require(coordinator.pairedPeerIdentity(for: destination))
        let relayed = WorktreePanes(path: "relay-worktree-feature", displayName: "feature", repoDisplayName: "Project", displayBranch: "feature", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: .init(deviceID: peer.deviceID, deviceLabel: "LAN Mac", relayDepth: 1),
            sidebar: .init(id: "lan:feature", projectID: "lan:project"))
        var reads = 0
        let operations = HostRouteResolver<UUID>.Operations(connect: { _ in }, send: { _, _ in
            .remoteMacConnections([.init(deviceID: peer.deviceID, fingerprint: peer.fingerprint, label: "LAN Mac", lastKnownHost: nil, state: .connected)])
        }, fetch: { host in
            if host.id == destination.id {
                reads += 1
                if !failsAfterEstablishment || reads > 1 { throw URLError(.networkConnectionLost) }
                return []
            }
            return [relayed]
        })
        let feed = MultiHostFeed(coordinator: coordinator, routeOperations: operations)
        feed.setHosts([destination, gateway])
        #expect(try await feed.resolveHostRoute(destination).id == gateway.id)
    }

    @Test("@spec REMOTE-11.14: When the user retries a failed mobile worktree connection, the application shall bypass the failure cooldown and sign a request to replace only that device's existing host connection.", .timeLimit(.minutes(1)))
    func explicitRetryBypassesCooldownAndSignsReplacement() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let offers = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, body in
                if request.url?.path.hasSuffix(RemoteAccessProtocol.challengePath) == true {
                    let probe = try JSONDecoder.iso8601().decode(SignalingChallengeRequest.self, from: body)
                    let challenge = try SignalingChallengeResponse(
                        hostDeviceID: host.remoteDeviceID!, clientDeviceID: probe.clientDeviceID,
                        clientNonce: probe.clientNonce, hostNonce: Data(repeating: 1, count: 32),
                        expiresAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 60),
                        routes: [.init(kind: .lan, baseURL: host.baseURL)], signingKey: hostKey
                    )
                    return Self.httpResponseSuccess(for: request, data: try JSONEncoder.iso8601().encode(challenge))
                }
                let offer = try JSONDecoder.iso8601().decode(AuthenticatedSignalingOffer.self, from: body)
                offers.increment()
                if offers.count == 1 {
                    #expect(offer.replacesExistingConnection != true)
                } else {
                    let key = try ClientIdentityStore(directory: dir).loadOrGenerateAndPersist()
                    let publicKey = try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
                    #expect(offer.hasValidReplacementIntent(using: publicKey))
                }
                return Self.httpResponse(for: request, statusCode: 503, body: "host is busy")
            }),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        #expect(await coordinator.connection(for: host) == nil)
        #expect(offers.count == 1)
        #expect(await coordinator.connection(for: host) == nil)
        #expect(offers.count == 1, "automatic polling must still respect the cooldown")
        #expect(await coordinator.connection(for: host, replacingExistingConnection: true) == nil)
        #expect(offers.count == 2, "Retry must issue a fresh signed offer immediately")
    }

    @Test("@spec REMOTE-2.34: When an interaction needs a host inside its post-failure cooldown, the client shall dial immediately, while background connections keep honoring the cooldown.")
    func wakeRequestBypassesFailureCooldown() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: Curve25519.Signing.PrivateKey())
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { _, _ in dials.increment(); throw URLError(.cannotConnectToHost) }),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        #expect(await coordinator.connection(for: host, wake: .never) == nil)
        let quiet = dials.count
        #expect(quiet > 0)
        #expect(await coordinator.connection(for: host, wake: .never) == nil)
        #expect(dials.count == quiet, "a background connection keeps the cooldown")
        #expect(await coordinator.connection(for: host, wake: .now) == nil)
        #expect(dials.count > quiet, "an interaction dials at once")
    }

    @Test("A request through the feed's provider dials past the cooldown its quiet dials leave")
    func feedProviderDialsInsideCooldown() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: Curve25519.Signing.PrivateKey())
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { _, _ in dials.increment(); throw URLError(.cannotConnectToHost) }),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        let feed = MultiHostFeed(coordinator: coordinator)
        #expect(await coordinator.connection(for: host, wake: .never) == nil)
        let quiet = dials.count
        _ = await feed.provider(for: host)()
        #expect(dials.count > quiet, "a request needs the host, so it dials at once")
        let requested = dials.count
        _ = await feed.provider(for: host, wake: .never)()
        #expect(dials.count == requested, "a background read keeps the cooldown")
    }

    @Test("@spec REMOTE-2.36: When a mobile interaction fetches worktrees or sends a management request after a failed background dial, the application shall bypass the failure cooldown without replaying a management mutation.")
    func demandReadsAndManagementBypassCooldown() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: Curve25519.Signing.PrivateKey())
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(directory: dir,
            signaling: SignalingClient(transport: { _, _ in dials.increment(); throw URLError(.cannotConnectToHost) }),
            now: { Date(timeIntervalSince1970: 1_800_000_000) })
        #expect(await coordinator.connection(for: host, wake: .never) == nil)
        let quiet = dials.count
        _ = try? await coordinator.sendWorktreeManagement(.listRemoteMacConnections, to: host, wake: .never)
        #expect(dials.count == quiet, "background management polls preserve the cooldown")
        let feed = MultiHostFeed(coordinator: coordinator)
        _ = try? await feed.fetchRows(on: host)
        #expect(dials.count > quiet)
        let fetched = dials.count
        _ = try? await coordinator.sendWorktreeManagement(.listRemoteMacConnections, to: host)
        #expect(dials.count > fetched)
    }

    @Test("Concurrent demand callers share one retry after a failed ordinary dial", .timeLimit(.minutes(1)))
    func demandCallersShareRetryAfterFailedOrdinaryDial() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: Curve25519.Signing.PrivateKey())
        let gate = Gate()
        let dials = CallCounter()
        let coordinator = Self.makeCoordinator(directory: dir,
            signaling: SignalingClient(transport: { _, _ in
                dials.increment()
                await gate.wait()
                throw URLError(.cannotConnectToHost)
            }))
        let ordinary = Task { await coordinator.connection(for: host, wake: .whileDialing) }
        try await gate.waitUntilEntered()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let demand = Task { @MainActor in
            signal.yield(())
            return await coordinator.connection(for: host, wake: .now)
        }
        let secondDemand = Task { @MainActor in
            signal.yield(())
            return await coordinator.connection(for: host, wake: .now)
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        _ = await iterator.next()
        await gate.open()
        #expect(await ordinary.value == nil)
        #expect(await demand.value == nil)
        #expect(await secondDemand.value == nil)
        #expect(dials.count == 2, "one failed ordinary dial and one shared demand retry")
    }


    // MARK: - Fast-nil for unpaired hosts

    @Test(.timeLimit(.minutes(1)))
    func hostWithNoRemoteDeviceIDReturnsNilWithoutNegotiating() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { _, _ in Issue.record("transport should not be called"); throw Self.unreachable }),
            connectionFactory: { key, fp in counter.increment(); return RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp) }
        )
        let host = Host(label: "Unpaired", baseURL: URL(string: "https://host.local:9999")!, remoteDeviceID: nil)

        let result = await coordinator.connection(for: host)

        #expect(result == nil)
        #expect(counter.count == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func hostWithRemoteDeviceIDButNoPinnedEntryReturnsNilWithoutNegotiating() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { _, _ in Issue.record("transport should not be called"); throw Self.unreachable }),
            connectionFactory: { key, fp in counter.increment(); return RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp) }
        )
        // remoteDeviceID set, but never added to PinnedHostStore.
        let host = Host(
            label: "Never paired",
            baseURL: URL(string: "https://host.local:9999")!,
            remoteDeviceID: .generate()
        )

        let result = await coordinator.connection(for: host)

        #expect(result == nil)
        #expect(counter.count == 0)
    }

    // MARK: - In-flight dedup

    @Test(.timeLimit(.minutes(1)))
    func concurrentCallsForSameHostDedupToOneNegotiation() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let gate = Gate()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                await gate.wait()
                return Self.httpResponse(for: request, statusCode: 503, body: "host is busy")
            }),
            connectionFactory: { key, fp in counter.increment(); return RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp) }
        )

        async let first = coordinator.connection(for: host)
        async let second = coordinator.connection(for: host)

        // Wait until the first negotiation has actually reached (and
        // parked at) the gate before releasing it — proves the second
        // call is deduped onto the SAME in-flight Task rather than just
        // happening to arrive after the first already finished. 10s
        // (not 5s) because `createOffer()`'s real ICE-gathering wait can
        // ride its own 5s internal timeout on the simulator before the
        // negotiation ever reaches this transport.
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) { await gate.enteredCount >= 1 }
        await gate.open()

        let r1 = await first
        let r2 = await second
        #expect(r1 == nil)
        #expect(r2 == nil)
        #expect(counter.count == 1, "expected exactly one negotiation, factory was called \(counter.count) times")
    }

    // MARK: - Busy (503) is retryable, not permanently cached — but is
    // still subject to the failure cooldown (A3(b)): a 503 is not a
    // PERMANENT failure, so retrying once the cooldown expires is fine;
    // hammering the host again a millisecond later is exactly what the
    // cooldown exists to prevent.

    @Test(.timeLimit(.minutes(1)))
    func busyResponseReturnsNilAndRetriesAfterCooldownExpires() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let clock = MutableClock()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                Self.httpResponse(for: request, statusCode: 503, body: "host is busy")
            }),
            connectionFactory: { key, fp in counter.increment(); return RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp) },
            now: { clock.now() }
        )

        let first = await coordinator.connection(for: host)
        #expect(first == nil)
        #expect(counter.count == 1)

        // Advancing the injected clock (not a real 30s wait) past the
        // cooldown is what proves this is a TEMPORARY, not permanent,
        // failure — see `cooldownSkipsNegotiationWithoutClockAdvance`
        // below for the complementary proof that a call BEFORE the
        // cooldown expires does NOT retry.
        clock.advance(by: 31)

        let second = await coordinator.connection(for: host)
        #expect(second == nil)
        #expect(counter.count == 2, "a 503 must not be cached as a PERMANENT failure — a call after the cooldown expires should retry")
    }

    // MARK: - Failure cooldown (A3(b))

    @Test(.timeLimit(.minutes(1)))
    func cooldownSkipsNegotiationWithoutClockAdvance() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let clock = MutableClock()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                Self.httpResponse(for: request, statusCode: 503, body: "host is busy")
            }),
            connectionFactory: { key, fp in counter.increment(); return RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp) },
            now: { clock.now() }
        )

        let first = await coordinator.connection(for: host)
        #expect(first == nil)
        #expect(counter.count == 1)

        // No clock advance: still within the 30s cooldown window.
        let second = await coordinator.connection(for: host)
        #expect(second == nil)
        #expect(counter.count == 1, "a call within the cooldown window must fast-nil WITHOUT negotiating again")
    }

    @Test(.timeLimit(.minutes(1)))
    func trustedRouteChangeBypassesCooldownForStaleAddress() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir
        )
        let counter = CallCounter()
        let requestedURLs = URLRecorder()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                requestedURLs.append(request.url)
                return Self.httpResponse(
                    for: request,
                    statusCode: 503,
                    body: "host is busy"
                )
            }),
            connectionFactory: { key, fingerprint in
                counter.increment()
                return RemoteHostConnection(
                    clientKey: key,
                    expectedHostFingerprint: fingerprint
                )
            }
        )

        #expect(await coordinator.connection(for: host) == nil)
        #expect(counter.count == 1)

        let deviceID = try #require(host.remoteDeviceID)
        let pinned = try #require(
            try PinnedHostStore(directory: dir).get(id: deviceID)
        )
        coordinator.updateDiscoveryCandidates([
            NearbyMac(
                deviceID: deviceID,
                label: host.label,
                fingerprint: pinned.fingerprint,
                baseURL: URL(string: "http://host.local:52000")!,
                pairingStatus: .required
            )
        ])

        #expect(await coordinator.connection(for: host) == nil)
        #expect(
            counter.count == 2,
            "a trusted route change must bypass the old route's cooldown"
        )
        #expect(requestedURLs.values.compactMap(\.port) == [9999, 52000])
    }

    @Test(.timeLimit(.minutes(1)))
    func suspendedCoordinatorCannotNegotiateUntilAccessIsAllowed() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir
        )
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                Self.httpResponse(
                    for: request,
                    statusCode: 503,
                    body: "host is busy"
                )
            }),
            connectionFactory: { key, fingerprint in
                counter.increment()
                return RemoteHostConnection(
                    clientKey: key,
                    expectedHostFingerprint: fingerprint
                )
            },
            connectionsAllowedInitially: false
        )

        #expect(await coordinator.connection(for: host) == nil)
        #expect(counter.count == 0)

        coordinator.setConnectionsAllowed(true)
        #expect(await coordinator.connection(for: host) == nil)
        #expect(counter.count == 1)

        coordinator.setConnectionsAllowed(false)
        #expect(await coordinator.connection(for: host) == nil)
        #expect(counter.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func rapidResumeStartsFreshAttemptInsteadOfReusingInvalidatedDial() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir
        )
        let counter = CallCounter()
        let gate = Gate()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                await gate.wait()
                return Self.httpResponse(
                    for: request,
                    statusCode: 503,
                    body: "host is busy"
                )
            }),
            connectionFactory: { key, fingerprint in
                counter.increment()
                return RemoteHostConnection(
                    clientKey: key,
                    expectedHostFingerprint: fingerprint
                )
            }
        )

        async let backgroundDial = coordinator.connection(for: host)
        try await RemoteConnectionTestSupport.pollUntil(
            timeout: .seconds(10)
        ) {
            await gate.enteredCount == 1
        }

        coordinator.setConnectionsAllowed(false)
        coordinator.setConnectionsAllowed(true)
        async let foregroundDial = coordinator.connection(for: host)

        try await RemoteConnectionTestSupport.pollUntil(
            timeout: .seconds(10)
        ) {
            await gate.enteredCount == 2
        }
        await gate.open()

        #expect(await backgroundDial == nil)
        #expect(await foregroundDial == nil)
        #expect(
            counter.count == 2,
            "foreground must start fresh instead of inheriting the invalidated dial"
        )
    }

    @Test("@spec REMOTE-2.31: When mobile access is suspended during a dial, the application shall synchronously invalidate the old connection and reject every awaiting caller even if access resumes before store teardown completes.", .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func suspensionRejectsReadyDialDuringStoreTeardown(resume: Bool, provisional: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let hostA = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let hostB = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let pins = PinnedHostStore(directory: dir)
        let originalPin = try pins.get(id: #require(hostB.remoteDeviceID))
        try await ConnectionBox.withFixture { box in
            let dialGate = Gate()
            let teardownGate = Gate()
            let counter = CallCounter()
            var registrations = 0
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(transport: Self.successTransport(box: box, host: hostB, hostKey: hostKey)),
                connectionFactory: { key, fingerprint in
                    counter.increment()
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
                    box.set(connection)
                    return connection
                }
            )
            coordinator.registerPanesStoreForTesting(
                WorktreePanesStore(driver: TeardownGatedDriver(gate: teardownGate)), hostID: hostA.id
            )
            coordinator.beforeRegistration = {
                if !provisional { await dialGate.wait() }
            }
            coordinator.stateAfterRegistration = { connection in
                registrations += 1
                let state = await connection.state
                if provisional { await dialGate.wait() }
                return state
            }
            var usedOldConnection = false
            let first = Task {
                let connection = await coordinator.connection(for: hostB)
                if let connection {
                    usedOldConnection = true
                    _ = await connection.state
                }
                return connection
            }
            var secondEntered = false
            let second = Task {
                secondEntered = true
                return await coordinator.connection(for: hostB)
            }
            do {
                try await dialGate.waitUntilEntered()
                let callerClock = ContinuousClock()
                let callerDeadline = callerClock.now.advanced(by: .seconds(10))
                while !secondEntered, callerClock.now < callerDeadline { await Task.yield() }
                #expect(secondEntered)
                #expect(counter.count == 1, "concurrent callers must share the dial")
                let oldConnection = try #require(box.get())
                coordinator.setConnectionsAllowed(false)
                if resume { coordinator.setConnectionsAllowed(true) }
                #expect(coordinator.registeredConnectionForTesting(hostID: hostB.id) == nil,
                        "suspension must remove provisional registrations synchronously")
                try await teardownGate.waitUntilEntered()
                await dialGate.open()
                #expect(await first.value == nil)
                #expect(await second.value == nil)
                #expect(!usedOldConnection, "a consumer must not use an old dial during suspension")
                #expect(registrations == (provisional ? 1 : 0), "a ready dial must not register after suspension")
                #expect(coordinator.registeredConnectionForTesting(hostID: hostB.id) == nil)
                #expect(await oldConnection.state == .closed)
                let persisted = try pins.get(id: #require(hostB.remoteDeviceID))
                #expect(persisted == originalPin)
                if !resume { #expect(await coordinator.connection(for: hostB) == nil) }
                coordinator.setConnectionsAllowed(true)
                var freshEntered = false
                let fresh = Task {
                    freshEntered = true
                    return await coordinator.connection(for: hostB)
                }
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .seconds(10))
                while !freshEntered, clock.now < deadline { await Task.yield() }
                #expect(freshEntered)
                #expect(counter.count == 1, "resume must wait for store teardown before dialing")
                await teardownGate.open()
                let newConnection = try #require(await fresh.value)
                #expect(newConnection !== oldConnection)
                #expect(counter.count == 2, "stale completion must not impose a cooldown")
                #expect(coordinator.registeredConnectionForTesting(hostID: hostB.id) === newConnection)
                await coordinator.invalidateAll()
            } catch {
                await dialGate.open()
                await teardownGate.open()
                _ = await first.value
                _ = await second.value
                await coordinator.invalidateAll()
                throw error
            }
        }
    }

    @Test("@spec REMOTE-2.32: When a mobile connection request spans an access suspension and resume before starting its dial, the application shall reject that stale request without evicting a newer connection and allow a fresh request to negotiate.", .timeLimit(.minutes(1)), arguments: [false, true])
    func retryAwaitingStoreTeardownCannotCrossAccessGeneration(preserveNewerConnection: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostA = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let hostB = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let retryGate = Gate()
        let suspensionGate = Gate()
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                Self.httpResponse(for: request, statusCode: 503, body: "host is busy")
            }),
            connectionFactory: { key, fingerprint in
                counter.increment()
                return RemoteHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
            }
        )
        coordinator.registerPanesStoreForTesting(
            WorktreePanesStore(driver: TeardownGatedDriver(gate: suspensionGate)), hostID: hostA.id
        )
        coordinator.registerPanesStoreForTesting(
            WorktreePanesStore(driver: TeardownGatedDriver(gate: retryGate)), hostID: hostB.id
        )
        let stale = Task { await coordinator.connection(for: hostB, replacingExistingConnection: true) }
        do {
            try await retryGate.waitUntilEntered()
            coordinator.setConnectionsAllowed(false)
            coordinator.setConnectionsAllowed(true)
            try await suspensionGate.waitUntilEntered()
            await suspensionGate.open()
            // Await the global teardown without creating a negotiation.
            let unpaired = Host(label: "Unpaired", baseURL: hostA.baseURL, remoteDeviceID: nil)
            #expect(await coordinator.connection(for: unpaired) == nil)
            // Seed a known newer connection while the old per-host cleanup is
            // still parked. Only that cleanup's original snapshot may close.
            let key = Curve25519.Signing.PrivateKey()
            let publicKey = try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
            let newer = RemoteHostConnection(clientKey: key, expectedHostFingerprint: RemoteIdentityFingerprint(of: publicKey))
            if preserveNewerConnection {
                coordinator.registerLiveConnectionForTesting(newer, hostID: hostB.id)
            }
            await retryGate.open()
            #expect(await stale.value == nil)
            #expect(counter.count == 0, "the old request must not dial after access resumes")
            if preserveNewerConnection {
                #expect(coordinator.registeredConnectionForTesting(hostID: hostB.id) === newer)
                #expect(await newer.state != .closed)
                await coordinator.invalidate(host: hostB)
            } else {
                await newer.close()
            }
            #expect(await coordinator.connection(for: hostB) == nil)
            #expect(counter.count == 1, "a new request must negotiate without a stale cooldown")
        } catch {
            await retryGate.open()
            await suspensionGate.open()
            _ = await stale.value
            await coordinator.invalidateAll()
            throw error
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func invalidateClearsCooldownAllowingImmediateRetry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let clock = MutableClock()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                Self.httpResponse(for: request, statusCode: 503, body: "host is busy")
            }),
            connectionFactory: { key, fp in counter.increment(); return RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp) },
            now: { clock.now() }
        )

        let first = await coordinator.connection(for: host)
        #expect(first == nil)
        #expect(counter.count == 1)

        // `invalidate(host:)` is the exact call `RootView`'s background
        // scenePhase path makes — a user-driven fresh start must not be
        // blocked by a stale cooldown from a background-era failure (see
        // `invalidate`'s doc comment). No clock advance: proves this is
        // `invalidate` clearing the cooldown, not the cooldown expiring
        // on its own.
        await coordinator.invalidate(host: host)

        let second = await coordinator.connection(for: host)
        #expect(second == nil)
        #expect(counter.count == 2, "invalidate(host:) must clear the cooldown so the very next call negotiates again")
    }

    /// This test's subject is cooldown bookkeeping (`cooldownUntil` is
    /// only ever populated on the FAILURE exit of `negotiate` — see
    /// `fail(host:)` — never on success), not whether a second real
    /// end-to-end WebRTC handshake can complete. `connectionFactory`'s
    /// counter increments the instant `negotiate` calls it — before the
    /// offer/answer exchange even starts — so "the second call wasn't
    /// blocked by a cooldown" is fully proven by `counter.count == 2`
    /// regardless of whether that second attempt goes on to succeed.
    ///
    /// The second attempt therefore fails fast at the signaling step
    /// (`exchangeCount`-gated 503, exactly like
    /// `busyResponseReturnsNilAndRetriesAfterCooldownExpires`'s already-
    /// covered failure path) instead of running a second real loopback
    /// data-channel negotiation. Two real negotiations per test made this
    /// specifically the marginal one under full-suite load on CI: the
    /// FIRST negotiation itself intermittently missed
    /// `RemoteHostConnection`'s 30s `dataChannelOpenTimedOut` on a loaded
    /// simulator (`negotiated` came back `nil`), even though every other
    /// loopback test in the same run — each paying that cost once, not
    /// twice — passed. Cutting this test to one real negotiation removes
    /// one of the suite's real-WebRTC data points without weakening the
    /// assertion it's actually making.
    @Test(.timeLimit(.minutes(2)))
    func successfulNegotiationLeavesNoCooldownForSubsequentRenegotiation() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKey
        )
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let clock = MutableClock()
            let exchangeCount = CallCounter()
            let authenticatedHost = Self.successTransport(
                box: box,
                host: host,
                hostKey: hostKey
            )
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(transport: { request, body in
                    if request.url?.path.hasSuffix(
                        RemoteAccessProtocol.challengePath
                    ) == true {
                        exchangeCount.increment()
                        if exchangeCount.count > 1 {
                            return Self.httpResponse(
                                for: request,
                                statusCode: 503,
                                body: "host is busy"
                            )
                        }
                    }
                    return try await authenticatedHost(request, body)
                }),
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                },
                now: { clock.now() }
            )

            let negotiated = await coordinator.connection(for: host)
            let live = try #require(negotiated)
            #expect(counter.count == 1)

            // Evict via the SAME terminal-transition path
            // `terminalStateChangeEvictsFromRegistry` exercises, then —
            // crucially — retry with NO clock advance. If a successful
            // negotiation ever left a cooldown entry behind, this would
            // fast-nil WITHOUT ever calling `connectionFactory` again, and
            // `counter.count` would stay at 1.
            await live.close()
            try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(5)) {
                _ = await coordinator.connection(for: host)
                return counter.count == 2
            }
            #expect(counter.count == 2, "a successful negotiation must not leave a cooldown behind for the host")
        }
    }

    // MARK: - Eviction on terminal state change

    @Test(.timeLimit(.minutes(2)))
    func terminalStateChangeEvictsFromRegistry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKey
        )
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(
                    transport: Self.successTransport(
                        box: box,
                        host: host,
                        hostKey: hostKey
                    )
                ),
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                }
            )

            let negotiated = await coordinator.connection(for: host)
            let live = try #require(negotiated)
            #expect(counter.count == 1)

            // Fire a terminal transition on the live connection directly —
            // this is the same `.failed`/`.closed` path Task 1 wired
            // `onStateChange` to observe, which the coordinator registered
            // BEFORE `createOffer()`.
            await live.close()

            // Eviction happens asynchronously (the observer hops back onto
            // the coordinator's actor via a `Task`); poll for the effect
            // rather than asserting immediately.
            var again: RemoteHostConnection?
            try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(5)) {
                again = await coordinator.connection(for: host)
                return again !== live
            }
            #expect(counter.count == 2, "eviction should allow a fresh negotiation on the next call")
            await again?.close()
        }
    }

    @Test("@spec REMOTE-2.27: If a mobile connection becomes terminal or loses registration during post-connect verification, then the client shall discard it without saving connection metadata.", .timeLimit(.minutes(1)), arguments: [false, true])
    func rejectedPostConnectVerificationDoesNotRefreshPin(invalidate: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let store = PinnedHostStore(directory: dir)
        let deviceID = try #require(host.remoteDeviceID)
        let stored = try store.get(id: deviceID)
        let before = try #require(stored)
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(transport: Self.successTransport(box: box, host: host, hostKey: hostKey)),
                connectionFactory: { key, fingerprint in
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
                    box.set(connection)
                    return connection
                }
            )
            coordinator.stateAfterRegistration = { [weak coordinator] connection in
                if invalidate {
                    await coordinator?.invalidate(host: host)
                    // Model a nonterminal snapshot taken before the invalidation
                    // was processed by the main actor.
                    return .connected
                }
                await connection.close()
                return await connection.state
            }

            #expect(await coordinator.connection(for: host) == nil)
            let persisted = try store.get(id: before.id)
            #expect(persisted == before)
        }
    }

    @Test("@spec REMOTE-2.29: While a mobile dial awaits post-connect validation, concurrent callers shall await that attempt's final result rather than receive its provisional connection.", .timeLimit(.minutes(1)))
    func waitersDoNotReceiveProvisionalConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: hostKey)
        let store = PinnedHostStore(directory: dir)
        let deviceID = try #require(host.remoteDeviceID)
        let stored = try store.get(id: deviceID)
        let original = try #require(stored)
        try await ConnectionBox.withFixture { box in
            let gate = Gate()
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(transport: Self.successTransport(box: box, host: host, hostKey: hostKey)),
                connectionFactory: { key, fingerprint in
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
                    box.set(connection)
                    return connection
                }
            )
            coordinator.stateAfterRegistration = { connection in
                await gate.wait()
                return await connection.state
            }
            let first = Task { await coordinator.connection(for: host) }
            do { try await gate.waitUntilEntered() }
            catch { await gate.open(); _ = await first.value; throw error }
            let replacement = PinnedHost(
                id: original.id, kind: original.kind,
                publicKey: try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation),
                displayName: "Repaired", pinnedAt: original.pinnedAt, pairingURL: original.pairingURL
            )
            do { try store.upsertAfterPairing(replacement) }
            catch { await gate.open(); _ = await first.value; throw error }
            var secondEntered = false
            var secondFinished = false
            let second = Task {
                secondEntered = true
                let result = await coordinator.connection(for: host)
                secondFinished = true
                return result
            }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(10))
            while !secondEntered, clock.now < deadline { await Task.yield() }
            #expect(secondEntered)
            #expect(!secondFinished)
            await gate.open()
            #expect(await first.value == nil)
            #expect(await second.value == nil)
            let persisted = try store.get(id: original.id)
            #expect(persisted == replacement)
        }
    }

    // MARK: - Register-then-verify (A2(i))

    /// Best-effort regression test, NOT a deterministic RED reproduction:
    /// the race `negotiate`'s register-then-verify guard closes — a
    /// terminal transition landing in the single `await` gap between
    /// `liveConnections[host.id] = connection` and the immediately
    /// following `await connection.state` — depends on WebRTC's internal
    /// ICE/DataChannel-close callback timing relative to actor-hop
    /// scheduling, which this harness has no way to pin exactly. Killing
    /// the answerer shortly after the handshake completes lands the
    /// terminal transition SOMEWHERE close to that gap, sometimes
    /// exercising the new inline guard and sometimes the pre-existing
    /// async `onStateChange` eviction path instead — either is
    /// acceptable, because what this test actually verifies is the
    /// user-visible invariant BOTH paths exist to uphold: the registry
    /// must never stay wedged on a connection whose peer is already gone.
    @Test(.timeLimit(.minutes(1)))
    func negotiationWhosePeerDiesImmediatelyIsNeverLeftRegisteredAsLive() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKey
        )
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(
                    transport: Self.successTransport(
                        box: box,
                        host: host,
                        hostKey: hostKey,
                        afterAnswererReady: { answerer in
                            // Kill the far side shortly after standing up —
                            // races the client's own post-registration verify.
                            box.retain(Task {
                                do { try await Task.sleep(for: .milliseconds(200)) }
                                catch { return }
                                await answerer.close()
                            })
                        }
                    )
                ),
                connectionFactory: { key, fp in
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                }
            )

            let firstResult = await coordinator.connection(for: host)

            // If the guard caught the death inline, `firstResult` is already
            // `nil` and there's nothing further to prove. Otherwise, poll
            // until the dead connection is no longer the one on offer — the
            // pre-existing async `onStateChange` eviction path is the
            // fallback net if the inline guard's exact window was missed.
            try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(20)) {
                guard let firstResult else { return true }
                let again = await coordinator.connection(for: host)
                return again !== firstResult
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func loopbackFixtureClosesEveryClientAndReleasesAnswerers(throwFromBody: Bool) async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let key = try ClientIdentityStore(directory: dir).loadOrGenerateAndPersist()
        let fingerprint = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 1, count: 32))
        let first = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
        let second = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
        weak var answerer: TestAnswerer?
        do {
            try await ConnectionBox.withFixture { box in
                box.set(first)
                box.set(second)
                let peer = TestAnswerer()
                answerer = peer
                box.retain(peer)
                await first.bindIceCandidates(to: peer)
                await peer.bindIceCandidates(to: first)
                if throwFromBody { throw Self.unreachable }
            }
            #expect(!throwFromBody, "fixture should propagate the test failure")
        } catch {
            #expect(throwFromBody)
            #expect(error as NSError == Self.unreachable)
        }
        #expect(await first.state == .closed)
        #expect(await second.state == .closed)
        // Candidate-forwarding tasks may briefly retain the peer after close.
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(5)) { answerer == nil }
    }

    // MARK: - invalidate(host:) closes and evicts

    @Test(.timeLimit(.minutes(2)))
    func invalidateClosesAndEvictsTheLiveConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKey
        )
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(
                    transport: Self.successTransport(
                        box: box,
                        host: host,
                        hostKey: hostKey
                    )
                ),
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                }
            )

            let negotiated = await coordinator.connection(for: host)
            let live = try #require(negotiated)
            #expect(counter.count == 1)

            await coordinator.invalidate(host: host)

            #expect(await live.state == .closed)
            let again = await coordinator.connection(for: host)
            #expect(again !== live, "invalidate must evict so the next call negotiates fresh")
            #expect(counter.count == 2)
            await again?.close()
        }
    }

    // MARK: - invalidateAll() — W3 review wave B1 (RootView's `.background`-only teardown)

    @Test(.timeLimit(.minutes(2)))
    func invalidateAllEvictsEveryLiveConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let hostKeyA = Curve25519.Signing.PrivateKey()
        let hostKeyB = Curve25519.Signing.PrivateKey()
        let hostA = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKeyA,
            baseURL: URL(string: "https://host-a.local:9998")!
        )
        let hostB = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKeyB,
            baseURL: URL(string: "https://host-b.local:9999")!
        )
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let transportA = Self.successTransport(
                box: box,
                host: hostA,
                hostKey: hostKeyA
            )
            let transportB = Self.successTransport(
                box: box,
                host: hostB,
                hostKey: hostKeyB
            )
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(transport: { request, body in
                    if request.url?.host == hostA.baseURL.host {
                        return try await transportA(request, body)
                    }
                    return try await transportB(request, body)
                }),
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                }
            )

            // Negotiated sequentially (not concurrently) — `box` holds only
            // the MOST RECENT connection, which `successTransport` reads to
            // route ICE candidates, so overlapping negotiations against one
            // shared box would race. Nothing about `invalidateAll` itself
            // requires concurrent negotiation to exercise "evicts EVERY live
            // host," only that more than one host is registered at once.
            let liveA = try #require(await coordinator.connection(for: hostA))
            let liveB = try #require(await coordinator.connection(for: hostB))
            #expect(counter.count == 2)

            await coordinator.invalidateAll()

            #expect(await liveA.state == .closed)
            #expect(await liveB.state == .closed)

            // Eviction proof: the next call for either host must negotiate
            // fresh rather than returning the (closed) cached connection.
            let againA = await coordinator.connection(for: hostA)
            #expect(againA !== liveA)
            #expect(counter.count == 3)
            await againA?.close()
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func invalidateAllEvictsInFlightAttemptWithoutRegisteringItsResult() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKey
        )
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let gate = Gate()
            let authenticatedHost = Self.successTransport(
                box: box,
                host: host,
                hostKey: hostKey
            )
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(transport: { request, body in
                    await gate.wait()
                    return try await authenticatedHost(request, body)
                }),
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                }
            )

            async let negotiated = coordinator.connection(for: host)

            // As in `invalidateDuringInFlightNegotiationEvictsOnCompletionRatherThanRegistering`,
            // wait until the negotiation is genuinely parked at the gate
            // before invoking `invalidateAll` — proves this isn't racing a
            // negotiation that already finished.
            do {
                try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) { await gate.enteredCount >= 1 }
            } catch {
                // Release the cancellation-unaware child before async-let scope exit.
                await gate.open()
                throw error
            }
            await coordinator.invalidateAll()
            await gate.open()

            let result = await negotiated
            #expect(result == nil, "a connection invalidated mid-negotiation via invalidateAll must never be handed back")
            #expect(counter.count == 1, "invalidateAll must not itself trigger a second negotiation")

            let firstConnection = try #require(box.get())
            #expect(await firstConnection.state == .closed, "the in-flight negotiation's result must be closed, not left dangling")

            let again = await coordinator.connection(for: host)
            #expect(counter.count == 2, "a fresh call after invalidateAll must negotiate again")
            #expect(again !== firstConnection)
            await again?.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func invalidateAllClearsCooldownAllowingImmediateRetry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let counter = CallCounter()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { request, _ in
                Self.httpResponse(for: request, statusCode: 503, body: "host is busy")
            }),
            connectionFactory: { key, fp in counter.increment(); return RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp) }
        )

        let first = await coordinator.connection(for: host)
        #expect(first == nil)
        #expect(counter.count == 1)

        // No live connection exists for this host (negotiation failed) —
        // invalidateAll must still clear its cooldown, matching
        // `invalidate(host:)`'s unconditional-clear behavior (see that
        // method's doc comment): a background→foreground cycle must not
        // leave a stale cooldown blocking the very next dial.
        await coordinator.invalidateAll()

        let second = await coordinator.connection(for: host)
        #expect(second == nil, "still a 503 — no clock advance, no successful negotiation swapped in")
        #expect(counter.count == 2, "invalidateAll must clear the cooldown so the very next call negotiates again")
    }

    // MARK: - isPaired(_:) — same source of truth as connection(for:)'s gate (Task-3 finding 3)

    @Test(.timeLimit(.minutes(1)))
    func isPairedFalseForHostWithNoRemoteDeviceID() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { _, _ in throw Self.unreachable })
        )
        let host = Host(label: "Unpaired", baseURL: URL(string: "https://host.local:9999")!, remoteDeviceID: nil)

        #expect(!coordinator.isPaired(host))
    }

    @Test(.timeLimit(.minutes(1)))
    func isPairedFalseForRemoteDeviceIDWithNoPinnedEntry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { _, _ in throw Self.unreachable })
        )
        // remoteDeviceID set, but never added to PinnedHostStore — the
        // same combination `hostWithRemoteDeviceIDButNoPinnedEntryReturnsNilWithoutNegotiating`
        // exercises against `connection(for:)`.
        let host = Host(
            label: "Never paired",
            baseURL: URL(string: "https://host.local:9999")!,
            remoteDeviceID: .generate()
        )

        #expect(!coordinator.isPaired(host))
    }

    @Test(.timeLimit(.minutes(1)))
    func isPairedTrueForHostWithMatchingPinnedEntry() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { _, _ in throw Self.unreachable })
        )

        #expect(coordinator.isPaired(host))
    }

    // MARK: - invalidate(host:) mid-negotiation (Task 4: scenePhase-flapping interleaving)

    /// Reproduces background→foreground→background flapping fast enough
    /// that `invalidate(host:)` lands WHILE a negotiation for the same
    /// host is still in flight: the negotiation is parked at `gate` (its
    /// `signaling.authenticatedExchange` call), `invalidate` fires before
    /// the gate is
    /// released, and the chosen "let it finish, then evict" behavior
    /// means the negotiation's own result — even though it's a
    /// successful one — must never be registered as a live connection.
    @Test("@spec REMOTE-2.26: When a mobile dial is invalidated before it becomes usable, the application shall discard its connection without saving refreshed connection metadata.", .timeLimit(.minutes(2)))
    func invalidateDuringInFlightNegotiationEvictsOnCompletionRatherThanRegistering() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let hostKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(
            directory: dir,
            serverKey: hostKey
        )
        let store = PinnedHostStore(directory: dir)
        let deviceID = try #require(host.remoteDeviceID)
        let stored = try store.get(id: deviceID)
        let before = try #require(stored)
        let counter = CallCounter()
        try await ConnectionBox.withFixture { box in
            let gate = Gate()
            let authenticatedHost = Self.successTransport(
                box: box,
                host: host,
                hostKey: hostKey
            )
            let coordinator = Self.makeCoordinator(
                directory: dir,
                signaling: SignalingClient(transport: { request, body in
                    await gate.wait()
                    return try await authenticatedHost(request, body)
                }),
                connectionFactory: { key, fp in
                    counter.increment()
                    let connection = RemoteHostConnection(clientKey: key, expectedHostFingerprint: fp)
                    box.set(connection)
                    return connection
                }
            )

            async let negotiated = coordinator.connection(for: host)

            // Wait until the negotiation has actually reached (and parked
            // at) the gate before invalidating — proves `invalidate` lands
            // WHILE the negotiation is genuinely in flight, not after it
            // already completed.
            do {
                try await gate.waitUntilEntered()
            } catch {
                // Release the cancellation-unaware child before async-let scope exit.
                await gate.open()
                throw error
            }
            await coordinator.invalidate(host: host)
            await gate.open()

            let result = await negotiated
            let persisted = try store.get(id: before.id)
            #expect(persisted == before)
            #expect(result == nil, "a connection invalidated mid-negotiation must never be handed back to the caller")
            #expect(counter.count == 1, "exactly one negotiation attempt — invalidate must not have started a second one")

            // No zombie registration: the (successfully negotiated, then
            // evicted) connection must be closed and absent from the
            // registry.
            let firstConnection = try #require(box.get(), "the negotiation reached the connectionFactory before invalidate fired")
            #expect(await firstConnection.state == .closed)

            // The NEXT call must negotiate fresh (not silently return the
            // evicted connection, and not be permanently poisoned by the
            // mid-flight invalidation) — proving `invalidatedAttempts` only
            // ever marks the ONE attempt it was recorded against, not every
            // future attempt for the same host.
            let again = await coordinator.connection(for: host)
            #expect(counter.count == 2, "a fresh call after invalidate-mid-flight must negotiate again, not reuse the evicted connection")
            let secondConnection = try #require(again, "a fresh negotiation with no further invalidation should succeed normally")
            #expect(secondConnection !== firstConnection)
            await secondConnection.close()
        }
    }

    // MARK: - Stale eviction guard

    @Test(.timeLimit(.minutes(1)))
    func staleTerminalNotificationDoesNotEvictANewerConnection() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let coordinator = Self.makeCoordinator(
            directory: dir,
            signaling: SignalingClient(transport: { _, _ in throw Self.unreachable })
        )
        let staleKey = Curve25519.Signing.PrivateKey()
        let staleFingerprint = RemoteIdentityFingerprint(
            of: try RemoteIdentityPublicKey(rawRepresentation: staleKey.publicKey.rawRepresentation)
        )
        let stale = RemoteHostConnection(clientKey: staleKey, expectedHostFingerprint: staleFingerprint)
        let newer = RemoteHostConnection(clientKey: staleKey, expectedHostFingerprint: staleFingerprint)

        // Seed the registry with `newer` the same way a real negotiation
        // would (there's no public setter — `evict` reads/writes the
        // same private `liveConnections` dictionary the negotiation path
        // populates, so registering `newer` first via a private-storage
        // round-trip isn't available from a `@testable import` test
        // without a real negotiation). Directly exercise the guard
        // instead: evicting with `stale`'s identity while `newer` is
        // registered must be a no-op.
        coordinator.registerLiveConnectionForTesting(newer, hostID: host.id)
        coordinator.evict(hostID: host.id, connectionIdentity: ObjectIdentifier(stale))

        let result = await coordinator.connection(for: host)
        #expect(result === newer, "a stale connection's terminal notification must not evict a newer, live connection")
    }

    // MARK: - Helpers

    private nonisolated static let unreachable = NSError(domain: "RemoteConnectionCoordinatorTests", code: -1)

    /// WebRTC-only `TestAnswerer` has no SSH server, so this suite defaults
    /// `preferTailcat` to `{ false }` to avoid 30s `.tailcatEndpoint`
    /// subsystem timeouts and keep tests isolated from `UserDefaults.standard`.
    private static func makeCoordinator(
        directory: URL,
        signaling: SignalingClient = SignalingClient(),
        connectionFactory: ((Curve25519.Signing.PrivateKey, RemoteIdentityFingerprint) -> RemoteHostConnection)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        connectionsAllowedInitially: Bool = true,
        preferTailcat: @escaping @Sendable () -> Bool = { false }
    ) -> RemoteConnectionCoordinator {
        RemoteConnectionCoordinator(
            directory: directory,
            signaling: signaling,
            connectionFactory: connectionFactory,
            now: now,
            connectionsAllowedInitially: connectionsAllowedInitially,
            preferTailcat: preferTailcat
        )
    }

    private nonisolated static func httpResponse(for request: URLRequest, statusCode: Int, body: String) -> (Data, HTTPURLResponse) {
        let data = Data("{\"error\":\"\(body)\"}".utf8)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (data, response)
    }

    /// A `SignalingClient.Transport` that speaks the signed v2 challenge /
    /// offer / answer protocol and answers every offer with a real in-process
    /// `TestAnswerer`. ICE candidates are routed both ways via `box`'s
    /// captured connection. `TestAnswerer` is retained for the connection's
    /// lifetime via the closure's own capture.
    private nonisolated static func successTransport(
        box: ConnectionBox,
        host: Host,
        hostKey: Curve25519.Signing.PrivateKey,
        afterAnswererReady: (@Sendable (TestAnswerer) -> Void)? = nil
    ) -> SignalingClient.Transport {
        let route = RemoteConnectionRoute(kind: .lan, baseURL: host.baseURL)
        return { request, body in
            guard let hostDeviceID = host.remoteDeviceID else {
                throw Self.unreachable
            }
            if request.url?.path.hasSuffix(
                RemoteAccessProtocol.challengePath
            ) == true {
                let probe = try JSONDecoder.iso8601().decode(
                    SignalingChallengeRequest.self,
                    from: body
                )
                let challenge = try SignalingChallengeResponse(
                    hostDeviceID: hostDeviceID,
                    clientDeviceID: probe.clientDeviceID,
                    clientNonce: probe.clientNonce,
                    hostNonce: Data(SHA256.hash(data: probe.clientNonce)),
                    expiresAt: Date(
                        timeIntervalSince1970:
                            floor(Date().timeIntervalSince1970) + 60
                    ),
                    routes: [route],
                    signingKey: hostKey
                )
                let data = try JSONEncoder.iso8601().encode(challenge)
                return Self.httpResponseSuccess(for: request, data: data)
            }

            guard request.url?.path.hasSuffix(
                RemoteAccessProtocol.offerPath
            ) == true else {
                throw Self.unreachable
            }
            let offer = try JSONDecoder.iso8601().decode(
                AuthenticatedSignalingOffer.self,
                from: body
            )
            let answerer = TestAnswerer()
            box.retain(answerer)
            let rtcOffer = RTCSessionDescription(type: .offer, sdp: offer.sdp)
            let rtcAnswer = try await answerer.accept(offer: rtcOffer)
            if let connection = box.get() {
                await connection.bindIceCandidates(to: answerer)
                await answerer.bindIceCandidates(to: connection)
            }
            afterAnswererReady?(answerer)
            let answer = try AuthenticatedSignalingAnswer(
                offer: offer,
                sdp: rtcAnswer.sdp,
                routes: [route],
                signingKey: hostKey
            )
            let data = try JSONEncoder.iso8601().encode(answer)
            return Self.httpResponseSuccess(for: request, data: data)
        }
    }

    private nonisolated static func httpResponseSuccess(for request: URLRequest, data: Data) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }

}

// MARK: - Shared test helpers (also used by `RemoteConnectionReconnectTests`)
//
// Namespaced under an enum (rather than bare top-level declarations) at
// `internal` access — this file's/target's default — because
// `RemoteHostConnectionLoopbackTests.swift` separately declares its OWN
// file-`private` `pollUntil`/`PollTimeout` with the identical signature;
// bare top-level `internal` declarations of the same name collide with
// that file's `private` ones at the WHOLE-MODULE redeclaration check
// (access control doesn't partition top-level name lookup the way it
// does for type members). Namespacing sidesteps that without touching
// `RemoteHostConnectionLoopbackTests.swift`, which is out of this dedupe's
// scope.
//
// `makeTempDirectory`/`makePairedHost`/`pollUntil`/`PollTimeout` were
// byte-identical copies duplicated across `RemoteConnectionCoordinatorTests.swift`
// and `RemoteConnectionReconnectTests.swift` — consolidated here so both
// files reference one definition. `ConnectionBox`/`httpResponseSuccess`
// etc. are NOT consolidated: they're `RemoteConnectionReconnectTests`' own
// SSH-flavored variants of ideas that also appear here in a WebRTC-only
// flavor, not true duplicates. That file's SSH-speaking answerer is the
// shared `LoopbackPeer` from GrafttyRemoteTestSupport.
enum RemoteConnectionTestSupport {
    static func makeTempDirectory() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Pairs a host with a pinned host record in `directory`'s
    /// `PinnedHostStore`, mirroring what a real pairing flow
    /// (`PairDeviceFlowView.buildModel`) would have persisted. `serverKey`
    /// defaults to a freshly generated key (the common case — most
    /// callers don't need to know it up front); reconnect tests that must
    /// seed a host-side SSH server with the SAME key the pinned record
    /// trusts pass it explicitly.
    static func makePairedHost(
        directory: URL,
        serverKey: Curve25519.Signing.PrivateKey? = nil,
        baseURL: URL = URL(string: "https://host.local:9999")!
    ) throws -> Host {
        let hostKey = serverKey ?? Curve25519.Signing.PrivateKey()
        let hostPublicKey = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let remoteDeviceID = RemoteDeviceID.generate()
        let pinnedStore = PinnedHostStore(directory: directory)
        try pinnedStore.add(PinnedHost(
            id: remoteDeviceID,
            kind: .mac,
            publicKey: hostPublicKey,
            displayName: "Test host",
            pinnedAt: Date(),
            pairingURL: baseURL
        ))
        return Host(
            label: "Test host",
            baseURL: baseURL,
            remoteDeviceID: remoteDeviceID
        )
    }

    /// Poll until `condition()` returns true or the deadline expires.
    /// Used instead of arbitrary `Task.sleep` so a test exits promptly on
    /// success but still fails clearly when the condition genuinely
    /// doesn't hold.
    /// `stage` is evaluated only when the poll times out, so
    /// interpolating live counters into it yields an at-timeout snapshot.
    /// Label every poll in multi-stage tests — an unlabeled timeout is
    /// attributed to the @Test declaration line and is undiagnosable
    /// from CI logs (the IPAD-5.2 flake hid two distinct root causes
    /// behind one generic timeout).
    static func pollUntil(
        timeout: Duration,
        interval: Duration = .milliseconds(50),
        stage: @autoclosure () -> String = "",
        condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: interval)
        }
        throw PollTimeout(timeout: timeout, stage: stage())
    }

    struct PollTimeout: Error, CustomStringConvertible {
        let timeout: Duration
        var stage: String = ""
        var description: String {
            stage.isEmpty
                ? "pollUntil timed out after \(timeout)"
                : "pollUntil timed out after \(timeout) at stage: \(stage)"
        }
    }
}

/// Thread-safe call counter for asserting how many times a stubbed
/// `connectionFactory` was invoked.
final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    func increment() { lock.lock(); _count += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
}

private final class URLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []

    func append(_ url: URL?) {
        guard let url else { return }
        lock.lock()
        recorded.append(url)
        lock.unlock()
    }

    var values: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

/// Controllable clock for the failure-cooldown tests: `now()` — matching
/// `RemoteConnectionCoordinator.init`'s `now` seam's signature exactly so
/// it can be passed as `clock.now` — returns a fixed instant that only
/// moves when the test calls `advance(by:)`, so "cooldown expired"
/// behavior doesn't need a real 30s wait.
private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date = Date()) {
        self.current = date
    }

    func now() -> Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock()
    }
}

/// Owns both sides of each real loopback connection until awaited cleanup.
/// The latest client also routes ICE candidates during sequential negotiations.
private final class ConnectionBox: @unchecked Sendable {
    @MainActor
    static func withFixture(_ body: @MainActor (ConnectionBox) async throws -> Void) async rethrows {
        let box = ConnectionBox()
        do {
            try await body(box)
        } catch {
            await box.close()
            throw error
        }
        await box.close()
    }

    private let lock = NSLock()
    private var clients: [RemoteHostConnection] = []
    private var answerers: [TestAnswerer] = []
    private var tasks: [Task<Void, Never>] = []

    func set(_ connection: RemoteHostConnection) {
        lock.withLock { clients.append(connection) }
    }

    func get() -> RemoteHostConnection? {
        lock.withLock { clients.last }
    }

    func retain(_ answerer: TestAnswerer) {
        lock.withLock { answerers.append(answerer) }
    }

    func retain(_ task: Task<Void, Never>) {
        lock.withLock { tasks.append(task) }
    }

    private func close() async {
        let owned = lock.withLock {
            let owned = (clients: clients, answerers: answerers, tasks: tasks)
            clients.removeAll()
            answerers.removeAll()
            tasks.removeAll()
            return owned
        }
        for task in owned.tasks { task.cancel() }
        for task in owned.tasks { await task.value }
        for client in owned.clients {
            await client.setOnStateChange(nil)
            await client.close()
        }
        for answerer in owned.answerers { await answerer.close() }
    }
}

/// Continuation-based gate: `wait()` parks until `open()` is called (or
/// returns immediately if already open). Used to hold a negotiation
/// in-flight long enough for a concurrent caller to observe it and dedup,
/// rather than racing on wall-clock timing.
private struct TeardownGatedDriver: PanesStateChannelDriver {
    let gate: Gate
    func open() async throws {}
    func close() {}
    func shutdown() async { await gate.wait() }
}

private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var enteredCount = 0

    func wait() async {
        enteredCount += 1
        if opened { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func waitUntilEntered() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while enteredCount == 0 {
            guard clock.now < deadline else { throw URLError(.timedOut) }
            await Task.yield()
        }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

/// Test-only WebRTC answerer adapted from `TestAnswerer` in
/// `RemoteHostConnectionLoopbackTests.swift` (that suite's own doc
/// comment establishes copy-don't-extract as the precedent for this
/// helper). Speaks raw WebRTC only, no SSH — sufficient here because
/// `RemoteHostConnection.applyAnswer` only waits for the LOCAL
/// DataChannel to open and the local SSH handler to install, not for the
/// remote peer to complete a real SSH handshake.
private actor TestAnswerer: WebRTCIceCandidateReceiver {
    private let factory: RTCPeerConnectionFactory
    private var closed = false
    private var peerConnection: RTCPeerConnection?
    private var dataChannel: RTCDataChannel?
    private nonisolated let delegate = AnswererDelegate()
    private nonisolated let dataChannelDelegate = AnswererDataChannelDelegate()
    private var pendingLocalCandidates: [RTCIceCandidate] = []
    private var iceCandidateTarget: RemoteHostConnection?
    private var gatheringContinuation: CheckedContinuation<Void, Never>?
    private var gatheringTimeoutTask: Task<Void, Never>?
    private static let gatheringTimeout: Duration = .seconds(5)

    init() {
        self.factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil)
        delegate.onIceCandidate = { [weak self] candidate in
            Task { await self?.routeLocalIceCandidate(candidate) }
        }
        delegate.onDataChannel = { [weak self] dc in
            guard let self else { return }
            dc.delegate = self.dataChannelDelegate
            Task { await self.captureDataChannel(dc) }
        }
    }

    private func captureDataChannel(_ dc: RTCDataChannel) {
        guard !closed else { dc.close(); return }
        self.dataChannel = dc
    }

    private func routeLocalIceCandidate(_ candidate: RTCIceCandidate) async {
        if let target = iceCandidateTarget {
            try? await target.addRemoteIceCandidate(candidate)
        } else {
            pendingLocalCandidates.append(candidate)
        }
    }

    func accept(offer: RTCSessionDescription) async throws -> RTCSessionDescription {
        let config = RemoteHostConnection.defaultConfig()
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: delegate) else {
            throw NSError(domain: "TestAnswerer", code: 1)
        }
        self.peerConnection = pc

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(offer) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        let answer = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RTCSessionDescription, Error>) in
            pc.answer(for: constraints) { sdp, error in
                if let error { continuation.resume(throwing: error); return }
                guard let sdp else { continuation.resume(throwing: NSError(domain: "TestAnswerer", code: 2)); return }
                continuation.resume(returning: sdp)
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(answer) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        await waitForIceGatheringComplete(pc)
        return pc.localDescription ?? answer
    }

    private func waitForIceGatheringComplete(_ pc: RTCPeerConnection) async {
        if pc.iceGatheringState == .complete { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.gatheringContinuation = continuation
            delegate.onIceGatheringComplete = { [weak self] in
                Task { await self?.handleIceGatheringComplete() }
            }
            if pc.iceGatheringState == .complete {
                handleIceGatheringComplete()
                return
            }
            self.gatheringTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: Self.gatheringTimeout)
                await self?.handleIceGatheringComplete()
            }
        }
    }

    private func handleIceGatheringComplete() {
        let pending = gatheringContinuation
        gatheringContinuation = nil
        delegate.onIceGatheringComplete = nil
        gatheringTimeoutTask?.cancel()
        gatheringTimeoutTask = nil
        pending?.resume()
    }

    func bindIceCandidates(to client: RemoteHostConnection) {
        self.iceCandidateTarget = client
        let drained = pendingLocalCandidates
        pendingLocalCandidates.removeAll()
        Task {
            for candidate in drained {
                try? await client.addRemoteIceCandidate(candidate)
            }
        }
    }

    func addRemoteIceCandidate(_ candidate: RTCIceCandidate) async throws {
        guard let pc = peerConnection else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.add(candidate) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        if let pending = gatheringContinuation {
            gatheringContinuation = nil
            delegate.onIceGatheringComplete = nil
            gatheringTimeoutTask?.cancel()
            gatheringTimeoutTask = nil
            pending.resume()
        }
        dataChannel?.close()
        peerConnection?.close()
        dataChannel = nil
        peerConnection = nil
        iceCandidateTarget = nil
        pendingLocalCandidates.removeAll()
    }
}

private final class AnswererDelegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    nonisolated(unsafe) var onIceCandidate: (@Sendable (RTCIceCandidate) -> Void)?
    nonisolated(unsafe) var onDataChannel: (@Sendable (RTCDataChannel) -> Void)?
    nonisolated(unsafe) var onIceGatheringComplete: (@Sendable () -> Void)?
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete {
            onIceGatheringComplete?()
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        onIceCandidate?(candidate)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        onDataChannel?(dataChannel)
    }
}

private final class AnswererDataChannelDelegate: NSObject, RTCDataChannelDelegate, @unchecked Sendable {
    nonisolated(unsafe) var onMessage: (@Sendable (Data) -> Void)?
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        onMessage?(buffer.data)
    }
}
#endif
