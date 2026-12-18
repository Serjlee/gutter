import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../app/theme.dart';
import '../../git/models.dart';
import '../../git/git_runner.dart' show GitException;
import '../../git/rebase_plan.dart';
import '../../git/repository.dart';
import '../dialogs/cleanup_branches_dialog.dart';
import '../dialogs/dialogs.dart';
import '../dialogs/interactive_rebase_dialog.dart';
import '../dialogs/work_in_progress.dart';
import '../shell/open_with_menu.dart';
import '../widgets/common.dart';
import '../widgets/common.dart' as common show menuItem;
import 'repo_tab_controller.dart';

/// Commands that need user interaction (dialogs, confirmations) shared by
/// the graph, sidebar and toolbar.
class RepoActions {
  RepoActions(this.context, this.tab);

  final BuildContext context;
  final RepoTabController tab;

  Repository get repo => tab.repo;

  String _short(String sha) => sha.length > 7 ? sha.substring(0, 7) : sha;

  /// A menu entry, disabled while the tab is read-only (an interactive
  /// rebase is being prepared) unless it changes nothing.
  PopupMenuItem<VoidCallback> menuItem(
    String label,
    VoidCallback onTap, {
    IconData? icon,
    bool enabled = true,
    bool danger = false,
    bool readOnly = false,
  }) => common.menuItem(
    label,
    onTap,
    icon: icon,
    enabled: enabled && (readOnly || !tab.locked),
    danger: danger,
  );

  // ------------------------------------------------------------ branches

  Future<void> checkoutRef(GitRef ref) async {
    // Git checks a branch out in one worktree at a time: open that one.
    final branch = switch (ref.type) {
      RefType.localBranch => ref.name,
      RefType.remoteBranch => ref.remoteBranchName,
      _ => null,
    };
    if (branch != null) {
      if (tab.worktreeOf(branch) case final w?) {
        return _offerWorktree(branch, w);
      }
    }
    if (ref.type == RefType.remoteBranch) {
      RemoteCheckout? result;
      final ok = await tab.run(
        'Checkout',
        () async => result = await repo.checkoutRemote(ref, tab.refs),
      );
      final local = ref.remoteBranchName;
      if (!ok) return;
      switch (result) {
        case RemoteCheckout.fastForwarded:
          tab.app.notify('Updated $local to ${ref.name}');
        case RemoteCheckout.diverged:
          await _offerResetToRemote(local, ref);
        case RemoteCheckout.ahead:
          tab.app.notify('$local is ahead of ${ref.name}');
        case RemoteCheckout.created || RemoteCheckout.upToDate || null:
          break;
      }
    } else if (ref.type == RefType.localBranch) {
      await tab.run('Checkout', () => repo.checkout(ref.name));
    } else {
      await checkoutDetached(ref.sha);
    }
  }

  /// [branch] is checked out in the worktree [w], so not here: offers to
  /// open [w] instead (or, its folder gone, says to prune it).
  Future<void> _offerWorktree(String branch, Worktree w) async {
    if (w.prunable != null) {
      tab.app.notify(
        '$branch is checked out in the worktree ${w.name}, whose folder is '
        'gone: prune it (Worktrees, in the sidebar) to check $branch out '
        'here.',
        warning: true,
      );
      return;
    }
    final open = await confirm(
      context,
      title: '$branch is in another worktree',
      message:
          'Git checks a branch out in one worktree at a time, and $branch '
          'is checked out in ${w.name} (${w.path}).\n\nOpen that worktree?',
      confirmLabel: 'Open ${w.name}',
    );
    if (open) await openWorktree(w);
  }

  /// [local] (now checked out) and [remote] have diverged, say after a
  /// force push: offers to reset [local] to [remote], stashing uncommitted
  /// changes first. Kept, it can still be pulled (merged or rebased).
  Future<void> _offerResetToRemote(String local, GitRef remote) async {
    int? mine, theirs;
    try {
      mine = await repo.countAhead(remote.sha, local);
      theirs = await repo.countAhead(local, remote.sha);
    } catch (_) {}
    if (!context.mounted) return;
    String commits(int? n) =>
        n == null ? 'commits' : '$n commit${n == 1 ? '' : 's'}';
    final reset = await confirm(
      context,
      title: '$local and ${remote.name} have diverged',
      message:
          '$local has ${commits(mine)} that ${remote.name} doesn\'t, and '
          '${remote.name} has ${commits(theirs)} that $local doesn\'t.\n\n'
          'Reset $local to ${remote.name}?',
      confirmLabel: 'Reset to ${remote.name}',
      cancelLabel: 'Keep $local',
      danger: true,
    );
    if (!reset) return;
    var stashed = false;
    final ok = await tab.run(
      'Reset',
      () async => stashed = await repo.resetHardStashingWork(
        remote.sha,
        stashMessage: 'Before resetting $local to ${remote.name}',
      ),
    );
    if (ok) {
      tab.app.notify(
        'Reset $local to ${remote.name}'
        '${stashed ? '; your uncommitted changes are in the stash' : ''}',
      );
    }
  }

  Future<void> checkoutDetached(String sha) async {
    final ok = await confirm(
      context,
      title: 'Checkout commit',
      message: 'Check out ${_short(sha)} in detached HEAD state?',
      confirmLabel: 'Checkout',
    );
    if (ok) await tab.run('Checkout', () => repo.checkout(sha));
  }

  Future<void> createBranch({String? at}) async {
    final r = await promptFields(
      context,
      title: at == null ? 'Create branch' : 'Create branch at ${_short(at)}',
      fields: const [FieldSpec('Branch name')],
      confirmLabel: 'Create and checkout',
      validate: (v) => validateRefName(v.first),
    );
    if (r == null) return;
    await tab.run(
      'Create branch',
      () => repo.createBranch(r.first.trim(), startPoint: at),
    );
  }

