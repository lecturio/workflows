#!/bin/bash
#
# The flow end to end against throwaway repositories: in-progress,
# to-staging, a rebase-merge the way GitHub makes one, and closed, each checked for the exit status its
# banner promises and for what it left behind. There is no framework here on
# purpose - a stage is run, and what it did is looked at.
#
# Your own clones are never touched. The project, its origin and a copy of the
# tool are built under a temporary directory; HOME, TMPDIR and PATH point into
# it, and it goes away when the run ends. "readlink" and "ssh" are stubbed:
# the first so the run does not follow an installed symlink out of the copy
# under test, the second because a project whose origin is a path has no
# github.com key to offer.
#
# Usage: test/smoke.sh [path to a gitflow clone]   default: the one this is in
#

TOOL_SRC="${1:-`cd "$(dirname "$0")/.." && pwd`}"
FAILURES=0

ROOT=`mktemp -d "${TMPDIR:-/tmp}/gitflow-smoke.XXXXXX"` || exit 1
trap 'rm -rf "$ROOT"' EXIT

#
# $1 - what was checked, $2 - what it should be, $3 - what it was
#
check() {
	if [ "$2" == "$3" ]; then
		echo "ok    $1"
	else
		echo "FAIL  $1: expected \"$2\", got \"$3\""
		FAILURES=$((FAILURES + 1))
	fi
}

#
# Run a stage, keeping its output and status for the checks that follow.
#
stage() {
	OUT=`bash "$ROOT/tool/workflow.sh" "$@" 2>&1`
	STATUS=$?
}

says() {
	case "$OUT" in
		*"$1"*) echo yes ;;
		*) echo no ;;
	esac
}

git_t() {
	git -c user.email=smoke@test -c user.name=smoke "$@"
}

mkdir -p "$ROOT/tool" "$ROOT/bin" "$ROOT/home" "$ROOT/tmp"

#
# Everything below runs against this environment, the repositories built here
# included: with your own HOME in place they would be created under your git
# configuration, and a "commit.gpgSign" or a "core.hooksPath" of yours would
# reach into a fixture that has nothing to do with them. The two branch names
# are unset for the same reason - the tool reads them from the environment when
# a project has no .gitflow, and a shell holding "main" would send these stages
# looking for branches this fixture never creates.
#
export HOME="$ROOT/home"
export TMPDIR="$ROOT/tmp"
export PATH="$ROOT/bin:$PATH"
unset WF_PROD_BRANCH WF_STAGING_BRANCH

# a copy of the tool, with an origin of its own so the update check passes
tar -C "$TOOL_SRC" --exclude=.git -cf - . | tar -C "$ROOT/tool" -xf - || exit 1
git init -qb master "$ROOT/tool"
git -C "$ROOT/tool" add -A
git_t -C "$ROOT/tool" commit -qm "tool under test"
git init -qb master --bare "$ROOT/tool-origin"
git -C "$ROOT/tool" remote add origin "$ROOT/tool-origin"
git -C "$ROOT/tool" push -q -u origin master

printf '#!/bin/bash\nexit 1\n' > "$ROOT/bin/readlink"
printf '#!/bin/bash\nexit 1\n' > "$ROOT/bin/ssh"
chmod +x "$ROOT/bin/readlink" "$ROOT/bin/ssh"

# the project: production and staging, one commit on each
git init -qb master --bare "$ROOT/origin"
git clone -q "$ROOT/origin" "$ROOT/proj" 2>/dev/null   # an empty origin says so
cd "$ROOT/proj" || exit 1
git config user.email smoke@test
git config user.name smoke
echo base > shared.txt
git add -A
git commit -qm base
git push -q -u origin master
git checkout -qb staging
git push -q -u origin staging
git checkout -q master


stage ABC-123 in-progress
check "in-progress exits 0" 0 "$STATUS"
check "in-progress reports success" yes "`says 'BUILD SUCCESS'`"
check "in-progress leaves you on the ticket" ABC-123 "`git rev-parse --abbrev-ref HEAD`"
check "in-progress pushes the ticket" 0 "`git rev-parse -q --verify origin/ABC-123 >/dev/null; echo $?`"

