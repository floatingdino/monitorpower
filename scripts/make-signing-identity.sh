#!/bin/bash
# Creates Roomtone's self-signed code-signing identity for releases (no Apple Developer Program needed).
#
#   scripts/make-signing-identity.sh [--out <dir>] [--name <common name>] [--days <n>] [--set-secrets] [--import]
#
#   --out <dir>       where to write the files (default ~/RoomtoneSigning). Must not exist yet or be empty.
#   --name <cn>       certificate common name (default "Roomtone Release Signing").
#   --days <n>        validity (default 7300, 20 years). Keep it long: a new certificate resets users' permissions.
#   --set-secrets     store the identity as the repository secrets SELF_SIGNED_P12_BASE64 and
#                     SELF_SIGNED_P12_PASSWORD with `gh secret set` (the release workflow then signs with it).
#   --import          also import it into your login keychain, for local `scripts/release.sh --sign <SHA-1>`.
#
# Writes <dir>/roomtone-signing.p12 (certificate + private key), <dir>/roomtone-signing.p12.password and
# <dir>/roomtone-signing.cer, and prints the certificate's SHA-1 fingerprint.
#
# Why: macOS ties Microphone and System Audio Recording permissions to an app's code signature. An ad-hoc signature
# changes with every build, so every update asks again. A self-signed certificate gives every release the same
# designated requirement ("identifier com.roomtone.app and certificate leaf = H<sha1>"), so permissions survive
# updates. Gatekeeper still treats it like an unidentified developer; it is not a Developer ID.
#
# Keep the .p12 and its password somewhere safe (a password manager). Lose them and the next release has to use a
# new certificate, which makes every user grant the permissions again. Never commit them.
set -euo pipefail

OUT="$HOME/RoomtoneSigning"
CN="Roomtone Release Signing"
DAYS=7300
SET_SECRETS=0
IMPORT=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
        --name) CN="${2:?--name needs a common name}"; shift 2 ;;
        --days) DAYS="${2:?--days needs a number}"; shift 2 ;;
        --set-secrets) SET_SECRETS=1; shift ;;
        --import) IMPORT=1; shift ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 64 ;;
    esac
done

# macOS's LibreSSL writes PKCS#12 files that `security import` reads. (OpenSSL 3+ defaults to AES/PBKDF2, which
# older macOS keychains reject unless -legacy is given.)
OPENSSL=/usr/bin/openssl
[[ -x "$OPENSSL" ]] || { echo "error: $OPENSSL not found (this script is for macOS)" >&2; exit 1; }
if [[ $SET_SECRETS == 1 ]]; then
    command -v gh >/dev/null || { echo "error: --set-secrets needs the GitHub CLI (gh)" >&2; exit 1; }
fi
if [[ -e "$OUT" && -n "$(ls -A "$OUT" 2>/dev/null)" ]]; then
    echo "error: $OUT already exists and is not empty. Refusing to overwrite a signing identity." >&2
    echo "       A new certificate resets every user's permissions; reuse the existing one if you still have it." >&2
    exit 1
fi
mkdir -p "$OUT"
chmod 700 "$OUT"
umask 077

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cat > "$work/req.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $CN
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF

"$OPENSSL" req -x509 -newkey rsa:3072 -nodes -sha256 -days "$DAYS" -config "$work/req.cnf" \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
password="$("$OPENSSL" rand -base64 24)"
"$OPENSSL" pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "$CN" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
    -passout "pass:$password" -out "$OUT/roomtone-signing.p12"
printf '%s\n' "$password" > "$OUT/roomtone-signing.p12.password"
"$OPENSSL" x509 -in "$work/cert.pem" -outform der -out "$OUT/roomtone-signing.cer"
sha1="$("$OPENSSL" x509 -in "$work/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
expires="$("$OPENSSL" x509 -in "$work/cert.pem" -noout -enddate | sed 's/notAfter=//')"

echo "Created \"$CN\" (self-signed, code signing only), valid until $expires."
echo "  SHA-1: $sha1"
echo "  $OUT/roomtone-signing.p12           certificate + private key"
echo "  $OUT/roomtone-signing.p12.password  its password"
echo "  $OUT/roomtone-signing.cer           certificate only (public)"

if [[ $IMPORT == 1 ]]; then
    security import "$OUT/roomtone-signing.p12" -P "$password" -T /usr/bin/codesign
    echo "Imported into the login keychain. Local release: scripts/release.sh <version> --sign $sha1"
fi

if [[ $SET_SECRETS == 1 ]]; then
    base64 -i "$OUT/roomtone-signing.p12" | tr -d '\n' | gh secret set SELF_SIGNED_P12_BASE64
    printf '%s' "$password" | gh secret set SELF_SIGNED_P12_PASSWORD
    echo "Set the repository secrets SELF_SIGNED_P12_BASE64 and SELF_SIGNED_P12_PASSWORD."
fi

echo
echo "Back up the .p12 and its password (for example in a password manager), then you can delete $OUT."
echo "Losing them means the next release needs a new certificate, and every user re-grants the permissions."
