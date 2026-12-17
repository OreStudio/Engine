#!/usr/bin/env bash
#
# Package a built `ore` executable into a self-contained tarball for the
# ORE Studio compute grid, then test the extracted tarball against a sample.
#
# Platforms: x64-linux, x64-osx, arm64-osx (Windows: package_ore_windows.ps1).
#
# The tarball is flat: manifest.json, the executable and lib/ sit at its
# root, because ores.compute.wrapper reads manifest.json from the extraction
# root and spawns manifest.executable with no environment changes. So every
# shared library outside the host's system set is bundled under lib/ and the
# executable finds it through a relative search path:
#   Linux: RPATH $ORIGIN/lib (glibc, libm, the loader etc. stay on the host).
#   macOS: install names @loader_path/lib/... (/usr/lib and /System stay on
#          the host); every rewritten Mach-O is ad-hoc signed, as arm64 macOS
#          refuses to load modified unsigned code.
#
# Usage:
#   Tools/Packaging/package_ore.sh <ore-build-dir> --version VERSION [options]
#
# Options:
#   --version VERSION        Package version, e.g. 1.8.18.0 or 1.8.18.0-intraday.
#   --out-dir DIR            Where the tarball, diff report and provenance go
#                            (default: ./packages).
#   --sample DIR             Job directory with Input/ore.xml (default: the
#                            source tree's Examples/Academy/TA002_IR_Swap).
#   --expected-output DIR    Reference CSVs (default: <sample>/ExpectedOutput).
#   --rtol RTOL              Relative tolerance for the CSV diff (default 1e-6).
#   --keep-staging           Keep the scratch directory and print its path.
#
# Outputs, in --out-dir:
#   ore-<version>-<platform>.tar.gz
#   ore-<version>-<platform>.diff-report.txt
#   ore-<version>-<platform>.provenance.json
#
# Requires: tar, python3, git; Linux: ldd, patchelf; macOS: otool,
# install_name_tool, codesign.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

VERSION=""
OUT_DIR="${PWD}/packages"
SAMPLE_DIR=""
EXPECTED_DIR=""
RTOL="1e-6"
KEEP_STAGING=0
BUILD_DIR=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --out-dir) OUT_DIR="$2"; shift 2 ;;
        --sample) SAMPLE_DIR="$2"; shift 2 ;;
        --expected-output) EXPECTED_DIR="$2"; shift 2 ;;
        --rtol) RTOL="$2"; shift 2 ;;
        --keep-staging) KEEP_STAGING=1; shift ;;
        -h|--help) sed -n '3,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d;s/^# \{0,1\}//'; exit 0 ;;
        *)
            if [[ -z "${BUILD_DIR}" ]]; then BUILD_DIR="$1"; shift
            else echo "ERROR: unexpected argument: $1" >&2; exit 1
            fi
            ;;
    esac
done

fail() { echo "ERROR: $*" >&2; exit 1; }

[[ -n "${BUILD_DIR}" ]] || fail "<ore-build-dir> is required. See --help."
[[ -n "${VERSION}" ]] || fail "--version is required."
[[ "${VERSION}" =~ ^[A-Za-z0-9][A-Za-z0-9.+_-]*$ ]] || fail "version must be filename-safe: ${VERSION}"
BUILD_DIR="$(cd "${BUILD_DIR}" && pwd)"
mkdir -p "${OUT_DIR}"
OUT_DIR="$(cd "${OUT_DIR}" && pwd)"

case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) PLATFORM=x64-linux ;;
    Darwin-arm64) PLATFORM=arm64-osx ;;
    Darwin-x86_64) PLATFORM=x64-osx ;;
    *) fail "unsupported platform $(uname -s)-$(uname -m)" ;;
esac
case "${PLATFORM}" in
    *-linux) REQUIRED_TOOLS="patchelf ldd tar python3 git" ;;
    *-osx) REQUIRED_TOOLS="otool install_name_tool codesign tar python3 git" ;;
