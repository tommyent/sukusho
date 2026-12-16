#!/usr/bin/env python3
"""Link the fixture to an optimized, testable Release build, without the app entry point."""
from contextlib import contextmanager
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import time

repo = Path(__file__).resolve().parents[1]
dd = Path(sys.argv[1]).resolve()
arch = platform.machine()
products = dd / "Build/Products/Release"
objects = dd / f"Build/Intermediates.noindex/Screendrop.build/Release/Screendrop.build/Objects-normal/{arch}"
sparkle = dd / "SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
if not (objects / "AppEntry.o").exists():
    sys.exit("Build Release with SWIFT_COMPILATION_MODE=singlefile ENABLE_TESTABILITY=YES first.")

binary = dd / "LibraryEditorBenchmark"
guard = dd / "harness-guard.dylib"

def clear_defaults():
    # cfprefsd ignores CFFIXED_USER_HOME. Clear only this CLI's domain, including its cached values.
    result = subprocess.run(["/usr/bin/defaults", "delete", binary.name], capture_output=True, text=True)
    if result.returncode and "not found" not in result.stderr:
        sys.exit("Could not reset benchmark defaults: " + result.stderr)
    (Path.home() / "Library/Preferences" / f"{binary.name}.plist").unlink(missing_ok=True)

def run_measured(cmd, *, cwd, env):
    # Launch directly instead of through SIP-protected /usr/bin/time, which strips DYLD_INSERT_LIBRARIES.
    start = time.monotonic()
    proc = subprocess.Popen(cmd, cwd=cwd, env=env)
    _, status, rusage = os.wait4(proc.pid, 0)
    elapsed = time.monotonic() - start
    code = os.waitstatus_to_exitcode(status)
    if code != 0:
        raise subprocess.CalledProcessError(code, cmd)
    print(
        f"{elapsed:10.2f} real  {rusage.ru_utime:8.2f} user  {rusage.ru_stime:8.2f} sys  "
        f"{rusage.ru_maxrss}  maximum resident set size",
        file=sys.stderr,
    )


@contextmanager
def clean_defaults():
    clear_defaults()
    try:
        yield
    finally:
        clear_defaults()

subprocess.run([
    "xcrun", "clang", "-dynamiclib",
    "-framework", "Security", "-framework", "CoreGraphics", "-framework", "ApplicationServices",
    "-Wno-deprecated-declarations",
    "-o", str(guard), str(repo / "scripts/harness-guard.c"),
], check=True)

subprocess.run([
    "xcrun", "swiftc", "-O", "-parse-as-library", "-target", f"{arch}-apple-macos26.0",
    "-I", products, "-I", objects, "-F", sparkle, "-framework", "Sparkle",
    "-Xlinker", "-rpath", "-Xlinker", sparkle, products / "DockProgress.o",
    repo / "scripts/benchmark-library-editor.swift",
    *(o for o in sorted(objects.glob("*.o")) if o.name != "AppEntry.o"), "-o", binary,
], check=True)
with tempfile.TemporaryDirectory(prefix="library-editor-", dir=dd) as home:
    tmp = Path(home) / "tmp"
    tmp.mkdir()
    env = dict(
        os.environ,
        HOME=home,
        CFFIXED_USER_HOME=home,
        TMPDIR=str(tmp),
        HARNESS_TEMP_DIR=f"{tmp}/",
        DYLD_INSERT_LIBRARIES=str(guard),
    )
    selftest = subprocess.run([binary, "guard-selftest"], cwd=repo, env=env, capture_output=True, text=True, timeout=60)
    if selftest.returncode != 7 or "GUARD: blocked" not in selftest.stderr:
        sys.exit(f"STOP: harness-guard.dylib did not block keychain self-test (exit {selftest.returncode}: {selftest.stderr.strip()})")
    with clean_defaults():
        run_measured([binary, *sys.argv[2:]], cwd=repo, env=env)
    if sys.argv[2:] == ["library"]:
        ns = []
        for _ in range(12):
            with clean_defaults():
                ns.append(int(subprocess.check_output([binary, "first-library"], cwd=repo, env=env)))
        ms = sorted(t / 1e6 for t in ns[1:])
        print(f"First Library model ready (fresh process) median {ms[5]:.3f} ms, p95 {ms[-1]:.3f} ms")