  Future<void> renameBranch(GitRef ref) async {
    final name = await promptText(
      context,
      title: 'Rename branch',
      label: 'New name',
      initial: ref.name,
      confirmLabel: 'Rename',
    );
    if (name == null || name.trim() == ref.name) return;
    final err = validateRefName(name);
    if (err != null) {
      tab.app.notify(err, error: true);
      return;
    }
    await tab.run('Rename', () => repo.renameBranch(ref.name, name.trim()));
  }

  Future<void> deleteBranch(GitRef ref) async {
    if (ref.type == RefType.remoteBranch) {
      final ok = await confirm(
        context,
        title: 'Delete remote branch',
        message:
            'Delete ${ref.remoteBranchName} on ${ref.remote}? This affects everyone using that remote.',
        confirmLabel: 'Delete',
        danger: true,
      );
      if (ok) {
        await tab.run(
          'Delete remote branch',
          () => repo.deleteRemoteBranch(ref.remote, ref.remoteBranchName),
        );
      }
      return;
    }
    final ok = await confirm(
      context,
      title: 'Delete branch',
      message: 'Delete local branch ${ref.name}?',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (!ok) return;
    final success = await tab.run(
      'Delete branch',
      () => repo.deleteBranch(ref.name),
    );
    if (!success && context.mounted) {
      final force = await confirm(
        context,
        title: 'Branch not fully merged',
        message:
            '${ref.name} has commits that are not merged. Force delete it?',
        confirmLabel: 'Force delete',
        danger: true,
      );
      if (force) {
        await tab.run(
          'Delete branch',
          () => repo.deleteBranch(ref.name, force: true),
        );
      }
    }
  }

  /// Offers the local branches that can go (merged, or gone from the
  /// remote), then deletes the chosen ones after a second confirmation.
  Future<void> cleanupBranches() async {
    final BranchCleanup cleanup;
    try {
      cleanup = await repo.cleanupCandidates();
    } catch (e) {
      tab.app.notifyError(e, action: 'Clean up branches');
      return;
    }
    if (!context.mounted) return;
    if (cleanup.isEmpty) {
      tab.app.notify('No merged branches to clean up');
      return;
    }
    final names = await showCleanupBranches(context, cleanup);
    if (names == null || names.isEmpty || !context.mounted) return;
    final unmerged = cleanup.gone.where((b) => names.contains(b.name)).length;
    const shown = 12;
    final list = [
      ...names.take(shown),
      if (names.length > shown) '…and ${names.length - shown} more',
    ].join('\n');
    final what = names.length == 1 ? '1 branch' : '${names.length} branches';
    final ok = await confirm(
      context,
      title: 'Delete $what?',
      message: [
        list,
        if (unmerged > 0)
          '${unmerged == 1 ? '1 of them isn\'t' : '$unmerged of them aren\'t'} '
              'merged into ${cleanup.base}: commits found only there will be '
              'lost.',
        'Only local branches are deleted. Their last commits are listed in '
            'the Output panel.',
      ].join('\n\n'),
      confirmLabel: 'Delete $what',
      danger: true,
    );
    if (!ok) return;
    await tab.run(
      'Delete branches',
      () => repo.deleteBranches(names),
      success: 'Deleted $what',
    );
  }

  Future<void> setUpstream(GitRef local) async {
    final remotes = tab.refs
        .where((r) => r.type == RefType.remoteBranch && !r.isRemoteHead)
        .toList();
    if (remotes.isEmpty) {
      tab.app.notify('No remote branches', error: true);
      return;
    }
    final choice = await chooseOption<String>(
      context,
      title: 'Set upstream of ${local.name}',
      options: [for (final r in remotes) (r.name, r.name, _short(r.sha))],
    );
    if (choice != null) {
      await tab.run('Set upstream', () => repo.setUpstream(local.name, choice));
    }
  }

  // --------------------------------------------------------------- merge

  Future<void> merge(String ref, String label) async {
    final head = tab.head;
    final branch = head.branch ?? 'HEAD';
    final mode = await chooseOption<MergeMode>(
      context,
      title: 'Merge $label into $branch',
      options: const [
        (
          MergeMode.auto,
          'Merge',
          'Fast-forward when possible, otherwise create a merge commit.',
        ),
        (
          MergeMode.noFastForward,
          'Merge (no fast-forward)',
          'Always create a merge commit.',
        ),
        (
          MergeMode.fastForwardOnly,
          'Fast-forward only',
          'Refuse if a merge commit would be needed.',
        ),
        (
          MergeMode.squash,
          'Squash',
          'Stage the combined changes without committing.',
        ),
      ],
    );
    if (mode == null) return;
    await tab.run('Merge', () => repo.merge(ref, mode: mode, expect: head));
  }

  /// Rebases the current branch onto [ref] ([label]): its commits go on top
  /// of [ref], which stays as it is.
  Future<void> rebaseOnto(String ref, String label) async {
    final head = tab.head;
    final branch = head.branch ?? 'HEAD';
    final ok = await _confirmRebase(
      moving: branch,
      onto: ref,
      ontoLabel: label,
    );
    if (!ok || !context.mounted) return;
    if (!await resolveWorkInProgress(context, tab, action: 'rebase')) return;
    await tab.run('Rebase', () => repo.rebase(ref, expect: head));
  }

  /// Checks out [ref] (a local branch) and rebases it onto the current
  /// branch, which stays as it is.
  Future<void> rebaseBranchOntoCurrent(GitRef ref) async {
    final head = tab.head;
    final onto = head.branch;
    if (onto == null) return;
    final branch = ref.name;
    // Rebasing checks it out: not where another worktree has it.
    if (tab.worktreeOf(branch) case final w?) {
      return _offerWorktree(branch, w);
    }
    final ok = await _confirmRebase(
      moving: branch,
      onto: onto,
      ontoLabel: onto,
    );
    if (!ok || !context.mounted) return;
    if (!await resolveWorkInProgress(context, tab, action: 'rebase')) return;
    await tab.run(
      'Rebase',
      () => repo.rebaseBranch(branch, onto: onto, expect: head),
    );
  }

