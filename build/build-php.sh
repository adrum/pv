#!/bin/bash
set -euo pipefail

# Build one relocatable PHP for one platform and package it as a pv artifact.
#
#   ./build/build-php.sh 8.4 [darwin-arm64]
#
# Output: dist/php-<full-version>-<platform>.tar.gz plus a .sha256 sidecar.
# The artifact is named by the *full* version (8.4.3) because that is what pv
# installs and pins by; the argument is a line (8.4) because that is what
# upstream publishes and what CI matrices are written against.

PHP_LINE="${1:-}"
PLATFORM="${2:-}"

if [[ -z "${PHP_LINE}" ]]; then
    echo "usage: $0 <php-line> [platform]   e.g. $0 8.4 darwin-arm64" >&2
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Windows is not built by the spc pipeline below. php.net's own x64 build is
# repackaged, except for lines with security backports, which php.net no
# longer builds; those, and every arm64 build, which php.net does not publish,
# are compiled from source with its builder.
if [[ "${PLATFORM}" == windows-* ]]; then
    # FrankenPHP is built with StaticPHP v3, which builds Windows for x64.
    if [[ -n "${PV_FRANKENPHP_VERSION:-}" ]]; then
        exec "${SCRIPT_DIR}/build-frankenphp-windows.sh" "${PHP_LINE}" "${PLATFORM}"
    fi
    if [[ "${PLATFORM}" == "windows-arm64" || -f "${SCRIPT_DIR}/backports/php-${PHP_LINE}.list" ]]; then
        exec "${SCRIPT_DIR}/build-php-windows.sh" "${PHP_LINE}" "${PLATFORM}"
    fi
    exec "${SCRIPT_DIR}/package-php-windows.sh" "${PHP_LINE}" "${PLATFORM}"
fi

if [[ -z "${PLATFORM}" ]]; then
    case "$(uname -s)-$(uname -m)" in
        Darwin-arm64)  PLATFORM="darwin-arm64" ;;
        Darwin-x86_64) PLATFORM="darwin-x86_64" ;;
        Linux-aarch64) PLATFORM="linux-arm64" ;;
        Linux-x86_64)  PLATFORM="linux-x86_64" ;;
        *) echo "error: cannot infer a platform from $(uname -s)-$(uname -m)" >&2; exit 1 ;;
    esac
fi

# Cross-compiling PHP to another architecture is not practical — configure and
# build assumptions break in ways that surface as unrelated compile errors.
# Every architecture gets a native runner.
HOST_ARCH="$(uname -m)"
case "${PLATFORM}" in
    *-arm64)  WANT_ARCH="arm64|aarch64" ;;
    *-x86_64) WANT_ARCH="x86_64|amd64" ;;
esac
if ! echo "${HOST_ARCH}" | grep -qE "^(${WANT_ARCH})$"; then
    echo "error: ${PLATFORM} needs a native ${WANT_ARCH} runner; this host is ${HOST_ARCH}" >&2
    exit 1
fi

# php-config, phpize and php.ini all bake in a prefix the build cannot know,
# because a relocatable tree does not have one until it is installed. They
# ship with this placeholder and `pv install` substitutes the real directory.
PV_PREFIX_PLACEHOLDER="@PV_PREFIX@"

SPC_DIR="${SPC_DIR:-${ROOT_DIR}/.spc-cache/${PHP_LINE}-${PLATFORM}}"
DIST_DIR="${ROOT_DIR}/dist"
STAGE_DIR="${ROOT_DIR}/.build/${PHP_LINE}-${PLATFORM}"

# --- The libc decision (Linux) -------------------------------------------
# spc defaults to a statically linked musl on Linux, and static musl has no
# dlopen: `--build-shared=xdebug` is refused outright ("Static musl libc does
# not implement dlopen"), and Xdebug cannot be linked statically either
# ("Extension [xdebug] does not support static build!"). There is therefore no
# static path to a PHP with a debugger, and a debugger is table stakes — so
# Linux builds link glibc.
#
# The trade is a glibc floor, 2.17: StaticPHP v3 targets that version
# whatever the build image.
#
# FrankenPHP (PV_FRANKENPHP_VERSION, below) is the exception: it loads no
# shared extensions, so it links static musl and runs on any Linux, as
# upstream's own static builds do.
if [[ "${PLATFORM}" == linux-* ]]; then
    if [[ -n "${PV_FRANKENPHP_VERSION:-}" ]]; then
        export SPC_LIBC="${SPC_LIBC:-musl}"
    else
        export SPC_LIBC="${SPC_LIBC:-glibc}"
    fi
    echo ">>> Linux libc: ${SPC_LIBC}"
fi

# --- Extension set --------------------------------------------------------
# This is the supported surface. A statically linked PHP cannot dlopen
# arbitrary extensions, so `pecl install <anything>` does not work against
# these builds and what is baked in here is what users get. See the README.
#
# Notes that cost real time:
#   - mbregex is its OWN spc extension, not a flag on mbstring. Adding the
#     oniguruma library alone leaves mbstring at --disable-mbregex, so
#     mb_split()/mb_ereg() are undefined at runtime — the build succeeds and
#     applications fail later on a common string helper.
#   - sqlsrv is absent because Microsoft's ODBC driver is dylib-only on macOS.
#   - pcov is absent for the same reason as xdebug: spc only builds it shared,
#     so listing it as a static extension hard-fails the build. Coverage comes
#     from xdebug.mode=coverage.
DEFAULT_EXTENSIONS="apcu,bcmath,bz2,calendar,ctype,curl,dom,exif,ffi,fileinfo,filter,ftp,gd,imagick,gettext,gmp,iconv,igbinary,intl,ldap,mbstring,mbregex,msgpack,mysqli,mysqlnd,opcache,openssl,password-argon2,pcntl,pdo,pdo_mysql,pdo_pgsql,pgsql,phar,posix,readline,redis,mongodb,session,shmop,simplexml,soap,sockets,sodium,sqlite3,pdo_sqlite,ssh2,sysvmsg,sysvsem,sysvshm,tidy,tokenizer,uuid,xml,xmlreader,xmlwriter,xsl,yaml,zip,zlib"
EXTENSIONS="${PHP_EXTENSIONS:-${DEFAULT_EXTENSIONS}}"

# Xdebug is shared-only, and shipped at lib/xdebug.so.
SHARED_EXTENSIONS="${PHP_SHARED_EXTENSIONS:-xdebug}"

# onig is what flips mbstring's configure to --enable-mbregex; libavif gives
# GD its AVIF codec (PHP 8.1+ only — stripped for older lines below).
#
# nghttp2 gives curl HTTP/2. Without it, Symfony's HttpClient::create() finds
# curl_version() missing CURL_VERSION_HTTP2 and falls back to its Amp client,
# whose stream-select loop polls once a second — every request stalls by up to
# a second even though curl was there and would have been instant. HTTP/3 is
# deliberately not added: the fallback check only looks for HTTP/2, and QUIC
# needs a much heavier ngtcp2/nghttp3 lift for no benefit here.
EXTRA_LIBS="${PHP_EXTRA_LIBS:-onig,libavif,nghttp2}"

