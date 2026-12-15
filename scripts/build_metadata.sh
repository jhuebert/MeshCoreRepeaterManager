#!/usr/bin/env bash
# Shared build-metadata injection for scripts/build.sh and scripts/run.sh.
#
# Sourced by the wrapper scripts. Sets `metadata_args` for Flutter's
# --dart-define flags. Environment overrides keep CI and reproducible builds
# deterministic:
#   MESHCORE_REPEATER_MANAGER_VERSION, MESHCORE_REPEATER_MANAGER_GIT_COMMIT,
#   MESHCORE_REPEATER_MANAGER_GIT_DIRTY, MESHCORE_REPEATER_MANAGER_BUILD_TIME
# SOURCE_DATE_EPOCH is honoured for the build timestamp when set.
set -euo pipefail

_repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

commit="${MESHCORE_REPEATER_MANAGER_GIT_COMMIT:-}"
if [[ -z "$commit" ]] &&
  git -C "$_repo_root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  commit="$(git -C "$_repo_root" rev-parse --short=12 HEAD)"
fi

dirty="${MESHCORE_REPEATER_MANAGER_GIT_DIRTY:-}"
if [[ -z "$dirty" ]]; then
  if [[ -n "$(git -C "$_repo_root" status --porcelain 2>/dev/null)" ]]; then
    dirty="1"
  else
    dirty="0"
  fi
fi

build_time="${MESHCORE_REPEATER_MANAGER_BUILD_TIME:-}"
if [[ -z "$build_time" ]]; then
  if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    if date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%dT%H:%M:%SZ >/dev/null 2>&1; then
      build_time="$(date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%dT%H:%M:%SZ)"
    else
      # BSD date (macOS) takes the epoch directly with -r, not GNU's -d.
      build_time="$(date -u -r "${SOURCE_DATE_EPOCH}" +%Y-%m-%dT%H:%M:%SZ)"
    fi
  else
    build_time="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  fi
fi

version="${MESHCORE_REPEATER_MANAGER_VERSION:-}"
if [[ -z "$version" ]]; then
  # The version name from app/pubspec.yaml, without its `+build` suffix.
  version="$(sed -n 's/^version:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' \
    "${_repo_root}/app/pubspec.yaml" | head -n 1)"
fi

metadata_args=(
  "--dart-define=MESHCORE_REPEATER_MANAGER_VERSION=${version}"
  "--dart-define=MESHCORE_REPEATER_MANAGER_GIT_COMMIT=${commit}"
  "--dart-define=MESHCORE_REPEATER_MANAGER_GIT_DIRTY=${dirty}"
  "--dart-define=MESHCORE_REPEATER_MANAGER_BUILD_TIME=${build_time}"
)

printf 'Build metadata: version=%s commit=%s dirty=%s built=%s\n' \
  "${version:-unknown}" "${commit:-unknown}" "$dirty" "$build_time" >&2
