import Foundation

/// A clipboard push is a DATA with ACK_REQ, followed by an ACK from the receiver.
enum ClipboardMessage {
  static let path = "/clipboard"
  static let opPushText: UInt8 = 1
  static let maxTextBytes = 60_000

  static func push(_ text: String) -> Data {
    Data([opPushText]) + Data(text.utf8)
  }

  static func decodeText(_ payload: Data) -> String? {
    guard (2...(maxTextBytes + 1)).contains(payload.count), payload.first == opPushText else { return nil }
    return String(data: payload.dropFirst(), encoding: .utf8)
  }
}