# Xdebug, pinned. Left to itself spc resolves the newest Xdebug tag, which was
# a 3.6 alpha when 8.2-8.5 were found shipping it while Windows shipped
# xdebug.org's stable 3.5.3. Lines the current series dropped pin older below.
XDEBUG_URL="https://xdebug.org/files/xdebug-3.5.3.tgz"

# ssh2 is left to spc's newest release, except where a line needs an older
# one; those pin it below.
SSH2_URL=""

# Extension sources a line takes from somewhere other than spc's default, as
# "<spc source>:<url>". Every source any line overrides is also re-fetched by
# every line (CUSTOMIZABLE_SOURCES), or the shared download cache would hand
# one line's override to the next.
CUSTOM_SOURCES=()
CUSTOMIZABLE_SOURCES="apcu,igbinary,msgpack,redis,mongodb,libaom"

# Sources spc takes from a git branch, pinned to a release instead, as
# "<spc source>:<tag>:<repo>". spc builds libaom from aom's main branch, so
# a bad commit there breaks every build that fetches it (as one did on
# 2026-12-02), and a build is not reproducible. Every line re-fetches these
# too (they are in CUSTOMIZABLE_SOURCES), or a cached checkout of main would
# be used instead.
GIT_SOURCES=(
    "libaom:v3.15.3:https://aomedia.googlesource.com/aom"
)

strip_ext() {
    EXTENSIONS="$(echo "${EXTENSIONS}" | tr ',' '\n' | grep -v "^$1$" | paste -sd, -)"
}

# Per-line adjustments. Extensions enforce minimum PHP versions; stripping the
# offenders keeps an older line building instead of failing the whole wave.
case "${PHP_LINE}" in
    7.4)
        strip_ext opcache          # shared-only before 8.0; spc refuses to bundle it
        strip_ext mongodb          # spc pins mongodb 2.x, which needs PHP 8.1+
        strip_ext password-argon2  # argon2 detection cannot find spc's libargon2 before 8.1
        EXTRA_LIBS="${EXTRA_LIBS//,libavif/}"  # GD's --with-avif is 8.1+
        # Xdebug 3.2 dropped PHP 7.x and spc always resolves the newest
        # release, which is how 7.4 ends up with no debugger at all. A legacy
        # site is precisely where stepping through code still matters, so pin
        # the last 3.1 rather than ship without one.
        XDEBUG_URL="https://xdebug.org/files/xdebug-3.1.6.tgz"
        # Xdebug 3.1.6 declares `void xdebug_develop_minit();` and calls it
        # with two arguments. Legal under C17, where an empty parameter list
        # means "unspecified"; a hard error under C23, which redefines it as
        # (void). spc builds shared extensions through phpize, which runs the
        # system autoconf — and autoconf 2.72's AC_PROG_CC probes editions
        # newest-first, landing -std=gnu23 in the Makefile. Seeding the C23
        # probe as "no" makes it fall through to C11; pinning an explicit C11
        # flag stops a future compiler default from silently taking over.
        export SPC_EXTRA_PHP_VARS="${SPC_EXTRA_PHP_VARS:+${SPC_EXTRA_PHP_VARS} }ac_cv_prog_cc_c23=no ac_cv_prog_cc_c11=-std=gnu11"
        # ssh2 1.6 (November 2026) includes Zend/zend_attributes.h, which
        # PHP has only from 8.0, and spc always resolves the newest release.
        # 1.4.1 is the last that builds against 7.x.
        SSH2_URL="https://pecl.php.net/get/ssh2-1.4.1.tgz"
        ;;
    8.1)
        # Xdebug 3.5 supports 8.2-8.5 only, and spc always resolves the newest
        # release — currently a 3.6 alpha whose configure floor is 8.2. Pin the
        # last series that covers this line; 3.4.7 spans 7.4-8.5, so it is the
        # same pin 8.0 uses.
        XDEBUG_URL="https://xdebug.org/files/xdebug-3.4.7.tgz"
        # mongodb 2.6.0 raised its floor to PHP 8.2 ("Need a PHP version >=
        # 8.2.0" at configure), and spc resolves the newest release. 2.5.11 is
        # the last that supports 8.1.
        CUSTOM_SOURCES+=("mongodb:https://pecl.php.net/get/mongodb-2.5.11.tgz")
        ;;
    8.0)
        strip_ext mongodb
        strip_ext password-argon2
        EXTRA_LIBS="${EXTRA_LIBS//,libavif/}"
        # Xdebug 3.5 dropped 8.0, not 3.4 — pin the last 3.4.
        XDEBUG_URL="https://xdebug.org/files/xdebug-3.4.7.tgz"
        ;;
    8.6)
        # No stable Xdebug supports 8.6 yet: 3.5's configure stops at 8.5, and
        # 3.6, the series that adds 8.6, is still in alpha. Ship 8.6 without a
        # debugger rather than ship an alpha; restore it, pinned like the
        # default above, when 3.6 goes stable.
        # Bash, not grep -v: grep exits 1 when it removes every line, and
        # xdebug is often the only shared extension.
        SHARED_EXTENSIONS=",${SHARED_EXTENSIONS},"
        SHARED_EXTENSIONS="${SHARED_EXTENSIONS//,xdebug,/,}"
        SHARED_EXTENSIONS="${SHARED_EXTENSIONS#,}"
        SHARED_EXTENSIONS="${SHARED_EXTENSIONS%,}"
        XDEBUG_URL=""
        # The newest releases of these do not compile against 8.6, so 8.6
        # builds them from sources that do, each pinned so a build is
        # reproducible. Move each back to its PECL release once one ships:
        #   - APCu 5.1.28: XtOffsetOf and php_verror's params argument are
        #     gone. 5.1.29 was tagged and reverted; master has the fixes.
        #   - igbinary 3.2.17RC1: zval_dtor() and unserialize_callback_func
        #     (igbinary/igbinary#408, #419), fixed on master.
        #   - msgpack 3.0.1: PG(unserialize_callback_func) is a zend_string
        #     (msgpack/msgpack-php#185), fixed on master.
        #   - redis 6.3.0: zval_dtor(), INI_INT() and more (phpredis#2884,
        #     #2888, #2900), fixed in 6.4.0RC2.
        # imagick's breakage is only two removed aliases, so it is renamed in
        # place instead (patch_imagick_php86_aliases in spc-patches.sh).
        CUSTOM_SOURCES+=(
            "apcu:https://github.com/krakjoe/apcu/archive/5f76aa6322da038885e4eeb2b59f9708a4266206.tar.gz"
            "igbinary:https://github.com/igbinary/igbinary/archive/938c05d3eb953663b20f4bcc7ca5b4cafb249b52.tar.gz"
            "msgpack:https://github.com/msgpack/msgpack-php/archive/4a6890850a9065f9a211951df4fc39c5a4c498ab.tar.gz"
            "redis:https://pecl.php.net/get/redis-6.4.0RC2.tgz"
        )
        # spc 2.8.6 patches phpmicro's sources into php-src whether or not
        # micro is built, picking each patch's series for the line from 8.0
        # to 8.5. 8.6 is not in its list, and PHP reads the failed lookup as
        # index 0, so it applies the 8.0 series, which does not apply. Name
        # the files instead: macos_iconv_84 and disable_huge_page_84 apply to
        # 8.6 as they are, and both change configure for every SAPI. Leave
        # out cli_checks, which only teaches cli-only checks to accept micro,
        # a SAPI pv does not build, and whose 8.5 series no longer applies.
        case "${PLATFORM}" in
            darwin-*) export SPC_MICRO_PATCHES="macos_iconv_84" ;;
            linux-*)  export SPC_MICRO_PATCHES="disable_huge_page_84" ;;
        esac
        # 8.6's configure rejects libtool's --with-pic, which spc's Linux
        # configure line ends with: "The Libtool --with-pic/--without-pic
        # configure option is obsolete. Use --enable-pic/--disable-pic
        # instead." spc's own line otherwise, as its env.ini leaves a value
        # already in the environment alone.
        if [[ "${PLATFORM}" == linux-* ]]; then
            export SPC_CMD_PREFIX_PHP_CONFIGURE="./configure --prefix= --with-valgrind=no --disable-shared --enable-static --disable-all --disable-phpdbg --enable-pic"
        fi
        ;;
