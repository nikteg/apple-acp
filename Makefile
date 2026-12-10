PREFIX ?= $(HOME)/.local
BIN := .build/apple-acp

.PHONY: build install status clean

build: $(BIN)

$(BIN): main.swift
	mkdir -p .build
	swiftc -O -swift-version 5 main.swift -o $(BIN)

# Remove before copying: overwriting a signed binary in place makes macOS kill it at launch.
install: build
	mkdir -p $(PREFIX)/bin
	rm -f $(PREFIX)/bin/apple-acp
	cp $(BIN) $(PREFIX)/bin/apple-acp

status: build
	$(BIN) --status

clean:
	rm -rf .build
