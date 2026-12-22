# Run from the repository root with make -C blood.
BLOOD ?= blood
OUT ?= out
EXT := $(if $(filter Darwin,$(shell uname -s)),dylib,so)
LIB := $(OUT)/libguillotine_blood.$(EXT)

.PHONY: check test lib version
version:
	@$(BLOOD) --version | grep -E '^blood 0\.0\.19 ' || { echo 'Expected Blood 0.0.19' >&2; exit 1; }

check: version
	$(BLOOD) check
	$(BLOOD) lint

test: version
	BLOOD_NO_VERDICT_CACHE=1 $(BLOOD) test
	BLOOD_NO_VERDICT_CACHE=1 $(BLOOD) test --release

lib: version
	mkdir -p "$(OUT)"
	$(BLOOD) build guillotine --release --emit cdylib --emit-header "$(OUT)/guillotine_blood.h" -o "$(LIB)"