echo work >> shared.txt
git commit -qam "the work"
git push -q origin ABC-123

# pr is gone, and says what replaced it rather than listing the stages
stage ABC-123 pr
check "pr is refused" 1 "$STATUS"
check "pr points at gh" yes "`says 'gh pr create --base master --head ABC-123'`"
check "pr reports the failure" yes "`says 'BUILD FAILURE'`"
echo "WF_PROD_BRANCH=main" > .gitflow
stage ABC-123 pr
rm .gitflow
check "pr names the production branch .gitflow sets" yes "`says 'gh pr create --base main --head ABC-123'`"

stage ABC-123 to-staging -m "sync it"
check "to-staging exits 0" 0 "$STATUS"
check "to-staging reports success" yes "`says 'BUILD SUCCESS'`"
check "to-staging commits the pick" "sync it" "`git log -1 --format=%s staging`"
check "to-staging leaves nothing staged" "" "`git status --porcelain`"

stage ABC-123 to-staging
check "a second to-staging exits 0" 0 "$STATUS"
check "a second to-staging picks nothing" "sync it" "`git log -1 --format=%s staging`"

# a ticket origin has never heard of is refused rather than guessed at
stage TYPO-999 to-staging
check "to-staging refuses an unknown ticket" 1 "$STATUS"

#
# --verify runs a command on the picked tree before the commit. A failure leaves
# staging as it was, with nothing committed and no bookmark, and exits 3; a pass
# commits and bookmarks as without it. The command reads verify.txt, which only
# the picked commit has, so it proves what tree it was given.
#
git checkout -q master
stage VER-1 in-progress
echo picked > verify.txt
git add verify.txt
git commit -qm "the verified work"
git push -q origin VER-1
STAGING_BEFORE=`git rev-parse staging`
stage VER-1 to-staging --verify "grep -q picked verify.txt && exit 7"
check "a failing --verify exits 3" 3 "$STATUS"
check "a failing --verify reports failure" yes "`says 'BUILD FAILURE'`"
check "a failing --verify commits nothing" "$STAGING_BEFORE" "`git rev-parse staging`"
check "a failing --verify leaves you on staging" staging "`git rev-parse --abbrev-ref HEAD`"
check "a failing --verify leaves a clean tree" "" "`git status --porcelain`"
check "a failing --verify bookmarks nothing locally" "" "`git branch --list 'VER-1-track-*'`"
check "a failing --verify bookmarks nothing on origin" "" "`git ls-remote --heads origin 'VER-1-track-*'`"

stage VER-1 to-staging --verify "grep -q picked verify.txt" -m "verified sync"
check "a passing --verify exits 0" 0 "$STATUS"
check "a passing --verify commits with -m after it" "verified sync" "`git log -1 --format=%s staging`"
check "a passing --verify bookmarks on origin" yes "`git ls-remote --heads origin VER-1-track-1 | grep -q . && echo yes || echo no`"

stage VER-1 to-staging --verify="touch '$ROOT/ran'"
check "an empty pick exits 0 with --verify" 0 "$STATUS"
check "an empty pick runs no --verify command" no "`[ -e "$ROOT/ran" ] && echo yes || echo no`"

STAGING_BEFORE=`git rev-parse staging`
stage VER-1 to-staging --verify ""
check "an empty --verify is refused" 1 "$STATUS"
stage VER-1 to-staging --verify=
check "an empty --verify= is refused" 1 "$STATUS"
stage VER-1 to-staging -m "a message" --verify true
check "--verify after -m is refused" 1 "$STATUS"
stage VER-1 to-staging --verify true extra
check "a word after the --verify command is refused" 1 "$STATUS"
check "the refusals commit nothing" "$STAGING_BEFORE" "`git rev-parse staging`"

# deployable is gone too, and names the merge that replaced it
stage ABC-123 deployable
check "deployable is refused" 1 "$STATUS"
check "deployable points at gh" yes "`says 'gh pr merge ABC-123 --rebase'`"

