#!/bin/sh
# The certificate for the HTTPS server, run by the image's entrypoint before nginx starts. An own certificate, tls.crt
# and tls.key in /etc/nginx/tls, is used as it is. Without one, a self-signed certificate for localhost and 127.0.0.1
# is made there once and kept, so a browser's exception for it stays valid across restarts. Only a certificate made
# here is ever replaced, when it is within 30 days of its end.
set -eu

me=$(basename "$0")
dir=/etc/nginx/tls
crt=$dir/tls.crt
key=$dir/tls.key
# The fingerprint of the certificate made here. One that no longer matches was put there by someone else, and stays.
mark=$dir/self-signed.sha256
# Left only by a start that stopped while making one.
pending=$crt.new
renew_within=$((30 * 24 * 3600))

fail() {
  echo "$me: error: $*" >&2
  exit 1
}

fingerprint() { openssl x509 -in "${1:-$crt}" -noout -fingerprint -sha256 | cut -d= -f2; }

made_here() { [ -f "$mark" ] && [ "$(cat "$mark")" = "$(fingerprint 2> /dev/null)" ]; }

make_certificate() {
  umask 077
  # Tried rather than tested: a read-only mount passes a permission test.
  { touch "$dir/.write-test" && rm -f "$dir/.write-test"; } 2> /dev/null ||
    fail "$dir is not writable, so no self-signed certificate can be made there." \
      "Mount a writable volume on it, or put an own tls.crt and tls.key in it."
  # 397 days: within the 398-day limit browsers set for publicly trusted certificates.
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 397 -subj /CN=localhost \
    -addext subjectAltName=DNS:localhost,IP:127.0.0.1 -addext basicConstraints=critical,CA:FALSE \
    -addext keyUsage=critical,digitalSignature -addext extendedKeyUsage=serverAuth \
    -keyout "$key.new" -out "$pending" 2> "$dir/openssl.log" || fail "openssl failed: $(cat "$dir/openssl.log")"
  rm -f "$dir/openssl.log"
  # The mark first and the certificate last: until the last rename, tls.crt.new is still there and the next start
  # makes a new one, so a stop part-way never leaves a pair that looks like an own certificate.
  fingerprint "$pending" > "$mark"
  mv "$key.new" "$key"
  mv "$pending" "$crt"
  kind='self-signed, made now'
}

if [ -f "$pending" ]; then
  echo "$me: info: an earlier start stopped while making the self-signed certificate; making it again"
  make_certificate
elif [ -f "$crt" ] && [ -f "$key" ]; then
  [ -r "$crt" ] && [ -r "$key" ] || fail "$crt and $key must be readable by user $(id -u), which nginx runs as."
  openssl x509 -in "$crt" -noout 2> /dev/null || fail "$crt is not a PEM certificate."
  if made_here; then
    kind='self-signed'
    if ! openssl x509 -in "$crt" -noout -checkend "$renew_within" > /dev/null; then
      echo "$me: info: the self-signed certificate ends within 30 days; making a new one"
      make_certificate
    fi
  else
    kind='own'
    openssl x509 -in "$crt" -noout -checkend "$renew_within" > /dev/null ||
      echo "$me: warning: the own certificate ends within 30 days or has ended; replace it" >&2
  fi
elif [ -f "$mark" ] || { [ ! -f "$crt" ] && [ ! -f "$key" ]; }; then
  # Nothing there yet, or what is left of one made here.
  make_certificate
else
  fail "only one of tls.crt and tls.key is in $dir; an own certificate needs both." \
    "In the default volume, delete that file or the volume to have a new self-signed one made."
fi

echo "$me: info: HTTPS certificate $crt ($kind), SHA-256 $(fingerprint)," \
  "valid until $(openssl x509 -in "$crt" -noout -enddate | cut -d= -f2)"
