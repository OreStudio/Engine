#!/usr/bin/env bash
#
# Write the release notes for one set of ORE packages.
#
# Usage:
#   Tools/Packaging/release_notes.sh <engine-checkout> <version> <regular-ref> <intraday-ref> <out-dir>
#
# The engine checkout must have both refs. Writes, in <out-dir>:
#   ore-<version>.release-note.txt           upstream's News.txt section for
#                                            the release at <regular-ref>
#   ore-<version>-intraday.release-note.txt  the same, followed by the commits
#                                            the intraday ref adds on top
#   ore-<version>-gpu.release-note.txt       the regular note, for the build
#                                            with OpenCL and CUDA on
#   ore-<version>-intraday-gpu.release-note.txt  the intraday note, for the
#                                            build with OpenCL and CUDA on
#   release-notes.md                         both, for the GitHub release body
#
# The .release-note.txt files are what goes into ORE Studio's
# ores_compute_app_versions_tbl.release_note for each app version.
#
set -euo pipefail

[[ $# -eq 5 ]] || { sed -n '3,/^set -euo/p' "$0" | sed '$d;s/^# \{0,1\}//' >&2; exit 1; }
ENGINE="$1" VERSION="$2" REGULAR_REF="$3" INTRADAY_REF="$4" OUT_DIR="$5"
mkdir -p "${OUT_DIR}"

# News.txt puts the newest release first; its section runs up to the next
# "Changes for the ..." heading.
news="$(git -C "${ENGINE}" show "${REGULAR_REF}:News.txt" \
    | awk '/^Changes for the /{n++} n==1' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}')"
[[ -n "${news}" ]] || { echo "ERROR: no release section in News.txt at ${REGULAR_REF}" >&2; exit 1; }

intraday_commits="$(git -C "${ENGINE}" log --reverse --no-merges --format='- %s' "${REGULAR_REF}..${INTRADAY_REF}")"
[[ -n "${intraday_commits}" ]] || { echo "ERROR: ${INTRADAY_REF} adds no commits to ${REGULAR_REF}" >&2; exit 1; }

regular_note="${OUT_DIR}/ore-${VERSION}.release-note.txt"
intraday_note="${OUT_DIR}/ore-${VERSION}-intraday.release-note.txt"
gpu_note="${OUT_DIR}/ore-${VERSION}-gpu.release-note.txt"
intraday_gpu_note="${OUT_DIR}/ore-${VERSION}-intraday-gpu.release-note.txt"
gpu_text="Scripted trades with UseCG and UseExternalComputeDevice can run on an OpenCL
or CUDA device. Needs the NVIDIA driver on the host: libcuda and the OpenCL
ICD loader are not bundled. Known issue: the CUDA device returned wrong NPVs,
with no error, in our acceptance test; use the OpenCL device."

{
    echo "ORE ${VERSION}: upstream OpenSourceRisk/Engine ${REGULAR_REF} ($(git -C "${ENGINE}" rev-parse --short "${REGULAR_REF}^{commit}"))."
    echo ""
    echo "${news}"
} > "${regular_note}"

{
    echo "ORE ${VERSION}-intraday: ${INTRADAY_REF} ($(git -C "${ENGINE}" rev-parse --short "${INTRADAY_REF}^{commit}")),"
    echo "built with QL_HIGH_RESOLUTION_DATE=ON. Dates carry a time of day, so options"
    echo "expiring on the valuation date price and give sensitivities up to their cut."
    echo "Takes the same trade XML as the regular engine."
    echo ""
    echo "Changes on top of ${REGULAR_REF}:"
    echo "${intraday_commits}"
    echo ""
    echo "${news}"
} > "${intraday_note}"

{
    echo "ORE ${VERSION}-gpu: upstream ${REGULAR_REF} ($(git -C "${ENGINE}" rev-parse --short "${REGULAR_REF}^{commit}")),"
    echo "built with ORE_ENABLE_OPENCL=ON and ORE_ENABLE_CUDA=ON (x64 Linux only)."
    echo "${gpu_text} Otherwise the same as the regular engine."
    echo ""
    echo "${news}"
} > "${gpu_note}"

{
    echo "ORE ${VERSION}-intraday-gpu: ${INTRADAY_REF} ($(git -C "${ENGINE}" rev-parse --short "${INTRADAY_REF}^{commit}")),"
    echo "built with QL_HIGH_RESOLUTION_DATE=ON, ORE_ENABLE_OPENCL=ON and ORE_ENABLE_CUDA=ON"
    echo "(x64 Linux only). ${gpu_text} Otherwise the same as the intraday engine."
    echo ""
    echo "Changes on top of ${REGULAR_REF}:"
    echo "${intraday_commits}"
    echo ""
    echo "${news}"
} > "${intraday_gpu_note}"

{
    echo "ORE engine packages for the ORE Studio compute grid."
    echo ""
    echo "| Flavour | Engine source | Packages |"
    echo "|---|---|---|"
    echo "| regular | \`${REGULAR_REF}\` | \`ore-${VERSION}-<platform>.tar.gz\` |"
    echo "| intraday | \`${INTRADAY_REF}\` | \`ore-${VERSION}-intraday-<platform>.tar.gz\` |"
    echo "| gpu (x64-linux) | \`${REGULAR_REF}\`, OpenCL and CUDA on | \`ore-${VERSION}-gpu-x64-linux.tar.gz\` |"
    echo "| intraday-gpu (x64-linux) | \`${INTRADAY_REF}\`, OpenCL and CUDA on | \`ore-${VERSION}-intraday-gpu-x64-linux.tar.gz\` |"
    echo ""
    echo "Each package comes with a \`.provenance.json\` (commit, compiler, Boost, file hashes) and a"
    echo "\`.diff-report.txt\` (self-test against Examples/Academy/TA002_IR_Swap). Checksums are in \`SHA256SUMS\`."
    echo ""
    echo "## Intraday changes on top of ${REGULAR_REF}"
    echo ""
    echo "${intraday_commits}"
    echo ""
    echo "## Upstream release notes (News.txt)"
    echo ""
    echo '```'
    echo "${news}"
    echo '```'
} > "${OUT_DIR}/release-notes.md"

echo "Wrote ${regular_note}, ${intraday_note}, ${gpu_note}, ${intraday_gpu_note} and ${OUT_DIR}/release-notes.md"
