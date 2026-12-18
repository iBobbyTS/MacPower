"""构建四份只用于库依赖检查的 arm64e 样本，不调用 kmutil 或安装扩展。"""
import argparse
import hashlib
from pathlib import Path
import plistlib
import subprocess

SAMPLES = [
    ("Clock", None, None),
    ("PMGR", "ApplePMGR", "__ZN12ApplePMGRNub22getCPUPerformanceLimitEj"),
    ("CLPC", "AppleT6041CLPC", "__ZNK4clpc3cpu10DVFManager24getCurrentEffectiveLimitEj"),
    ("PPM", "ApplePassthroughPPM",
     "__ZN23ApplePPMBatteryModel4RC19getPmaxCurrentLimitEPN16SystemLoadInputs26CurrentLimitConfigurationsEf"),
]

def output(*args):
    return subprocess.check_output(args, text=True).strip()

def build(dest):
    src = Path(__file__).with_name("DependencySample.c").resolve()
    sdk = Path(output("xcrun", "--show-sdk-path"))
    clang = output("xcrun", "--find", "clang")
    common = [clang, "-isysroot", sdk, "-arch", "arm64e", "-mmacosx-version-min=27.0"]
    dest.mkdir(parents=True, exist_ok=True)
    print("源码 SHA-256", hashlib.sha256(src.read_bytes()).hexdigest(), flush=True)
    for label, provider, reference in SAMPLES:
        name = "Dependency" + label
        bid = "local.research." + name
        bundle = dest / (name + ".kext") / "Contents"
        binary = bundle / "MacOS" / name
        binary.parent.mkdir(parents=True, exist_ok=False)
        obj = dest / (name + ".o")
        libraries = {"com.apple.kpi.mach": "8.0"}
        options = ["-DSAMPLE_ID=" + bid]
        if provider:
            libraries["com.apple.driver." + provider] = "1"
            options.append('-DEXTRA_REFERENCE="' + reference + '"')
        props = dict(CFBundlePackageType="KEXT", CFBundleExecutable=name,
                     CFBundleName=name, CFBundleVersion="1.0", CFBundleIdentifier=bid,
                     CFBundleInfoDictionaryVersion="6.0", OSBundleLibraries=libraries)
        (bundle / "Info.plist").write_bytes(plistlib.dumps(props))
        subprocess.run(common + ["-mkernel", "-DKERNEL", "-DKERNEL_MODULE",
            "-nostdinc", "-isystem", sdk / "System/Library/Frameworks/Kernel.framework/Headers",
            "-isystem", Path(output(clang, "-print-resource-dir")) / "include",
            "-O2", "-Wall", "-Wextra", "-Werror"] + options + ["-c", src, "-o", obj], check=True)
        subprocess.run(common + ["-nostdlib", "-Wl,-kext", obj, "-lkmod", "-o", binary], check=True)
        found = set(output("nm", "-u", binary).split())
        expected = {"_mach_absolute_time"}
        if reference:
            expected.add(reference)
        if "kext bundle arm64e" not in output("file", binary) or found != expected:
            raise RuntimeError(f"{label} 架构或引用不符 {found}")
        print(name, hashlib.sha256(binary.read_bytes()).hexdigest(), sorted(found), flush=True)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="新的样本目录，不覆盖已有样本")
    args = parser.parse_args()
    build(args.destination.resolve())
