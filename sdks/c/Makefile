# Invoke from the repository root: make -f sdks/c/Makefile test
CC = cc
CFLAGS ?= -Wall -Wextra -std=c99
# safety_test.c runs the library on small pthread stacks.
CFLAGS += -pthread
CPPFLAGS += -Isdks/c/include
LDFLAGS += -Lzig-out/lib -Wl,-rpath,$(abspath zig-out/lib)
LDLIBS += -lguillotine_ffi
TESTDIR = sdks/c/tests
BUILDDIR = sdks/c/build

# Zig 0.17.1 compiler. Override when another version is first on PATH:
#   make -f sdks/c/Makefile test ZIG=$$HOME/.zvm/0.17.1/zig
ZIG ?= zig

.PHONY: all test basic simple safety v2 v4 evmc pq clean build-core libs test-abi fmt-check help
all: test

build-core:
	$(ZIG) build shared evmc

# Every native artifact a C host can link: libguillotine_ffi (shared and static),
# libguillotine_evmc (EVMC v12) and the Node-API addon.
libs:
	$(ZIG) build shared static evmc napi

# Zig-side tests of the ABI sources: inline tests of src/evm_c_api.zig and the
# EVMC v12 unit and integration tests.
test-abi:
	$(ZIG) build test-unit test-evmc

fmt-check:
	$(ZIG) fmt --check src/evm_c_api.zig src/evm_c_api_block.zig src/evmc_c_api.zig

$(BUILDDIR):
	mkdir -p $(BUILDDIR)

$(BUILDDIR)/basic_test: $(TESTDIR)/basic_test.c sdks/c/include/guillotine.h build-core | $(BUILDDIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS) $(LDLIBS)

$(BUILDDIR)/simple_test: $(TESTDIR)/simple_test.c sdks/c/include/guillotine.h | $(BUILDDIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@

$(BUILDDIR)/safety_test: $(TESTDIR)/safety_test.c sdks/c/include/guillotine.h build-core | $(BUILDDIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS) $(LDLIBS)

$(BUILDDIR)/v2_test: $(TESTDIR)/v2_test.c sdks/c/include/guillotine.h build-core | $(BUILDDIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS) $(LDLIBS)

$(BUILDDIR)/v4_test: $(TESTDIR)/v4_test.c sdks/c/include/guillotine.h build-core | $(BUILDDIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS) $(LDLIBS)

$(BUILDDIR)/evmc_test: $(TESTDIR)/evmc_test.c sdks/c/include/evmc_guillotine.h build-core | $(BUILDDIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS) -lguillotine_evmc

basic: $(BUILDDIR)/basic_test
	./$(BUILDDIR)/basic_test

simple: $(BUILDDIR)/simple_test
	./$(BUILDDIR)/simple_test

safety: $(BUILDDIR)/safety_test
	./$(BUILDDIR)/safety_test

v2: $(BUILDDIR)/v2_test
	./$(BUILDDIR)/v2_test

v4: $(BUILDDIR)/v4_test
	./$(BUILDDIR)/v4_test

evmc: $(BUILDDIR)/evmc_test
	./$(BUILDDIR)/evmc_test

test: simple basic v2 v4 evmc safety pq

pq: $(BUILDDIR)/test_pq_hegota
	./$(BUILDDIR)/test_pq_hegota

$(BUILDDIR)/test_pq_hegota: sdks/c/test_pq_hegota.c sdks/c/include/guillotine.h build-core | $(BUILDDIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $< -o $@ $(LDFLAGS) $(LDLIBS)

clean:
	rm -rf $(BUILDDIR)

help:
	@echo "From the repository root: make -f sdks/c/Makefile [test|basic|simple|safety|clean]"