# what "gh pr merge --rebase" leaves: the ticket's commits replayed onto
# production with new SHAs, which closed has to recognise by patch. The
# committer date is pinned so the replay cannot land on the same SHAs within
# the same second.
git checkout -q master
GIT_COMMITTER_DATE="2001-01-01T00:00:00Z" git cherry-pick origin/master..ABC-123 >/dev/null
git push -q origin master
check "the merge puts the work on production" "the work" "`git log -1 --format=%s master`"
check "the merge gives the work new SHAs" no "`git merge-base --is-ancestor ABC-123 master && echo yes || echo no`"

stage ABC-123 closed
check "closed exits 0" 0 "$STATUS"
check "closed reports success" yes "`says 'BUILD SUCCESS'`"
check "closed deletes the ticket locally" 1 "`git rev-parse -q --verify ABC-123 >/dev/null; echo $?`"
check "closed deletes the ticket on origin" 1 "`git rev-parse -q --verify origin/ABC-123 >/dev/null; echo $?`"

#
# closed against bookmarks a rebase has left behind. Production changes the line
# next to the ticket's edit after the ticket was synced, so the ticket's commit
# lands with other context than the one the bookmark holds. Each fixture edits a
# file of its own; stdin is /dev/null, because closed asks when it has a
# terminal and this run may have one.
#

# $1 - ticket, $2 - its file: one commit changing line 2, synced to staging
synced_ticket() {
	git checkout -q master
	printf 'one\ntwo\nthree\n' > "$2"
	git add "$2"
	git commit -qm "$2"
	git push -q origin master
	git checkout -q staging
	git cherry-pick master >/dev/null
	git push -q origin staging
	git checkout -q master
	stage "$1" in-progress
	printf 'one\nticket\nthree\n' > "$2"
	git commit -qam "$1 work" --date="2001-02-03T04:05:06Z"
	git push -q origin "$1"
	stage "$1" to-staging -m "sync $1"
	git push -q origin staging
}

# $1 - ticket, $2 - its file, $3 - what its line reads once production's change
# to line 1 is in and the conflict is resolved. Rebased, pushed and rebase-merged.
rebase_and_merge() {
	git checkout -q master
	printf 'production\ntwo\nthree\n' > "$2"
	git commit -qam "production changes $2"
	git push -q origin master
	git checkout -q "$1"
	git rebase master >/dev/null 2>&1
	printf 'production\n%s\nthree\n' "$3" > "$2"
	git add "$2"
	GIT_EDITOR=true git rebase --continue >/dev/null 2>&1
	git push -q --force origin "$1"
	git checkout -q master
	GIT_COMMITTER_DATE="2001-01-01T00:00:00Z" git cherry-pick "origin/master..$1" >/dev/null
	git push -q origin master
}

# $1 - ticket: how many of its branches exist, here and on origin
branches_of() {
	echo `git branch --list "$1*" | wc -l` `git ls-remote --heads origin "$1*" | wc -l`
}

synced_ticket CTX-1 ctx1.txt
rebase_and_merge CTX-1 ctx1.txt ticket
check "the rebased ticket is on production" "CTX-1 work" "`git log -1 --format=%s origin/master`"
check "the bookmark's patch is not, its context changed" 1 "`git cherry origin/master CTX-1-track-1 | grep -c '^+'`"
check "the ticket and its bookmark are there to delete" "2 2" "`branches_of CTX-1`"
stage CTX-1 closed </dev/null
check "closed takes a rebased bookmark for merged" 0 "$STATUS"
check "closed deletes the ticket and its bookmark" "0 0" "`branches_of CTX-1`"

synced_ticket CTX-2 ctx2.txt
rebase_and_merge CTX-2 ctx2.txt ticket
git checkout -q CTX-2-track-1
echo stray > stray.txt
git add stray.txt
git commit -qm "never merged"
git checkout -q master
stage CTX-2 closed </dev/null
check "closed refuses a commit production has not got" 1 "$STATUS"
check "closed names only the branch that holds it" yes "`says "Commits not in origin/master: CTX-2-track-1
"`"
check "closed deletes nothing over an unmerged commit" "2 2" "`branches_of CTX-2`"

