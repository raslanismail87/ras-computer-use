PLUGIN := plugin/ras-computer-use
# Identifier of the ad-hoc code signature (macOS attributes permissions to the host app, not to this binary).
SIGN_ID ?= ras-computer-use.rcu

.PHONY: build test plugin clean-plugin

build:
	swift build -c release

test:
	swift test

# Universal release binary copied into the plugin (libexec keeps it off the host's PATH).
plugin:
	swift build -c release --arch arm64 --arch x86_64
	mkdir -p $(PLUGIN)/libexec
	cp .build/apple/Products/Release/rcu $(PLUGIN)/libexec/rcu
	codesign --force --sign - --identifier $(SIGN_ID) $(PLUGIN)/libexec/rcu
	@lipo -info $(PLUGIN)/libexec/rcu

clean-plugin:
	rm -f $(PLUGIN)/libexec/rcu
