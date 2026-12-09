#!/usr/bin/env bash
# Checks Fabric's metadata for a newer stable Minecraft release and, when Fabric API
# supports it, opens (or replaces) a PR that moves Trowel onto it.
# Run by .github/workflows/mc-update.yml. Needs: git, curl, jq, gh, GH_TOKEN.
#
# Env:
#   FORCE=true         re-open a PR even if one for this version was closed before
#   DRY_RUN=true       edit files locally only; no build, push or PR (for testing)
#   META_URL, MAVEN_URL  override Fabric endpoints (for testing)
set -euo pipefail

META_URL="${META_URL:-https://meta.fabricmc.net/v2}"
MAVEN_URL="${MAVEN_URL:-https://maven.fabricmc.net}"
FORCE="${FORCE:-false}"
DRY_RUN="${DRY_RUN:-false}"
LABEL="mc-update"
FIX_LABEL="needs-fix"
TODAY="$(date -u +%Y-%m-%d)"

log() { echo "::notice::$*"; }
fetch() { curl -fsSL --retry 3 --retry-delay 5 "$1"; }
toml_get() { sed -nE "s/^$1[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" libs.versions.toml | head -n1; }
toml_set() { sed -i -E "s/^($1[[:space:]]*=[[:space:]]*)\"[^\"]+\"/\1\"$2\"/" libs.versions.toml; }
prop_get() { sed -nE "s/^$1[[:space:]]*=[[:space:]]*(.+)$/\1/p" gradle.properties | head -n1 | tr -d '[:space:]'; }

# 1. What main is on now.
cur_mc="$(toml_get minecraft)"
[ -n "$cur_mc" ] || { echo "::error::Could not read minecraft version from libs.versions.toml"; exit 1; }
main_api="$(toml_get fabric-api)"
main_loader="$(toml_get fabric-loader)"
main_mod="$(prop_get mod_version)"

# 2. Newest stable release per Fabric (list is newest first). Plain release numbers only,
#    so snapshots, pre-releases and release candidates are skipped even if mislabelled.
games="$(fetch "$META_URL/versions/game")"
new_mc="$(jq -r '[.[] | select(.stable == true) | .version
                  | select(test("^[0-9]+(\\.[0-9]+)+$"))][0] // empty' <<<"$games")"
[ -n "$new_mc" ] || { echo "::error::No stable game version found in Fabric meta"; exit 1; }

if [ "$new_mc" = "$cur_mc" ]; then log "Already on Minecraft $cur_mc. Nothing to do."; exit 0; fi
new_idx="$(jq --arg v "$new_mc" 'map(.version) | index($v)' <<<"$games")"
cur_idx="$(jq --arg v "$cur_mc" 'map(.version) | index($v)' <<<"$games")"
if [ "$cur_idx" = "null" ]; then echo "::error::Current version $cur_mc is not in Fabric's list; check libs.versions.toml"; exit 1; fi
if [ "$new_idx" -gt "$cur_idx" ]; then log "Main ($cur_mc) is newer than Fabric's newest stable ($new_mc). Nothing to do."; exit 0; fi
log "Newer stable Minecraft found: $new_mc (main is on $cur_mc)"

# 3. Fabric API must have a build for exactly this game version (suffix +<version>).
api_meta="$(fetch "$MAVEN_URL/net/fabricmc/fabric-api/fabric-api/maven-metadata.xml")"
new_api="$(grep -oE "<version>[^<]+\+${new_mc//./\\.}</version>" <<<"$api_meta" \
           | sed -E 's#</?version>##g' | sort -V | tail -n1 || true)"
if [ -z "$new_api" ]; then log "No Fabric API build for $new_mc yet. Will check again next run."; exit 0; fi

# 4. Newest stable loader.
new_loader="$(fetch "$META_URL/versions/loader" | jq -r '[.[] | select(.stable == true)][0].version // empty')"
[ -n "$new_loader" ] || { echo "::error::No stable loader found in Fabric meta"; exit 1; }
log "Fabric API $new_api, loader $new_loader"

branch="auto/mc-update-$new_mc"
repo_args=()
[ -n "${GITHUB_REPOSITORY:-}" ] && repo_args=(--repo "$GITHUB_REPOSITORY")

# 5. Skip if a PR for this exact version already exists (open, or closed by Kris).
base_ref="main"
old_pr=""
if [ "$DRY_RUN" != "true" ]; then
  existing="$(gh pr list "${repo_args[@]}" --state all --head "$branch" --json number,state --jq '.[0] // empty')"
  if [ -n "$existing" ]; then
    state="$(jq -r .state <<<"$existing")"; num="$(jq -r .number <<<"$existing")"
    if [ "$state" = "OPEN" ]; then log "PR #$num for $new_mc is already open. Nothing to do."; exit 0; fi
    if [ "$FORCE" != "true" ]; then log "PR #$num for $new_mc was $state. Skipping (run by hand with force to redo)."; exit 0; fi
  fi
  # An open update PR for an older version gets replaced. Build on its branch so any
  # fixes already pushed there carry over.
  old="$(gh pr list "${repo_args[@]}" --state open --label "$LABEL" --json number,headRefName \
         --jq '[.[] | select(.headRefName | startswith("auto/mc-update-"))][0] // empty')"
  if [ -n "$old" ]; then
    old_pr="$(jq -r .number <<<"$old")"; base_ref="$(jq -r .headRefName <<<"$old")"
    log "Replacing open PR #$old_pr ($base_ref)"
  fi
  git fetch --no-tags origin "$base_ref"
  git checkout -B "$branch" "origin/$base_ref"