esac

# PV_PHP_CONFIGURE and PV_MICRO_PATCHES, when set (even to nothing), replace
# spc's configure line and phpmicro patch list for this build, whatever the
# line-specific choices above. For testing a build workaround in isolation.
if [[ -n "${PV_PHP_CONFIGURE+set}" ]]; then
    export SPC_CMD_PREFIX_PHP_CONFIGURE="${PV_PHP_CONFIGURE}"
fi
if [[ -n "${PV_MICRO_PATCHES+set}" ]]; then
    export SPC_MICRO_PATCHES="${PV_MICRO_PATCHES}"
fi

# PV_STRIP_EXTENSIONS=a,b drops extensions from this build: for narrowing
# down a build that compiles but misbehaves, one extension at a time.
for ext in ${PV_STRIP_EXTENSIONS:+${PV_STRIP_EXTENSIONS//,/ }}; do
    strip_ext "${ext}"
done

# --- FrankenPHP -----------------------------------------------------------
# PV_FRANKENPHP_VERSION=<x.y.z> builds a static FrankenPHP for this PHP line
# instead of the php/php-fpm runtime: the same extensions and patches, but
# thread-safe (FrankenPHP runs PHP in threads, so it links a ZTS libphp), and
# packaged as a single frankenphp binary. spc runs xcaddy itself, with the
# Caddy modules in its env.ini: mercure, vulcain and cbrotli. A runtime build
# is a separate compile; a ZTS php-fpm would cost every fpm user speed and
# NTS-only vendor extensions for FrankenPHP's sake.
FRANKENPHP_VERSION="${PV_FRANKENPHP_VERSION:-}"
FRANKENPHP_URL=""
if [[ -n "${FRANKENPHP_VERSION}" ]]; then
    FRANKENPHP_VERSION="${FRANKENPHP_VERSION#v}"
    export FRANKENPHP_VERSION
    FRANKENPHP_URL="https://github.com/php/frankenphp/archive/refs/tags/v${FRANKENPHP_VERSION}.tar.gz"
    # brotli backs caddy-cbrotli; watcher backs FrankenPHP's file watcher.
    EXTRA_LIBS="${EXTRA_LIBS:+${EXTRA_LIBS},}brotli,watcher"
    # Xdebug ships with the runtimes; a debugger is php-fpm's job here.
    SHARED_EXTENSIONS=""
    XDEBUG_URL=""
    # No FFI. spc builds it with --enable-zend-signals, which overrides the
    # --disable-zend-signals a ZTS build gets, and FrankenPHP refuses to
    # start under Zend Signals ("recompile PHP with --disable-zend-signals").
    # On Linux it could not work anyway: static musl has no dlopen.
    strip_ext ffi
    SPC_DIR="${SPC_DIR%-"${PLATFORM}"}-frankenphp-${PLATFORM}"
    STAGE_DIR="${STAGE_DIR}-frankenphp"
fi

# PV_FRANKENPHP_VARIANT picks extra Caddy modules. Each variant is its own
# artifact, frankenphp-<version>-<variant>-php<php>-<platform>.tar.gz, so the
# standard build carries nothing it does not need, and no AGPL code:
#   mercure-redis  opencure (github.com/adrum/opencure, AGPL-3.0), a Redis
#                  Streams transport so several Mercure hubs share updates
#                  and history. Pinned by tag, like every other source.
FRANKENPHP_VARIANT="${PV_FRANKENPHP_VARIANT:-}"
FRANKENPHP_MODULES="--with github.com/dunglas/mercure/caddy --with github.com/dunglas/vulcain/caddy --with github.com/dunglas/caddy-cbrotli"
OPENCURE_VERSION="v0.2.0"
case "${FRANKENPHP_VARIANT}" in
    "") ;;
    mercure-redis)
        [[ -n "${FRANKENPHP_VERSION}" ]] || { echo "error: PV_FRANKENPHP_VARIANT needs PV_FRANKENPHP_VERSION" >&2; exit 2; }
        FRANKENPHP_MODULES+=" --with github.com/adrum/opencure@${OPENCURE_VERSION}"
        SPC_DIR="${SPC_DIR%-"${PLATFORM}"}-${FRANKENPHP_VARIANT}-${PLATFORM}"
        STAGE_DIR="${STAGE_DIR}-${FRANKENPHP_VARIANT}"
        ;;
    *) echo "error: unknown FrankenPHP variant ${FRANKENPHP_VARIANT}" >&2; exit 2 ;;
esac
# spc's env.ini leaves a value already in the environment alone. Written out
# here so a variant adds to the standard set rather than replacing it.
if [[ -n "${FRANKENPHP_VERSION}" ]]; then
    export SPC_CMD_VAR_FRANKENPHP_XCADDY_MODULES="${FRANKENPHP_MODULES}"
fi

# --- StaticPHP v3 ---------------------------------------------------------
# v3 names an extension's source ext-<name>; v2 used the bare name for PECL
# extensions. Everything pv pins is passed through under the v3 name.
spc3_source() {
    case "$1" in
        php-src|frankenphp|ext-*) echo "$1" ;;
        *) echo "ext-$1" ;;
    esac
}

