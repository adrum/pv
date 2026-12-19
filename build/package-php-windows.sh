#!/bin/bash
set -euo pipefail

# Package the official PHP for Windows as a pv artifact.
#
#   ./build/package-php-windows.sh 8.4 [windows-x86_64]
#
# Output: dist/php-<full-version>-windows-x86_64.tar.gz plus a .sha256 sidecar.
#
# Nothing is compiled here. PHP for Windows is built by php.net with MSVC, in
# an environment that cannot be reproduced with a configure flag, and spc has
# no Windows path that covers this extension set. So this redistributes the
# build php.net publishes: the non-thread-safe x64 zip, fetched from the
# release feed, verified against the sha256 that feed carries, and laid out
# the way pv expects a version tree to look.
#
# It runs anywhere bash, curl, unzip and python do. On Windows it also runs
# the packaged php.exe, which is the only check that proves the tree works —
# so that is where CI runs it.

PHP_LINE="${1:-}"
PLATFORM="${2:-windows-x86_64}"

if [[ -z "${PHP_LINE}" ]]; then
    echo "usage: $0 <php-line> [platform]   e.g. $0 8.4 windows-x86_64" >&2
    exit 2
fi
# php.net publishes x86 and x64. There is no official arm64 build, so arm64
# only ever packages a zip build-php-windows.sh compiled (PV_WINDOWS_ZIP).
case "${PLATFORM}" in
    windows-x86_64) ;;
    windows-arm64)
        if [[ -z "${PV_WINDOWS_ZIP:-}" ]]; then
            echo "error: php.net publishes no build for ${PLATFORM} — build one with build-php-windows.sh" >&2
            exit 1
        fi
        ;;
    *) echo "error: no Windows build for ${PLATFORM}" >&2; exit 1 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
STAGE_DIR="${ROOT_DIR}/.build/${PHP_LINE}-${PLATFORM}"

FEED="${PV_WINDOWS_FEED:-https://windows.php.net/downloads/releases/releases.json}"
DOWNLOADS="${PV_WINDOWS_DOWNLOADS:-https://windows.php.net/downloads/releases}"
# Every Windows Xdebug build ever published, each with its SHA256 beside it.
XDEBUG_INDEX="${PV_XDEBUG_INDEX:-https://xdebug.org/download/historical}"
XDEBUG_FILES="${PV_XDEBUG_FILES:-https://xdebug.org/files}"
# php.net's PECL Windows builds, pinned by sha256 in build/windows/pecl.lock.
PECL_FILES="${PV_PECL_FILES:-https://downloads.php.net/~windows/pecl/releases}"

# Lines that ship without Xdebug because no stable release supports them yet
# (Xdebug 3.6, which adds 8.6, is still in alpha). Every other line still
# fails without one; drop a line from here once xdebug.org builds it.
NO_XDEBUG_LINES="8.6"
WITH_XDEBUG=1
[[ " ${NO_XDEBUG_LINES} " == *" ${PHP_LINE} "* ]] && WITH_XDEBUG=0

# The same placeholder the other platforms ship; `pv install` substitutes the
# directory the tree actually landed in.
PV_PREFIX_PLACEHOLDER="@PV_PREFIX@"

fail() { echo "error: $*" >&2; exit 1; }
# shellcheck source=build/cached-download.sh
source "${SCRIPT_DIR}/cached-download.sh"

# The first interpreter that actually runs. On Windows, python3 can be a
# placeholder that only offers to open the Microsoft Store.
PYTHON=""
for candidate in python3 python py; do
    if "${candidate}" -c 'import sys' >/dev/null 2>&1; then
        PYTHON="${candidate}"
        break
    fi
done
[[ -n "${PYTHON}" ]] || fail "python is required to read the release feed"

# Python's zipfile rather than unzip: the runner's Git Bash does not always
# have unzip, and a build compiled from source only finds out here, after
# hours of compiling.
extract_zip() {
    local zip="$1" dest="$2"
    if command -v cygpath >/dev/null 2>&1; then
        zip="$(cygpath -w "${zip}")"
        dest="$(cygpath -w "${dest}")"
    fi
    "${PYTHON}" -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "${zip}" "${dest}"
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

is_windows_host() {
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) return 0 ;;
        *) return 1 ;;
    esac
}

rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}"

