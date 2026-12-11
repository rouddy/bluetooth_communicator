import XCTest

@testable import Runner

final class ClipboardShareTests: XCTestCase {
  private final class Host: ClipboardShareHost {
    var clipboardSharingEnabled = true
    var clipboardAppIsActive = false
    var connected = false
    var notifications: [(id: String, done: () -> Void)] = []
    var cancelled: [String] = []
    var writes: [String] = []
    var sent: [(msgId: UInt32, text: String, done: (Int) -> Void)] = []
    var results: [String] = []

    func notifyClipboardReceived(peerId: PeerId, identifier: String, done: @escaping () -> Void) {
      notifications.append((identifier, done))
    }

    func cancelClipboardNotification(_ identifier: String) {
      cancelled.append(identifier)
    }

    func writeClipboard(_ text: String) {
      writes.append(text)
    }

    func clipboardIsConnected(_ peerId: PeerId) -> Bool { connected }

    func transmitClipboard(peerId: PeerId, msgId: UInt32, text: String, ttlMs: Int64, done: @escaping (Int) -> Void) {
      sent.append((msgId, text, done))
    }

    func emitClipboard(peerId: PeerId, result: String, status: Int?) {
      results.append(result)
    }
  }

  private let peer = PeerId(Data(repeating: 1, count: PeerId.size))

  private func directory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private func receive(_ share: ClipboardShare, _ text: String = "복사한 내용", id: UInt32 = 1) -> Int? {
    let data = DataEnvelope(msgId: id, flags: Envelope.flagAckReq, path: ClipboardMessage.path, replyTo: 0,
                            payload: ClipboardMessage.push(text))
    var status: Int?
    share.receive(peerId: peer, data: data) { status = $0 }
    return status
  }

  func testActiveReceiverCopiesImmediatelyAndDoesNotNotify() {
    let host = Host()
    host.clipboardAppIsActive = true
    let share = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: directory())
    XCTAssertEqual(receive(share), DeliveryStatus.ok)
    XCTAssertEqual(host.writes, ["복사한 내용"])
    XCTAssertTrue(host.notifications.isEmpty)
  }

  func testInactiveReceiverRestoresAndCopiesLatestTextOnlyOnce() {
    let host = Host()
    let url = directory()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: url)
    XCTAssertEqual(receive(share), DeliveryStatus.deferred)
    XCTAssertEqual(receive(share, "새 텍스트", id: 2), DeliveryStatus.deferred)
    XCTAssertTrue(host.writes.isEmpty)
    XCTAssertEqual(host.cancelled, [host.notifications[0].id])

    let restored = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: url)
    host.clipboardAppIsActive = true
    restored.appDidBecomeActive()
    restored.appDidBecomeActive()
    host.notifications[1].done()
    XCTAssertEqual(host.writes, ["새 텍스트"])
    XCTAssertTrue(host.cancelled.contains(host.notifications[1].id))
  }

  func testDisablingReceivingDiscardsThePendingClipboard() {
    let host = Host()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: directory())
    XCTAssertEqual(receive(share), DeliveryStatus.deferred)
    host.clipboardSharingEnabled = false
    share.sharingChanged()
    XCTAssertEqual(receive(share, id: 2), DeliveryStatus.denied)
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    XCTAssertTrue(host.writes.isEmpty)
  }

  func testOfflineSendSurvivesRestartUsesLatestTextAndClearsOnAck() {
    let host = Host()
    let url = directory()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: url)
    share.enqueue(peerId: peer, msgId: 1, text: "old")
    share.enqueue(peerId: peer, msgId: 2, text: "new")
    XCTAssertTrue(host.sent.isEmpty)
    XCTAssertEqual(host.results, ["queued", "queued"])

    let restored = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: url)
    host.connected = true
    restored.replay(peer)
    restored.replay(peer)
    XCTAssertEqual(host.sent.map { $0.msgId }, [2])
    XCTAssertEqual(host.sent.map { $0.text }, ["new"])
    host.sent[0].done(DeliveryStatus.deferred)

    restored.replay(peer)
    XCTAssertEqual(host.sent.count, 1)
    XCTAssertEqual(host.results.last, "finished")
  }

  func testAnAttemptThatNeverWentOutWaitsForTheNextConnection() {
    let host = Host()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: directory())
    host.connected = true
    share.enqueue(peerId: peer, msgId: 3, text: "retry")
    host.connected = false
    host.sent[0].done(DeliveryStatus.expiredNotSent)
    XCTAssertEqual(host.results.last, "queued")

    host.connected = true
    share.replay(peer)
    XCTAssertEqual(host.sent.map { $0.msgId }, [3, 3])
    host.sent[1].done(DeliveryStatus.expiredUnconfirmed)
    share.replay(peer)
    XCTAssertEqual(host.sent.count, 2)
  }

  func testExpiredTextIsDiscardedOnActivationAndReconnect() throws {
    let host = Host()
    let url = directory()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: url)
    share.enqueue(peerId: peer, msgId: 1, text: "outgoing")
    XCTAssertEqual(receive(share), DeliveryStatus.deferred)
    // Model a process returning after the deadline without having run its expiry timers.
    for file in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
      var pending = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
      pending["expiresAt"] = 0
      try JSONSerialization.data(withJSONObject: pending).write(to: file)
    }

    let restored = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: url)
    host.clipboardAppIsActive = true
    host.connected = true
    restored.appDidBecomeActive()
    restored.replay(peer)
    XCTAssertTrue(host.writes.isEmpty)
    XCTAssertTrue(host.sent.isEmpty)
    XCTAssertEqual(host.results.last, "expired")
  }

  func testUnpairingDiscardsBothDirections() {
    let host = Host()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler(), directory: directory())
    share.enqueue(peerId: peer, msgId: 1, text: "outgoing")
    XCTAssertEqual(receive(share), DeliveryStatus.deferred)
    share.peerRemoved(peer)

    host.clipboardAppIsActive = true
    host.connected = true
    share.appDidBecomeActive()
    share.replay(peer)
    XCTAssertTrue(host.writes.isEmpty)
    XCTAssertTrue(host.sent.isEmpty)
  }
}
