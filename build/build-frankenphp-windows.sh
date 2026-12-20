#!/bin/bash
set -euo pipefail

# Build FrankenPHP for one PHP line on Windows x64 and package it as a pv
# artifact, named like build-php.sh's FrankenPHP builds:
#
#   PV_FRANKENPHP_VERSION=1.14.1 ./build/build-frankenphp-windows.sh 8.4 windows-x86_64
#
# Output: dist/frankenphp-<version>[-<variant>]-php<php>-windows-x86_64.tar.gz
# plus .sha256 and .build sidecars.
#
# Upstream FrankenPHP's own Windows recipe (.github/workflows/windows.yaml):
# php.net's thread-safe build and its devel pack for the exact PHP release,
# brotli and pthreads from vcpkg at FrankenPHP's pinned baseline, the watcher
# library, and `go build` with Visual Studio's Clang. The result is
# frankenphp.exe beside php8ts.dll and php.net's other DLLs, not one static
# binary. Built for x64 only: Windows on Arm installs this build and runs it
# under emulation.
#
# Run on a GitHub Windows runner, which carries Visual Studio with its LLVM
# component, vcpkg and Go (set up by the workflow).

PHP_LINE="${1:?usage: $0 <php-line> windows-x86_64}"
PLATFORM="${2:-windows-x86_64}"
[[ "${PLATFORM}" == windows-x86_64 ]] ||
    { echo "error: FrankenPHP for Windows is built for windows-x86_64 only, not ${PLATFORM}" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/cached-download.sh"

fail() { echo "error: $*" >&2; exit 1; }

FRANKENPHP_VERSION="${PV_FRANKENPHP_VERSION:?PV_FRANKENPHP_VERSION is required}"
FRANKENPHP_VERSION="${FRANKENPHP_VERSION#v}"
FRANKENPHP_VARIANT="${PV_FRANKENPHP_VARIANT:-}"
OPENCURE_VERSION="v0.2.0"
WATCHER_VERSION="0.14.5"
case "${FRANKENPHP_VARIANT}" in
    ""|mercure-redis) ;;
    *) fail "unknown FrankenPHP variant ${FRANKENPHP_VARIANT}" ;;
esac

PYTHON=""
for candidate in python3 python py; do
    if "${candidate}" -c 'import sys' >/dev/null 2>&1; then
        PYTHON="${candidate}"
        break
    fi
done
[[ -n "${PYTHON}" ]] || fail "python is required"

# Short, because Windows builds trip over path lengths (see the NMAKE note in
# build-php-windows.sh).
WORK="$(cygpath -u "${SystemDrive:-C:}")/pvf/${PHP_LINE}${FRANKENPHP_VARIANT:+-${FRANKENPHP_VARIANT}}"
STAGE_DIR="${ROOT_DIR}/.build/${PHP_LINE}-frankenphp-${PLATFORM}"
rm -rf "${WORK}"
mkdir -p "${WORK}"
w() { cygpath -w "$1"; }

# --- PHP: php.net's thread-safe build and devel pack ------------------------
# From the release feed, verified against the sha256 it carries, for the
# exact release the wave planned (PV_PHP_VERSION).
curl -fsSL --retry 3 -o "${WORK}/releases.json" https://windows.php.net/downloads/releases/releases.json
IFS=$' \t\r' read -r PHP_VERSION PHP_ZIP PHP_ZIP_SHA256 DEVEL_ZIP DEVEL_SHA256 < <("${PYTHON}" - "$(w "${WORK}/releases.json")" "${PHP_LINE}" <<'PY'
import json, re, sys
feed = json.load(open(sys.argv[1]))
line = feed.get(sys.argv[2]) or {}
ts = [v for k, v in line.items() if re.fullmatch(r"ts-v[cs]\d+-x64", k) and isinstance(v, dict)]
if len(ts) != 1:
    sys.exit(f"the feed has no single thread-safe x64 build of PHP {sys.argv[2]}")
zip_, devel = ts[0].get("zip") or {}, ts[0].get("devel_pack") or {}
print(line.get("version", ""), zip_.get("path", ""), zip_.get("sha256", ""),
      devel.get("path", ""), devel.get("sha256", ""))
PY
)
[[ "${PHP_ZIP_SHA256}" =~ ^[0-9a-f]{64}$ && "${DEVEL_SHA256}" =~ ^[0-9a-f]{64}$ ]] ||
    fail "the feed publishes no sha256 for ${PHP_ZIP} or ${DEVEL_ZIP}"
if [[ -n "${PV_PHP_VERSION:-}" && "${PV_PHP_VERSION}" != "${PHP_VERSION}" ]]; then
    fail "the wave planned PHP ${PV_PHP_VERSION}, but php.net's feed has ${PHP_VERSION}"
