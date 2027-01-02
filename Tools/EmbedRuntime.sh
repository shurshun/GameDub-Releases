#!/bin/zsh
set -eu
dest="$1"
shift
mkdir -p "$dest"
rsync -a --exclude='/lib/python3.12/site-packages/scipy/**/tests/' .local/assistant-runtime/ "$dest/"
# uv sets the absolute prefix when installing CPython on the builder.
install_name_tool -id '@rpath/libpython3.12.dylib' "$dest/lib/libpython3.12.dylib"
codesign --force "$@" "$dest/lib/libpython3.12.dylib"
ruby -e 'path=ARGV.first; s=File.read(path); prefix=s[/"BINDIR": "([^"]+)\/bin"/,1]; abort "Unknown Python prefix" unless prefix; File.write(path,s.gsub(prefix,"__GD_PREFIX__")+"\nimport sys\nbuild_time_vars = {k: v.replace(\"__GD_PREFIX__\", sys.base_prefix) if isinstance(v, str) else v for k,v in build_time_vars.items()}\n")' "$dest/lib/python3.12/_sysconfigdata__darwin_darwin.py"
