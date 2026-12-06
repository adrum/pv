#!/bin/bash
set -euo pipefail

# Build a static FrankenPHP for one PHP line on Windows x64 and package it as
# a pv artifact, the same shape as build-php.sh's FrankenPHP builds:
#
#   PV_FRANKENPHP_VERSION=1.14.1 ./build/build-frankenphp-windows.sh 8.4 windows-x86_64
#
# Output: dist/frankenphp-<version>[-<variant>]-php<php>-windows-x86_64.tar.gz
# plus .sha256 and .build sidecars.
#
# StaticPHP v3 builds it: its Windows FrankenPHP path links a thread-safe
# static PHP with Go for Windows and Clang from Visual Studio's LLVM
# component. v3 builds Windows for x64 only, so there is no windows-arm64
# FrankenPHP; pv installs this one there, where it runs under emulation.

PHP_LINE="${1:?usage: $0 <php-line> windows-x86_64}"
PLATFORM="${2:-windows-x86_64}"
[[ "${PLATFORM}" == windows-x86_64 ]] ||
    { echo "error: FrankenPHP for Windows is built for windows-x86_64 only, not ${PLATFORM}" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"

FRANKENPHP_VERSION="${PV_FRANKENPHP_VERSION:?PV_FRANKENPHP_VERSION is required}"
FRANKENPHP_VERSION="${FRANKENPHP_VERSION#v}"
FRANKENPHP_VARIANT="${PV_FRANKENPHP_VARIANT:-}"

# Short, because Windows builds trip over path lengths (see the NMAKE note in
# build-php-windows.sh). Logs are copied back into the repository for CI.
WORK="$(cygpath -u "${SystemDrive:-C:}")/pvf/${PHP_LINE}${FRANKENPHP_VARIANT:+-${FRANKENPHP_VARIANT}}"
LOG_COPY="${ROOT_DIR}/.spc-cache/${PHP_LINE}-frankenphp-${FRANKENPHP_VARIANT:+${FRANKENPHP_VARIANT}-}${PLATFORM}"
STAGE_DIR="${ROOT_DIR}/.build/${PHP_LINE}-frankenphp-${PLATFORM}"
keep_logs() {
    mkdir -p "${LOG_COPY}"
    [[ -d "${WORK}/log" ]] && cp -R "${WORK}/log" "${LOG_COPY}/" 2>/dev/null || true
    [[ -f "${WORK}/craft.yml" ]] && cp "${WORK}/craft.yml" "${LOG_COPY}/" 2>/dev/null || true
}
trap keep_logs EXIT

# --- Extensions -----------------------------------------------------------
# pv's runtime set, less what v3 does not build on Windows (ldap,
# password-argon2, pcntl, posix, sysvmsg, sysvsem, uuid) and FFI, which no
# FrankenPHP build carries.
EXTENSIONS="apcu,bcmath,bz2,calendar,ctype,curl,dom,exif,fileinfo,filter,ftp,gd,imagick,gettext,gmp,iconv,igbinary,intl,mbstring,mbregex,msgpack,mysqli,mysqlnd,opcache,openssl,pdo,pdo_mysql,pdo_pgsql,pgsql,phar,readline,redis,mongodb,session,shmop,simplexml,soap,sockets,sodium,sqlite3,pdo_sqlite,ssh2,sysvshm,tidy,tokenizer,xml,xmlreader,xmlwriter,xsl,yaml,zip,zlib"
PACKAGES="onig,libavif,nghttp2,brotli"
for ext in ${PV_STRIP_EXTENSIONS:+${PV_STRIP_EXTENSIONS//,/ }}; do
    EXTENSIONS="$(echo "${EXTENSIONS}" | tr ',' '\n' | grep -vx "${ext}" | paste -sd, -)"
done

# Extensions whose newest release does not build against 8.6, pinned as in
# build-php.sh.
CUSTOM_URLS=()
if [[ "${PHP_LINE}" == 8.6 ]]; then
    CUSTOM_URLS+=(
        "ext-apcu:https://github.com/krakjoe/apcu/archive/5f76aa6322da038885e4eeb2b59f9708a4266206.tar.gz"
        "ext-igbinary:https://github.com/igbinary/igbinary/archive/938c05d3eb953663b20f4bcc7ca5b4cafb249b52.tar.gz"
        "ext-msgpack:https://github.com/msgpack/msgpack-php/archive/4a6890850a9065f9a211951df4fc39c5a4c498ab.tar.gz"
        "ext-redis:https://pecl.php.net/get/redis-6.4.0RC2.tgz"
    )
fi

MODULES="--with github.com/dunglas/mercure/caddy --with github.com/dunglas/vulcain/caddy --with github.com/dunglas/caddy-cbrotli"
OPENCURE_VERSION="v0.2.0"
case "${FRANKENPHP_VARIANT}" in
    "") ;;
    mercure-redis) MODULES+=" --with github.com/adrum/opencure@${OPENCURE_VERSION}" ;;
    *) echo "error: unknown FrankenPHP variant ${FRANKENPHP_VARIANT}" >&2; exit 2 ;;