fi
BASE="https://downloads.php.net/~windows/releases"
cached_download "${BASE}/${PHP_ZIP}" "${WORK}/php.zip" "${PHP_ZIP_SHA256}" || fail "could not fetch ${PHP_ZIP}"
cached_download "${BASE}/${DEVEL_ZIP}" "${WORK}/devel.zip" "${DEVEL_SHA256}" || fail "could not fetch ${DEVEL_ZIP}"
OUT="${WORK}/out"
mkdir -p "${OUT}" "${WORK}/devel"
# Python's zipfile: the runner's Git Bash has no unzip.
for pair in "php.zip:out" "devel.zip:devel"; do
    "${PYTHON}" -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' \
        "$(w "${WORK}/${pair%%:*}")" "$(w "${WORK}/${pair##*:}")"
done
DEVEL="$(find "${WORK}/devel" -mindepth 1 -maxdepth 1 -type d | head -1)"
[[ -f "${OUT}/php8ts.dll" && -d "${DEVEL}/include" ]] || fail "${PHP_ZIP} or ${DEVEL_ZIP} is not laid out as expected"

# Clang, as upstream builds with it: Visual Studio's 64-bit LLVM, wherever
# vswhere says this runner's Visual Studio is, or the standalone LLVM.
LLVM=""
VSWHERE="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
if [[ -x "${VSWHERE}" ]]; then
    found="$("${VSWHERE}" -latest -products '*' -find 'VC\Tools\Llvm\x64\bin\clang.exe' 2>/dev/null | tr -d '\r' | head -1)"
    [[ -n "${found}" ]] && LLVM="$(dirname "$(cygpath -u "${found}")")"
fi
if [[ -z "${LLVM}" && -x "/c/Program Files/LLVM/bin/clang.exe" ]]; then
    LLVM="/c/Program Files/LLVM/bin"
fi
[[ -n "${LLVM}" && -x "${LLVM}/clang.exe" && -x "${LLVM}/llvm-ar.exe" && -x "${LLVM}/llvm-nm.exe" ]] ||
    fail "no Clang on this runner: neither Visual Studio's LLVM component nor C:\\Program Files\\LLVM"
echo ">>> clang: $(w "${LLVM}/clang.exe")"
# Visual Studio 2026 (vs18) packs ship the CLI objects inside php8embed.lib
# as link-time-codegen bitcode, which lld cannot read and whose index claims
# CRT symbols. FrankenPHP needs only php_embed.obj from it; drop the rest, as
# upstream does.
EMBED_LIB="$(find "${OUT}" "${DEVEL}" -iname php8embed.lib | head -1)"
[[ -n "${EMBED_LIB}" ]] || fail "no php8embed.lib in ${PHP_ZIP} or ${DEVEL_ZIP}"
members="$("${LLVM}/llvm-ar.exe" t "$(w "${EMBED_LIB}")" | tr -d '\r' | grep -E '\\sapi\\cli\\.*\.obj$' || true)"
if [[ -n "${members}" ]]; then
    mapfile -t member_list <<<"${members}"
    "${LLVM}/llvm-ar.exe" d "$(w "${EMBED_LIB}")" "${member_list[@]}"
fi

# --- FrankenPHP source and its native dependencies --------------------------
# Cloned rather than unpacked from the release tarball: the tarball holds
# symlinks (testdata/), which tar cannot create on Windows; git, as upstream
# checks it out, stores them as plain files.
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "v${FRANKENPHP_VERSION}" \
    https://github.com/php/frankenphp.git "${WORK}/frankenphp"
SRC="${WORK}/frankenphp"

# FrankenPHP defines the TSRM cache pointer (_tsrm_ls_cache) itself, for packs
# whose php_embed.obj leaves it undefined. Packs whose php_embed.obj does
# define it fail at link with a duplicate symbol, so keep only one.
if "${LLVM}/llvm-nm.exe" --defined-only "$(w "${EMBED_LIB}")" 2>/dev/null | tr -d '\r' |
    grep -qE '^[0-9a-fA-F]+ [A-Z] _?_tsrm_ls_cache$'; then
    grep -q '^TSRMLS_MAIN_CACHE_DEFINE()$' "${SRC}/frankenphp.c" ||
        fail "frankenphp.c no longer defines the TSRM cache the way this script expects"
    sed -i 's/^TSRMLS_MAIN_CACHE_DEFINE()$//' "${SRC}/frankenphp.c"
    echo ">>> php8embed.lib defines _tsrm_ls_cache; using its definition"
