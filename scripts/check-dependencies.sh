#!/usr/bin/env bash
set -euo pipefail

OPTION="$*"
DOCKERFILE=src/Dockerfile
PATCH_FILE=src/patches/dependencies.patch
UPDATES_FILE="${UPDATES_FILE:-/dev/null}"
WORK_DIR="$(mktemp -d)"

BOLD=$'\033[1m' GREEN=$'\033[32m' YELLOW=$'\033[33m' RED=$'\033[31m' RESET=$'\033[0m'

ok() { printf '  %s✔%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '  %s⚠%s %s\n' "$YELLOW" "$RESET" "$*"; }
die() {
	printf '  %s✖%s %s\n' "$RED" "$RESET" "$*" >&2
	exit 1
}

cd "$(dirname "$0")/.."
trap 'rm -rf "$WORK_DIR"' EXIT

main() {
	[ -z "$OPTION" ] || die "'$OPTION' is not an option, expected none"
	: > "$WORK_DIR/updates.tsv"
	base_label="" moved=""
	update_images
	update_distro
	update_packages
	update_releases
	update_patch
	write_updates
}

update_images() {
	local name value link notes image tag digest repository track follows shape filter new_tag new_digest new_value new_link label what see
	while read -r name value link notes; do
		[[ "$value" =~ ^(([a-z0-9][a-z0-9._/-]*):)?([A-Za-z0-9_][A-Za-z0-9_.-]*)@(sha256:[0-9a-f]{64})$ ]] \
			|| die "$name is '$value', expected a tag and a digest such as alpine:3.24.4@sha256:…"
		image="${BASH_REMATCH[2]}" tag="${BASH_REMATCH[3]}" digest="${BASH_REMATCH[4]}"
		[[ "$link" =~ ^https://hub\.docker\.com/(_|r/([a-z0-9_.-]+))/([a-z0-9_.-]+)/tags\?name=([A-Za-z0-9_.-]+)$ ]] \
			|| die "the link above $name is $link, expected https://hub.docker.com/_/<image>/tags?name=<tag>"
		repository="${BASH_REMATCH[2]:-library}/${BASH_REMATCH[3]}" track="${BASH_REMATCH[4]}" follows=""
		shape="^$(sed -E 's/[0-9]+/[0-9]+/g; s/\./[.]/g' <<< "$tag")\$"
		filter="$(tr -s '0-9.' '\n' <<< "$tag" | awk 'length > length(longest) { longest = $0 } END { print longest }')"
		if [ "$track" != "$tag" ]; then
			[[ ! "$track" =~ $shape ]] || die "the link above $name names $track, expected the pinned tag $tag or a tag it follows such as ${tag%%.*}"
			hub "$repository" "tags/$track" > "$WORK_DIR/track.json"
			follows="$(jq -r '.digest // empty' "$WORK_DIR/track.json")"
		fi
		hub "$repository" "tags?page_size=100&ordering=last_updated&name=$filter" > "$WORK_DIR/tags.json"
		new_tag="$({
			[ -n "$follows" ] || echo "$tag"
			jq -r --arg shape "$shape" --arg digest "$follows" '.results[] | select(.digest != null and (.name | test($shape)) and ($digest == "" or .digest == $digest)) | .name' "$WORK_DIR/tags.json"
		} | sort -V | tail -n 1)"
		[ -n "$new_tag" ] || die "Docker Hub lists no tag like $tag with the digest of $repository:$track, which $name follows"
		hub "$repository" "tags/$new_tag" > "$WORK_DIR/tag.json"
		new_digest="$(jq -r '.digest // empty' "$WORK_DIR/tag.json")"
		[[ "$new_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "Docker Hub lists no digest of $repository:$new_tag, src/Dockerfile pins it as $name"
		[ "$new_tag@$new_digest" != "$tag@$digest" ] || continue
		new_value="${image:+$image:}$new_tag@$new_digest" new_link="$link" label="${repository#library/} image"
		[ "$name" != BASE_IMAGE ] || base_label="$label"
		[ -n "$follows" ] || new_link="${link%%\?*}?name=$new_tag"
		if [ "$name" = syntax ]; then
			replace "# syntax=$value" "# syntax=$new_value"
			replace "# https://github.com/moby/buildkit/releases/tag/dockerfile%2F$tag" "# https://github.com/moby/buildkit/releases/tag/dockerfile%2F$new_tag"
			label="Dockerfile frontend" what="Dockerfile frontend"
			notes="https://github.com/moby/buildkit/releases/tag/dockerfile%2F$new_tag"
		else
			what="\`${repository#library/}\` image of the $(stages "$name")"
			replace "ARG $name=$value" "ARG $name=$new_value"
			replace "# $link" "# $new_link"
		fi
		if [ "$new_tag" = "$tag" ]; then
			record patch "$label" "$tag@${digest:7:12}" "$tag@${new_digest:7:12}" "$what $tag to the digest of its rebuild"
		elif [ "$name" = syntax ]; then
			record "$(release_level "$tag" "$new_tag")" "$label" "$tag" "$new_tag" "$what from $tag to $new_tag, see its [release notes]($notes)"
		elif [ "$notes" = - ]; then
			record "$(release_level "$tag" "$new_tag")" "$label" "$tag" "$new_tag" "$what from $tag to $new_tag"
		else
			release_notes "$notes" "${tag%%[!0-9.]*}" "${new_tag%%[!0-9.]*}"
			record "$(release_level "$tag" "$new_tag")" "$label" "$tag" "$new_tag" "$what from $tag to $new_tag, see $see"
		fi
	done < <(pins image)
}

update_distro() {
	local distro version branch notes
	distro="$(arg DISTRO)"
	[[ "$distro" == alpine-* && "$(arg BASE_IMAGE)" =~ :(([0-9]+\.[0-9]+)\.[0-9]+) ]] || return 0
	version="${BASH_REMATCH[1]}" branch="${BASH_REMATCH[2]}"
	[ "$distro" != "alpine-$branch" ] || return 0
	replace "ARG DISTRO=$distro" "ARG DISTRO=alpine-$branch"
	sed -E "1,/^FROM /s|^(# https://pkgs\.alpinelinux\.org/package/)v[0-9]+\.[0-9]+/|\1v$branch/|" "$DOCKERFILE" > "$WORK_DIR/Dockerfile"
	cp "$WORK_DIR/Dockerfile" "$DOCKERFILE"
	notes="$(fetch https://alpinelinux.org/releases.json | jq -r --arg version "$version" '[.release_branches[].releases[]? | select(.version == $version) | .notes // empty] | first // ""
		| "https://alpinelinux.org/" + if . == "" then "releases/" else (rtrimstr(".md") | ascii_downcase) + "/" end')" || die "could not read the release notes of Alpine $version"
	awk -F '\t' -v label="$base_label" '$2 != label' "$WORK_DIR/updates.tsv" > "$WORK_DIR/updates.tmp"
	mv "$WORK_DIR/updates.tmp" "$WORK_DIR/updates.tsv"
	moved="$branch"
	record minor "Alpine $branch" "${distro#alpine-}" "$branch" "Alpine from the ${distro#alpine-} line to the $branch line with its packages, see its [release notes]($notes)"
}

update_packages() {
	local name value link new
	while read -r name value link _; do
		package_version
		[ "$new" != "$value" ] || continue
		replace "ARG $name=$value" "ARG $name=$new"
		if [ -n "$moved" ]; then
			ok "src/Dockerfile pins ${link##*/} $value → $BOLD$new$RESET of Alpine $moved"
			continue
		fi
		record patch "${link##*/}" "$value" "$new" "${link##*/} from $value to $new, see its [package]($link)"
	done < <(pins package)
}

update_releases() {
	local name value link repository tag latest new checksum old_sum asset new_sum label
	while read -r name value link _; do
		command -v gh > /dev/null || die "gh is not installed, src/Dockerfile pins $name from a GitHub release"
		[[ "$link" =~ ^https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/releases/tag/([A-Za-z0-9_.+-]+)$ ]] \
			|| die "the link above $name is $link, expected https://github.com/<owner>/<repository>/releases/tag/<tag>"
		repository="${BASH_REMATCH[1]}" tag="${BASH_REMATCH[2]}"
		[[ "$value" =~ ^[0-9][A-Za-z0-9_.+-]*$ && "$tag" == *"$value" ]] || die "$name is '$value', expected the version at the end of the tag $tag its link names"
		latest="$(gh api "repos/$repository/releases/latest" --jq .tag_name)" || die "GitHub lists no latest release of $repository"
		new="${latest#"${tag%"$value"}"}"
		[[ "$latest" == "${tag%"$value"}"* && "$new" =~ ^[0-9][A-Za-z0-9_.+-]*$ ]] || die "the latest release of $repository is '$latest', expected ${tag%"$value"} and a version"
		[ "$new" != "$value" ] && [ "$(printf '%s\n' "$value" "$new" | sort -V | tail -n 1)" = "$new" ] || continue
		gh api "repos/$repository/releases/tags/$tag" > "$WORK_DIR/pinned.json" || die "GitHub lists no release $tag of $repository"
		gh api "repos/$repository/releases/tags/$latest" > "$WORK_DIR/latest.json" || die "GitHub lists no release $latest of $repository"
		label="" && : > "$WORK_DIR/checksums.txt"
		while read -r checksum old_sum; do
			asset="$(jq -r --arg digest "sha256:$old_sum" 'first(.assets[] | select(.digest == $digest) | .name) // empty' "$WORK_DIR/pinned.json")"
			if [ -z "$asset" ]; then
				warn "$repository $latest is out, $name stays $value, as no asset of $tag has the SHA-256 of $checksum"
				continue 2
			fi
			new_sum="$(jq -r --arg name "${asset//"$value"/$new}" 'first(.assets[] | select(.name == $name) | .digest) // empty' "$WORK_DIR/latest.json")"
			[[ "$new_sum" =~ ^sha256:[0-9a-f]{64}$ ]] || die "$repository $latest has no asset ${asset//"$value"/$new} with a SHA-256, expected one for $checksum"
			echo "$checksum $old_sum ${new_sum#sha256:}" >> "$WORK_DIR/checksums.txt"
			[ -n "$label" ] || label="${asset%%"$value"*}"
		done < <(awk -v prefix="ARG ${name%_VERSION}_" '/^FROM / { exit } index($0, prefix) == 1 && /_SHA256=[0-9a-f]+$/ { sub(/^ARG /, ""); sub(/=/, " "); print }' "$DOCKERFILE")
		while read -r checksum old_sum new_sum; do
			replace "ARG $checksum=$old_sum" "ARG $checksum=$new_sum"
		done < "$WORK_DIR/checksums.txt"
		replace "ARG $name=$value" "ARG $name=$new"
		replace "# $link" "# ${link%/*}/$latest"
		label="${label%v}"
		label="${label%[-_]}"
		label="${label:-${repository#*/}}"
		record "$(release_level "$value" "$new")" "$label" "$value" "$new" "$label from $value to $new, see its [release notes](${link%/*}/$latest)"
	done < <(pins release)
}

update_patch() {
	local release dropped
	[ -f "$PATCH_FILE" ] || return 0
	if scripts/patch-dependencies.sh --check > /dev/null 2>&1; then
		ok "$PATCH_FILE applies to the pinned release and raises only what it needs"
		return
	fi
	release="$(jq -r 'to_entries[0] | "\(.key) v\(.value.latest.version)"' src/upstream.json)"
	raised_dependencies > "$WORK_DIR/raised.txt"
	scripts/patch-dependencies.sh
	dropped="$(raised_dependencies | { grep -vxF -f - "$WORK_DIR/raised.txt" || true; } | paste -sd , - | sed 's/,/, /g; s/\(.*\), /\1 and /')"
	if [ -n "$dropped" ]; then
		printf 'patch\tdependency patch\tDependency patch without %s, as %s requires the fixed versions itself\n' "$dropped" "$release" >> "$WORK_DIR/updates.tsv"
		ok "$PATCH_FILE no longer raises $dropped, $BOLD$release$RESET requires the fixed versions itself, a patch release"
	else
		printf 'patch\tdependency patch\tDependency patch for %s\n' "$release" >> "$WORK_DIR/updates.tsv"
		ok "$PATCH_FILE raises the same dependencies for $BOLD$release$RESET, a patch release"
	fi
}

write_updates() {
	cat "$WORK_DIR/updates.tsv" > "$UPDATES_FILE"
	[ -s "$WORK_DIR/updates.tsv" ] || ok "src/Dockerfile pins the newest version of every image, package and release it follows"
}

pins() {
	awk -v kind="$1" '
		NR == 1 && kind == "image" && /^# syntax=docker\/dockerfile:[^@]+@sha256:/ {
			tag = substr($0, index($0, ":") + 1)
			print "syntax", substr($0, 10), "https://hub.docker.com/r/docker/dockerfile/tags?name=" substr(tag, 1, index(tag, "@") - 1), "-"
		}
		/^FROM / { exit }
		/^# Set by / { skip = 1 }
		/^$/ { skip = 0 }
		/^# https:\/\/[^ ]+$/ { if (link == "") link = substr($0, 3); else notes = substr($0, 3); next }
		/^ARG [A-Za-z0-9_]+=/ && link != "" && !skip {
			type = ""
			if (link ~ /^https:\/\/hub\.docker\.com\//) type = "image"
			if (link ~ /^https:\/\/(pkgs\.alpinelinux\.org\/package|packages\.debian\.org)\//) type = "package"
			if (link ~ /^https:\/\/github\.com\/[^\/]+\/[^\/]+\/releases\/tag\//) type = "release"
			if (type == kind) print substr($0, 5, index($0, "=") - 5), substr($0, index($0, "=") + 1), link, (notes == "" ? "-" : notes)
		}
		{ link = ""; notes = "" }
	' "$DOCKERFILE"
}

package_version() {
	local index
	if [[ "$link" =~ ^https://pkgs\.alpinelinux\.org/package/(v[0-9]+\.[0-9]+|edge)/([a-z]+)/([a-z0-9_]+)/([A-Za-z0-9_.+-]+)$ ]]; then
		index="$WORK_DIR/${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}.txt"
		[ -f "$index" ] || fetch "https://dl-cdn.alpinelinux.org/alpine/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}/${BASH_REMATCH[3]}/APKINDEX.tar.gz" > "$WORK_DIR/APKINDEX.tar.gz" \
			|| die "could not download the index of Alpine ${BASH_REMATCH[1]}/${BASH_REMATCH[2]} for ${BASH_REMATCH[3]}"
		[ -f "$index" ] || tar -xzOf "$WORK_DIR/APKINDEX.tar.gz" APKINDEX > "$index"
		new="$(awk -v package="P:${BASH_REMATCH[4]}" '/^P:/ { found = $0 == package } found && /^V:/ { print substr($0, 3); exit }' "$index")"
	elif [[ "$link" =~ ^https://packages\.debian\.org/([a-z]+)/([a-z0-9.+-]+)$ ]]; then
		fetch "https://qa.debian.org/madison.php?package=${BASH_REMATCH[2]}&s=${BASH_REMATCH[1]},${BASH_REMATCH[1]}-updates,${BASH_REMATCH[1]}-security&text=on" > "$WORK_DIR/madison.txt" \
			|| die "could not read the versions of ${BASH_REMATCH[2]} in Debian ${BASH_REMATCH[1]}"
		new="$(awk -F ' *[|] *' '$4 != "source" { print $2 }' "$WORK_DIR/madison.txt" | sort -V | tail -n 1)"
	else
		die "the link above $name is $link, expected https://pkgs.alpinelinux.org/package/<branch>/<repository>/<arch>/<package> or https://packages.debian.org/<suite>/<package>"
	fi
	[[ "$new" =~ ^[A-Za-z0-9._+~:-]+$ ]] || die "$link lists no version of ${link##*/}, src/Dockerfile pins it as $name"
}

raised_dependencies() {
	[ ! -f "$PATCH_FILE" ] || awk '/^diff --git/ { exit } NF == 2 { sub(/@[^@]*$/, "", $2); print "`" $2 "`" }' "$PATCH_FILE"
}

release_notes() {
	local prefix version links=""
	[[ "$1" =~ ^https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/releases/tag/[A-Za-z0-9_.+-]+$ && "$1" == *"$2" ]] \
		|| die "the release notes above $name are $1, expected the GitHub release of version $2"
	prefix="${1%"$2"}"
	gh api "repos/${BASH_REMATCH[1]}/releases?per_page=100" --jq '.[] | select((.draft or .prerelease) | not) | .tag_name' > "$WORK_DIR/releases.txt" \
		|| die "GitHub lists no releases of ${BASH_REMATCH[1]}, the release notes above $name"
	replace "# $1" "# $prefix$3"
	while read -r version; do
		links+="${links:+, }[${prefix##*/}$version]($prefix$version)"
	done < <({
		sed -n "s|^${prefix##*/}||p" "$WORK_DIR/releases.txt"
		echo "$3"
	} | sort -Vu | awk -v from="$2" -v to="$3" '$0 == to { print; exit } on; $0 == from { on = 1 }')
	see="its [release notes]($prefix$3)"
	[[ "$links" != *", "* ]] || see="the release notes of ${links%, *} and ${links##*, }"
}

stages() {
	awk -v arg="\${$1}" '/^FROM / && index($0, arg) { print "`" $NF "`" }' "$DOCKERFILE" \
		| awk '{ names[++count] = $0 } END { for (i = 1; i <= count; i++) printf "%s%s", names[i], (i == count ? (count > 1 ? " stages" : " stage") : (i == count - 1 ? " and " : ", ")) }'
}

release_level() {
	if [ "${1%%[!0-9]*}" = "${2%%[!0-9]*}" ]; then echo patch; else echo minor; fi
}

record() {
	printf '%s\t%s\t%s\n' "$1" "$2" "$5" >> "$WORK_DIR/updates.tsv"
	ok "src/Dockerfile pins $2 $3 → $BOLD$4$RESET, a $1 release"
}

replace() {
	OLD="$1" NEW="$2" awk '/^FROM / { from = 1 } !from && $0 == ENVIRON["OLD"] { $0 = ENVIRON["NEW"]; found = 1 } { print } END { exit !found }' "$DOCKERFILE" > "$WORK_DIR/Dockerfile" \
		|| die "src/Dockerfile has no line '$1' above its first FROM"
	cp "$WORK_DIR/Dockerfile" "$DOCKERFILE"
}

arg() { sed -n "s/^ARG $1=//p" "$DOCKERFILE" | head -n 1; }

hub() { fetch "https://hub.docker.com/v2/namespaces/${1%/*}/repositories/${1#*/}/$2" || die "could not read $2 of $1 on Docker Hub"; }

fetch() { curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 "$1"; }

main