esac
export SPC_CMD_VAR_FRANKENPHP_XCADDY_MODULES="${MODULES}"

# --- StaticPHP v3 ---------------------------------------------------------
# Run from source with the runner's PHP (8.4+, which v3 needs), pinned to the
# 3.0.0 release commit. The self-contained spc-windows-x64.exe read nothing
# back from the commands whose output it captures (NuGet, Packagist and
# GitHub API lookups), so every build stopped resolving its sources.
SPC_VERSION="3.0.0"
SPC_COMMIT="af35a74747b41ef093d0b81f568786c74b515a72"
rm -rf "${WORK}"
mkdir -p "${WORK}"
cd "${WORK}"
git clone --quiet --depth 1 --branch "${SPC_VERSION}" https://github.com/crazywhalecc/static-php-cli.git spc-src
[[ "$(git -C spc-src rev-parse HEAD)" == "${SPC_COMMIT}" ]] ||
    { echo "error: static-php-cli ${SPC_VERSION} is not commit ${SPC_COMMIT}" >&2; exit 1; }
composer install --working-dir=spc-src --no-dev --no-interaction --prefer-dist --quiet

PYTHON=""
for candidate in python3 python py; do
    if "${candidate}" -c 'import sys' >/dev/null 2>&1; then
        PYTHON="${candidate}"
        break
    fi
done
PHP_TARGET="${PV_PHP_VERSION:-$("${PYTHON:?python is required}" "${SCRIPT_DIR}/resolve-php-version.py" "${PHP_LINE}")}"
URLS=("php-src:https://www.php.net/distributions/php-${PHP_TARGET}.tar.gz"
      "frankenphp:https://github.com/php/frankenphp/archive/refs/tags/v${FRANKENPHP_VERSION}.tar.gz"
      ${CUSTOM_URLS[@]+"${CUSTOM_URLS[@]}"})
{
    echo "php-version: \"${PHP_LINE}\""
    echo "extensions: \"${EXTENSIONS}\""
    echo "packages: \"${PACKAGES}\""
    echo "sapi: \"cli,frankenphp\""
    echo "clean-build: false"  # $WORK is new for every build
    echo "build-options:"
    echo "  enable-zts: true"
    echo "download-options:"
    echo "  parallel: 4"
    echo "  retry: 5"
    echo "  custom-url:"
    for entry in "${URLS[@]}"; do
        echo "    - \"${entry}\""
    done
    echo "craft-options:"
    echo "  doctor: true"
    echo "  download: true"
} > craft.yml
echo ">>> building FrankenPHP ${FRANKENPHP_VERSION}${FRANKENPHP_VARIANT:+ (${FRANKENPHP_VARIANT})} with PHP ${PHP_TARGET} for ${PLATFORM} with StaticPHP ${SPC_VERSION}"
sed 's/^/    /' craft.yml
# The Python PostgreSQL's meson build needs. v3 picks it by reading NuGet's
# index of python versions through a command whose output it captures, and
# on the runner that capture came back empty, so every build stopped with
# "Failed to get Python versions from the nuget index" before compiling.
# Download it here, pinned, and record it in v3's download cache the way v3
# would, so v3 takes it as already downloaded.
PY_WIN_VERSION="3.15.2"
mkdir -p downloads
curl -fsSL --retry 3 -o "downloads/python-win-${PY_WIN_VERSION}.zip" \
    "https://api.nuget.org/v3-flatcontainer/python/${PY_WIN_VERSION}/python.${PY_WIN_VERSION}.nupkg"
"${PYTHON:?python is required}" - "${PY_WIN_VERSION}" <<'PY'
import hashlib, json, os, sys, time
version = sys.argv[1]
name = f"python-win-{version}.zip"
path = os.path.join("downloads", ".cache.json")
cache = json.load(open(path)) if os.path.exists(path) else {}
with open(os.path.join("downloads", name), "rb") as f:
    sha1 = hashlib.sha1(f.read()).hexdigest()
url = f"https://api.nuget.org/v3-flatcontainer/python/{version}/python.{version}.nupkg"
cache["python-win"] = {
    "source": None,
    "binary": {
        "windows-x86_64": {
            "lock_type": "binary", "cache_type": "archive", "filename": name,
            "extract": "{pkg_root_path}/python-win", "hash": sha1, "time": int(time.time()),
            "version": version, "config": {"url": url, "version": version}, "downloader": "custom",
        }
    },
}
json.dump(cache, open(path, "w"))
PY

