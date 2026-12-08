# Reverse proxy

Keyhole speaks plain HTTP and WebSocket on one port and has no TLS of its own. To reach it from
another machine, put a TLS reverse proxy on the same Mac in front of it. H.264 in the browser also
needs this: WebCodecs exists only in secure contexts, so without HTTPS the page falls back to JPEG.

```
browser --HTTPS--> proxy on the Mac (keyhole.example.com:443) --HTTP--> 127.0.0.1:8787  keyhole serve
```

## Caddy

[packaging/Caddyfile.example](../packaging/Caddyfile.example):

```
keyhole.example.com {
    reverse_proxy 127.0.0.1:8787 {
        stream_close_delay 5m
        transport http {
            keepalive 60s
        }
    }
}
```

Start Keyhole with

```sh
keyhole serve --target <bundle id> --behind-proxy --allowed-host keyhole.example.com
```

| Piece | Why |
|---|---|
| `--behind-proxy` | trusts `X-Forwarded-For`, `-Proto` and `-Host` from `127.0.0.1` and `::1` only. Use `--trusted-proxy <ip,...>` for a proxy elsewhere (the hop between proxy and Keyhole is then plain HTTP on that network) |
| `--allowed-host` | every host name a browser uses must be listed; any other `Host` is answered with `421`. This is the protection against DNS rebinding |
| `X-Forwarded-Proto: https` from the proxy | makes the request "proxied HTTPS": main password, `__Host-kh` cookie with `Secure`, HSTS, input allowed. A proxied request without it is treated as plain HTTP |
| `keepalive 60s` | Keyhole keeps idle proxy connections for 150 s, longer than the proxy does, so the proxy never reuses a connection that Keyhole is closing. Otherwise a sign-in can fail now and then with a 502, because a POST is not retried |
| `stream_close_delay 5m` | a reload of the proxy configuration does not cut running WebSockets at once |

Caddy upgrades WebSockets and sets the `X-Forwarded-*` headers without further configuration.

## Rules for any proxy

- It must pass `Host` unchanged or set `X-Forwarded-Host`, set `X-Forwarded-Proto`, and append the
  client address to `X-Forwarded-For`. Each of `X-Forwarded-Proto` and `X-Forwarded-Host` must
  appear once; a duplicate is treated as absent.
- It must forward the WebSocket upgrade on `/ws` and must not buffer responses.
- It must not add its own caching; every response is `no-store`.
- Do not expose the Keyhole port itself. With `--behind-proxy`, a request that reaches the port
  directly from the Mac without forwarding headers is the loopback class; a request from elsewhere
  cannot reach a loopback bind at all.
- The client address used by the sign-in limiter is the right-most `X-Forwarded-For` entry that is
  not a trusted proxy. A proxy that does not set the header makes all clients look like one.

## File transfer through a proxy

Only relevant with `--allow-upload` or `--allow-clipboard-out` (`docs/transfer.md`). Uploads are
`POST /transfer/put` with a body of up to `--transfer-max-mb` (at most 900 MiB); downloads are
`GET /transfer/get/<token>` answers of the same size. Keyhole refuses an upload from its head
(session, controller, size, quota) before it reads a body byte, and gives a transfer
`30 s + size / 64 KiB/s` and at most 30 s without a byte.

- The proxy must accept request bodies at least as large as `--transfer-max-mb`. Caddy sets no
  body limit unless `request_body max_size` is configured; nginx refuses bodies over 1 MiB by
  default (`client_max_body_size`).
- It should stream request bodies instead of collecting them first. Caddy's `reverse_proxy` does
  unless `request_buffers` is set. nginx collects the whole body by default
  (`proxy_request_buffering on`): an upload then reaches Keyhole only after it has been sent in full,
  so a refusal (`413`, `429`, `507`) comes after the whole transfer, and the progress the page shows
  is the proxy's, not Keyhole's. Set `proxy_request_buffering off` for `/transfer/put`.
- It must not buffer downloads (the rule above). nginx spools large responses to temporary files by
  default (`proxy_buffering`); turn it off for `/transfer/get/`.
- Its timeouts must not end a transfer that Keyhole still allows. Caddy's `http` transport has no
  read or write timeout by default; nginx's `proxy_read_timeout` and `proxy_send_timeout` are 60 s
  between two reads or writes, which is longer than Keyhole's 30 s stall rule.

The Caddyfile above needs no change for transfer. These statements come from the Caddy and nginx
documentation; **no upload or download through Caddy or nginx has been run**, only through the
in-repo test proxy (`e2e/transfer.test.mjs`).

## What was tested

The proxy behaviour (forwarding headers, pooled connections idle for more than 60 s, the
`__Host-kh` cookie, the request classes) is tested with a small proxy written for the tests
(`e2e/lib/proxy.mjs`, `e2e/server-proxy.test.mjs`), over plain HTTP with
`X-Forwarded-Proto: https`. **Real Caddy, real TLS and a real VPN path were not run.** The
Caddyfile above follows Caddy's documentation of `reverse_proxy`; check it against your Caddy
version.