# One `spc craft`: doctor, download and build, from the same inputs the v2
# path passes as flags. The craft file is written fresh for every build.
build_with_spc3() {
    local sapi="cli,fpm" zts=false target="" urls=() ignore entry
    # pv's 8.6 configure line and phpmicro patch choice work around v2 not
    # knowing 8.6. v3 does, so they are left to it unless deliberately set.
    [[ -n "${PV_PHP_CONFIGURE+set}" ]] || unset SPC_CMD_PREFIX_PHP_CONFIGURE
    [[ -n "${PV_MICRO_PATCHES+set}" ]] || unset SPC_MICRO_PATCHES
    if [[ -n "${FRANKENPHP_VERSION}" ]]; then
        sapi="cli,frankenphp"
        zts=true
    fi
    # Linux: FrankenPHP links static musl, as on v2; the runtimes link glibc,
    # which v3 targets at 2.17 so they run on any distribution from the last
    # decade instead of only on ones as new as the build image.
    if [[ "${PLATFORM}" == linux-* ]]; then
        local arch="${PLATFORM#linux-}"
        [[ "${arch}" == arm64 ]] && arch=aarch64
        if [[ "${SPC_LIBC}" == musl ]]; then
            target="${arch}-linux-musl"
        else
            target="${arch}-linux-gnu.2.17"
            # Functions newer than the glibc a build targets have to be
            # reported missing: PHP's configure falls back from a failed link
            # test to "the header declares it", and the headers do. 8.6's
            # epoll_pwait2 (glibc 2.35) then failed the final link; PHP falls
            # back to epoll_wait without it.
            export ac_cv_func_epoll_pwait2=no ac_cv_have_decl_epoll_pwait2=no
        fi
        export SPC_TARGET="${target}"
    fi
    # macOS: v3 links with -dead_strip, which removes every function nothing
    # in the binary calls, including the ones only extensions call, so
    # lib/xdebug.so failed to load (php_combined_lcg not found).
    # -export_dynamic keeps the binary's global symbols through it.
    if [[ "${PLATFORM}" == darwin-* && -n "${SHARED_EXTENSIONS}" ]]; then
        export SPC_DEFAULT_LDFLAGS="-Wl,-dead_strip -Wl,-export_dynamic"
    fi
    # v3 patches 7.4, 8.0 and 8.1 with its own copy of a fix Debian's
    # backport series also carries; the post-extract hook takes v3's out
    # first (build/spc3/, from v3 3.0.0, so it matches what v3 applied).
    #
    # They also predate OpenSSL 4, which made structures such as
    # ASN1_OCTET_STRING opaque that their ext/openssl reads directly, and v3
    # builds OpenSSL 4. They get OpenSSL 3.5, the LTS line (supported to 2030).
    local openssl_url=""
    case "${PHP_LINE}" in
        7.4|8.0|8.1)
            if [[ -n "${PV_BACKPORTS:-}" ]]; then
                export PV_SPC3_REVERT="${SCRIPT_DIR}/spc3/php2shell_${PHP_LINE//./}.patch"
            fi
            openssl_url="https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz"
            ;;
    esac
    # Before 8.4, ext/pgsql and ext/pdo_pgsql find libpq's functions with
    # link tests against -lpq alone, and a static libpq also needs
    # libpgcommon and libpgport, so every test fails. v3 rewrites only the
    # PQlibVersion test; 7.4 stopped at its PQprepare test, and 8.0 to 8.3
    # quietly lost the features behind the rest (multibyte support, 64-bit
    # large objects). The functions are there, so tell configure: a cached
    # "yes" runs each test's found-action, defines included.
    if [[ "$(printf '%s\n8.4\n' "${PHP_LINE}" | sort -V | head -1)" != "8.4" ]]; then
        local fn
        for fn in PQlibVersion PQclientEncoding PQcmdTuples PQescapeByteaConn PQescapeLiteral \
                  PQescapeString PQescapeStringConn PQexecParams PQexecPrepared PQfreemem PQftable \
                  PQgetCopyData PQoidValue PQparameterStatus PQprepare PQprotocolVersion \
                  PQputCopyData PQresultErrorField PQsendPrepare PQsendQueryParams \
                  PQsendQueryPrepared PQsetErrorVerbosity PQsetnonblocking PQtransactionStatus \
                  PQunescapeBytea lo_create lo_import_with_oid lo_truncate lo_truncate64 \
                  pg_encoding_to_char; do
            export "ac_cv_lib_pq_${fn}=yes"
        done
    fi
    # The exact release, never "newest in the line".
    if [[ "${PHP_TARGET}" == *.*.* ]]; then
        urls+=("php-src:https://www.php.net/distributions/php-${PHP_TARGET}.tar.gz")
    fi
    [[ -n "${XDEBUG_URL}" ]] && urls+=("ext-xdebug:${XDEBUG_URL}")
    [[ -n "${SSH2_URL}" ]] && urls+=("ext-ssh2:${SSH2_URL}")
    [[ -n "${FRANKENPHP_URL}" ]] && urls+=("frankenphp:${FRANKENPHP_URL}")
    [[ -n "${openssl_url}" ]] && urls+=("openssl:${openssl_url}")
    for entry in ${CUSTOM_SOURCES[@]+"${CUSTOM_SOURCES[@]}"}; do
        urls+=("$(spc3_source "${entry%%:*}"):${entry#*:}")
    done
    ignore="php-src,ext-xdebug,ext-ssh2${FRANKENPHP_URL:+,frankenphp}${openssl_url:+,openssl}"
    for entry in ${CUSTOMIZABLE_SOURCES//,/ }; do
        [[ "${entry}" == libaom ]] && continue  # v3 takes libaom releases, not git
        ignore+=",$(spc3_source "${entry}")"
    done

    {
        echo "php-version: \"${PHP_LINE}\""
        echo "extensions: \"${EXTENSIONS}\""
        echo "shared-extensions: \"${SHARED_EXTENSIONS}\""
        echo "packages: \"${EXTRA_LIBS}\""
        echo "sapi: \"${sapi}\""
        echo "clean-build: true"
        echo "build-options:"
        echo "  enable-zts: ${zts}"
        echo "download-options:"
        echo "  parallel: 4"
        echo "  retry: 5"
        echo "  ignore-cache: \"${ignore}\""
        echo "  custom-url:"
        for entry in ${urls[@]+"${urls[@]}"}; do
            echo "    - \"${entry}\""
        done
        echo "craft-options:"
        echo "  doctor: true"
        echo "  download: true"
    } > "${SPC_DIR}/craft.yml"
    echo ">>> building PHP ${PHP_TARGET} with StaticPHP ${SPC_VERSION}${target:+ for ${target}}: ${EXTENSIONS}"
    sed 's/^/    /' "${SPC_DIR}/craft.yml"
    spc craft "${SPC_DIR}/craft.yml"
}

