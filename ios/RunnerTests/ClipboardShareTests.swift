import XCTest

@testable import Runner

final class ClipboardShareTests: XCTestCase {
  private final class Host: ClipboardShareHost {
    var clipboardSharingEnabled = true
    var clipboardAppIsActive = false
    var notifications: [(id: String, done: (Bool) -> Void)] = []
    var visibleNotifications: Set<String> = []
    var replies: [(peerId: PeerId, requestId: UInt32, payload: Data)] = []
    var readCount = 0
    var deferRead = false
    var reads: [(Data) -> Void] = []

    func notifyClipboardRequest(peerId: PeerId, identifier: String, done: @escaping (Bool) -> Void) {
      notifications.append((identifier, done))
    }

    func completeNotification(posted: Bool = true) {
      let notification = notifications.removeFirst()
      if posted { visibleNotifications.insert(notification.id) }
      notification.done(posted)
    }

    func cancelClipboardNotification(_ identifier: String) {
      visibleNotifications.remove(identifier)
    }

    func readClipboard(_ done: @escaping (Data) -> Void) {
      readCount += 1
      if deferRead {
        reads.append(done)
      } else {
        done(ClipboardMessage.replyWithText("복사한 내용"))
      }
    }

    func replyClipboard(peerId: PeerId, requestId: UInt32, payload: Data) {
      replies.append((peerId, requestId, payload))
    }

    var results: [Int] { replies.compactMap { ClipboardMessage.decodeReply($0.payload)?.result } }
  }

  /// Simulates suspension: monotonic time advances without running scheduled callbacks.
  private final class SuspendedScheduler: EngineScheduler {
    private let timers = FakeScheduler()
    var time: Int64 = 0
    func now() -> Int64 { time }
    func schedule(_ delayMs: Int64, _ action: @escaping () -> Void) -> Cancellable {
      timers.schedule(delayMs, action)
    }
  }

  private let peer = PeerId(Data(repeating: 1, count: PeerId.size))

  private func request(_ share: ClipboardShare, peerId: PeerId? = nil, id: UInt32 = 1) {
    let data = DataEnvelope(
      msgId: id, flags: Envelope.flagAckReq, path: ClipboardMessage.path, replyTo: 0,
      payload: ClipboardMessage.request())
    var ack: Int?
    share.onRequest(peerId: peerId ?? peer, data: data) { ack = $0 }
    XCTAssertEqual(ack, DeliveryStatus.ok)
  }

  func testBackgroundRequestWaitsUntilTheAppBecomesActive() {
    let host = Host()
    let scheduler = FakeScheduler()
    let share = ClipboardShare(host: host, scheduler: scheduler)
    request(share)
    XCTAssertTrue(host.replies.isEmpty)
    XCTAssertEqual(host.readCount, 0)
    host.completeNotification()
    XCTAssertEqual(host.results, [ClipboardMessage.waiting])
    XCTAssertEqual(host.visibleNotifications.count, 1)

    share.appDidBecomeActive()
    XCTAssertEqual(host.readCount, 0)
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    share.appDidBecomeActive()
    XCTAssertEqual(host.results, [ClipboardMessage.waiting, ClipboardMessage.ok])
    XCTAssertEqual(host.replies.map { $0.requestId }, [1, 1])
    XCTAssertEqual(ClipboardMessage.decodeReply(host.replies.last!.payload)?.text, "복사한 내용")
    XCTAssertEqual(host.readCount, 1)
    XCTAssertTrue(host.visibleNotifications.isEmpty)
    scheduler.advance(60_000)
    XCTAssertEqual(host.replies.count, 2)
  }

  func testForegroundRequestReadsWithoutPostingANotification() {
    let host = Host()
    host.clipboardAppIsActive = true
    let share = ClipboardShare(host: host, scheduler: FakeScheduler())
    request(share)
    XCTAssertEqual(host.results, [ClipboardMessage.ok])
    XCTAssertTrue(host.notifications.isEmpty)
  }

