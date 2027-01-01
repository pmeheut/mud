import Foundation
import MudCore
import WebKit

/// Serves local image files for `mud-asset:` URLs requested by WKWebView.
///
/// An image of a remote document is fetched first, every time: it may have
/// changed there. The last copy serves when that fails.
final class LocalFileSchemeHandler: NSObject, WKURLSchemeHandler {
    /// The requests waiting for a fetch. WebKit raises an exception when one it
    /// has stopped is answered.
    private var waiting = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView,
                 start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            fail(urlSchemeTask, code: 400, message: "Bad Request")
            return
        }

        // mud-asset:///absolute/path — the path is the file path.
        let filePath = url.path
        let fileURL = URL(fileURLWithPath: filePath)
        let ext = fileURL.pathExtension.lowercased()

        guard let mime = ImageDataURI.mimeTypes[ext] else {
            fail(urlSchemeTask, code: 403, message: "Forbidden")
            return
        }

        guard RemoteMirror.allows(fileURL, from: webView.url) else {
            fail(urlSchemeTask, code: 403, message: "Forbidden")
            return
        }

        guard let address = RemoteMirror.address(for: fileURL) else {
            respond(to: urlSchemeTask, url: url, fileURL: fileURL, mime: mime)
            return
        }
        let id = ObjectIdentifier(urlSchemeTask)
        waiting.insert(id)
        Task { @MainActor in
            if let data = try? await RemoteDocuments.shared.files
                .read(address, interactive: false).data {
                try? RemoteMirror.write(data, to: fileURL)
            }
            guard waiting.remove(id) != nil else { return }
            respond(to: urlSchemeTask, url: url, fileURL: fileURL, mime: mime)
        }
    }

    private func respond(
        to urlSchemeTask: any WKURLSchemeTask, url: URL, fileURL: URL, mime: String
    ) {
        guard let data = try? Data(contentsOf: fileURL) else {
            fail(urlSchemeTask, code: 404, message: "Not Found")
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mime,
                "Content-Length": "\(data.count)",
                "Cache-Control": "no-store",
            ]
        )!

        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView,
                 stop urlSchemeTask: any WKURLSchemeTask) {
        waiting.remove(ObjectIdentifier(urlSchemeTask))
    }

    private func fail(_ task: any WKURLSchemeTask, code: Int, message: String) {
        let response = HTTPURLResponse(
            url: task.request.url!,
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain"]
        )!
        task.didReceive(response)
        task.didReceive(Data(message.utf8))
        task.didFinish()
    }
}
