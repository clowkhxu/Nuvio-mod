#!/usr/bin/env bash

set -euo pipefail

repository_root="$(cd "$(dirname "$0")/.." && pwd -P)"
version_file="${repository_root}/iosApp/Configuration/Version.xcconfig"
version="${1:-$(sed -nE 's/^[[:space:]]*MARKETING_VERSION[[:space:]]*=[[:space:]]*([^[:space:]#]+).*$/\1/p' "${version_file}" | head -n 1)}"
configuration="${IOS_CONFIGURATION:-Release}"
case "${configuration}" in
    Debug)
        configuration_slug="debug"
        ;;
    Release)
        configuration_slug="release"
        ;;
    *)
        echo "Unsupported iOS configuration: ${configuration}" >&2
        exit 1
        ;;
esac
derived_data="${IOS_DERIVED_DATA_PATH:-${repository_root}/build/ios-derived-full-${configuration_slug}}"
output_directory="${IOS_IPA_OUTPUT_DIR:-${repository_root}/build/ios-ipa}"
clang_module_cache="${CLANG_MODULE_CACHE_PATH:-${derived_data}/ModuleCache.noindex}"
swiftpm_module_cache="${SWIFTPM_MODULECACHE_OVERRIDE:-${derived_data}/SwiftPMModuleCache.noindex}"

