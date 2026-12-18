Q := Research/PowerSurvey
P := Research/CapModel
COMMON := $(Q)/main.m $(Q)/SignalReview.m $(S)/SystemSnapshot.m
DOMAIN := $(S)/DomainTelemetry.m $(S)/LocalTelemetry.m

.PHONY: public extended test kernel-object domains gpu-window domain-test
public: $(OUT)/macpower-public
extended: $(OUT)/macpower-observe
domains: $(OUT)/macpower-domains
$(OUT)/macpower-domains: Research/PowerSurvey/DomainMeter.m $(DOMAIN) $(DOMAIN_HEADERS) Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=27.0 Research/PowerSurvey/DomainMeter.m $(DOMAIN) $(LINK) -lIOReport -o "$@"
# 只构建短测工具。不会自动启动或设置 AGX。
gpu-window: $(OUT)/gpu-window
$(OUT)/gpu-window: Research/GPU/GPUWindow.m $(GPU_HEADERS) Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) -framework IOKit -framework Foundation $< -o "$@"
$(OUT)/test-domains: Tests/DomainMeterTests.m Research/PowerSurvey/DomainMeter.m $(DOMAIN) $(DOMAIN_HEADERS) Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=27.0 $< $(S)/LocalTelemetry.m $(LINK) -lIOReport -o "$@"
$(OUT)/test-gpu-window: Tests/GPUWindowTests.m Research/GPU/GPUWindow.m Sources/GPUControl/Session.m $(GPU_HEADERS) Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) $< $(LINK) -o "$@"
$(OUT)/test-domain-session: Tests/DomainSessionTests.m Sources/DomainControl/DomainSession.m $(FOLLOW_HEADERS) $(GPU_HEADERS) $(OUT)/LocalTelemetry.o Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) -ISources/GPUControl -mmacosx-version-min=27.0 "$<" $(OUT)/LocalTelemetry.o $(LINK) -lIOReport -o "$@"
domain-test: $(OUT)/test-domains $(OUT)/test-gpu-window $(OUT)/test-domain-session
	mkdir -p -m 700 "$(OUT)/mock-audit"
	"$(OUT)/test-domain-session" "$(OUT)/mock-audit"
	"$(OUT)/test-domains"
	"$(OUT)/test-gpu-window"
	python3 -B -m unittest discover -s Tests -p 'test_cpms_snapshot.py' -v
	python3 -B -m unittest discover -s Tests -p 'test_pmgr_dvd.py' -v
$(OUT)/macpower-public: $(COMMON) $(S)/SystemSnapshot.h $(Q)/SignalReview.h Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=13.0 -DMP_LOCAL=0 $(COMMON) $(LINK) -o "$@"
$(OUT)/macpower-observe: $(COMMON) $(S)/SystemSnapshot.h $(Q)/SignalReview.h $(S)/LocalTelemetry.m $(S)/LocalTelemetry.h $(S)/SMCReadings.h $(CPU_TABLE) Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) -mmacosx-version-min=27.0 -DMP_LOCAL=1 $(COMMON) $(S)/LocalTelemetry.m $(LINK) -lIOReport -o "$@"
$(OUT)/test-cap: $(P)/CapPolicy.c $(P)/CapPolicy.h $(CPU_TABLE) Tests/CapPolicyTests.c Makefile Research/Targets.mk | $(OUT)
	$(CC) -std=c11 -O2 -pedantic $(WARN) -I$(P) $(P)/CapPolicy.c Tests/CapPolicyTests.c -o "$@"
$(OUT)/test-signals: $(Q)/SignalReview.m $(Q)/SignalReview.h Tests/SignalReviewTests.m Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) -I$(Q) $(Q)/SignalReview.m Tests/SignalReviewTests.m -framework Foundation -o "$@"
test: $(OUT)/test-cap $(OUT)/test-signals
	"$(OUT)/test-cap"
	"$(OUT)/test-signals"
.PHONY: replay-ceilings
TRACE_ROOT := Tests/Fixtures/CLPC
replay-ceilings: $(OUT)/replay-ceilings
	"$(OUT)/replay-ceilings" "$(TRACE_ROOT)/factory-frequency/baseline.csv" "$(TRACE_ROOT)/factory-frequency/requests.csv" "$(TRACE_ROOT)/dvfm-ceiling/selections.csv"
$(OUT)/replay-ceilings: Research/CapModel/ReplayCeilings.c $(P)/CapPolicy.c $(P)/CapPolicy.h $(CPU_TABLE) Makefile Research/Targets.mk | $(OUT)
	$(CC) -std=c11 -O2 -pedantic $(WARN) -I$(P) "$<" $(P)/CapPolicy.c -o "$@"
kernel-object: $(OUT)/CapPolicy.o
$(OUT)/CapPolicy.o: $(P)/CapPolicy.c $(P)/CapPolicy.h $(CPU_TABLE) Makefile Research/Targets.mk | $(OUT)
	$(CC) -O2 -arch arm64e -mkernel -DKERNEL -DKERNEL_MODULE -nostdinc \
	  -isystem "$$(xcrun --show-sdk-path)/System/Library/Frameworks/Kernel.framework/Headers" \
	  -isystem "$$($(CC) -print-resource-dir)/include" $(WARN) -I$(P) -c $(P)/CapPolicy.c -o "$@"
.PHONY: cluster-observer
cluster-observer: $(OUT)/cluster-observer
$(OUT)/cluster-observer: Research/PowerSurvey/ClusterTransitions.m $(S)/LocalTelemetry.m $(S)/SystemSnapshot.m $(S)/SystemSnapshot.h $(DOMAIN_HEADERS) Makefile Research/Targets.mk | $(OUT)
	$(CC) $(OBJC) -DMP_CLUSTER_OBSERVER=1 -mmacosx-version-min=27.0 $< $(S)/LocalTelemetry.m $(S)/SystemSnapshot.m $(LINK) -lIOReport -o "$@"
	@if nm -u "$@" | grep -E 'IORegistryEntrySet|IOConnectSetCF'; then exit 1; fi
