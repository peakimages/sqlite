#!/usr/bin/env bash
set -euo pipefail

OPTION="$*"
LINE="${1#--pull-request}"
LINE="${LINE:-latest}"
VERSION_PATTERN='[0-9]+\.[0-9]+\.[0-9]+'
VERSION_FILE=release.json
CHANGE_DIRECTORY=.changes
WORK_DIR="$(mktemp -d)"

BOLD=$'\033[1m' BLUE=$'\033[34m' GREEN=$'\033[32m' RED=$'\033[31m' RESET=$'\033[0m'

info() { printf '  %sℹ%s %s\n' "$BLUE" "$RESET" "$*"; }
ok() { printf '  %s✔%s %s\n' "$GREEN" "$RESET" "$*"; }
die() {
	printf '  %s✖%s %s\n' "$RED" "$RESET" "$*" >&2
	exit 1
}

cd "$(dirname "$0")/.."
trap 'rm -rf "$WORK_DIR"' EXIT

main() {
	[[ "$OPTION" =~ ^((latest|v[0-9]+(\.[0-9]+)?)( --pull-request)?|--pull-request)?$ ]] \
		|| die "'$OPTION' is not an option, expected a line such as v3.53 or latest, --pull-request or none"
	read_newest_release
	compare_with_pinned
	download_amalgamation
	verify_release_notes
	verify_release_check_in
	write_upstream_json
	verify_amalgamation
	update_dockerfile
	check_dependencies
	check_unreleased
	link_release_notes
	write_notes
	update_version
	update_changelog
	open_pull_request
}

read_newest_release() {
	local lines year number
	fetch "$WORK_DIR/chronology.html" https://sqlite.org/chronology.html
	lines="$(sed -nE "s|.*>([0-9]{4})-[0-9]{2}-[0-9]{2}</a></td>\$|year \1|p; s|.*data-sortkey='([0-9]+)'><a href=\"releaselog/[0-9_]+\.html\">($VERSION_PATTERN)</a>.*|version \1 \2|p" "$WORK_DIR/chronology.html" \
		| awk -v line="${LINE#v}." '$1 == "year" { year = $2 } $1 == "version" && (line == "latest." || index($3 ".", line) == 1) { print year, $2, $3 }' \
		| sort -k3,3V)"
	[ -n "$lines" ] || die "sqlite.org/chronology.html lists no SQLite $LINE release"
	read -r year number new_version <<< "$(tail -n 1 <<< "$lines")"
	releases="$(cut -d ' ' -f 3 <<< "$lines")"
	url="https://sqlite.org/$year/sqlite-amalgamation-$number.zip"
}

compare_with_pinned() {
	current_version="$(jq -r --arg line "$LINE" '.sqlite[$line].version // empty' src/upstream.json)"
	bump="none" update=""
	if [ "$new_version" = "$current_version" ]; then
		ok "SQLite $BOLD$current_version$RESET is pinned as $LINE and the newest release of it on sqlite.org"
		return
	fi
	info "sqlite.org lists SQLite $BOLD$new_version$RESET, ${current_version:-no version} is pinned as $LINE"
	update="SQLite $new_version"
}

