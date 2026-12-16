# MaccessHub build helpers. `make` regenerates the Xcode project and builds.
APP      = MaccessHub
BUILD    = build
CONFIG  ?= Debug
PRODUCT  = $(BUILD)/Build/Products/$(CONFIG)/$(APP).app

.PHONY: all gen build run install clean check

all: build

gen:
	xcodegen generate

# Sign local builds with the same Developer ID identity releases use. macOS
# ties privacy grants (Accessibility, Input Monitoring, Automation) to the
# signing identity, so a Sparkle update from a differently signed local build
# would silently lose them.
DEVID := $(shell security find-identity -v -p codesigning 2>/dev/null | grep 'Developer ID Application' | head -1 | sed -E 's/.*"(.*)".*/\1/')
ifneq ($(DEVID),)
SIGNING = CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$(DEVID)" OTHER_CODE_SIGN_FLAGS="--timestamp --options=runtime"
endif

build: gen
	xcodebuild -project $(APP).xcodeproj -scheme $(APP) -configuration $(CONFIG) \
	  -derivedDataPath $(BUILD) $(SIGNING) build | tail -20

# Wait for the old instance to exit; otherwise `open` sees it as still
# running and the relaunch is silently dropped.
define relaunch
	pkill -x $(APP) || true
	while pgrep -x $(APP) >/dev/null; do sleep 0.2; done
	open $(1)
endef

run: build
	$(call relaunch,$(PRODUCT))

# Copy the built app into /Applications and relaunch it.
install: CONFIG = Release
install: build
	pkill -x $(APP) || true
	while pgrep -x $(APP) >/dev/null; do sleep 0.2; done
	rm -rf /Applications/$(APP).app
	cp -R $(PRODUCT) /Applications/$(APP).app
	open /Applications/$(APP).app

clean:
	rm -rf $(BUILD) $(APP).xcodeproj

# Assertion checks for logic that has no UI. Builds only the files involved.
check:
	swiftc -Onone -parse-as-library -o $(BUILD)/disk-click-check Tests/DiskClickCheck.swift \
	  Sources/MaccessHub/Features/DiskSounds/DiskClick.swift
	$(BUILD)/disk-click-check
	swiftc -Onone -parse-as-library -o $(BUILD)/related-sounds-check Tests/RelatedSoundsCheck.swift \
	  Sources/MaccessHub/Sound/SoundEvent.swift
	$(BUILD)/related-sounds-check
	swiftc -Onone -parse-as-library -o $(BUILD)/folder-watch-check Tests/FolderWatchCheck.swift \
	  Sources/MaccessHub/Features/EventSounds/FolderChanges.swift
	$(BUILD)/folder-watch-check
	swiftc -Onone -parse-as-library -o $(BUILD)/progress-pulse-check Tests/ProgressPulseCheck.swift \
	  Sources/MaccessHub/Sound/ProgressPulse.swift
	$(BUILD)/progress-pulse-check
	swiftc -Onone -parse-as-library -o $(BUILD)/indent-beeper-check Tests/IndentBeeperCheck.swift \
	  Sources/MaccessHub/Sound/ToneSynth.swift \
	  Sources/MaccessHub/Features/IndentBeeper/IndentLogic.swift
	$(BUILD)/indent-beeper-check