  /// Asks before rebasing [moving] onto [onto]: says which branch is
  /// rewritten, and which stays.
  Future<bool> _confirmRebase({
    required String moving,
    required String onto,
    required String ontoLabel,
  }) async {
    int? n;
    try {
      n = await repo.countAhead(onto, moving);
    } catch (_) {}
    if (!context.mounted) return false;
    final commits = switch (n) {
      null => 'The commits of $moving that $ontoLabel doesn\'t have are',
      1 => 'The commit of $moving that $ontoLabel doesn\'t have is',
      _ => 'The $n commits of $moving that $ontoLabel doesn\'t have are',
    };
    return confirm(
      context,
      title: 'Rebase $moving onto $ontoLabel?',
      message: n == 0
          ? '$moving has no commits that $ontoLabel doesn\'t: it moves up to '
                '$ontoLabel. $ontoLabel stays as it is.'
          : '$commits replayed on top of $ontoLabel.\n\n'
                '$moving is rewritten; $ontoLabel stays as it is.',
      confirmLabel: 'Rebase $moving',
    );
  }

  /// Interactive rebase of [commit] and its descendants up to HEAD: the
  /// current branch's history, edited in place.
  Future<void> interactiveRebaseIncluding(Commit commit) async {
    // Only HEAD's own history: for another branch's commit, it would land
    // on that commit's parent (see [interactiveRebaseOnto]).
    try {
      if (!await repo.inHeadHistory(commit.sha)) {
        tab.app.notify(
          '${_short(commit.sha)} isn\'t in the history of '
          '${tab.currentBranch ?? 'HEAD'}: rebase onto it instead.',
          warning: true,
        );
        return;
      }
    } catch (e) {
      tab.app.notifyError(e);
      return;
    }
    if (!context.mounted) return;
    final String? baseRef = commit.parents.isEmpty
        ? null
        : commit.parents.first;
    await showInteractiveRebase(
      context,
      tab,
      baseRef,
      baseLabel: baseRef == null ? 'root' : _short(baseRef),
    );
  }

  /// Interactive rebase of the current branch onto [ref] ([label]): its
  /// commits that [ref] doesn't have, edited and replayed on top of it.
  Future<void> interactiveRebaseOnto(String ref, String label) =>
      showInteractiveRebase(context, tab, ref, baseLabel: label);

  /// Checks out [ref] (a local branch), then opens the interactive rebase
  /// of it onto the branch that was checked out.
  Future<void> interactiveRebaseBranchOntoCurrent(GitRef ref) async {
    final onto = tab.currentBranch;
    if (onto == null) return;
    // It gets checked out: not where another worktree has it.
    if (tab.worktreeOf(ref.name) case final w?) {
      return _offerWorktree(ref.name, w);
    }
    if (!await tab.run('Checkout', () => repo.checkout(ref.name))) return;
    if (!context.mounted) return;
    await showInteractiveRebase(context, tab, onto, baseLabel: onto);
  }

  // ------------------------------------------------------------- commits

  /// Pulls; a rebasing pull first deals with uncommitted changes.
  Future<void> pull(PullMode mode) async {
    if (mode == PullMode.rebase &&
        !await resolveWorkInProgress(context, tab, action: 'rebase')) {
      return;
    }
    await tab.pull(mode);
  }

  /// Edits [c]'s message; the commits after it are recreated on top.
  Future<void> reword(Commit c) async {
    final String message;
    final bool pushed;
    try {
      if (!await repo.inHeadHistory(c.sha)) {
        tab.app.notify(
          'Only commits in the history of ${tab.currentBranch ?? 'HEAD'} '
          'can be reworded. Check out a branch that has it first.',
          warning: true,
        );
        return;
      }
      message = (await repo.commitDetails(c.sha)).message.trimRight();
      pushed = await repo.inUpstream(c.sha);
    } catch (e) {
      tab.app.notifyError(e);
      return;
    }
    if (!context.mounted) return;
    final isHead = c.sha == tab.headSha;
    final r = await promptFields(
      context,
      title: 'Reword ${_short(c.sha)}',
      fields: [FieldSpec('Message', initial: message, multiline: true)],
      confirmLabel: 'Reword',
      extra: !pushed && isHead
          ? null
          : Text(
              [
                if (!isHead)
                  'The commits after it are recreated with new SHAs.',
                if (pushed)
                  'It\'s already pushed: the branch will need a force push.',
              ].join(' '),
              style: TextStyle(fontSize: 12.5, color: AppColors.textDim),
            ),
    );
    if (r == null || r.first.trim() == message.trim()) return;
    String? reworded;
    await tab.run(
      'Reword',
      () async => reworded = await repo.reword(c.sha, r.first),
    );
    // Stay on the commit, now under its new sha.
    if (reworded != null && tab.selectedSha == c.sha) tab.jumpToSha(reworded!);
  }

  Future<void> cherryPick(Commit c) async {
    final ok = await confirm(
      context,
      title: 'Cherry-pick',
      message:
          'Apply ${_short(c.sha)} "${c.subject}" onto ${tab.currentBranch ?? 'HEAD'}?',
      confirmLabel: 'Cherry-pick',
    );
    if (ok) await tab.run('Cherry-pick', () => repo.cherryPick(c));
  }

  /// Cherry-picks the multi-selected commits, oldest first.
  Future<void> cherryPickSelected() async {
    final commits = tab.selectedCommits;
    if (commits.isEmpty) return;
    final branch = tab.currentBranch ?? 'HEAD';
    final ok = await confirm(
      context,
      title: 'Cherry-pick ${commits.length} commits',
      message:
          'Apply these commits onto $branch, oldest first?\n\n'
          '${commits.map((c) => '${_short(c.sha)}  ${c.subject}').join('\n')}',
      confirmLabel: 'Cherry-pick',
    );
    if (!ok) return;
    final done = await tab.run(
      'Cherry-pick',
      () => repo.cherryPickAll(commits),
      success: 'Cherry-picked ${commits.length} commits onto $branch',
    );
    if (done) tab.clearMultiSelection();
  }

