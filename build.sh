#!/bin/bash
# Builds Portly Custom.app and the portly CLI, then installs both.
#
#   ./build.sh            build + install to /Applications and /usr/local/bin
#   ./build.sh --no-install   build only, leaves the bundle in ./dist
#   ./build.sh --run          build, install, and relaunch the app
#   ./build.sh --forever      build, install, and enable launch at login
#   ./build.sh --release      universal, ad-hoc signed ZIP for a GitHub release
#   ./build.sh --remote       build and install Portly Remote instead (add --run to open it)
#
# --remote builds the second app this code can be: Portly Remote, whose projects
# and terminals live on another machine reached over SSH. It has its own name,
# bundle identifier, icon, settings folder (~/.config/portly-remote) and control
# port, so it installs and runs beside Portly Custom without touching it: no CLI,
# skill or agent rule is installed, and a running Portly Custom is left alone.
#
# --release carries nothing personal: it never touches the local configuration in
# ~/.config/portly, and it signs ad-hoc instead of with a developer certificate,
# so no Apple ID, team identifier or machine name ends up in the archive.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST="$ROOT/dist"
INSTALL=1
RUN=0
FOREVER=0
RELEASE=0
REMOTE=0
RUNNING_SERVERS=()

# `pgrep -x Portly` misses the app whenever the caller runs with a restricted
# view of the process table, and trashing a live bundle from under a running app
# is exactly the failure that detection is there to prevent. The control port is
# the reliable signal: a running Portly listens on it.
#
# So does an `ssh` that forwards the port of a Portly on another machine. That
# one is not this Mac's Portly: taking it for it would send `portly quit`
# through the forward and stop the other machine's servers, then wait for a
# port that never frees. A listener that is `ssh` is left out.
portly_pid() {
  local pid
  for pid in $(lsof -nP -iTCP:"$CONTROL_PORT" -sTCP:LISTEN -t 2>/dev/null); do
    case "$(ps -p "$pid" -o comm= 2>/dev/null)" in
      ssh|*/ssh) continue ;;
    esac
    echo "$pid"
    return
  done
}

# Each variant has an executable name of its own, so looking for one never
# finds the other: building Portly Remote must not quit a running Portly Custom,
# and the other way round.
portly_is_running() {
  pgrep -x "$EXECUTABLE" >/dev/null 2>&1 || [ -n "$(portly_pid)" ]
}

# `trash` is a personal convenience, not a dependency: anyone who clones the
# repository should be able to build without installing it.
discard() {
  [ -e "$1" ] || return 0
  if command -v trash >/dev/null 2>&1; then
    trash "$1"
  else
    rm -rf "$1"
  fi
}

for arg in "$@"; do
  case "$arg" in
    --no-install) INSTALL=0 ;;
    --run) RUN=1 ;;
    --forever) FOREVER=1 ;;
    --release) RELEASE=1; INSTALL=0 ;;
    --remote) REMOTE=1 ;;
    *) echo "Unknown flag: $arg" >&2; exit 1 ;;
  esac
done

if [ "$REMOTE" -eq 1 ]; then
  if [ "$RELEASE" -eq 1 ] || [ "$FOREVER" -eq 1 ]; then
    echo "--remote does not combine with --release or --forever" >&2
    exit 1
  fi
  APP_NAME="Portly Remote"
  BUNDLE_ID="dev.portly.remote"
  EXECUTABLE="PortlyRemote"
  VARIANT="remote"
  CONTROL_PORT=7747
else
  APP_NAME="Portly Custom"
  BUNDLE_ID="dev.portly.app"
  EXECUTABLE="Portly"
  VARIANT="local"
  CONTROL_PORT=7737
fi
APP="$DIST/$APP_NAME.app"

echo "==> Building (release)"
cd "$ROOT"

# Newer toolchains default to the Swift Build engine, which compiles SwiftTerm's
# Metal shaders and so fails outright on a Mac without the separately downloaded
# Metal Toolchain. The native engine ships the shader source as a resource and
# SwiftTerm compiles it on first use, which is all Portly needs. Asked for by
# name wherever the option exists, so every Mac builds the same way.
SWIFT_BUILD=(swift build -c release)
if swift build --help 2>/dev/null | grep -q -- '--build-system'; then
  SWIFT_BUILD+=(--build-system native)
fi

