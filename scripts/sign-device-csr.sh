#!/bin/bash
# Sign a certificate request that a device made for its own key, so the private
# key (for example one inside a TPM) never has to leave the device.
# Usage: sign-device-csr.sh <request.csr> <device-id> [certs-dir] [--force]
set -euo pipefail

usage() {
    echo "Usage: $0 <request.csr> <device-id> [certs-dir] [--force]" >&2
    echo "  DAYS_VALID=<n>  certificate lifetime in days (default 365)" >&2
    exit 1
}
die() { echo "Error: $*" >&2; exit 1; }

FORCE=false
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=true ;;
        -*) usage ;;
        *) ARGS+=("$arg") ;;
    esac
done
[[ ${#ARGS[@]} -ge 2 && ${#ARGS[@]} -le 3 ]] || usage

CSR="${ARGS[0]}"
DEVICE_ID="${ARGS[1]}"
CERTS_DIR="${ARGS[2]:-certs}"
DAYS_VALID="${DAYS_VALID:-365}"
OUT="$CERTS_DIR/devices/$DEVICE_ID.crt"

[[ "$DEVICE_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "invalid device ID '$DEVICE_ID'"
[[ "$DAYS_VALID" =~ ^[1-9][0-9]*$ ]] || die "DAYS_VALID must be a positive number"
[[ -f "$CSR" ]] || die "request not found: $CSR"
[[ -f "$CERTS_DIR/ca.key" && -f "$CERTS_DIR/ca.crt" ]] \
    || die "CA not found in $CERTS_DIR/ (run ./scripts/generate-ca.sh first)"
if [[ -e "$OUT" ]] && ! $FORCE; then
    die "$OUT already exists. Use --force to replace it, for example to renew."
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Work on a copy, so the request that is checked is the one that gets signed.
cp "$CSR" "$TMP/request.csr"

# The self-signature proves that the requester can use the private key.
# Older OpenSSL exits 0 even when this fails, so check the message as well.
VERIFY="$(openssl req -in "$TMP/request.csr" -verify -noout 2>&1)" || VERIFY=""
[[ "$VERIFY" == *"verify OK"* ]] || die "the request's signature is not valid"

# The operator states which device this is. This check catches mix-ups; the
# certificate's subject is set from the device ID below, not from the request.
SUBJECT="$(openssl req -in "$TMP/request.csr" -noout -subject -nameopt multiline)"
CN="$(sed -n 's/^ *commonName *= //p' <<<"$SUBJECT")"
[[ "$CN" == "$DEVICE_ID" ]] || die "the request is for '$CN', not '$DEVICE_ID'"

# Inspect the key on its own: the full request text also contains fields that the
# requester controls.
openssl req -in "$TMP/request.csr" -noout -pubkey -out "$TMP/key.pub"
KEY_INFO="$(openssl pkey -pubin -in "$TMP/key.pub" -noout -text)"
if grep -q '^Modulus:' <<<"$KEY_INFO"; then
    BITS="$(sed -n 's/.*Public-Key: (\([0-9]*\) bit).*/\1/p' <<<"$KEY_INFO")"
    [[ "${BITS:-0}" -ge 2048 ]] || die "RSA keys must have at least 2048 bits"
elif ! grep -qE '^ASN1 OID: (prime256v1|secp384r1)$' <<<"$KEY_INFO"; then
    die "unsupported key type (use RSA, P-256 or P-384)"
fi

# Subject and extensions come from here, never from the request.
cat > "$TMP/device.ext" <<EOF_EXT
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF_EXT

openssl x509 -req -in "$TMP/request.csr" -subj "/CN=$DEVICE_ID" -sha256 -days "$DAYS_VALID" \
    -CA "$CERTS_DIR/ca.crt" -CAkey "$CERTS_DIR/ca.key" \
    -CAserial "$TMP/ca.srl" -CAcreateserial \
    -extfile "$TMP/device.ext" -out "$TMP/device.crt"

mkdir -p "$CERTS_DIR/devices"
# Put it in place in one step; without --force, never over an existing certificate.
NEW="$(mktemp "$CERTS_DIR/devices/.new.XXXXXX")"
trap 'rm -rf "$TMP" "$NEW"' EXIT
install -m 0644 "$TMP/device.crt" "$NEW"
if $FORCE; then
    mv -f "$NEW" "$OUT"
else
    ln "$NEW" "$OUT" || die "$OUT was created by another run"
fi

echo ""
echo "==> Device certificate: $OUT"
openssl x509 -in "$OUT" -noout -subject -enddate
echo "Copy it to the device together with ca.crt. The private key stays on the device."
