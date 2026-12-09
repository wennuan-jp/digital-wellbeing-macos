TARGET = build/with-intent
APP_BUNDLE = build/WithIntent.app
APP_BIN = $(APP_BUNDLE)/Contents/MacOS/WithIntentApp
APP_PLIST = $(APP_BUNDLE)/Contents/Info.plist

.PHONY: all app cli clean test

all: cli app

cli:
	@mkdir -p build
	swift build -c release --product with-intent
	cp .build/release/with-intent $(TARGET)
	strip $(TARGET)

app:
	@mkdir -p $(APP_BUNDLE)/Contents/MacOS $(APP_BUNDLE)/Contents/Resources
	swift build -c release --product WithIntentApp
	cp .build/release/WithIntentApp $(APP_BIN)
	strip $(APP_BIN)
	@printf '%s\n' \
	'<?xml version="1.0" encoding="UTF-8"?>' \
	'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
	'<plist version="1.0">' \
	'<dict>' \
	'  <key>CFBundleExecutable</key><string>WithIntentApp</string>' \
	'  <key>CFBundleIdentifier</key><string>com.withintent.app</string>' \
	'  <key>CFBundleName</key><string>With Intent</string>' \
	'  <key>CFBundlePackageType</key><string>APPL</string>' \
	'  <key>CFBundleShortVersionString</key><string>1.0.0</string>' \
	'  <key>CFBundleVersion</key><string>1</string>' \
	'  <key>LSMinimumSystemVersion</key><string>13.0</string>' \
	'  <key>NSHighResolutionCapable</key><true/>' \
	'</dict>' \
	'</plist>' > $(APP_PLIST)
	codesign --force --sign - $(APP_BUNDLE) 2>/dev/null || true

clean:
	rm -rf build .build

test: cli
	./$(TARGET) --status --dry-run