# --- Which build ----------------------------------------------------------
# PV_WINDOWS_ZIP names a zip build/build-php-windows.sh compiled from source,
# for lines php.net no longer builds; it is packaged exactly as php.net's
# would be. Otherwise the zip is php.net's own, from the release feed.
if [[ -n "${PV_WINDOWS_ZIP:-}" ]]; then
    ZIP_NAME="$(basename "${PV_WINDOWS_ZIP}")"
    [[ "${ZIP_NAME}" =~ ^php-([0-9]+\.[0-9]+\.[0-9]+)-nts-Win32-(v[cs][0-9]+)-(x64|arm64)\.zip$ ]] ||
        fail "${ZIP_NAME} is not named like a php-windows-builder nts zip"
    PHP_VERSION="${BASH_REMATCH[1]}"
    COMPILER="${BASH_REMATCH[2]}"
    [[ "${PHP_VERSION}" == "${PHP_LINE}".* ]] || fail "${ZIP_NAME} is not PHP ${PHP_LINE}"
    cp "${PV_WINDOWS_ZIP}" "${STAGE_DIR}/${ZIP_NAME}"
    ZIP_SHA256="$(sha256_of "${STAGE_DIR}/${ZIP_NAME}")"
    BUILD="pv build $(date -u +%Y-%m-%d)"
    if [[ -n "${PV_WINDOWS_BACKPORTS:-}" ]]; then
        BUILD+=", with deb.sury.org backports ${PV_WINDOWS_BACKPORTS}"
    fi
    echo ">>> packaging ${ZIP_NAME}, built from source"
else

# The feed lists one patch per line: version, file and sha256, under a key
# naming the compiler (nts-vs17-x64, nts-vs16-x64, nts-vc15-x64).
curl -fsSL --retry 3 -o "${STAGE_DIR}/releases.json" "${FEED}" ||
    fail "could not fetch ${FEED}"

# \r in IFS throughout: Python on Windows ends its lines with \r\n, and a
# stray \r on the last field silently breaks every comparison made with it.
IFS=$' \t\r' read -r PHP_VERSION ZIP_NAME ZIP_SHA256 COMPILER < <("${PYTHON}" - "${STAGE_DIR}/releases.json" "${PHP_LINE}" <<'PY'
import json, re, sys

feed = json.load(open(sys.argv[1]))
line = feed.get(sys.argv[2])
if not isinstance(line, dict):
    raise SystemExit(f"error: the feed has no PHP {sys.argv[2]}")
builds = [
    (match.group(1), value) for key, value in line.items()
    if (match := re.fullmatch(r"nts-(v[cs]\d+)-x64", key)) and isinstance(value, dict)
]
if len(builds) != 1:
    raise SystemExit(f"error: expected one nts x64 build for {sys.argv[2]}, found {len(builds)}")
compiler, build = builds[0]
archive = build.get("zip") or {}
print(line.get("version", ""), archive.get("path", ""), archive.get("sha256", ""), compiler)
PY
) || fail "could not find a Windows build of PHP ${PHP_LINE} in the feed"

# php.net republishes a Windows build of the same release with a -N suffix
# (8.4.27-1) when it rebuilds it, as it did for 8.2-8.5 on 2026-10-26. That
# is still PHP 8.4.27, and php.exe says so; the suffix only names the build,
# and the zip name and sha256 in licenses/README.txt record which one this is.
[[ "${PHP_VERSION}" =~ ^([0-9]+\.[0-9]+\.[0-9]+)(-[0-9]+)?$ ]] ||
    fail "the feed gives no usable version for PHP ${PHP_LINE} (got '${PHP_VERSION}')"
BUILD="php.net build ${PHP_VERSION}"
PHP_VERSION="${BASH_REMATCH[1]}"
[[ "${ZIP_NAME}" =~ ^php-[0-9A-Za-z._-]+\.zip$ ]] ||
    fail "the feed gives no usable file name for PHP ${PHP_VERSION} (got '${ZIP_NAME}')"
# Fail closed: a feed entry without a real sha256 is an error, not a reason to
# skip verification.
[[ "${ZIP_SHA256}" =~ ^[0-9a-f]{64}$ ]] ||
    fail "the feed publishes no sha256 for ${ZIP_NAME} — refusing to package it unverified"