if [ "$RELEASE" -eq 1 ]; then
  "${SWIFT_BUILD[@]}" --triple arm64-apple-macosx14.0 --product PortlyApp
  "${SWIFT_BUILD[@]}" --triple x86_64-apple-macosx14.0 --product PortlyApp
  "${SWIFT_BUILD[@]}" --triple arm64-apple-macosx14.0 --product portly
  "${SWIFT_BUILD[@]}" --triple x86_64-apple-macosx14.0 --product portly
  ARM64_BIN_DIR="$("${SWIFT_BUILD[@]}" --triple arm64-apple-macosx14.0 --show-bin-path)"
  X86_64_BIN_DIR="$("${SWIFT_BUILD[@]}" --triple x86_64-apple-macosx14.0 --show-bin-path)"
  BIN_DIR="$ARM64_BIN_DIR"
else
  "${SWIFT_BUILD[@]}" --product PortlyApp
  "${SWIFT_BUILD[@]}" --product portly
  BIN_DIR="$("${SWIFT_BUILD[@]}" --show-bin-path)"
fi

VERSION="$(grep -o '"[0-9][^"]*"' "$ROOT/Sources/PortlyCore/Version.swift" | tr -d '"')"

echo "==> Assembling $APP_NAME.app"
discard "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

if [ "$RELEASE" -eq 1 ]; then
  lipo -create "$ARM64_BIN_DIR/PortlyApp" "$X86_64_BIN_DIR/PortlyApp" -output "$APP/Contents/MacOS/$EXECUTABLE"
  ARCHITECTURES="$(lipo -archs "$APP/Contents/MacOS/$EXECUTABLE")"
  case " $ARCHITECTURES " in
    *" arm64 "*) ;;
    *) echo "Universal build is missing arm64: $ARCHITECTURES" >&2; exit 1 ;;
  esac
  case " $ARCHITECTURES " in
    *" x86_64 "*) ;;
    *) echo "Universal build is missing x86_64: $ARCHITECTURES" >&2; exit 1 ;;
  esac
  echo "    architectures: $ARCHITECTURES"
else
  cp "$BIN_DIR/PortlyApp" "$APP/Contents/MacOS/$EXECUTABLE"
fi