fi

# vcpkg at the baseline FrankenPHP pins: the runner's copy lags behind it.
baseline="$("${PYTHON}" -c 'import json,sys; print(json.load(open(sys.argv[1]))["builtin-baseline"])' "$(w "${SRC}/vcpkg.json")" | tr -d '\r')"
VCPKG_ROOT_U="$(cygpath -u "${VCPKG_INSTALLATION_ROOT:?the runner has no vcpkg}")"
git -C "${VCPKG_ROOT_U}" fetch --quiet origin "${baseline}"
git -C "${VCPKG_ROOT_U}" checkout --quiet "${baseline}"
(cd "${VCPKG_ROOT_U}" && cmd //c bootstrap-vcpkg.bat -disableMetrics >/dev/null)
(cd "${SRC}" && "${VCPKG_ROOT_U}/vcpkg.exe" install --triplet x64-windows)
VCPKG_OUT="${SRC}/vcpkg_installed/x64-windows"

WATCHER_TAR="x86_64-pc-windows-msvc.tar"
curl -fsSL --retry 3 -o "${WORK}/${WATCHER_TAR}" \
    "https://github.com/e-dant/watcher/releases/download/${WATCHER_VERSION}/${WATCHER_TAR}"
curl -fsSL --retry 3 -o "${WORK}/${WATCHER_TAR}.sha256sum" \
    "https://github.com/e-dant/watcher/releases/download/${WATCHER_VERSION}/${WATCHER_TAR}.sha256sum"
[[ "$(sha256sum "${WORK}/${WATCHER_TAR}" | awk '{print $1}')" == "$(awk '{print $1}' "${WORK}/${WATCHER_TAR}.sha256sum")" ]] ||
    fail "${WATCHER_TAR} does not match its published sha256"
tar -xf "${WORK}/${WATCHER_TAR}" -C "${WORK}"
WATCHER="${WORK}/x86_64-pc-windows-msvc"

# --- Caddy modules ----------------------------------------------------------
# FrankenPHP's Caddy package brings mercure and cbrotli in by build tag; add
# vulcain, which pv's other builds carry, and opencure for the variant.
CMD_DIR="${SRC}/caddy/frankenphp"
{
    echo "package main"
    echo
    echo "import ("
    echo "	_ \"github.com/dunglas/vulcain/caddy\""
    if [[ "${FRANKENPHP_VARIANT}" == mercure-redis ]]; then
        echo "	_ \"github.com/adrum/opencure\""
    fi
    echo ")"
} > "${CMD_DIR}/pv_modules.go"
vulcain="$(awk '$1 == "github.com/dunglas/vulcain/caddy" {print $2; exit}' "${SRC}/caddy/go.mod")"
(cd "${CMD_DIR}" && go get "github.com/dunglas/vulcain/caddy@${vulcain:-latest}")
if [[ "${FRANKENPHP_VARIANT}" == mercure-redis ]]; then
    (cd "${CMD_DIR}" && go get "github.com/adrum/opencure@${OPENCURE_VERSION}")
fi

# --- Build ------------------------------------------------------------------
fw() { w "$1" | tr '\\' '/'; }
D="$(fw "${DEVEL}")"
export CGO_ENABLED=1 CC=clang CXX=clang++
# Strawberry Perl first: the runner's pkg-config, which caddy-cbrotli's cgo
# calls, is Strawberry's pkg-config.bat, which re-runs itself with the
# first perl on PATH, and from Git Bash that was Git's ("Can't find
# C:\Strawberry\perl\bin\pkg-config.bat on PATH").
PATH="/c/Strawberry/perl/bin:${LLVM}:$(cygpath -u "${VCPKG_OUT}/bin"):${WATCHER}:${OUT}:${PATH}"
export PATH
PKG_CONFIG_PATH="$(w "${VCPKG_OUT}/lib/pkgconfig")"
export PKG_CONFIG_PATH
CGO_CFLAGS="-DFRANKENPHP_VERSION=${FRANKENPHP_VERSION} -I$(fw "${VCPKG_OUT}/include") -I$(fw "${WATCHER}") -I${D}/include -I${D}/include/main -I${D}/include/TSRM -I${D}/include/Zend -I${D}/include/ext"
export CGO_CFLAGS
CGO_LDFLAGS="-L$(fw "${VCPKG_OUT}/lib") -lbrotlienc -L$(fw "${WATCHER}") -llibwatcher-c -L$(fw "$(dirname "${EMBED_LIB}")") -L$(fw "${OUT}") -L${D}/lib -lphp8ts -lphp8embed"
export CGO_LDFLAGS
TAGS="nobadger,nomysql,nopgx,deprecated_topic,deprecated_claim"
LDFLAGS="-extldflags=-fuse-ld=lld -X 'github.com/caddyserver/caddy/v2.CustomVersion=FrankenPHP v${FRANKENPHP_VERSION} PHP ${PHP_VERSION} Caddy' -X 'github.com/caddyserver/caddy/v2.CustomBinaryName=frankenphp' -X 'github.com/caddyserver/caddy/v2/modules/caddyhttp.ServerHeader=FrankenPHP Caddy'"
echo ">>> building FrankenPHP ${FRANKENPHP_VERSION}${FRANKENPHP_VARIANT:+ (${FRANKENPHP_VARIANT})} with PHP ${PHP_VERSION} for ${PLATFORM}"
(cd "${CMD_DIR}" && go build -tags "${TAGS}" -ldflags "${LDFLAGS}" -o frankenphp.exe .)

# --- Package ----------------------------------------------------------------
cp "${CMD_DIR}/frankenphp.exe" "${OUT}/"
cp "${WATCHER}/libwatcher-c.dll" "${OUT}/"
for dll in brotlienc brotlidec brotlicommon pthreadVC3; do
    cp "${VCPKG_OUT}/bin/${dll}.dll" "${OUT}/"
done

ARCHIVE_ROOT="frankenphp-${FRANKENPHP_VERSION}${FRANKENPHP_VARIANT:+-${FRANKENPHP_VARIANT}}-php${PHP_VERSION}-${PLATFORM}"
TARBALL="${ARCHIVE_ROOT}.tar.gz"
# The tarball holds one folder, frankenphp\, which pv installs as
# versions\<version>\frankenphp\: frankenphp.exe has to sit beside the
# thread-safe php8ts.dll, its DLLs and its own ext\, none of which can share
# the version's bin\ (that holds the non-thread-safe PHP, and on Windows on
# Arm, arm64 DLLs this x64 build cannot load). pv 0.4.0, which expects
# frankenphp.exe at the top, refuses this layout rather than installing it
# broken.
rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}"
FP_DIR="${STAGE_DIR}/${ARCHIVE_ROOT}/frankenphp"
cp -R "${OUT}" "${FP_DIR}"
# php.net's other SAPIs and build files: FrankenPHP is the SAPI here.
rm -rf "${FP_DIR:?}/dev"
rm -f "${FP_DIR}"/{php,php-cgi,php-win,phpdbg,deplister}.exe "${FP_DIR}"/php8{phpdbg,apache2_4}.dll \
    "${FP_DIR}"/php8embed.lib "${FP_DIR}"/{phar.phar.bat,pharcommand.phar} \
    "${FP_DIR}"/php.ini-{development,production} "${FP_DIR}"/{news.txt,README.md}
