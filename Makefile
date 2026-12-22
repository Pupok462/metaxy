SHELL := /bin/zsh
.DEFAULT_GOAL := help
.PHONY: help status build test verify release developer-release driver driver-native installer app-installer complete-installer ui-qa icon clean
help:
	@printf '%s\n' 'make status   Compare an app with the current source inputs' 'make build    Build, sign and run offline tests' 'make test     Run offline tests on the built app' 'make verify   Check publication inputs, localization and packaging guards' 'make release  Build a local app + driver installer and matching source archives' 'make installer  Alias workflow for the same local installer' 'make app-installer  Prepare app + driver with service Python, without models' 'make developer-release  Build a developer archive including app sources' 'make driver   Build/test the GPL driver and its standalone package' 'make ui-qa    Prepare the native UI test launcher' 'make icon     Regenerate the app icon from vector geometry' 'make clean    Remove rebuildable compiler cache only'
status:
	python3 scripts/build_status.py
build:
	cd VoiceLabSource && ./build.sh
test:
	@app="$${VOICE_LAB_BUILD_APP:-./Metaxy.app}"; \
	case "$$app" in /*) ;; *) app="$$PWD/$$app" ;; esac; \
	python3 scripts/build_status.py --app "$$app" --require-current && \
	"$$app/Contents/MacOS/LiveCallTranslator" --self-test && \
	cd VoiceLabSource/Transcriber && \
	export VOICE_LAB_ASR_RUNTIME="$$app/Contents/Resources/TranscriberRuntime" && \
	if [[ "$$METAXY_TEST_HTTP" == socketpair ]]; then \
		python3 -m tests.socketpair_suite; \
	else \
		python3 -m unittest discover -s tests -q; \
	fi
verify:
	python3 scripts/public_source.py check
	python3 scripts/localization_audit.py
	python3 -m unittest discover -s scripts -p '*_tests.py' -q
release: installer
developer-release: verify build
	cd VoiceLabSource && ./package-release.sh
driver:
	python3 MetaxyDriver/build.py package
driver-native:
	@test -n "$(NATIVE_DRIVER_OUTPUT)" || { echo "Set NATIVE_DRIVER_OUTPUT to a new scratch directory"; exit 2; }
	python3 MetaxyNativeDriver/build.py package --profile development --output "$(NATIVE_DRIVER_OUTPUT)"
installer: verify build
	python3 scripts/package_installer.py
app-installer complete-installer:
	bash install.sh --prepare-only
ui-qa:
	cd VoiceLabSource && ./prepare-ui-qa.sh
icon:
	cd VoiceLabSource && ./Tools/generate-orbit-icon.sh ../docs/assets/Orbit.png ../docs/assets/Orbit-Black.png
clean:
	rm -rf VoiceLabSource/.build-cache
