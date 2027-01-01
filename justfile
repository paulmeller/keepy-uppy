app_name := "Keepy Uppy"
scheme := "Keepy Uppy"
project := "Keepy Uppy.xcodeproj"
derived_data := "build"
app_path := derived_data + "/Build/Products/Debug/" + app_name + ".app"
archive_path := derived_data + "/" + app_name + ".xcarchive"
export_path := derived_data + "/export"
dmg_path := derived_data + "/" + app_name + ".dmg"
# env_var_or_default, NOT env_var: just evaluates top-level assignments
# eagerly when the justfile loads, and env_var() aborts on a missing
# variable — plain env_var() here would break EVERY recipe (including
# `just build` and `just test`) on any machine without signing credentials
# exported. The signing recipes guard for empty values themselves.
signing_identity := env_var_or_default("KEEPY_UPPY_SIGNING_IDENTITY", "")
team_id := env_var_or_default("KEEPY_UPPY_TEAM_ID", "")
notary_profile := env_var_or_default("KEEPY_UPPY_NOTARY_PROFILE", "")
notary_key := env_var_or_default("KEEPY_UPPY_NOTARY_KEY", "")
notary_key_id := env_var_or_default("KEEPY_UPPY_NOTARY_KEY_ID", "")
notary_issuer := env_var_or_default("KEEPY_UPPY_NOTARY_ISSUER", "")
cask_tap := env_var_or_default("KEEPY_UPPY_CASK_TAP", "../homebrew-tap")

generate:
    xcodegen generate

build: generate
    xcodebuild build \
        -project "{{project}}" \
        -scheme "{{scheme}}" \
        -configuration Debug \
        -derivedDataPath "{{derived_data}}" \
        CODE_SIGN_IDENTITY=-

test: generate
    xcodebuild test \
        -project "{{project}}" \
        -scheme "{{scheme}}" \
        -derivedDataPath "{{derived_data}}" \
        CODE_SIGN_IDENTITY=-

run: build
    open "{{app_path}}"

# Build, test, Developer ID-sign, and atomically install into /Applications on
# this Mac (no Apple notarization credentials needed). Pass flags like
# `--dry-run`, `--skip-tests`, or `--force`: `just install-local --dry-run`.
install-local *args:
    bash packaging/install-local.sh {{args}}

# Both credentials are validated *before* the source file is touched, so a
# missing one aborts with a clean tree. The `trap ... EXIT` is installed
# before the substitution and runs on normal exit, a failing `xcodebuild`,
# and an interrupt alike — an end-of-recipe restore line only runs after
# success, which is exactly the gap that used to leave a real Team ID sitting
# in a tracked, committable file. This recipe used to depend on a separate
# `teamid` recipe (substitute) and rely on `export` calling a separate
# `restore-teamid` (restore) after `xcodebuild -exportArchive`; both are
# folded in here since `-exportArchive` repackages an already-built archive
# and never rereads Shared/SigningRequirement.swift, so nothing downstream
# needs the substitution to still be present once `archive`'s own
# `xcodebuild` call has finished.
# Substitutes the real Team ID into the signing requirement, archives, and restores the placeholder on every exit path.
# Bumps the build number stamped into all four targets.
#
# CFBundleVersion is what macOS uses to order builds *within* one marketing
# version, so two notarized builds sharing a number are indistinguishable to
# the system — and to anyone reporting a bug against "0.1.0". `notarize`
# depends on this, so every build that actually leaves this machine gets its
# own number; `archive` deliberately does not, since it is also the local
# signing smoke test and shouldn't churn a tracked file every run.
#
# It edits project.yml, which is tracked. That is the point: unlike the Team
# ID substitution below, this change is meant to be committed, so the number
# keeps climbing across releases instead of resetting.
bump:
    #!/usr/bin/env bash
    set -euo pipefail
    current=$(grep -oE 'CURRENT_PROJECT_VERSION: "[0-9]+"' project.yml \
        | grep -oE '[0-9]+' | sort -n | tail -1)
    next=$((current + 1))
    # Rewrites every target's value to the same number, so the four cannot
    # drift apart even if one is edited by hand.
    sed -i '' -E "s/CURRENT_PROJECT_VERSION: \"[0-9]+\"/CURRENT_PROJECT_VERSION: \"$next\"/g" project.yml
    echo "build number $current -> $next  (commit project.yml with the release)"

archive: generate
    #!/usr/bin/env bash
    set -euo pipefail
    test -n "{{signing_identity}}" || { echo "Set KEEPY_UPPY_SIGNING_IDENTITY (see README)"; exit 1; }
    test -n "{{team_id}}" || { echo "Set KEEPY_UPPY_TEAM_ID (see README)"; exit 1; }
    trap 'git checkout -- Shared/SigningRequirement.swift' EXIT
    sed -i '' 's/REPLACE_WITH_TEAM_ID/{{team_id}}/g' Shared/SigningRequirement.swift
    xcodebuild archive \
        -project "{{project}}" \
        -scheme "{{scheme}}" \
        -configuration Release \
        -archivePath "{{archive_path}}" \
        -derivedDataPath "{{derived_data}}" \
        CODE_SIGN_IDENTITY="{{signing_identity}}" \
        DEVELOPMENT_TEAM="{{team_id}}"

