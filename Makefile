.PHONY: all plugin infoview
all: plugin infoview

# Number of most recent stable and pre-release (rc) Lean 4 releases to build
# the server plugin against.  A Lean plugin's compiled .so is only
# ABI-compatible with the exact Lean version that built it, so we build one
# .so per release and let lean-ts-server.el pick the one matching the
# project's `lean --version` at connection time.
N_RELEASES := 3 
N_RC := 3

plugin:
	toolchains=$$(curl -sf https://api.github.com/repos/leanprover/lean4/releases | jq -r '(([.[] | select(.prerelease == false)] | .[0:$(N_RELEASES)]) + ([.[] | select(.prerelease == true)] | .[0:$(N_RC)])) | .[].tag_name') &&\
mkdir -p data/plugin &&\
rm -f data/plugin/libServerPlugin-*.so &&\
for tc in $$toolchains; do \
  echo "== plugin: building against leanprover/lean4:$$tc ==" &&\
  (cd plugin && rm -rf .lake/build && elan run --install leanprover/lean4:$$tc lake build) &&\
  cp plugin/.lake/build/lib/libplugin_ServerPlugin.so data/plugin/libServerPlugin-$$tc.so || exit 1; \
done

infoview:
	cd infoview &&\
npx rsbuild build &&\
rm -r ../data/infoview &&\
cp -r dist ../data/infoview
