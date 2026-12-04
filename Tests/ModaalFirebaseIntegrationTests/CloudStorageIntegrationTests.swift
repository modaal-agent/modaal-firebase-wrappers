// Copyright (c) 2026 Modaal.dev
// Licensed under the MIT License. See LICENSE file for details.

import XCTest
import ModaalCloudStorage
final class CloudStorageIntegrationTests: XCTestCase {
  private var storage: CloudStorageProtocol!

  override func setUp() async throws {
    try await super.setUp()
    try EmulatorHarness.skipIfDisabled()
    EmulatorHarness.configureFirebaseForEmulatorIfNeeded()
    storage = EmulatorHarness.makeStorage()
  }

  func testPutGetRoundTrip() async throws {
    let ref: CloudStorageReferencing = storage.reference(withPath: "integ/\(UUID().uuidString).txt")
    let payload = Data("hello cloud storage".utf8)

    try await put(ref, payload)
    let fetched = try await get(ref)
    XCTAssertEqual(fetched, payload)

    try await delete(ref)
  }

  func testMetadataIsReadableAfterUpload() async throws {
    let ref: CloudStorageReferencing = storage.reference(withPath: "integ/\(UUID().uuidString).txt")
    let payload = Data("m".utf8)

    try await put(ref, payload)
    let metadata: CloudStorageMetadata = try await metadata(ref)
    XCTAssertEqual(metadata.size, Int64(payload.count))
    XCTAssertEqual(metadata.path, ref.fullPath)

    try await delete(ref)
  }

  func testDeleteMakesGetFail() async throws {
    let ref: CloudStorageReferencing = storage.reference(withPath: "integ/\(UUID().uuidString).txt")
    try await put(ref, Data("x".utf8))
    try await delete(ref)

    do {
      _ = try await get(ref)
      XCTFail("Expected get to fail after delete")
    } catch {
      // Expected — object was deleted
    }
  }

  // MARK: - Upload with progress

  func testPutDataReportsProgressAndCompletes() async throws {
    let ref: CloudStorageReferencing = storage.reference(withPath: "integ/\(UUID().uuidString).bin")
    // ~1 MiB so the emulator emits multiple progress ticks reliably.
    let payload = Data(repeating: 0x41, count: 1024 * 1024)

    let lock = NSLock()
    var progressTicks: [(Int64, Int64)] = []

    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      _ = ref.putData(
        payload,
        events: { event in
          if case .progress(let sent, let total) = event {
            lock.lock()
            progressTicks.append((sent, total))
            lock.unlock()
          }
        },
        completion: { cont.resume(with: $0) }
      )
    }

    XCTAssertFalse(progressTicks.isEmpty, "Expected at least one progress event")
    let last = progressTicks.last!
    // The SDK's byte counts cover every request body of the resumable upload:
    // the small JSON object-metadata body that opens the upload session, then
    // the payload (GTMSessionUploadFetcher adds the initial body length to both
    // counts). So the final tick is (payload + metadata, payload + metadata) —
    // 128 bytes over the payload for this path — not (payload, payload).
    XCTAssertEqual(last.0, last.1, "Final tick should report every expected byte sent")
    XCTAssertGreaterThanOrEqual(last.1, Int64(payload.count), "Final totalBytes should include the whole payload")
    XCTAssertLessThan(last.1 - Int64(payload.count), 4096,
                      "Final totalBytes should exceed the payload only by the upload-session metadata body")

    try await delete(ref)
  }

  func testPutDataCancelSurfacesFailure() async throws {
    let ref: CloudStorageReferencing = storage.reference(withPath: "integ/\(UUID().uuidString).bin")
    // Large enough that the upload is unlikely to finish before we cancel.
    let payload = Data(repeating: 0x42, count: 8 * 1024 * 1024)

    let result = await withCheckedContinuation { (cont: CheckedContinuation<Result<Void, Error>, Never>) in
      let task = ref.putData(
        payload,
        events: { _ in },
        completion: { cont.resume(returning: $0) }
      )
      // Cancel on the next runloop tick — after the upload starts, before completion.
      DispatchQueue.main.async { task.cancel() }
    }

    switch result {
    case .success:
      XCTFail("Expected cancellation to surface as .failure")
    case .failure(let error):
      let ns = error as NSError
      // StorageErrorCode.cancelled == -13040
      XCTAssertEqual(ns.code, -13040, "Expected StorageErrorCode.cancelled, got \(ns)")
    }

    // Best-effort cleanup; the object may or may not exist depending on cancel timing.
    try? await delete(ref)
  }

  // MARK: - Upload pause/resume

  func testPutDataPauseAndResumeReachesCompletion() async throws {
    let ref: CloudStorageReferencing = storage.reference(withPath: "integ/\(UUID().uuidString).bin")
    let payload = Data(repeating: 0x43, count: 1024 * 1024)

    final class State: @unchecked Sendable {
      private let lock = NSLock()
      private var _events: [String] = []
      private var _task: CloudStorageUploadTaskProtocol?

      var events: [String] { locked { _events } }
      var task: CloudStorageUploadTaskProtocol? {
        get { locked { _task } }
        set { locked { _task = newValue } }
      }
      func record(_ event: String) { locked { _events.append(event) } }

      // NSLock.withLock needs iOS 16; this target deploys to iOS 15.
      private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
      }
    }
    let state = State()

    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      state.task = ref.putData(
        payload,
        events: { event in
          switch event {
          case .paused:
            state.record("paused")
            // Delay the resume past the request that opens the upload session,
            // in case the SDK had already sent it when pause() landed: until its
            // response arrives the SDK has no upload URL to resume against.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
              state.task?.resume()
            }
          case .resumed:
            state.record("resumed")
          default:
            break
          }
        },
        completion: { cont.resume(with: $0) }
      )
      // Pause as soon as the upload exists, before it sends any payload bytes.
      // Pausing after a delay races the upload: on localhost it can finish
      // first (pause() is then a no-op and no events fire), or the emulator can
      // already hold every byte, in which case resume()'s offset query gets a
      // plain-text "OK" body where the SDK expects object-metadata JSON, and the
      // upload fails with "Invalid data returned from the server: OK".
      state.task?.pause()
    }

    let events = state.events
    let pausedAt = try XCTUnwrap(events.firstIndex(of: "paused"), "Expected a .paused event, got \(events)")
    XCTAssertTrue(events[pausedAt...].contains("resumed"), "Expected a .resumed event after .paused, got \(events)")

    let fetched = try await get(ref)
    XCTAssertEqual(fetched, payload, "The resumed upload should store the whole payload")

    try await delete(ref)
  }

  // MARK: - Protocol-only async helpers

  private func put(_ ref: CloudStorageReferencing, _ data: Data) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      ref.putData(data) { result in
        cont.resume(with: result)
      }
    }
  }

  private func get(_ ref: CloudStorageReferencing) async throws -> Data {
    try await withCheckedThrowingContinuation { cont in
      ref.getData(maxSize: 10 * 1024 * 1024) { result in
        cont.resume(with: result)
      }
    }
  }

  private func metadata(_ ref: CloudStorageReferencing) async throws -> CloudStorageMetadata {
    try await withCheckedThrowingContinuation { cont in
      ref.getMetadata { result in
        cont.resume(with: result)
      }
    }
  }

  private func delete(_ ref: CloudStorageReferencing) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      ref.delete { result in
        cont.resume(with: result)
      }
    }
  }
}
