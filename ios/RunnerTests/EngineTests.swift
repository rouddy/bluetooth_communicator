import XCTest

@testable import Runner

/// The engine's flows, ported from Android's EngineTest.
final class EngineTests: XCTestCase {
  private var scheduler: FakeScheduler!
  private var network: Network!
  // A has the lower peerId, so it's "low" in the link tie-break.
  private var a: Phone!
  private var b: Phone!

  override func setUp() {
    scheduler = FakeScheduler()
    network = Network(scheduler: scheduler)
    a = network.phone("A", "AA:AA", PeerId(Data(repeating: 0x11, count: 16)))
    b = network.phone("B", "BB:BB", PeerId(Data(repeating: 0x77, count: 16)))
  }

  private func settle(_ ms: Int64 = 2_000) {
    scheduler.advance(ms)
  }

  /// A pairs with B from A's connect button, then both are connected.
  @discardableResult
  private func pair(settleMs: Int64 = 2_000) -> Network.Connection {
    let connection = network.connect(a, b, userInitiated: true)
    settle(settleMs)
    XCTAssertTrue(a.engine.isConnected(deviceId: b.address), "A connected")
    XCTAssertTrue(b.engine.isConnected(deviceId: a.address), "B connected")
    return connection
  }

  func testAppPairingShowsTheSameCodeOnBothPhonesAndStoresTheSameKey() {
    pair()

    guard case .pairingRequest(_, let peerIdA, let nameA, let codeA, let repairA) = a.pairingRequests.first,
      case .pairingRequest(_, _, let nameB, let codeB, _) = b.pairingRequests.first
    else { return XCTFail("no pairing requests") }
    XCTAssertEqual(codeA, codeB)
    XCTAssertEqual(codeA.count, 6)
    XCTAssertEqual(nameA, "B")
    XCTAssertEqual(nameB, "A")
    XCTAssertFalse(repairA)
    XCTAssertEqual(peerIdA, b.peerId)
    XCTAssertEqual(a.store.keys[b.peerId], b.store.keys[a.peerId])
    XCTAssertEqual(a.pairingResults, ["paired"])
    XCTAssertTrue(a.events.contains(.connected(deviceId: b.address, peerId: b.peerId, name: "B")))
    XCTAssertEqual(a.store.peers(), [StoredPeer(peerId: b.peerId, name: "B", deviceId: b.address, platform: Platform.ios, state: .paired)])
  }

  func testAReconnectAuthenticatesWithTheKeyAndAsksNobody() {
    pair().drop()
    a.events = []
    b.events = []

    network.connect(b, a)
    settle()

    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertTrue(b.engine.isConnected(deviceId: a.address))
    XCTAssertTrue(a.pairingRequests.isEmpty)
    XCTAssertTrue(b.pairingRequests.isEmpty)
  }

  func testAnAppRemovedWhileDisconnectedRejectsQueuedRequestsUsingFreshCaps() {
    pair().drop()
    b.caps = Capabilities(builtins: [], apps: [])
    let results = a.send(to: b, Data("queued for deleted app".utf8))
    network.connect(a, b)
    settle()
    XCTAssertEqual(results.value, [DeliveryStatus.noReceiver])
    XCTAssertTrue(b.delivered.isEmpty)
    XCTAssertTrue(a.engine.peerSummaries().first!.caps!.apps.isEmpty)
  }

  func testAnAppInstalledWhileDisconnectedReceivesQueuedRequestsAfterFreshCaps() {
    b.caps = Capabilities(builtins: [], apps: [])
    pair().drop()
    b.caps = Capabilities(builtins: [], apps: [testApp])
    let results = a.send(to: b, Data("queued for new app".utf8))
    network.connect(a, b)
    settle()
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
    XCTAssertEqual(b.delivered.count, 1)
  }

  func testRemovingBsAppLeavesAToCMessagingAvailable() {
    pair()
    let c = network.phone("C", "CC:CC", PeerId(Data(repeating: 0x55, count: 16)))
    network.connect(a, c, userInitiated: true)
    settle()
    b.caps = Capabilities(builtins: [], apps: [])
    b.engine.capsChanged()
    settle()
    let peers = a.engine.peerSummaries()
    XCTAssertTrue(peers.first { $0.peer.peerId == b.peerId }!.caps!.apps.isEmpty)
    XCTAssertEqual(peers.first { $0.peer.peerId == c.peerId }!.caps!.apps, [testApp])
    let results = a.send(to: c, Data("still connected".utf8))
    settle()
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
  }