mkdir -p "${FP_DIR}/licenses"
cp "${SRC}/LICENSE" "${FP_DIR}/licenses/frankenphp-LICENSE.txt"
for notice in license.txt readme-redist-bins.txt; do
    [[ -f "${FP_DIR}/${notice}" ]] && mv "${FP_DIR}/${notice}" "${FP_DIR}/licenses/${notice}"
done
[[ -f "${FP_DIR}/licenses/license.txt" ]] ||
    fail "${PHP_ZIP} carries no license.txt — refusing to ship a binary distribution without it"

# The Visual C++ runtime beside frankenphp.exe, which a stock Windows lacks:
# see windows/vcruntime.py. x64 on Windows on Arm too, since it runs this x64
# build under emulation.
"${PYTHON}" -I "${SCRIPT_DIR}/windows/vcruntime.py" copy x64 "$(w "${FP_DIR}")"
"${PYTHON}" -I "${SCRIPT_DIR}/windows/vcruntime.py" check "$(w "${FP_DIR}")"

# The extensions the runtime's etc\php.ini enables (package-php-windows.sh),
# as php.net's thread-safe DLLs, less FFI, which no pv FrankenPHP carries.
# Named php.ini because both of FrankenPHP's SAPIs fall back to it beside
# frankenphp.exe: php-server (frankenphp) after php-frankenphp.ini, php-cli
# (cli) after php-cli.ini. pv also points PHPRC at it when it runs FrankenPHP,
# and replaces the placeholder with the version's directory on install.
WANTED="bz2 curl fileinfo ftp gd gettext gmp intl ldap mbstring exif mysqli openssl pdo_mysql pdo_pgsql pdo_sqlite pgsql shmop soap sockets sodium sqlite3 sysvshm tidy xsl zip"
ENABLED=()
for ext in ${WANTED}; do
    [[ -f "${FP_DIR}/ext/php_${ext}.dll" ]] && ENABLED+=("${ext}")
