#!/bin/sh
# midair-docker installer — one command to a running self-hosted midair.
#
#   curl -fsSL https://raw.githubusercontent.com/interpretica-io/midair-docker/main/install.sh \
#       | sh -s -- <portal-token> <public-url>
#
# It creates ./midair in the current folder, drops the compose files and run.sh
# there, then hands off to run.sh: that downloads the ready, release-baked image
# from the Portal with your token, VERIFIES its SHA-256 against the Portal's
# signed /latest, loads it, and starts the core beside MongoDB.
#
# To keep the token out of your shell history, pass it in the environment:
#   MIDAIR_PORTAL_TOKEN=mid_dl_... \
#     sh -c "$(curl -fsSL .../install.sh)" -- <public-url>
#
# Paranoid path (verify the installer before running it):
#   curl -fsSL .../install.sh         -o install.sh
#   curl -fsSL .../install.sh.sha256  -o install.sh.sha256
#   sha256sum -c install.sh.sha256     # or: shasum -a 256 -c
#   sh install.sh <portal-token> <public-url>
#
# What you trust: the TLS fetch of this script, and then the token-authenticated
# Portal — the image bytes are checked against the Portal's SHA-256 and the
# release inside the image is OpenPGP-signed. Nothing runs unverified.

set -eu

REPO_RAW="${MIDAIR_REPO_RAW:-https://raw.githubusercontent.com/interpretica-io/midair-docker/main}"
DIR="${MIDAIR_DIR:-midair}"
FILES="docker-compose.yml docker-compose.hostnet.yml run.sh README.md"

say() { echo "midair-install: $*" >&2; }
die() { echo "midair-install: ERROR: $*" >&2; exit 1; }

# Prerequisites.
for t in docker curl xz; do
	command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
done
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required (the 'docker compose' subcommand)."

# Target directory in the current folder.
if [ -e "$DIR" ] && [ ! -d "$DIR" ]; then
	die "'$DIR' exists and is not a directory."
fi
mkdir -p "$DIR"
cd "$DIR"

say "installing midair-docker into $(pwd) ..."
for f in $FILES; do
	curl -fsSL -o "$f" "$REPO_RAW/$f" || die "could not fetch $f from $REPO_RAW"
done
chmod +x run.sh

say "starting (this downloads and verifies the image on first run) ..."
# run.sh takes <portal-token> <public-url>, or just <public-url> with the token
# in MIDAIR_PORTAL_TOKEN. Whatever was passed after `--` is forwarded as-is.
exec ./run.sh "$@"