# SwiftPM resource bundles: the app's glyphs, and SwiftTerm's shaders.
for bundle in "$BIN_DIR"/*.bundle; do
  [ -e "$bundle" ] || continue
  cp -R "$bundle" "$APP/Contents/Resources/"
done

# The glyph bundle has to travel inside the app. On the Mac that built it a
# missing copy goes unnoticed, because the build directory is still there to
# fall back on; everywhere else the app would come up without a single icon.
GLYPHS="$APP/Contents/Resources/Portly_PortlyApp.bundle"
if [ -z "$(find "$GLYPHS" -name icon-catalog.json -print -quit 2>/dev/null)" ]; then
  echo "The glyph bundle did not make it into the app: $GLYPHS" >&2
  exit 1
fi

# The downloadable app performs agent setup itself, so it must carry both the
# distributable skill and a CLI matching the app's architectures.
cp -R "$ROOT/skills/portly" "$APP/Contents/Resources/portly-skill"
if [ "$RELEASE" -eq 1 ]; then
  lipo -create "$ARM64_BIN_DIR/portly" "$X86_64_BIN_DIR/portly" -output "$APP/Contents/Resources/portly-cli"
else
  cp "$BIN_DIR/portly" "$APP/Contents/Resources/portly-cli"
fi
chmod +x "$APP/Contents/Resources/portly-cli"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>${APP_NAME}</string>
	<key>CFBundleDisplayName</key>
	<string>${APP_NAME}</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleExecutable</key>
	<string>${EXECUTABLE}</string>
	<key>PortlyVariant</key>
	<string>${VARIANT}</string>
	<key>CFBundleIconFile</key>
	<string>Portly</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${VERSION}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSSupportsAutomaticTermination</key>
	<false/>
	<key>NSSupportsSuddenTermination</key>
	<false/>
	<key>UTExportedTypeDeclarations</key>
	<array>
		<dict>
			<key>UTTypeIdentifier</key>
			<string>dev.portly.project-reference</string>
			<key>UTTypeDescription</key>
			<string>Portly project</string>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.data</string>
			</array>
		</dict>
		<dict>
			<key>UTTypeIdentifier</key>
			<string>dev.portly.terminal-tab</string>
			<key>UTTypeDescription</key>
			<string>Portly terminal tab</string>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.data</string>
			</array>
		</dict>
		<dict>
			<key>UTTypeIdentifier</key>
			<string>dev.portly.session-tab</string>
			<key>UTTypeDescription</key>
			<string>Portly coding session</string>
			<key>UTTypeConformsTo</key>
			<array>
				<string>public.data</string>
			</array>
		</dict>
	</array>
</dict>
</plist>
PLIST

echo "==> Icon"
if swift "$ROOT/Tools/makeicon.swift" "$APP/Contents/Resources/Portly.icns" "$VARIANT" >/dev/null 2>&1; then
  echo "    generated"
else
  echo "    skipped (icon generation failed, using the default)"
fi

if [ "$RELEASE" -eq 1 ]; then
  # An ad-hoc signature is deliberate. A Developer ID certificate would stamp the
  # maintainer's Apple ID and team identifier into every downloaded copy, and this
  # fork is not notarized, so the download instructions clear the quarantine flag
  # instead. Nothing about the machine that built the archive travels with it.
  echo "==> Signing (ad-hoc)"
  codesign --force --sign - "$APP/Contents/Resources/portly-cli"
  codesign --force --deep --sign - "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"

  ARCHIVE="$DIST/Portly-Studio-macOS.zip"
  discard "$ARCHIVE"
  echo "==> Archiving"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"
  echo "    $ARCHIVE"
else
  # A fixed identity keeps the TCC grants (Full Disk Access, Accessibility)
  # across rebuilds; ad-hoc signatures change every build and lose them.
  DEV_IDENTITY="${PORTLY_DEV_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)}"
  if [ -n "$DEV_IDENTITY" ] && codesign --force --deep --sign "$DEV_IDENTITY" "$APP" >/dev/null 2>&1; then
    echo "==> Signed with $DEV_IDENTITY"
  else
    echo "==> Signing (ad-hoc)"
    codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "    ad-hoc signing failed, continuing"
  fi
fi

if [ "$INSTALL" -eq 1 ] && [ "$REMOTE" -eq 1 ]; then
  # Portly Remote is only an app: it supervises nothing on this Mac, so there
  # is no CLI, skill or agent rule to install, and nothing of Portly Custom's
  # is read, quit or replaced. Its terminals run on the host and survive this.
  echo "==> Installing"
  if portly_is_running; then
    echo "    quitting the running $APP_NAME (its terminals keep running on the host)"
    osascript -e "quit app \"$APP_NAME\"" >/dev/null 2>&1 || true
    for _ in {1..40}; do
      portly_is_running || break
      sleep 0.25
    done
    if portly_is_running; then
      echo "    $APP_NAME did not quit; close its open sheet and run the installer again" >&2
      exit 1
    fi
  fi
  discard "/Applications/$APP_NAME.app"
  cp -R "$APP" "/Applications/$APP_NAME.app"
  echo "    /Applications/$APP_NAME.app"
  if [ "$RUN" -eq 1 ]; then
    echo "==> Launching"
    open "/Applications/$APP_NAME.app"
  fi
  echo "Done."
  exit 0
fi

if [ "$INSTALL" -eq 1 ]; then
  echo "==> Installing"
  if portly_is_running; then
    if command -v portly >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
      while IFS= read -r server_id; do
        [ -n "$server_id" ] && RUNNING_SERVERS+=("$server_id")
      done < <(portly status --json 2>/dev/null | jq -r '.projects[].servers[] | select(.state != "stopped" and .state != "failed") | .id')
    fi
    echo "    quitting the running Portly (this stops your servers)"
    if command -v portly >/dev/null 2>&1; then
      portly quit >/dev/null 2>&1 || true
    fi
    osascript -e 'quit app "Portly Custom"' >/dev/null 2>&1 || true
    osascript -e 'quit app "Portly"' >/dev/null 2>&1 || true
    for _ in {1..40}; do
      portly_is_running || break
      sleep 0.25
    done
    if portly_is_running; then
      echo "    Portly did not quit; close its open sheet and run the installer again" >&2
      exit 1
    fi
  fi
  discard /Applications/Portly.app
  discard "/Applications/Portly Custom.app"
  cp -R "$APP" "/Applications/Portly Custom.app"
  echo "    /Applications/Portly Custom.app"

  # Every writable bin directory on PATH gets the CLI, so a stale copy of the
  # stock Portly CLI can never shadow the custom one.
  CLI_TARGET=""
  for candidate in /opt/homebrew/bin /usr/local/bin "$HOME/.local/bin"; do
    if [ -d "$candidate" ] && [ -w "$candidate" ] && { [ -z "$CLI_TARGET" ] || [ -e "$candidate/portly" ]; }; then
      cp "$APP/Contents/Resources/portly-cli" "$candidate/portly"
      chmod +x "$candidate/portly"
      echo "    $candidate/portly"
      [ -z "$CLI_TARGET" ] && CLI_TARGET="$candidate/portly"
    fi
  done

  if [ -n "$CLI_TARGET" ]; then
    :
  else
    echo "    no writable bin directory found, run:"
    echo "      sudo cp '$BIN_DIR/portly' /usr/local/bin/portly"
  fi

  SKILL_TARGET="$HOME/.agents/skills/portly"
  mkdir -p "$HOME/.agents/skills"
  if [ -L "$SKILL_TARGET" ]; then
    rm -f "$SKILL_TARGET"
  else
    discard "$SKILL_TARGET"
  fi
  cp -R "$ROOT/skills/portly" "$SKILL_TARGET"
  echo "    $SKILL_TARGET"

  AGENTS_FILE="$HOME/.agents/AGENTS.md"
  mkdir -p "$(dirname "$AGENTS_FILE")"
  RULE_SNIPPET="$(mktemp "${TMPDIR:-/tmp}/portly-rule.XXXXXX")"
  cat > "$RULE_SNIPPET" <<'RULE'
<!-- portly:managed-rule:start -->
## Development servers

- Always use Portly (`portly ...`) to start, stop, restart, inspect, or keep local development servers running.
- Start with `portly status`. Use `portly status --details` only for the full inventory and metrics, and `--json` only for machine-readable fields. Reuse a healthy managed server; if an in-scope server is running outside Portly, register it and use `portly take-over <project/server> --json`.
- For long-lived or reusable work, create a project and server.
- For builds, tests, code generation, previews, demos, and other bounded one-off work, run `job_id="$(portly temp '<command>' --path <folder> --timeout 30m)"`, then `portly wait "$job_id"`. `temp` returns immediately with an ID; `wait` prints captured logs and exits with the command's real code. A timeout kills the whole process group and exits with code `124`.
- Never launch persistent development servers directly, in the background, or through another supervisor.
<!-- portly:managed-rule:end -->
RULE

  if [ -f "$AGENTS_FILE" ] && grep -q 'portly:managed-rule:start' "$AGENTS_FILE" && grep -q 'portly:managed-rule:end' "$AGENTS_FILE"; then
    UPDATED_RULES="$(mktemp "${TMPDIR:-/tmp}/portly-agents.XXXXXX")"
    awk -v rule_file="$RULE_SNIPPET" '
      /<!-- portly:managed-rule:start -->/ {
        while ((getline line < rule_file) > 0) print line
        close(rule_file)
        replacing = 1
        next
      }
      replacing && /<!-- portly:managed-rule:end -->/ { replacing = 0; next }
      !replacing { print }
    ' "$AGENTS_FILE" > "$UPDATED_RULES"
    mv "$UPDATED_RULES" "$AGENTS_FILE"
    echo "    $AGENTS_FILE (Portly rules updated)"
  else
    if [ -s "$AGENTS_FILE" ]; then printf '\n' >> "$AGENTS_FILE"; fi
    cat "$RULE_SNIPPET" >> "$AGENTS_FILE"
    echo "    $AGENTS_FILE (Portly rules added)"
  fi
  rm -f "$RULE_SNIPPET"
fi

if [ "$FOREVER" -eq 1 ]; then
  if [ "$INSTALL" -ne 1 ]; then
    echo "    --forever requires installation; remove --no-install" >&2
    exit 1
  fi
  echo "==> Enabling launch at login"
  portly forever enable
elif [ "$RUN" -eq 1 ]; then
  echo "==> Launching"
  open "/Applications/Portly Custom.app"
fi

if { [ "$FOREVER" -eq 1 ] || [ "$RUN" -eq 1 ]; } && [ "${#RUNNING_SERVERS[@]}" -gt 0 ]; then
  echo "==> Restoring active servers"
  # The app needs a moment to bring its control API up after `open`.
  for _ in {1..60}; do
    curl -s -o /dev/null "http://127.0.0.1:7737/status" && break
    sleep 0.25
  done
  for server_id in "${RUNNING_SERVERS[@]}"; do
    portly start "$server_id" --json >/dev/null
    echo "    $server_id"
  done
fi

echo "Done."
