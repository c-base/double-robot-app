# Build, run and test without opening Xcode. See README.md / CLAUDE.md.

# Simulator name (as in `xcrun simctl list devices available`), or set SIM_UDID directly.
SIM ?= iPad Pro 11-inch (M5)
lparen := (
SIM_UDID ?= $(shell xcrun simctl list devices available | grep -F "    $(SIM) $(lparen)" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
# Device UDID or name from `xcrun devicectl list devices`.
DEVICE ?=
# run-sim: SIM_GUI=0 skips opening Simulator.app, CONSOLE=0 returns right after launching
# instead of attaching to the app's stdout/stderr. SIM_ARGS are passed to the app,
# e.g. SIM_ARGS="-HTTPSPort 9443 -HTTPPort 9080".
SIM_GUI ?= 1
CONSOLE ?= 1
SIM_ARGS ?=
# Extra xcodebuild flags; XB_FLAGS= shows the full build log.
XB_FLAGS ?= -quiet

DD := build/DerivedData
XB := xcodebuild -project DoubleRobot.xcodeproj -scheme DoubleRobot -configuration Debug \
	-derivedDataPath $(DD) -clonedSourcePackagesDirPath build/SourcePackages $(XB_FLAGS)
SIM_APP := $(DD)/Build/Products/Debug-iphonesimulator/DoubleRobot.app
DEV_APP := $(DD)/Build/Products/Debug-iphoneos/DoubleRobot.app
bundle_id = $$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$(1)/Info.plist")

.PHONY: gen build-sim run-sim stop-sim logs-sim test dev-server build-device install-device run-device clean sim-check device-check

gen:
	scripts/gen-cert.sh
	xcodegen generate --quiet

sim-check:
	@test -n "$(SIM_UDID)" || { echo "No available simulator named '$(SIM)'. Set SIM=<name> or SIM_UDID=<udid>."; exit 1; }

build-sim: gen sim-check
	$(XB) -destination 'platform=iOS Simulator,id=$(SIM_UDID)' CODE_SIGNING_ALLOWED=NO build

run-sim: build-sim
	xcrun simctl boot "$(SIM_UDID)" 2>/dev/null || true
	@if [ "$(SIM_GUI)" = "1" ]; then open -a Simulator; fi
	xcrun simctl bootstatus "$(SIM_UDID)" -b >/dev/null
	xcrun simctl install "$(SIM_UDID)" "$(SIM_APP)"
	xcrun simctl privacy "$(SIM_UDID)" grant microphone $(call bundle_id,$(SIM_APP)) || true
	SIMCTL_CHILD_WEB_ROOT="$(CURDIR)/Web" xcrun simctl launch --terminate-running-process \
		$(if $(filter 1,$(CONSOLE)),--console-pty) "$(SIM_UDID)" $(call bundle_id,$(SIM_APP)) $(SIM_ARGS)

stop-sim: sim-check
	xcrun simctl terminate "$(SIM_UDID)" $(call bundle_id,$(SIM_APP)) || true

logs-sim: sim-check
	xcrun simctl spawn "$(SIM_UDID)" log stream --level debug --predicate 'subsystem == "doublerobot"'

test:
	swift test --package-path Packages/DoubleKit

dev-server:
	scripts/gen-cert.sh
	swift run --package-path Packages/DoubleKit double-dev-server --web "$(CURDIR)/Web" --port 8080 \
		--tls-port 8443 --p12 Generated/server.p12 --p12-password doublerobot

device-check:
	@test -f Config/Local.xcconfig || { echo "Device builds need Config/Local.xcconfig (copy Config/Local.xcconfig.example)."; exit 1; }

# -allowProvisioningUpdates needs an Xcode-signed-in account, or add
# -authenticationKeyPath/-authenticationKeyID/-authenticationKeyIssuerID via XB_FLAGS.
build-device: device-check gen
	$(XB) -destination 'generic/platform=iOS' -allowProvisioningUpdates build

install-device:
	@test -n "$(DEVICE)" || { echo "Set DEVICE=<udid or name> (xcrun devicectl list devices)."; exit 1; }
	xcrun devicectl device install app --device "$(DEVICE)" "$(DEV_APP)"

run-device: install-device
	xcrun devicectl device process launch --device "$(DEVICE)" --terminate-existing --console $(call bundle_id,$(DEV_APP))

clean:
	rm -rf build DoubleRobot.xcodeproj Packages/DoubleKit/.build
