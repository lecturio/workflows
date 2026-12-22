#!/bin/bash

# The deployed branches are not tickets, and the ticket slot used to take any
# branch name: "gitflow staging closed" removed the shared deploy branch from
# origin and reported BUILD SUCCESS. Tab completion still offers those two
# names, because it completes the slot from "git branch".
if [ "$WF_TASK" == "$WF_PROD_BRANCH" ] || [ "$WF_TASK" == "$WF_STAGING_BRANCH" ]; then
	WF_STATUS=1
	print_err "$WF_TASK is a deployed branch and is never deleted"
	print_build_msg
	exit 1
fi

refresh_origin
require_origin_branch "$WF_PROD_BRANCH"

# Getting off the ticket branch is a precondition, not a courtesy: git refuses
# to delete the branch that is checked out, and the remote copy is deleted
# first.
emitgit_checkout "$WF_PROD_BRANCH"

#
# The ticket's branches, matched as "git branch | grep -w" did: the ticket as a
# whole word inside the branch name, so ABC-123 takes its ABC-123-track-N
# bookmarks with it. Names are read through for-each-ref, which prints them
# bare - "git branch" marks the checked-out branch with "* ", and that marker
# used to glob-expand against the repository root, so a root holding files
# named master and staging turned them into branches to delete. The remote list
# is origin's alone, without its symbolic origin/HEAD, and the deployed
# branches are dropped from both lists whatever the ticket matches.
#
# The name is cut to the branch by component count and not by "refname:short",
# which shortens only as far as stays unambiguous: a local branch named
# origin/ABC-123 makes short print heads/origin/ABC-123 for it and
# remotes/origin/ABC-123 for the remote-tracking branch, and neither of those
# is a branch git will delete. Trimming the prefix as text has the same flaw in
# reverse - it turns a local origin/ABC-123 into the ABC-123 next to it.
#
# $1 - "remote" for origin's branches, the local ones without it
# Fills WF_DELETE with the matched names, remote ones without the "origin/".
#
__collect_ticket_branches() {
	local REFS="refs/heads" STRIP=2 NAME
	if [ "$1" == "remote" ]; then
		REFS="refs/remotes/origin"
		STRIP=3
	fi

	WF_DELETE=()
	while read -r NAME; do
		if [ "$NAME" == "$WF_PROD_BRANCH" ] || [ "$NAME" == "$WF_STAGING_BRANCH" ]; then
			continue
		fi
		WF_DELETE+=("$NAME")
	done < <(git for-each-ref --format="%(refname:lstrip=$STRIP) %(symref)" "$REFS" |
		awk '$2 == "" { print $1 }' | grep -Fw -- "$WF_TASK")
}

#
# The patch id of each commit "git log" is asked for, with no context lines, as
# "<patch id> <commit>". Every option a git configuration could set otherwise is
# given here, so the ids do not depend on whose machine this is. --binary is for
# binary files, which without it read "Binary files differ" whatever changed.
#
# $@ - what to log: options, revisions, paths
#
__context_free_patch_ids() {
	(
		set -o pipefail
		git log --format='commit %H' --no-merges --no-show-signature --no-follow \
			-p -U0 --inter-hunk-context=0 --full-diff --binary --no-color \
			--no-ext-diff --no-textconv --no-renames --no-relative \
			--src-prefix=a/ --dst-prefix=b/ --submodule=short \
			--ignore-submodules=none --diff-algorithm=myers --indent-heuristic \
			"$@" | git patch-id --stable
	) 2>/dev/null
}

