VERSION ?= $(shell python3 -c 'import json; print(json.load(open("VERSION.json"))["version"])')
OUTPUT_DIR ?= $(CURDIR)/output
export VERSION OUTPUT_DIR

SHELLCHECK ?= $(shell command -v shellcheck 2>/dev/null || true)
ACTIONLINT ?= $(shell command -v actionlint 2>/dev/null || true)

.PHONY: help sync build tarball appimage package all check clean

help:
	@echo "AyuGram Desktop Linux ($(VERSION))"
	@echo "  make sync       update upstream/AyuGramDesktop submodule pointer & VERSION.json"
	@echo "  make build      compile upstream/AyuGramDesktop in Docker (centos_env + ccache)"
	@echo "  make tarball    package build/staging/AyuGram -> $(OUTPUT_DIR)/AyuGram-$(VERSION)-linux-x86_64.tar.xz"
	@echo "  make appimage   package build/staging/AyuGram -> $(OUTPUT_DIR)/AyuGram-$(VERSION)-x86_64.AppImage"
	@echo "  make package    build tarball + AppImage + SHA256SUMS into $(OUTPUT_DIR)"
	@echo "  make all        compile from source and package everything into $(OUTPUT_DIR)"
	@echo "  make check      test the build and sync scripts, metadata, desktop entry and workflows"
	@echo "  make clean      remove build/ and output/"

sync:
	bash scripts/sync-submodule.sh

build:
	bash scripts/build-source.sh

tarball:
	bash scripts/package-tarball.sh

appimage:
	bash scripts/package-appimage.sh

all: build

all package:
	bash scripts/package-all.sh

check:
	@python3 scripts/upstream.py metadata
	@python3 -B -m unittest discover -s tests
	@for f in scripts/*.sh packaging/linux/*.sh; do bash -n "$$f" || exit 1; done
	@sh -n packaging/appimage/AppRun
	@if command -v desktop-file-validate >/dev/null; then desktop-file-validate packaging/linux/*.desktop; else echo "desktop-file-validate not found, skipped"; fi
ifneq ($(strip $(SHELLCHECK)),)
	@"$(SHELLCHECK)" -x scripts/*.sh packaging/linux/*.sh packaging/appimage/AppRun
else
	@echo "shellcheck not found, skipped"
endif
ifneq ($(strip $(ACTIONLINT)),)
	@"$(ACTIONLINT)" .github/workflows/*.yml
else
	@echo "actionlint not found, skipped"
endif

clean:
	rm -rf build output
