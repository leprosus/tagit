.PHONY: lint test test-deploy sha256 release publish brew deploy

VERSION ?= $(shell git describe --tags --abbrev=0)
DIST_DIR ?= dist
PUBLISH_BUILD ?= 1
DEPLOY_MAKE = $(MAKE)
BREW_FORMULA ?= ../homebrew-tap/Formula/tagit.rb
define BREW_TEMPLATE
class Tagit < Formula
  desc "To create and increment semantic Git tags"
  homepage "https://github.com/leprosus/tagit"
  version "@RELEASE_VERSION@"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/leprosus/tagit/releases/download/@VERSION@/tagit-macos-arm64.tar.gz"
      sha256 "@MACOS_ARM64_SHA256@"
    end
    on_intel do
      url "https://github.com/leprosus/tagit/releases/download/@VERSION@/tagit-macos-x86_64.tar.gz"
      sha256 "@MACOS_AMD64_SHA256@"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/leprosus/tagit/releases/download/@VERSION@/tagit-linux-x86_64.tar.gz"
      sha256 "@LINUX_AMD64_SHA256@"
    end
  end

  depends_on "git"
  depends_on arch: :x86_64 if OS.linux?

  def install
    bin.install "tagit"
  end

  test do
    assert_equal "v#{version}\n", shell_output("#{bin}/tagit ver")
    system "git", "init"
    assert_match "unknown version increment",
      shell_output("#{bin}/tagit invalid 2>&1", 1)
  end
end
endef
export BREW_TEMPLATE

lint:
	golangci-lint run ./...

test:
	go test --race ./...
	$(MAKE) test-deploy

test-deploy:
	sh scripts/deploy_test.sh

deploy:
	sh scripts/deploy.sh "$(DEPLOY_MAKE)" "$(BREW_FORMULA)"

sha256:
	@set -eu; \
		version="$$(git describe --tags --abbrev=0)"; \
		archive="$$(mktemp)"; \
		trap 'rm -f "$$archive"' EXIT; \
		trap 'exit 1' HUP INT TERM; \
		curl -fsSL -o "$$archive" "https://github.com/leprosus/tagit/archive/refs/tags/$${version}.tar.gz"; \
		checksum="$$(shasum -a 256 "$$archive")"; \
		printf '%s\n' "$${checksum%% *}"

release:
	@set -eu; \
		version="$(VERSION)"; \
		printf '%s\n' "$$version" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$$'; \
		stage="$$(mktemp -d)"; \
		trap 'rm -rf "$$stage"' EXIT; \
		trap 'exit 1' HUP INT TERM; \
		for platform in darwin-arm64 darwin-amd64 linux-amd64; do \
			case "$$platform" in \
				darwin-arm64) asset=macos-arm64 ;; \
				darwin-amd64) asset=macos-x86_64 ;; \
				linux-amd64) asset=linux-x86_64 ;; \
			esac; \
			CGO_ENABLED=0 GOOS="$${platform%-*}" GOARCH="$${platform#*-}" \
				go build -trimpath -ldflags "-s -w -X github.com/leprosus/tagit/command.releaseVersion=$$version" \
				-o "$$stage/tagit" .; \
			COPYFILE_DISABLE=1 tar -czf "$$stage/tagit-$$asset.tar.gz" -C "$$stage" tagit; \
		done; \
		mkdir -p "$(DIST_DIR)"; \
		for archive in "$$stage"/*.tar.gz; do \
			mv -f "$$archive" "$(DIST_DIR)/"; \
		done