export: archive
    rm -rf "{{export_path}}"
    sed "s/KEEPY_UPPY_TEAM_ID/{{team_id}}/" packaging/ExportOptions.plist > "{{derived_data}}/ExportOptions.plist"
    xcodebuild -exportArchive \
        -archivePath "{{archive_path}}" \
        -exportPath "{{export_path}}" \
        -exportOptionsPlist "{{derived_data}}/ExportOptions.plist"

dmg: export
    rm -f "{{dmg_path}}"
    hdiutil create -volname "{{app_name}}" \
        -srcfolder "{{export_path}}/{{app_name}}.app" \
        -ov -format UDZO \
        "{{dmg_path}}"

# Prefers an App Store Connect API key over a stored keychain profile, and
# that order is deliberate.
#
# `notarytool store-credentials` writes somewhere `security` cannot reliably
# enumerate, and a profile that worked an hour ago can read back stale or
# missing — including from a shell that is merely sandboxed differently. The
# failure is silent and its error message is actively misleading: a stale
# profile answers every call with `HTTP 401 Invalid credentials … use the
# app-specific password generated at appleid.apple.com`, which reads as a
# revoked password rather than a keychain that handed over the wrong key. That
# sentence cost an afternoon once. Storing the same profile name twice makes it
# worse, because the second write appears to succeed and the first key keeps
# answering.
#
# The three key variables have no such indirection: the `.p8` either signs the
# JWT or it does not. Keep `KEEPY_UPPY_NOTARY_PROFILE` working for anyone who
# has one, but reach for it second.
notarize: bump export
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -n "{{notary_key}}" ]; then
        test -n "{{notary_key_id}}" && test -n "{{notary_issuer}}" || {
            echo "KEEPY_UPPY_NOTARY_KEY needs KEEPY_UPPY_NOTARY_KEY_ID and KEEPY_UPPY_NOTARY_ISSUER too"; exit 1; }
        auth=(--key "{{notary_key}}" --key-id "{{notary_key_id}}" --issuer "{{notary_issuer}}")
    elif [ -n "{{notary_profile}}" ]; then
        auth=(--keychain-profile "{{notary_profile}}")
    else
        echo "Set KEEPY_UPPY_NOTARY_KEY (+ _KEY_ID and _ISSUER), or KEEPY_UPPY_NOTARY_PROFILE. See README."
        exit 1
    fi
    app="{{export_path}}/{{app_name}}.app"

    # **The app is notarized and stapled FIRST, and that order is the whole
    # point.** Stapling only the disk image attaches the ticket to the image;
    # installing copies the app *out* of it and leaves the ticket behind, so
    # every launch of the installed app needs Gatekeeper to reach Apple. When
    # that check cannot complete — offline, a flaky network, an Apple hiccup —
    # macOS says "Apple could not verify Keepy Uppy is free of malware" and
    # offers to move it to the Bin. Every release up to 0.1.6 shipped that way.
    #
    # A stapled app answers Gatekeeper from its own bundle, forever, offline.
    ditto -c -k --keepParent "$app" "{{derived_data}}/notarize-app.zip"
    xcrun notarytool submit "{{derived_data}}/notarize-app.zip" "${auth[@]}" --wait
    xcrun stapler staple "$app"

    # The image is built AFTER the app is stapled, so what ships inside it
    # carries the ticket — and is then notarized in its own right, because a
    # rebuilt image is a new file that the app's ticket does not cover.
    rm -f "{{dmg_path}}"
    hdiutil create -volname "{{app_name}}" -srcfolder "$app" -ov -format UDZO "{{dmg_path}}"
    xcrun notarytool submit "{{dmg_path}}" "${auth[@]}" --wait
    xcrun stapler staple "{{dmg_path}}"

    # Proves the app *inside the shipped image* carries its own ticket, which
    # is the property that actually broke. Nothing checked it before, so six
    # releases shipped the defect in silence — `stapler staple` on the image
    # succeeded, `spctl` on the image passed, and the app users copied out of
    # it was unverifiable offline. Mount what will be published and ask.
    mount="$(mktemp -d)"
    trap 'hdiutil detach "$mount" -quiet 2>/dev/null || true; rm -rf "$mount"' EXIT
    hdiutil attach "{{dmg_path}}" -mountpoint "$mount" -nobrowse -quiet
    xcrun stapler validate "$mount/{{app_name}}.app"
    spctl -a -vvv -t exec "$mount/{{app_name}}.app"

    # No `@` prefix: that is just(1) syntax for "do not echo this line", and
    # this recipe has a shebang, so its body is a bash script where `@echo` is
    # a command name. It exited 127 *after* a successful notarize and staple —
    # the artifact was fine and the recipe reported failure.
    echo "shipped $(plutil -extract CFBundleShortVersionString raw "{{export_path}}/{{app_name}}.app/Contents/Info.plist") ($(plutil -extract CFBundleVersion raw "{{export_path}}/{{app_name}}.app/Contents/Info.plist"))"