download_amalgamation() {
	[ "$new_version" != "$current_version" ] || return 0
	fetch "$WORK_DIR/sqlite.zip" "$url"
	size="$(wc -c < "$WORK_DIR/sqlite.zip" | tr -d ' ')"
	sha3="$(openssl dgst -sha3-256 -r "$WORK_DIR/sqlite.zip" | cut -d ' ' -f 1)"
	source_id="$(unzip -p "$WORK_DIR/sqlite.zip" '*/sqlite3.h' | sed -nE 's/^#define SQLITE_SOURCE_ID +"([^"]+)".*/\1/p')"
	[ -n "$source_id" ] || die "sqlite3.h in the download does not define SQLITE_SOURCE_ID"
	ok "downloaded ${url##*/}, $size bytes"
}

verify_release_notes() {
	local sqlite3_c
	[ "$new_version" != "$current_version" ] || return 0
	fetch "$WORK_DIR/release.html" "https://sqlite.org/releaselog/${new_version//./_}.html"
	sqlite3_c="$(unzip -p "$WORK_DIR/sqlite.zip" '*/sqlite3.c' | openssl dgst -sha3-256 -r | cut -d ' ' -f 1)"
	grep -qxF "<li>SQLITE_SOURCE_ID: $source_id" "$WORK_DIR/release.html" || die "the release notes of SQLite $new_version list another source id than $source_id"
	grep -qxF "<li>SHA3-256 for sqlite3.c: $sqlite3_c" "$WORK_DIR/release.html" || die "the release notes of SQLite $new_version list another SHA3-256 for sqlite3.c than $sqlite3_c"
	ok "the release notes of SQLite $new_version list the source id and the SHA3-256 of sqlite3.c in the download"
}

verify_release_check_in() {
	local check_in tag
	[ "$new_version" != "$current_version" ] || return 0
	check_in="${source_id##* }"
	fetch "$WORK_DIR/manifest" "https://sqlite.org/src/raw/$check_in"
	for tag in release "version-$new_version"; do
		grep -qxF "T +sym-$tag *" "$WORK_DIR/manifest" || die "check-in ${check_in:0:10} on sqlite.org/src is not tagged $tag"
	done
	ok "check-in ${check_in:0:10} is tagged release and ${BOLD}version-$new_version$RESET on sqlite.org/src"
}

write_upstream_json() {
	[ "$new_version" != "$current_version" ] || return 0
	jq --tab --arg line "$LINE" --arg version "$new_version" --arg url "$url" --argjson size "$size" --arg sha3_256 "$sha3" --arg source_id "$source_id" \
		'.sqlite[$line] = {$version, $url, $size, $sha3_256, $source_id}' src/upstream.json > "$WORK_DIR/upstream.json"
	cp "$WORK_DIR/upstream.json" src/upstream.json
	ok "src/upstream.json pins $BOLD$new_version$RESET as $LINE with url, size, SHA3-256 and source id $source_id"
}

verify_amalgamation() {
	[ "$new_version" != "$current_version" ] || return 0
	cp src/verify.sh "$WORK_DIR"
	jq --arg line "$LINE" '.sqlite[$line]' src/upstream.json > "$WORK_DIR/sqlite.json"
	SQLITE_VERSION="$new_version" sh "$WORK_DIR/verify.sh" > /dev/null
	ok "src/verify.sh accepts the download against the new pin"
}

update_dockerfile() {
	[ "$new_version" != "$current_version" ] || return 0
	[ "$LINE" = latest ] || return 0
	sed -E "s|^ARG SQLITE_VERSION=.*|ARG SQLITE_VERSION=$new_version|" src/Dockerfile > "$WORK_DIR/Dockerfile"
	cp "$WORK_DIR/Dockerfile" src/Dockerfile
	ok "src/Dockerfile sets SQLITE_VERSION $BOLD$new_version$RESET"
}

check_dependencies() {
	UPDATES_FILE="$WORK_DIR/updates.tsv" scripts/check-dependencies.sh
	[ -s "$WORK_DIR/updates.tsv" ] || [ "$new_version" != "$current_version" ] || exit 0
	[ -s "$WORK_DIR/updates.tsv" ] || return 0
	dependencies="$(awk -F '\t' '!seen[$2]++ { names[++count] = $2 }
		END { if (count > 3) print count " dependencies"; else for (i = 1; i <= count; i++) printf "%s%s", names[i], (i == count ? "\n" : (i == count - 1 ? " and " : ", ")) }' "$WORK_DIR/updates.tsv")"
	bump="patch"
	! grep -q '^minor' "$WORK_DIR/updates.tsv" || bump="minor"
	update="${update:+$update with }$dependencies"
}

check_unreleased() {
	local current count
	current="$(git branch --show-current)"
	image_version="$(jq -r .stable.image "$VERSION_FILE")"
	new_image_version=
	if [[ "$current" =~ ^(next|release/v[0-9]+\.[0-9]+)$ ]]; then
		info "$current publishes prereleases only, the next one ships $update"
	elif [ "$image_version" = 0.0.0 ]; then
		info "$VERSION_FILE sets 0.0.0, the first release ships $update"
	else
		count="$(git ls-files "$CHANGE_DIRECTORY" | grep -c '\.md$' || true)"
		[ "$count" = 0 ] || die "$count change file(s) in $CHANGE_DIRECTORY/ would ship with $update, release them first with scripts/release.sh"
		new_image_version="$(next_version "$image_version" "$bump")"
	fi
}

link_release_notes() {
	local skipped release
	[ "$new_version" != "$current_version" ] || return 0
	skipped="$(printf '%s\n' "$releases" "$current_version" "$new_version" | sort -Vu | awk -v from="$current_version" -v to="$new_version" '$0 == to { done = 1 } on && !done; $0 == from { on = NF }')"
	if [ -z "$skipped" ]; then
		notes="its [release notes]($(notes_url "$new_version"))"
		return
	fi
	notes="the release notes of "
	for release in $skipped; do
		notes+="[v$release]($(notes_url "$release")), "
	done
	notes="${notes%, } and [v$new_version]($(notes_url "$new_version"))"
}

write_notes() {
	{
		printf '### Changed\n\n'
		[ "$new_version" = "$current_version" ] || printf -- '- SQLite %sto v%s, see %s\n' "${current_version:+from v$current_version }" "$new_version" "$notes"
		cut -f 3 "$WORK_DIR/updates.tsv" | sed 's/^/- /'
	} > "$WORK_DIR/notes.md"
}

update_version() {
	[ -n "$new_image_version" ] || return 0
	[ "$new_image_version" != "$image_version" ] || return 0
	jq --tab --arg version "$new_image_version" '.stable.image = $version' "$VERSION_FILE" > "$WORK_DIR/release.json"
	cp "$WORK_DIR/release.json" "$VERSION_FILE"
	ok "$VERSION_FILE sets the stable version $image_version → $BOLD$new_image_version$RESET"
}

update_changelog() {
	local tag
	[ -n "$new_image_version" ] || return 0
	tag="v$new_version-v$new_image_version"
	awk -v heading="## [$tag] - $(date +%Y-%m-%d)" -v notes="$WORK_DIR/notes.md" '
		/^## \[v/ && !added {
			print heading "\n"
			while ((getline line < notes) > 0) print line
			print ""
			added = 1
		}
		1
	' CHANGELOG.md > "$WORK_DIR/CHANGELOG.md"
	cp "$WORK_DIR/CHANGELOG.md" CHANGELOG.md
	ok "CHANGELOG.md lists $update under $BOLD## [$tag]$RESET"
}

open_pull_request() {
	local title branch base
	if [ "$new_version" != "$current_version" ]; then
		title="feat(release): bump SQLite version to v$new_version" branch="feat/sqlite-v$new_version"
	else
		title="build(image): bump $dependencies" branch="build/update-image-dependencies"
	fi
	{
		cat "$WORK_DIR/notes.md"
		[ -z "$new_image_version" ] || printf '\nThe merge publishes v%s-v%s.\n' "$new_version" "$new_image_version"
		printf '\n> [!IMPORTANT]\n> Squash merge this PR to keep the commit history clean.\n'
	} > "$WORK_DIR/body.md"
	base="$(git branch --show-current)"
	[ "$base" = main ] || branch="$branch-${base//\//-}"
	if [[ "$OPTION" != *--pull-request ]]; then
		info "--pull-request opens $title from $branch, or updates its pull request"
		return
	fi
	gh auth setup-git
	git switch --quiet --create "$branch"
	git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" commit --all --quiet --message "$title"
	push_pull_request
}

# Every update has one branch, the bot force pushes it onto the newest state of its base and of the dependencies until its
# pull request is merged. A pull request with a commit of someone else is left as it is, a closed one stays closed until
# the update changes
push_pull_request() {
	local tip pr=""
	if git fetch --quiet --no-tags --depth=1 origin "+refs/heads/$branch:refs/remotes/origin/$branch" 2> /dev/null; then
		tip="$(git rev-parse "origin/$branch")"
		pr="$(gh pr list --head "$branch" --base "$base" --state open --json url --jq '.[0].url // empty')"
		if same_update "$tip"; then
			ok "$branch has $title on the newest $base already${pr:+, $pr is open}"
			return
		fi
		if [ -n "$pr" ] && [ "$(gh pr view "$pr" --json commits --jq '.commits | length')" != 1 ]; then
			info "$pr has a commit of someone else, it is left as it is"
			return
		fi
		git push --quiet --force-with-lease="refs/heads/$branch:$tip" origin "$branch"
	else
		git push --quiet --set-upstream origin "$branch"
	fi
	if [ -n "$pr" ]; then
		gh pr edit "$pr" --title "$title" --body-file "$WORK_DIR/body.md" > /dev/null
		ok "$BOLD$pr$RESET has $title on the newest $base now"
	else
		pr="$(gh pr create --base "$base" --head "$branch" --title "$title" --label bot/upstream --body-file "$WORK_DIR/body.md")"
		ok "$BOLD$pr$RESET opens $title"
	fi
	close_superseded "$pr"
}

# The update includes the changes of every other open pull request of the bot, a closed pull request can restore its branch
close_superseded() {
	local open_pr
	for open_pr in $(gh pr list --label bot/upstream --base "$base" --json url --jq '.[].url'); do
		[ "$open_pr" = "$1" ] || gh pr close "$open_pr" --delete-branch --comment "Superseded by $1"
	done
}

# The date of the CHANGELOG.md heading changes every day, the update does not
same_update() {
	git diff --quiet "$1" HEAD -- . ':(exclude)CHANGELOG.md' \
		&& [ "$(git show "$1:CHANGELOG.md" | undated)" = "$(undated < CHANGELOG.md)" ]
}

undated() { sed -E 's/^(## \[v[^]]+\]) - [0-9]{4}-[0-9]{2}-[0-9]{2}$/\1/'; }

next_version() {
	local major minor patch
	IFS=. read -r major minor patch <<< "$1"
	case "$2" in
		none) echo "$1" ;;
		patch) echo "$major.$minor.$((patch + 1))" ;;
		minor) echo "$major.$((minor + 1)).0" ;;
	esac
}

notes_url() { echo "https://sqlite.org/releaselog/${1//./_}.html"; }

fetch() {
	curl --proto '=https' --proto-redir '=https' --tlsv1.2 -sSf --retry 3 -o "$1" "$2"
}

main