# --- spc ------------------------------------------------------------------
# Pinned, by version and sha256. v2, because the v3 alphas ship broken
# source-URL resolvers for libiconv and php-src, which fail late and look like
# network problems. 2.8.6 is v2's nightly, which every workaround here was
# made against and which has no release of its own: the nightly URL is
# overwritten in place, so the exact binaries are mirrored to this repo's
# `tools` release, and a new one is adopted by uploading it there and
# changing these lines. That also makes the spc in a build part of what
# build/plan.py fingerprints, so changing it rebuilds what it builds.
#
# PV_SPC=3 builds with StaticPHP v3 instead, which pv is moving to: it has
# versioned stable releases, so it is pinned straight from its own download
# host, and it builds Linux against an old glibc. Its path is the `spc craft`
# branch below; everything before and after the build is shared.
#
# Runtimes build with v3: it passed every check on every platform, Xdebug
# and the end-of-life lines' backports included, and gives Linux a glibc 2.17
# floor. The one exception is 7.4 and 8.0 on Intel macOS, below.
#
# FrankenPHP builds use v3 too: v2's FrankenPHP for PHP 8.6 segfaults at
# startup on linux-x86_64 (in musl's sigaddset, from Go's cgo signal setup,
# on a thread with no TLS), and v3's does not. Except on Intel macOS, where
# v3's FrankenPHP link fails: the list of symbols it exports, parsed from nm
# output, comes out with names missing their first few characters
# ("andshake" for a handshake symbol), a different set every build. v2
# builds it there.
if [[ -n "${FRANKENPHP_VERSION}" ]]; then
    if [[ "${PLATFORM}" == darwin-x86_64 ]]; then
        SPC_MAJOR="${PV_SPC:-2}"
    else
        SPC_MAJOR="${PV_SPC:-3}"
    fi
elif [[ "${PLATFORM}" == darwin-x86_64 && ( "${PHP_LINE}" == 7.4 || "${PHP_LINE}" == 8.0 ) ]]; then
    # v3's 7.4 and 8.0 for Intel macOS crash during startup, in
    # zend_string_concat2 with the top half of its frame pointer gone; 8.1
    # and newer run there, and 7.4 and 8.0 run everywhere else.
    SPC_MAJOR="${PV_SPC:-2}"
else
    SPC_MAJOR="${PV_SPC:-3}"
fi
case "${PLATFORM}" in
    darwin-arm64)  SPC_ASSET="macos-aarch64" ;;
    darwin-x86_64) SPC_ASSET="macos-x86_64" ;;
    linux-arm64)   SPC_ASSET="linux-aarch64" ;;
    linux-x86_64)  SPC_ASSET="linux-x86_64" ;;
    *) echo "error: unsupported platform ${PLATFORM}" >&2; exit 1 ;;
esac
case "${SPC_MAJOR}:${SPC_ASSET}" in
    2:macos-aarch64) SPC_SHA256="9eba2e6e0d1aebabd6ff8efc6711dd0bad335ba41e29ce36e06ea5a6c5d57731" ;;
    2:macos-x86_64)  SPC_SHA256="07ff81f18cbb34f24ca2ba95f5c0554d407b9fd782dd9081b25b1250160ab0f5" ;;
    2:linux-aarch64) SPC_SHA256="26f483093b97da2925e4e993036c59509eab28656346b505d2d0a11271faae99" ;;
    2:linux-x86_64)  SPC_SHA256="c138f3e4a68479597e11ca14d5209346c54758ccd09005e7a6a6f1e63b7f9f71" ;;
    3:macos-aarch64) SPC_SHA256="d39b42d317578b31e7de4ff3ec42df4394d3da4d3ee1f2b89988010237d0229e" ;;
    3:macos-x86_64)  SPC_SHA256="50a4d1dc834cfefd6dfbd9b26feed6bb02beff8760a0788366f93b7cfdf5eb97" ;;
    3:linux-aarch64) SPC_SHA256="7ba824bba20dd8baf9646a14c9bca7369cfa1a624e6f0aba010dff24820517d9" ;;
    3:linux-x86_64)  SPC_SHA256="9ca644f4a8e739c63a6f1ccdd135dd3600168315911fec23df84065937f04041" ;;
    *) echo "error: PV_SPC must be 2 or 3, not ${SPC_MAJOR}" >&2; exit 2 ;;
esac
if [[ "${SPC_MAJOR}" == 3 ]]; then
    SPC_VERSION="3.0.0"
    SPC_URL="${PV_SPC_BASE:-https://dl.static-php.dev/v3/spc-bin}/${SPC_VERSION}/spc-${SPC_ASSET}"
else
    SPC_VERSION="2.8.6"
    SPC_URL="${PV_SPC_BASE:-https://github.com/adrum/pv/releases/download/tools}/spc-${SPC_VERSION}-${SPC_ASSET}"
fi

_maybe_sudo() { if [[ "$(id -u)" -eq 0 ]]; then "$@"; else sudo "$@"; fi; }
install_spc() {
    local tmp
    tmp="$(mktemp)"
    curl -fsSL --retry 3 -o "${tmp}" "${SPC_URL}" || { echo "error: could not download ${SPC_URL}" >&2; exit 1; }
    local actual
    actual="$(shasum -a 256 "${tmp}" | awk '{print $1}')"
    if [[ "${actual}" != "${SPC_SHA256}" ]]; then
        echo "error: ${SPC_URL} does not match its pinned sha256 (got ${actual})" >&2
        exit 1
    fi
    _maybe_sudo mkdir -p /usr/local/bin
    _maybe_sudo install -m 0755 "${tmp}" /usr/local/bin/spc
    rm -f "${tmp}"
}
if [[ "$(shasum -a 256 "$(command -v spc 2>/dev/null || echo /nonexistent)" 2>/dev/null | awk '{print $1}')" != "${SPC_SHA256}" ]]; then
    echo ">>> installing spc ${SPC_VERSION} (v${SPC_MAJOR})"
    install_spc
fi

# PV_DOWNLOAD_CACHE: a download directory shared by every line built for this
# platform, which CI keeps between waves. Library and extension sources are
# the same for every line, and so are the pre-built archives the darwin layer
# rebuilds from source, so one wave's downloads serve the next. What differs
# per line, php-src and Xdebug, is always fetched afresh and pruned after.
#
# v3 builds keep their own downloads: v3 records absolute extraction paths in
# its download metadata, so a cache shared between builds sent one build's
# tools into another's directory (8.3's zig into 8.6's pkgroot, leaving 8.3
# without a compiler).
mkdir -p "${SPC_DIR}"
if [[ -n "${PV_DOWNLOAD_CACHE:-}" && "${SPC_MAJOR}" == 3 ]]; then
    echo ">>> StaticPHP v3 downloads into its own build directory, not the shared cache"
    rm -rf "${SPC_DIR}/downloads"
    mkdir -p "${SPC_DIR}/downloads"
elif [[ -n "${PV_DOWNLOAD_CACHE:-}" ]]; then
    mkdir -p "${PV_DOWNLOAD_CACHE}"
    rm -rf "${SPC_DIR}/downloads"
    ln -s "${PV_DOWNLOAD_CACHE}" "${SPC_DIR}/downloads"
