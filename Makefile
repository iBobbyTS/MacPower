# 默认只编译采用公开接口的用户态工具。没有安装、加载或设置电源的目标。
OUT ?= outputs/build
CC = /usr/bin/clang
WARN := -Wall -Wextra -Werror
S := Sources/PowerSurvey
P := Sources/CapModel
OBJC := -arch arm64 -O2 -fobjc-arc $(WARN) -I$(S)
LINK := -framework Foundation -framework IOKit
FOLLOW_HEADERS = $(wildcard Sources/DomainControl/*.h) $(CPU_TABLE)
GPU_HEADERS := Sources/GPUControl/AGXAccess.h Sources/GPUControl/PowerLevels.h
COMMON := $(S)/main.m $(S)/SignalReview.m $(S)/SystemSnapshot.m
DOMAIN := $(S)/DomainTelemetry.m $(S)/LocalTelemetry.m
CPU_TABLE := Sources/ClusterFrequencies.h
DOMAIN_HEADERS := $(S)/DomainTelemetry.h $(S)/LocalTelemetry.h $(S)/SMCReadings.h $(CPU_TABLE)
.DEFAULT_GOAL := public
.PHONY: public extended test kernel-object domains gpu-window domain-test
public: $(OUT)/macpower-public
extended: $(OUT)/macpower-observe
domains: $(OUT)/macpower-domains
$(OUT)/macpower-domains: Research/DomainMeter.m $(DOMAIN) $(DOMAIN_HEADERS) Makefile | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=27.0 Research/DomainMeter.m $(DOMAIN) $(LINK) -lIOReport -o "$@"
# 只构建短测工具。不会自动启动或设置 AGX。
gpu-window: $(OUT)/gpu-window
$(OUT)/gpu-window: Research/GPUWindow.m $(GPU_HEADERS) Makefile | $(OUT)
	$(CC) $(OBJC) -framework IOKit -framework Foundation $< -o "$@"
$(OUT)/test-domains: Tests/DomainMeterTests.m Research/DomainMeter.m $(DOMAIN) $(DOMAIN_HEADERS) Makefile | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=27.0 $< $(S)/LocalTelemetry.m $(LINK) -lIOReport -o "$@"
$(OUT)/test-gpu-window: Tests/GPUWindowTests.m Research/GPUWindow.m Sources/GPUControl/Session.m $(GPU_HEADERS) Makefile | $(OUT)
	$(CC) $(OBJC) $< $(LINK) -o "$@"
$(OUT)/test-domain-session: Tests/DomainSessionTests.m Sources/DomainControl/DomainSession.m $(FOLLOW_HEADERS) $(GPU_HEADERS) $(OUT)/LocalTelemetry.o Makefile | $(OUT)
	$(CC) $(OBJC) -ISources/GPUControl -mmacosx-version-min=27.0 "$<" $(OUT)/LocalTelemetry.o $(LINK) -lIOReport -o "$@"
domain-test: $(OUT)/test-domains $(OUT)/test-gpu-window $(OUT)/test-domain-session
	mkdir -p -m 700 "$(OUT)/mock-audit"
	"$(OUT)/test-domain-session" "$(OUT)/mock-audit"
	"$(OUT)/test-domains"
	"$(OUT)/test-gpu-window"
	python3 -B -m unittest discover -s Tests -p 'test_cpms_snapshot.py' -v
	python3 -B -m unittest discover -s Tests -p 'test_pmgr_dvd.py' -v
$(OUT):
	mkdir -p "$@"
$(OUT)/macpower-public: $(COMMON) $(S)/SystemSnapshot.h $(S)/SignalReview.h Makefile | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=13.0 -DMP_LOCAL=0 $(COMMON) $(LINK) -o "$@"
$(OUT)/macpower-observe: $(COMMON) $(S)/SystemSnapshot.h $(S)/SignalReview.h $(S)/LocalTelemetry.m $(S)/LocalTelemetry.h $(S)/SMCReadings.h $(CPU_TABLE) Makefile | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=27.0 -DMP_LOCAL=1 $(COMMON) $(S)/LocalTelemetry.m $(LINK) -lIOReport -o "$@"
$(OUT)/test-cap: $(P)/CapPolicy.c $(P)/CapPolicy.h $(CPU_TABLE) Tests/CapPolicyTests.c Makefile | $(OUT)
	$(CC) -std=c11 -O2 -pedantic $(WARN) -I$(P) $(P)/CapPolicy.c Tests/CapPolicyTests.c -o "$@"
$(OUT)/test-signals: $(S)/SignalReview.m $(S)/SignalReview.h Tests/SignalReviewTests.m Makefile | $(OUT)
	$(CC) $(OBJC) $(S)/SignalReview.m Tests/SignalReviewTests.m -framework Foundation -o "$@"
test: $(OUT)/test-cap $(OUT)/test-signals
	"$(OUT)/test-cap"
	"$(OUT)/test-signals"
.PHONY: replay-ceilings
TRACE_ROOT := outputs/kext-protection/evidence/original
replay-ceilings: $(OUT)/replay-ceilings
	"$(OUT)/replay-ceilings" "$(TRACE_ROOT)/factory-frequency/baseline.csv" "$(TRACE_ROOT)/factory-frequency/requests.csv" "$(TRACE_ROOT)/dvfm-ceiling/selections.csv"
$(OUT)/replay-ceilings: Research/ReplayCeilings.c $(P)/CapPolicy.c $(P)/CapPolicy.h $(CPU_TABLE) Makefile | $(OUT)
	$(CC) -std=c11 -O2 -pedantic $(WARN) -I$(P) "$<" $(P)/CapPolicy.c -o "$@"
kernel-object: $(OUT)/CapPolicy.o
$(OUT)/CapPolicy.o: $(P)/CapPolicy.c $(P)/CapPolicy.h $(CPU_TABLE) Makefile | $(OUT)
	$(CC) -O2 -arch arm64e -mkernel -DKERNEL -DKERNEL_MODULE -nostdinc \
	  -isystem "$$(xcrun --show-sdk-path)/System/Library/Frameworks/Kernel.framework/Headers" \
	  -isystem "$$($(CC) -print-resource-dir)/include" $(WARN) -I$(P) -c $(P)/CapPolicy.c -o "$@"
# 本机菜单栏应用。只构建，不安装、不启动，不会改电源状态。
M := Sources/MenuBar
R := Resources/MenuBar
APP := $(OUT)/MacPower.app/Contents
SWIFTC := /usr/bin/xcrun swiftc
SWFLAGS := -swift-version 5 -warnings-as-errors -target arm64-apple-macos27.0 -module-cache-path "$(OUT)/modules"
SWBRIDGE := -import-objc-header $(M)/Bridge.h -I $(S) -I Sources/GPUControl -I Sources/DomainControl
APPCORE := $(M)/DiagnosticLog.swift $(M)/HelperService.swift $(M)/DomainChannel.swift $(M)/ControlStatus.swift $(M)/Settings.swift $(M)/JointLevels.swift $(M)/PreferencesStore.swift $(M)/Sample.swift $(M)/Policy.swift $(M)/ACMode.swift $(M)/Session.swift
APPSRC := $(sort $(wildcard $(M)/*.swift))
APPOBJ := $(OUT)/Service.o $(OUT)/LocalTelemetry.o $(OUT)/DomainTelemetry.o $(OUT)/SystemSnapshot.o
APPHEADERS := Sources/Helper/Service.h Sources/DomainControl/ControlSocket.h $(DOMAIN_HEADERS) $(S)/SystemSnapshot.h Sources/GPUControl/PowerLevels.h $(M)/Bridge.h
APPLINK := $(APPOBJ) $(LINK) -framework ServiceManagement -framework Security -lIOReport
.PHONY: app app-test
$(OUT)/LocalTelemetry.o: OBJC += -DMP_CLUSTER_OBSERVER=1
$(OUT)/%.o: $(S)/%.m $(APPHEADERS) Makefile | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=27.0 -c "$<" -o "$@"
$(OUT)/domain-session: Sources/DomainControl/DomainSession.m $(FOLLOW_HEADERS) $(GPU_HEADERS) $(APPHEADERS) $(OUT)/LocalTelemetry.o $(OUT)/SystemSnapshot.o Makefile | $(OUT)
	$(CC) $(OBJC) -ISources/GPUControl -mmacosx-version-min=27.0 "$<" $(OUT)/LocalTelemetry.o $(OUT)/SystemSnapshot.o $(LINK) -lIOReport -o "$@"
	/usr/bin/codesign --force --sign - --identifier local.macpower.limiter.domain "$@"
SIGN_ID ?= MacPower Local Signing
H := Sources/Helper
SERVICE := local.macpower.limiter.helper
$(OUT)/ModeProgram.h: $(H)/ACMode.sh Makefile | $(OUT)
	python3 -c 'import json,sys; print("#define MP_MODE_PROGRAM "+json.dumps(open(sys.argv[1]).read()))' "$<" > "$@"
$(OUT)/Service.o: $(H)/Service.m $(H)/Service.h $(OUT)/ModeProgram.h Makefile
	$(CC) $(OBJC) -I"$(OUT)" -mmacosx-version-min=27.0 -c "$<" -o "$@"
$(OUT)/MacPowerHelper: $(H)/Service.m $(H)/Service.h $(OUT)/ModeProgram.h $(OUT)/domain-session Makefile
	$(CC) $(OBJC) -I"$(OUT)" -mmacosx-version-min=27.0 -DMP_DAEMON -DMP_WORKER_SIZE=$$(stat -f %z "$(OUT)/domain-session") "$<" -Wl,-sectcreate,__TEXT,__mpworker,"$(OUT)/domain-session" -framework Foundation -framework Security -o "$@"
$(OUT)/gpu-session: Sources/GPUControl/Session.m $(GPU_HEADERS) Makefile | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=27.0 "$<" $(LINK) -o "$@"
$(OUT)/MacPower: $(APPSRC) $(APPHEADERS) $(APPOBJ) Makefile | $(OUT)
	$(SWIFTC) $(SWFLAGS) $(SWBRIDGE) -O -whole-module-optimization -parse-as-library $(APPSRC) $(APPLINK) -o "$@"
$(OUT)/MacPower.icns: $(R)/Icon.swift Makefile | $(OUT)
	$(SWIFTC) $(SWFLAGS) "$<" -o "$(OUT)/make-icon"
	"$(OUT)/make-icon" "$(OUT)/MacPower.iconset"
	/usr/bin/iconutil -c icns "$(OUT)/MacPower.iconset" -o "$@"
app: $(OUT)/MacPower $(OUT)/MacPowerHelper $(R)/$(SERVICE).plist $(OUT)/gpu-session $(OUT)/MacPower.icns $(R)/Info.plist $(R)/Defaults.json $(S)/macmon-LICENSE.txt docs/menu-bar.md
	mkdir -p "$(APP)/MacOS" "$(APP)/Helpers" "$(APP)/Resources"
	cp "$(OUT)/MacPower" "$(APP)/MacOS/"
	mkdir -p "$(APP)/Library/LaunchDaemons"
	cp "$(R)/$(SERVICE).plist" "$(APP)/Library/LaunchDaemons/"
	cp "$(OUT)/MacPowerHelper" "$(OUT)/gpu-session" "$(APP)/Helpers/"
	cp "$(R)/Info.plist" "$(APP)/"
	cp "$(OUT)/MacPower.icns" "$(R)/Defaults.json" "$(S)/macmon-LICENSE.txt" docs/menu-bar.md "$(APP)/Resources/"
	/usr/bin/codesign --force --sign - --identifier local.macpower.limiter.gpu "$(APP)/Helpers/gpu-session"
	/usr/bin/codesign --force --options runtime --timestamp=none --sign "$(SIGN_ID)" --identifier $(SERVICE) "$(APP)/Helpers/MacPowerHelper"
	/usr/bin/codesign --force --options runtime --timestamp=none --sign "$(SIGN_ID)" "$(OUT)/MacPower.app"
	/usr/bin/codesign --verify --deep --strict "$(OUT)/MacPower.app"
$(OUT)/test-menu: $(APPCORE) $(APPHEADERS) $(APPOBJ) Tests/MenuBarTests.swift Makefile | $(OUT)
	$(SWIFTC) $(SWFLAGS) $(SWBRIDGE) -parse-as-library $(APPCORE) Tests/MenuBarTests.swift $(APPLINK) -o "$@"
$(OUT)/test-probes: Tests/ProbeTests.m $(S)/SMCReadings.h Makefile | $(OUT)
	$(CC) $(OBJC) "$<" $(LINK) -o "$@"
app-test: $(OUT)/test-menu $(OUT)/test-probes
	"$(OUT)/test-probes"
	"$(OUT)/test-menu" "$(R)/Defaults.json" "$(OUT)"
PANEL_FILES := $(filter-out $(M)/App.swift,$(APPSRC))
$(OUT)/test-panels: $(PANEL_FILES) $(APPHEADERS) $(APPOBJ) Tests/PanelSnapshots.swift Makefile | $(OUT)
	$(SWIFTC) $(SWFLAGS) $(SWBRIDGE) -parse-as-library $(PANEL_FILES) Tests/PanelSnapshots.swift $(APPLINK) -o "$@"
.PHONY: panel-test
panel-test: $(OUT)/test-panels $(OUT)/MacPower.icns
	gzip -dc outputs/domain-controls/evidence/samples.jsonl.gz > "$(OUT)/replay.jsonl"
	"$(OUT)/test-panels" "$(OUT)/panels" "$(OUT)/replay.jsonl" "$(OUT)/MacPower.icns"

.PHONY: cluster-observer
cluster-observer: $(OUT)/cluster-observer
$(OUT)/cluster-observer: Research/ClusterTransitions.m $(S)/LocalTelemetry.m $(S)/SystemSnapshot.m $(S)/SystemSnapshot.h $(DOMAIN_HEADERS) Makefile | $(OUT)
	$(CC) $(OBJC) -DMP_CLUSTER_OBSERVER=1 -mmacosx-version-min=27.0 $< $(S)/LocalTelemetry.m $(S)/SystemSnapshot.m $(LINK) -lIOReport -o "$@"
	@if nm -u "$@" | grep -E 'IORegistryEntrySet|IOConnectSetCF'; then exit 1; fi