# The same minimum age the other platforms build under: a release younger
# than a day is skipped. The Windows feed carries no dates, so the answer
# comes from the resolver that has them. When the Windows build is the newer
# of the two it is the one inside the window, and this wave leaves it alone.
OLD_ENOUGH="$("${PYTHON}" "${SCRIPT_DIR}/resolve-php-version.py" "${PHP_LINE}" | tr -d '\r')"
if [[ "${OLD_ENOUGH}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "${OLD_ENOUGH}" != "${PHP_VERSION}" ]]; then
    newest="$(printf '%s\n%s\n' "${OLD_ENOUGH}" "${PHP_VERSION}" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
    if [[ "${newest}" == "${PHP_VERSION}" ]]; then
        fail "PHP ${PHP_VERSION} for Windows is younger than the minimum release age" \
             "(newest old enough: ${OLD_ENOUGH}) — the next wave will pick it up"
    fi
    echo ">>> note: php.net's Windows build is ${PHP_VERSION}; upstream is at ${OLD_ENOUGH}"
fi

# --- Fetch and verify -----------------------------------------------------
echo ">>> fetching ${ZIP_NAME}"
cached_download "${DOWNLOADS}/${ZIP_NAME}" "${STAGE_DIR}/${ZIP_NAME}" "${ZIP_SHA256}" ||
    fail "could not fetch a verified ${ZIP_NAME}"
echo ">>> verified ${ZIP_NAME}"

fi

# --- Package --------------------------------------------------------------
# The zip is flat: php.exe sits beside the DLLs it loads, with extensions in
# ext/. Windows finds a DLL by looking next to the executable first, so the
# whole tree goes into bin/ exactly as published — no relocation step exists
# or is needed.
ARCHIVE_ROOT="php-${PHP_VERSION}-${PLATFORM}"
TARBALL="${ARCHIVE_ROOT}.tar.gz"
TREE="${STAGE_DIR}/${ARCHIVE_ROOT}"
mkdir -p "${TREE}/bin" "${TREE}/etc/conf.d" "${TREE}/licenses"
extract_zip "${STAGE_DIR}/${ZIP_NAME}" "${TREE}/bin"
[[ -f "${TREE}/bin/php.exe" ]] || fail "${ZIP_NAME} does not contain php.exe"

# The official build ships its extensions as DLLs and loads none of them
# until an ini asks. Enable the ones that are also in pv's set on the other
# platforms, so `php -m` means roughly the same thing everywhere. What php.net
# does not build for Windows is simply absent — there is nothing to enable.
#
# Order matters in one place: exif needs mbstring loaded first.
WANTED="bz2 curl ffi fileinfo ftp gd gettext gmp intl ldap mbstring exif mysqli openssl pdo_mysql pdo_pgsql pdo_sqlite pgsql shmop soap sockets sodium sqlite3 sysvshm tidy xsl zip"
ENABLED=()
for ext in ${WANTED}; do
    [[ -f "${TREE}/bin/ext/php_${ext}.dll" ]] && ENABLED+=("${ext}")
done
# opcache is a zend_extension where it is a DLL, and compiled in where it is
# not.
OPCACHE_DLL=0
[[ -f "${TREE}/bin/ext/php_opcache.dll" ]] && OPCACHE_DLL=1

# --- Xdebug ---------------------------------------------------------------
# php.net does not ship a debugger, and a debugger is table stakes — the other
# platforms build Xdebug for exactly that reason. xdebug.org publishes Windows
# builds per PHP line and compiler, each with a SHA256, so the newest stable
# one for this line is fetched and verified the same way PHP itself was.
#
# It has to match the compiler PHP was built with (vs17, vs16, vc15): an
# extension from another toolchain refuses to load.
# A zip build-php-windows.sh compiled for arm64 already has Xdebug, built
# in-tree from xdebug.org's source, since xdebug.org publishes no arm64 DLL.
if [[ -n "${PV_WINDOWS_XDEBUG_VERSION:-}" ]]; then
    [[ -f "${TREE}/bin/ext/php_xdebug.dll" ]] ||
        fail "${ZIP_NAME} was meant to carry Xdebug ${PV_WINDOWS_XDEBUG_VERSION} but has no php_xdebug.dll"
    XDEBUG_VERSION="${PV_WINDOWS_XDEBUG_VERSION}"
    XDEBUG_ORIGIN="Xdebug ${XDEBUG_VERSION}, built with PHP from xdebug.org's source release:
${XDEBUG_FILES}/xdebug-${XDEBUG_VERSION}.tgz"
    echo ">>> using the in-tree Xdebug ${XDEBUG_VERSION}"
elif [[ "${WITH_XDEBUG}" -eq 0 ]]; then
    echo ">>> note: no stable Xdebug supports PHP ${PHP_LINE} yet — packaging it without one"
else
curl -fsSL --retry 3 -o "${STAGE_DIR}/xdebug.html" "${XDEBUG_INDEX}" ||
    fail "could not fetch ${XDEBUG_INDEX}"
# Written to a file rather than read through <( ): the regex below has
# unbalanced quotes, and older bash mis-scans a heredoc inside a substitution.
"${PYTHON}" - "${STAGE_DIR}/xdebug.html" "${PHP_LINE}" "${COMPILER}" \
    > "${STAGE_DIR}/xdebug.txt" <<'PY' ||
import re, sys

page = open(sys.argv[1], encoding="utf-8").read()
line, compiler = re.escape(sys.argv[2]), re.escape(sys.argv[3])
# Two naming schemes over the years: -8.4-nts-vs17-x86_64 and -7.4-vc15-nts-x86_64.
# Stable releases only — the index also carries alphas and release candidates.
link = re.compile(
    r'title="SHA256:&nbsp;([0-9a-f]{64})"\s+href=\'/files/'
    rf"(php_xdebug-(\d+\.\d+\.\d+)-{line}-(?:nts-{compiler}|{compiler}-nts)-x86_64\.dll)'"
)
found = list(link.finditer(page))
if not found:
    raise SystemExit(1)
best = max(found, key=lambda m: tuple(int(part) for part in m.group(3).split(".")))
print(best.group(3), best.group(2), best.group(1))
PY
    fail "xdebug.org publishes no stable ${COMPILER} x64 Xdebug for PHP ${PHP_LINE}"
IFS=$' \t\r' read -r XDEBUG_VERSION XDEBUG_FILE XDEBUG_SHA256 < "${STAGE_DIR}/xdebug.txt"

echo ">>> fetching ${XDEBUG_FILE}"
cached_download "${XDEBUG_FILES}/${XDEBUG_FILE}" "${STAGE_DIR}/${XDEBUG_FILE}" "${XDEBUG_SHA256}" ||
    fail "could not fetch a verified ${XDEBUG_FILE}"
echo ">>> verified ${XDEBUG_FILE}"
# The name `zend_extension=xdebug` resolves to, inside extension_dir.
cp "${STAGE_DIR}/${XDEBUG_FILE}" "${TREE}/bin/ext/php_xdebug.dll"
XDEBUG_ORIGIN="Xdebug ${XDEBUG_VERSION}, the official build from xdebug.org, unmodified:
${XDEBUG_FILES}/${XDEBUG_FILE}
sha256 ${XDEBUG_SHA256}"
fi

# --- PECL extensions --------------------------------------------------------
# php.net's build carries only php-src's own extensions; the other platforms
# also build these PECL ones. php.net publishes Windows builds of them, per
# line and compiler but without checksums, so build/windows/pecl.lock pins
# one and anything else is refused. A zip built from source may already
# carry them, built in-tree; either way, whichever DLLs are present get
# enabled, in an order that loads redis's serializers before redis.
case "${PLATFORM}" in
    windows-x86_64) ARCH="x64" ;;
    windows-arm64)  ARCH="arm64" ;;
