# Use Xcode without changing the system-wide developer directory.
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer

# Builds yield to renders: low priority and a few cores. Override with JOBS=8 NICE=.
JOBS ?= 4
NICE ?= nice -n 15
SWIFT_FILES = Package.swift Sources Tests App

.PHONY: app help build test format lint names check clean macmon install uninstall

help: ## Show this list
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  make %-10s %s\n", $$1, $$2}'

build: ## Build everything
	$(NICE) xcrun swift build -j $(JOBS)

# Some tests wait for macOS on one of the threads that macOS needs to answer, and there is one for each core. With few
# cores, such as on GitHub's Mac, they must not all wait at once.
ifeq ($(shell test $$(sysctl -n hw.ncpu) -lt 8 && echo few),few)
test: export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH = 2
endif

test: ## Run the fast tests. Never starts a real renderer
	$(NICE) xcrun swift test -j $(JOBS) $(if $(ONLY),--filter '$(ONLY)')
ifndef ONLY
	cd Programs/blender && python3 -B -m unittest test_driver
	cd Programs/sample && python3 -B -m unittest test_driver
endif

format: ## Format the Swift code
	xcrun swift-format format --in-place --recursive $(SWIFT_FILES)

lint: ## Check formatting without changing files
	xcrun swift-format lint --strict --recursive $(SWIFT_FILES)

names: ## Look for secrets and private names in tracked files
	./scripts/check-private.sh

check: names lint build test app ## Everything a pull request must pass

# In a hidden folder, or Spotlight would offer it like an installed app. The last line takes it off the list of apps too.
APP = .build/app/Build/Products/Release/Bullpen.app
LSREGISTER = /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

app: ## Build the Mac app into .build
	$(NICE) xcodebuild -project App/Bullpen.xcodeproj -scheme Bullpen -configuration Release \
		-derivedDataPath .build/app -jobs $(JOBS) -quiet build
	-$(LSREGISTER) -u "$(CURDIR)/$(APP)"
	@echo "Built $(APP)"

macmon: ## Download the reader for temperatures, fans and power
	./scripts/fetch-macmon.sh

install: macmon app ## Install the command in ~/.local, and the app in ~/Applications
	$(NICE) xcrun swift build -c release -j $(JOBS)
	./scripts/install.sh

uninstall: ## Remove everything Bullpen put on this Mac. Rendered frames stay
	"$${PREFIX:-$$HOME/.local}/bin/bullpen" uninstall

clean: ## Remove build products
	rm -rf .build