  func testMissingNotificationPermissionEndsTheRequestWithoutReading() {
    let host = Host()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler())
    request(share)
    host.completeNotification(posted: false)
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    XCTAssertEqual(host.results, [ClipboardMessage.unavailable])
    XCTAssertEqual(host.readCount, 0)
  }

  func testTimedOutRequestRemovesItsNotificationAndCannotReadLater() {
    let host = Host()
    let scheduler = FakeScheduler()
    let share = ClipboardShare(host: host, scheduler: scheduler)
    request(share)
    host.completeNotification()
    scheduler.advance(ClipboardShare.waitForUserMs)
    XCTAssertEqual(host.results, [ClipboardMessage.waiting, ClipboardMessage.unavailable])
    XCTAssertTrue(host.visibleNotifications.isEmpty)
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    XCTAssertEqual(host.readCount, 0)
  }

  func testActivationChecksTheDeadlineEvenWhenTheTimerWasSuspended() {
    let host = Host()
    let scheduler = SuspendedScheduler()
    let share = ClipboardShare(host: host, scheduler: scheduler)
    request(share)
    host.completeNotification()
    scheduler.time = ClipboardShare.waitForUserMs
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    XCTAssertEqual(host.results, [ClipboardMessage.waiting, ClipboardMessage.unavailable])
    XCTAssertEqual(host.readCount, 0)
    XCTAssertTrue(host.visibleNotifications.isEmpty)
  }

  func testActivationBeforeNotificationCompletionDoesNotLeaveAStaleAlert() {
    let host = Host()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler())
    request(share)
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    host.completeNotification()
    XCTAssertEqual(host.results, [ClipboardMessage.ok])
    XCTAssertEqual(host.readCount, 1)
    XCTAssertTrue(host.visibleNotifications.isEmpty)
  }

  func testTurningSharingOffCancelsAReadAwaitingPastePermission() {
    let host = Host()
    host.clipboardAppIsActive = true
    host.deferRead = true
    let share = ClipboardShare(host: host, scheduler: FakeScheduler())
    request(share)
    host.clipboardSharingEnabled = false
    share.sharingChanged()
    host.reads.removeFirst()(ClipboardMessage.replyWithText("공유하면 안 되는 내용"))
    XCTAssertEqual(host.results, [ClipboardMessage.denied])
    XCTAssertNil(ClipboardMessage.decodeReply(host.replies[0].payload)?.text)
  }

  func testUnpairingCancelsTheRequestWhileItsNotificationIsBeingPosted() {
    let host = Host()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler())
    request(share)
    share.peerRemoved(peer)
    host.completeNotification()
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    XCTAssertTrue(host.replies.isEmpty)
    XCTAssertTrue(host.visibleNotifications.isEmpty)
    XCTAssertEqual(host.readCount, 0)
  }

  func testRequestsFromDifferentPeersKeepTheirOwnTimeouts() {
    let host = Host()
    let scheduler = FakeScheduler()
    let share = ClipboardShare(host: host, scheduler: scheduler)
    let other = PeerId(Data(repeating: 2, count: PeerId.size))
    request(share)
    host.completeNotification()
    scheduler.advance(10_000)
    request(share, peerId: other, id: 2)
    host.completeNotification()
    scheduler.advance(45_000)
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    XCTAssertEqual(host.results, [ClipboardMessage.waiting, ClipboardMessage.waiting, ClipboardMessage.unavailable, ClipboardMessage.ok])
    XCTAssertEqual(host.replies.last?.peerId, other)
    XCTAssertEqual(host.replies.last?.requestId, 2)
    XCTAssertEqual(host.readCount, 1)
    XCTAssertTrue(host.visibleNotifications.isEmpty)
  }

  func testAReplacementRequestDoesNotReceiveThePreviousRequestsCallbacks() {
    let host = Host()
    let share = ClipboardShare(host: host, scheduler: FakeScheduler())
    request(share)
    request(share, id: 2)
    host.completeNotification()
    XCTAssertTrue(host.visibleNotifications.isEmpty)
    host.completeNotification()
    host.clipboardAppIsActive = true
    share.appDidBecomeActive()
    XCTAssertEqual(host.results, [ClipboardMessage.unavailable, ClipboardMessage.waiting, ClipboardMessage.ok])
    XCTAssertEqual(host.replies.map { $0.requestId }, [1, 2, 2])
    XCTAssertTrue(host.visibleNotifications.isEmpty)
  }
}
