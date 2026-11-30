APP_NAME := MacStatsWidget
BUILD_DIR := build
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME).app
BINARY := $(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)
INSTALL_DIR := /Applications

SWIFTC_FLAGS := -O -strict-concurrency=complete
FRAMEWORKS := -framework Cocoa -framework SwiftUI -framework IOKit -framework ServiceManagement

.PHONY: all build install run uninstall clean

all: build

build: $(BINARY)

$(BINARY): Sources/MacStatsWidget.swift Resources/Info.plist
	@mkdir -p $(APP_BUNDLE)/Contents/MacOS
	@cp Resources/Info.plist $(APP_BUNDLE)/Contents/Info.plist
	swiftc $(SWIFTC_FLAGS) $(FRAMEWORKS) Sources/MacStatsWidget.swift -o $(BINARY)
	codesign --force --deep --sign - $(APP_BUNDLE)

install: build
	@pkill -x $(APP_NAME) 2>/dev/null || true
	@sleep 0.3
	rm -rf $(INSTALL_DIR)/$(APP_NAME).app
	cp -R $(APP_BUNDLE) $(INSTALL_DIR)/$(APP_NAME).app
	codesign --force --deep --sign - $(INSTALL_DIR)/$(APP_NAME).app

run: install
	open $(INSTALL_DIR)/$(APP_NAME).app

uninstall:
	@pkill -x $(APP_NAME) 2>/dev/null || true
	rm -rf $(INSTALL_DIR)/$(APP_NAME).app

clean:
	rm -rf $(BUILD_DIR)
