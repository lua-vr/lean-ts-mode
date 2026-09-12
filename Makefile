.PHONY: all infoview test test-plugin
all: infoview

EMACS ?= emacs

# The tests start a Lean server and so need `lean' and `lake'.
test:
	$(EMACS) -Q --batch -L . -l test/lean-ts-server-tests.el \
-f ert-run-tests-batch-and-exit

# The plugin's own tests (plugin/ToolTest), against the Lean version of
# plugin/lean-toolchain.
test-plugin:
	cd plugin && lake test

# The server plugin is not built here: lean-ts-server.el builds it on
# demand for the Lean version of each project (see
# `lean-ts-server-plugin-build').

infoview:
	cd infoview &&\
npx rsbuild build &&\
rm -r ../data/infoview &&\
cp -r dist ../data/infoview