  func testConnectingOnItsOwnToAPhoneWithoutAKeyIsRejectedWithoutAPrompt() {
    let connection = network.connect(a, b)
    settle()

    XCTAssertFalse(connection.open)
    XCTAssertTrue(a.events.contains(.peerRejected(deviceId: b.address, reason: RejectReason.unknownPeer, byPeer: false)))
    XCTAssertTrue(b.events.contains(.peerRejected(deviceId: a.address, reason: RejectReason.unknownPeer, byPeer: true)))
    XCTAssertTrue(a.pairingRequests.isEmpty)
    XCTAssertTrue(b.pairingRequests.isEmpty)
  }

  func testAPeerThatDeletedUsIsMarkedForRepairingWhichTheConnectButtonThenDoes() {
    pair().drop()
    b.store.remove(a.peerId)

    network.connect(a, b)
    settle()

    XCTAssertEqual(a.store.peers().first?.state, .repairNeeded)
    XCTAssertNotNil(a.store.key(b.peerId))
    XCTAssertFalse(a.engine.shouldReconnect(deviceId: b.address))

    a.events = []
    network.connect(a, b, userInitiated: true)
    settle()

    guard case .pairingRequest(_, _, _, _, let repair) = a.pairingRequests.first else { return XCTFail("no request") }
    XCTAssertTrue(repair)
    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertEqual(a.store.peers().first?.state, .paired)
    XCTAssertEqual(a.store.keys[b.peerId], b.store.keys[a.peerId])
  }

  func testEitherUserCanDeclineThePairing() {
    b.approve = false
    let connection = network.connect(a, b, userInitiated: true)
    settle()

    XCTAssertFalse(connection.open)
    XCTAssertEqual(a.pairingResults, ["rejected"])
    XCTAssertEqual(b.pairingResults, ["rejected"])
    XCTAssertTrue(a.store.peers().isEmpty)
  }

  func testAnUnansweredPairingTimesOutAfter60Seconds() {
    b.approve = nil
    let connection = network.connect(a, b, userInitiated: true)
    settle(ProtocolEngine.handshakeTimeoutMs * 3)
    XCTAssertTrue(connection.open, "still waiting for B's user")

    settle(ProtocolEngine.approvalTimeoutMs)

    XCTAssertFalse(connection.open)
    XCTAssertEqual(a.pairingResults, ["timeout"])
    XCTAssertEqual(b.pairingResults, ["timeout"])
  }

  func testTheApprovalPromptIsListedUntilAnswered() {
    b.approve = nil
    network.connect(a, b, userInitiated: true)
    settle()

    XCTAssertEqual(b.engine.pendingApprovals().count, 1)
    XCTAssertTrue(b.engine.respondPairing(deviceId: a.address, accept: true))
    settle()
    XCTAssertTrue(b.engine.pendingApprovals().isEmpty)
    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
  }

  func testDataReachesThePeerAndIsAcknowledged() {
    pair()

    let results = a.send(to: b, Data("hello".utf8))
    settle()

    XCTAssertEqual(results.value, [DeliveryStatus.ok])
    XCTAssertEqual(b.delivered.map(\.payload), [Data("hello".utf8)])
  }

  func testAnAppMissingFromThePeersCapsFailsWithNoReceiver() {
    b.caps = Capabilities(builtins: [], apps: [])
    pair()

    let results = a.send(to: b, Data("x".utf8))
    settle()

    XCTAssertEqual(results.value, [DeliveryStatus.noReceiver])
    XCTAssertTrue(b.delivered.isEmpty)
  }