esac
PECL_ORDER="apcu igbinary msgpack redis mongodb yaml ssh2 imagick"
PECL_ORIGIN=""
while IFS=$' \t\r' read -r p_ext p_version p_line p_compiler p_arch p_sha256; do
    [[ -z "${p_ext}" || "${p_ext}" == \#* ]] && continue
    [[ "${p_line}" == "${PHP_LINE}" && "${p_compiler}" == "${COMPILER}" && "${p_arch}" == "${ARCH}" ]] || continue
    p_zip="php_${p_ext}-${p_version}-${p_line}-nts-${p_compiler}-${p_arch}.zip"
    cached_download "${PECL_FILES}/${p_ext}/${p_version}/${p_zip}" "${STAGE_DIR}/${p_zip}" "${p_sha256}" ||
        fail "could not fetch ${p_zip} matching build/windows/pecl.lock"
    mkdir -p "${STAGE_DIR}/pecl-${p_ext}"
    extract_zip "${STAGE_DIR}/${p_zip}" "${STAGE_DIR}/pecl-${p_ext}"
    [[ -f "${STAGE_DIR}/pecl-${p_ext}/php_${p_ext}.dll" ]] || fail "${p_zip} has no php_${p_ext}.dll"
    cp "${STAGE_DIR}/pecl-${p_ext}/php_${p_ext}.dll" "${TREE}/bin/ext/"
    # Only the extension, except for imagick: ImageMagick's own DLLs, coder
    # modules and config go beside php.exe, where Windows and ImageMagick look
    # for them. Nothing php.net ships is ever overwritten — yaml's zip, for
    # one, carries a libxml2.dll php_yaml.dll does not even import.
    if [[ "${p_ext}" == "imagick" ]]; then
        for f in "${STAGE_DIR}/pecl-${p_ext}"/{CORE_RL_,IM_MOD_RL_,FILTER_}*.dll "${STAGE_DIR}/pecl-${p_ext}"/config/*.xml; do
            [[ -f "${f}" && ! -e "${TREE}/bin/$(basename "${f}")" ]] && cp "${f}" "${TREE}/bin/"
        done
    fi
    p_licenses=0
    for f in "${STAGE_DIR}/pecl-${p_ext}"/{LICENSE,COPYING}*; do
        [[ -f "${f}" ]] || continue
        p_name="$(basename "${f}")"
        cp "${f}" "${TREE}/licenses/${p_ext}-${p_name%.txt}.txt"
        p_licenses=$((p_licenses + 1))
    done
    [[ "${p_licenses}" -gt 0 ]] ||
        fail "${p_zip} carries no license — refusing to ship it without one"
    PECL_ORIGIN+="
${p_ext} ${p_version}: ${PECL_FILES}/${p_ext}/${p_version}/${p_zip}
  sha256 ${p_sha256}"
    echo ">>> verified ${p_zip}"
done < "${SCRIPT_DIR}/windows/pecl.lock"
# Built in-tree by build-php-windows.sh, where PECL has no Windows build
# (arm64): its licenses, its provenance, and proof each one was built, since
# a configure that quietly left one out would otherwise ship without it.
INTREE_ORIGIN=""
if [[ -n "${PV_WINDOWS_PECL_DIR:-}" && -f "${PV_WINDOWS_PECL_DIR}/sources.txt" ]]; then
    # Lines read "<extension> <version>: <url>", then an indented sha256.
    while read -r s_ext s_version _; do
        [[ "${s_version}" == *: ]] || continue
        [[ -f "${TREE}/bin/ext/php_${s_ext}.dll" ]] ||
            fail "${s_ext} was built in-tree but ${ZIP_NAME} has no php_${s_ext}.dll"
    done < "${PV_WINDOWS_PECL_DIR}/sources.txt"
    cp "${PV_WINDOWS_PECL_DIR}"/licenses/* "${TREE}/licenses/"
    INTREE_ORIGIN="$(cat "${PV_WINDOWS_PECL_DIR}/sources.txt")"
fi
for ext in ${PECL_ORDER}; do
    [[ -f "${TREE}/bin/ext/php_${ext}.dll" ]] && ENABLED+=("${ext}")
done

cat > "${TREE}/etc/conf.d/.keep" <<'EOF'
; Drop .ini files here to enable extensions.
; pv points PHP_INI_SCAN_DIR at this directory.
EOF
{
    cat <<EOF
; pv default php.ini for PHP ${PHP_VERSION}
;
; PHP only finds this file because pv points PHPRC at it when it runs php.
; The extensions below ship with php.net's Windows build as DLLs in bin\\ext;
; comment a line out to stop loading one.
extension_dir = "${PV_PREFIX_PLACEHOLDER}\\bin\\ext"
memory_limit = 512M
max_execution_time = 300
upload_max_filesize = 100M
post_max_size = 100M
date.timezone = UTC

EOF
    for ext in "${ENABLED[@]}"; do
        echo "extension=${ext}"
    done
    [[ "${OPCACHE_DLL}" -eq 1 ]] && echo "zend_extension=opcache"
    # Off rather than debug, as on every platform: with mode=debug each run
    # reaches for a debug client and warns when none is listening.
    # XDEBUG_MODE=<mode> turns it on for one invocation.
    if [[ "${WITH_XDEBUG}" -eq 1 ]]; then
        echo "zend_extension=xdebug"
        echo "xdebug.mode = off"
        echo "xdebug.start_with_request = trigger"
    fi
} > "${TREE}/etc/php.ini"

# php.net's own license and the notices for what it bundles.
for notice in license.txt readme-redist-bins.txt; do
    [[ -f "${TREE}/bin/${notice}" ]] && cp "${TREE}/bin/${notice}" "${TREE}/licenses/${notice}"
done
[[ -f "${TREE}/licenses/license.txt" ]] ||
    fail "${ZIP_NAME} carries no license.txt — refusing to ship a binary distribution without it"
if [[ "${WITH_XDEBUG}" -eq 1 ]]; then
    curl -fsSL --retry 3 -o "${TREE}/licenses/xdebug-LICENSE.txt" \
        "https://raw.githubusercontent.com/xdebug/xdebug/${XDEBUG_VERSION}/LICENSE" ||
        fail "could not fetch Xdebug ${XDEBUG_VERSION}'s license — refusing to ship it without one"
fi
if [[ -n "${PV_WINDOWS_ZIP:-}" ]]; then
    ORIGIN="Built by pv from the php.net source release, using php.net's
php-windows-builder and its ${COMPILER} dependencies:
https://github.com/adrum/pv/tree/main/build
${ZIP_NAME} sha256 ${ZIP_SHA256}"
    if [[ -n "${PV_WINDOWS_BACKPORTS:-}" ]]; then
        ORIGIN+="
With the security backports listed in build/backports/php-${PHP_LINE}.list
(${PV_WINDOWS_BACKPORTS})."
    fi
else
    ORIGIN="This is the official build published by php.net, unmodified:
${DOWNLOADS}/${ZIP_NAME}
sha256 ${ZIP_SHA256}"
fi
PECL_SECTION=""
if [[ -n "${PECL_ORIGIN}" ]]; then
    PECL_SECTION="
And these PECL extensions in bin/ext/, php.net's own Windows builds, unmodified
(their licenses are beside this file):${PECL_ORIGIN}
"
fi
if [[ -n "${INTREE_ORIGIN}" ]]; then
    PECL_SECTION+="
And these PECL extensions in bin/ext/, built with PHP from PECL's source
releases (their licenses are beside this file):
${INTREE_ORIGIN}
"
fi
if [[ "${WITH_XDEBUG}" -eq 1 ]]; then
    ADDED="Added to it: etc/, this directory, and bin/ext/php_xdebug.dll —
${XDEBUG_ORIGIN}
Xdebug is distributed under the Xdebug License (xdebug-LICENSE.txt)."
else
    ADDED="Added to it: etc/ and this directory. No Xdebug: no stable release
supports PHP ${PHP_LINE} yet."
fi
cat > "${TREE}/licenses/README.txt" <<EOF
PHP ${PHP_VERSION} for ${PLATFORM}.

${ORIGIN}

${ADDED}
${PECL_SECTION}
The Microsoft Visual C++ runtime it needs (vcruntime140.dll and the rest of
Microsoft's redistributable CRT, and vcomp140.dll) is in bin/, deployed
app-locally as Microsoft's redistribution terms allow, so no Visual C++
Redistributable has to be installed.
EOF

# --- Visual C++ runtime -----------------------------------------------------
# php.net's builds, and everything built for them, import vcruntime140.dll and
# friends, which a stock Windows lacks: without the Visual C++
# Redistributable, php.exe exits with 0xC0000135 before it starts. GitHub's
# runners have it installed, so running php here proves nothing; the import
# check is what catches it.
if is_windows_host; then
    "${PYTHON}" -I "${SCRIPT_DIR}/windows/vcruntime.py" copy "${ARCH}" "$(cygpath -w "${TREE}/bin")"
    "${PYTHON}" -I "${SCRIPT_DIR}/windows/vcruntime.py" check "$(cygpath -w "${TREE}/bin")" "$(cygpath -w "${TREE}")"
else
    echo ">>> note: not a Windows host, so the Visual C++ runtime (from Visual Studio) is NOT in bin/." >&2
fi

# --- Verify ---------------------------------------------------------------
# Running the packaged php.exe is the only real proof, and only Windows can.
# Elsewhere the tree is checked for shape and the gap is said out loud.
if is_windows_host; then
    RELOCATED="$(mktemp -d)/relocated"
    trap 'rm -rf "$(dirname "${RELOCATED}")"' EXIT
    mkdir -p "${RELOCATED}"
    cp -R "${TREE}/." "${RELOCATED}/"
    RELOCATED_WIN="$(cygpath -w "${RELOCATED}")"
    # What `pv install` does to the placeholder, done here by hand.
    "${PYTHON}" - "${RELOCATED}/etc/php.ini" "${PV_PREFIX_PLACEHOLDER}" "${RELOCATED_WIN}" <<'PY'
import sys
path, placeholder, prefix = sys.argv[1:4]
body = open(path, encoding="utf-8").read()
open(path, "w", encoding="utf-8", newline="").write(body.replace(placeholder, prefix))
PY
    php() {
        PHPRC="${RELOCATED_WIN}\\etc\\php.ini" PHP_INI_SCAN_DIR="${RELOCATED_WIN}\\etc\\conf.d" \
            "${RELOCATED}/bin/php.exe" "$@"
    }

    reported="$(php -r 'echo PHP_VERSION;')" || fail "the packaged php.exe does not run"
    [[ "${reported}" == "${PHP_VERSION}" ]] ||
        fail "the packaged php.exe reports ${reported}, not ${PHP_VERSION}"
    limit="$(php -r 'echo ini_get("memory_limit");')"
    [[ "${limit}" == "512M" ]] ||
        fail "etc/php.ini is not applied when PHPRC points at it (memory_limit=${limit})"

    # An extension that fails to load is a warning and exit 0, so read both
    # what php says and what it lists.
    listing="$(php -m 2>&1 | tr -d '\r')"
    if grep -qiE 'warning|unable to load' <<<"${listing}"; then
        echo "${listing}" >&2
        fail "php.exe starts with warnings under the shipped php.ini"
    fi
    modules="$(tr '[:upper:]' '[:lower:]' <<<"${listing}")"
    missing=()
    for ext in "${ENABLED[@]}"; do
        grep -qx "${ext}" <<<"${modules}" || missing+=("${ext}")
    done
    if [[ "${OPCACHE_DLL}" -eq 1 ]]; then
        grep -qx "zend opcache" <<<"${modules}" || missing+=("opcache")
    fi
    if [[ "${WITH_XDEBUG}" -eq 1 ]]; then
        grep -qx "xdebug" <<<"${modules}" || missing+=("xdebug")
    fi
    [[ ${#missing[@]} -eq 0 ]] || fail "php -m is missing enabled extensions: ${missing[*]}"
    echo ">>> verified: php ${reported} runs relocated with ${#ENABLED[@]} extensions loaded"
else
    required_files=(bin/php.exe etc/php.ini licenses/license.txt)
    [[ "${WITH_XDEBUG}" -eq 1 ]] && required_files+=(bin/ext/php_xdebug.dll licenses/xdebug-LICENSE.txt)
    for required in "${required_files[@]}"; do
        [[ -e "${TREE}/${required}" ]] || fail "the packaged tree has no ${required}"
    done
    echo ">>> note: not a Windows host, so the packaged php.exe was NOT run." >&2
    echo "    The tree is checked for shape only; build on Windows to verify it." >&2
fi

mkdir -p "${DIST_DIR}"
# Relative paths, so it does not matter which tar a Windows host puts first.
(cd "${STAGE_DIR}" && tar -czf "${TARBALL}" "${ARCHIVE_ROOT}")
mv "${STAGE_DIR}/${TARBALL}" "${DIST_DIR}/${TARBALL}"
(cd "${DIST_DIR}" && echo "$(sha256_of "${TARBALL}")  ${TARBALL}" > "${TARBALL}.sha256")
# Which build of this version it is, for the manifest's `build` field.
echo "${BUILD}" > "${DIST_DIR}/${TARBALL}.build"

prune_download_cache
echo "built dist/${TARBALL} ($(du -h "${DIST_DIR}/${TARBALL}" | awk '{print $1}'))"