done
{
    cat <<EOF
; pv php.ini for FrankenPHP ${FRANKENPHP_VERSION} with PHP ${PHP_VERSION}
;
; FrankenPHP reads this file, not etc\\php.ini: its PHP is thread-safe and
; loads only the thread-safe extensions in frankenphp\\ext.
extension_dir = "@PV_PREFIX@\\frankenphp\\ext"
memory_limit = 512M
max_execution_time = 300
upload_max_filesize = 100M
post_max_size = 100M
date.timezone = UTC

EOF
    for ext in "${ENABLED[@]}"; do
        echo "extension=${ext}"
    done
    [[ -f "${FP_DIR}/ext/php_opcache.dll" ]] && echo "zend_extension=opcache"
} > "${FP_DIR}/php.ini"

cat > "${FP_DIR}/README-pv.txt" <<EOF
FrankenPHP ${FRANKENPHP_VERSION} with PHP ${PHP_VERSION} for ${PLATFORM}, built by pv.

frankenphp.exe, built the way upstream FrankenPHP builds its Windows release,
beside php.net's thread-safe PHP ${PHP_VERSION} (${PHP_ZIP}, sha256
${PHP_ZIP_SHA256}), its extensions in ext\\, and the DLLs it loads: brotli
and pthreads from vcpkg, libwatcher-c, and Microsoft's Visual C++ runtime,
deployed app-locally as its redistribution terms allow. Caddy modules: mercure, vulcain
and cbrotli. Windows on Arm runs it under x64 emulation.

php.ini, beside frankenphp.exe, is the php.ini FrankenPHP reads. Licenses
are in licenses\\. Built from https://github.com/adrum/pv/tree/main/build.
EOF
if [[ "${FRANKENPHP_VARIANT}" == mercure-redis ]]; then
    curl -fsSL --retry 3 -o "${FP_DIR}/licenses/opencure-LICENSE.txt" \
        "https://raw.githubusercontent.com/adrum/opencure/${OPENCURE_VERSION}/LICENSE"
    cat >> "${FP_DIR}/README-pv.txt" <<EOF

This is the mercure-redis variant: it also includes opencure ${OPENCURE_VERSION}, a
Redis Streams transport for the Mercure hub (Caddy module
http.handlers.mercure.redis), licensed under the GNU Affero General Public
License v3.0 (licenses\\opencure-LICENSE.txt); its source, exactly as built
here, is at https://github.com/adrum/opencure/tree/${OPENCURE_VERSION}
EOF
fi

# Verify as pv runs it: PHPRC at the ini, its placeholder filled in.
VERIFY_INI="${WORK}/php.ini"
sed "s|@PV_PREFIX@\\\\frankenphp|$(w "${FP_DIR}" | sed 's/\\/\\\\/g')|" \
    "${FP_DIR}/php.ini" > "${VERIFY_INI}"
PHPRC="$(w "${VERIFY_INI}")"
export PHPRC
# php-cli takes a script or -r, nothing else (no -m).
if ! loaded="$("${FP_DIR}/frankenphp.exe" php-cli -r 'echo implode("\n", get_loaded_extensions());' 2>&1 | tr -d '\r')"; then
    sed 's/^/  /' <<<"${loaded}" >&2
    fail "frankenphp php-cli does not run with php.ini"
fi
if grep -qiE 'warning|unable to load|error' <<<"${loaded}"; then
    sed 's/^/  /' <<<"${loaded}" >&2
    fail "an extension in php.ini does not load"
fi
for ext in "${ENABLED[@]}"; do
    grep -qix "${ext}" <<<"${loaded}" || fail "php.ini enables ${ext} but it is not loaded"
done
echo ">>> php.ini loads ${#ENABLED[@]} extensions"

"${SCRIPT_DIR}/verify-frankenphp.sh" "${FP_DIR}/frankenphp.exe" \
    "${FRANKENPHP_VERSION}" "${PHP_VERSION}" "${FRANKENPHP_VARIANT}"
unset PHPRC

mkdir -p "${DIST_DIR}"
tar -czf "${DIST_DIR}/${TARBALL}" -C "${STAGE_DIR}" "${ARCHIVE_ROOT}"
(cd "${DIST_DIR}" && echo "$(sha256sum "${TARBALL}" | awk '{print $1}')  ${TARBALL}" > "${TARBALL}.sha256")
echo "pv build $(date -u +%Y-%m-%d), with php.net build ${PHP_ZIP%.zip}" > "${DIST_DIR}/${TARBALL}.build"
echo ">>> packaged ${TARBALL}"
