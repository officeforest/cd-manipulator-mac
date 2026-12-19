APP_NAME := CDManipulatorKai
EXEC_NAME := CDMulatorKai
APP_BUNDLE := dist/$(APP_NAME).app

.PHONY: all build app run clean

all: app

build:
	swift build -c release --arch arm64

app: build
	@BIN_DIR=$$(swift build -c release --arch arm64 --show-bin-path); \
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources"; \
	cp "$$BIN_DIR/$(EXEC_NAME)" "$(APP_BUNDLE)/Contents/MacOS/$(EXEC_NAME)"; \
	cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"; \
	codesign --force --deep -s - "$(APP_BUNDLE)"
	@echo "Built: $(APP_BUNDLE)"
	@bash Scripts/apply_icon.sh

run: app
	-killall $(EXEC_NAME) 2>/dev/null || true
	sleep 0.2
	open -n "$(APP_BUNDLE)"

clean:
	swift package clean
	rm -rf dist

.PHONY: dmg
dmg: app
	@bash Scripts/package_dmg.sh
