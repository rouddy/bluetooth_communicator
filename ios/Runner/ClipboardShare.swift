import Foundation

/// Platform operations for incoming clipboard requests. All callbacks run on the main queue.
protocol ClipboardShareHost: AnyObject {
  var clipboardSharingEnabled: Bool { get }
  var clipboardAppIsActive: Bool { get }
  func notifyClipboardRequest(peerId: PeerId, identifier: String, done: @escaping (Bool) -> Void)
  func cancelClipboardNotification(_ identifier: String)
  func readClipboard(_ done: @escaping (Data) -> Void)
  func replyClipboard(peerId: PeerId, requestId: UInt32, payload: Data)
}

/// Keeps background requests until the user opens the app, without reading the pasteboard early.
final class ClipboardShare {
  /// Leave time for the final reply before the requesting phone's 60-second timeout.
  static let waitForUserMs: Int64 = 55_000

  private final class Request {
    let peerId: PeerId
    let msgId: UInt32
    let expiresAt: Int64
    let notificationId = "clipboard-\(UUID().uuidString)"
    var timeout: Cancellable?
    var reading = false

    init(peerId: PeerId, msgId: UInt32, expiresAt: Int64) {
      self.peerId = peerId
      self.msgId = msgId
      self.expiresAt = expiresAt
    }
  }

  private unowned let host: ClipboardShareHost
  private let scheduler: EngineScheduler
  private var pending: [PeerId: Request] = [:]

  init(host: ClipboardShareHost, scheduler: EngineScheduler) {
    self.host = host
    self.scheduler = scheduler
  }

  func onRequest(peerId: PeerId, data: DataEnvelope, done: @escaping (Int) -> Void) {
    guard ClipboardMessage.isGetText(data.payload) else {
      return done(DeliveryStatus.unsupported)
    }
    // The ACK says the request arrived; the clipboard comes in the reply.
    done(DeliveryStatus.ok)
    guard host.clipboardSharingEnabled else {
      return host.replyClipboard(peerId: peerId, requestId: data.msgId, payload: ClipboardMessage.reply(ClipboardMessage.denied))
    }
    if let previous = pending[peerId] {
      finish(previous, ClipboardMessage.reply(ClipboardMessage.unavailable))
    }
    let request = Request(peerId: peerId, msgId: data.msgId, expiresAt: scheduler.now() + Self.waitForUserMs)
    pending[peerId] = request
    request.timeout = scheduler.schedule(Self.waitForUserMs) { [weak self, weak request] in
      guard let request else { return }
      self?.finish(request, ClipboardMessage.reply(ClipboardMessage.unavailable))
    }
    if host.clipboardAppIsActive {
      answer(request)
    } else {
      host.notifyClipboardRequest(peerId: peerId, identifier: request.notificationId) { [weak self] posted in
        guard let self else { return }
        // Authorization and notification delivery are asynchronous: activation, expiry,
        // or a replacement request may have happened in the meantime.
        guard self.isPending(request), !request.reading else {
          return self.host.cancelClipboardNotification(request.notificationId)
        }
        if self.scheduler.now() >= request.expiresAt {
          self.finish(request, ClipboardMessage.reply(ClipboardMessage.unavailable))
        } else if !self.host.clipboardSharingEnabled {
          self.finish(request, ClipboardMessage.reply(ClipboardMessage.denied))
        } else if self.host.clipboardAppIsActive {
          self.answer(request)
        } else if posted {
          self.host.replyClipboard(peerId: peerId, requestId: request.msgId, payload: ClipboardMessage.reply(ClipboardMessage.waiting))
        } else {
          self.finish(request, ClipboardMessage.reply(ClipboardMessage.unavailable))
        }
      }
    }
  }

  /// Called after a scene becomes active, whether opened from the notification or the icon.
  func appDidBecomeActive() {
    for request in Array(pending.values) {
      answer(request)
    }
  }

  func sharingChanged() {
    guard !host.clipboardSharingEnabled else { return }
    for request in Array(pending.values) {
      finish(request, ClipboardMessage.reply(ClipboardMessage.denied))
    }
  }

  func peerRemoved(_ peerId: PeerId) {
    if let request = pending[peerId] {
      remove(request)
    }
  }

  private func answer(_ request: Request) {
    guard isPending(request), !request.reading else { return }
    // Check the deadline again: iOS may have suspended the timer while in the background.
    guard scheduler.now() < request.expiresAt else {
      return finish(request, ClipboardMessage.reply(ClipboardMessage.unavailable))
    }
    guard host.clipboardSharingEnabled else {
      return finish(request, ClipboardMessage.reply(ClipboardMessage.denied))
    }
    guard host.clipboardAppIsActive else { return }
    request.reading = true
    host.cancelClipboardNotification(request.notificationId)
    host.readClipboard { [weak self] payload in
      guard let self, self.isPending(request) else { return }
      if self.scheduler.now() >= request.expiresAt {
        self.finish(request, ClipboardMessage.reply(ClipboardMessage.unavailable))
      } else {
        self.finish(request, self.host.clipboardSharingEnabled ? payload : ClipboardMessage.reply(ClipboardMessage.denied))
      }
    }
  }

  private func isPending(_ request: Request) -> Bool {
    pending[request.peerId] === request
  }

  private func remove(_ request: Request) {
    pending.removeValue(forKey: request.peerId)
    request.timeout?.cancel()
    host.cancelClipboardNotification(request.notificationId)
  }

  private func finish(_ request: Request, _ payload: Data) {
    guard isPending(request) else { return }
    remove(request)
    host.replyClipboard(peerId: request.peerId, requestId: request.msgId, payload: payload)
  }
}
