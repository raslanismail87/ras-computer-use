PLUGIN := plugin/ras-computer-use
# Identifier of the ad-hoc code signature (macOS attributes permissions to the host app, not to this binary).
SIGN_ID ?= ras-computer-use.rcu

.PHONY: build test plugin clean-plugin

build:
	swift build -c release

test:
	swift test

# Universal release binary copied into the plugin (libexec keeps it off the host's PATH). It is signed under a temporary
# name and renamed into place: hosts run it from here, and rewriting a running signed binary gets that process killed.
plugin:
	swift build -c release --arch arm64 --arch x86_64
	mkdir -p $(PLUGIN)/libexec
	cp "$$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/rcu" $(PLUGIN)/libexec/rcu.new
	codesign --force --sign - --identifier $(SIGN_ID) $(PLUGIN)/libexec/rcu.new
	mv -f $(PLUGIN)/libexec/rcu.new $(PLUGIN)/libexec/rcu
	@lipo -info $(PLUGIN)/libexec/rcu

clean-plugin:
	rm -f $(PLUGIN)/libexec/rcu $(PLUGIN)/libexec/rcu.new
