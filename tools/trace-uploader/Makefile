PROJECT_DIR := $(shell dirname $(realpath $(firstword $(MAKEFILE_LIST))))
MODULE_NAME := $(shell go list -m)

# Setting SHELL to bash allows bash commands to be executed by recipes.
# Options are set to exit when a recipe line exits non-zero or a piped command fails.
SHELL = /usr/bin/env bash -o pipefail
.SHELLFLAGS = -ec

##@ General

.PHONY: help
help: ## Display this help.
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

.PHONY: all
all: build

##@ Development

.PHONY: fmt
fmt: ## Run go fmt against code.
	go fmt ./...

.PHONY: vet
vet: ## Run go vet against code.
	go vet ./...

.PHONY: test
test: fmt vet ## Run tests.
	go test ./...

.PHONY: run
run: fmt vet ## Run the tool.
	go run ./... $(ARGS)

##@ Build and Release

VERSION = latest
CONTAINER_REGISTRY = tug2

BUILD_DIR := $(PROJECT_DIR)/build

BINARY_DIR = $(BUILD_DIR)/binaries
BINARY_NAME = trace-uploader
GO_SOURCE_FILES = $(wildcard *.go)
GO_LDFLAGS := -s -w

LOCALOS := $(shell uname -s | tr '[:upper:]' '[:lower:]')
LOCALARCH := $(shell uname -m | sed 's/x86_64/amd64/')
LOCAL_BINARY_PATH := $(BINARY_DIR)/$(LOCALOS)/$(LOCALARCH)/$(BINARY_NAME)

$(LOCAL_BINARY_PATH): $(GO_SOURCE_FILES)
	@mkdir -p "$(@D)"
	@CGO_ENABLED=0 GOOS="$(LOCALOS)" GOARCH="$(LOCALARCH)" go build -ldflags="$(GO_LDFLAGS)" -o "$@" ./

.PHONY: binary
binary:	$(LOCAL_BINARY_PATH) ## Build the binary for the local platform.

CONTAINER_IMAGE_TAG = $(CONTAINER_REGISTRY)/$(BINARY_NAME):$(VERSION)

# Mirror the root Makefile's push toggle: set PUSH_ALL=true to push the image to
# the registry instead of loading it into the local Docker daemon. Unlike the
# root (which uses `docker build`), buildx treats --push and --load as mutually
# exclusive, so --load is the default branch here rather than always-on.
PUSH_ALL ?= false
PUSH_ARG = $(if $(findstring t,$(PUSH_ALL)),--push,--load)

LOCAL_BUILDERS += container-image
.PHONY: container-image
container-image: binary	## Build the container image. Set PUSH_ALL=true to push instead of load.
	docker buildx build --platform linux/$(LOCALARCH) -t $(CONTAINER_IMAGE_TAG) $(PUSH_ARG) $(EXTRA_DOCKER_ARGS) .

.PHONY: push
push:	## Build and push the container image to the registry.
	$(MAKE) container-image PUSH_ALL=true

.PHONY: clean
clean:	## Clean up all build artifacts.
	@rm -rf $(BUILD_DIR)
	@docker image rm -f $(CONTAINER_IMAGE_TAG) 2> /dev/null > /dev/null || true

##@ Checks

# insurgency-mapgen's trace validator, pinned to a commit on its master. It needs Python 3.12, so it runs
# in a container over the rounds the Go tests assemble.
MAPGEN_TRACE_COMMIT = c04226a2bef8491454dfb5deee5aadae29c8223b
MAPGEN_TRACE_PIP = git+https://github.com/solidDoWant/insurgency-mapgen@$(MAPGEN_TRACE_COMMIT)\#subdirectory=packages/mapgen-trace

.PHONY: check
check: ## Run the tests, then mapgen-trace check on the synthetic rounds they assemble.
	@rm -rf "$(BUILD_DIR)/traces"
	TRACE_OUT="$(BUILD_DIR)/traces" go test ./...
	docker run --rm -v "$(BUILD_DIR)/traces:/traces:ro" python:3.12@sha256:c4aa5ba43fd26d3474002e6cac09b44e1ff61bd25429a727db81c2d3bd502bcd sh -ec \
		'pip install -q --root-user-action=ignore "$(MAPGEN_TRACE_PIP)"; for f in /traces/*.gz; do echo "$$f"; mapgen-trace check "$$f"; done'
