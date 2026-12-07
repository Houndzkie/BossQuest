#!/usr/bin/env bash
set -euo pipefail

export DOTNET_ROOT="${HOME}/.dotnet"
export PATH="${DOTNET_ROOT}:${PATH}"
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1

if [ ! -x "${DOTNET_ROOT}/dotnet" ]; then
  curl -sSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh
  chmod +x /tmp/dotnet-install.sh
  /tmp/dotnet-install.sh --channel 10.0 --install-dir "${DOTNET_ROOT}"
fi

# Clear any Windows-cached bin/obj outputs tracked in Git before publishing on Linux
rm -rf BossQuest/bin BossQuest/obj release

dotnet --info
dotnet publish BossQuest/BossQuest.csproj -c Release -o release
