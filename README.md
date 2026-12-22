# RAUC Simple Server

A lightweight OTA update server for [RAUC](https://rauc.io) with mTLS device authentication, HTTP/2 streaming, and a web dashboard.

## Features

- **Web Dashboard** — Upload bundles, activate/deactivate releases, drag-and-drop support
- **mTLS Authentication** — Secure device-to-server communication with client certificates
- **HTTP/2 Streaming** — Fast bundle downloads via RAUC's nbd streaming client
- **Multi-board Support** — Per-compatible manifests for fleets with mixed hardware
- **REST API** — Simple JSON manifest for device polling and CI/CD integration
- **Docker Deployment** — Single `docker compose up` to run

## Quick Start

```bash
# Clone the repo
git clone https://github.com/umair-as/simple-ota-server.git
cd simple-ota-server

# Configure
cp .env.example .env
vim .env  # Set SERVER_URL and DEFAULT_COMPATIBLE

# Generate certificates (DNS name + optional IP)
./scripts/generate-certs.sh certs ota-gw.local 192.168.1.10

# Start
docker compose up -d

# Rootless podman on an SELinux host (Fedora/RHEL): add the podman override so the
# mdns sidecar can reach the host's avahi over D-Bus
podman-compose -f docker-compose.yml -f docker-compose.podman.yml up -d
```

**Dashboard** (localhost only — use SSH tunnel for remote access):

```bash
# From remote machine
ssh -L 8080:127.0.0.1:8080 user@server-host
open http://localhost:8080
```

## Architecture

```
                    ┌─────────────────────────────────────────┐
                    │              NGINX                      │
                    │  ┌───────────────┐  ┌───────────────┐   │
  Devices ─────────►│  │  :8443 mTLS   │  │  :8080 HTTP   │◄──┼──── Admin
  (with certs)      │  │  HTTP/2       │  │   Dashboard   │   │  (SSH tunnel)
                    │  └───────┬───────┘  └───────┬───────┘   │
                    └──────────┼──────────────────┼───────────┘
                               │                  │
                               ▼                  ▼
                    ┌─────────────────────────────────────────┐
                    │           FastAPI (:8081)               │
                    └─────────────────────────────────────────┘
```

## Configuration

Edit `.env`:

```bash
# URL devices use to download bundles (must be reachable from devices)
SERVER_URL=https://ota-gw.local:8443

# Compatible string routed by the dashboard Activate button and legacy clients.
# Must match the 'compatible' field in /etc/rauc/system.conf on your device.
DEFAULT_COMPATIBLE=smarc-rzv2l
```

## Dashboard

The dashboard is a simple file manager for `.raucb` bundles:

- **Upload** — drag-and-drop or click to browse; stores the file on the server
- **Activate** — marks a bundle as the active release for `DEFAULT_COMPATIBLE`; devices polling the manifest endpoint will receive its URL
- **Deactivate** — removes the active manifest; the file is kept on disk
- **Delete** — removes the file and any associated manifest

The dashboard does not manage compatible strings. The `DEFAULT_COMPATIBLE` set in `.env` is used automatically when the Activate button is clicked. For multi-board deployments, use the REST API directly (see CI/CD section below).

## Certificates

The CA is generated once and reused for all server and device certificates. Regenerating the CA invalidates every device certificate signed by it.

### Quick setup (wrapper script)

```bash
# Creates CA (if missing) + server cert in one command
./scripts/generate-certs.sh certs ota-gw.local 192.168.1.10
```

### Individual scripts

**Generate CA** — run once, or when setting up a new deployment:

```bash
./scripts/generate-ca.sh certs              # generate new CA (no-op if exists)
./scripts/generate-ca.sh certs --force       # regenerate (invalidates all device certs!)
./scripts/generate-ca.sh certs --import /path/to/existing-ca  # import external CA
```

**Generate server certificate** — requires an existing CA:

```bash
./scripts/generate-server-cert.sh certs ota-gw.local 192.168.1.10
# IP is auto-detected if omitted
```

**Generate device certificate** — requires an existing CA:

```bash
./scripts/generate-device-cert.sh <device-id>
# Creates: certs/devices/<device-id>.crt, <device-id>.key
```

**Sign a device's own request** — for keys that must not leave the device, such as a TPM key:

```bash
./scripts/sign-device-csr.sh gateway.csr <device-id>
# Creates: certs/devices/<device-id>.crt (client login only, valid for 1 year)
DAYS_VALID=90 ./scripts/sign-device-csr.sh gateway.csr <device-id> --force   # renew
```

The request's common name must match `<device-id>`, which is the only name that goes into the certificate. Needs OpenSSL 3. With [tpm-ops](https://github.com/umair-as/tpm-ops), the device creates its key and request like this:

```bash
tpm-ops key create --algo ecc --persist 0x81000010
tpm-ops key csr 0x81000010 --cn <device-id> --out gateway.csr
```

Use an ECC key: tpm-ops RSA keys cannot sign TLS 1.3 handshakes. These certificates are for logging in only. To encrypt RAUC bundles for a device, use a separate certificate.

**Verify certificate chain** — checks CA, server, and all device certs:

```bash
./scripts/verify-chain.sh certs
# PASS  ca.crt (self-signed)
# PASS  server.crt
# PASS  devices/my-device.crt
```

### DNS Resolution

The `mdns` sidecar container advertises `ota-gw.local` via Avahi/mDNS. This is best-effort — multicast DNS does not cross most consumer routers, and the sidecar requires host Avahi, D-Bus access, and an AppArmor exception (Linux-only).

Fallback options if mDNS isn't available on your network:

- **Direct IP URL** — Set `SERVER_URL=https://<ip>:8443` in `.env` and include the IP in the cert SAN (the default scripts already do this)
- **`/etc/hosts`** — Add `<server-ip> ota-gw.local` on each device (most reliable when the router blocks multicast)
- **Router DNS** — Add a local DNS entry on your router pointing `ota-gw.local` to the server IP

## VPS / Remote Deployment

For testing OTA from real devices over the internet, deploy to a VPS using the dedicated compose file (no mDNS sidecar; set `SERVER_URL` in `.env` to `https://<VPS_IP>:8443`).

### Prerequisites

- VPS with Docker + Compose installed
- SSH access to the VPS
- Your CA at hand for generating server certs

### Generate server certificate for VPS

```bash
# From your local machine, cd into your CA directory
cd /path/to/your/ca/

openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout vps-server.key -out vps-server.csr \
  -subj "/CN=ota-vps/O=IoT Gateway/OU=OTA"

openssl x509 -req -in vps-server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
  -out vps-server.crt -days 825 -sha256 \
  -extfile <(printf "subjectAltName=IP:<VPS_IP>\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth")
```

### Deploy

```bash
# Copy project to VPS (certs/ and data/ are excluded, deployed separately)
rsync -avz --exclude='certs/' --exclude='data/' --exclude='.git/' \
  ./ vps:~/ota-server/

# Copy VPS-specific certs
scp /path/to/your/ca/vps-server.crt vps:~/ota-server/certs/server.crt
scp /path/to/your/ca/vps-server.key vps:~/ota-server/certs/server.key
scp /path/to/your/ca/ca.crt         vps:~/ota-server/certs/ca.crt

# Create data dirs and start
ssh vps "cd ~/ota-server && mkdir -p data/bundles data/devices && \
  docker compose -f docker-compose.vps.yml up -d --build"
```

### Firewall

Open only the mTLS port — the dashboard stays localhost-only:

```bash
sudo firewall-cmd --add-port=8443/tcp --permanent
sudo firewall-cmd --reload
```

### Access the dashboard

```bash
ssh -L 8080:localhost:8080 vps
# Then open http://localhost:8080
```

### Test mTLS from a device or local machine

```bash
curl --cacert ca.crt --cert device.crt --key device.key \
  https://<VPS_IP>:8443/health
```

## Used with

This server hosts the RAUC bundles built by these Yocto projects. Each project's `RAUC_BUNDLE_COMPATIBLE` is registered in `boards.json`:

- [rpi5-iot-gateway](https://github.com/umair-as/rpi5-iot-gateway) – `iot-gateway-<machine>`
- [edge-ai-yocto](https://github.com/umair-as/edge-ai-yocto) – `edge-ai-<machine>`

## Device Integration

### RAUC system.conf (streaming with mTLS)

Configure RAUC on your device to use streaming with client certificates:

```ini
[streaming]
tls-cert=/etc/ota/device.crt
tls-key=/etc/ota/device.key
tls-ca=/etc/ota/ca.crt
send-headers=boot-id;machine-id;transaction-id
```

Copy `ca.crt`, `device.crt`, and `device.key` to the device's `/etc/ota/` directory.

### Polling for updates

Devices poll the manifest endpoint, passing their compatible string:

```bash
curl --cert device.crt --key device.key --cacert ca.crt \
  "https://ota-gw.local:8443/api/v1/manifest.json?compatible=smarc-rzv2l"
```

Response:
```json
{
  "bundle_url": "https://ota-gw.local:8443/bundles/update-1.2.0.raucb",
  "compatible": "smarc-rzv2l",
  "filename": "update-1.2.0.raucb",
  "size": 52428800,
  "sha256": "abc123...",
  "released_at": "2024-01-15T10:30:00"
}
```

Alternative path form:

```bash
https://ota-gw.local:8443/api/v1/manifest/smarc-rzv2l.json
```

### Installing updates

RAUC streams the bundle directly over HTTP/2 using its nbd client:

```bash
rauc install https://ota-gw.local:8443/bundles/update-1.2.0.raucb
```

## CI/CD Integration

The server is format-agnostic — it does not parse bundle contents. The compatible string is supplied by the build system at upload time. In Yocto, `${MACHINE}` matches the RAUC compatible string in `system.conf`.

```bash
# Upload and activate for a specific board (e.g. from a Yocto CI pipeline)
curl -F "bundle=@fw-${MACHINE}.raucb" \
     -F "compatible=${MACHINE}" \
     -F "activate=true" \
     http://127.0.0.1:8080/upload

# Activate an already-uploaded bundle for a compatible
curl -X POST "http://127.0.0.1:8080/activate/${MACHINE}/fw-${MACHINE}.raucb"

# Deactivate without deleting the file
curl -X POST "http://127.0.0.1:8080/deactivate/${MACHINE}"
```

### Multi-board example

```bash
# Each board type gets its own manifest
curl -X POST "http://127.0.0.1:8080/activate/smarc-rzv2l/rzv2l-1.2.0.raucb"
curl -X POST "http://127.0.0.1:8080/activate/visionfive2/vf2-1.2.0.raucb"
curl -X POST "http://127.0.0.1:8080/activate/iot-gateway-rpi5/rpi5-1.2.0.raucb"
```

Devices receive only the bundle matching their compatible string.

## API Reference

| Endpoint | Method | Auth | Description |
|----------|--------|------|-------------|
| `/` | GET | — | Dashboard |
| `/api/v1/manifest.json` | GET | mTLS | Manifest for device (compatible via query or header) |
| `/api/v1/manifest/{compatible}.json` | GET | mTLS | Manifest for a specific compatible |
| `/api/manifests` | GET | — | List all active manifests |
| `/api/bundles` | GET | — | List all bundle files |
| `/bundles/{name}` | GET | mTLS | Download bundle |
| `/upload` | POST | — | Upload bundle (optionally activate with `compatible` + `activate=true`) |
| `/activate/{name}` | POST | — | Activate bundle for `DEFAULT_COMPATIBLE` |
| `/activate/{compatible}/{name}` | POST | — | Activate bundle for a specific compatible |
| `/deactivate/{compatible}` | POST | — | Remove manifest for a compatible (keeps file) |
| `/delete/{name}` | POST | — | Delete bundle |
| `/delete/{compatible}/{name}` | POST | — | Delete bundle and clear its manifest for a compatible |
| `/health` | GET | — | Health check |

## License

MIT License
