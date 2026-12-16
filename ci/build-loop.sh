#!/bin/bash -x
# This is the inner loop, called by build-one.sh under claim-builder.sh. It
# builds one pull request for one repository. Which repo is checked depends on
# the environment variables passed to this script; they are set by build-one.sh
# from environment definitions in repo-config/. It was previously the inner loop
# of continuous-builder.sh and is unchanged by that script's removal.
#
# Some functions used here are defined in build-helpers.sh.

. build-helpers.sh
get_config

PR_START_TIME=$(TZ=Europe/Zurich date +'%a %H:%M CET')
# shellcheck disable=SC2034 # used in report-pr-errors
PR_START_TIME_FULL=$(TZ=Europe/Zurich date +'%a %-d %b %Y, %H:%M:%S %Z')
echo "$PR_START_TIME: Started building check $CHECK_NAME for $PR_REPO@$PR_HASH on $host_id"

ensure_vars CI_NAME CHECK_NAME PR_REPO PR_BRANCH PACKAGE ALIBUILD_DEFAULTS PR_START_TIME PR_START_TIME_FULL

: "${WORKERS_POOL_SIZE:=1}" "${WORKER_INDEX:=0}" "${PR_REPO_CHECKOUT:=$(basename "$PR_REPO")}"

host_id=${NOMAD_SHORT_ALLOC_ID:-$(hostname -f)}

# Use bits instead of aliBuild if the check name contains "bits"
if [[ $CHECK_NAME == *bits* ]]; then
  BUILD_CMD=bits
else
  BUILD_CMD=aliBuild
fi

# Update all PRs in the queue with their number before we start building.
# NB: `cat -n` prepends the line number, so each line here has SIX fields --
# one more than list-branch-pr printed. `read` folds every surplus field into
# its last variable, so the trailing waiting_since must be read into a variable
# of its own; without it, envf silently becomes "<env>\t<waiting_since>", no
# *.env file matches, and the queued status is posted with an empty CHECK_NAME.
# It only ever showed up for untested PRs, the one case this loop exists for,
# because they are the only rows whose waiting_since is not empty.
echo "$HASHES" | tail -n "+$((BUILD_SEQ + 1))" | cat -n | while read -r ahead btype num hash envf _waiting; do
  # Run this in a subshell as report_pr_errors uses $PR_REPO but we don't want
  # to overwrite the outer for loop's variables, as they are needed for the
  # subsequent build.
  (
    cd ..
    source_env_files "$envf"
    case "$btype" in
      # Create status if we've never tested this before.
      untested)
        PR_NUMBER=$num PR_HASH=$hash report_pr_errors --pending -m "Queued ($ahead ahead) on $host_id" ;;

      # If we've tested this before and it was red, there's an existing status.
      # Keep it, just change the message to say we're rechecking.
      failed)
        set-github-status -k -c "$PR_REPO@$hash" -s "$CHECK_NAME/$(build_type_to_status "$btype")" \
                          -m "Queued for recheck ($ahead ahead) on $host_id" ;;

      # If the previous check was green, we probably still have the build
      # products cached, so the rebuild will be almost instantaneous. Don't
      # update the status to say we're rechecking as that would eat into our
      # API request quota too quickly.
      succeeded) ;;
    esac
  ) < /dev/null  # Stop commands from slurping hashes, just in case.
done

case "$BUILD_TYPE" in
  # Create a status on GitHub showing the build start time, but only if this is
  # the first build of this check!
  # If we are running in Nomad, add a link to the this allocation.
  untested) report_pr_errors --pending -m "Started $PR_START_TIME on $host_id" \
                             ${NOMAD_ALLOC_ID:+--log-url "https://alinomad.cern.ch/ui/allocations/$NOMAD_ALLOC_ID"} ;;
  # Rebuilds (failed) post their "Rechecking" status further down, AFTER the
  # merge: see "Recheck status" below.
  # See above for why we don't update the status for green checks.
  succeeded) ;;
esac

# A few common environment variables when reporting status to analytics.
# In analytics we use screenviews to indicate different states of the
# processing and events to indicate all the things we would consider as
# fatal in a non deamon process but that here simply make us go to the
# next step.
ALIBOT_ANALYTICS_USER_UUID=$(hostname -s)-$WORKER_INDEX${CI_NAME:+-$CI_NAME}
ALIBOT_ANALYTICS_ARCHITECTURE=${CUR_CONTAINER}_$(uname -m)
export ALIBOT_ANALYTICS_USER_UUID ALIBOT_ANALYTICS_ARCHITECTURE
export ALIBOT_ANALYTICS_APP_NAME=continuous-builder.sh

case $(uname -s) in
  Darwin) use_docker=;;  # We don't run under docker on MacOS.
  *) # Fetch/update needed Docker image, then clean up untagged, unused images.
    docker pull "$CONTAINER_IMAGE"
    docker image prune -f
    use_docker=true;;
esac