fi

# 6. Edit versions.
old_mc="$(toml_get minecraft)"
old_mod="$(prop_get mod_version)"
mod_part="${old_mod%%-*}"
new_mod="$mod_part-$new_mc"
toml_set minecraft "$new_mc"
toml_set fabric-loader "$new_loader"
toml_set fabric-api "$new_api"
sed -i -E "s/^(mod_version[[:space:]]*=[[:space:]]*).*/\1$new_mod/" gradle.properties

notes=()
fmj="src/main/resources/fabric.mod.json"
mm="$(cut -d. -f1-2 <<<"$new_mc")"
cur_range="$(jq -r '.depends.minecraft // empty' "$fmj")"
if [[ "$cur_range" =~ ^~[0-9]+\.[0-9]+$ ]]; then
  if [ "$cur_range" != "~$mm" ]; then
    sed -i -E "s/(\"minecraft\"[[:space:]]*:[[:space:]]*)\"~[0-9.]+\"/\1\"~$mm\"/" "$fmj"
  fi
  new_range="~$mm"
else
  new_range="$cur_range"
  notes+=("- fabric.mod.json declares Minecraft as \`$cur_range\`, which this script doesn't know how to update. Check it by hand.")
fi

# 7. Changelog: one section per release, in the format release.yml reads.
entry="- Compatibility update for Minecraft $new_mc. No gameplay changes."
if [ "$base_ref" != "main" ] && grep -qF "## [$old_mod]" CHANGELOG.md; then
  # Rewrite the replaced PR's unreleased section instead of stacking a second one.
  awk -v o="## [$old_mod]" -v n="## [$new_mod] - $TODAY" -v om="Minecraft $old_mc." -v nm="Minecraft $new_mc." '
    index($0, o) == 1 { print n; s = 1; next }
    /^## \[/ { s = 0 }
    s { i = index($0, om); if (i) $0 = substr($0, 1, i - 1) nm substr($0, i + length(om)) }
    { print }' CHANGELOG.md > CHANGELOG.tmp && mv CHANGELOG.tmp CHANGELOG.md
else
  awk -v h="## [$new_mod] - $TODAY" -v e="$entry" '
    !done && /^## \[/ { print h; print "### Changed"; print e; print ""; done = 1 }
    { print }' CHANGELOG.md > CHANGELOG.tmp && mv CHANGELOG.tmp CHANGELOG.md
fi

git --no-pager diff --stat
if [ "$DRY_RUN" = "true" ]; then log "Dry run: files edited, stopping before build/push/PR."; exit 0; fi

# 8. Build here first so the PR says up front whether it compiles.
chmod +x ./gradlew
build_ok=true
./gradlew build --no-daemon --stacktrace > build.log 2>&1 || build_ok=false
tail -n 40 build.log

# 9. Commit and push the branch (it belongs to this workflow, so a force push is safe).
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git add libs.versions.toml gradle.properties CHANGELOG.md "$fmj"
git commit -m "Update to Minecraft $new_mc

Fabric API $new_api, Fabric Loader $new_loader, mod_version $new_mod."
git push --force origin "HEAD:refs/heads/$branch"

# 10. Open the PR.
gh label create "$LABEL" "${repo_args[@]}" --color 0E8A16 --description "Automated Minecraft version update" --force >/dev/null
gh label create "$FIX_LABEL" "${repo_args[@]}" --color D93F0B --description "Automated update does not build yet" --force >/dev/null

if $build_ok; then
  build_line="✅ \`./gradlew build\` passed in the watcher run."
else
  build_line="❌ \`./gradlew build\` failed in the watcher run, so this needs a code fix before it can merge. The error is at the end of the watcher's log."
fi
run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"

{
  echo "Automated update from the Minecraft update watcher."
  echo
  echo "| | main | This PR |"
  echo "|---|---|---|"
  echo "| Minecraft | $cur_mc | $new_mc |"
  echo "| Fabric API | $main_api | $new_api |"
  echo "| Fabric Loader | $main_loader | $new_loader |"
  echo "| mod_version | $main_mod | $new_mod |"
  echo "| fabric.mod.json minecraft | $cur_range | $new_range |"
  echo
  echo "$build_line ([watcher run]($run_url))"
  echo
  echo "Loom, Gradle and Fabric Language Kotlin are unchanged. If this Minecraft version needs a newer Loom, the build fails and the fix goes on this branch."
  echo
  echo "Merging this publishes release \`v$new_mod\` through release.yml."
  [ -n "$old_pr" ] && echo && echo "Replaces #$old_pr, carrying over any commits made there."
  for n in "${notes[@]}"; do echo; echo "$n"; done
  echo
  echo "Note: GitHub holds the normal \`build\` check on bot-opened PRs until someone with write access clicks **Approve workflows to run**. The watcher also starts the same build by hand on this branch, which needs no approval."
} > pr-body.md

pr_url="$(gh pr create "${repo_args[@]}" --base main --head "$branch" \
  --title "Update to Minecraft $new_mc" --body-file pr-body.md --label "$LABEL")"
log "Opened $pr_url"
$build_ok || gh pr edit "$pr_url" "${repo_args[@]}" --add-label "$FIX_LABEL"

if [ -n "$old_pr" ]; then
  gh pr close "$old_pr" "${repo_args[@]}" --comment "Superseded by $pr_url (newer Minecraft release)." --delete-branch
fi

# 11. Bot pushes don't start push/pull_request CI on their own; workflow_dispatch does.
gh workflow run build.yml "${repo_args[@]}" --ref "$branch"
log "Started build.yml on $branch"