esac
for tool in ${REQUIRED_TOOLS}; do
    command -v "${tool}" >/dev/null 2>&1 || fail "'${tool}' is not installed."
done

ORE_EXE="${BUILD_DIR}/App/ore"
[[ -x "${ORE_EXE}" ]] || fail "ore executable not found: ${ORE_EXE}"

CACHE="${BUILD_DIR}/CMakeCache.txt"
[[ -f "${CACHE}" ]] || fail "${CACHE} not found"
cache_value() { sed -n "s/^$1:[A-Z]*=//p" "${CACHE}" | head -1; }
SRC_DIR="$(cache_value CMAKE_HOME_DIRECTORY)"
[[ -d "${SRC_DIR}" ]] || fail "source tree ${SRC_DIR} (from ${CACHE}) not found"
ORE_COMMIT="$(git -C "${SRC_DIR}" rev-parse HEAD)"
ORE_COMMIT_DATE="$(git -C "${SRC_DIR}" log -1 --format=%cI)"
ORE_DESCRIBE="$(git -C "${SRC_DIR}" describe --tags --always)"

[[ -n "${SAMPLE_DIR}" ]] || SAMPLE_DIR="${SRC_DIR}/Examples/Academy/TA002_IR_Swap"
[[ -n "${EXPECTED_DIR}" ]] || EXPECTED_DIR="${SAMPLE_DIR}/ExpectedOutput"
[[ -f "${SAMPLE_DIR}/Input/ore.xml" ]] || fail "sample has no Input/ore.xml: ${SAMPLE_DIR}"
[[ -d "${EXPECTED_DIR}" ]] || fail "expected output not found: ${EXPECTED_DIR}"

PKG_NAME="ore-${VERSION}-${PLATFORM}"
echo "Package     : ${PKG_NAME}"
echo "ore binary  : ${ORE_EXE}"
echo "ORE commit  : ${ORE_COMMIT} (${ORE_DESCRIBE}, ${ORE_COMMIT_DATE})"

STAGE="$(mktemp -d)"
cleanup() {
    if [[ "${KEEP_STAGING}" -eq 1 ]]; then echo "Staging dir kept: ${STAGE}"; else rm -rf "${STAGE}"; fi
}
trap cleanup EXIT

PKG_DIR="${STAGE}/package"
mkdir -p "${PKG_DIR}/lib"
cp "${ORE_EXE}" "${PKG_DIR}/${PKG_NAME}"
chmod u+w,+x "${PKG_DIR}/${PKG_NAME}"

