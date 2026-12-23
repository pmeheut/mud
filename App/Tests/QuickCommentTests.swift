import AppKit
import Testing
import WebKit
@testable import Mud

/// The C key against a real page: what it picks as the text to comment on.
@MainActor @Suite struct QuickCommentTests {
    private func webView(in view: NSView) -> MudWebView? {
        (view as? MudWebView)
            ?? view.subviews.lazy.compactMap { webView(in: $0) }.first
    }

    @Test(arguments: [1.0, 1.5]) func picksTheBlockUnderThePointer(zoom: Double) async throws {
        let url = try makeTempDirectory().appendingPathComponent("demo.md")
        try """
        # Titre

        Un paragraphe avec du **gras** dedans.

        - une puce
          - une sous-puce

        ```
        let a = 1
        ```

        Fin.
        """.write(to: url, atomically: true, encoding: .utf8)
        let controller = DocumentWindowController(url: url)
        controller.showWindow(nil)
        defer { controller.window?.close() }
        let web = try #require(webView(in: controller.window!.contentView!))
        func js(_ script: String) async -> Any? {
            try? await web.evaluateJavaScript(script)
        }
        for _ in 0..<100 {
            if await js("!!(window.Mud && Mud.comments && Mud.comments.selectTarget)") as? Bool == true { break }
            await pump(0.05)
        }
        _ = await js("Mud.setZoom(\(zoom)); 1")

        // Points at an element's first line, `dx` from its left edge, and
        // returns what C would comment on.
        func pick(_ selector: String, dx: Int = 5) async -> String? {
            await js("""
            (function () {
              var r = document.createRange();
              r.selectNodeContents(document.querySelector(".up-mode-output \(selector)"));
              var b = r.getClientRects()[0];
              document.dispatchEvent(new MouseEvent("mousemove",
                { clientX: b.left + \(dx), clientY: b.top + b.height / 2 }));
              return Mud.comments.selectTarget(null)
                ? getSelection().toString().trim() : "none";
            })()
            """) as? String
        }
        #expect(await pick("p") == "Un paragraphe avec du gras dedans.")
        // The block picked last time is not mistaken for the reader's own.
        #expect(await pick("h1") == "Titre")
        #expect(await pick("li") == "une puce")
        #expect(await pick("li li") == "une sous-puce")
        // In the margin, level with the line.
        #expect(await pick("p", dx: -12) == "Un paragraphe avec du gras dedans.")
        // Code has no place for a comment.
        #expect(await pick("pre") == "none")
        // The reader's own selection wins over the pointer.
        _ = await js("getSelection().selectAllChildren(document.querySelector('.up-mode-output strong')); 1")
        #expect(await pick("h1") == "gras")
    }
}
