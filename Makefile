GO ?= go
export GO

.PHONY: all amd64 arm64 import test integration container update-curl
all: amd64 arm64
amd64:; ./build.sh amd64
arm64:; ./build.sh arm64
import:; import/fetch.sh
test:; $(GO) vet ./... && $(GO) test ./...
integration: amd64
	./test/run.sh

# make container : the same build (tests + both architectures) inside a container
container:; ./container-build.sh

# make update-curl VERSION=8.25.0 : prints new SOURCES lines for human review
update-curl:
	@test -n "$(VERSION)" || { echo "VERSION=x.y.z required"; exit 2; }
	@for a in x86_64 aarch64; do \
	  u=https://github.com/stunnel/static-curl/releases/download/$(VERSION)/curl-linux-$$a-musl-$(VERSION).tar.xz; \
	  h=$$(curl -fsSL $$u | sha256sum | cut -d' ' -f1); \
	  echo "curl-$$a txz curl $(VERSION) $$(date +%F) $$h $$u"; done
	@echo "Edit import/SOURCES with these lines, review, delete the old import/curl-* files, then make import."
