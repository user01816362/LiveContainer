#!/usr/bin/env python3
"""Build AppleAuth with the native Swift URLSession download transport."""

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
APPLE_AUTH_REVISION = "e262cd68a79be35258e85d859918bbdb5cdfe745"
LIBZIP_REVISION = "8e037534ccd62f444abbe4ce265443ee74bbfeb3"
DEPLOYMENT_TARGET = "27.0"
UPSTREAM_INPUT_SHA256 = {
    "apple-auth-ios-login.patch": "5acd8a8cd0642d84ddc99ca0d90e94a6695182fd1f42892b334a76ecb055505b",
    "store-license-diagnostics.patch": "bc711ac61f5728ba77e34baf7394c05cc1949170d3ad6c9018b0df18934efa7d",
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

    if (libzip / "LICENSE").read_bytes() != (PACKAGE / "Licenses/libzip.txt").read_bytes():
        raise RuntimeError("libzip license differs from the bundled notice")
    for patch_name in UPSTREAM_INPUT_SHA256:
        run("git", "apply", "--check", UPSTREAM / patch_name, cwd=source)

    # AppleAuth's pinned script fetches and SHA-256-verifies MbedTLS and
    # nlohmann/json, then builds the native C++ dependencies for both SDKs.
    stage = work / "native-dependencies"
    run(
        "python3", source / "tools/build_apple.py", "--with-client",
        "--deployment-target", DEPLOYMENT_TARGET, "--output", stage,
    )

    for patch_name in UPSTREAM_INPUT_SHA256:
        run("git", "apply", UPSTREAM / patch_name, cwd=source)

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
            "-DAPPLE_AUTH_WITH_DOWNLOADS=ON", "-DAPPLE_AUTH_BUILD_EXAMPLES=OFF",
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
        public_headers = ("c_api.h", "client_c_api.h", "client_export.h", "export.h")
        framework = folder / "apple_auth.framework"
        (framework / "Headers").mkdir(parents=True)
        (framework / "Modules").mkdir(parents=True)
        shutil.copyfile(library, framework / "apple_auth")
        for name in public_headers:
            source_header = (headers / "apple_auth" / name)
            shutil.copyfile(source_header, framework / "Headers" / name)
        (framework / "Modules/module.modulemap").write_text(
            'framework module apple_auth {\n'
            '  header "c_api.h"\n'
            '  header "client_c_api.h"\n'
            '  header "client_export.h"\n'
            '  header "export.h"\n'
            '  export *\n'
            '}\n',
            encoding="utf-8",
        )
        header_probe = folder / "apple_auth_header_probe.m"
        header_probe.write_text(
            "#import <apple_auth/client_c_api.h>\n",
            encoding="utf-8",
        )
        sdk_root = subprocess.check_output(
            ["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True
        ).strip()
        target = "arm64-apple-ios27.0" if sdk == "iphoneos" else "arm64-apple-ios27.0-simulator"
        module_cache = folder / "clang-module-cache"
        run(
            "xcrun", "clang", "-fmodules", "-fsyntax-only", "-x", "objective-c",
            "-target", target,
            "-isysroot", sdk_root, "-F", folder, f"-fmodules-cache-path={module_cache}",
            header_probe,
        )
        info = {
            "CFBundleExecutable": "apple_auth",
            "CFBundleIdentifier": "org.livecontainer.appleauth",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "apple_auth",
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": "0.1.5",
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