synced_ticket CTX-3 ctx3.txt
rebase_and_merge CTX-3 ctx3.txt "ticket, resolved otherwise"
check "the reworked ticket is on production" "CTX-3 work" "`git log -1 --format=%s origin/master`"
stage CTX-3 closed </dev/null
check "closed refuses an edit changed in the resolution" 1 "$STATUS"
check "closed names the bookmark holding the first edit" yes "`says 'Commits not in origin/master: CTX-3-track-1 origin/CTX-3-track-1'`"
check "closed deletes nothing over a changed edit" "2 2" "`branches_of CTX-3`"

# the same edit by the same author, made on production at another time
synced_ticket CTX-4 ctx4.txt
git checkout -q master
printf 'production\ntwo\nthree\n' > ctx4.txt
git commit -qam "production changes ctx4.txt"
printf 'production\nticket\nthree\n' > ctx4.txt
git commit -qam "the same edit" --date="2002-02-03T04:05:06Z"
git push -q origin master
stage CTX-4 closed </dev/null
check "closed refuses when only a lookalike is on production" 1 "$STATUS"
check "closed names the ticket the lookalike is not" yes "`says 'Commits not in origin/master: CTX-4 CTX-4-track-1 origin/CTX-4 origin/CTX-4-track-1'`"
check "closed deletes nothing over a lookalike" "2 2" "`branches_of CTX-4`"

stage ABC-123 nonsense
check "an unknown stage is refused" 1 "$STATUS"

#
# The key check reads origin as git uses it. An ssh origin on github.com is
# checked, and a refusal from ssh stops the run before anything happens; the
# same origin rewritten by an "insteadOf" - how a machine with no key reaches
# github.com over https - is not ssh at all, and the stage runs. The rewrite
# points at the fixture's own origin, so nothing leaves this machine.
#
git checkout -q master
printf '#!/bin/bash\nexit 255\n' > "$ROOT/bin/ssh"
git remote set-url origin git@github.com:smoke/proj.git
stage ABC-200 in-progress
check "a refused github.com key stops the run" 1 "$STATUS"
check "a refused key says how to load one" yes "`says 'ssh-add'`"
check "a refused key creates no branch" 1 "`git rev-parse -q --verify ABC-200 >/dev/null; echo $?`"
git config "url.$ROOT/origin.insteadOf" git@github.com:smoke/proj.git
stage ABC-200 in-progress
check "an origin rewritten away from ssh skips the key check" 0 "$STATUS"
check "an origin rewritten away from ssh pushes the ticket" 0 "`git rev-parse -q --verify origin/ABC-200 >/dev/null; echo $?`"
git config --remove-section "url.$ROOT/origin"
git remote set-url origin "$ROOT/origin"
printf '#!/bin/bash\nexit 1\n' > "$ROOT/bin/ssh"

#
# A stage that fails partway and runs on to the end, which every other refusal
# here does not: they exit where they happen. Without a fetch refspec the push
# lands but no tracking ref follows it, so "git branch -u" fails and the pull
# after it works - the shape that reported BUILD SUCCESS while the upstream it
# had just failed to set was missing. Both halves of the answer are checked,
# since a status that is assigned rather than raised loses the failure, and a
# run that ends without "exit $WF_STATUS" loses it just as well.
#
git config --unset remote.origin.fetch
stage XYZ-777 in-progress
check "a failure partway through a stage is still reported" yes "`says 'BUILD FAILURE'`"
check "a failure partway through a stage still exits non-zero" 1 "$STATUS"

check "no commit message file is left behind" 0 "`ls "$TMPDIR" | grep -c gitflow-msg`"

echo
if [ $FAILURES -eq 0 ]; then
	echo "smoke: everything checked out"
else
	echo "smoke: $FAILURES check(s) failed"
fi
exit $FAILURES
