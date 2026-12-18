PLUGIN := plugin/ras-computer-use
APP_BUNDLE := build/RCU.app
# Identifier of the code signature (override APP_SIGN_ID from the shell for Apple Development / Developer ID signing;
# defaults to ad-hoc `-` so personal signing identities are never committed).
SIGN_ID ?= ras-computer-use.rcu
APP_SIGN_ID ?= -
AGENT_PLIST := $(HOME)/Library/LaunchAgents/de.raslan.rcu.plist

.PHONY: build test plugin app install-agent clean-plugin clean-app

build:
	swift build -c release

test:
	swift test

# Apple Silicon release binary copied into the plugin (libexec keeps it off the host's PATH). It is signed under a
# temporary name and renamed into place: hosts run it from here, and rewriting a running signed binary gets that
# process killed.
plugin:
	swift build -c release --arch arm64
	mkdir -p $(PLUGIN)/libexec
	cp "$$(swift build -c release --arch arm64 --show-bin-path)/rcu" $(PLUGIN)/libexec/rcu.new
	codesign --force --sign "$(APP_SIGN_ID)" --identifier "$(SIGN_ID)" $(PLUGIN)/libexec/rcu.new
	mv -f $(PLUGIN)/libexec/rcu.new $(PLUGIN)/libexec/rcu
	@lipo -info $(PLUGIN)/libexec/rcu

# Signed Apple Silicon .accessory app bundle owning the desktop kernel, 120 Hz Stage cursor, and XPC service.
app:
	swift build -c release --arch arm64 --product RCUApp
	rm -rf $(APP_BUNDLE)
	mkdir -p $(APP_BUNDLE)/Contents/MacOS
	cp "$$(swift build -c release --arch arm64 --show-bin-path)/RCUApp" $(APP_BUNDLE)/Contents/MacOS/RCUApp
	cp packaging/Info.plist $(APP_BUNDLE)/Contents/Info.plist
	codesign --force --deep --sign "$(APP_SIGN_ID)" --identifier de.raslan.rcu $(APP_BUNDLE)
	@lipo -info $(APP_BUNDLE)/Contents/MacOS/RCUApp

# Registers the per-user Aqua LaunchAgent so `rcu mcp` discovers RCU.app via Mach XPC (`de.raslan.rcu.xpc`).
install-agent: app
	mkdir -p "$(HOME)/Library/LaunchAgents"
	sed "s|@APP_BINARY@|$(CURDIR)/$(APP_BUNDLE)/Contents/MacOS/RCUApp|g" packaging/de.raslan.rcu.plist.in > "$(AGENT_PLIST)"
	-launchctl bootout gui/$$(id -u)/de.raslan.rcu 2>/dev/null || true
	launchctl bootstrap gui/$$(id -u) "$(AGENT_PLIST)"

clean-plugin:
	rm -f $(PLUGIN)/libexec/rcu $(PLUGIN)/libexec/rcu.new

clean-app:
	rm -rf $(APP_BUNDLE)
