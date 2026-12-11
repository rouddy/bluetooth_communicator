import Foundation

protocol ClipboardShareHost: AnyObject {
  var clipboardSharingEnabled: Bool { get }
  var clipboardAppIsActive: Bool { get }
  func writeClipboard(_ text: String)
  func notifyClipboardReceived(peerId: PeerId, identifier: String, done: @escaping () -> Void)
  func cancelClipboardNotification(_ identifier: String)
  func clipboardIsConnected(_ peerId: PeerId) -> Bool
  func transmitClipboard(peerId: PeerId, msgId: UInt32, text: String, ttlMs: Int64, done: @escaping (Int) -> Void)
  func emitClipboard(peerId: PeerId, result: String, status: Int?)
}

/// Stores one send per peer and the latest incoming text awaiting foreground access.
final class ClipboardShare {
  private static let retention: TimeInterval = 24 * 60 * 60
  private static let sendTtlMs: Int64 = 60_000

  private struct Pending: Codable {
    let peer: Data
    let msgId: UInt32
    let text: String
    let expiresAt: Date
    let notificationId: String?

    var remainingMs: Int64 { Int64(expiresAt.timeIntervalSinceNow * 1_000) }
  }

  private unowned let host: ClipboardShareHost
  private let scheduler: EngineScheduler
  private let directory: URL
  private var sending: [PeerId: UInt32] = [:]
  private var expiryTimers: [URL: Cancellable] = [:]

  init(host: ClipboardShareHost, scheduler: EngineScheduler, directory: URL) {
    self.host = host
    self.scheduler = scheduler
    self.directory = directory
  }

  private var incoming: URL { directory.appendingPathComponent("incoming.json") }
  private func outgoing(_ peerId: PeerId) -> URL { directory.appendingPathComponent("\(peerId).json") }

  func receive(peerId: PeerId, data: DataEnvelope, done: (Int) -> Void) {
    guard !data.isReply, data.flags & Envelope.flagAckReq != 0,
      data.payload.first == ClipboardMessage.opPushText else { return done(DeliveryStatus.unsupported) }
    guard let text = ClipboardMessage.decodeText(data.payload) else { return done(DeliveryStatus.malformed) }
    guard host.clipboardSharingEnabled else { return done(DeliveryStatus.denied) }

    let previous = load(incoming)
    if host.clipboardAppIsActive {
      clear(incoming, previous)
      host.writeClipboard(text)
      done(DeliveryStatus.ok)
      host.emitClipboard(peerId: peerId, result: "received", status: nil)
      return
    }

    let identifier = "clipboard-\(UUID().uuidString)"
    let pending = Pending(peer: peerId.bytes, msgId: data.msgId, text: text,
                          expiresAt: Date().addingTimeInterval(Self.retention), notificationId: identifier)
    guard save(pending, to: incoming) else { return done(DeliveryStatus.error) }
    cancelNotification(previous)
    scheduleIncomingExpiry(pending)
    done(DeliveryStatus.deferred)
    host.notifyClipboardReceived(peerId: peerId, identifier: identifier) { [weak self] in
      guard let self, self.load(self.incoming)?.notificationId != identifier else { return }
      self.host.cancelClipboardNotification(identifier)
    }
  }

  func appDidBecomeActive() {
    guard host.clipboardAppIsActive, let pending = load(incoming) else { return }
    guard host.clipboardSharingEnabled, pending.remainingMs > 0, pending.peer.count == PeerId.size else {
      clear(incoming, pending)
      return
    }
    host.writeClipboard(pending.text)
    clear(incoming, pending)
    host.emitClipboard(peerId: PeerId(pending.peer), result: "received", status: nil)
  }

  func sharingChanged() {
    if !host.clipboardSharingEnabled { clear(incoming, load(incoming)) }
  }

  func peerRemoved(_ peerId: PeerId) {
    if let pending = load(incoming), pending.peer == peerId.bytes { clear(incoming, pending) }
    let url = outgoing(peerId)
    let pending = load(url)
    let wasSending = sending.removeValue(forKey: peerId) != nil
    clear(url, pending)
    if wasSending || pending != nil { host.emitClipboard(peerId: peerId, result: "unpaired", status: nil) }
  }

  func enqueue(peerId: PeerId, msgId: UInt32, text: String) {
    if sending[peerId] != nil {
      host.emitClipboard(peerId: peerId, result: "sending", status: nil)
      return
    }
    let pending = Pending(peer: peerId.bytes, msgId: msgId, text: text,
                          expiresAt: Date().addingTimeInterval(Self.retention), notificationId: nil)
    guard save(pending, to: outgoing(peerId)) else {
      host.emitClipboard(peerId: peerId, result: "storageError", status: nil)
      replay(peerId)
      return
    }
    replay(peerId)
  }

  func replay(_ peerId: PeerId, announce: Bool = true) {
    if sending[peerId] != nil {
      if announce { host.emitClipboard(peerId: peerId, result: "sending", status: nil) }
      return
    }
    let url = outgoing(peerId)
    guard let pending = load(url) else { return }
    let remaining = pending.remainingMs
    guard remaining > 0 else {
      clear(url, pending)
      host.emitClipboard(peerId: peerId, result: "expired", status: nil)
      return
    }
    scheduleExpiry(url, remainingMs: remaining) { [weak self] in self?.replay(peerId, announce: false) }
    guard host.clipboardIsConnected(peerId) else {
      if announce { host.emitClipboard(peerId: peerId, result: "queued", status: nil) }
      return
    }

    sending[peerId] = pending.msgId
    host.emitClipboard(peerId: peerId, result: "sending", status: nil)
    host.transmitClipboard(peerId: peerId, msgId: pending.msgId, text: pending.text,
                           ttlMs: min(Self.sendTtlMs, remaining)) { [weak self] status in
      guard let self, self.sending[peerId] == pending.msgId else { return }
      self.sending.removeValue(forKey: peerId)
      if status == DeliveryStatus.expiredNotSent, !self.host.clipboardIsConnected(peerId), pending.remainingMs > 0 {
        self.host.emitClipboard(peerId: peerId, result: "queued", status: nil)
        return
      }
      self.clear(url, pending)
      self.host.emitClipboard(peerId: peerId, result: "finished", status: status)
    }
  }

  private func scheduleExpiry(_ url: URL, remainingMs: Int64, action: @escaping () -> Void) {
    expiryTimers[url]?.cancel()
    expiryTimers[url] = scheduler.schedule(max(1, remainingMs), action)
  }

  private func scheduleIncomingExpiry(_ pending: Pending) {
    scheduleExpiry(incoming, remainingMs: pending.remainingMs) { [weak self] in
      guard let self, let current = self.load(self.incoming) else { return }
      if current.remainingMs > 0 {
        self.scheduleIncomingExpiry(current)
      } else {
        self.clear(self.incoming, current)
      }
    }
  }

  private func save(_ pending: Pending, to url: URL) -> Bool {
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      var excluded = URLResourceValues()
      excluded.isExcludedFromBackup = true
      var storage = directory
      try storage.setResourceValues(excluded)
      try JSONEncoder().encode(pending).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      return true
    } catch {
      return false
    }
  }

  private func load(_ url: URL) -> Pending? {
    guard let bytes = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(Pending.self, from: bytes)
  }

  private func clear(_ url: URL, _ pending: Pending?) {
    expiryTimers.removeValue(forKey: url)?.cancel()
    try? FileManager.default.removeItem(at: url)
    cancelNotification(pending)
  }

  private func cancelNotification(_ pending: Pending?) {
    if let identifier = pending?.notificationId { host.cancelClipboardNotification(identifier) }
  }
}
