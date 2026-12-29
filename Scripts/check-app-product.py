"""Validate Lumivo's App Store connection capabilities without contacting Apple."""
import argparse
import datetime
import plistlib
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "LumivoApp"
BUNDLE = "com.misswell.Lumivo"
ALTERNATE_ICONS = {"AppIconLight", "AppIconDark"}
CAPABILITIES = ("com.apple.developer.networking.HotspotConfiguration",
                "com.apple.developer.networking.wifi-info")
PURPOSES = ("NSBluetoothAlwaysUsageDescription", "NSLocalNetworkUsageDescription",
            "NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription")


def require(condition, message):
    if not condition:
        raise SystemExit("Product check failed — " + message)


def read_plist(*command):
    result = subprocess.run(command, capture_output=True)
    require(result.returncode == 0, f"could not read {command[0]} metadata")
    return plistlib.loads(result.stdout)


def plist(path):
    return read_plist("plutil", "-convert", "xml1", "-o", "-", str(path))


def capabilities(entitlements, origin):
    for key in CAPABILITIES:
        require(entitlements.get(key) is True, f"{origin} lacks {key}")


def resources(info, folder):
    require(info.get("NSAccessorySetupKitSupports") == ["WiFi"],
            "S9 uses Wi-Fi-only AccessorySetupKit and independent Core Bluetooth discovery")
    require(not any(key.startswith("NSAccessorySetupBluetooth") for key in info),
            "unexpected Bluetooth picker restrictions")
    for locale in ("en", "zh-Hans"):
        messages = plist(folder / (locale + ".lproj") / "InfoPlist.strings")
        for key in PURPOSES:
            require(info.get(key, "").strip() and messages.get(key, "").strip(),
                    f"missing {locale} explanation for {key}")
    manifest = plist(folder / "PrivacyInfo.xcprivacy")
    require(manifest.get("NSPrivacyTracking") is False, "review tracking declaration")
    require(not info.get("NSAppTransportSecurity", {}).get("NSAllowsArbitraryLoads"),
            "unexpected global transport exception")


def project():
    objects = plist(ROOT / "Lumivo.xcodeproj" / "project.pbxproj")["objects"]
    target = next(o for o in objects.values()
                  if o.get("isa") == "PBXNativeTarget" and o.get("name") == "Lumivo")
    configs = objects[target["buildConfigurationList"]]["buildConfigurations"]
    require({"Debug", "Release"} <= {objects[c]["name"] for c in configs}, "missing configuration")
    for config in configs:
        settings = objects[config]["buildSettings"]
        require(settings["PRODUCT_BUNDLE_IDENTIFIER"] == BUNDLE, "unexpected app identifier")
        alternates = settings.get("ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES", [])
        if isinstance(alternates, str):
            alternates = alternates.split()
        require(settings.get("ASSETCATALOG_COMPILER_APPICON_NAME") == "AppIcon"
                and ALTERNATE_ICONS <= set(alternates), "missing app icon configuration")
        capabilities(plist(ROOT / settings["CODE_SIGN_ENTITLEMENTS"]), objects[config]["name"])
        resources(plist(ROOT / settings["INFOPLIST_FILE"]), APP / "Resources")
    print("Product settings and localized privacy resources passed")


def distribution(entitlements, origin):
    require(entitlements.get("application-identifier", "").endswith("." + BUNDLE),
            f"{origin} is not for Lumivo")
    require(not entitlements.get("get-task-allow"), f"{origin} permits debugging")
    capabilities(entitlements, origin)


def check_distribution_resources(app):
    # SwiftPM copies resource bundles even if the simulator-only code is compiled out.
    samples = ROOT / "Packages/LumivoCore/Sources/CameraSimulator/Samples"
    filenames = {item.name for item in samples.iterdir() if item.is_file()}
    require(not any(item.name.endswith("_CameraSimulator.bundle") or item.name in filenames
                    for item in app.rglob("*")),
            "CameraSimulator fixtures in distribution app. Exclude the simulator product from the archive target.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", type=Path, help="Check a distribution provisioning profile")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--signed-app", type=Path, help="Verify an exported, signed .app")
    group.add_argument("--unsigned-app", type=Path, help="Check Release resources only")
    args = parser.parse_args()
    project()
    if args.profile:
        profile = read_plist("security", "cms", "-D", "-i", str(args.profile))
        require(profile["ExpirationDate"] > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None),
                "distribution profile expired")
        require("ProvisionedDevices" not in profile and not profile.get("ProvisionsAllDevices"),
                "profile is not for App Store distribution")
        distribution(profile["Entitlements"], "distribution profile")
        print("Distribution profile passed")
    app = args.signed_app or args.unsigned_app
    if app:
        info = plist(app / "Info.plist")
        require(info["CFBundleIdentifier"] == BUNDLE, "unexpected built app identifier")
        resources(info, app)
        require((app / "Assets.car").is_file() and any(app.glob("AppIcon*.png")),
                "missing app icon or asset catalog")
        icons = info.get("CFBundleIcons", {})
        require(icons.get("CFBundlePrimaryIcon", {}).get("CFBundleIconName") == "AppIcon",
                "missing primary app icon")
        for name in ALTERNATE_ICONS:
            require(icons.get("CFBundleAlternateIcons", {}).get(name, {}).get("CFBundleIconName") == name,
                    f"missing alternate app icon {name}")
        executable = (app / info["CFBundleExecutable"]).read_bytes()
        for marker in (b"Mock Camera", b"-LumivoProbeS9", b"-LumivoRadioTest", b"-LumivoDirectoryFixture",
                       b"-LumivoWiFiRecoveryTest", b"-LumivoSavedRouteTest", b"LumivoTrace ",
                       b"connection-milestones.txt", b"LUMIVO_UI_TEST_STORE"):
            require(marker not in executable, "debug-only marker in device binary")
        print("Release resources and device binary marker checks passed")
    if args.signed_app:
        check_distribution_resources(app)
        require(subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)],
                               capture_output=True).returncode == 0, "invalid signature")
        distribution(read_plist("codesign", "-d", "--entitlements", ":-", str(app)), "signed app")
        print("Signed application capabilities passed")