# recc is only usable if the image we are about to build IN actually ships it:
# slc9-builder and slc10-builder install it, ubuntu2204-builder does not. With
# USE_RECC set but no recc present, alidist sets CMAKE_CXX_COMPILER_LAUNCHER=recc
# and every compile in the container invokes something that is not there.
#
# The check belongs HERE and not in the Nomad round-setup, which is where it was
# first written: that runs before a check is claimed, so the only CONTAINER_IMAGE
# it can see is the job-level fallback -- and it would happily certify slc10 for
# a round that then builds in the ubuntu2204 image. By this point the check's own
# DEFAULTS.env has been sourced and $CONTAINER_IMAGE is the real one.
#
# --entrypoint=/bin/sh explicitly: the builder images declare Entrypoint=[""],
# so relying on the default can exec the empty string.
if [ -n "$use_docker" ]; then
  if docker run --rm --entrypoint=/bin/sh "$CONTAINER_IMAGE" \
         -c 'command -v recc' >/dev/null 2>&1
  then USE_RECC=${USE_RECC:-1}
  else USE_RECC=
  fi
elif ! command -v recc >/dev/null 2>&1; then
  USE_RECC=
fi
export USE_RECC
echo "build-loop: USE_RECC=${USE_RECC:-<unset>} for $CONTAINER_IMAGE"

# Get dependency development packages
if [ -n "$DEVEL_PKGS" ]; then
  echo "$DEVEL_PKGS" | while read -r gh_url branch checkout_name; do
    reset_git_repository "${checkout_name:-$(basename "$gh_url")}"                  \
                         "https://github.com/$gh_url" ${branch:+--branch "$branch"} \
                         < /dev/null   # Make sure we're not reading DEVEL_PKGS here.
  done
fi

# Remove logs older than 5 days
find separate_logs/ -type f -mtime +5 -delete || true
find separate_logs/ -type d -empty -delete || true

# Run preliminary cleanup command
$BUILD_CMD clean --debug

# We are looping over several build hashes here. We will have one log per build.
mkdir -p "separate_logs/$(date -u +%Y%m%d-%H%M%S)-$PR_NUMBER-$PR_HASH"

# Set up alien.py.
# If we don't find certs in any of these dirs, leave X509_USER_{CERT,KEY}
# unset, but continue. In that case, granting a token will fail, which just
# means that build jobs won't get their jalien_token_{cert,key} variables.
for certdir in /etc/httpd /root/.globus /etc/grid-security ~/.globus; do
  if [ -f "$certdir/hostcert.pem" ] && [ -r "$certdir/hostcert.pem" ] &&
     [ -f "$certdir/hostkey.pem"  ] && [ -r "$certdir/hostkey.pem"  ]
  then
    export X509_USER_CERT=$certdir/hostcert.pem X509_USER_KEY=$certdir/hostkey.pem
    break
  fi
done
# Find CA certs. On alibuilds, the CERN-CA-certs package installs them under
# /etc/pki/tls/certs, but /etc/grid-security is used on other machines.
# If we have CVMFS, it should take priority because on those machines,
# /etc/pki/tls/certs might be an empty directory.
for certdir in /cvmfs/alice.cern.ch/etc/grid-security/certificates \
                 /etc/grid-security/certificates /etc/pki/tls/certs; do
  if [ -d "$certdir" ]; then
    export X509_CERT_DIR=$certdir
    break
  fi
done
# Get a temporary JAliEn token certificate and key, to give anything we build
# below access. Do this before the `report_state pr_processing` line so we have
# instant feedback in monitoring of whether a token is available for the build.
# Tracing off: under `set -x` every test and assignment below prints the private
# key, once per round, into a log anyone with read-only Nomad access can fetch.
case $- in *x*) xtrace=1 ;; *) xtrace= ;; esac
set +x
if [ -n "$JALIEN_TOKEN_CERT" ] && [ -n "$JALIEN_TOKEN_KEY" ]; then
  # Already minted for us: on the claim-based workers the security-proxy
  # sidecar hands one out (round-setup.sh), as alien.py is not installed
  # there and the grid cert is not readable.
  jalien_token_cert=$JALIEN_TOKEN_CERT
  jalien_token_key=$JALIEN_TOKEN_KEY
  HAVE_JALIEN_TOKEN=1
