# Post-quantum key exchange on :8443

Bundle downloads use the hybrid `X25519MLKEM768` key exchange when the client offers it.
This protects recorded traffic against later decryption. Certificates and mTLS are unchanged
and still classical.

- **Server:** the pinned nginx image is built with OpenSSL 3.5, which enables the group by default,
  so `ssl_ecdh_curve` stays unset. Older clients fall back to X25519 or P-256.
- **Clients:** need OpenSSL 3.5 or newer and TLS 1.3. RAUC streams through libcurl and sets no groups
  itself, so it uses the OpenSSL defaults.
- **If a future image turns it off**, set it explicitly in the `:8443` server:
  `ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1;`

## Checking

The last two fields of the access log are `$ssl_protocol` and `$ssl_curve`:

    "GET /bundles/<name>.raucb HTTP/2.0" 206 4 "-" "rauc/1.15.2" TLSv1.3 X25519MLKEM768

From a host with OpenSSL 3.5 or newer:

    openssl s_client -connect <server>:8443 -groups X25519MLKEM768 \
      -CAfile certs/ca.crt -cert <device>.crt -key <device>.key

It should print `Negotiated TLS1.3 group: X25519MLKEM768`.

## Cost (2026-12-22, Raspberry Pi 5, wired, OpenSSL 3.5.9)

| | X25519 | X25519MLKEM768 |
|---|---|---|
| Handshake, median of 20 | 15.7 ms | 16.2 ms |
| 381 MB download, median of 4 | 4.85 s | 4.80 s |

No measurable difference; the server host was busy, so runs vary by more than the gap.
