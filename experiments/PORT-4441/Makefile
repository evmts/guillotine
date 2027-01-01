# Builds the stock NIF and the experimental engine from the same c-kzg and blst sources with the same flags.
# Nothing is written into CKZG_DIR. Normally run by `mix compile`.
CC ?= cc
CKZG_DIR ?= ../../lib/voltaire/lib/c-kzg-4844
PRIV ?= _build/native
ERTS_INCLUDE ?= $(shell erl -noshell -eval 'io:put_chars(filename:join([code:root_dir(), "usr", "include"])), halt().')

OBJ = $(PRIV)/obj
CKZG := $(abspath $(CKZG_DIR))
FLAGS = -std=c11 -O2 -fPIC -Wall -Wextra -I$(ERTS_INCLUDE) -isystem $(CKZG)/src -isystem $(CKZG)/blst/bindings $(EXTRA_CFLAGS)
ifeq ($(shell uname -s),Darwin)
SHARED = -bundle -undefined dynamic_lookup
else
SHARED = -shared
endif

all: $(PRIV)/ckzg_nif.so $(PRIV)/kzg_engine.so

$(OBJ)/libblst.a:
	mkdir -p $(OBJ)
	cd $(OBJ) && CC="$(CC)" sh $(CKZG)/blst/build.sh -D__BLST_PORTABLE__

$(OBJ)/ckzg.o: $(CKZG)/src/ckzg.c $(OBJ)/libblst.a
	$(CC) $(FLAGS) -c -o $@ $<

$(PRIV)/ckzg_nif.so: $(CKZG)/bindings/elixir/native/src/ckzg_wrap.c $(OBJ)/ckzg.o
	$(CC) $(FLAGS) $(SHARED) -o $@ $^ $(OBJ)/libblst.a

$(PRIV)/kzg_engine.so: native/kzg_engine.c $(OBJ)/ckzg.o
	$(CC) $(FLAGS) $(SHARED) -pthread -o $@ $^ $(OBJ)/libblst.a

.PHONY: all