if [[ ! "${version}" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
    echo "Invalid IPA version: ${version}" >&2
    exit 1
fi

cd "${repository_root}"
if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Building the patched iOS libmpv framework requires macOS and Xcode." >&2
    exit 1
fi

./scripts/prepare-ios-dependencies.sh

mpvkit_root="${repository_root}/MPVKit"
mpvkit_package_manifest="${mpvkit_root}/Package.swift"
mpvkit_build_source="${mpvkit_root}/Sources/BuildScripts/XCFrameworkBuild/main.swift"
mpvkit_ios_framework="${mpvkit_root}/release/xcframework/Libmpv.xcframework"
build_temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/nuvio-ios-build.XXXXXX")"
package_root=""

cleanup() {
    if [[ -f "${build_temp_dir}/Package.swift" ]]; then
        cp "${build_temp_dir}/Package.swift" "${mpvkit_package_manifest}"
    fi
    if [[ -f "${build_temp_dir}/main.swift" ]]; then
        cp "${build_temp_dir}/main.swift" "${mpvkit_build_source}"
    fi
    if [[ -n "${package_root}" && -d "${package_root}" ]]; then
        rm -rf "${package_root}"
    fi
    rm -rf "${build_temp_dir}"
}
trap cleanup EXIT

cp "${mpvkit_package_manifest}" "${build_temp_dir}/Package.swift"
cp "${mpvkit_build_source}" "${build_temp_dir}/main.swift"

python3 - "${mpvkit_build_source}" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
old = 'return "v0.41.0"'
if source.count(old) != 1:
    raise SystemExit(f"Expected one MPVKit mpv version pin in {path}")
path.write_text(source.replace(old, 'return "v0.42.0"'))
PY

echo "Building patched iOS libmpv from mpv v0.42.0..."
make -C "${mpvkit_root}" build platform=ios version=0.42.0-n8.1.2-nuvio.1
if [[ ! -f "${mpvkit_ios_framework}/Info.plist" ]]; then
    echo "MPVKit build did not produce ${mpvkit_ios_framework}." >&2
    exit 1
fi
mpvkit_ios_binary="${mpvkit_ios_framework}/ios-arm64/Libmpv.framework/Libmpv"
if [[ ! -f "${mpvkit_ios_binary}" ]]; then
    echo "Patched MPVKit build did not produce the iOS arm64 libmpv binary." >&2
    exit 1
fi
mpvkit_architectures="$(xcrun lipo -archs "${mpvkit_ios_binary}")"
if [[ " ${mpvkit_architectures} " != *" arm64 "* ]]; then
    echo "Patched iOS libmpv framework does not contain arm64." >&2
    exit 1
fi

python3 - "${mpvkit_package_manifest}" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
manifest = path.read_text()
pattern = re.compile(
    r'\.binaryTarget\(\s*name: "Libmpv",\s*url: "[^"]+",\s*checksum: "[^"]+"\s*\)',
    re.DOTALL,
)
replacement = (
    '.binaryTarget(\n'
    '            name: "Libmpv",\n'
    '            path: "release/xcframework/Libmpv.xcframework"\n'
    '        )'
)
manifest, replacements = pattern.subn(replacement, manifest)
if replacements != 1:
    raise SystemExit(f"Expected one remote Libmpv binary target in {path}, found {replacements}")
path.write_text(manifest)
PY

build_environment=(
    env
    NUVIO_IOS_DISTRIBUTION=full
    CLANG_MODULE_CACHE_PATH="${clang_module_cache}"
    SWIFTPM_MODULECACHE_OVERRIDE="${swiftpm_module_cache}"
)
if [[ -n "${NUVIO_GRADLE_JVMARGS:-}" ]]; then
    build_environment+=("ORG_GRADLE_PROJECT_org.gradle.jvmargs=${NUVIO_GRADLE_JVMARGS}")
fi
if [[ -n "${NUVIO_KOTLIN_NATIVE_JVMARGS:-}" ]]; then
    build_environment+=("ORG_GRADLE_PROJECT_kotlin.native.jvmArgs=${NUVIO_KOTLIN_NATIVE_JVMARGS}")
fi
"${build_environment[@]}" \
    xcodebuild \
    -project iosApp/iosApp.xcodeproj \
    -scheme iosApp \
    -configuration "${configuration}" \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "${derived_data}" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY= \
    build

app_path="${derived_data}/Build/Products/${configuration}-iphoneos/Nuvio.app"
if [[ ! -d "${app_path}" ]]; then
    echo "iOS build did not produce ${app_path}." >&2
    exit 1
fi

built_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${app_path}/Info.plist")"
if [[ "${built_version}" != "${version}" ]]; then
    echo "Built iOS version ${built_version} does not match ${version}." >&2
    exit 1
fi

executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${app_path}/Info.plist")"
architectures="$(xcrun lipo -archs "${app_path}/${executable}")"
if [[ " ${architectures} " != *" arm64 "* ]]; then
    echo "Built iOS application does not contain arm64." >&2
    exit 1
fi
if ! launch_screen_plist="$(plutil -extract UILaunchScreen xml1 -o - "${app_path}/Info.plist" 2>/dev/null)"; then
    echo "Built iOS application does not contain UILaunchScreen." >&2
    exit 1
fi
if [[ "${launch_screen_plist}" == *"<key>UILaunchScreen</key>"* ]]; then
    echo "Built iOS application contains a nested UILaunchScreen." >&2
    exit 1
fi
if [[ -d "${app_path}/_CodeSignature" ]]; then
    echo "Built iOS application is unexpectedly signed." >&2
    exit 1
fi

widget_path="${app_path}/PlugIns/DownloadsWidgetExtension.appex"
if [[ ! -d "${widget_path}" ]]; then
    echo "Built iOS application does not contain the downloads widget." >&2
    exit 1
fi
widget_executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${widget_path}/Info.plist")"
widget_architectures="$(xcrun lipo -archs "${widget_path}/${widget_executable}")"
if [[ " ${widget_architectures} " != *" arm64 "* ]]; then
    echo "Built downloads widget does not contain arm64." >&2
    exit 1
fi

mkdir -p "${output_directory}"
output_directory="$(cd "${output_directory}" && pwd -P)"
package_root="$(mktemp -d "${TMPDIR:-/tmp}/nuvio-ios-ipa.XXXXXX")"
mkdir -p "${package_root}/Payload"
ditto "${app_path}" "${package_root}/Payload/Nuvio.app"

ipa_path="${output_directory}/nuvio-${version}-full-${configuration_slug}.ipa"
temporary_ipa="${package_root}/nuvio-${version}-full-${configuration_slug}.ipa"
(
    cd "${package_root}"
    /usr/bin/zip -qry "${temporary_ipa}" Payload
)
unzip -tq "${temporary_ipa}"
mv "${temporary_ipa}" "${ipa_path}"

echo "Created ${ipa_path}"
