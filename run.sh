#!/bin/sh
# midair-docker — one script to run a self-hosted midair.
#
#   ./run.sh <portal-token> <public-url>
#
# That is the whole configuration surface: a Portal token and the address your
# users reach this instance at. Given the token, run.sh downloads the ready,
# release-baked image from the Portal (the same proteos token as self-update),
# verifies it, loads it, and starts the core beside MongoDB. All data lives in
# ./data next to this script. Nothing else to set, nothing else to point
# elsewhere.
#
# Examples:
#   ./run.sh mid_dl_xxxxxxxx http://localhost:8080       # local / LAN, plain HTTP
#   ./run.sh mid_dl_xxxxxxxx https://midair.example.com  # public, behind a TLS proxy
#
# The token may instead be supplied in MIDAIR_PORTAL_TOKEN (so it stays out of
# your shell history); then pass only the URL. Offline: if you already have the
# image archive (midair-docker-*.tar.xz) beside this script, run.sh loads it and
# the token is optional.

set -eu

usage() {
	cat >&2 <<'EOF'
Usage: ./run.sh <portal-token> <public-url>
       MIDAIR_PORTAL_TOKEN=... ./run.sh <public-url>
       ./run.sh            (no arguments: asks for the token and the URL)

  <portal-token>  self-hosted subscription token (mid_dl_...) from the Portal
                  (Products -> actions -> Show token)
  <public-url>    the address users open this instance at, e.g.
                    http://localhost:8080       (local / LAN, plain HTTP)
                    https://midair.example.com  (public, behind a TLS proxy)
EOF
	exit 2
}

# --- the (only) two inputs --------------------------------------------------
# token + public URL, from arguments or, with no arguments, asked interactively.
case $# in
	2) TOKEN=$1; PUB=$2 ;;
	1) TOKEN=${MIDAIR_PORTAL_TOKEN:-}; PUB=$1 ;;
	0)
		if [ -r /dev/tty ] && [ -w /dev/tty ]; then
			TOKEN=${MIDAIR_PORTAL_TOKEN:-}
			if [ -z "$TOKEN" ]; then
				printf 'Portal token (mid_dl_...; leave blank for offline, needs a local image): ' > /dev/tty
				stty -echo 2>/dev/null </dev/tty || true
				IFS= read -r TOKEN < /dev/tty || true
				stty echo 2>/dev/null </dev/tty || true
				printf '\n' > /dev/tty
			fi
			printf 'Public URL [http://localhost:8080]: ' > /dev/tty
			IFS= read -r PUB < /dev/tty || true
			[ -n "$PUB" ] || PUB="http://localhost:8080"
		else
			echo "run.sh: no arguments and no terminal to prompt from." >&2
			usage
		fi
		;;
	*) usage ;;
esac

case "$PUB" in
	http://*|https://*) ;;
	*) echo "run.sh: public-url must start with http:// or https://" >&2; usage ;;
esac

