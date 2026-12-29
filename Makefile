APP_ID := org.lumabridge.app
export CODE_SIGN_IDENTITY ?= -

# An archive must never share mutable products with a developer-signed build.
ifneq (,$(filter release,$(MAKECMDGOALS)))
ifneq ($(APP_ID):$(CODE_SIGN_IDENTITY),org.lumabridge.app:-)
$(error Release archives require the default bundle ID and ad-hoc signing)
endif
WORK := Export
else
WORK := Stage
endif

STAGE := .build/$(WORK)/Release/LumaBridge.app
TOOLS := $(STAGE)/Contents/MacOS
CONTROL := $(STAGE)/Contents/PlugIns/BrightnessControl.appex
BANNER := .build/$(WORK)/banner
BANNER_SOURCES := $(wildcard Sources/LumaBanner/*.swift) Sources/LumaBridge/BannerSupport.swift
APP := .build/$(if $(filter -,$(CODE_SIGN_IDENTITY)),Public,Bundle)/Release/LumaBridge.app
SIGN := /usr/bin/codesign --force --timestamp=none --sign "$$CODE_SIGN_IDENTITY"
SWIFT_LTO = $(shell xcrun swiftc -frontend -help-hidden | grep -qw -- '-temporary-force-llvm-full-lto' && echo '-Xfrontend -temporary-force-llvm-full-lto')

PREFIX := $(HOME)/Applications/LumaBridge.app
PLIST := $(HOME)/Library/LaunchAgents/$(APP_ID).plist
USER_ID := $(shell id -u)
DOMAIN := gui/$(USER_ID)
SERVICE := $(DOMAIN)/$(APP_ID)

.PHONY: build stage release test calibrate install start stop uninstall
build: stage .build/publish
	.build/publish "$(STAGE)" "$(APP)" "$(APP_ID)"
	ln -sf "$(patsubst .build/%,%,$(APP))/Contents/MacOS/LumaBridge" .build/LumaBridge

.build/publish: Support/Publish.swift
	@mkdir -p .build
	xcrun swiftc -swift-version 6 -Osize "$<" -o "$@"

$(BANNER)/SystemBannerUI.swiftmodule: Sources/LumaBanner/SystemBannerUI.swiftinterface Makefile
	@mkdir -p "$(@D)"
	xcrun swiftc -frontend -compile-module-from-interface "$<" -module-name SystemBannerUI \
		-sdk "$$(xcrun --show-sdk-path)" -module-cache-path "$(CURDIR)/$(BANNER)/modules" -o "$@"

$(BANNER)/LumaBanner: $(BANNER_SOURCES) $(BANNER)/SystemBannerUI.swiftmodule Makefile
	@set -e; sdk=$$(xcrun --show-sdk-path); \
		xcrun swiftc -swift-version 6 -parse-as-library -module-name LumaBanner \
		-sdk "$$sdk" -target arm64-apple-macos27.3 -Osize -whole-module-optimization -lto=llvm-full \
		-module-cache-path "$(CURDIR)/$(BANNER)/modules" -I "$(BANNER)" \
		-F "$$sdk/System/Library/PrivateFrameworks" -framework SystemBannerUI -Xlinker -no_adhoc_codesign \
		$(BANNER_SOURCES) -o "$@.tmp"; strip -x -T "$@.tmp"; mv -f "$@.tmp" "$@"

# Sign nested products first. Only the publisher may replace a running copy.
stage: $(BANNER)/LumaBanner
ifeq ($(WORK),Export)
	@rm -rf .build/Export/Release/LumaBridge.app
endif
	xcodebuild -quiet -project LumaBridge.xcodeproj -target LumaBridge -configuration Release \
		SYMROOT="$(CURDIR)/.build/$(WORK)" OBJROOT="$(CURDIR)/.build/Objects/$(WORK)" \
		CODE_SIGNING_ALLOWED=NO DEPLOYMENT_POSTPROCESSING=YES STRIP_STYLE=non-global \
		LUMA_APP_ID="$(APP_ID)" LUMA_SWIFT_LTO="$(SWIFT_LTO)" build
	install -m 755 $< "$(TOOLS)/LumaBanner"
	@$(SIGN) --identifier "$(APP_ID).Banner" "$(TOOLS)/LumaBanner"
	@$(SIGN) --entitlements Sources/BrightnessControl/BrightnessControl.entitlements "$(CONTROL)"
	@$(SIGN) "$(STAGE)"
	@/usr/bin/codesign --verify --deep --strict "$(STAGE)"

# Check the actual signatures, not just the requested build settings.
release: stage
	@set -e; for product in "$(STAGE)" "$(CONTROL)" "$(TOOLS)/LumaBanner"; do \
		/usr/bin/codesign -dv --verbose=4 "$$product" 2>&1 | grep -qx 'Signature=adhoc' || \
			{ echo 'Refusing to distribute a named signature.' >&2; exit 1; }; \
	done; cd "$(dir $(STAGE))"; archive=../../LumaBridge-macOS-arm64.zip; \
	tmp="$$archive.$$$$.zip"; trap 'rm -f "$$tmp"' EXIT; \
	ZIPOPT= /usr/bin/zip -qXr "$$tmp" LumaBridge.app -x '*/.DS_Store'; mv -f "$$tmp" "$$archive"
	@echo '.build/LumaBridge-macOS-arm64.zip'

test:
	swift test

calibrate:
	@.build/LumaBridge calibrate

install: build
	@if launchctl print "$(SERVICE)" >/dev/null 2>&1; then echo 'Run make stop first.'; exit 1; fi
	install -d "$(HOME)/Applications" "$(HOME)/Library/LaunchAgents" "$(HOME)/Library/Logs"
	.build/publish "$(APP)" "$(PREFIX)" "$(APP_ID)"
	install -m 644 Support/LaunchAgent.plist "$(PLIST)"
	plutil -replace Label -string "$(APP_ID)" "$(PLIST)"
	plutil -insert ProgramArguments.0 -string "$(PREFIX)/Contents/MacOS/LumaBridge" "$(PLIST)"
	plutil -replace StandardErrorPath -string "$(HOME)/Library/Logs/LumaBridge.log" "$(PLIST)"
	plutil -insert MachServices -json '{"$(APP_ID).control.$(USER_ID)":true}' "$(PLIST)"
	plutil -lint "$(PLIST)"

start:
	launchctl bootstrap $(DOMAIN) "$(PLIST)"

CHECK_APP = test "$$(plutil -extract CFBundleIdentifier raw "$(PREFIX)/Contents/Info.plist")" = "$(APP_ID)"

stop:
	@if [ -e "$(PREFIX)" ]; then $(CHECK_APP) && "$(PREFIX)/Contents/MacOS/LumaBridge" stop; fi
	@if launchctl print "$(SERVICE)" >/dev/null 2>&1; then launchctl bootout "$(SERVICE)"; fi

uninstall: stop
	@if [ -e "$(PREFIX)" ]; then $(CHECK_APP) && rm -rf "$(PREFIX)"; fi
	rm -f "$(PLIST)"
