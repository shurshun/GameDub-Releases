#!/bin/zsh
set -eu
cd "${0:A:h:h}"
zsh Tools/AssistantRuntime.sh
root=.local/assistant-runtime
stamp="$(cat "$root/.version") $*"
if [[ -r .local/assistant-signed && "$(cat .local/assistant-signed)" == "$stamp" ]]; then exit 0; fi
find "$root" -type f \( -name '*.dylib' -o -name '*.so' -o -name python3.12 \) -print0 | xargs -0 -n1 -P4 codesign --force "$@"
echo "$stamp" >.local/assistant-signed