publish:
	@set -eu; \
		version="$(VERSION)"; \
		printf '%s\n' "$$version" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$$'; \
		command -v gh >/dev/null || { printf 'Install GitHub CLI with: brew install gh\n' >&2; exit 1; }; \
		gh auth status --hostname github.com; \
		tag_commit="$$(git rev-parse "refs/tags/$$version^{commit}")"; \
		test "$$tag_commit" = "$$(git rev-parse HEAD)" || { printf 'Check out the commit tagged %s before publishing.\n' "$$version" >&2; exit 1; }; \
		if test "$(PUBLISH_BUILD)" = 1; then $(MAKE) release VERSION="$$version"; fi; \
		for asset in macos-arm64 macos-x86_64 linux-x86_64; do \
			test -f "$(DIST_DIR)/tagit-$$asset.tar.gz"; \
		done; \
		stage="$$(mktemp -d)"; \
		trap 'rm -rf "$$stage"' EXIT; \
		trap 'exit 1' HUP INT TERM; \
		repo=leprosus/tagit; \
		release_id="$$(gh api --hostname github.com --paginate "repos/$$repo/releases?per_page=100" \
			--jq ".[] | select(.tag_name == \"$$version\") | .id")"; \
		git push origin "refs/tags/$$version"; \
		if test -z "$$release_id"; then \
			gh release create "$$version" --repo "$$repo" --draft --verify-tag --title "$$version" --notes ''; \
		fi; \
		gh release view "$$version" --repo "$$repo" --json assets --jq '.assets[].name' > "$$stage/assets"; \
		for asset in macos-arm64 macos-x86_64 linux-x86_64; do \
			name="tagit-$$asset.tar.gz"; \
			archive="$(DIST_DIR)/$$name"; \
			if grep -Fxq "$$name" "$$stage/assets"; then \
				gh release download "$$version" --repo "$$repo" --pattern "$$name" --dir "$$stage"; \
				cmp -s "$$archive" "$$stage/$$name" || { printf 'Existing asset differs: %s. No files were overwritten.\n' "$$name" >&2; exit 1; }; \
			else \
				gh release upload "$$version" "$$archive" --repo "$$repo"; \
			fi; \
		done; \
		gh release edit "$$version" --repo "$$repo" --draft=false; \
		printf 'Published %s. Generate the formula with: make brew VERSION=%s\n' "$$version" "$$version"

brew:
	@set -eu; \
		version="$(VERSION)"; \
		printf '%s\n' "$$version" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$$'; \
		test -d "$$(dirname "$(BREW_FORMULA)")"; \
		stage="$$(mktemp -d)"; \
		formula_tmp=; \
		trap 'rm -rf "$$stage"; if test -n "$$formula_tmp"; then rm -f "$$formula_tmp"; fi' EXIT; \
		trap 'exit 1' HUP INT TERM; \
		for asset in macos-arm64 macos-x86_64 linux-x86_64; do \
			url="https://github.com/leprosus/tagit/releases/download/$$version/tagit-$$asset.tar.gz"; \
			if curl -fsSL -o "$$stage/$$asset.tar.gz" "$$url"; then \
				:; \
			else \
				printf 'Cannot download release archive: %s\n' "$$url" >&2; \
				printf 'Publish the release archives with make publish VERSION=%s before running make brew.\n' "$$version" >&2; \
				exit 1; \
			fi; \
			checksum="$$(shasum -a 256 "$$stage/$$asset.tar.gz")"; \
			checksum="$${checksum%% *}"; \
			printf '%s\n' "$$checksum" | grep -Eq '^[0-9a-f]{64}$$'; \
			printf '%s' "$$checksum" > "$$stage/$$asset.sha256"; \
		done; \
		formula_tmp="$$(mktemp "$(BREW_FORMULA).XXXXXX")"; \
		if test -f "$(BREW_FORMULA)"; then \
			cp -p "$(BREW_FORMULA)" "$$formula_tmp"; \
		else \
			chmod 644 "$$formula_tmp"; \
		fi; \
		printf '%s\n' "$$BREW_TEMPLATE" | \
			sed -e "s|@VERSION@|$$version|g" \
				-e "s|@RELEASE_VERSION@|$${version#v}|g" \
				-e "s|@MACOS_ARM64_SHA256@|$$(cat "$$stage/macos-arm64.sha256")|g" \
				-e "s|@MACOS_AMD64_SHA256@|$$(cat "$$stage/macos-x86_64.sha256")|g" \
				-e "s|@LINUX_AMD64_SHA256@|$$(cat "$$stage/linux-x86_64.sha256")|g" > "$$formula_tmp"; \
		mv -f "$$formula_tmp" "$(BREW_FORMULA)"
