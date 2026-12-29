# shellcheck shell=bash
# A stand-in for git that never reaches the network. A repository under https://github.com/OWNER/REPO is
# answered from a bare repository built from the fixture tree .sf-payloads/repos/OWNER/REPO, with fixed
# dates so every run gets the same commits; tags listed in .sf-payloads/repos/OWNER/REPO.tags are added.
# Remote URLs stay as the script wrote them, through url.<base>.insteadOf. Every other git command runs
# for real.
__sf_git_remote() {
  local ws="${HOME%/.sf-home}" path="${1%.git}"
  local src="$ws/.sf-payloads/repos/$path" root="$ws/.sf-remotes" tag
  [[ -d "$root/$path.git" ]] && return 0
  [[ -d "$src" ]] || return 0
  command mkdir -p "$root/.work" "$root/${path%/*}"
  command cp -R "$src" "$root/.work/${path##*/}"
  (
    cd "$root/.work/${path##*/}" || exit 1
    export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
    export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
    export GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'
    command git init -q . && command git checkout -q -b master &&
      command git add -A && command git commit -q -m fixture || exit 1
    if [[ -f "$src.tags" ]]; then
      while read -r tag; do
        [[ -n "$tag" ]] && command git tag "$tag"
      done < "$src.tags"
    fi
    command git clone -q --bare . "$root/$path.git"
  ) >/dev/null 2>&1
  command rm -rf "$root/.work"
}

git() {
  local a ws="${HOME%/.sf-home}"
  for a in "$@"; do
    case "$a" in
      https://github.com/*) __sf_git_remote "${a#https://github.com/}" ;;
    esac
  done
  # A fetch from a remote the script added earlier names the remote, not the URL.
  if [[ -d "$ws/.sf-payloads/repos" ]]; then
    local owner repo
    for owner in "$ws/.sf-payloads/repos"/*/; do
      for repo in "$owner"*/; do
        [[ -d "$repo" ]] || continue
        repo="${repo%/}"
        __sf_git_remote "${repo#"$ws/.sf-payloads/repos/"}"
      done
    done
  fi
  GIT_CONFIG_COUNT=2 \
    GIT_CONFIG_KEY_0="url.file://$ws/.sf-remotes/.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/" \
    GIT_CONFIG_KEY_1="protocol.file.allow" GIT_CONFIG_VALUE_1="always" \
    command git "$@"
}