else
    mkdir -p "${SPC_DIR}/downloads"
fi
cd "${SPC_DIR}"

# spc resolves several sources through the GitHub API, which rate-limits
# unauthenticated requests to 60/hr per IP. Parallel matrix jobs blow past that
# and get a 403 that reads like a missing file.
if [[ -z "${GITHUB_TOKEN:-}" ]]; then
    echo ">>> warning: GITHUB_TOKEN unset — spc's GitHub API calls may hit the" >&2
    echo "    60/hr unauthenticated rate limit and fail as a confusing 403." >&2
fi

# Ask for a specific patch rather than "newest in the line", skipping releases
# younger than a day: that window is when a yanked or compromised release gets
# picked up, and waiting it out costs nothing.
# PV_PHP_VERSION, when set, is the release the wave was planned for, so the
# build and its recorded fingerprint cannot disagree about it.
PHP_TARGET="${PV_PHP_VERSION:-$(python3 "${SCRIPT_DIR}/resolve-php-version.py" "${PHP_LINE}")}"
echo ">>> resolving sources for PHP ${PHP_TARGET}"
# php-src, Xdebug, ssh2 and every CUSTOMIZABLE_SOURCES entry are always
# re-fetched: spc treats any cached copy
# as satisfying the request, so a download cache filled by another line would
# silently build that line's php-src, or its pinned Xdebug or ssh2, into this
# one.
# v3 downloads during `spc craft`, from the craft.yml written below.
if [[ "${SPC_MAJOR}" == 2 ]]; then
attempts=0
until spc download ${FRANKENPHP_URL:+frankenphp} \
    --with-php="${PHP_TARGET}" \
    --for-extensions="${EXTENSIONS}${SHARED_EXTENSIONS:+,${SHARED_EXTENSIONS}}" \
    ${EXTRA_LIBS:+--for-libs="${EXTRA_LIBS}"} \
    ${XDEBUG_URL:+--custom-url="xdebug:${XDEBUG_URL}"} \
    ${SSH2_URL:+--custom-url="ext-ssh2:${SSH2_URL}"} \
    ${FRANKENPHP_URL:+--custom-url="frankenphp:${FRANKENPHP_URL}"} \
    ${CUSTOM_SOURCES[@]+"${CUSTOM_SOURCES[@]/#/--custom-url=}"} \
    "${GIT_SOURCES[@]/#/--custom-git=}" \
    --ignore-cache-sources="php-src,xdebug,ext-ssh2,${CUSTOMIZABLE_SOURCES}${FRANKENPHP_URL:+,frankenphp}"
do
    attempts=$((attempts + 1))
    if [[ "${attempts}" -ge 4 ]]; then
        echo "error: spc download failed after ${attempts} attempts" >&2
        exit 1
    fi
    echo ">>> spc download failed (attempt ${attempts}); retrying in 10s"
    sleep 10
done

# musl, only when actually linking it. Installed here, from a mirror and by
# pinned hash, so spc doctor's own fixer — which knows only musl.libc.org, a
# single unmirrored host that is regularly unreachable from CI — never runs.
if [[ "${PLATFORM}" == linux-* && "${SPC_LIBC:-}" != "glibc" ]]; then
    "${SCRIPT_DIR}/install-musl.sh"
fi

if [[ "${PLATFORM}" == linux-* && "$(id -u)" -ne 0 ]]; then
    sudo -E spc doctor --auto-fix
    sudo chown -R "$(id -u):$(id -g)" "${SPC_DIR}" ${PV_DOWNLOAD_CACHE:+"${PV_DOWNLOAD_CACHE}"}
else
    spc doctor --auto-fix
fi
fi

# End-of-life lines carry security backports, fetched fresh and checked against
# the reviewed list before anything is built from them. The post-extract hook
# applies them; it is armed for every line that has a list.
BACKPORTS_DIR="${SPC_DIR}/backports"
"${SCRIPT_DIR}/fetch-backports.sh" "${PHP_LINE}" "${PHP_TARGET}" "${BACKPORTS_DIR}"
if [[ -f "${BACKPORTS_DIR}/apply.txt" ]]; then
    export PV_BACKPORTS="${BACKPORTS_DIR}/apply.txt"
fi

# The hook needs a pristine php-src, and a build tree restored from an earlier
# wave carries that wave's, edits and leftovers included: on 2026-10-25 the
# macOS 7.4 and 8.0 jobs failed in the hook on a restored tree and passed on a
# fresh one. spc extracts php-src again for every build anyway.
rm -rf "${SPC_DIR}/source/php-src"

# Most of the patch layer is macOS-specific: it repackages pre-built libraries
# whose darwin .txz archives arrive corrupt, and passes arm64 flags. Linux uses
# spc's native prebuilts, where the darwin-keyed names and flags would misfire.
#
# The 7.4/8.0 php-src hook is the exception. ATTRIBUTE_UNUSED being removed,
# xmlErrorPtr becoming const, and ICU needing C++17 are php-src-versus-library
# problems that exist on any platform building against a modern libxml2 and
# ICU — 7.4 fails on Ubuntu with the same `expected ';', ',' or ')' before
# 'ATTRIBUTE_UNUSED'` it fails with on macOS. The patch functions are plain
# sed and grep with nothing arch-specific in them, so the hook runs everywhere.
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/spc-patches.sh"
# v3 fetches its own libraries and needs none of the darwin repackaging; the
# php-src hook goes through SPC_CMD_PREFIX_PHP_BUILDCONF, which v3 still runs.
case "${SPC_MAJOR}:${PLATFORM}" in
    2:darwin-*) apply_all_spc_patches ;;
    *)          arm_legacy_php_buildconf_hook ;;
esac

# The CLI is built either way: a FrankenPHP build verifies its extensions
# through it.
if [[ "${SPC_MAJOR}" == 3 ]]; then
    build_with_spc3
else
SAPI_FLAGS=(--build-cli --build-fpm)
if [[ -n "${FRANKENPHP_VERSION}" ]]; then
    SAPI_FLAGS=(--build-cli --enable-zts --build-frankenphp)
    echo ">>> installing Go and xcaddy for FrankenPHP"
    spc install-pkg go-xcaddy
fi

echo ">>> building PHP ${PHP_TARGET} with: ${EXTENSIONS}"
spc build "${EXTENSIONS}" "${SAPI_FLAGS[@]}" --rebuild \
    ${EXTRA_LIBS:+--with-libs="${EXTRA_LIBS}"} \
    ${SHARED_EXTENSIONS:+--build-shared="${SHARED_EXTENSIONS}"}
fi