  /// Squashes the multi-selected commits into the oldest of them, through
  /// the interactive rebase dialog (preset, so the message can be edited).
  /// They must be consecutive commits of the current branch.
  Future<void> squashSelected() async {
    final commits = tab.selectedCommits; // oldest first
    if (commits.length < 2) return;
    final oldest = commits.first;
    final base = oldest.parents.isEmpty ? null : oldest.parents.first;
    final shas = {for (final c in commits) c.sha};
    await showInteractiveRebase(
      context,
      tab,
      base,
      baseLabel: base == null ? 'root' : _short(base),
      initialSelection: shas,
      prepare: (steps) {
        if (presetSquash(steps, shas)) return true;
        tab.app.notify(
          'Only consecutive commits of ${tab.currentBranch ?? 'HEAD'} '
          '(without merges) can be squashed together.',
          error: true,
        );
        return false;
      },
    );
  }

  List<PopupMenuEntry<VoidCallback>> multiCommitMenu() {
    final commits = tab.selectedCommits;
    final n = commits.length;
    return [
      menuItem(
        'Cherry-pick $n commits…',
        cherryPickSelected,
        icon: Icons.content_copy,
      ),
      menuItem(
        'Squash $n commits…',
        squashSelected,
        icon: Icons.merge,
        enabled: tab.operation == RepoOperation.none,
      ),
      const PopupMenuDivider(),
      menuItem(
        'Copy SHAs',
        () => copyToClipboard(
          tab.app,
          commits.reversed.map((c) => c.sha).join('\n'),
          label: '${commits.length} SHAs',
        ),
        icon: Icons.tag,
        readOnly: true,
      ),
      menuItem(
        'Clear selection',
        tab.clearMultiSelection,
        icon: Icons.deselect,
        readOnly: true,
      ),
    ];
  }

  Future<void> revert(Commit c) async {
    final ok = await confirm(
      context,
      title: 'Revert commit',
      message: 'Create a new commit reverting ${_short(c.sha)} "${c.subject}"?',
      confirmLabel: 'Revert',
    );
    if (ok) await tab.run('Revert', () => repo.revert(c));
  }

  Future<void> reset(Commit c, [ResetMode? mode]) async {
    final head = tab.head;
    final branch = head.branch ?? 'HEAD';
    final m =
        mode ??
        await chooseOption<ResetMode>(
          context,
          title: 'Reset $branch to ${_short(c.sha)}',
          options: const [
            (ResetMode.soft, 'Soft', 'Keep all changes staged.'),
            (
              ResetMode.mixed,
              'Mixed',
              'Keep changes in the working tree, unstaged.',
            ),
            (ResetMode.hard, 'Hard', 'Discard all changes. Cannot be undone.'),
          ],
        );
    if (m == null || !context.mounted) return;
    // A soft or mixed reset keeps uncommitted changes; a hard one would
    // lose them, so it doesn't offer to keep them.
    final go = await resolveWorkInProgress(
      context,
      tab,
      action: 'reset',
      allowKeep: m != ResetMode.hard,
    );
    if (!go) return;
    await tab.run('Reset', () => repo.reset(c.sha, m, expect: head));
  }

  Future<void> createTag(String sha) async {
    final remote = _defaultRemote(quiet: true);
    final r = await promptFieldsWithAlt(
      context,
      title: 'Create tag at ${_short(sha)}',
      fields: const [
        FieldSpec('Tag name'),
        FieldSpec(
          'Message',
          optional: true,
          multiline: true,
          hint: 'Annotated tag message',
        ),
      ],
      confirmLabel: 'Create',
      altLabel: remote == null ? null : 'Create and Push',
      validate: (v) => validateRefName(v.first),
    );
    if (r == null) return;
    final name = r.values[0].trim();
    final ok = await tab.run(
      'Tag',
      () => repo.createTag(name, sha, message: r.values[1]),
    );
    if (ok && r.alt) {
      await pushTag(GitRef(fullName: 'refs/tags/$name', sha: sha));
    }
  }

