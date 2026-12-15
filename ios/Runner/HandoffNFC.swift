import CoreNFC
import Flutter
import Foundation

final class HandoffNFC: NSObject, NFCTagReaderSessionDelegate {
  private static let aid = "F05341424C45454E01"
  private static let readAPDU = NFCISO7816APDU(data: Data([0x80, 0xCA, 0x00, 0x00, 0x00]))

  private struct Read {
    let session: NFCTagReaderSession
    let result: FlutterResult
    var isReadingTag = false
  }

  // Flutter calls and Core NFC session callbacks both run on the main queue.
  private var read: Read?

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "capabilities":
      result(["send": false, "receive": NFCTagReaderSession.readingAvailable])
    case "receive":
      startReceiving(result)
    case "stopReceiving":
      finishReceiving(nil)
      result(nil)
    case "startSending":
      result(false)
    case "stopSending":
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startReceiving(_ result: @escaping FlutterResult) {
    guard read == nil, NFCTagReaderSession.readingAvailable,
          let session = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: .main)
    else {
      result(nil)
      return
    }

    read = Read(session: session, result: result)
    session.alertMessage = "Hold your iPhone near the phone sending playback."
    session.begin()
  }

  private func finishReceiving(_ uri: String?, errorMessage: String? = nil) {
    guard let read = self.read else { return }
    self.read = nil
    if let errorMessage {
      read.session.invalidate(errorMessage: errorMessage)
    } else {
      read.session.invalidate()
    }
    read.result(uri)
  }

  func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

  func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
    guard let read = self.read, read.session === session else { return }
    self.read = nil
    read.result(nil)
  }

  func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
    guard let read = self.read, read.session === session, !read.isReadingTag else { return }

    // Core NFC SELECTs the AIDs in Info.plist before delivering the tag.
    guard tags.count == 1, let tag = tags.first, case let .iso7816(card) = tag,
          card.initialSelectedAID.uppercased() == Self.aid, let command = Self.readAPDU
    else {
      finishReceiving(nil, errorMessage: "Bring your iPhone near one Sableen sender and try again.")
      return
    }

    self.read?.isReadingTag = true
    session.connect(to: tag) { [weak self, weak session] error in
      guard let self, let session, self.read?.session === session else { return }
      guard error == nil else {
        self.finishReceiving(nil, errorMessage: "Couldn’t connect to the phone sending playback.")
        return
      }

      card.sendCommand(apdu: command) { [weak self, weak session] data, sw1, sw2, error in
        guard let self, let session, self.read?.session === session else { return }
        guard error == nil, sw1 == 0x90, sw2 == 0x00, data.count <= 240,
              let uri = String(data: data, encoding: .utf8), uri.hasPrefix("sableen://handoff/v1?")
        else {
          self.finishReceiving(nil, errorMessage: "Couldn’t read the playback handoff. Try again.")
          return
        }

        session.alertMessage = "Playback handoff received."
        self.finishReceiving(uri)
      }
    }
  }
}
