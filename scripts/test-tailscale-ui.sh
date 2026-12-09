#!/usr/bin/env bash
set -euo pipefail

evidence="$PWD/tailscale-ui-evidence"
work="$RUNNER_TEMP/tailscale-settings-ui"
mkdir -p "$evidence" "$work"

if [[ -n "${ZE_SHARE_SEARCH_SIM_APP:-}" && -d "$ZE_SHARE_SEARCH_SIM_APP" ]]; then
    app="$ZE_SHARE_SEARCH_SIM_APP"
else
    bash scripts/build-share-search-simulator.sh 2>&1 | tee "$evidence/simulator-build.log"
    app="$(cat share-search-simulator-app-path.txt)"
fi

test -s "$app/Ze"
test -f "$app/Info.plist"
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
test "$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$app/Info.plist")" = "16.0"
nm -gU "$app/Ze" 2>/dev/null | grep -F '_ZeTailscaleHandle' >/dev/null || {
    echo "The production simulator app does not link the Tailscale C bridge." >&2
    exit 1
}
cp "$app/Info.plist" "$evidence/app-info.plist"

python3 - "$RUNNER_TEMP" "$PWD" <<'PY'
import importlib.util, pathlib, sys
work = pathlib.Path(sys.argv[1]) / "tailscale-settings-ui"
spec = importlib.util.spec_from_file_location("share_xcui_driver", "scripts/share-xcui-driver.py")
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)
driver.DRIVER = pathlib.Path("scripts/TailscaleSettingsUITests.swift").read_text(encoding="utf-8")
driver.write_project(work)
PY

xcodebuild build-for-testing \
    -project "$work/ShareDriver.xcodeproj" \
    -scheme ShareDriver \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$work/DerivedData" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= \
    DEVELOPMENT_TEAM= ONLY_ACTIVE_ARCH=YES \
    > "$evidence/test-driver-build.log" 2>&1 || {
        cat "$evidence/test-driver-build.log"
        exit 1
    }

device="$(xcrun simctl list devices available --json | python3 -c 'import json,sys; data=json.load(sys.stdin); xs=[d for runtime,devices in data["devices"].items() if "iOS" in runtime for d in devices if d["name"].startswith("iPhone")]; assert xs, "No iPhone simulator available"; print(next((d["udid"] for d in xs if d["state"]=="Booted"), xs[0]["udid"]))')"
xcrun simctl boot "$device" 2>/dev/null || true
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"

python3 - "$work" "$app" "$bundle" <<'PY'
import pathlib, plistlib, sys
work=pathlib.Path(sys.argv[1]); products=work/"DerivedData/Build/Products"
runs=list(products.glob("*.xctestrun"))
assert len(runs)==1, runs
data=plistlib.loads(runs[0].read_bytes())
targets=[t for c in data.get("TestConfigurations",[]) for t in c.get("TestTargets",[])] if "TestConfigurations" in data else [v for k,v in data.items() if not k.startswith("__")]
assert len(targets)==1, targets
for target in targets:
    target["UITargetAppPath"]=sys.argv[2]
    target["UITargetAppBundleIdentifier"]=sys.argv[3]
    target.setdefault("EnvironmentVariables", {}).update(ZE_LAYOUT_BUNDLE=sys.argv[3])
(products/"TailscaleSettings.xctestrun").write_bytes(plistlib.dumps(data))
PY

set +e
xcodebuild test-without-building \
    -xctestrun "$work/DerivedData/Build/Products/TailscaleSettings.xctestrun" \
    -destination "platform=iOS Simulator,id=$device" \
    -parallel-testing-enabled NO \
    -maximum-concurrent-test-simulator-destinations 1 \
    -resultBundlePath "$evidence/TailscaleSettings.xcresult" \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 90 \
    > "$evidence/ui-test.log" 2>&1
result=$?
set -e
cat "$evidence/ui-test.log"
xcrun xcresulttool export attachments \
    --path "$evidence/TailscaleSettings.xcresult" \
    --output-path "$evidence/screenshots" || true
xcrun simctl io "$device" screenshot "$evidence/final-screen.png" || true
exit "$result"