#
# Whether production has this commit with other context around its edits. The
# author email and date have to match as well: a rebase keeps both, and without
# context a small edit is easily the same as an unrelated one.
#
# Only production's commits to the same files are read, and --full-history keeps
# git from leaving out those behind a merge. Anything that fails is a no.
#
# $1 - commit
# $2 - the range of production's commits to look in
#
__landed_with_other_context() {
	local PATCH AUTHOR LANDED ID SHA FILE FILES=()

	PATCH=`__context_free_patch_ids -1 "$1"` || return 1
	PATCH="${PATCH%% *}"
	AUTHOR=`git log -1 --no-show-signature --format='%at %ae' "$1" 2>/dev/null` || return 1
	if [ -z "$PATCH" ] || [ -z "$AUTHOR" ]; then
		return 1
	fi

	while IFS= read -r -d '' FILE; do
		FILES+=(":(top,literal)$FILE")
	done < <(git diff-tree -r -z --root --no-commit-id --name-only --no-renames "$1" 2>/dev/null)
	if [ ${#FILES[@]} -eq 0 ]; then
		return 1
	fi

	LANDED=`__context_free_patch_ids --full-history "$2" -- "${FILES[@]}"` || return 1
	while read -r ID SHA; do
		if [ "$ID" == "$PATCH" ] &&
			[ "`git log -1 --no-show-signature --format='%at %ae' "$SHA" 2>/dev/null`" == "$AUTHOR" ]; then
			return 0
		fi
	done < <(printf '%s\n' "$LANDED")
	return 1
}

#
# How many commits the branch has that production has not. Compared by patch
# through "git cherry" and not by SHA: the ticket branch is rebased onto
# production before it lands there, so its bookmarks hold the pre-rebase
# commits and every one of them would otherwise read as unmerged. Production is
# origin's copy, because an unpushed local production is exactly the case worth
# asking about.
#
# That patch includes the lines around each edit, so it survives a rebase only
# while they are unchanged. Once production has changed one of them, the
# bookmark's commit and the one that landed no longer match, and what "git
# cherry" calls unmerged is compared again without context.
#
# Everything it cannot vouch for counts as unmerged, since the answer decides
# whether work is deleted unasked. "git cherry" walks past merge commits, and a
# merge can carry a resolution that is in neither of its parents, so those are
# counted on their own; and a comparison that fails at all is worth one, rather
# than the zero a discarded error used to read as.
#
# Refs are named in full. A short name is resolved by precedence - a tag before
# a local branch, a local branch before a remote-tracking one - so a tag called
# ABC-123, or a local branch called origin/ABC-123, answered for the branch
# being weighed and the answer decided whether it was deleted unasked.
#
# $1 - branch name
# $2 - "remote" to weigh origin's copy of it
#
__unmerged_commits() {
	local REF="refs/heads/$1" PROD="refs/remotes/origin/$WF_PROD_BRANCH" PICKED MERGES
	local BASE MARK SHA COUNT=0
	if [ "$2" == "remote" ]; then
		REF="refs/remotes/origin/$1"
	fi

	PICKED=`git cherry "$PROD" "$REF" 2>&1`
	if [ $? -gt 0 ]; then
		echo 1
		return
	fi

	BASE=`git merge-base "$PROD" "$REF" 2>/dev/null`
	while read -r MARK SHA; do
		if [ "$MARK" != "+" ]; then
			continue
		fi
		if [ -z "$BASE" ] || ! __landed_with_other_context "$SHA" "$BASE..$PROD"; then
			COUNT=$((COUNT + 1))
		fi
	done < <(printf '%s\n' "$PICKED")

	MERGES=`git rev-list --count --merges "$PROD..$REF" 2>/dev/null`
	echo $(( COUNT + ${MERGES:-1} ))
}

__collect_ticket_branches remote
REMOTE_BRANCHES=("${WF_DELETE[@]}")
__collect_ticket_branches
LOCAL_BRANCHES=("${WF_DELETE[@]}")

# A ticket nobody has a branch for is a typo often enough to be worth saying so:
# the stage used to match nothing, delete nothing, and report BUILD SUCCESS,
# which reads as the branches having been there and gone.
if [ ${#REMOTE_BRANCHES[@]} -eq 0 ] && [ ${#LOCAL_BRANCHES[@]} -eq 0 ]; then
	WF_STATUS=1
	print_err "No branch here or on origin matches $WF_TASK - nothing to delete"
	print_build_msg
	exit 1
fi

UNMERGED=""
for BRANCH in "${LOCAL_BRANCHES[@]}"; do
	if [ "`__unmerged_commits "$BRANCH"`" -gt 0 ]; then
		UNMERGED="$UNMERGED $BRANCH"
	fi
done
for BRANCH in "${REMOTE_BRANCHES[@]}"; do
	if [ "`__unmerged_commits "$BRANCH" remote`" -gt 0 ]; then
		UNMERGED="$UNMERGED origin/$BRANCH"
	fi
done

# Work nobody else has: deleting it is the one step of the flow with no undo.
if [ -n "$UNMERGED" ]; then
	print_msg "Commits not in origin/$WF_PROD_BRANCH:$UNMERGED"

	if [ ! -t 0 ]; then
		WF_STATUS=1
		print_err "Nothing deleted: that needs a confirmation and there is no terminal to ask on"
		print_build_msg
		exit 1
	fi

	printf '[INFO] Delete anyway? [y/N] '
	read -r ANSWER
	if [ "$ANSWER" != "y" ] && [ "$ANSWER" != "Y" ]; then
		WF_STATUS=1
		print_err "Nothing deleted"
		print_build_msg
		exit 1
	fi
fi

# Origin first, and a refusal there - a protected-ref rule, a lost race - ends
# the run with the local branches still in place, which is the state you can
# re-run from. The other order leaves the work only on a remote that just said
# no.
if [ ${#REMOTE_BRANCHES[@]} -gt 0 ]; then
	# refs/heads/ on the remote side: a plain name there matches whatever the
	# remote has under it, and origin carrying a tag of the same name as the
	# branch is "dst refspec matches more than one" - the whole push refused.
	# The local side takes bare names, the only ones "git branch -D" accepts.
	REMOTE_REFS=()
	for BRANCH in "${REMOTE_BRANCHES[@]}"; do
		REMOTE_REFS+=("refs/heads/$BRANCH")
	done
	gitrun_failonerror push origin --delete "${REMOTE_REFS[@]}"
fi
if [ ${#LOCAL_BRANCHES[@]} -gt 0 ]; then
	gitrun_failonerror branch -D "${LOCAL_BRANCHES[@]}"
fi
