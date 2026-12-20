#!/usr/bin/env python3
"""Build the pinned, native AppleAuth iOS framework used by Store downloads.

This build contains AppleAuth's C++ account/Store client and Objective-C++
URLSession downloader. It intentionally does not build ipatool, Go, Unicorn,
TCI, or the separate TestFlight WebKit/WASM proof runtime.
"""

from __future__ import annotations

import argparse
import hashlib
import plistlib
import shutil
import subprocess
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "Vendor/LiveContainerStoreAuth"
UPSTREAM = ROOT / "Scripts/StoreNative/Upstream"
APPLE_AUTH_REVISION = "98c862f7bebc8283a9b87f1578e703f0765dc81d"
LIBZIP_REVISION = "6f8a0cdd24a0dc6cce9dac4a7679da784ab124ea"
DEPLOYMENT_TARGET = "27.0"
UPSTREAM_INPUT_SHA256 = {
    "apple-auth-ios-login.patch": "6f268c5c5a6232ee67da3bcbf81928bedab0f1263915f88b7692bb7971a62315",
    "download_apple.mm": "d45f671ef286e0b0c39a07ba918cb159a9f7c805a9dbb69c21ae86d5f47aa7d9",
    "lc_store_native_download.h": "9a1a54af3b5e79f38f5045bed4d6c48aa834fcaaaef585ba7e1ec7243dbaa520",
    "sms_challenge.hpp": "28791d3fa933e87f08d5b760d05fee6b4e1f7b48d56879827245180154e97a0f",
}


def run(*args: object, cwd: Path | None = None) -> None:
    subprocess.run([str(arg) for arg in args], cwd=cwd, check=True)


def checkout(directory: Path, repository: str, revision: str) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    run("git", "init", "-q", directory)
    run("git", "fetch", "--depth=1", repository, revision, cwd=directory)
    run("git", "checkout", "--detach", "-q", "FETCH_HEAD", cwd=directory)
    actual = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=directory, text=True).strip()
    if actual != revision:
        raise RuntimeError(f"Pinned source mismatch for {repository}: {actual}")


def replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise RuntimeError(f"Expected one {label} CMake insertion point; found {count}")
    return text.replace(old, new, 1)


