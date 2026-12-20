#!/bin/bash
set -euo pipefail

# Verify a FrankenPHP binary before it becomes an artifact.
#
#   ./build/verify-frankenphp.sh <frankenphp> <frankenphp-version> <php-version> [variant]
#
# The PHP inside is checked by verify-php.sh against the CLI from the same
# compile. This checks what only the frankenphp binary can get wrong: the
# versions it reports, the Caddy modules it carries, what it links, and that
# it actually serves PHP.

BIN="${1:?usage: verify-frankenphp.sh <frankenphp> <frankenphp-version> <php-version>}"
FRANKENPHP_VERSION="${2:?}"
PHP_VERSION="${3:?}"
VARIANT="${4:-}"

fail() { echo "verify: $*" >&2; exit 1; }

[[ -x "${BIN}" ]] || fail "${BIN} is missing or not executable"

# --- Versions -------------------------------------------------------------
# Consumers label and pick builds by these, so both versions must be there.
# tr -d '\r': a Windows build answers in CRLF.
version="$("${BIN}" version | tr -d '\r')" || fail "frankenphp version does not run"
echo "verify: ${version}"
[[ "${version}" == *"FrankenPHP v${FRANKENPHP_VERSION} PHP ${PHP_VERSION} "* ]] ||
    fail "frankenphp version does not report FrankenPHP v${FRANKENPHP_VERSION} and PHP ${PHP_VERSION}"
"${BIN}" build-info >/dev/null || fail "frankenphp build-info does not run"

embedded="$("${BIN}" php-cli -r 'echo PHP_VERSION, " ", PHP_ZTS;' | tr -d '\r')" ||
    fail "frankenphp php-cli does not run"
[[ "${embedded}" == "${PHP_VERSION} 1" ]] ||
    fail "the embedded PHP is '${embedded}', expected '${PHP_VERSION} 1' (thread-safe)"

# --- Caddy modules --------------------------------------------------------
modules="$("${BIN}" list-modules | tr -d '\r')"
for module in frankenphp http.handlers.php http.handlers.mercure http.handlers.vulcain \
              http.encoders.br caddy.listeners.proxy_protocol; do
    grep -qx "${module}" <<<"${modules}" || fail "missing Caddy module ${module}"
done
case "${VARIANT}" in
    "") ;;
    mercure-redis)
        grep -qx "http.handlers.mercure.redis" <<<"${modules}" ||
            fail "the mercure-redis variant is missing opencure (http.handlers.mercure.redis)"
        ;;
    *) fail "unknown variant ${VARIANT}" ;;
esac
# No `exit` in the awk: quitting at the first match closes the pipe while tr is
# still writing, and pipefail turns that SIGPIPE into a failed build.
mercure="$("${BIN}" build-info | tr -d '\r' | awk '$2 == "github.com/dunglas/mercure" && !found {print $3; found = 1}')"
echo "verify: modules ok (mercure ${mercure:-unknown})"

# --- Linkage --------------------------------------------------------------
# Nothing but the OS: no package manager's libraries, and on Linux nothing at
# all, since the binary is static musl.
if command -v otool >/dev/null 2>&1; then
    bad="$(otool -L "${BIN}" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)' || true)"
else
    bad="$(readelf -d "${BIN}" 2>/dev/null | grep NEEDED || true)"
fi
if [[ -n "${bad}" ]]; then
    echo "verify: frankenphp links libraries outside the OS:" >&2
    sed 's/^/  /' <<<"${bad}" >&2
    fail "frankenphp is not self-contained"
fi

# --- Does it serve PHP ----------------------------------------------------
WORK="$(mktemp -d)"
server=""
cleanup() { [[ -n "${server}" ]] && kill "${server}" 2>/dev/null; rm -rf "${WORK}"; }
trap cleanup EXIT
echo '<?php echo "pv-", PHP_VERSION;' > "${WORK}/index.php"
port=$((20000 + RANDOM % 20000))
"${BIN}" php-server --listen "127.0.0.1:${port}" --root "${WORK}" >"${WORK}/server.log" 2>&1 &
server=$!
body=""
for _ in $(seq 1 30); do
    body="$(curl -fsS "http://127.0.0.1:${port}/" 2>/dev/null || true)"
    [[ -n "${body}" ]] && break
    sleep 1
done
if [[ "${body}" != "pv-${PHP_VERSION}" ]]; then
    sed 's/^/  /' "${WORK}/server.log" >&2
    fail "php-server did not serve PHP (got '${body}')"
fi
echo "verify: php-server serves PHP ${PHP_VERSION}"

echo "verify: ok"