# Generate a Sparkle EdDSA-signed appcast.xml for a notarized DMG, ready to
# upload alongside Keepy.Uppy.dmg on GitHub Releases: `just appcast v0.1.9`.
#
# Uses the `keepy-uppy` EdDSA key stored in your macOS Keychain (or pass
# `KEEPY_UPPY_SPARKLE_KEY_FILE=/path/to/key` for CI / headless signing).
#
# The feed is signed as well as the DMG, because the app sets SURequireSignedFeed
# and refuses one that isn't. Nothing may touch appcast.xml after that: any edit
# breaks the signature. Both signatures are then checked, so a bad one fails here
# rather than on every installed copy.
#
# The release notes are a link inside the signed feed rather than a
# `releaseNotesLink`. Sparkle would download that page and insist on a signature
# for it too, and a GitHub page cannot have one.
appcast tag:
    #!/usr/bin/env bash
    set -euo pipefail
    dmg="{{dmg_path}}"
    app="{{export_path}}/{{app_name}}.app"
    test -f "$dmg" || { echo "missing $dmg — run 'just notarize' first"; exit 1; }
    test -d "$app" || { echo "missing $app — run 'just notarize' first"; exit 1; }
    sign_update="{{derived_data}}/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
    test -x "$sign_update" || { echo "missing $sign_update — run 'just generate' and resolve packages"; exit 1; }

    short_version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
    build_number="$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")"
    min_os="$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")"
    pub_date="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
    url="https://github.com/paulmeller/keepy-uppy/releases/download/{{tag}}/Keepy.Uppy.dmg"
    notes_url="https://github.com/paulmeller/keepy-uppy/releases/tag/{{tag}}"

    if [ -n "${KEEPY_UPPY_SPARKLE_KEY_FILE:-}" ]; then
        key=(--ed-key-file "$KEEPY_UPPY_SPARKLE_KEY_FILE")
    else
        key=(--account keepy-uppy)
    fi
    dmg_signature="$("$sign_update" "${key[@]}" -p "$dmg")"
    dmg_length="$(stat -f %z "$dmg")"

    out="{{derived_data}}/appcast.xml"
    cat > "$out" <<EOF
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
      <channel>
        <title>Keepy Uppy Updates</title>
        <link>https://github.com/paulmeller/keepy-uppy</link>
        <description>Signed release updates for Keepy Uppy.</description>
        <language>en</language>
        <item>
          <title>Keepy Uppy ${short_version}</title>
          <pubDate>${pub_date}</pubDate>
          <sparkle:version>${build_number}</sparkle:version>
          <sparkle:shortVersionString>${short_version}</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>${min_os}</sparkle:minimumSystemVersion>
          <description><![CDATA[<p><a href="${notes_url}">What's new in Keepy Uppy ${short_version}</a></p>]]></description>
          <sparkle:fullReleaseNotesLink>${notes_url}</sparkle:fullReleaseNotesLink>
          <enclosure url="${url}" sparkle:edSignature="${dmg_signature}" length="${dmg_length}" type="application/octet-stream" />
        </item>
      </channel>
    </rss>
    EOF
    "$sign_update" "${key[@]}" "$out"

    "$sign_update" "${key[@]}" --verify "$dmg" "$dmg_signature"
    "$sign_update" "${key[@]}" --verify "$out"
    echo "wrote and verified $out for ${short_version} (${build_number})"
    echo "upload both $dmg (as Keepy.Uppy.dmg) and $out to release {{tag}}"

# Point the Homebrew cask at a release that is already published:
# `just cask v0.1.1`.
#
# Hashes the *published* asset rather than the one in {{derived_data}}. A
# sha256 taken from the local build is right only for as long as the two
# stay byte-identical, and nothing enforces that they do — hashing what
# users will actually download is the only version of this that cannot
# drift silently. `curl -f` is what turns a wrong tag into a failure here
# rather than a cask nobody can install.
#
# Deliberately NOT chained to `notarize`. That recipe staples a DMG; it
# does not publish one. The URL written here doesn't exist until the
# release has been created, and a cask pointing at a 404 is worse than a
# cask one version behind.
cask tag:
    #!/usr/bin/env bash
    set -euo pipefail
    cask="{{cask_tap}}/Casks/keepy-uppy.rb"
    test -f "$cask" || { echo "no cask at $cask — set KEEPY_UPPY_CASK_TAP"; exit 1; }
    url="https://github.com/paulmeller/keepy-uppy/releases/download/{{tag}}/Keepy.Uppy.dmg"
    tmp="$(mktemp -t keepy-uppy-cask)"
    trap 'rm -f "$tmp"' EXIT
    echo "hashing $url"
    curl -fsSL -o "$tmp" "$url"
    sha="$(shasum -a 256 "$tmp" | cut -d' ' -f1)"
    version="$(echo '{{tag}}' | sed 's/^v//')"
    sed -i '' -e "s|^  version \".*\"$|  version \"$version\"|" \
              -e "s|^  sha256 \".*\"$|  sha256 \"$sha\"|" "$cask"
    echo "cask -> $version"
    echo "        $sha"
    echo "commit and push {{cask_tap}} to publish it"