  Future<void> deleteTag(GitRef tag) async {
    final ok = await confirm(
      context,
      title: 'Delete tag',
      message: 'Delete local tag ${tag.name}?',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (ok) await tab.run('Delete tag', () => repo.deleteTag(tag.name));
  }

  /// Pushes [tag]; if the remote has another tag by that name, offers to
  /// replace it.
  Future<void> pushTag(GitRef tag) async {
    final remote = _defaultRemote();
    if (remote == null) return;
    if (await tab.pushTag(tag.name, remote) != PushOutcome.rejected) return;
    if (!context.mounted) return;
    final ok = await confirm(
      context,
      title: 'Tag exists on $remote',
      message:
          '$remote already has a tag ${tag.name} on a different commit. '
          'Force push to move it to ${_short(tag.sha)}?\n\n'
          'Clones that already fetched the old tag keep it until they '
          'delete it.',
      confirmLabel: 'Force push',
      danger: true,
    );
    if (ok) await tab.pushTag(tag.name, remote, force: true);
  }

  Future<void> forcePushTag(GitRef tag) async {
    final remote = _defaultRemote();
    if (remote == null) return;
    final ok = await confirm(
      context,
      title: 'Force push tag',
      message:
          'Force push tag ${tag.name} (${_short(tag.sha)}) to $remote? It '
          'replaces a tag of the same name there.\n\n'
          'Clones that already fetched the old tag keep it until they '
          'delete it.',
      confirmLabel: 'Force push',
      danger: true,
    );
    if (ok) await tab.pushTag(tag.name, remote, force: true);
  }

  Future<void> deleteRemoteTag(GitRef tag) async {
    final remote = _defaultRemote();
    if (remote == null) return;
    final ok = await confirm(
      context,
      title: 'Delete remote tag',
      message: 'Delete tag ${tag.name} on $remote?',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (ok) {
      await tab.run(
        'Delete remote tag',
        () => repo.deleteRemoteTag(remote, tag.name),
      );
    }
  }

  String? _defaultRemote({bool quiet = false}) {
    if (tab.remotes.isEmpty) {
      if (!quiet) tab.app.notify('No remote configured', error: true);
      return null;
    }
    return tab.remotes.any((r) => r.name == 'origin')
        ? 'origin'
        : tab.remotes.first.name;
  }

  // --------------------------------------------------------------- stash

  Future<void> stash() async {
    if (tab.status.isClean) {
      tab.app.notify('Nothing to stash');
      return;
    }
    final msg = await promptText(
      context,
      title: 'Stash changes',
      label: 'Message',
      hint: 'What you were working on',
      optional: true,
      confirmLabel: 'Stash',
    );
    if (msg == null) return;
    await tab.run('Stash', () => repo.stashPush(message: msg));
  }

  Future<void> popStash([int index = 0]) async {
    if (tab.stashes.isEmpty) {
      tab.app.notify('No stashes');
      return;
    }
    final s = tab.stashes.firstWhere(
      (s) => s.index == index,
      orElse: () => tab.stashes.first,
    );
    await tab.applyStash(s, pop: true);
  }

  Future<void> dropStash(StashEntry s) async {
    final ok = await confirm(
      context,
      title: 'Delete stash',
      message: 'Delete ${s.ref} "${s.message}"?',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (ok) await tab.run('Drop stash', () => repo.stashDrop(s.index));
  }

  /// Before committing ([push] false) or pushing straight to [branch]:
  /// when it's main or master, or the remote's default branch, asks first,
  /// unless told not to for this repository. A push goes by where it lands:
  /// a branch of another name tracking origin/main asks too. Whether to go
  /// ahead.
  Future<bool> _confirmMainBranch(String? branch, {required bool push}) async {
    if (branch == null ||
        tab.app.settings.mainBranchUnguarded.contains(repo.path)) {
      return true;
    }
    final target = push ? tab.pushTarget(branch) : null;
    // Its name where it goes: on the remote, for a push.
    final landing = target?.branch ?? branch;
    if (!RepoTabController.isMainBranch(landing)) {
      try {
        // (The default branch is known for origin.)
        if ((target != null && target.remote != 'origin') ||
            await repo.defaultBranch() != landing) {
          return true;
        }
      } catch (_) {
        return true;
      }
      if (!context.mounted) return false;
    }
    final renamed = landing != branch;
    final (ok, optOut) = await confirmWithOptOut(
      context,
      title: !push
          ? 'Commit to $branch?'
          : renamed
          ? 'Push $branch to $landing?'
          : 'Push to $branch?',
      message: !push
          ? 'You are about to commit straight to $branch. Is this '
                'something you actually want to do?'
          : renamed
          ? 'You are about to push $branch straight to $landing ($target): '
                '$branch tracks it. Is this something you actually want to '
                'do?'
          : 'You are about to push straight to $branch'
                '${target == null ? '' : ' ($target)'}. Is this something '
                'you actually want to do?',
      optOutLabel: 'Don\'t ask again for this repository',
      confirmLabel: push ? 'Push to $landing' : 'Commit to $branch',
    );
    if (optOut) tab.app.unguardMainBranch(repo.path);
    return ok;
  }

  /// Commits what's staged, asking first on main.
  Future<void> commit() async {
    if (tab.commitProblem == null && tab.amend && !await _confirmAmend()) {
      return;
    }
    if (!context.mounted) return;
    // A merge, cherry-pick or revert to finish was started on purpose.
    if (tab.commitProblem == null &&
        !tab.commitFinishesOperation &&
        !await _confirmMainBranch(tab.currentBranch, push: false)) {
      return;
    }
    await tab.commit();
  }

  /// Amending a commit that is already pushed asks first: the branch will
  /// need a force push, as when rewording it.
  Future<bool> _confirmAmend() async {
    final head = tab.headSha;
    try {
      if (head == null || !await repo.inUpstream(head)) return true;
    } catch (_) {
      return true;
    }
    if (!context.mounted) return false;
    return confirm(
      context,
      title: 'Amend a pushed commit?',
      message:
          'The previous commit is already pushed: amended, '
          '${tab.currentBranch ?? 'the branch'} will need a force push.',
      confirmLabel: 'Amend',
    );
  }

  /// Pushes [branch] (default: the current one); if the remote rejects it
  /// because it has commits the branch doesn't, offers a force push.
  Future<void> push([String? branch]) async {
    branch ??= tab.currentBranch;
    if (!await _confirmMainBranch(branch, push: true)) return;
    if (await tab.push(branch: branch) != PushOutcome.rejected) return;
    if (!context.mounted || branch == null) return;
    final target = tab.pushTarget(branch) ?? 'The remote branch';
    final ok = await confirm(
      context,
      title: 'Push rejected',
      message:
          '$target has commits that aren\'t in your local $branch. '
          'Force push (with lease) to replace it with your branch? '
          'Those remote commits will be lost.\n\n'
          'To keep them, cancel and pull first.',
      confirmLabel: 'Force push',
      danger: true,
    );
    if (ok) await tab.push(branch: branch, force: true);
  }

  /// Force pushes (with lease) [branch] (default: the current one), after
  /// saying where to and what it replaces.
  Future<void> forcePush([String? branch]) async {
    branch ??= tab.currentBranch;
    if (branch == null) {
      tab.app.notify('Cannot push: HEAD is detached', error: true);
      return;
    }
    final target = tab.pushTarget(branch);
    if (target == null) {
      tab.app.notify('No remote configured', error: true);
      return;
    }
    if (!await _confirmMainBranch(branch, push: true)) return;
    if (!context.mounted) return;
    final ok = await confirm(
      context,
      title: 'Force push $branch',
      message:
          'Force push $branch to $target (with lease)? Commits on $target '
          'that aren\'t in $branch will be lost.\n\n'
          'With lease: if $target has commits you haven\'t fetched yet, the '
          'push is refused instead.',
      confirmLabel: 'Force push',
      danger: true,
    );
    if (ok) await tab.push(branch: branch, force: true);
  }

  Future<void> discard(List<StatusEntry> entries) async {
    if (entries.isEmpty) return;
    final ok = await confirm(
      context,
      title: 'Discard changes',
      message: entries.length == 1
          ? 'Discard all changes to ${entries.first.path}? This cannot be undone.'
          : 'Discard changes to ${entries.length} files? This cannot be undone.',
      confirmLabel: 'Discard',
      danger: true,
    );
    if (ok) await tab.discardEntries(entries);
  }

  // --------------------------------------------------------------- menus

  List<GitRef> refsAt(String sha) => tab.refsBySha[sha] ?? const [];

  List<PopupMenuEntry<VoidCallback>> commitMenu(Commit c) {
    final isHead = c.sha == tab.headSha;
    // Already in HEAD's history: there's nothing to merge, rebase onto or
    // pick from it.
    final head = tab.headSha;
    final inHead = head != null && tab.graph.inHistoryOf(head, c.sha);
    final branch = tab.currentBranch;
    final refs = refsAt(c.sha);
    final localBranches = refs
        .where((r) => r.type == RefType.localBranch)
        .toList();
    return [
      for (final b in localBranches.where((b) => !b.isHead))
        menuItem('Checkout ${b.name}', () => checkoutRef(b), icon: Icons.login),
      if (!isHead)
        menuItem(
          'Checkout this commit (detached)',
          () => checkoutDetached(c.sha),
          icon: Icons.adjust,
        ),
      menuItem(
        'Create branch here…',
        () => createBranch(at: c.sha),
        icon: Icons.call_split,
      ),
      menuItem(
        'Create tag here…',
        () => createTag(c.sha),
        icon: Icons.sell_outlined,
      ),
      const PopupMenuDivider(),
      if (!inHead) ...[
        menuItem(
          'Merge into ${branch ?? 'HEAD'}…',
          () => merge(c.sha, _short(c.sha)),
          icon: Icons.merge,
        ),
        menuItem(
          'Cherry-pick commit…',
          () => cherryPick(c),
          icon: Icons.content_copy,
        ),
        const PopupMenuDivider(),
        menuItem(
          'Rebase ${branch ?? 'HEAD'} onto this…',
          () => rebaseOnto(c.sha, _short(c.sha)),
          icon: Icons.low_priority,
        ),
        menuItem(
          'Interactive rebase ${branch ?? 'HEAD'} onto this…',
          () => interactiveRebaseOnto(c.sha, _short(c.sha)),
          icon: Icons.format_list_numbered,
          enabled: tab.operation == RepoOperation.none,
        ),
        const PopupMenuDivider(),
      ],
      if (inHead)
        menuItem(
          'Interactive rebase ${branch ?? 'HEAD'} from here…',
          () => interactiveRebaseIncluding(c),
          icon: Icons.format_list_numbered,
          enabled: tab.operation == RepoOperation.none,
        ),
      menuItem(
        'Reword message…',
        () => reword(c),
        icon: Icons.edit_note,
        enabled: tab.operation == RepoOperation.none,
      ),
      menuItem('Revert commit…', () => revert(c), icon: Icons.undo),
      if (branch != null || !isHead) ...[
        const PopupMenuDivider(),
        menuItem(
          'Reset ${branch ?? 'HEAD'} to this commit…',
          () => reset(c),
          icon: Icons.restore,
        ),
      ],
      const PopupMenuDivider(),
      menuItem(
        'Copy commit SHA',
        () => copyToClipboard(
          tab.app,
          c.sha,
          label: 'SHA ${c.sha.substring(0, 7)}',
        ),
        icon: Icons.tag,
        readOnly: true,
      ),
      menuItem(
        'Copy commit message',
        () => copyToClipboard(tab.app, c.subject, label: 'the commit message'),
        icon: Icons.notes,
        readOnly: true,
      ),
    ];
  }

  List<PopupMenuEntry<VoidCallback>> refMenu(GitRef ref) {
    final branch = tab.currentBranch ?? 'HEAD';
    switch (ref.type) {
      case RefType.localBranch:
        final target = tab.pushTarget(ref.name);
        return [
          if (!ref.isHead)
            menuItem(
              'Checkout ${ref.name}',
              () => checkoutRef(ref),
              icon: Icons.login,
            ),
          if (!ref.isHead && tab.worktreeOf(ref.name) == null)
            menuItem(
              'Check out in a new worktree…',
              () => checkOutInNewWorktree(ref),
              icon: Icons.create_new_folder_outlined,
            ),
          if (!ref.isHead) ...[
            menuItem(
              'Merge ${ref.name} into $branch…',
              () => merge(ref.name, ref.name),
              icon: Icons.merge,
            ),
            const PopupMenuDivider(),
            menuItem(
              'Rebase $branch onto ${ref.name}…',
              () => rebaseOnto(ref.name, ref.name),
              icon: Icons.low_priority,
            ),
            menuItem(
              'Interactive rebase $branch onto ${ref.name}…',
              () => interactiveRebaseOnto(ref.name, ref.name),
              icon: Icons.format_list_numbered,
              enabled: tab.operation == RepoOperation.none,
            ),
            if (tab.currentBranch != null) ...[
              menuItem(
                'Rebase ${ref.name} onto $branch…',
                () => rebaseBranchOntoCurrent(ref),
                icon: Icons.low_priority,
              ),
              menuItem(
                'Interactive rebase ${ref.name} onto $branch…',
                () => interactiveRebaseBranchOntoCurrent(ref),
                icon: Icons.format_list_numbered,
                enabled: tab.operation == RepoOperation.none,
              ),
            ],
          ],
          const PopupMenuDivider(),
          menuItem(
            'Create branch here…',
            () => createBranch(at: ref.name),
            icon: Icons.call_split,
          ),
          menuItem(
            'Rename…',
            () => renameBranch(ref),
            icon: Icons.drive_file_rename_outline,
          ),
          menuItem(
            'Set upstream…',
            () => setUpstream(ref),
            icon: Icons.cloud_outlined,
          ),
          const PopupMenuDivider(),
          menuItem(
            target == null ? 'Push' : 'Push to $target',
            () => push(ref.name),
            icon: Icons.upload,
          ),
          menuItem(
            target == null ? 'Force push…' : 'Force push to $target…',
            () => forcePush(ref.name),
            icon: Icons.warning_amber,
            danger: true,
          ),
          if (!ref.isHead) ...[
            const PopupMenuDivider(),
            menuItem(
              'Delete ${ref.name}…',
              () => deleteBranch(ref),
              icon: Icons.delete_outline,
              danger: true,
            ),
          ],
          const PopupMenuDivider(),
          menuItem(
            'Copy branch name',
            () => copyToClipboard(tab.app, ref.name),
            icon: Icons.copy,
            readOnly: true,
          ),
        ];
      case RefType.remoteBranch:
        return [
          menuItem(
            'Checkout ${ref.remoteBranchName}',
            () => checkoutRef(ref),
            icon: Icons.login,
          ),
          if (tab.currentBranch != ref.remoteBranchName &&
              tab.worktreeOf(ref.remoteBranchName) == null)
            menuItem(
              'Check out in a new worktree…',
              () => checkOutInNewWorktree(ref),
              icon: Icons.create_new_folder_outlined,
            ),
          menuItem(
            'Merge ${ref.name} into $branch…',
            () => merge(ref.name, ref.name),
            icon: Icons.merge,
          ),
          const PopupMenuDivider(),
          menuItem(
            'Rebase $branch onto ${ref.name}…',
            () => rebaseOnto(ref.name, ref.name),
            icon: Icons.low_priority,
          ),
          menuItem(
            'Interactive rebase $branch onto ${ref.name}…',
            () => interactiveRebaseOnto(ref.name, ref.name),
            icon: Icons.format_list_numbered,
            enabled: tab.operation == RepoOperation.none,
          ),
          const PopupMenuDivider(),
          menuItem(
            'Create branch here…',
            () => createBranch(at: ref.name),
            icon: Icons.call_split,
          ),
          const PopupMenuDivider(),
          menuItem(
            'Delete ${ref.name} on remote…',
            () => deleteBranch(ref),
            icon: Icons.delete_outline,
            danger: true,
          ),
          menuItem(
            'Copy branch name',
            () => copyToClipboard(tab.app, ref.name),
            icon: Icons.copy,
            readOnly: true,
          ),
        ];
      case RefType.tag:
        final remote = _defaultRemote(quiet: true);
        return [
          menuItem(
            'Checkout tag (detached)',
            () => checkoutDetached(ref.sha),
            icon: Icons.login,
          ),
          menuItem(
            'Create branch here…',
            () => createBranch(at: ref.sha),
            icon: Icons.call_split,
          ),
          const PopupMenuDivider(),
          menuItem(
            remote == null ? 'Push tag' : 'Push tag to $remote',
            () => pushTag(ref),
            icon: Icons.upload,
          ),
          menuItem(
            remote == null ? 'Force push tag…' : 'Force push tag to $remote…',
            () => forcePushTag(ref),
            icon: Icons.warning_amber,
            danger: true,
          ),
          const PopupMenuDivider(),
          menuItem(
            'Delete tag…',
            () => deleteTag(ref),
            icon: Icons.delete_outline,
            danger: true,
          ),
          menuItem(
            'Delete tag on remote…',
            () => deleteRemoteTag(ref),
            icon: Icons.cloud_off,
            danger: true,
          ),
        ];
      case RefType.stash:
      case RefType.head:
        return const [];
    }
  }

  /// Opens the worktree [w] in Gutter: a tab of its own, or its tab.
  Future<void> openWorktree(Worktree w) => tab.app.openRepo(w.path);

  List<PopupMenuEntry<VoidCallback>> worktreeMenu(Worktree w) {
    final here = p.equals(w.path, repo.path);
    final missing = w.prunable != null;
    return [
      if (!here)
        menuItem(
          'Open',
          () => openWorktree(w),
          icon: Icons.open_in_new,
          enabled: !missing,
        ),
      if (!missing) ...[
        if (!here) const PopupMenuDivider(),
        ...openWithItems(tab.app, w.path),
      ],
      const PopupMenuDivider(),
      menuItem(
        'Copy path',
        () => copyToClipboard(tab.app, w.path),
        icon: Icons.copy,
      ),
      if (!w.main) ...[
        const PopupMenuDivider(),
        if (missing)
          menuItem(
            'Prune',
            pruneWorktrees,
            icon: Icons.cleaning_services_outlined,
          )
        else ...[
          if (w.locked == null)
            menuItem('Lock…', () => lockWorktree(w), icon: Icons.lock_outline)
          else
            menuItem(
              'Unlock',
              () =>
                  tab.run('Unlock worktree', () => repo.unlockWorktree(w.path)),
              icon: Icons.lock_open,
            ),
          if (!here)
            menuItem(
              'Remove…',
              () => removeWorktree(w),
              icon: Icons.delete_outline,
              danger: true,
            ),
        ],
      ],
    ];
  }

  /// A folder for a new worktree of [branch]: beside the repository's,
  /// named after both ("gutter-feature-x"), and not taken.
  String _worktreeFolderFor(String branch) {
    final main = repo.mainWorktreePath ?? repo.path;
    final base = '$main-${branch.replaceAll(RegExp(r'[/\\\s]+'), '-')}';
    var folder = base;
    for (
      var i = 2;
      FileSystemEntity.typeSync(folder) != FileSystemEntityType.notFound;
      i++
    ) {
      folder = '$base-$i';
    }
    return folder;
  }

  String? _validateFolder(String folder) {
    if (folder.trim().isEmpty) return null;
    final dir = Directory(folder.trim());
    if (dir.existsSync() && dir.listSync().isNotEmpty) {
      return "That folder exists, and isn't empty";
    }
    return null;
  }

  /// Checks [ref] (a local branch, or a remote one: its local branch,
  /// created if need be) out in a worktree of its own, then opens it.
  Future<void> checkOutInNewWorktree(GitRef ref) async {
    final remote = ref.type == RefType.remoteBranch;
    final branch = remote ? ref.remoteBranchName : ref.name;
    final values = await promptFields(
      context,
      title: 'Check out $branch in a new worktree',
      fields: [FieldSpec('Folder', initial: _worktreeFolderFor(branch))],
      confirmLabel: 'Create worktree',
      validate: (v) => _validateFolder(v.first),
    );
    final folder = values?.first.trim() ?? '';
    if (folder.isEmpty) return;
    final hasLocal = tab.refs.any(
      (r) => r.type == RefType.localBranch && r.name == branch,
    );
    await _addWorktree(
      folder,
      branch,
      newBranchFrom: remote && !hasLocal ? ref.name : null,
    );
  }

  /// A new worktree: of an existing branch, or a new one from HEAD.
  Future<void> newWorktree() async {
    final values = await promptFields(
      context,
      title: 'New worktree',
      fields: const [
        FieldSpec('Branch', hint: 'An existing branch, or a new one from HEAD'),
        FieldSpec(
          'Folder',
          hint: 'Beside this one, named after the branch',
          optional: true,
        ),
      ],
      confirmLabel: 'Create worktree',
      validate: (v) => _validateFolder(v[1]),
    );
    if (values == null) return;
    final branch = values[0].trim();
    if (branch.isEmpty) return;
    if (tab.worktreeOf(branch) case final w?) return _offerWorktree(branch, w);
    final folder = values[1].trim().isEmpty
        ? _worktreeFolderFor(branch)
        : values[1].trim();
    final exists = tab.refs.any(
      (r) => r.type == RefType.localBranch && r.name == branch,
    );
    await _addWorktree(folder, branch, newBranchFrom: exists ? null : 'HEAD');
  }

  Future<void> _addWorktree(
    String folder,
    String branch, {
    String? newBranchFrom,
  }) async {
    final ok = await tab.run(
      'New worktree',
      () => repo.addWorktree(folder, branch, newBranchFrom: newBranchFrom),
    );
    if (ok) await tab.app.openRepo(folder);
  }

  /// Removes the worktree [w] and its folder, after asking; its changes,
  /// if any, only after asking again.
  Future<void> removeWorktree(Worktree w) async {
    final locked = w.locked;
    final ok = await confirm(
      context,
      title: 'Remove the worktree ${w.name}?',
      message: [
        'Its folder goes: ${w.path}.',
        if (w.branch != null) 'The branch ${w.branch} stays.',
        if (locked != null)
          '\nIt is locked${locked.isEmpty ? '' : ' ($locked)'}: removing '
              'unlocks it.',
      ].join(' '),
      confirmLabel: 'Remove',
      danger: true,
    );
    if (!ok) return;
    // Its tab, if open, goes first.
    tab.app.closeTabs([
      for (final t in tab.app.tabs)
        if (p.equals(t.repo.path, w.path)) t,
    ]);
    Future<void> remove({bool force = false}) async {
      if (locked != null) await repo.unlockWorktree(w.path);
      try {
        await repo.removeWorktree(w.path, force: force);
      } catch (_) {
        if (locked != null) {
          await repo.lockWorktree(w.path, reason: locked);
        }
        rethrow;
      }
    }

    var changes = false;
    final removed = await tab.run(
      'Remove worktree',
      remove,
      onError: (e) => changes =
          e is GitException && e.stderr.contains('modified or untracked'),
    );
    if (removed || !changes || !context.mounted) return;
    final force = await confirm(
      context,
      title: '${w.name} has changes',
      message:
          'It has uncommitted changes, or untracked files: removing it '
          'loses them.',
      confirmLabel: 'Remove anyway',
      danger: true,
    );
    if (force) {
      await tab.run('Remove worktree', () => remove(force: true));
    }
  }

  Future<void> lockWorktree(Worktree w) async {
    final reason = await promptText(
      context,
      title: 'Lock ${w.name}',
      label: 'Why',
      hint: 'On a removable disk, say: kept when its folder is away',
      optional: true,
      confirmLabel: 'Lock',
    );
    if (reason == null) return;
    await tab.run(
      'Lock worktree',
      () => repo.lockWorktree(w.path, reason: reason.trim()),
    );
  }

  /// Forgets the worktrees whose folders are gone.
  Future<void> pruneWorktrees() async {
    final gone = tab.worktrees.where((w) => w.prunable != null).length;
    await tab.run(
      'Prune worktrees',
      repo.pruneWorktrees,
      success: gone == 1 ? 'Pruned 1 worktree' : 'Pruned $gone worktrees',
    );
  }

  List<PopupMenuEntry<VoidCallback>> stashMenu(StashEntry s) => [
    menuItem(
      'Apply stash',
      () => tab.applyStash(s, pop: false),
      icon: Icons.unarchive_outlined,
    ),
    menuItem('Pop stash', () => popStash(s.index), icon: Icons.outbox),
    const PopupMenuDivider(),
    menuItem(
      'Delete stash…',
      () => dropStash(s),
      icon: Icons.delete_outline,
      danger: true,
    ),
  ];
}

/// Label chip for a ref kind.
Color refColor(RefType t) => switch (t) {
  RefType.localBranch => AppColors.localBranch,
  RefType.remoteBranch => AppColors.remoteBranch,
  RefType.tag => AppColors.tag,
  _ => AppColors.textDim,
};
