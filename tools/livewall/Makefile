# livewall: build with `make`, install to ~/.local/bin with `make install`
# (the top-level Makefile's `install` target does this too).
PKGS    := wayland-client wayland-egl egl glesv2
CFLAGS  ?= -O2 -Wall -Wextra
CFLAGS  += $(shell pkg-config --cflags $(PKGS)) -Ibuild
LDLIBS  := $(shell pkg-config --libs $(PKGS)) -lm
PREFIX  ?= $(HOME)/.local

PROTOS  := wlr-layer-shell-unstable-v1 xdg-shell
GEN     := $(foreach p,$(PROTOS),build/$(p)-client-protocol.h build/$(p)-protocol.c)

build/livewall: livewall.c $(GEN)
	$(CC) $(CFLAGS) -o $@ livewall.c $(filter %.c,$(GEN)) $(LDLIBS)

build/%-client-protocol.h: protocols/%.xml
	@mkdir -p build
	wayland-scanner client-header $< $@

build/%-protocol.c: protocols/%.xml
	@mkdir -p build
	wayland-scanner private-code $< $@

install: build/livewall
	install -Dm755 build/livewall $(PREFIX)/bin/livewall

clean:
	rm -rf build

.PHONY: install clean