# From PowerShell, with Windows' own System32 first on PATH as on any
# Windows machine, so v3 gets the curl.exe and bsdtar it expects rather than
# Git's MinGW ones.
pwsh -NoProfile -NonInteractive -Command "\$ErrorActionPreference = 'Stop'; \$env:PATH = \"\$env:SystemRoot\\System32;\$env:PATH\"; & php .\\spc-src\\bin\\spc doctor --auto-fix; if (\$LASTEXITCODE) { exit \$LASTEXITCODE }; & php .\\spc-src\\bin\\spc craft craft.yml; exit \$LASTEXITCODE"

PHP_BIN="${WORK}/buildroot/bin/php.exe"
FRANKENPHP_BIN="${WORK}/buildroot/bin/frankenphp.exe"
[[ -f "${FRANKENPHP_BIN}" ]] || { echo "error: spc produced no frankenphp.exe" >&2; exit 1; }
PHP_VERSION="$("${PHP_BIN}" -r 'echo PHP_VERSION;' | tr -d '\r')"
[[ "${PHP_TARGET}" != *.*.* || "${PHP_VERSION}" == "${PHP_TARGET}" ]] ||
    { echo "error: asked for PHP ${PHP_TARGET} but built ${PHP_VERSION}" >&2; exit 1; }

# --- Package --------------------------------------------------------------
ARCHIVE_ROOT="frankenphp-${FRANKENPHP_VERSION}${FRANKENPHP_VARIANT:+-${FRANKENPHP_VARIANT}}-php${PHP_VERSION}-${PLATFORM}"
TARBALL="${ARCHIVE_ROOT}.tar.gz"
rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses" "${STAGE_DIR}/php-check/bin"
cp "${WORK}/buildroot/license"/*.txt "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses/"
cp -R "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses" "${STAGE_DIR}/php-check/licenses"
cp "${PHP_BIN}" "${STAGE_DIR}/php-check/bin/php.exe"
cp "${FRANKENPHP_BIN}" "${STAGE_DIR}/${ARCHIVE_ROOT}/frankenphp.exe"
cp "${WORK}/source/frankenphp/LICENSE" "${STAGE_DIR}/${ARCHIVE_ROOT}/LICENSE"
cat > "${STAGE_DIR}/${ARCHIVE_ROOT}/README.txt" <<EOF
FrankenPHP ${FRANKENPHP_VERSION} with PHP ${PHP_VERSION} for ${PLATFORM}, built by pv.

A single static frankenphp.exe: FrankenPHP's Caddy with the mercure, vulcain
and cbrotli modules, linked against a thread-safe PHP. Windows on Arm runs it
under x64 emulation.

LICENSE is FrankenPHP's. licenses/ holds PHP's and every statically linked
library's. Built from https://github.com/adrum/pv/tree/main/build.
EOF
if [[ "${FRANKENPHP_VARIANT}" == mercure-redis ]]; then
    curl -fsSL --retry 3 -o "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses/opencure-LICENSE.txt" \
        "https://raw.githubusercontent.com/adrum/opencure/${OPENCURE_VERSION}/LICENSE"
    cat >> "${STAGE_DIR}/${ARCHIVE_ROOT}/README.txt" <<EOF

This is the mercure-redis variant: it also includes opencure ${OPENCURE_VERSION}, a
Redis Streams transport for the Mercure hub (Caddy module
http.handlers.mercure.redis), licensed under the GNU Affero General Public
License v3.0 (licenses/opencure-LICENSE.txt); its source, exactly as built
here, is at https://github.com/adrum/opencure/tree/${OPENCURE_VERSION}
EOF
fi

"${SCRIPT_DIR}/verify-frankenphp.sh" "${STAGE_DIR}/${ARCHIVE_ROOT}/frankenphp.exe" \
    "${FRANKENPHP_VERSION}" "${PHP_VERSION}" "${FRANKENPHP_VARIANT}"

mkdir -p "${DIST_DIR}"
tar -czf "${DIST_DIR}/${TARBALL}" -C "${STAGE_DIR}" "${ARCHIVE_ROOT}"
(cd "${DIST_DIR}" && echo "$(sha256sum "${TARBALL}" | awk '{print $1}')  ${TARBALL}" > "${TARBALL}.sha256")
echo "pv build $(date -u +%Y-%m-%d)" > "${DIST_DIR}/${TARBALL}.build"
echo ">>> packaged ${TARBALL}"