scheme=${PUB%%://*}
rest=${PUB#*://}
hostport=${rest%%/*}
case "$hostport" in
	*:*) host=${hostport%:*}; port=${hostport##*:} ;;
	*)   host=$hostport;      port="" ;;
esac
[ -n "$host" ] || { echo "run.sh: could not read a host from '$PUB'." >&2; usage; }

if [ "$scheme" = "https" ]; then
	cookie_insecure=0
else
	cookie_insecure=1
fi
# The port midair binds on this host: an explicit port in the URL wins;
# otherwise 8080. For HTTPS, terminate TLS in a proxy that forwards to this.
host_port=${port:-8080}

# The Portal the image is fetched from. Fixed to production; the inner override
# exists only for our own testing against a local Portal and is not a
# user-facing setting.
PORTAL_API=${MIDAIR_PORTAL_URL:-https://midair.dev/api}

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{print $1}'
	else
		shasum -a 256 "$1" | awk '{print $1}'
	fi
}

# --- obtain and load the image ----------------------------------------------
# Download once, load once. We remember (in ./data/.image-state) the sha256 of
# the image we loaded and the tag it produced. On each run we ask the Portal
# for the current sha256 (cheap: the /latest quota is large) and:
#   * unchanged and the image is still loaded -> reuse it, no download, no load;
#   * changed (or image gone)                 -> download the new one and load;
#   * Portal unreachable / 404                 -> reuse the last loaded image,
#     else a midair-docker-*.tar.xz beside this script; else stop.
# An explicit MIDAIR_IMAGE short-circuits everything (run a tag you pre-loaded).
STATE_FILE=./data/.image-state
image="${MIDAIR_IMAGE:-}"

if [ -z "$image" ]; then
	mkdir -p ./data
	have_sha=""; have_img=""
	if [ -f "$STATE_FILE" ]; then
		have_sha=$(awk '$1=="sha256"{print $2; exit}' "$STATE_FILE")
		have_img=$(awk '$1=="image"{print $2; exit}' "$STATE_FILE")
	fi

	# Ask the Portal what the current image is (token in a 0600 curl config so
	# it never reaches argv / the process list).
	want_sha=""; want_file=""; cfg=""
	if [ -n "$TOKEN" ]; then
		umask 077
		cfg=$(mktemp "${TMPDIR:-/tmp}/midair-dl.XXXXXX" 2>/dev/null) || cfg=""
		if [ -n "$cfg" ]; then
			printf 'header = "x-platform-token: %s"\n' "$TOKEN" > "$cfg"
			echo "run.sh: checking the Portal for the current image ($PORTAL_API) ..." >&2
			if latest=$(curl -fsS -m 30 --config "$cfg" "$PORTAL_API/midair/docker/latest"); then
				want_file=$(printf '%s' "$latest" | python3 -c 'import sys,json;print(json.load(sys.stdin)["filename"])' 2>/dev/null || true)
				want_sha=$(printf '%s' "$latest" | python3 -c 'import sys,json;print(json.load(sys.stdin)["sha256"])' 2>/dev/null || true)
			else
				echo "run.sh: Portal check failed (404 = no stable docker build yet; or token/limit) — using what is already here." >&2
			fi
		fi
	fi

	if [ -n "$want_sha" ] && [ "$want_sha" = "$have_sha" ] && [ -n "$have_img" ] \
	   && docker image inspect "$have_img" >/dev/null 2>&1; then
		image="$have_img"
		echo "run.sh: image unchanged (sha256 $want_sha); reusing $image — no download, no load." >&2
	else
		archive=""; downloaded_tmp=""
		if [ -n "$want_sha" ]; then
			# There is a current image to fetch. Reuse a matching local file you
			# placed yourself, else download to a temp file (the only path that
			# spends the download quota, and only when the image changed).
			if [ -n "$want_file" ] && [ -f "$want_file" ] && [ "$(sha256_of "$want_file")" = "$want_sha" ]; then
				echo "run.sh: $want_file already here and matches; loading it." >&2
				archive="$want_file"
			else
				echo "run.sh: downloading $want_file ..." >&2
				if curl -fsS -m 1800 --config "$cfg" -o "$want_file.part" "$PORTAL_API/midair/docker/download"; then
					got=$(sha256_of "$want_file.part")
					if [ "$got" = "$want_sha" ]; then
						archive="$want_file.part"; downloaded_tmp="$want_file.part"
					else
						echo "run.sh: sha256 mismatch (want $want_sha, got $got) — refusing." >&2
						rm -f "$want_file.part"
					fi
				else
					echo "run.sh: image download failed." >&2; rm -f "$want_file.part"
				fi
			fi
		else
			# Portal unavailable / 404: reuse the image we loaded before if it is
			# still there, else fall back to a local archive you placed here.
			if [ -n "$have_img" ] && docker image inspect "$have_img" >/dev/null 2>&1; then
				image="$have_img"
				echo "run.sh: offline — reusing the previously loaded image $have_img." >&2
			else
				archive=$(ls midair-docker-*.tar.xz 2>/dev/null | sort | tail -n1 || true)
				[ -n "$archive" ] && echo "run.sh: offline — loading local archive $archive." >&2
			fi
		fi

		if [ -z "$image" ] && [ -n "$archive" ]; then
			echo "run.sh: loading the image into docker ..." >&2
			loaded=$(xz -dc "$archive" | docker load)
			echo "$loaded"
			image=$(printf '%s\n' "$loaded" | sed -n 's/^Loaded image: *//p' | head -n1)
			if [ -n "$image" ]; then
				printf 'sha256 %s\nimage %s\n' "${want_sha:-$(sha256_of "$archive")}" "$image" > "$STATE_FILE"
			fi
		fi
		# The archive was only transport: once the image is in docker we drop
		# what we downloaded. A *.tar.xz you placed here yourself is left alone.
		[ -n "$downloaded_tmp" ] && rm -f "$downloaded_tmp"
	fi
	[ -n "$cfg" ] && rm -f "$cfg"
fi

if [ -z "$image" ]; then
	echo "run.sh: could not obtain the image, and will not start a stale one." >&2
	echo "  The Portal has no image for your token (e.g. 404 = no stable docker" >&2
	echo "  build yet) and nothing is cached here. Put a midair-docker-*.tar.xz" >&2
	echo "  next to this script, or set MIDAIR_IMAGE=<tag> to run a loaded image." >&2
	exit 1
fi

# --- run --------------------------------------------------------------------
files="-f docker-compose.yml"
# On Linux the analysis / build / TE sandboxes need host networking (see the
# README); Docker Desktop (Mac/Windows) has no real host network, so bridge.
if [ "$(uname -s)" = "Linux" ]; then
	files="$files -f docker-compose.hostnet.yml"
fi

mkdir -p data/midair data/mongo

export MIDAIR_IMAGE="$image"
export MIDAIR_PORTAL_TOKEN="$TOKEN"
export PUB_URL="$PUB"
export PUB_FQDN="$host"
export COOKIE_INSECURE="$cookie_insecure"
export HOST_PORT="$host_port"

echo "run.sh: starting $image at $PUB ..."
# shellcheck disable=SC2086
docker compose $files up -d

echo
echo "run.sh: midair is up. Open $PUB"
echo "        logs:  docker compose $files logs -f midair"
echo "        stop:  docker compose $files down"
