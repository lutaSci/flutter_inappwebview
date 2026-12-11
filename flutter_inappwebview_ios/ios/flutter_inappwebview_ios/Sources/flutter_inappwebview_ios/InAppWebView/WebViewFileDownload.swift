import Flutter
import Foundation
@preconcurrency import WebKit

/// A caller opting into WKNavigationResponsePolicy.download gets the bytes of
/// the original WebKit request, including POSTs and single-use redirects.
/// Only a per-view Flutter channel can accept a transfer. Page scripts cannot.
@available(iOS 14.5, *)
final class WebViewFileDownload: NSObject, WKDownloadDelegate {
    private static var activeDownloads: [UUID: WebViewFileDownload] = [:]
    private let id = UUID()
    private static let maximumBytes: Int64 = 50 * 1024 * 1024
    private let channel: FlutterMethodChannel
    private let download: WKDownload
    private let destination = FileManager.default.temporaryDirectory
        .appendingPathComponent("web-download-" + UUID().uuidString)
    private let finished: () -> Void
    private var monitor: Timer?
    private var received: Int64 = 0
    private var lastProgress = Date()
    private var active = true

    init(download: WKDownload, channel: FlutterMethodChannel, finished: @escaping () -> Void) {
        self.download = download
        self.channel = channel
        self.finished = finished
        super.init()
        Self.activeDownloads[id] = self
        download.delegate = self
        channel.setMethodCallHandler { [weak self] call, result in
            guard call.method == "cancel" else {
                result(FlutterMethodNotImplemented)
                return
            }
            self?.cancel()
            result(nil)
        }
        monitor = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.checkProgress()
        }
    }

    private func checkProgress() {
        guard active else { return }
        let count = download.progress.completedUnitCount
        if count != received {
            received = count
            lastProgress = Date()
            channel.invokeMethod("progress", arguments: [
                "received": count,
                "total": download.progress.totalUnitCount
            ])
        }
        if count > Self.maximumBytes || Date().timeIntervalSince(lastProgress) > 60 {
            cancel()
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let details: [String: Any] = [
            "url": response.url?.absoluteString ?? "",
            "requestUrl": download.originalRequest?.url?.absoluteString ?? response.url?.absoluteString ?? "",
            "mimeType": response.mimeType ?? "",
            "filename": suggestedFilename,
            "length": response.expectedContentLength
        ]
        channel.invokeMethod("start", arguments: details) { [weak self] accepted in
            guard let self = self, self.active, accepted as? Bool == true,
                  response.expectedContentLength <= Self.maximumBytes else {
                completionHandler(nil)
                self?.cancel()
                return
            }
            completionHandler(self.destination)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard active else { return }
        let file = destination
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= Self.maximumBytes else {
            cancel()
            return
        }
        detach()
        channel.invokeMethod("ready", arguments: file.path) { _ in
            try? FileManager.default.removeItem(at: file)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        cancel()
    }

    func cancel() {
        guard active else { return }
        let file = destination
        detach()
        download.cancel { _ in try? FileManager.default.removeItem(at: file) }
        channel.invokeMethod("failed", arguments: nil)
    }

    private func detach() {
        active = false
        monitor?.invalidate()
        download.delegate = nil
        channel.setMethodCallHandler(nil)
        Self.activeDownloads.removeValue(forKey: id)
        finished()
    }
}