def build(work: Path) -> None:
    for name, expected in UPSTREAM_INPUT_SHA256.items():
        actual = hashlib.sha256((UPSTREAM / name).read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(f"Pinned local Store build input changed: {name}")
    if work.exists() and any(work.iterdir()):
        raise RuntimeError(f"Build directory must be empty: {work}")
    work.mkdir(parents=True, exist_ok=True)

    source = work / "apple-auth"
    checkout(source, "https://github.com/apple-auth/apple-auth.git", APPLE_AUTH_REVISION)
    libzip = work / "libzip"
    checkout(libzip, "https://github.com/nih-at/libzip.git", LIBZIP_REVISION)

    # AppleAuth's pinned script fetches and SHA-256-verifies MbedTLS and
    # nlohmann/json, then builds the native C++ dependencies for both SDKs.
    stage = work / "native-dependencies"
    run(
        "python3", source / "tools/build_apple.py", "--with-client",
        "--deployment-target", DEPLOYMENT_TARGET, "--output", stage,
    )

    shutil.copyfile(UPSTREAM / "download_apple.mm", source / "src/client/download_apple.mm")
    shutil.copyfile(UPSTREAM / "sms_challenge.hpp", source / "src/client/sms_challenge.hpp")
    shutil.copyfile(UPSTREAM / "lc_store_native_download.h", source / "include/lc_store_native_download.h")
    run(
        "git", "restore", "--source=HEAD",
        "src/client/apple_plist.cpp", "src/client/authentication.cpp",
        "src/client/client.cpp", "src/client/store.cpp", "src/testflight/protocol.cpp",
        "include/apple_auth/client.hpp", "include/apple_auth/client_c_api.h",
        "src/api/client_api.cpp", "swift/AppleAuth/Sources/AppleAuth/Models.swift",
        "swift/AppleAuth/Sources/AppleAuth/Device.swift", cwd=source,
    )
    run("git", "apply", UPSTREAM / "apple-auth-ios-login.patch", cwd=source)

    cmake_file = source / "CMakeLists.txt"
    pristine = subprocess.check_output(
        ["git", "show", "HEAD:CMakeLists.txt"], cwd=source, text=True
    )
    configured = replace_once(
        pristine,
        "project(apple_auth VERSION 0.1.3 LANGUAGES C CXX)",
        "project(apple_auth VERSION 0.1.3 LANGUAGES C CXX)\nenable_language(OBJCXX)",
        "Objective-C++ language",
    )
    configured = replace_once(
        configured,
        "AND (NOT APPLE_AUTH_WITH_CLIENT OR NOT APPLE_AUTH_WITH_CURL)",
        "AND NOT APPLE_AUTH_WITH_CLIENT",
        "iOS client dependency check",
    )
    configured = replace_once(
        configured,
        "if(WIN32)\n        find_package(libzip",
        "if(APPLE OR WIN32)\n        find_package(libzip",
        "Apple libzip dependency",
    )
    configured = replace_once(
        configured,
        "src/client/download.cpp",
        "src/client/download_apple.mm",
        "Apple URLSession downloader",
    )
    configured = replace_once(
        configured,
        "target_include_directories(apple_auth_client PRIVATE ${lzfse_SOURCE_DIR}/src)",
        "set_source_files_properties(src/client/download_apple.mm PROPERTIES COMPILE_OPTIONS -fobjc-arc)\n"
        "    set_target_properties(apple_auth_client PROPERTIES OBJCXX_STANDARD 20 OBJCXX_STANDARD_REQUIRED TRUE)\n"
        "    target_include_directories(apple_auth_client PRIVATE ${lzfse_SOURCE_DIR}/src)",
        "Objective-C++ downloader settings",
    )
    cmake_file.write_text(configured, encoding="utf-8")

    frameworks: list[Path] = []
    for sdk in ("iphoneos", "iphonesimulator"):
        folder = work / sdk
        prefix = folder / "libzip-install"
        sdk_flags = [
            "-G", "Ninja", "-DCMAKE_SYSTEM_NAME=iOS",
            f"-DCMAKE_OSX_SYSROOT={sdk}", "-DCMAKE_OSX_ARCHITECTURES=arm64",
            f"-DCMAKE_OSX_DEPLOYMENT_TARGET={DEPLOYMENT_TARGET}",
            "-DCMAKE_BUILD_TYPE=Release", "-DBUILD_SHARED_LIBS=OFF",
        ]
        run(
            "cmake", "-S", libzip, "-B", folder / "libzip", *sdk_flags,
            "-DENABLE_COMMONCRYPTO=OFF", "-DENABLE_GNUTLS=OFF",
            "-DENABLE_MBEDTLS=OFF", "-DENABLE_OPENSSL=OFF", "-DENABLE_BZIP2=OFF",
            "-DENABLE_LZMA=OFF", "-DENABLE_ZSTD=OFF", "-DBUILD_TOOLS=OFF",
            "-DBUILD_REGRESS=OFF", "-DBUILD_EXAMPLES=OFF", "-DBUILD_DOC=OFF",
            f"-DCMAKE_INSTALL_PREFIX={prefix}",
        )
        run("cmake", "--build", folder / "libzip", "--target", "install", "--parallel", "3")

        mbedtls = stage / sdk / "dependencies"
        cmake_prefix = f"{prefix};{mbedtls};{stage / 'json-install'}"
        run(
            "cmake", "-S", source, "-B", folder / "auth", *sdk_flags,
            f"-DCMAKE_PREFIX_PATH={cmake_prefix}",
            f"-DCMAKE_FIND_ROOT_PATH={cmake_prefix}",
            "-DAPPLE_AUTH_WITH_CLIENT=ON", "-DAPPLE_AUTH_WITH_CURL=OFF",
            "-DAPPLE_AUTH_WITH_TESTFLIGHT=ON", "-DAPPLE_AUTH_BUILD_EXAMPLES=OFF",
        )
        run("cmake", "--build", folder / "auth", "--parallel", "3")
        install = folder / "auth-install"
        run("cmake", "--install", folder / "auth", "--prefix", install)
        lzfse_license = install / "share/apple_auth/licenses/LZFSE.txt"
        tracked_lzfse_license = PACKAGE / "Licenses/LZFSE.txt"
        if not lzfse_license.is_file() or not tracked_lzfse_license.is_file() or \
                lzfse_license.read_bytes() != tracked_lzfse_license.read_bytes():
            raise RuntimeError("The pinned LZFSE license is missing or differs from the tracked notice")

        library = folder / "libapple_auth.a"
        archives = (
            sorted((install / "lib").glob("*.a"))
            + sorted((mbedtls / "lib").rglob("*.a"))
            + sorted((prefix / "lib").glob("*.a"))
        )
        if not archives:
            raise RuntimeError(f"No native AppleAuth archives produced for {sdk}")
        run("xcrun", "libtool", "-static", "-o", library, *archives)

        headers = install / "include"
        shutil.copyfile(
            source / "include/lc_store_native_download.h",
            headers / "lc_store_native_download.h",
        )
        public_headers = (
            "apple_auth/c_api.h",
            "apple_auth/client_c_api.h",
            "apple_auth/client_export.h",
            "apple_auth/export.h",
            "lc_store_native_download.h",
        )
        missing_headers = [name for name in public_headers if not (headers / name).is_file()]
        if missing_headers:
            raise RuntimeError(f"Missing AppleAuth framework headers: {', '.join(missing_headers)}")
        framework = folder / "apple_auth.framework"
        (framework / "Headers").mkdir(parents=True)
        (framework / "Modules").mkdir(parents=True)
        shutil.copyfile(library, framework / "apple_auth")
        shutil.copytree(headers, framework / "Headers", dirs_exist_ok=True)
        (framework / "Modules/module.modulemap").write_text(
            'framework module apple_auth {\n'
            '  header "apple_auth/c_api.h"\n'
            '  header "apple_auth/client_c_api.h"\n'
            '  header "apple_auth/client_export.h"\n'
            '  header "apple_auth/export.h"\n'
            '  header "lc_store_native_download.h"\n'
            '  export *\n'
            '}\n',
            encoding="utf-8",
        )
        info = {
            "CFBundleExecutable": "apple_auth",
            "CFBundleIdentifier": "org.livecontainer.appleauth",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "apple_auth",
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": "0.1.3",
            "CFBundleVersion": "1",
        }
        with (framework / "Info.plist").open("wb") as plist:
            plistlib.dump(info, plist, fmt=plistlib.FMT_XML, sort_keys=True)
        frameworks.append(framework)

    artifact = PACKAGE / "Artifacts/apple_auth.xcframework"
    artifact.parent.mkdir(parents=True, exist_ok=True)
    if artifact.exists():
        if artifact.is_symlink() or artifact.resolve().parent != artifact.parent.resolve():
            raise RuntimeError(f"Unsafe XCFramework output: {artifact}")
        shutil.rmtree(artifact)
    create_args: list[object] = ["xcodebuild", "-create-xcframework"]
    for framework in frameworks:
        create_args += ["-framework", framework]
    create_args += ["-output", artifact]
    run(*create_args)
    print(f"Built native AppleAuth XCFramework at {artifact}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True)
    args = parser.parse_args()
    if not shutil.which("cmake") or not shutil.which("ninja"):
        parser.error("CMake and Ninja are required (Xcode command line tools are also required)")
    build(args.work.resolve())