  func testLongMessagesSplitIntoFramesAndStayWithinAnAttributeValue() {
    for frameSize in [20, 514] {
      setUp()
      network.maxFrameSize = frameSize
      pair()
      let payload = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 * 31) })

      let results = a.send(to: b, payload)
      settle(20_000)

      XCTAssertEqual(results.value, [DeliveryStatus.ok], "frames of \(frameSize)")
      XCTAssertEqual(b.delivered.first?.payload, payload)
    }
  }

  func testAcksThatKeepComingDontHoldAMessageBack() {
    network.maxFrameSize = 512
    let connection = pair()
    b.deliverStatus = nil
    for i in 0..<ProtocolEngine.maxInFlight {
      _ = a.send(to: b, Data("m\(i)".utf8))
    }
    settle(100)
    XCTAssertEqual(b.heldDeliveries.count, ProtocolEngine.maxInFlight)
    let before = connection.frames.count

    // B acknowledges all of them at once and has a message of its own: in practice a
    // central receiving a file, whose writes crawl, so an ACK was always waiting.
    b.heldDeliveries.forEach { $0(DeliveryStatus.ok) }
    let results = b.send(to: a, Data(count: 200))
    settle()

    let sizes = connection.frames.dropFirst(before).filter { $0.0 === b }.map { $0.1.count }
    XCTAssertEqual(sizes.firstIndex { $0 > 200 }, 1)
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
  }

  func testABulkMessageLetsOtherMessagesGoFirst() {
    pair()

    var results: [Int] = []
    a.engine.send(
      peerId: b.peerId, path: "\(testApp.packageName)/bulk", payload: Data(count: 2_000), replyTo: 0, ttlMs: 0, app: testApp,
      bulk: true
    ) { results.append($0) }
    _ = a.send(to: b, Data("quick".utf8))
    settle()

    XCTAssertEqual(b.delivered.map(\.path), ["\(testApp.packageName)/chat", "\(testApp.packageName)/bulk"])
    XCTAssertEqual(results, [DeliveryStatus.ok])
  }

  func testAReplyReachesThePeerEvenIfItsCapsDontListThePath() {
    // A asks for B's clipboard but doesn't offer its own.
    a.caps = Capabilities(builtins: [], apps: [testApp])
    b.caps = Capabilities(builtins: [ClipboardMessage.path], apps: [testApp])
    pair()

    var request: [Int] = []
    a.engine.send(peerId: b.peerId, path: ClipboardMessage.path, payload: ClipboardMessage.request(), replyTo: 0, ttlMs: 0, app: nil) {
      request.append($0)
    }
    settle()
    guard let asked = b.delivered.first else { return XCTFail("no request") }
    var reply: [Int] = []
    b.engine.send(
      peerId: a.peerId, path: ClipboardMessage.path, payload: ClipboardMessage.replyWithText("hi"), replyTo: asked.msgId,
      ttlMs: 0, app: nil
    ) { reply.append($0) }
    settle()

    XCTAssertEqual(request, [DeliveryStatus.ok])
    XCTAssertEqual(reply, [DeliveryStatus.ok])
    XCTAssertEqual(a.delivered.first.flatMap { ClipboardMessage.decodeReply($0.payload) }?.text, "hi")
    XCTAssertEqual(a.delivered.first?.replyTo, asked.msgId)
  }

  func testAMsgIdTakenBeforeSendingIsTheOneSentAndAReplyToItCarriesIt() {
    pair()

    // Android's AIDL service takes the msgId first and returns it to the app before
    // the engine sends; the peer's reply must carry that id.
    let taken = a.store.nextMsgId()
    var request: [Int] = []
    let returned = a.engine.send(
      peerId: b.peerId, path: "\(testApp.packageName)/ask", payload: Data([1]), replyTo: 0, ttlMs: 0, app: testApp,
      msgId: taken
    ) { request.append($0) }
    settle()
    guard let asked = b.delivered.first else { return XCTFail("no request") }
    b.engine.send(
      peerId: a.peerId, path: "\(testApp.packageName)/ask", payload: Data([2]), replyTo: asked.msgId, ttlMs: 0,
      app: testApp
    ) { _ in }
    settle()

    XCTAssertEqual(returned, taken)
    XCTAssertEqual(asked.msgId, taken)
    XCTAssertEqual(request, [DeliveryStatus.ok])
    XCTAssertEqual(a.delivered.first?.replyTo, taken)
    // The engine didn't take another id for it.
    XCTAssertEqual(a.store.nextMsgId(), taken + 1)
  }

  func testAMessageSentWhileThePeerIsAwayWaitsWithinTheTtl() {
    pair().drop()

    let results = a.send(to: b, Data("later".utf8))
    settle(5_000)
    XCTAssertTrue(results.value.isEmpty)
    network.connect(a, b)
    settle()

    XCTAssertEqual(results.value, [DeliveryStatus.ok])
  }

  func testAMessageThatCouldntBeSentExpiresAsNotSent() {
    pair().drop()

    let results = a.send(to: b, Data("never".utf8), ttlMs: 5_000)
    settle(10_000)

    XCTAssertEqual(results.value, [DeliveryStatus.expiredNotSent])
  }

  func testAnUnacknowledgedMessageIsResentOnTheNextSessionAndDeliveredOnce() {
    let connection = pair()
    b.deliverStatus = nil

    let results = a.send(to: b, Data("once".utf8))
    settle(500)
    XCTAssertEqual(b.delivered.count, 1)
    connection.drop()
    network.connect(a, b)
    settle(500)
    b.heldDeliveries.first?(DeliveryStatus.ok)
    settle()

    XCTAssertEqual(results.value, [DeliveryStatus.ok])
    XCTAssertEqual(b.delivered.count, 1)
  }

  func testDeletingAPeerSendsUnpairAndBothForgetTheKey() {
    let connection = pair()
    var done = false

    a.engine.removePeer(b.peerId) { done = true }
    settle()

    XCTAssertTrue(done)
    XCTAssertFalse(connection.open)
    XCTAssertTrue(a.store.peers().isEmpty)
    XCTAssertNil(b.store.key(a.peerId))
    XCTAssertEqual(b.store.peers().first?.state, .unpairedByPeer)
    XCTAssertTrue(b.events.contains(.peerUnpaired(deviceId: a.address, peerId: a.peerId)))
  }

  func testAnAuthThatDoesntVerifyStopsReconnectsOnBothSides() {
    pair().drop()
    b.store.keys[a.peerId] = Data(count: 32)

    network.connect(a, b)
    settle()

    XCTAssertEqual(a.store.peers().first?.state, .badMac)
    XCTAssertEqual(b.store.peers().first?.state, .badMac)
    XCTAssertFalse(a.engine.isConnected(deviceId: b.address))
  }

  func testTwoLinksMadeAtTheSameTimeEndAsOneWhoseCentralIsTheLowerPeerId() {
    pair().drop()

    let fromA = network.connect(a, b)
    let fromB = network.connect(b, a)
    settle()

    XCTAssertTrue(fromA.open)
    XCTAssertFalse(fromB.open)
    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertTrue(b.engine.isConnected(deviceId: a.address))
    let results = b.send(to: a, Data("y".utf8))
    settle()
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
  }

  func testASecondLinkToAConnectedPeerIsTurnedAwayAndTheFirstKeepsWorking() {
    let first = pair()
    let second = network.connect(b, a)
    settle()

    XCTAssertTrue(first.open)
    XCTAssertFalse(second.open)
    let results = b.send(to: a, Data("y".utf8))
    settle()
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
  }

  func testAHandshakeRestartedOnTheSameConnectionIgnoresTheAnswerToTheOldOne() {
    pair().drop()
    a.events = []
    b.events = []
    // The peer re-registered its GATT server right after we connected, so we subscribe
    // again and send a second HELLO after the first arrived but before its answer did.
    network.maxFrameSize = 512
    let connection = network.connect(a, b)
    scheduler.advance(1)
    a.engine.linkUp(linkId: connection.centralLink, role: .central, deviceId: b.address, maxFrameSize: 512, userInitiated: false)
    settle()

    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertTrue(b.engine.isConnected(deviceId: a.address))
    XCTAssertEqual(a.store.peers().first?.state, .paired)
    XCTAssertEqual(b.store.peers().first?.state, .paired)
  }

  func testAPairingRestartedOnTheSameConnectionAsksEachUserOnce() {
    network.maxFrameSize = 512
    let connection = network.connect(a, b, userInitiated: true)
    scheduler.advance(1)
    a.engine.linkUp(linkId: connection.centralLink, role: .central, deviceId: b.address, maxFrameSize: 512, userInitiated: true)
    settle()

    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertEqual(a.pairingRequests.count, 1)
    XCTAssertEqual(b.pairingRequests.count, 1)
  }

  func testANewLinkAtTheDefaultMtuHoldsBulkRecordsUntilItsFramesGrow() {
    pair().drop()
    var framesFromA = 0
    network.lose = { [unowned self] from, _ in
      if from === self.a { framesFromA += 1 }
      return false
    }
    let connection = network.connect(a, b)
    settle(500)
    let sentBefore = framesFromA
    var results: [Int] = []
    _ = a.engine.send(
      peerId: b.peerId, path: "\(testApp.packageName)/chat", payload: Data(count: 2_000), replyTo: 0, ttlMs: 0, app: testApp,
      bulk: true
    ) { results.append($0) }
    settle(1_000)
    XCTAssertTrue(b.delivered.isEmpty)

    // The MTU exchange finishes: the record goes out in large frames.
    a.engine.setMaxFrameSize(linkId: connection.centralLink, maxFrameSize: 512)
    settle(500)

    XCTAssertEqual(results, [DeliveryStatus.ok])
    XCTAssertEqual(b.delivered.count, 1)
    XCTAssertLessThan(framesFromA - sentBefore, 10)
  }

  func testALinkThatKeepsTheDefaultMtuSendsBulkRecordsAfterTheHold() {
    pair().drop()
    network.connect(a, b)
    settle(500)
    var results: [Int] = []
    _ = a.engine.send(
      peerId: b.peerId, path: "\(testApp.packageName)/chat", payload: Data(count: 200), replyTo: 0, ttlMs: 0, app: testApp,
      bulk: true
    ) { results.append($0) }
    settle(ProtocolEngine.bulkHoldMs - 1_000)
    XCTAssertTrue(results.isEmpty)

    settle(2_000)

    XCTAssertEqual(results, [DeliveryStatus.ok])
  }

  func testALinkWhosePeerStoppedAnsweringIsDroppedAfterAnIdleProbe() {
    let connection = pair()
    // B's app died; Bluetooth stays connected, so neither link goes down.
    connection.delivers = false

    settle(ProtocolEngine.idleProbeMs + ProtocolEngine.idleProbeTimeoutMs + 1_000)

    XCTAssertFalse(connection.open)
    XCTAssertFalse(a.engine.isConnected(deviceId: b.address))
    XCTAssertFalse(b.engine.isConnected(deviceId: a.address))
    XCTAssertTrue(a.engine.shouldReconnect(deviceId: b.address))
    XCTAssertTrue(b.engine.shouldReconnect(deviceId: a.address))
  }

  func testAnIdleLinkThatAnswersItsProbesStaysUp() {
    let connection = pair()

    settle(3 * ProtocolEngine.idleProbeMs)

    XCTAssertTrue(connection.open)
    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    let results = a.send(to: b, Data("still here".utf8))
    settle()
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
  }

  func testAProbeTakesOtherTrafficFromThePeerAsAnAnswer() {
    network.maxFrameSize = 512
    let old = pair()
    // B's ACK to the ping is lost (in practice: stuck behind data it queued), but B
    // keeps sending on the link.
    old.dropFrom = b
    old.dropCount = 1
    let fresh = network.connect(b, a)
    scheduler.advance(20)
    let results = b.send(to: a, Data("chunk".utf8))

    settle(ProtocolEngine.probeTimeoutMs + 1_000)

    XCTAssertTrue(old.open)
    XCTAssertFalse(fresh.open)
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
  }

  func testAHelloDeliveredTwiceIsAnsweredOnce() {
    network.maxFrameSize = 512
    pair().drop()
    a.events = []
    b.events = []

    // A's HELLO_c reaches B twice.
    let connection = network.connect(a, b) {
      $0.repeatFrom = self.a
      $0.repeatCount = 1
    }
    settle()

    XCTAssertTrue(connection.open)
    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertTrue(b.engine.isConnected(deviceId: a.address))
    XCTAssertEqual(a.store.peers().first?.state, .paired)
    XCTAssertEqual(b.store.peers().first?.state, .paired)
  }

  func testARestoredPeripheralAsksTheCentralToStartOver() {
    let old = pair()
    let restarted = network.phone("B", b.address, b.peerId)
    b.store.peers().forEach { restarted.store.update($0) }
    restarted.store.keys = b.store.keys
    // B's app restarted and iOS restored A's subscription; A still holds its session.
    let restored = network.restore(old, as: restarted)
    let lost = a.send(to: restarted, Data("while B restarted".utf8))
    settle()
    XCTAssertFalse(restarted.engine.isConnected(deviceId: a.address))
    XCTAssertEqual(restarted.delivered.count, 0)

    restarted.engine.requestHandshake(linkId: restored.peripheralLink)
    settle()

    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertTrue(restarted.engine.isConnected(deviceId: a.address))
    XCTAssertEqual(lost.value, [DeliveryStatus.ok])
    let results = restarted.send(to: a, Data("back".utf8))
    settle()
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
  }

  func testAPeripheralOnlyAsksForAHandshakeWithoutASession() {
    let connection = pair()
    b.events = []

    b.engine.requestHandshake(linkId: connection.peripheralLink)
    settle()

    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertTrue(b.engine.isConnected(deviceId: a.address))
    XCTAssertTrue(b.events.isEmpty)
  }

  func testAPeerWhoseAppRestartedUnderALiveConnectionReplacesItsDeadSession() {
    let old = pair()
    old.delivers = false
    let restarted = network.phone("B", b.address, b.peerId)
    b.store.peers().forEach { restarted.store.update($0) }
    restarted.store.keys = b.store.keys

    let fresh = network.connect(restarted, a)
    settle(ProtocolEngine.probeTimeoutMs + 2_000)

    XCTAssertTrue(fresh.open)
    XCTAssertTrue(a.engine.isConnected(deviceId: b.address))
    XCTAssertTrue(restarted.engine.isConnected(deviceId: a.address))
    let results = a.send(to: restarted, Data("hi".utf8))
    settle()
    XCTAssertEqual(results.value, [DeliveryStatus.ok])
  }
}
