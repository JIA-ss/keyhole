"""Check the offer buttons in the real viewer without touching the user's clipboard."""

import base64
import hashlib
import json

from borderless import until


COPY_BUTTON = '[data-card="clip"] [data-action="copy"]'
SAMPLE_TEXT = "Keyhole fixture 中文"


def verify_copy_offers(page, server, png, click):
    before = server.command("stats")
    pasted = "Windows fixture 中文"
    handled = page.evaluate(f"""(() => {{
      const data = new DataTransfer();
      data.setData('text/plain', {json.dumps(pasted)});
      const event = new ClipboardEvent('paste', {{ clipboardData: data, bubbles: true, cancelable: true }});
      document.getElementById('ime').dispatchEvent(event);
      return event.defaultPrevented;
    }})()""")
    assert handled, "WebView2 did not handle the fixture text paste"
    expected = before["textHashes"] + [hashlib.sha256(pasted.encode()).hexdigest()]
    until(lambda: server.command("stats")["textHashes"] == expected, "text-only paste delivery")
    assert len(server.command("stats")["puts"]) == len(before["puts"]), "A plain-text paste was uploaded as a file"

    # The viewer must see the isolated sink before the server sends any offers.
    installed = page.evaluate("""(() => {
      const savedClipboard = Object.getOwnPropertyDescriptor(navigator, 'clipboard');
      const savedExec = Object.getOwnPropertyDescriptor(document, 'execCommand');
      const calls = [];
      const fixture = window.copyFixture = {
        calls, allow: false,
        restore() {
          if (savedClipboard) Object.defineProperty(navigator, 'clipboard', savedClipboard);
          else delete navigator.clipboard;
          if (savedExec) Object.defineProperty(document, 'execCommand', savedExec);
          else delete document.execCommand;
          delete window.copyFixture;
        }
      };
      const denied = () => { throw new DOMException('fixture permission denied', 'NotAllowedError'); };
      const sink = {
        read: denied, readText: denied,
        async writeText(text) {
          calls.push({ kind: 'text', text, active: navigator.userActivation.isActive });
          if (!fixture.allow) denied();
        },
        async write(items) {
          const image = await items[0].getType('image/png');
          const digest = await crypto.subtle.digest('SHA-256', await image.arrayBuffer());
          const hash = [...new Uint8Array(digest)].map(x => x.toString(16).padStart(2, '0')).join('');
          calls.push({ kind: 'image', hash, active: navigator.userActivation.isActive });
          if (!fixture.allow) denied();
        }
      };
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: sink });
      Object.defineProperty(document, 'execCommand', { configurable: true, value(command) {
        const field = document.activeElement;
        calls.push({ kind: command, text: field.value.slice(field.selectionStart, field.selectionEnd),
          active: navigator.userActivation.isActive });
        return command === 'copy';
      } });
      return navigator.clipboard === sink && typeof ClipboardItem === 'function';
    })()""")
    assert installed, "Fixture clipboard was not available in WebView2"

    def card_gone():
        return not page.evaluate("Boolean(document.querySelector('[data-card=clip]'))")

    try:
        server.command("offer", kind="text", text=SAMPLE_TEXT)
        until(lambda: page.evaluate("copyFixture.calls.length === 1"), "rejected clipboard write")
        page.evaluate("copyFixture.allow = true")
        click(page, COPY_BUTTON)
        until(card_gone, "successful clipboard retry")
        text_calls = page.evaluate("copyFixture.calls")
        assert [(c["kind"], c["text"]) for c in text_calls] == [("text", SAMPLE_TEXT)] * 2
        assert text_calls[-1]["active"], "Copy button must execute in a user gesture"

        page.evaluate("copyFixture.calls.length = 0; delete navigator.clipboard.writeText")
        server.command("offer", kind="text", text=SAMPLE_TEXT)
        click(page, COPY_BUTTON)
        until(card_gone, "selected-text fallback")
        assert page.evaluate("copyFixture.calls") == [{"kind": "copy", "text": SAMPLE_TEXT, "active": True}]
        assert page.evaluate("!document.querySelector('.clip-scratch')"), "Scratch text was retained"

        old_gets = len(server.command("stats")["gets"])
        page.evaluate("copyFixture.calls.length = 0; copyFixture.allow = false")
        server.command("offer", kind="image", name="image.png", bytes=base64.b64encode(png).decode())
        until(lambda: page.evaluate("copyFixture.calls.length === 1"), "offered image bytes")
        page.evaluate("copyFixture.allow = true")
        click(page, COPY_BUTTON)
        until(card_gone, "successful image copy retry")
        image_calls = page.evaluate("copyFixture.calls")
        assert [(c["kind"], c["hash"]) for c in image_calls] == [("image", hashlib.sha256(png).hexdigest())] * 2
        assert image_calls[-1]["active"], "Image copy must execute in a user gesture"
        assert len(server.command("stats")["gets"]) == old_gets + 1, "Image retry consumed the offer twice"
    finally:
        page.evaluate("copyFixture.restore()")
    print("PASS: clipboard text and PNG offers reached an isolated sink through trusted Copy clicks")