# Keep the shared download cache the same whichever line ran last: php-src and
# Xdebug are per line, and fetched afresh every build anyway.
if [[ -n "${PV_DOWNLOAD_CACHE:-}" ]]; then
    rm -rf "${PV_DOWNLOAD_CACHE}"/php-[0-9]*.tar.* "${PV_DOWNLOAD_CACHE}"/*xdebug* "${PV_DOWNLOAD_CACHE}"/*ssh2* \
           "${PV_DOWNLOAD_CACHE}"/*frankenphp*
fi

PHP_BIN="${SPC_DIR}/buildroot/bin/php"
FPM_BIN="${SPC_DIR}/buildroot/bin/php-fpm"
[[ -x "${PHP_BIN}" ]] || { echo "error: spc build produced no php binary" >&2; exit 1; }

PHP_VERSION="$("${PHP_BIN}" -r 'echo PHP_VERSION;')"
echo ">>> built PHP ${PHP_VERSION}"

# PHP_TARGET is the bare line only when the release feed was unreachable.
if [[ "${PHP_TARGET}" == *.*.* && "${PHP_VERSION}" != "${PHP_TARGET}" ]]; then
    echo "error: asked for PHP ${PHP_TARGET} but built ${PHP_VERSION}" >&2
    exit 1
fi

# A security backport keeps the version number, so nothing downstream can tell
# a patched build from one where the post-extract hook never ran. Check the
# tree that was compiled.
if [[ -n "${PV_BACKPORTS:-}" ]]; then
    marker="${SPC_DIR}/source/php-src/.pv-backports"
    if ! diff -q <(xargs -n1 basename < "${PV_BACKPORTS}") "${marker}" >/dev/null 2>&1; then
        echo "error: PHP ${PHP_VERSION} was not built with every reviewed backport;" \
             "the post-extract hook did not record them all in ${marker}" >&2
        exit 1
    fi
    # The record says what the hook did; the newest patch, which nothing later
    # in the series edits over, shows it is in the tree that was compiled.
    newest="$(tail -1 "${PV_BACKPORTS}")"
    if ! (cd "${SPC_DIR}/source/php-src" && patch -p1 -R -f -s --dry-run < "${newest}" >/dev/null 2>&1); then
        echo "error: PHP ${PHP_VERSION} was built without $(basename "${newest}")" >&2
        exit 1
    fi
    echo ">>> confirmed $(wc -l < "${marker}" | tr -d ' ') backports ($(cut -d' ' -f3 "${BACKPORTS_DIR}/revision.txt")) are in the built source"
fi

# --- Package FrankenPHP ---------------------------------------------------
# A FrankenPHP build ships one binary, named for both versions it carries.
# It is built for the same PHP release as the runtime in the same wave, so it
# installs beside that runtime as its bin/frankenphp:
#   frankenphp-1.14.0-php8.4.28-darwin-arm64.tar.gz
# The CLI php from the same compile is verified first: it is the same libphp
# with the same extensions, and verify-php.sh already knows how to check them.
if [[ -n "${FRANKENPHP_VERSION}" ]]; then
    FRANKENPHP_BIN="${SPC_DIR}/buildroot/bin/frankenphp"
    [[ -x "${FRANKENPHP_BIN}" ]] || { echo "error: spc build produced no frankenphp binary" >&2; exit 1; }

    ARCHIVE_ROOT="frankenphp-${FRANKENPHP_VERSION}${FRANKENPHP_VARIANT:+-${FRANKENPHP_VARIANT}}-php${PHP_VERSION}-${PLATFORM}"
    TARBALL="${ARCHIVE_ROOT}.tar.gz"
    rm -rf "${STAGE_DIR}"
    mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses" "${STAGE_DIR}/php-check/bin"

    cp "${SPC_DIR}/buildroot/license"/*.txt "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses/"
    cp -R "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses" "${STAGE_DIR}/php-check/licenses"
    cp "${PHP_BIN}" "${STAGE_DIR}/php-check/bin/php"
    "${SCRIPT_DIR}/verify-php.sh" "${STAGE_DIR}/php-check" "${EXTENSIONS}"
    rm -rf "${STAGE_DIR}/php-check"

    cp "${FRANKENPHP_BIN}" "${STAGE_DIR}/${ARCHIVE_ROOT}/frankenphp"
    cp "${SPC_DIR}/source/frankenphp/LICENSE" "${STAGE_DIR}/${ARCHIVE_ROOT}/LICENSE"
    cat > "${STAGE_DIR}/${ARCHIVE_ROOT}/README.txt" <<EOF
FrankenPHP ${FRANKENPHP_VERSION} with PHP ${PHP_VERSION} for ${PLATFORM}, built by pv.

A single static binary: FrankenPHP's Caddy with the mercure, vulcain and
cbrotli modules, linked against a thread-safe PHP carrying the same
extensions as pv's PHP ${PHP_LINE} runtime, minus Xdebug and FFI.

LICENSE is FrankenPHP's. licenses/ holds PHP's and every statically linked
library's. Built from https://github.com/adrum/pv/tree/main/build.
EOF
    if [[ "${FRANKENPHP_VARIANT}" == "mercure-redis" ]]; then
        # AGPL-3.0: the binary has to travel with opencure's license and a
        # pointer to the exact source it was built from.
        curl -fsSL --retry 3 -o "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses/opencure-LICENSE.txt" \
            "https://raw.githubusercontent.com/adrum/opencure/${OPENCURE_VERSION}/LICENSE"
        cat >> "${STAGE_DIR}/${ARCHIVE_ROOT}/README.txt" <<EOF

This is the mercure-redis variant: it also includes opencure ${OPENCURE_VERSION}, a
Redis Streams transport for the Mercure hub (Caddy module
http.handlers.mercure.redis). opencure is licensed under the GNU Affero
General Public License v3.0 (licenses/opencure-LICENSE.txt); its source,
exactly as built here, is at
https://github.com/adrum/opencure/tree/${OPENCURE_VERSION}
EOF
    fi

    "${SCRIPT_DIR}/verify-frankenphp.sh" "${STAGE_DIR}/${ARCHIVE_ROOT}/frankenphp" \
        "${FRANKENPHP_VERSION}" "${PHP_VERSION}" "${FRANKENPHP_VARIANT}"

    mkdir -p "${DIST_DIR}"
    tar -czf "${DIST_DIR}/${TARBALL}" -C "${STAGE_DIR}" "${ARCHIVE_ROOT}"
    (cd "${DIST_DIR}" && shasum -a 256 "${TARBALL}" > "${TARBALL}.sha256")
    echo "pv build $(date -u +%Y-%m-%d)" > "${DIST_DIR}/${TARBALL}.build"
    echo ">>> packaged ${TARBALL}"
    exit 0
fi

# --- Package --------------------------------------------------------------
# The tarball wraps everything in one top-level directory: pv extracts with the
# first component stripped, so a flat archive lands its files in the wrong
# place.
ARCHIVE_ROOT="php-${PHP_VERSION}-${PLATFORM}"
TARBALL="${ARCHIVE_ROOT}.tar.gz"
rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/bin" "${STAGE_DIR}/${ARCHIVE_ROOT}/etc"

cp "${PHP_BIN}" "${STAGE_DIR}/${ARCHIVE_ROOT}/bin/php"
[[ -x "${FPM_BIN}" ]] && cp "${FPM_BIN}" "${STAGE_DIR}/${ARCHIVE_ROOT}/bin/php-fpm"
for helper in php-config phpize; do
    [[ -f "${SPC_DIR}/buildroot/bin/${helper}" ]] &&
        cp "${SPC_DIR}/buildroot/bin/${helper}" "${STAGE_DIR}/${ARCHIVE_ROOT}/bin/${helper}"
done

if [[ -n "${SHARED_EXTENSIONS}" ]]; then
    mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/lib"
    for ext in ${SHARED_EXTENSIONS//,/ }; do
        so="$(find "${SPC_DIR}/buildroot" -name "${ext}.so" -print -quit)"
        [[ -n "${so}" ]] || { echo "error: shared extension ${ext}.so not built" >&2; exit 1; }
        cp "${so}" "${STAGE_DIR}/${ARCHIVE_ROOT}/lib/${ext}.so"
    done
fi

# A sane default ini, and nothing more opinionated than that.
#
# xdebug.mode is deliberately off rather than debug: with mode=debug every
# request tries to reach a debug client and logs a warning when none is
# listening. XDEBUG_MODE=<mode> in the environment enables it for a single
# invocation, and Xdebug honors that over any ini value.
EXTENSION_SUFFIX="$("${STAGE_DIR}/${ARCHIVE_ROOT}/bin/php-config" --extension-dir 2>/dev/null || echo "/lib/php/extensions")"
mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}${EXTENSION_SUFFIX}"

mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/etc/conf.d"
cat > "${STAGE_DIR}/${ARCHIVE_ROOT}/etc/conf.d/.keep" <<'EOF'
; Drop .ini files here to enable extensions you build yourself.
; pv points PHP_INI_SCAN_DIR at this directory.
EOF
cat > "${STAGE_DIR}/${ARCHIVE_ROOT}/etc/php.ini" <<EOF
; pv default php.ini for PHP ${PHP_VERSION}
;
; PHP compiles in a fixed search path for php.ini that a relocatable tree
; cannot satisfy, so pv points PHPRC at this file when it runs php. Without
; that, nothing in here applies — which is exactly how it shipped once.
extension_dir = "${PV_PREFIX_PLACEHOLDER}${EXTENSION_SUFFIX}"
memory_limit = 512M
max_execution_time = 300
upload_max_filesize = 100M
post_max_size = 100M
date.timezone = UTC

xdebug.mode = off
xdebug.start_with_request = trigger
EOF

# --- Headers and build system, so extensions can be compiled --------------
# php-config and phpize are useless without the headers they hand a compiler,
# and they bake their prefix in at build time — so a shipped php-config points
# at a directory that exists only on the build host. Ship the headers, and
# rewrite the prefix to a placeholder that `pv install` replaces with wherever
# the tree actually lands. This is what makes PIE and pecl work against these
# builds: PHP here can dlopen (that is how lib/xdebug.so loads), so the only
# thing missing was the plumbing.
if [[ -d "${SPC_DIR}/buildroot/include/php" ]]; then
    mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/include"
    cp -R "${SPC_DIR}/buildroot/include/php" "${STAGE_DIR}/${ARCHIVE_ROOT}/include/php"
fi
if [[ -d "${SPC_DIR}/buildroot/lib/php/build" ]]; then
    mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/lib/php"
    cp -R "${SPC_DIR}/buildroot/lib/php/build" "${STAGE_DIR}/${ARCHIVE_ROOT}/lib/php/build"
fi
# Where a freshly built extension should land.
mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/lib/php/extensions"

for helper in php-config phpize; do
    target="${STAGE_DIR}/${ARCHIVE_ROOT}/bin/${helper}"
    [[ -f "${target}" ]] || continue
    sed -i.bak "s|${SPC_DIR}/buildroot|${PV_PREFIX_PLACEHOLDER}|g" "${target}"
    # The scratch OpenSSL prefix leaks into php-config's library flags too.
    sed -i.bak "s|${SPC_DIR}/[^\"' ]*|${PV_PREFIX_PLACEHOLDER}|g" "${target}"
    # extension_dir is absolute from the filesystem root rather than relative
    # to the prefix, so it needs its own rewrite.
    sed -i.bak "s|extension_dir=\\([\"']\\)/lib/php/extensions|extension_dir=\\1${PV_PREFIX_PLACEHOLDER}/lib/php/extensions|" "${target}"
    rm -f "${target}.bak"
done

# --- Third-party licenses -------------------------------------------------
# This tarball is a binary distribution of PHP and roughly fifty statically
# linked libraries, several of which require their license text to accompany
# the binary. spc collects them during the build; shipping bin/ without them
# would be a licensing failure, not a packaging detail.
LICENSE_SRC="${SPC_DIR}/buildroot/license"
if [[ -d "${LICENSE_SRC}" ]]; then
    mkdir -p "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses"
    cp "${LICENSE_SRC}"/*.txt "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses/" 2>/dev/null || true
    cat > "${STAGE_DIR}/${ARCHIVE_ROOT}/licenses/README.txt" <<EOF
PHP ${PHP_VERSION} for ${PLATFORM}, built with static-php-cli.

This build statically links the libraries whose licenses are in this
directory, and includes PHP itself (see src_php-src_0.txt). Several are
LGPL — notably gmp, gettext, libiconv, libheif and libde265 — which places
conditions on distributing them inside a statically linked binary.

The build is reproducible from the scripts at
https://github.com/adrum/pv/tree/main/build, which pin every source.
EOF
else
    echo "error: ${LICENSE_SRC} does not exist — refusing to ship a binary" \
         "distribution without its third-party licenses" >&2
    exit 1
fi

# Symlinks do not survive every extraction path and produce confusing partial
# installs, so the tree is plain files only.
find "${STAGE_DIR}/${ARCHIVE_ROOT}" -type l -delete

"${SCRIPT_DIR}/verify-php.sh" "${STAGE_DIR}/${ARCHIVE_ROOT}" "${EXTENSIONS}"

mkdir -p "${DIST_DIR}"
tar -czf "${DIST_DIR}/${TARBALL}" -C "${STAGE_DIR}" "${ARCHIVE_ROOT}"
(cd "${DIST_DIR}" && shasum -a 256 "${TARBALL}" > "${TARBALL}.sha256")
# Which build of this version it is, for the manifest's `build` field: a
# rebuild keeps the version, so this is how pv tells it apart.
BUILD="pv build $(date -u +%Y-%m-%d)"
if [[ -n "${PV_BACKPORTS:-}" ]]; then
    BUILD+=", with deb.sury.org backports $(cut -d' ' -f3 "${BACKPORTS_DIR}/revision.txt")"
fi
echo "${BUILD}" > "${DIST_DIR}/${TARBALL}.build"

echo "built dist/${TARBALL} ($(du -h "${DIST_DIR}/${TARBALL}" | awk '{print $1}'))"
