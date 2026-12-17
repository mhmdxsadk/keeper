#!/bin/sh
# Keeper installer for Linux with systemd.
#
#   curl -fsSL https://raw.githubusercontent.com/mhmdxsadk/keeper/main/scripts/install.sh | sudo sh
#   curl -fsSL .../install.sh | sudo sh -s -- --version 0.1.0
#
# Options (or the matching environment variable):
#   --version X.Y.Z      KEEPER_VERSION     release to install (default: latest)
#
# The release archive is verified against its SHA-256 checksum before anything
# is installed, and against its cosign signature when cosign is available.
# Keeper is installed but never enabled or started on a fresh install: it
# needs a bot token and a config first. Re-running upgrades the binary and
# unit, keeps your config, and restarts a running service.
#
# Keeper talks to Latch (https://github.com/mhmdxsadk/latch) over its admin
# socket, so install Latch first.

set -eu

REPO="mhmdxsadk/keeper"
PREFIX="/usr/local/bin"
CONFIG_DIR="/etc/keeper"
STATE_DIR="/var/lib/keeper"

say() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
	printf 'error: %s\n' "$*" >&2
	exit 1
}

need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required but not installed"; }

# installed_config prints the config file the installed keeper service starts
# with: the --config in its ExecStart (a drop-in may have moved it), else the
# default. Run it before the unit file is replaced.
installed_config() {
	out=$(systemctl show --property=ExecStart --value keeper 2>/dev/null || true)
	found=$(printf '%s\n' "$out" | sed -n 's/.*argv\[\]=[^;]*--config[= ]\([^ ;]*\).*/\1/p' | head -n 1)
	case "$found" in
	/*) printf '%s' "$found" ;;
	*) printf '%s' "$CONFIG_DIR/config.yaml" ;;
	esac
}

sha256_check() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum -c "$1" >/dev/null
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 -c "$1" >/dev/null
	else
		die "sha256sum or shasum is required to verify the download"
	fi
}

latest_version() {
	url=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest") ||
		die "could not determine the latest release"
	case "$url" in
	*/releases/tag/v*) printf '%s' "${url##*/tag/v}" ;;
	*) die "no published release found (use --version)" ;;
	esac
}

main() {
	version="${KEEPER_VERSION:-}"
	while [ $# -gt 0 ]; do
		case "$1" in
		--version)
			[ $# -ge 2 ] || die "--version needs a value"
			version="$2"
			shift 2
			;;
		*) die "unknown option: $1" ;;
		esac
	done

	[ "$(uname -s)" = "Linux" ] || die "this installer supports Linux only"
	[ "$(id -u)" -eq 0 ] || die "run as root, for example: curl -fsSL <url> | sudo sh"
	[ -d /run/systemd/system ] || die "systemd is required"
	for c in curl tar sed grep install systemctl; do need "$c"; done

	case "$(uname -m)" in
	x86_64 | amd64) arch="amd64" ;;
	aarch64 | arm64) arch="arm64" ;;
	*) die "unsupported architecture: $(uname -m)" ;;
	esac

	version="${version#v}"
	[ -n "$version" ] || version=$(latest_version)
	case "$version" in
	*[!0-9A-Za-z.+-]* | "") die "invalid version: $version" ;;
	esac

	archive="keeper_${version}_linux_${arch}.tar.gz"
	base="https://github.com/$REPO/releases/download/v$version"
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' EXIT INT TERM

	say "Downloading Keeper v$version ($arch)..."
	curl -fsSL -o "$tmp/$archive" "$base/$archive" || die "download failed: $base/$archive"
	curl -fsSL -o "$tmp/checksums.txt" "$base/checksums.txt" || die "download failed: $base/checksums.txt"

	if command -v cosign >/dev/null 2>&1; then
		curl -fsSL -o "$tmp/checksums.txt.sigstore.json" "$base/checksums.txt.sigstore.json" || die "download failed: checksums.txt.sigstore.json"
		cosign verify-blob \
			--bundle "$tmp/checksums.txt.sigstore.json" \
			--certificate-identity-regexp "^https://github.com/$REPO/\\.github/workflows/release\\.yml@" \
			--certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
			"$tmp/checksums.txt" >/dev/null 2>&1 || die "cosign signature verification failed"
		say "Verified cosign signature."
	else
		warn "cosign not found; skipping signature check (checksum is still verified)"
	fi

	grep "  $archive\$" "$tmp/checksums.txt" >"$tmp/archive.sha256" || die "$archive not listed in checksums.txt"
	(cd "$tmp" && sha256_check archive.sha256) || die "checksum mismatch for $archive"
	say "Verified SHA-256 checksum."

	tar -xzf "$tmp/$archive" -C "$tmp" keeper config/config.example.yaml packaging/systemd/keeper.service ||
		die "unexpected archive layout"

	if [ ! -S /run/latch/admin.sock ]; then
		warn "Latch is not running (no /run/latch/admin.sock); Keeper needs it. See https://github.com/mhmdxsadk/latch"
	fi

	config_file=$(installed_config)
	install -m 0755 "$tmp/keeper" "$PREFIX/keeper"
	install -m 0644 "$tmp/packaging/systemd/keeper.service" /etc/systemd/system/keeper.service
	install -d -m 0700 -o root -g root "$CONFIG_DIR"
	# Keeper keeps which requests it showed and the chat threads here.
	if [ -L "$STATE_DIR" ]; then
		die "$STATE_DIR is a symlink; Keeper needs a real folder"
	fi
	install -d -m 0700 -o root -g root "$STATE_DIR"
	# The example sits next to the config for reference; the config itself is
	# never written or changed here.
	install -m 0600 -o root -g root "$tmp/config/config.example.yaml" "$CONFIG_DIR/config.example.yaml"

	systemctl daemon-reload
	say "Installed Keeper v$version to $PREFIX/keeper."

	if [ ! -e "$config_file" ]; then
		cat <<EOF

Next steps:
  1. Create a bot with @BotFather and save its token in a root-only file.
  2. Copy $CONFIG_DIR/config.example.yaml to $config_file and edit it.
  3. sudo keeper validate
  4. sudo systemctl enable --now keeper
  5. Message the bot, then run the command it sends (sudo keeper pair ...).
  6. sudo keeper doctor

See the README for the agent chat and the automatic review.
EOF
	elif systemctl is-active --quiet keeper; then
		systemctl restart keeper
		say "Existing config kept; restarted the keeper service."
	else
		say "Existing config kept. Start it with: sudo systemctl enable --now keeper"
	fi
}

main "$@"