elif jalien_token=$(short_timeout alien.py token -v 1 -u limited -noswitch); then
  # Read-only, as the security-proxy mints it for the Linux workers
  # (alien_token "options" in ci-jobs): whatever we build is PR code, and
  # `-u limited` reads the catalogue and CCDB but cannot write to the grid.
  # -noswitch keeps the token's identity fixed to "limited". Takes longer
  # than a plain token (~35 s seen); TIMEOUT (120 s) covers it.
  jalien_token_cert=$(echo "$jalien_token" | sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p')
  jalien_token_key=$(echo "$jalien_token" | sed -n '/^-----BEGIN RSA PRIVATE KEY-----$/,/^-----END RSA PRIVATE KEY-----$/p')
  HAVE_JALIEN_TOKEN=1
else
  HAVE_JALIEN_TOKEN=0
fi
unset certdir jalien_token
echo "JAliEn token: HAVE_JALIEN_TOKEN=$HAVE_JALIEN_TOKEN"
[ -n "$xtrace" ] && set -x
unset xtrace

report_state pr_processing

NUM_BASE_COMMITS=-1

# A tagged release is built AS TAGGED: fetch the tag, check out exactly that
# commit, and do not merge anything. TAG_REGEX is what marks a check as building
# tags (see list-release-tags); it is unset for every pull-request and branch
# builder, so the block below is untouched for them.
#
# The distinction is not cosmetic. The path below resets to $PR_BRANCH and
# merges $PR_HASH into it -- and a release tag is normally an ANCESTOR of that
# branch, so the merge succeeds as a no-op, the build produces the BRANCH rather
# than the release, and publishes it under the release's name. Nothing in that
# sequence reports an error, which is exactly why it is worth guarding.
if [ -n "$TAG_REGEX" ]; then
  # Clone/reset $PR_REPO first. The PR path gets this for free because
  # DEVEL_PKGS lists $PR_REPO and the loop above checks it out; a release check
  # need not set DEVEL_PKGS at all, so without this there is no checkout to
  # pushd into -- and `pushd` failing merely short-circuits the &&, so the tag
  # is never checked out and the build silently proceeds on whatever is there.
  reset_git_repository "$PR_REPO_CHECKOUT" "https://github.com/$PR_REPO"
  pushd "$PR_REPO_CHECKOUT" || exit 1
  short_timeout git fetch -f origin "+refs/tags/$PR_NUMBER:refs/tags/$PR_NUMBER"
  git checkout -f "$PR_HASH"      # detached at exactly what was tagged
  git clean -fxd
  # No merge, so nothing split off from anything: the release IS the base.
  base_hash=$PR_HASH
  NUM_BASE_COMMITS=$(git rev-list --count HEAD)
  popd || exit 1
fi

# Fetch the PR's changes to the git repository.
if [ -z "$TAG_REGEX" ] && pushd "$PR_REPO_CHECKOUT"; then
  git config --add remote.origin.fetch '+refs/pull/*/head:refs/remotes/origin/pr/*'
  # Only fetch destination branch for PRs (for merging), and the PR we are checking now
  short_timeout git fetch origin "+$PR_BRANCH:refs/remotes/origin/$PR_BRANCH"
  if is_numeric "$PR_NUMBER"; then
    short_timeout git fetch origin "+pull/$PR_NUMBER/head"
  fi
  git reset --hard "origin/$PR_BRANCH"  # reset to branch target of PRs
  git clean -fxd
  old_size=$(du -sm . | cut -f1)
  # Make $base_hash the commit where our PR split off from the main branch, so
  # that a "git diff $base_hash $PR_HASH" shows only changes introduced by the
  # PR. O2DPG-sim-tests requires this.
  base_hash=$(git merge-base "$PR_HASH" HEAD)  # reference upstream hash
  NUM_BASE_COMMITS=$(git rev-list --count HEAD)

  if ! git merge --no-edit "$PR_HASH"; then
    # clean up in case the merge fails
    git reset --hard HEAD
    git clean -fxd
    # We do not want to kill the system is github is not working
    # so we ignore the result code for now
    short_timeout set-github-status ${SILENT:+-n} -c "$PR_REPO@$PR_HASH" -s "$CHECK_NAME/error" -m 'Please resolve merge conflicts' ||
      report_analytics exception --desc 'set-github-status fail on cannot merge'
    PR_OK=0
    report_state pr_processing_done
    # 4, not 1: "verdict posted, nothing built". A failure this fast is
    # otherwise read by claim-builder.sh as a broken worker, and three of them
    # cool the whole check down on this node -- for something wrong with the
    # PR, not with the machine.
    exit 4
  fi

  if [ $(($(du -sm . | cut -f1) - old_size)) -gt "${MAX_DIFF_SIZE:-5}" ]; then
    # We do not want to kill the system is github is not working
    # so we ignore the result code for now
    short_timeout set-github-status ${SILENT:+-n} -c "$PR_REPO@$PR_HASH" -s "$CHECK_NAME/error" -m 'PR too big. Rejecting.' ||
      report_analytics exception --desc 'set-github-status fail on merge too big'
    report_pr_errors -m 'Your pull request exceeded the allowed size. If you need to commit large files, [have a look here](http://alisw.github.io/git-advanced/#how-to-use-large-data-files-for-analysis).' ||
      report_analytics exception --desc 'report-pr-errors fail on merge diff too big'
    PR_OK=0
    report_state pr_processing_done
    # 4, not 1: "verdict posted, nothing built". A failure this fast is
    # otherwise read by claim-builder.sh as a broken worker, and three of them
    # cool the whole check down on this node -- for something wrong with the
    # PR, not with the machine.
    exit 4
  fi

  popd || exit 1
fi

# Recheck status. Rebuilds only change the existing status's message, keeping
# the red status and URL intact.
#
# AFTER the merge, deliberately. Posted before it, a PR that no longer merges
# cost two statuses per recheck -- "Rechecking since" then "Please resolve merge
# conflicts" -- which is how AliceO2#15688 used up its whole quota. The lister
# now skips red PRs GitHub reports as CONFLICTING; this covers the rest
# (UNKNOWN, or a base branch that moved since the listing).
#
# Exit 3 means the commit has exhausted GitHub's status quota for this
# context, so the result of this build could never be recorded: the check
# would stay red, the queue would offer it again as `failed`, and the worker
# would rebuild it for as long as the PR stays open. alidist#6245 did exactly
# that -- 2000 of 5344 rounds across the fleet, 37% of all CI capacity, spent
# on one pull request whose verdict was unwritable since 2026-08-17.
#
# Give up the round here, before the build rather than after it. The check
# keeps its last value, which is the only outcome GitHub will accept; a human
# clears it by pushing a new commit, which resets the quota.
if [ "$BUILD_TYPE" = failed ]; then
  _status_rc=0
  set-github-status -k -c "$PR_REPO@$PR_HASH" -s "$CHECK_NAME/$(build_type_to_status "$BUILD_TYPE")" \
                    -m "Rechecking since $PR_START_TIME on $host_id" || _status_rc=$?
  if [ "$_status_rc" -eq 3 ]; then
    echo "build-loop: $PR_REPO@$PR_HASH has reached GitHub's status limit for" \
         "$CHECK_NAME; skipping this build, push a new commit to reset it" >&2
    # PR_OK deliberately left unset: nothing was built, so report_state
    # omits prok rather than recording a failure that never happened.
    report_state pr_processing_done
    exit 0
  fi
  unset _status_rc
fi

# Provenance for this round, in one greppable block: what was claimed, what was
# actually merged, and every development package's resolved commit. Printed
# after the merge, so the checkout hash is what will really be built.
#
# A worker's log holds many rounds, for many PRs and several checks, and
# without this the only way to tell which round a failure belongs to is to
# bisect on timestamps and grep for pinned SHAs -- which has produced wrong
# answers. Package pins live inside alidist, so the alidist commit here settles
# "was my recipe fix in this build?" without fetching anything from GitHub.
#
# stderr, because that is where the build output goes and where the readers look.
{
  printf 'ci-round: check=%s pr=%s#%s head=%s\n' \
         "${CHECK_NAME:-?}" "${PR_REPO:-?}" "${PR_NUMBER:-?}" "${PR_HASH:-?}"
  {
    echo "$PR_REPO_CHECKOUT"
    [ -z "$DEVEL_PKGS" ] || echo "$DEVEL_PKGS" |
      while read -r gh_url _ checkout_name; do
        [ -z "$gh_url" ] || echo "${checkout_name:-$(basename "$gh_url")}"
      done
  } | sort -u | while read -r checkout; do
    [ -d "$checkout/.git" ] || continue
    printf 'ci-round:   %s=%s\n' "$checkout" \
           "$(git -C "$checkout" rev-parse HEAD 2>/dev/null || echo unknown)"
  done
} >&2

# shellcheck disable=SC2086  # $ONLY_RUN_WHEN_CHANGED must be split by the shell
# We cannot use an array for $ONLY_RUN_WHEN_CHANGED as *.env files are parsed by
# Python's shlex, which doesn't parse bash array syntax properly.
# ...but never for a tagged release. This filter asks "did the PR touch
# anything we care about", and for a tag there is no "the PR": the tag path sets
# base_hash=$PR_HASH, so the diff is empty by construction and every release
# would be marked SUCCESS in twenty seconds having built nothing at all. A green
# release that produced no tarball is worse than a red one.
if [ -z "$TAG_REGEX" ] &&
   (cd "$PR_REPO_CHECKOUT" &&
      git diff --quiet "$base_hash...$PR_HASH" -- $ONLY_RUN_WHEN_CHANGED)
then
  # Exit code 0 from git diff means that nothing has changed and we should skip
  # the build; exit code 1 means files have changed and we need to run it.
  short_timeout set-github-status ${SILENT:+-n} -c "$PR_REPO@$PR_HASH" \
                -s "$CHECK_NAME/success" -m 'skipped; no relevant changes' ||
    report_analytics exception --desc 'set-github-status failed on skip'
  PR_OK=1
  report_state pr_processing_done
  exit 0
fi

# Nomad runs this script inside a cgroup managed by it, so it can clean up
# properly when we exit (or are killed), and it can track CPU/RAM usage.
# Run our Docker builds inside the same cgroup so they're included too.
if cgroup=$(sed -rn '/:freezer:/{s/.*:freezer:(.*)/\1/p;q}; /^0::/{s/^0::(.*)/\1/p;q}' "/proc/$$/cgroup"); then
  # Docker (systemd cgroup driver) requires --cgroup-parent to be a .slice,
  # not a .scope. If we're inside a .scope, use its parent .slice instead.
  [[ $cgroup == *.scope ]] && cgroup=${cgroup%/*}
  if [[ $cgroup == /* && $cgroup == *".slice"* ]]; then
    cgroup=${cgroup#/}
    cgroup=${cgroup%/*.scope}
    cgroup=${cgroup//\//-}
    cgroup=${cgroup//.slice-/-}
    prefix=${cgroup%%-*}
    [[ -n $prefix && $cgroup == "$prefix-$prefix-"* ]] && cgroup=${cgroup#"$prefix-"}
    [[ $cgroup == *.slice ]] || cgroup=""
  fi
  case $cgroup in
    /|"") DOCKER_EXTRA_ARGS="$DOCKER_EXTRA_ARGS ${NOMAD_PARENT_CGROUP:+--cgroup-parent=$NOMAD_PARENT_CGROUP}" ;;
    *) DOCKER_EXTRA_ARGS="$DOCKER_EXTRA_ARGS ${cgroup:+--cgroup-parent=$cgroup}" ;;
  esac
fi

# State the memory budget to Docker as well, rather than relying only on the
# cgroup above. That block is best-effort by construction: the sed can find no
# cgroup, or it can fall through to a NOMAD_PARENT_CGROUP that is empty, and
# both cases leave the containers unbounded while looking like they worked.
#
# The failure mode when they are unbounded is not a failed build, it is a dead
# node. On alimetal08 on 2026-08-27 Nomad put its whole allocation utilisation
# at 1.3 GiB while the host sat at 236 GiB of 251 GiB with ~0% user and ~90%
# system CPU, and two builders stopped mid-ninja for the better part of an hour
# -- a reclaim storm, not a compile. Nothing in that reports an error.
#
# Derived from the reservation so the limit and the budget cannot drift, less
# headroom for this script, docker itself and aliBuild outside the container.
# Equal --memory-swap disables swap for the container: swapping is precisely
# what turns an overrun into a silent stall instead of a clean OOM kill, and a
# clean kill is what makes it a failed build we can read.
if [[ ${NOMAD_MEMORY_LIMIT:-} =~ ^[0-9]+$ ]] && [ "$NOMAD_MEMORY_LIMIT" -gt 4096 ]; then
  container_mem=$((NOMAD_MEMORY_LIMIT - 4096))
  DOCKER_EXTRA_ARGS="$DOCKER_EXTRA_ARGS --memory=${container_mem}m --memory-swap=${container_mem}m"
fi

if ! clean_env short_timeout $BUILD_CMD doctor --defaults "$ALIBUILD_DEFAULTS" "$PACKAGE" \
     ${use_docker:+--architecture "$ARCHITECTURE" --docker-image "$CONTAINER_IMAGE"}
then
  # We do not want to kill the system is github is not working
  # so we ignore the result code for now
  short_timeout set-github-status ${SILENT:+-n} -c "$PR_REPO@$PR_HASH" -s "$CHECK_NAME/error" -m "$BUILD_CMD doctor error" ||
    report_analytics exception --desc "set-github-status fail on $BUILD_CMD doctor error"
  # If doctor fails, we can move on to the next PR, since we know it will not work.
  # We do not report aliDoctor being ok, because that's really a granted.
  PR_OK=0
  report_state pr_processing_done
  exit 1
fi

# Each round we delete the "latest" symlink, to avoid reporting errors
# from a previous one. In any case they will be recreated if needed when
# we build.
mkdir -p sw/BUILD
find sw/BUILD/ -maxdepth 1 -name '*latest*' -delete
# Delete coverage files from one run to the next to avoid
# reporting them twice under erroneous circumstances
find sw/BUILD/ -maxdepth 4 -name coverage.info -delete
# aliBuild should also delete this file, but make *really* sure there are no
# leftovers from previous invocations.
rm -f sw/MIRROR/fetch-log.txt
# Per-package peak memory, appended by aliBuild's build_template.sh. Truncated
# HERE rather than after publishing, so a build that dies still leaves behind
# what it measured before it died -- which is exactly the build you want the
# numbers for. The work area is sticky, so without this it would accumulate
# across rounds.
rm -f sw/peak-memory.tsv

# Only publish packages to remote store when we build the master branch. For
# PRs, PR_NUMBER will be numeric; in that case, only write to the regular
# read-only store. We can't compare against 'master' here as 'dev' is the
# "master branch" for O2.
if ! is_numeric "$PR_NUMBER"; then
  REMOTE_STORE=$BRANCH_REMOTE_STORE
fi

# Ensure build names do not clash across different PR jobs (O2-373)
build_identifier=${NO_ASSUME_CONSISTENT_EXTERNALS:+${PR_NUMBER//-/_}}
: "${build_identifier:=${CHECK_NAME//\//_}}"

# Mount the RECC config directory inside the container if using Docker.
if [[ -n "$USE_RECC" && -n "$RECC_CONFIG_DIRECTORY" ]]; then
  if [[ -n "$use_docker" ]]; then
    recc_config=(-e "RECC_CONFIG_DIRECTORY=/recc" -v "$RECC_CONFIG_DIRECTORY:/recc:ro")
  else
    recc_config=(-e "RECC_CONFIG_DIRECTORY=$RECC_CONFIG_DIRECTORY")
  fi
fi

# o2checkcode and O2DPG checks need the ALIBUILD_{HEAD,BASE}_HASH variables.
# We need "--no-auto-cleanup" so that build logs for dependencies are kept, too.
# For instance, when building O2FullCI, we want to keep the o2checkcode log, as
# report-pr-errors looks for errors in it.
# --docker-extra-args=... uses an equals sign as its arg can start with "--",
# --which would confuse argparse if passed as a separate argument.
# The ALICEO2_CCDB_* variables have to be forwarded explicitly: aliBuild builds
# the container environment from scratch, so an exported variable does not reach
# the tests. Unset outside the slc10 pool, where the -e is then not passed at
# all. ALICEO2_CCDB_AUTH_TOKENS is a table, "<url>=<tok>;<url>=<tok>", because
# the writable and production endpoints sit behind different broker routes and a
# broker mints its gate tokens per route.
# The SINGULAR ALICEO2_CCDB_AUTH_TOKEN is still forwarded, but nothing sets it
# any more: the shim that derived it from the table was removed once alidist
# o2.sh moved to daily-20260828-0000, which reads the table
# (ALICEO2_CCDB_AUTH_TOKENS) and has no getenv for the singular at all. It stays
# as an escape hatch, because a REBUILD of a release cut before AliceO2#15724
# merged checks out that release's alidist as-tagged, and so still pins an O2
# that only understands the singular. Setting it by hand in the environment is
# then all that is needed; ${VAR:+...} means it costs nothing when unset.
# ALIBUILD_EXTRA_ARGS is deliberately UNQUOTED so it word-splits into separate
# flags -- it is a list of arguments, not one argument, unlike
# --docker-extra-args above which aliBuild shlex.split()s itself. Empty for
# every existing check.

# Migrate the reusable part of this build's closure into the CAS/AC store first,
# when the check asks for it. Off unless MIGRATE_REUSABLE is set, so every other
# builder is untouched.
#
# Why this exists: a package that only ever existed as a pre-2.0 legacy tarball
# has no Action Cache entry, so is_published() is false for it forever, while
# upload_symlinks_and_tarball sees its tarball already in the legacy store and
# returns early without writing one. aliBuild bounds that now (it dies naming the
# package instead of rebuilding it in a loop), but the actual repair is to give
# the package an AC entry, which is what `aliBuild migrate` does.
#
# Incremental on purpose: only this build's closure, and migrate skips anything
# already done (the per-package link it writes LAST doubles as the completion
# marker), so successive daily builds converge the tree instead of demanding one
# big migration up front.
#
# Non-destructive: migrate has no --legacy-links-store, so it writes the blob,
# the recipe, the AC entry and its own link into the CAS/AC buckets only. The
# tarballs in the old store are read and left alone -- which is what keeps
# readers older than v1.17.44 working, since they cannot follow a redirect stub.
#
# Revisions cannot drift: migrate carries the old store's version-revision
# through into the AC entry rather than assigning a new one, and revision
# ASSIGNMENT here reads the legacy tree, which migrate never writes to.
if [ -n "$MIGRATE_REUSABLE" ]; then
  # The plan MUST resolve with the same arguments as the build below, or the two
  # disagree about hashes and this migrates revisions the build never asks for.
  # Only the hash-affecting ones are repeated: -e values are not tracked unless a
  # recipe lists them in track_env, and --fetch-repos/--debug do not enter a hash.
  migrate_plan=$(clean_env short_timeout $BUILD_CMD build "$PACKAGE" --plan  \
       -z "$build_identifier" --defaults "$ALIBUILD_DEFAULTS"                \
       ${REMOTE_STORE:+--remote-store "$REMOTE_STORE"}                       \
       ${use_docker:+--architecture "$ARCHITECTURE"}                         \
       ${use_docker:+--docker-image "$CONTAINER_IMAGE"}                      \
       ${ALIBUILD_EXTRA_ARGS:+$ALIBUILD_EXTRA_ARGS} 2>/dev/null) || migrate_plan=
  # stdout only: --plan puts the machine-readable lines there and its summary on
  # stderr, precisely so this pipe gets clean data.
  migrate_specs=$(printf '%s\n' "$migrate_plan" | awk '$1 == "reuse" { print $2 }')

  if [ -z "$migrate_specs" ]; then
    echo "migrate: nothing reusable to migrate for $PACKAGE" >&2
  else
    # migrate takes only FOUR of the store flags (--remote-store, --ac-store,
    # --insecure, --architecture); it has no --no-system, --legacy-links-store,
    # --cas-public-url or --sign-*, so passing $ALIBUILD_EXTRA_ARGS wholesale
    # makes it exit on an unrecognised argument. Pick out what it understands.
    migrate_store_args=()
    read -r -a _extra <<< "$ALIBUILD_EXTRA_ARGS"
    _i=0
    while [ "$_i" -lt "${#_extra[@]}" ]; do
      # ::rw is stripped: finaliseArgs only normalises that suffix for build and
      # doctor (see args.py), so migrate hands "alibuild-cas::rw" to boto3 as a
      # bucket name and dies on ParamValidationError. migrate writes regardless --
      # doMigrate passes its --remote-store as BOTH read and write store -- so
      # dropping the marker costs nothing.
      case ${_extra[$_i]} in
        --ac-store) migrate_store_args+=("${_extra[$_i]}" "${_extra[$((_i + 1))]%::rw}"); _i=$((_i + 2)) ;;
        --ac-store=*) migrate_store_args+=("${_extra[$_i]%::rw}"); _i=$((_i + 1)) ;;
        --insecure) migrate_store_args+=("${_extra[$_i]}"); _i=$((_i + 1)) ;;
        *) _i=$((_i + 1)) ;;
      esac
    done
    # Not xargs: macOS xargs has no -r, and this script is shared with the mac
    # builders even though no mac check sets MIGRATE_REUSABLE today.
    # shellcheck disable=SC2086  # deliberate word splitting, one arg per spec
    clean_env long_timeout $BUILD_CMD migrate $migrate_specs                  \
       --architecture "$ARCHITECTURE"                                         \
       ${REMOTE_STORE:+--remote-store "${REMOTE_STORE%::rw}"}                 \
       ${migrate_store_args[@]+"${migrate_store_args[@]}"}                    \
       --read-store "${MIGRATE_READ_STORE:-https://s3.cern.ch/swift/v1/alibuild-repo}" \
       --alidist "$PWD/alidist" -j "${JOBS:-$(nproc)}"                        \
       ${MIGRATE_STORAGE:+--storage "$MIGRATE_STORAGE"} ||
      # Not fatal: an un-migrated package makes the build below die with a clear
      # message naming it, which beats failing here with less context.
      echo "migrate: failed; the build will report which package still needs it" >&2
  fi
  unset migrate_plan migrate_specs migrate_store_args _extra _i
fi

# xtrace is on for this script, and it expands the whole command line into the
# builder's log -- including JALIEN_TOKEN_KEY, which is a live credential and
# which `nomad alloc logs` hands to anyone holding a read-only cluster token.
# Off for the invocation only; aliBuild's own log is unaffected, and the trace
# resumes immediately after.
set +x
# The credentials reach aliBuild through its ENVIRONMENT, never as -e NAME=VALUE.
# aliBuild logs the docker run command it builds, every -e NAME=VALUE included,
# under --debug ("Build command: ..."), and v1.17.48 -- still the default for the
# slc9, aarch64, ubuntu2204 and slc7 pools -- does not redact it. On 2026-11-27
# that put the JAliEn token's private key and the CCDB gate tokens into half
# the workers' Nomad logs (and, through the same output, the uploaded build
# logs). So: the values are set in aliBuild's environment only for this call,
# and docker is told just their NAMES (`docker run -e NAME` copies NAME from
# the environment docker inherits, which both aliBuild 1.17 and 2.0 pass on
# unchanged). Native builds (macOS) inherit them the same way, as before.
secret_vars=()
[ -n "$jalien_token_cert" ]       && secret_vars+=(JALIEN_TOKEN_CERT)
[ -n "$jalien_token_key" ]        && secret_vars+=(JALIEN_TOKEN_KEY)
[ -n "$ALICEO2_CCDB_AUTH_TOKENS" ] && secret_vars+=(ALICEO2_CCDB_AUTH_TOKENS)
[ -n "$ALICEO2_CCDB_AUTH_TOKEN" ]  && secret_vars+=(ALICEO2_CCDB_AUTH_TOKEN)
docker_secret_args=
for v in ${secret_vars[@]+"${secret_vars[@]}"}; do docker_secret_args="$docker_secret_args -e $v"; done
build_rc=0
# A subshell, so the exports end with the call; only non-empty values, so a
# round without a token does not hand native builds an empty JALIEN_TOKEN_KEY.
(
[ -n "$jalien_token_cert" ] && export JALIEN_TOKEN_CERT="$jalien_token_cert"
[ -n "$jalien_token_key" ]  && export JALIEN_TOKEN_KEY="$jalien_token_key"
[ -n "$ALICEO2_CCDB_AUTH_TOKENS" ] && export ALICEO2_CCDB_AUTH_TOKENS
[ -n "$ALICEO2_CCDB_AUTH_TOKEN" ]  && export ALICEO2_CCDB_AUTH_TOKEN
clean_env long_timeout $BUILD_CMD build "$PACKAGE"             \
     -j "${JOBS:-$(nproc)}" -z "$build_identifier"           \
     --defaults "$ALIBUILD_DEFAULTS"                         \
     ${REMOTE_STORE:+--remote-store "$REMOTE_STORE"}         \
     -e ALIBOT_PR_REPO="$PR_REPO"                            \
     -e "ALIBUILD_O2_TESTS=$ALIBUILD_O2_TESTS"               \
     -e "ALIBUILD_O2_FORCE_GPU=$ALIBUILD_O2_FORCE_GPU"       \
     ${ALIBUILD_O2_FORCE_GPU_CUDA_ARCH:+-e "ALIBUILD_O2_FORCE_GPU_CUDA_ARCH=$ALIBUILD_O2_FORCE_GPU_CUDA_ARCH"} \
     ${ALIBUILD_O2_FORCE_GPU_HIP_ARCH:+-e "ALIBUILD_O2_FORCE_GPU_HIP_ARCH=$ALIBUILD_O2_FORCE_GPU_HIP_ARCH"} \
     ${USE_RECC:+-e "USE_RECC=$USE_RECC"}                    \
     ${USE_PERF:+-e "USE_PERF=$USE_PERF"}                    \
     ${RECC_LOG_LEVEL:+-e "RECC_LOG_LEVEL=$RECC_LOG_LEVEL"}  \
     ${recc_config:+"${recc_config[@]}"}                     \
     -e "ALIBUILD_O2PHYSICS_TESTS=$ALIBUILD_O2PHYSICS_TESTS" \
     -e "ALIBUILD_XJALIENFS_TESTS=$ALIBUILD_XJALIENFS_TESTS" \
     -e "ALIBUILD_HEAD_HASH=$PR_HASH"                        \
     -e "ALIBUILD_BASE_HASH=$base_hash"                      \
     ${ALICEO2_CCDB_HOST:+-e "ALICEO2_CCDB_HOST=$ALICEO2_CCDB_HOST"} \
     ${ALICEO2_CCDB_PRODUCTION_HOST:+-e "ALICEO2_CCDB_PRODUCTION_HOST=$ALICEO2_CCDB_PRODUCTION_HOST"} \
     ${DPL_CONDITION_BACKEND:+-e "DPL_CONDITION_BACKEND=$DPL_CONDITION_BACKEND"} \
     ${use_docker:+--architecture "$ARCHITECTURE"}           \
     ${use_docker:+--docker-image "$CONTAINER_IMAGE"}        \
     ${use_docker:+--docker-extra-args="$DOCKER_EXTRA_ARGS$docker_secret_args"} \
     ${ALIBUILD_STORAGE:+--storage "$ALIBUILD_STORAGE"}      \
     ${ALIBUILD_EXTRA_ARGS:+$ALIBUILD_EXTRA_ARGS}            \
     --fetch-repos --debug --no-auto-cleanup
) || build_rc=$?
unset secret_vars docker_secret_args v
set -x
if [ "$build_rc" -eq 0 ]
then
  if is_numeric "$PR_NUMBER"; then
    # This is a PR. Use the error function (with --success) to still provide logs
    report_pr_errors --success
  else
    # This is a branch
    short_timeout set-github-status ${SILENT:+-n} -c "$PR_REPO@$PR_HASH" -s "$CHECK_NAME/success"
  fi ||
    report_analytics exception --desc 'report-pr-errors fail on build success'
  PR_OK=1
else
  report_pr_errors ${DONT_USE_COMMENTS:+--no-comments} ||
    report_analytics exception --desc 'report-pr-errors fail on build error'
  PR_OK=0
fi

# Peak RSS per package, as measured from the build container's own cgroup. The
# point of this is ANALYSIS_COMPILE_MEMORY_MB: O2Physics sizes its `analysis`
# ninja pool by dividing the cgroup limit by an assumed 8 GiB per job, taken
# from the worst producers, and the pool is what paces the whole build. These
# numbers say what the jobs really used, so the assumption can be checked
# instead of argued about.
#
# Guarded on the URL like report_state, so a job opts in by exporting
# OTLP_METRICS_URL and every other builder is untouched. Gauges, not counters:
# a dashboard must not rate() them.
if [ -n "$OTLP_METRICS_URL" ] && [ -r sw/peak-memory.tsv ]; then
  while IFS=$'\t' read -r mem_pkg mem_peak mem_limit; do
    [ -n "$mem_peak" ] || continue
    # 0 is how build_template.sh spells "could not read the limit"; a series
    # of zeroes would look like a real limit that collapsed.
    mem_fields=("peak_mib=$mem_peak")
    case $mem_limit in
      ''|0|*[!0-9]*) ;;
      *) mem_fields+=("limit_mib=$mem_limit") ;;
    esac
    otlp-push.py buildmem "repo=$PR_REPO" "checkname=$CHECK_NAME"   \
                 "arch=${ARCHITECTURE:-unknown}" "package=$mem_pkg" \
                 -- "${mem_fields[@]}" ||
      echo "build-loop: OTLP push failed for $mem_pkg, continuing" >&2
  done < sw/peak-memory.tsv
  unset mem_pkg mem_peak mem_limit mem_fields
fi

(
  # Look for any code coverage file for the given commit and push it to
  # codecov.io. Run in a subshell because we might unset PR_NUMBER, which
  # report_state (below) needs.
  coverage_sources=$PWD/$PR_REPO_CHECKOUT
  coverage_info_dir=$(find sw/BUILD/ -maxdepth 4 -name coverage.info -prune -printf %h)
  if [ -n "$coverage_info_dir" ] && cd "$coverage_info_dir"; then
    # If not a number, it's the branch name -- in that case, we don't want to
    # pass -P to codecov.
    is_numeric "$PR_NUMBER" || unset PR_NUMBER
    short_timeout bash <(curl --max-time 600 -s https://codecov.io/bash)  \
                  -R "$coverage_sources" -f coverage.info -C "$PR_HASH"   \
                  ${PR_BRANCH:+-B $PR_BRANCH} ${PR_NUMBER:+-P $PR_NUMBER} ||
      true
  fi
)

report_state pr_processing_done