bundle_linux() {
    # ldd prints the transitive closure already.
    # libcuda and libOpenCL belong to the host's GPU driver: a bundled copy
    # would not match the driver, and an OpenCL loader must see the host ICDs
    local exclude='^(linux-vdso\.so|ld-linux|libc\.so|libm\.so|libpthread\.so|libdl\.so|librt\.so|libcuda\.so|libOpenCL\.so)'
    local missing libname libpath
    missing="$(ldd "${ORE_EXE}" | grep "not found" || true)"
    [[ -z "${missing}" ]] || fail "unresolved dependencies in the build environment:"$'\n'"${missing}"
    while read -r libname _ libpath _; do
        [[ "${libname}" =~ ${exclude} ]] && continue
        [[ "${libpath:-}" == /* ]] || continue
        [[ -e "${PKG_DIR}/lib/${libname}" ]] && continue
        echo "  bundling ${libname} <- ${libpath}"
        cp -L "${libpath}" "${PKG_DIR}/lib/${libname}"
        chmod u+w "${PKG_DIR}/lib/${libname}"
    done < <(ldd "${ORE_EXE}")
    # libnvrtc dlopens its builtins library, so ldd does not list it
    local nvrtc builtins soname
    nvrtc="$(ldd "${ORE_EXE}" | awk '$1 ~ /^libnvrtc\.so/ {print $3}')"
    if [[ -n "${nvrtc}" ]]; then
        for builtins in "$(dirname "$(readlink -f "${nvrtc}")")"/libnvrtc-builtins.so.*; do
            [[ -f "${builtins}" && ! -L "${builtins}" ]] || continue
            # stored under its soname, the name libnvrtc asks for
            soname="$(patchelf --print-soname "${builtins}")"
            echo "  bundling ${soname} <- ${builtins} (dlopened by libnvrtc)"
            cp "${builtins}" "${PKG_DIR}/lib/${soname}"
            chmod u+w "${PKG_DIR}/lib/${soname}"
        done
    fi
    patchelf --set-rpath '$ORIGIN/lib' "${PKG_DIR}/${PKG_NAME}"
    for lib in "${PKG_DIR}"/lib/*; do
        [[ -e "${lib}" ]] && patchelf --set-rpath '$ORIGIN' "${lib}"
    done
    return 0
}

# macOS: walk the load commands ourselves. Each queue entry is
# "<staged copy>|<original path>"; the original is needed to resolve
# @loader_path and @rpath references the way dyld would have.
macho_rpaths() {
    otool -l "$1" | awk '/cmd LC_RPATH/{f=1} f&&/ path /{print $2; f=0}'
}
resolve_macho_dep() {
    local dep="$1" original="$2" origin_dir exe_dir candidate="" rp
    origin_dir="$(dirname "${original}")"
    exe_dir="$(dirname "${ORE_EXE}")"
    case "${dep}" in
        @loader_path/*) candidate="${origin_dir}/${dep#@loader_path/}" ;;
        @executable_path/*) candidate="${exe_dir}/${dep#@executable_path/}" ;;
        @rpath/*)
            # dyld also searches the rpaths of the loading executable, which is
            # how a library without its own LC_RPATH finds its siblings
            for rp in $(macho_rpaths "${original}") $(macho_rpaths "${ORE_EXE}") /opt/homebrew/lib /usr/local/lib; do
                rp="${rp/@loader_path/${origin_dir}}"
                rp="${rp/@executable_path/${exe_dir}}"
                if [[ -f "${rp}/${dep#@rpath/}" ]]; then candidate="${rp}/${dep#@rpath/}"; break; fi
            done
            ;;
        *) candidate="${dep}" ;;
    esac
    [[ -n "${candidate}" && -f "${candidate}" ]] || fail "cannot resolve ${dep} referenced by ${original}"
    echo "${candidate}"
}
bundle_macos() {
    local queue=("${PKG_DIR}/${PKG_NAME}|${ORE_EXE}") entry staged original own dep resolved base prefix rp f
    while [[ ${#queue[@]} -gt 0 ]]; do
        entry="${queue[0]}"; queue=("${queue[@]:1}")
        staged="${entry%%|*}"; original="${entry#*|}"
        own="$(otool -D "${staged}" | tail -n +2)"
        if [[ "${staged}" == "${PKG_DIR}/${PKG_NAME}" ]]; then prefix="@loader_path/lib"; else prefix="@loader_path"; fi
        while read -r dep; do
            [[ -z "${dep}" || "${dep}" == "${own}" ]] && continue
            case "${dep}" in /usr/lib/*|/System/*) continue ;; esac
            resolved="$(resolve_macho_dep "${dep}" "${original}")"
            base="$(basename "${resolved}")"
            if [[ ! -e "${PKG_DIR}/lib/${base}" ]]; then
                echo "  bundling ${base} <- ${resolved}"
                cp -L "${resolved}" "${PKG_DIR}/lib/${base}"
                chmod u+w "${PKG_DIR}/lib/${base}"
                install_name_tool -id "@loader_path/${base}" "${PKG_DIR}/lib/${base}" 2>/dev/null
                queue+=("${PKG_DIR}/lib/${base}|${resolved}")
            fi
            install_name_tool -change "${dep}" "${prefix}/${base}" "${staged}" 2>/dev/null
        done < <(otool -L "${staged}" | tail -n +2 | awk '{print $1}')
        for rp in $(macho_rpaths "${staged}"); do
            install_name_tool -delete_rpath "${rp}" "${staged}" 2>/dev/null
        done
    done
    for f in "${PKG_DIR}"/lib/* "${PKG_DIR}/${PKG_NAME}"; do
        [[ -e "${f}" ]] && codesign --force --sign - "${f}"
    done
    return 0
}

check_self_contained() {
    local f deps
    case "${PLATFORM}" in
        *-linux)
            deps="$(ldd "${PKG_DIR}/${PKG_NAME}")"
            if grep -q "not found" <<<"${deps}"; then fail "packaged binary has unresolved dependencies:"$'\n'"${deps}"; fi
            if grep -qF "${BUILD_DIR}" <<<"${deps}"; then fail "packaged binary resolves into the build tree:"$'\n'"${deps}"; fi
            ;;
        *-osx)
            for f in "${PKG_DIR}/${PKG_NAME}" "${PKG_DIR}"/lib/*; do
                [[ -e "${f}" ]] || continue
                deps="$(otool -L "${f}" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/|@loader_path/)' || true)"
                [[ -z "${deps}" ]] || fail "$(basename "${f}") still references outside the package:"$'\n'"${deps}"
                codesign --verify "${f}" || fail "$(basename "${f}") has an invalid signature"
            done
            ;;
    esac
    echo "OK: every dependency resolves inside the package or to the host system."
}

echo ""
echo "--- Bundling shared libraries ---"
case "${PLATFORM}" in
    *-linux) bundle_linux ;;
    *-osx) bundle_macos ;;
esac

echo ""
echo "--- Checking the package is self-contained ---"
check_self_contained

cat > "${PKG_DIR}/manifest.json" <<EOF
{
  "executable": "${PKG_NAME}",
  "args": [
    "Input/ore.xml"
  ]
}
EOF
mkdir -p "${PKG_DIR}/licenses"
cp "${SRC_DIR}/license.txt" "${PKG_DIR}/licenses/ORE.txt"
cp "${SRC_DIR}/QuantLib/LICENSE.TXT" "${PKG_DIR}/licenses/QuantLib.txt"
cp "${SRC_DIR}/ThirdPartyLibs/rapidxml-1.13/license.txt" "${PKG_DIR}/licenses/RapidXML.txt"

TARBALL="${STAGE}/${PKG_NAME}.tar.gz"
( cd "${PKG_DIR}" && tar czf "${TARBALL}" . )
echo ""
echo "Built: ${TARBALL} ($(du -h "${TARBALL}" | cut -f1))"

# Test the tarball itself, extracted elsewhere, not the staging directory:
# that is what catches packing mistakes such as a wrapping directory.
EXTRACT_DIR="${STAGE}/extracted"
JOB_DIR="${STAGE}/job"
mkdir -p "${EXTRACT_DIR}" "${JOB_DIR}"
tar xzf "${TARBALL}" -C "${EXTRACT_DIR}"
[[ -f "${EXTRACT_DIR}/manifest.json" ]] || fail "manifest.json is not at the root of the tarball"
cp -R "${SAMPLE_DIR}/Input" "${JOB_DIR}/Input"

echo ""
echo "--- Self-test: running the extracted package against ${SAMPLE_DIR} ---"
if ( cd "${JOB_DIR}" && env -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u DYLD_FALLBACK_LIBRARY_PATH \
        "${EXTRACT_DIR}/${PKG_NAME}" Input/ore.xml >"${STAGE}/run.log" 2>&1 ); then
    echo "OK: sample run exited 0."
else
    rc=$?
    tail -40 "${STAGE}/run.log" >&2
    fail "sample run failed (exit ${rc})"
fi
[[ -n "$(ls -A "${JOB_DIR}/Output" 2>/dev/null)" ]] || fail "sample run produced no Output/"

REPORT="${STAGE}/${PKG_NAME}.diff-report.txt"
{
    echo "ORE package diff report"
    echo "Package         : ${PKG_NAME}"
    echo "ORE commit      : ${ORE_COMMIT} (${ORE_DESCRIBE}, ${ORE_COMMIT_DATE})"
    echo "Sample          : ${SAMPLE_DIR#"${SRC_DIR}"/}"
    echo "Expected output : ${EXPECTED_DIR#"${SRC_DIR}"/}"
    echo "Compared        : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "Tolerance       : rtol=${RTOL}"
    echo ""
} > "${REPORT}"

echo ""
echo "--- Diffing Output/ against ${EXPECTED_DIR} (rtol=${RTOL}) ---"
diff_failed=0
for expected_file in "${EXPECTED_DIR}"/*.csv; do
    [[ -e "${expected_file}" ]] || continue
    base="$(basename "${expected_file}")"
    echo "${base}:" | tee -a "${REPORT}"
    if [[ ! -f "${JOB_DIR}/Output/${base}" ]]; then
        echo "  FAIL: no Output/${base} was produced." | tee -a "${REPORT}"
        diff_failed=1
    else
        set +e
        python3 "${SCRIPT_DIR}/compare_csv.py" "${JOB_DIR}/Output/${base}" "${expected_file}" --rtol "${RTOL}" \
            | tee -a "${REPORT}"
        cmp_rc="${PIPESTATUS[0]}"
        set -e
        [[ "${cmp_rc}" -eq 0 ]] || diff_failed=1
    fi
    echo "" | tee -a "${REPORT}"
done
[[ "${diff_failed}" -eq 0 ]] || fail "Output/ does not match ${EXPECTED_DIR}; see the report above"
if grep -qE "NEW COLUMNS|REMOVED COLUMNS" "${REPORT}"; then
    echo "NOTE: new or removed report columns; review ${PKG_NAME}.diff-report.txt." >&2
fi

cp "${TARBALL}" "${REPORT}" "${OUT_DIR}/"
COMPILER="$(cache_value CMAKE_CXX_COMPILER)"
COMPILER_VERSION="$("${COMPILER}" --version 2>/dev/null | head -1 || true)"
python3 - "${OUT_DIR}/${PKG_NAME}.provenance.json" "${PKG_DIR}" "${OUT_DIR}/${PKG_NAME}.tar.gz" <<EOF
import datetime, hashlib, json, pathlib, platform, sys
out, pkg, tarball = map(pathlib.Path, sys.argv[1:])
digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
record = {
    "file": tarball.name,
    "engine_version": "${VERSION}",
    "platform": "${PLATFORM}",
    "engine_repository": "https://github.com/OreStudio/Engine",
    "engine_commit": "${ORE_COMMIT}",
    "engine_describe": "${ORE_DESCRIBE}",
    "engine_commit_date": "${ORE_COMMIT_DATE}",
    "ql_high_resolution_date": "$(cache_value QL_HIGH_RESOLUTION_DATE)".upper() in ("ON", "TRUE", "1", "YES"),
    "opencl": "$(cache_value ORE_ENABLE_OPENCL)".upper() in ("ON", "TRUE", "1", "YES"),
    "cuda": "$(cache_value ORE_ENABLE_CUDA)".upper() in ("ON", "TRUE", "1", "YES"),
    "build_type": "$(cache_value CMAKE_BUILD_TYPE)",
    "compiler": "${COMPILER_VERSION}" or "${COMPILER}",
    "boost_version": "$(cache_value Boost_DIR | sed -n 's/.*Boost-\([0-9.]*\)$/\1/p')",
    "host": platform.platform(),
    "packaged_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
    "packaged_by": "Tools/Packaging/package_ore.sh",
    "verified_against": "${EXPECTED_DIR#"${SRC_DIR}"/}",
    "rtol": float("${RTOL}"),
    "runtime_files": {str(p.relative_to(pkg)): digest(p) for p in sorted(pkg.rglob("*")) if p.is_file()},
    "sha256": digest(tarball),
    "size_bytes": tarball.stat().st_size,
}
out.write_text(json.dumps(record, indent=2) + "\n")
EOF
echo ""
echo "Wrote ${OUT_DIR}/${PKG_NAME}.{tar.gz,diff-report.txt,provenance.json}"
