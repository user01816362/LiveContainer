//
//  LCStudioBuildManager+MacCompanionScript.swift
//  LiveContainerSwiftUI
//
//  Embedded Python 3 Mac Companion LAN Xcode build server script.
//

import Foundation

extension LCStudioBuildManager {
    // MARK: - Mac Companion LAN Build Server Script

    /// Self-contained Python 3 LAN build daemon users can copy and run on any Mac
    /// with Xcode 27 installed to compile, sign, and stream `.app`/`.dylib`/`.ipa`
    /// artifacts straight back to LiveContainer Studio on iPhone.
    var macCompanionServerScript: String {
        #"""
        #!/usr/bin/env python3
        """LiveContainer Studio — Mac Companion LAN Xcode Builder
        Run on any Mac with Xcode 27 installed:
            python3 lc_studio_builder.py --port 8787 --token my-secret
        Then enter http://<your-mac-lan-ip>:8787 in Builder → Settings → Toolchain.
        """
        import argparse
        import base64
        import hmac
        import json
        import os
        import plistlib
        import re
        import shlex
        import shutil
        import socket
        import subprocess
        import tempfile
        import zipfile
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from pathlib import Path

        HOOK_SHIM_HEADER = """/* LCModuleHookShim.h — Clean-room C/ObjC runtime hook declarations (MIT/BSD) */
        #ifndef LC_MODULE_HOOK_SHIM_H
        #define LC_MODULE_HOOK_SHIM_H
        #include <stddef.h>
        #include <stdint.h>
        #include <stdbool.h>
        #include <objc/runtime.h>
        #ifdef __cplusplus
        extern "C" {
        #endif
        typedef const void *MSImageRef;
        MSImageRef MSGetImageByName(const char *file) __attribute__((weak_import));
        void *MSFindSymbol(MSImageRef image, const char *name) __attribute__((weak_import));
        void MSHookFunction(void *symbol, void *replace, void **result) __attribute__((weak_import));
        void MSHookMessageEx(Class _class, SEL message, IMP hook, IMP *old) __attribute__((weak_import));
        #ifndef LC_MODULE_CONSTRUCTOR
        #define LC_MODULE_CONSTRUCTOR __attribute__((constructor))
        #endif
        #ifdef __cplusplus
        }
        #endif
        #endif
        """


        def sanitize_ident(name: str) -> str:
            parts = [p for p in re.split(r"[^A-Za-z0-9]+", name) if p]
            joined = "".join(p[0].upper() + p[1:] for p in parts) or "StudioApp"
            return ("App" + joined) if joined[0].isdigit() else joined[:64]


        def safe_join(root: Path, rel: str) -> Path:
            rel_clean = rel.strip().lstrip("/")
            if not rel_clean or "\\" in rel_clean or "\x00" in rel_clean:
                raise ValueError(f"Unsafe relative path: {rel}")
            target = (root / rel_clean).resolve()
            root_resolved = root.resolve()
            if root_resolved != target and root_resolved not in target.parents:
                raise ValueError(f"Path traversal blocked: {rel}")
            return target


        def sanitize_plist_val(value):
            if value is None:
                return None
            if isinstance(value, (str, bool, int, float)):
                return value
            if isinstance(value, list):
                return [x for x in (sanitize_plist_val(v) for v in value) if x is not None]
            if isinstance(value, dict):
                out = {}
                for k, v in value.items():
                    sv = sanitize_plist_val(v)
                    if sv is not None:
                        out[str(k)] = sv
                return out
            return str(value)


        def zip_directory(src_dir: Path, zip_path: Path, prefix: str) -> None:
            with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                for path in sorted(src_dir.rglob("*")):
                    if path.is_symlink() or path.name == ".DS_Store":
                        continue
                    arcname = f"{prefix}/{path.relative_to(src_dir).as_posix()}"
                    if path.is_dir():
                        zf.writestr(arcname + "/", "")
                    else:
                        zf.write(path, arcname)


        def build_project(payload: dict) -> dict:
            project = payload.get("project") or {}
            settings = payload.get("settings") or {}
            files = payload.get("files") or []

            app_name = project.get("name") or "StudioApp"
            bundle_id = project.get("bundleIdentifier") or "com.livecontainer.studio.app"
            exec_name = sanitize_ident(app_name)
            target_type = settings.get("targetType") or "app"
            min_ios = (settings.get("minimumIOSVersion") or project.get("minimumIOSVersion") or "17.0").strip()
            swift_ver = (settings.get("swiftLanguageVersion") or "6").strip()
            strict_conc = (settings.get("strictConcurrency") or "complete").strip().lower()
            opt_level = (settings.get("optimizationLevel") or "debug").strip().lower()
            low_mem = bool(settings.get("lowMemoryMode") or False)
            conditions = [str(c).strip() for c in (settings.get("customCompilationConditions") or []) if str(c).strip()]
            extra_ld = [str(f).strip() for f in (settings.get("extraLinkerFlags") or []) if str(f).strip()]
            linked_fws = [str(f).strip() for f in (settings.get("linkedFrameworks") or []) if str(f).strip()]
            swift_flags = [str(f).strip() for f in (settings.get("swiftFlags") or []) if str(f).strip()]
            c_flags = [str(f).strip() for f in (settings.get("cFlags") or []) if str(f).strip()]
            bridging_hdr_rel = (settings.get("bridgingHeaderPath") or "").strip()
            info_entries = settings.get("infoPlistEntries") or {}
            marketing_ver = (settings.get("marketingVersion") or "1.0").strip() or "1.0"
            build_num = str(max(1, int(settings.get("buildNumber") or 1)))
            usage_descs = settings.get("usageDescriptions") or {}

            sdk_path = subprocess.check_output(
                ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True
            ).strip()
            sdk_ver = subprocess.check_output(
                ["xcrun", "--sdk", "iphoneos", "--show-sdk-version"], text=True
            ).strip()

            with tempfile.TemporaryDirectory(prefix="lc_studio_build_") as tmp:
                work = Path(tmp)
                src_root = work / "project"
                out_dir = work / "out"
                obj_dir = work / "obj"
                include_dir = work / "include"
                src_root.mkdir()
                out_dir.mkdir()
                obj_dir.mkdir()
                include_dir.mkdir()

                for item in files:
                    rel = item.get("relativePath") or ""
                    b64 = item.get("base64Content") or ""
                    dest = safe_join(src_root, rel)
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_bytes(base64.b64decode(b64))

                is_dylib = target_type in ("module_dylib", "tweak_dylib")
                is_framework = target_type == "framework"
                include_tests = target_type == "swift_tests"

                if is_dylib:
                    (include_dir / "LCModuleHookShim.h").write_text(HOOK_SHIM_HEADER)
                    (include_dir / "substrate.h").write_text(HOOK_SHIM_HEADER)
                    (include_dir / "CydiaSubstrate").mkdir(exist_ok=True)
                    (include_dir / "CydiaSubstrate" / "CydiaSubstrate.h").write_text(HOOK_SHIM_HEADER)

                def is_source_included(p: Path) -> bool:
                    return (
                        ".build" not in p.parts
                        and "agent" not in p.parts
                        and "Resources" not in p.parts
                        and (include_tests or "Tests" not in p.parts)
                    )

                swift_files = sorted(str(p) for p in src_root.rglob("*.swift") if is_source_included(p))
                c_exts = {".c", ".m", ".mm", ".cpp", ".cc", ".cxx"}
                c_files = sorted(p for p in src_root.rglob("*") if p.is_file() and p.suffix.lower() in c_exts and is_source_included(p))

                if not swift_files and not c_files:
                    return {
                        "succeeded": False,
                        "rawLog": "error: No .swift, .c, .m, .mm, or .cpp source files uploaded for compilation.\n",
                        "sdkVersion": sdk_ver,
                        "minimumIOSVersion": min_ios,
                        "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                    }

                raw_log = ""
                c_objects: list[str] = []
                has_cpp = any(p.suffix.lower() in (".cpp", ".cc", ".cxx", ".mm") for p in c_files)

                if opt_level in ("release", "speed", "-o", "o"):
                    swift_opt, clang_opt, is_opt = "-O", "-O2", True
                elif opt_level in ("size", "osize", "-osize", "-oz", "oz"):
                    swift_opt, clang_opt, is_opt = "-Osize", "-Oz", True
                else:
                    swift_opt, clang_opt, is_opt = "-Onone", "-O0", False

                # 1. Compile C / ObjC / C++ / ObjC++ sources via xcrun clang/clang++
                for idx, cf in enumerate(c_files):
                    ext = cf.suffix.lower()
                    is_objc = ext in (".m", ".mm")
                    is_cpp = ext in (".cpp", ".cc", ".cxx", ".mm")
                    obj_path = obj_dir / f"c_unit_{idx}_{cf.stem}.o"
                    c_cmd = [
                        "xcrun", "--sdk", "iphoneos", "clang++" if is_cpp else "clang",
                        "-c",
                        "-Wall",
                        "-Wextra",
                        "-target", f"arm64-apple-ios{min_ios}",
                        "-isysroot", sdk_path,
                        clang_opt,
                        "-I", str(src_root),
                        "-I", str(src_root / "Sources"),
                        "-I", str(src_root / "Headers"),
                        "-I", str(include_dir),
                    ]
                    if is_objc:
                        c_cmd += ["-fobjc-arc", "-Warc-retain-cycles"]
                    if is_cpp:
                        c_cmd.append("-std=c++20")
                    if not is_opt and not low_mem:
                        c_cmd += ["-g", "-DDEBUG"]
                    for cond in conditions:
                        c_cmd.append(f"-D{cond}")
                    for flag in c_flags:
                        c_cmd += shlex.split(flag)
                    c_cmd += [str(cf), "-o", str(obj_path)]

                    c_proc = subprocess.run(c_cmd, cwd=str(src_root), capture_output=True, text=True)
                    c_out = (c_proc.stdout or "") + (c_proc.stderr or "")
                    c_out = c_out.replace(str(src_root.resolve()) + "/", "").replace(str(src_root) + "/", "")
                    raw_log += c_out
                    if c_proc.returncode != 0 or not obj_path.exists():
                        return {
                            "succeeded": False,
                            "rawLog": raw_log or f"clang exited with status {c_proc.returncode}\n",
                            "sdkVersion": sdk_ver,
                            "minimumIOSVersion": min_ios,
                            "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                        }
                    c_objects.append(str(obj_path))

                # 2. Compile Swift and/or link final binary
                out_bin = out_dir / (f"{exec_name}.dylib" if (is_dylib or is_framework) else exec_name)
                if swift_files:
                    cmd = [
                        "xcrun", "--sdk", "iphoneos", "swiftc",
                        "-sdk", sdk_path,
                        "-target", f"arm64-apple-ios{min_ios}",
                        "-module-name", exec_name,
                        "-parse-as-library",
                        "-swift-version", swift_ver,
                        "-I", str(include_dir),
                    ]
                    if strict_conc in ("minimal", "targeted", "complete"):
                        cmd += ["-strict-concurrency=" + strict_conc]
                    cmd.append(swift_opt)
                    if not is_opt and not low_mem:
                        cmd += ["-g", "-D", "DEBUG"]
                    elif not is_opt:
                        cmd += ["-D", "DEBUG"]
                    for cond in conditions:
                        if cond != "DEBUG" or is_opt:
                            cmd += ["-D", cond]
                    if bridging_hdr_rel:
                        bh_path = safe_join(src_root, bridging_hdr_rel)
                        if bh_path.is_file():
                            cmd += ["-import-objc-header", str(bh_path)]
                    if is_dylib:
                        cmd += ["-emit-library", "-Xlinker", "-install_name", "-Xlinker", f"@rpath/{exec_name}.dylib"]
                    elif is_framework:
                        cmd += ["-emit-library", "-Xlinker", "-install_name", "-Xlinker", f"@rpath/{exec_name}.framework/{exec_name}"]
                    elif include_tests:
                        cmd += ["-enable-testing"]
                    for flag in swift_flags:
                        cmd += shlex.split(flag)
                    for fw in linked_fws:
                        fw_name = fw[:-10] if fw.endswith(".framework") else fw
                        if fw_name:
                            cmd += ["-framework", fw_name]
                    if has_cpp:
                        cmd += ["-Xlinker", "-lc++"]
                    for flag in extra_ld:
                        for tok in shlex.split(flag):
                            cmd += ["-Xlinker", tok]
                    cmd += swift_files + c_objects + ["-o", str(out_bin)]
                else:
                    cmd = [
                        "xcrun", "--sdk", "iphoneos", "clang++" if has_cpp else "clang",
                        "-target", f"arm64-apple-ios{min_ios}",
                        "-isysroot", sdk_path,
                        "-ObjC",
                        "-framework", "Foundation",
                        "-framework", "UIKit",
                    ]
                    if is_dylib:
                        cmd += ["-dynamiclib", "-install_name", f"@rpath/{exec_name}.dylib"]
                    elif is_framework:
                        cmd += ["-dynamiclib", "-install_name", f"@rpath/{exec_name}.framework/{exec_name}"]
                    for fw in linked_fws:
                        fw_name = fw[:-10] if fw.endswith(".framework") else fw
                        if fw_name:
                            cmd += ["-framework", fw_name]
                    for flag in extra_ld:
                        cmd += shlex.split(flag)
                    cmd += c_objects + ["-o", str(out_bin)]

                proc = subprocess.run(cmd, cwd=str(src_root), capture_output=True, text=True)
                step_log = (proc.stdout or "") + (proc.stderr or "")
                step_log = step_log.replace(str(src_root.resolve()) + "/", "").replace(str(src_root) + "/", "")
                raw_log += step_log

                if proc.returncode != 0 or not out_bin.exists():
                    return {
                        "succeeded": False,
                        "rawLog": raw_log or f"compiler exited with status {proc.returncode}\n",
                        "sdkVersion": sdk_ver,
                        "minimumIOSVersion": min_ios,
                        "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                    }

                if is_dylib:
                    subprocess.run(["codesign", "--force", "--sign", "-", str(out_bin)], check=False)
                    return {
                        "succeeded": True,
                        "rawLog": raw_log + f"\nBuilt {exec_name}.dylib (SDK {sdk_ver}).\n",
                        "dylibBase64": base64.b64encode(out_bin.read_bytes()).decode("ascii"),
                        "sdkVersion": sdk_ver,
                        "minimumIOSVersion": min_ios,
                        "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                    }

                if is_framework:
                    fw_dir = out_dir / f"{exec_name}.framework"
                    headers_dir = fw_dir / "Headers"
                    modules_dir = fw_dir / "Modules"
                    headers_dir.mkdir(parents=True)
                    modules_dir.mkdir(parents=True)
                    dest_fw_bin = fw_dir / exec_name
                    shutil.copy2(out_bin, dest_fw_bin)
                    os.chmod(dest_fw_bin, 0o755)
                    copied_hdrs: list[str] = []
                    for h_root in (src_root / "Headers", src_root / "Include", src_root / "Sources"):
                        if h_root.is_dir():
                            for hp in sorted(h_root.rglob("*.h")):
                                if not hp.is_symlink() and hp.name not in copied_hdrs:
                                    shutil.copy2(hp, headers_dir / hp.name)
                                    copied_hdrs.append(hp.name)
                    umbrella = f"{exec_name}.h"
                    if not (headers_dir / umbrella).exists():
                        u_lines = [f"// Umbrella header for {exec_name}.framework", "#import <Foundation/Foundation.h>", ""]
                        for h in copied_hdrs:
                            if h != umbrella:
                                u_lines.append(f"#import <{exec_name}/{h}>")
                        (headers_dir / umbrella).write_text("\n".join(u_lines) + "\n")
                    (modules_dir / "module.modulemap").write_text(
                        f'framework module {exec_name} {{\n  umbrella header "{umbrella}"\n  export *\n  module * {{ export * }}\n}}\n'
                    )
                    fw_info: dict = {
                        "CFBundleDevelopmentRegion": "en",
                        "CFBundleExecutable": exec_name,
                        "CFBundleIdentifier": bundle_id,
                        "CFBundleInfoDictionaryVersion": "6.0",
                        "CFBundleName": exec_name,
                        "CFBundlePackageType": "FMWK",
                        "CFBundleShortVersionString": marketing_ver,
                        "CFBundleVersion": build_num,
                        "MinimumOSVersion": min_ios,
                        "DTPlatformName": "iphoneos",
                        "DTSDKName": f"iphoneos{sdk_ver}",
                    }
                    for k, v in info_entries.items():
                        sv = sanitize_plist_val(v)
                        if str(k).strip() and sv is not None:
                            fw_info[str(k).strip()] = sv
                    (fw_dir / "Info.plist").write_bytes(plistlib.dumps(fw_info, fmt=plistlib.FMT_XML))
                    subprocess.run(["codesign", "--force", "--sign", "-", str(fw_dir)], check=False)
                    fw_zip = out_dir / f"{exec_name}.framework.zip"
                    zip_directory(fw_dir, fw_zip, f"{exec_name}.framework")
                    return {
                        "succeeded": True,
                        "rawLog": raw_log + f"\nBuilt {exec_name}.framework (SDK {sdk_ver}).\n",
                        "frameworkZipBase64": base64.b64encode(fw_zip.read_bytes()).decode("ascii"),
                        "sdkVersion": sdk_ver,
                        "minimumIOSVersion": min_ios,
                        "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                    }

                app_dir = out_dir / f"{exec_name}.app"
                app_dir.mkdir()
                dest_exec = app_dir / exec_name
                shutil.copy2(out_bin, dest_exec)
                os.chmod(dest_exec, 0o755)

                info: dict = {}
                res_dir = src_root / "Resources"
                if res_dir.is_dir():
                    for item in res_dir.iterdir():
                        if item.name == ".DS_Store" or item.is_symlink():
                            continue
                        if item.name == "Info.plist":
                            try:
                                info = plistlib.loads(item.read_bytes())
                            except Exception:
                                info = {}
                            continue
                        dest_item = app_dir / item.name
                        if item.is_dir():
                            shutil.copytree(item, dest_item, dirs_exist_ok=True)
                        else:
                            shutil.copy2(item, dest_item)

                info.setdefault("CFBundleDevelopmentRegion", "en")
                info["CFBundleDisplayName"] = app_name
                info["CFBundleExecutable"] = exec_name
                info["CFBundleIdentifier"] = bundle_id
                info["CFBundleInfoDictionaryVersion"] = "6.0"
                info["CFBundleName"] = exec_name
                info["CFBundlePackageType"] = "APPL"
                info["CFBundleShortVersionString"] = marketing_ver
                info["CFBundleVersion"] = build_num
                info["LSRequiresIPhoneOS"] = True
                info["MinimumOSVersion"] = min_ios
                info["DTPlatformName"] = "iphoneos"
                info["DTSDKName"] = f"iphoneos{sdk_ver}"
                info.setdefault("UIDeviceFamily", [1, 2])
                if "UILaunchScreen" not in info and "UILaunchStoryboardName" not in info:
                    info["UILaunchScreen"] = {}
                for k, v in info_entries.items():
                    sv = sanitize_plist_val(v)
                    if str(k).strip() and sv is not None:
                        info[str(k).strip()] = sv
                for k, v in usage_descs.items():
                    if str(k).strip() and str(v).strip():
                        info[str(k).strip()] = str(v).strip()

                (app_dir / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_XML))
                subprocess.run(["codesign", "--force", "--sign", "-", str(app_dir)], check=False)

                app_zip = out_dir / f"{exec_name}.app.zip"
                ipa_zip = out_dir / f"{exec_name}.ipa"
                zip_directory(app_dir, app_zip, f"{exec_name}.app")
                zip_directory(app_dir, ipa_zip, f"Payload/{exec_name}.app")

                return {
                    "succeeded": True,
                    "rawLog": raw_log + f"\nBuilt {exec_name}.app & IPA with Xcode iPhoneOS SDK {sdk_ver}.\n",
                    "appZipBase64": base64.b64encode(app_zip.read_bytes()).decode("ascii"),
                    "ipaBase64": base64.b64encode(ipa_zip.read_bytes()).decode("ascii"),
                    "sdkVersion": sdk_ver,
                    "minimumIOSVersion": min_ios,
                    "backendUsed": f"Mac Xcode Builder (SDK {sdk_ver})",
                }


        def detect_xcode_info() -> tuple[str, list[str]]:
            xcode_ver = ""
            try:
                out = subprocess.check_output(["xcodebuild", "-version"], text=True, stderr=subprocess.DEVNULL)
                lines = [line.strip() for line in out.splitlines() if line.strip()]
                if lines:
                    xcode_ver = lines[0]
            except Exception:
                xcode_ver = ""

            sdks: list[str] = []
            try:
                out = subprocess.check_output(["xcodebuild", "-showsdks"], text=True, stderr=subprocess.DEVNULL)
                for match in re.finditer(r"-sdk\s+(iphoneos[^\s]+)", out):
                    sdk_name = match.group(1).strip()
                    if sdk_name and sdk_name not in sdks:
                        sdks.append(sdk_name)
            except Exception:
                pass
            if not sdks:
                try:
                    ver = subprocess.check_output(
                        ["xcrun", "--sdk", "iphoneos", "--show-sdk-version"],
                        text=True,
                        stderr=subprocess.DEVNULL,
                    ).strip()
                    if ver:
                        sdks.append(f"iphoneos{ver}")
                except Exception:
                    pass
            return xcode_ver, sdks


        def make_handler(expected_token: str, custom_auth_header: str = ""):
            class Handler(BaseHTTPRequestHandler):
                def _send_json(self, status: int, body: dict):
                    raw = json.dumps(body).encode("utf-8")
                    self.send_response(status)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)

                def _authorized(self) -> bool:
                    if not expected_token:
                        return True
                    auth = self.headers.get("Authorization", "").strip()
                    if auth.lower().startswith("bearer "):
                        candidate = auth[7:].strip()
                        if hmac.compare_digest(candidate, expected_token):
                            return True
                    x_api_key = self.headers.get("X-API-Key", "").strip()
                    if x_api_key and hmac.compare_digest(x_api_key, expected_token):
                        return True
                    header_name = (custom_auth_header or os.environ.get("LC_BUILDER_AUTH_HEADER", "")).strip()
                    if header_name:
                        custom_val = self.headers.get(header_name, "").strip()
                        if custom_val and hmac.compare_digest(custom_val, expected_token):
                            return True
                    return False

                def do_GET(self):
                    if self.path.split("?", 1)[0].rstrip("/") == "/health":
                        if not self._authorized():
                            self._send_json(401, {"ok": False, "error": "Unauthorized token"})
                            return
                        xcode_ver, sdks = detect_xcode_info()
                        self._send_json(
                            200,
                            {
                                "ok": True,
                                "service": "livecontainer-studio-builder",
                                "xcode": xcode_ver,
                                "sdks": sdks,
                            },
                        )
                        return
                    self._send_json(404, {"error": "Not found"})

                def do_POST(self):
                    if self.path.split("?", 1)[0].rstrip("/") != "/api/build":
                        self._send_json(404, {"error": "Not found"})
                        return
                    if not self._authorized():
                        self._send_json(401, {"succeeded": False, "error": "Unauthorized token"})
                        return
                    try:
                        length = int(self.headers.get("Content-Length", "0"))
                        payload = json.loads(self.rfile.read(length).decode("utf-8"))
                        result = build_project(payload)
                        self._send_json(200, result)
                    except Exception as exc:
                        self._send_json(500, {"succeeded": False, "rawLog": f"error: {exc}\n", "error": str(exc)})

            return Handler


        def detect_lan_ip() -> str:
            try:
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                s.connect(("8.8.8.8", 80))
                ip = s.getsockname()[0]
                s.close()
                return ip
            except Exception:
                return "127.0.0.1"


        if __name__ == "__main__":
            parser = argparse.ArgumentParser(description="LiveContainer Studio Mac Companion Builder")
            parser.add_argument("--host", default="0.0.0.0")
            parser.add_argument("--port", type=int, default=8787)
            parser.add_argument("--token", default=os.environ.get("LC_BUILDER_TOKEN", ""), help="Optional auth token (Bearer, X-API-Key, or LC_BUILDER_AUTH_HEADER)")
            parser.add_argument("--auth-header", default=os.environ.get("LC_BUILDER_AUTH_HEADER", ""), help="Optional custom auth header name (or set LC_BUILDER_AUTH_HEADER)")
            args = parser.parse_args()
            lan_ip = detect_lan_ip()
            print(f"LiveContainer Studio Mac Companion Builder listening on http://{lan_ip}:{args.port}")
            print("Enter that URL in Builder → Settings → Toolchain → Remote Mac Xcode Builder.")
            ThreadingHTTPServer((args.host, args.port), make_handler(args.token, args.auth_header)).serve_forever()
        """#
    }
}
