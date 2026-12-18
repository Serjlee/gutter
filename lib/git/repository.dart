import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'git_errors.dart';
import 'git_runner.dart';
import 'models.dart';
import 'natural_sort.dart';
import 'parsers/diff_parser.dart';
import 'parsers/log_parser.dart';
import 'parsers/refs_parser.dart';
import 'parsers/status_parser.dart';
import 'parsers/worktree_parser.dart';
import 'rebase_plan.dart';

enum ResetMode { soft, mixed, hard }

/// Where HEAD was when an action was confirmed: its branch (null when
/// detached) and commit.
typedef HeadState = ({String? branch, String? sha});

/// HEAD moved between an action's confirmation and its run (another branch
/// checked out, outside Gutter say): the action was refused, so it doesn't
/// land on a branch nobody confirmed.
class HeadMovedException implements Exception {
  HeadMovedException(this.expected, this.actual);
  final HeadState expected;
  final HeadState actual;

  static String _name(HeadState h) =>
      h.branch ??
      (h.sha == null
          ? 'no commit'
          : 'a detached HEAD (${h.sha!.substring(0, 7)})');

  @override
  String toString() => expected.branch == actual.branch
      ? '${_name(expected)} changed meanwhile (it is now at '
            '${actual.sha?.substring(0, 7)}): nothing was done. Try again.'
      : 'HEAD is on ${_name(actual)} now, not ${_name(expected)}: nothing '
            'was done. Try again from there.';
}

enum PullMode { ffOnly, merge, rebase }

enum MergeMode { auto, noFastForward, fastForwardOnly, squash }

/// High level git API for one repository working tree.
class Repository {
  Repository(this.path, {GitRunner? runner}) : git = runner ?? GitRunner();

  /// Absolute path to the working tree root.
  final String path;
  final GitRunner git;

  /// Every git command run for this repository.
  final commands = CommandLog();
  final _mutex = Mutex();
  String? _gitDir;

  String get name => p.basename(path);

  /// For a linked worktree, the working tree of the repository it belongs
  /// to (its main one); null otherwise.
  late final String? mainWorktreePath = mainWorktreeOf(path);

  /// For the linked worktree at [path], the working tree of the repository
  /// it belongs to (its main one); null otherwise. Read from its `.git`
  /// file, which points into the main git folder: no git needed.
  static String? mainWorktreeOf(String path) {
    try {
      final dotGit = File(p.join(path, '.git'));
      if (!dotGit.existsSync()) return null;
      final line = dotGit.readAsStringSync().trim();
      if (!line.startsWith('gitdir:')) return null;
      var gitDir = line.substring(7).trim();
      if (!p.isAbsolute(gitDir)) gitDir = p.join(path, gitDir);
      final commondir = File(p.join(gitDir, 'commondir'));
      if (!commondir.existsSync()) return null; // a submodule, say
      var common = commondir.readAsStringSync().trim();
      if (!p.isAbsolute(common)) common = p.join(gitDir, common);
      common = p.normalize(common);
      return p.basename(common) == '.git' ? p.dirname(common) : common;
    } on FileSystemException {
      return null;
    }
  }

  /// Returns the worktree root containing [dir], or null if not a repo.
  static Future<String?> findRoot(String dir, {GitRunner? runner}) async =>
      (await probe(dir, runner: runner)).root;

  /// The repository root containing [dir], or why there is none: not a
  /// repository, or git couldn't run there (see [explainGitFailure]).
  static Future<({String? root, String? error})> probe(
    String dir, {
    GitRunner? runner,
  }) async {
    final r = runner ?? GitRunner();
    try {
      final res = await r.run(
        ['rev-parse', '--show-toplevel'],
        cwd: dir,
        allowFailure: true,
      );
      final out = res.stdout.trim();
      if (res.ok && out.isNotEmpty) {
        return (root: p.normalize(out), error: null);
      }
      return (
        root: null,
        error: explainGitFailure(res.stderr, gitPath: r.gitPath),
      );
    } on ProcessException catch (e) {
      return (
        root: null,
        error:
            'Couldn\'t run git at ${r.gitPath} (${e.message}). Install git, '
            'or set its path in the home tab settings.',
      );
    }
  }

  static Future<void> init(String dir, {GitRunner? runner}) async {
    await Directory(dir).create(recursive: true);
    await (runner ?? GitRunner()).run(['init'], cwd: dir);
  }

  static Future<void> clone(String url, String dir, {GitRunner? runner}) async {
    final r = runner ?? GitRunner();
    final parent = p.dirname(dir);
    await Directory(parent).create(recursive: true);
    await GitRunner.network.run(
      () async => r.run(
        ['clone', '--progress', url, dir],
        cwd: parent,
        env: await r.sshEnvironment(parent),
      ),
    );
  }

  Future<GitResult> _run(
    List<String> args, {
    List<int>? stdin,
    Map<String, String>? env,
    bool allowFailure = false,
  }) => git.run(
    args,
    cwd: path,
    stdin: stdin,
    env: env,
    allowFailure: allowFailure,
    log: commands,
  );

  Future<String> _out(List<String> args) async => (await _run(args)).stdout;

  /// Serializes mutating commands.
  Future<T> _mutate<T>(Future<T> Function() body) => _mutex.run(body);

  Future<GitResult> _net(List<String> args) => GitRunner.network.run(
    () => _mutate(
      () async =>
          _run(args, env: await git.sshEnvironment(path, log: commands)),
    ),
  );

  Future<String> gitDir() async {
    return _gitDir ??= p.normalize(
      (await _out(['rev-parse', '--absolute-git-dir'])).trim(),
    );
  }

  /// The git folder all worktrees share (refs, objects, config): the
  /// same as [gitDir] but in a worktree added to the repository.
  Future<String> commonDir() async {
    final out = (await _out(['rev-parse', '--git-common-dir'])).trim();
    return p.normalize(p.isAbsolute(out) ? out : p.join(path, out));
  }

  /// The repository's working trees, its own first.
  Future<List<Worktree>> worktrees() async =>
      parseWorktrees(await _out(['worktree', 'list', '--porcelain']));

  /// Adds a worktree at [folder] with [branch] checked out: an existing
  /// local branch, or, given [newBranchFrom], a new one starting there (a
  /// remote branch's, tracking it).
  Future<void> addWorktree(
    String folder,
    String branch, {
    String? newBranchFrom,
  }) => _mutate(
    () => _run([
      'worktree',
      'add',
      if (newBranchFrom != null) ...[
        '-b',
        branch,
        folder,
        newBranchFrom,
      ] else ...[
        folder,
        branch,
      ],
    ]),
  );

  /// Removes the worktree at [folder] (and its folder). Git refuses one
  /// with changes unless [force], and a locked one: [force] unlocks it.
  Future<void> removeWorktree(String folder, {bool force = false}) =>
      _mutate(() async {
        if (force) {
          await _run(['worktree', 'unlock', folder], allowFailure: true);
        }
        await _run(['worktree', 'remove', if (force) '--force', folder]);
      });

  /// Forgets the worktrees whose folders are gone.
  Future<void> pruneWorktrees() => _mutate(() => _run(['worktree', 'prune']));

  Future<void> lockWorktree(String folder, {String reason = ''}) => _mutate(
    () => _run([
      'worktree',
      'lock',
      if (reason.isNotEmpty) ...['--reason', reason],
      folder,
    ]),
  );

  Future<void> unlockWorktree(String folder) =>
      _mutate(() => _run(['worktree', 'unlock', folder]));

  /// Writes git's commit-graph cache if the repository has none. It makes
  /// history walks (and so graph loading) several times faster on large
  /// repositories; git itself maintains it during gc/maintenance, but fresh
  /// clones start without one. Returns true if a graph was written.
  Future<bool> ensureCommitGraph() async {
    final info = (await _out(['rev-parse', '--git-path', 'objects/info']))
        .trim();
    final dir = p.isAbsolute(info) ? info : p.join(path, info);
    if (File(p.join(dir, 'commit-graph')).existsSync() ||
        Directory(p.join(dir, 'commit-graphs')).existsSync()) {
      return false;
    }
    final res = await _run([
      'commit-graph',
      'write',
      '--reachable',
    ], allowFailure: true);
    return res.ok;
  }

  // ---------------------------------------------------------------- reads

  /// Commits of all refs (except stash), newest first in date order.
  Future<List<Commit>> log({int maxCount = 20000}) async {
    final bytes = await logBytes(maxCount: maxCount);
    if (bytes.length < 256 * 1024) return parseLog(bytes);
    return Isolate.run(() => parseLog(bytes));
  }

  /// Raw output for [parseLog]; lets callers parse (and lay out) in an
  /// isolate of their own.
  /// [maxCount] 0 loads the whole history.
  Future<Uint8List> logBytes({int maxCount = 20000}) async {
    final res = await _run([
      'log',
      '--exclude=refs/stash',
      '--all',
      '--date-order',
      '-z',
      '--format=$logFormat',
      if (maxCount > 0) ...['-n', '$maxCount'],
    ], allowFailure: true);
    if (!res.ok) {
      // Empty repository (no commits yet).
      if (res.stderr.contains('does not have any commits') ||
          res.stderr.contains('bad default revision') ||
          res.stderr.contains('unknown revision')) {
        return Uint8List(0);
      }
      throw GitException.fromResult(res);
    }
    return res.stdoutBytes;
  }

  Future<List<GitRef>> refs() async {
    final out = await _out(['for-each-ref', '--format=$refsFormat']);
    return parseRefs(out);
  }

  Future<WorkingTreeStatus> status() async {
    final out = await _out([
      'status',
      '--porcelain=v2',
      '-z',
      '--branch',
      '--untracked-files=all',
    ]);
    return parseStatus(out);
  }

  Future<List<StashEntry>> stashes() async {
    final res = await _run([
      'stash',
      'list',
      '-z',
      '--format=%H%x00%P%x00%ct%x00%an%x00%ae%x00%gs',
    ], allowFailure: true);
    if (!res.ok) return const [];
    final f = res.stdout.split('\x00');
    final out = <StashEntry>[];
    for (var i = 0; i + 6 <= f.length; i += 6) {
      final sha = f[i].trim();
      if (sha.isEmpty) continue;
      out.add(
        StashEntry(
          index: out.length,
          sha: sha,
          parents: f[i + 1].isEmpty ? const [] : f[i + 1].split(' '),
          time: int.tryParse(f[i + 2]) ?? 0,
          authorName: f[i + 3],
          authorEmail: f[i + 4],
          message: f[i + 5],
        ),
      );
    }
    return out;
  }

  Future<List<RemoteInfo>> remotes() async {
    final out = await _out(['remote', '-v']);
    final map = <String, RemoteInfo>{};
    for (final line in const LineSplitter().convert(out)) {
      final m = RegExp(r'^(\S+)\s+(\S+)\s+\((fetch|push)\)$').firstMatch(line);
      if (m == null) continue;
      final name = m.group(1)!;
      final url = m.group(2)!;
      final existing = map[name];
      if (m.group(3) == 'fetch') {
        map[name] = RemoteInfo(
          name: name,
          fetchUrl: url,
          pushUrl: existing?.pushUrl,
        );
      } else {
        map[name] = RemoteInfo(
          name: name,
          fetchUrl: existing?.fetchUrl ?? url,
          pushUrl: url,
        );
      }
    }
    return map.values.toList();
  }

  /// The operation git is currently in the middle of, if any.
  Future<RepoOperation> operation() async {
    final dir = await gitDir();
    bool exists(String f) =>
        FileSystemEntity.typeSync(p.join(dir, f)) !=
        FileSystemEntityType.notFound;
    if (exists('rebase-merge') || exists('rebase-apply')) {
      return RepoOperation.rebase;
    }
    if (exists('MERGE_HEAD')) return RepoOperation.merge;
    if (exists('CHERRY_PICK_HEAD')) return RepoOperation.cherryPick;
    if (exists('REVERT_HEAD')) return RepoOperation.revert;
    if (exists('BISECT_LOG')) return RepoOperation.bisect;
    return RepoOperation.none;
  }

  /// Short description of a stopped rebase (e.g. "3/7").
  Future<String?> rebaseProgress() async {
    final dir = await gitDir();
    for (final d in ['rebase-merge', 'rebase-apply']) {
      final base = p.join(dir, d);
      final next = File(p.join(base, d == 'rebase-merge' ? 'msgnum' : 'next'));
      final last = File(p.join(base, d == 'rebase-merge' ? 'end' : 'last'));
      if (next.existsSync() && last.existsSync()) {
        return '${next.readAsStringSync().trim()}/${last.readAsStringSync().trim()}';
      }
    }
    return null;
  }

  Future<String?> headSha() async {
    final res = await _run([
      'rev-parse',
      '--verify',
      '-q',
      'HEAD',
    ], allowFailure: true);
    return res.ok ? res.stdout.trim() : null;
  }

  Future<CommitDetails> commitDetails(String sha) async {
    final out = await _out([
      'log',
      '-1',
      '--no-walk',
      '--format=$detailsFormat',
      sha,
    ]);
    return parseCommitDetails(out);
  }

  /// Files changed by a commit (compared to its first parent).
  Future<List<FileChange>> commitFiles(Commit commit) async {
    if (commit.parents.isEmpty) {
      return parseNameStatus(
        await _out([
          'diff-tree',
          '-r',
          '-z',
          '--no-commit-id',
          '--name-status',
          '-M',
          '--root',
          commit.sha,
        ]),
      );
    }
    return parseNameStatus(
      await _out([
        'diff',
        '-z',
        '--name-status',
        '-M',
        commit.parents.first,
        commit.sha,
      ]),
    );
  }

  static const _emptyTree = '4b825dc642cb6eb9a060e54bf8d69288fbee4904';

  /// What [stash] changed: its tracked changes (against the commit it was
  /// made on), then the untracked files it holds, as added.
  Future<List<FileChange>> stashFiles(StashEntry stash) async {
    final tracked = parseNameStatus(
      await _out([
        'diff',
        '-z',
        '--name-status',
        '-M',
        stash.parents.first,
        stash.sha,
      ]),
    );
    if (stash.parents.length < 3) return tracked;
    final untracked = stash.parents[2];
    final names = (await _out([
      'ls-tree',
      '-r',
      '-z',
      '--name-only',
      untracked,
    ])).split('\x00').where((n) => n.isNotEmpty);
    return [
      ...tracked,
      for (final n in names)
        FileChange(path: n, kind: ChangeKind.added, source: untracked),
    ];
  }

  Future<FileDiff?> commitFileDiff(
    Commit commit,
    FileChange file, {
    int context = 3,
  }) async {
    final source = file.source;
    final base = source != null || commit.parents.isEmpty
        ? _emptyTree
        : commit.parents.first;
    final paths = [if (file.oldPath != null) file.oldPath!, file.path];
    final out = await _out([
      'diff',
      '-M',
      '-U$context',
      base,
      source ?? commit.sha,
      '--',
      ...paths,
    ]);
    final diffs = parseDiff(out);
    return diffs.isEmpty ? null : diffs.first;
  }

  /// Diff of a working tree file: staged (index vs HEAD) or unstaged
  /// (worktree vs index). Untracked files are diffed against /dev/null.
  Future<FileDiff?> workingDiff(
    StatusEntry entry, {
    required bool staged,
    int context = 3,
  }) async {
    GitResult res;
    if (!staged && entry.isUntracked) {
      res = await _run([
        'diff',
        '--no-index',
        '-U$context',
        '--',
        '/dev/null',
        entry.path,
      ], allowFailure: true); // exits 1 when files differ
    } else {
      res = await _run([
        'diff',
        if (staged) '--cached',
        '-M',
        '-U$context',
        '--',
        if (entry.oldPath != null && staged) entry.oldPath!,
        entry.path,
      ], allowFailure: true);
    }
    if (res.exitCode > 1) {
      throw GitException.fromResult(res);
    }
    final diffs = parseDiff(res.stdout);
    return diffs.isEmpty ? null : diffs.first;
  }

  /// Contents of [filePath] at [rev]; null [rev] reads the working tree.
  Future<Uint8List?> fileContent(String? rev, String filePath) async {
    if (rev == null) {
      final f = File(p.join(path, filePath));
      if (!f.existsSync()) return null;
      return f.readAsBytes();
    }
    final res = await _run(['show', '$rev:$filePath'], allowFailure: true);
    return res.ok ? res.stdoutBytes : null;
  }

  /// Commits in `base..HEAD` for interactive rebase, oldest first, with
  /// full messages. A null [base] means from the root commit.
  Future<List<RebaseStep>> rebaseCandidates(String? base) async {
    final out = await _out([
      'log',
      '--reverse',
      '--topo-order',
      '--no-merges',
      '-z',
      '--format=%H%x00%s%x00%B',
      base == null ? 'HEAD' : '$base..HEAD',
    ]);
    final f = out.split('\x00');
    final steps = <RebaseStep>[];
    for (var i = 0; i + 3 <= f.length; i += 3) {
      final sha = f[i].trim();
      if (sha.isEmpty) continue;
      steps.add(
        RebaseStep(sha: sha, subject: f[i + 1], message: f[i + 2].trimRight()),
      );
    }
    return steps;
  }

  Future<bool> rangeHasMerges(String? base) async {
    final out = await _out([
      'rev-list',
      '--merges',
      '-n',
      '1',
      base == null ? 'HEAD' : '$base..HEAD',
    ]);
    return out.trim().isNotEmpty;
  }

  Future<String> lastCommitMessage() async =>
      (await _out(['log', '-1', '--format=%B'])).trimRight();

  Future<String?> configValue(String key) async {
    final res = await _run(['config', '--get', key], allowFailure: true);
    return res.ok ? res.stdout.trim() : null;
  }

  // -------------------------------------------------------------- staging

  Future<void> stage(List<String> paths) => _mutate(() async {
    if (paths.isEmpty) return;
    await _run(['add', '-A', '--', ...paths]);
  });

  Future<void> stageAll() => _mutate(() => _run(['add', '-A']));

  Future<void> unstage(List<String> paths) => _mutate(() async {
    if (paths.isEmpty) return;
    if (await headSha() == null) {
      await _run(['rm', '--cached', '-r', '-q', '--', ...paths]);
    } else {
      await _run(['reset', '-q', 'HEAD', '--', ...paths]);
    }
  });

  Future<void> unstageAll() => _mutate(() async {
    if (await headSha() == null) {
      await _run(['rm', '--cached', '-r', '-q', '.']);
    } else {
      await _run(['reset', '-q', 'HEAD']);
    }
  });

  /// Discards worktree changes of [entries] (deleting untracked files).
  Future<void> discard(List<StatusEntry> entries) => _mutate(() async {
    final tracked = entries
        .where((e) => !e.isUntracked)
        .map((e) => e.path)
        .toList();
    final untracked = entries
        .where((e) => e.isUntracked)
        .map((e) => e.path)
        .toList();
    if (tracked.isNotEmpty) {
      await _run(['checkout', '--', ...tracked]);
    }
    for (final u in untracked) {
      final f = File(p.join(path, u));
      if (f.existsSync()) await f.delete();
    }
  });

  /// Discards all staged and unstaged changes to tracked files (untracked
  /// files are left alone).
  Future<void> discardTracked() =>
      _mutate(() => _run(['reset', '--hard', 'HEAD']));

  /// Mark an untracked file as intent-to-add so its hunks can be staged.
  Future<void> intentToAdd(String filePath) =>
      _mutate(() => _run(['add', '-N', '--', filePath]));

  Future<void> applyPatch(
    String patch, {
    bool cached = true,
    bool reverse = false,
  }) => _mutate(
    () => _run([
      'apply',
      if (cached) '--cached',
      if (reverse) '--reverse',
      '--recount',
      '--unidiff-zero',
      '--whitespace=nowarn',
      '-',
    ], stdin: utf8.encode(patch)),
  );

  Future<void> commit(String message, {bool amend = false}) => _mutate(
    () => _run([
      'commit',
      if (amend) '--amend',
      '--cleanup=strip',
      '-F',
      '-',
    ], stdin: utf8.encode(message)),
  );

  // ------------------------------------------------------------- branches

  Future<void> checkout(String ref) => _mutate(() => _run(['checkout', ref]));

  /// Checks out a remote branch, creating/using a local tracking branch.
  /// Checks out the local branch for [remoteRef], creating a tracking
  /// branch if there is none, and fast-forwards it to the remote commit
  /// when it is behind. A local branch that is ahead or has diverged is
  /// only checked out: updating it would drop its own commits.
  Future<RemoteCheckout> checkoutRemote(
    GitRef remoteRef,
    List<GitRef> allRefs,
  ) => _mutate(() async {
    final local = remoteRef.remoteBranchName;
    final localRef = allRefs
        .where((r) => r.type == RefType.localBranch && r.name == local)
        .firstOrNull;
    if (localRef == null) {
      await _run(['checkout', '-b', local, '--track', remoteRef.name]);
      return RemoteCheckout.created;
    }
    await _run(['checkout', local]);
    if (localRef.sha == remoteRef.sha) return RemoteCheckout.upToDate;
    if (await _isAncestor(localRef.sha, remoteRef.sha)) {
      await _run(['merge', '--ff-only', remoteRef.sha]);
      return RemoteCheckout.fastForwarded;
    }
    return await _isAncestor(remoteRef.sha, localRef.sha)
        ? RemoteCheckout.ahead
        : RemoteCheckout.diverged;
  });

  /// How many commits [of] has that [base] doesn't (`base..of`).
  Future<int> countAhead(String base, String of) async =>
      int.parse((await _out(['rev-list', '--count', '$base..$of'])).trim());

  /// Points the current branch (and the working tree) at [sha], like a
  /// hard reset, but stashes uncommitted changes (untracked files too) as
  /// [stashMessage] first. Returns whether anything was stashed.
  Future<bool> resetHardStashingWork(
    String sha, {
    required String stashMessage,
  }) => _mutate(() async {
    final dirty = (await _out(['status', '--porcelain'])).trim().isNotEmpty;
    if (dirty) {
      await _run(['stash', 'push', '--include-untracked', '-m', stashMessage]);
    }
    await _run(['reset', '--hard', sha]);
    return dirty;
  });

  Future<bool> _isAncestor(String ancestor, String of) async {
    final res = await _run([
      'merge-base',
      '--is-ancestor',
      ancestor,
      of,
    ], allowFailure: true);
    if (res.exitCode > 1) {
      throw GitException.fromResult(res);
    }
    return res.exitCode == 0;
  }

  Future<void> createBranch(
    String name, {
    String? startPoint,
    bool checkout = true,
  }) => _mutate(
    () => checkout
        ? _run(['checkout', '-b', name, ?startPoint])
        : _run(['branch', name, ?startPoint]),
  );

  Future<void> deleteBranch(String name, {bool force = false}) =>
      _mutate(() => _run(['branch', force ? '-D' : '-d', name]));

  /// Deletes local [names] in one go (`-D`: callers checked they're safe
  /// to lose, see [cleanupCandidates]).
  Future<void> deleteBranches(List<String> names) =>
      _mutate(() => _run(['branch', '-D', '--', ...names]));

  /// The branch origin has as its default (its HEAD), when the clone
  /// knows it: `develop` or `trunk` where it isn't main or master.
  Future<String?> defaultBranch() async {
    final head = await _run([
      'symbolic-ref',
      '-q',
      '--short',
      'refs/remotes/origin/HEAD',
    ], allowFailure: true);
    final name = head.stdout.trim();
    if (!head.ok || !name.startsWith('origin/')) return null;
    return name.substring('origin/'.length);
  }

  /// The repository's main line: the default remote's HEAD, else a
  /// main/master (remote first), else HEAD.
  Future<String> mainBranch() async {
    final remoteHead = await _run([
      'symbolic-ref',
      '-q',
      '--short',
      'refs/remotes/origin/HEAD',
    ], allowFailure: true);
    if (remoteHead.ok && remoteHead.stdout.trim().isNotEmpty) {
      return remoteHead.stdout.trim();
    }
    for (final ref in [
      'refs/remotes/origin/main',
      'refs/remotes/origin/master',
      'refs/heads/main',
      'refs/heads/master',
    ]) {
      final r = await _run([
        'rev-parse',
        '--verify',
        '-q',
        ref,
      ], allowFailure: true);
      if (r.ok) return ref.replaceFirst(RegExp(r'^refs/(remotes|heads)/'), '');
    }
    return 'HEAD';
  }

  /// Local branches that can go: those merged into [mainBranch], and those
  /// whose remote branch is gone (often squash-merged, but they may hold
  /// commits found nowhere else). Never the checked-out branch, local
  /// main/master or the main line's own branch, or one checked out in
  /// another worktree.
  Future<BranchCleanup> cleanupCandidates() async {
    final base = await mainBranch();
    List<String> fields(String line) => line.split('\x00');
    const format =
        '%(refname:short)%00%(upstream:track)%00%(committerdate:unix)%00%(HEAD)';
    final merged = {
      for (final l in (await _out([
        'for-each-ref',
        '--merged=$base',
        '--format=%(refname:short)',
        'refs/heads/',
      ])).split('\n'))
        if (l.trim().isNotEmpty) l.trim(),
    };
    final worktrees = {for (final w in await this.worktrees()) ?w.branch};
    final keep = {'main', 'master', base.split('/').last};
    final mergedOut = <CleanupBranch>[];
    final goneOut = <CleanupBranch>[];
    for (final line in (await _out([
      'for-each-ref',
      '--format=$format',
      'refs/heads/',
    ])).split('\n')) {
      if (line.trim().isEmpty) continue;
      final f = fields(line);
      final name = f[0];
      if (f[3] == '*' || keep.contains(name) || worktrees.contains(name)) {
        continue;
      }
      final b = CleanupBranch(
        name: name,
        date: DateTime.fromMillisecondsSinceEpoch(
          (int.tryParse(f[2]) ?? 0) * 1000,
        ),
      );
      if (merged.contains(name)) {
        mergedOut.add(b);
      } else if (f[1] == '[gone]') {
        goneOut.add(b);
      }
    }
    int byName(CleanupBranch a, CleanupBranch b) =>
        compareNatural(a.name, b.name);
    return BranchCleanup(
      base: base,
      merged: mergedOut..sort(byName),
      gone: goneOut..sort(byName),
    );
  }

  Future<void> renameBranch(String from, String to) =>
      _mutate(() => _run(['branch', '-m', from, to]));

  Future<void> setUpstream(String branch, String upstream) =>
      _mutate(() => _run(['branch', '--set-upstream-to=$upstream', branch]));

  Future<void> deleteRemoteBranch(String remote, String branch) =>
      _net(['push', remote, '--delete', branch]);

  Future<void> createTag(String name, String sha, {String? message}) => _mutate(
    () => _run([
      'tag',
      if (message != null && message.trim().isNotEmpty) ...[
        '-a',
        '-m',
        message,
      ],
      name,
      sha,
    ]),
  );

  Future<void> deleteTag(String name) =>
      _mutate(() => _run(['tag', '-d', name]));

  Future<void> pushTag(String remote, String name, {bool force = false}) =>
      _net(['push', if (force) '--force', remote, 'refs/tags/$name']);

  Future<void> deleteRemoteTag(String remote, String name) =>
      _net(['push', remote, '--delete', 'refs/tags/$name']);

  // ------------------------------------------------------ history editing

  /// Merges [ref] into HEAD; given [expect], only if HEAD is still there.
  Future<void> merge(
    String ref, {
    MergeMode mode = MergeMode.auto,
    HeadState? expect,
  }) => _mutate(() async {
    await _expectHead(expect);
    await _run([
      'merge',
      '--no-edit',
      switch (mode) {
        MergeMode.auto => '--ff',
        MergeMode.noFastForward => '--no-ff',
        MergeMode.fastForwardOnly => '--ff-only',
        MergeMode.squash => '--squash',
      },
      ref,
    ]);
  });

  /// Rebases HEAD onto [onto]; given [expect], only if HEAD is still there.
  Future<void> rebase(String onto, {HeadState? expect}) => _mutate(() async {
    await _expectHead(expect);
    await _run(['rebase', onto]);
  });

  /// Checks out [branch] and rebases it onto [onto] (`git rebase onto
  /// branch`); given [expect], only if HEAD is still there.
  Future<void> rebaseBranch(
    String branch, {
    required String onto,
    HeadState? expect,
  }) => _mutate(() async {
    await _expectHead(expect);
    await _run(['rebase', onto, branch]);
  });

  /// Where HEAD is: its branch (null when detached) and commit.
  Future<HeadState> head() async {
    final branch = await _run([
      'symbolic-ref',
      '-q',
      '--short',
      'HEAD',
    ], allowFailure: true);
    return (
      branch: branch.ok ? branch.stdout.trim() : null,
      sha: await headSha(),
    );
  }

  /// Throws [HeadMovedException] unless HEAD is still at [expect].
  Future<void> _expectHead(HeadState? expect) async {
    if (expect == null) return;
    final now = await head();
    if (now != expect) throw HeadMovedException(expect, now);
  }

  /// Runs an interactive rebase of `base..HEAD` using [plan]; given
  /// [expect], only if HEAD is still there.
  Future<void> rebaseInteractive(
    String? base,
    RebasePlan plan, {
    HeadState? expect,
  }) => _mutate(() async {
    await _expectHead(expect);
    final dir = Directory(p.join(await gitDir(), 'gutter-rebase'));
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    var n = 0;
    final todo = plan.buildTodo((message) {
      final f = File(p.join(dir.path, 'msg-${n++}.txt'));
      f.writeAsStringSync(message.endsWith('\n') ? message : '$message\n');
      return f.path;
    });
    final todoFile = File(p.join(dir.path, 'todo.txt'))
      ..writeAsStringSync(todo);
    await _run(
      [
        '-c',
        'rebase.missingCommitsCheck=ignore',
        '-c',
        'rebase.abbreviateCommands=false',
        '-c',
        'rebase.autoSquash=false',
        'rebase',
        '-i',
        base ?? '--root',
      ],
      env: {'GIT_SEQUENCE_EDITOR': 'cp ${shellQuote(todoFile.path)}'},
    );
  });

  /// Whether [sha] is in HEAD's history, so [reword] can change it.
  Future<bool> inHeadHistory(String sha) => _isAncestor(sha, 'HEAD');

  /// Whether [sha] is in the history of HEAD's upstream (false without
  /// one).
  Future<bool> inUpstream(String sha) async =>
      (await _run([
        'merge-base',
        '--is-ancestor',
        sha,
        '@{upstream}',
      ], allowFailure: true)).exitCode ==
      0;

  /// Gives [sha] (in HEAD's history) the message [message], and recreates
  /// the commits after it up to HEAD on top. Only messages change: trees,
  /// authors and merges stay, so nothing can conflict, and the index and
  /// working tree aren't touched. Returns the reworded commit's new sha.
  Future<String> reword(String sha, String message) => _mutate(() async {
    final head = (await _out(['rev-parse', 'HEAD'])).trim();
    final target = (await _out(['rev-parse', '$sha^{commit}'])).trim();
    if (!await _isAncestor(target, head)) {
      throw GitException(
        ['reword', sha],
        1,
        'error: $sha isn\'t in the history of HEAD',
      );
    }
    // Oldest first, parents before children.
    final after = (await _out([
      'rev-list',
      '--topo-order',
      '--reverse',
      '--ancestry-path',
      '$target..$head',
    ])).split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty);
    final rewritten = <String, String>{};
    rewritten[target] = await _recommit(target, rewritten, message: message);
    for (final c in after) {
      rewritten[c] = await _recommit(c, rewritten);
    }
    // Moves the checked-out branch (or a detached HEAD), unless something
    // else moved it meanwhile.
    await _run([
      'update-ref',
      '-m',
      'reword: ${message.split('\n').first}',
      'HEAD',
      rewritten[head]!,
      head,
    ]);
    return rewritten[target]!;
  });

  /// Recreates commit [sha] with its parents mapped through [rewritten]
  /// and, when given, a new [message].
  Future<String> _recommit(
    String sha,
    Map<String, String> rewritten, {
    String? message,
  }) async {
    final raw = await _out(['cat-file', 'commit', sha]);
    final split = raw.indexOf('\n\n');
    final headers = (split < 0 ? raw : raw.substring(0, split)).split('\n');
    String? tree;
    final parents = <String>[];
    var env = <String, String>{};
    for (final h in headers) {
      if (h.startsWith('tree ')) tree = h.substring(5);
      if (h.startsWith('parent ')) parents.add(h.substring(7));
      if (h.startsWith('author ')) {
        final m = RegExp(r'^author (.*) <(.*)> (\d+ [+-]\d{4})$').firstMatch(h);
        if (m != null) {
          env = {
            'GIT_AUTHOR_NAME': m.group(1)!,
            'GIT_AUTHOR_EMAIL': m.group(2)!,
            'GIT_AUTHOR_DATE': m.group(3)!,
          };
        }
      }
    }
    final text = message == null
        ? (split < 0 ? '' : raw.substring(split + 2))
        : '${message.trim()}\n';
    final res = await _run(
      [
        'commit-tree',
        tree!,
        for (final p in parents) ...['-p', rewritten[p] ?? p],
      ],
      env: env,
      stdin: utf8.encode(text),
    );
    return res.stdout.trim();
  }

  /// Removes temp files from a finished interactive rebase.
  Future<void> cleanupRebaseFiles() async {
    final dir = Directory(p.join(await gitDir(), 'gutter-rebase'));
    if (dir.existsSync() && await operation() != RepoOperation.rebase) {
      dir.deleteSync(recursive: true);
    }
  }

  Future<void> cherryPick(Commit c) => _mutate(
    () => _run([
      'cherry-pick',
      if (c.isMerge) ...['-m', '1'],
      c.sha,
    ]),
  );

  /// Cherry-picks [commits] (oldest first) in one sequence; on a conflict
  /// git stops and the rest follow `cherry-pick --continue`.
  Future<void> cherryPickAll(List<Commit> commits) => _mutate(
    () => _run([
      'cherry-pick',
      if (commits.any((c) => c.isMerge)) ...['-m', '1'],
      for (final c in commits) c.sha,
    ]),
  );

  Future<void> revert(Commit c) => _mutate(
    () => _run([
      'revert',
      '--no-edit',
      if (c.isMerge) ...['-m', '1'],
      c.sha,
    ]),
  );

  /// Resets HEAD to [sha]; given [expect], only if HEAD is still there.
  Future<void> reset(String sha, ResetMode mode, {HeadState? expect}) =>
      _mutate(() async {
        await _expectHead(expect);
        await _run(['reset', '--${mode.name}', sha]);
      });

  Future<void> continueOperation(RepoOperation op) =>
      _mutate(() => _run([op.command, '--continue']));

  Future<void> abortOperation(RepoOperation op) =>
      _mutate(() => _run([op.command, '--abort']));

  Future<void> skipOperation(RepoOperation op) =>
      _mutate(() => _run([op.command, '--skip']));

  /// Resolves a conflicted file with one side and stages it. When that side
  /// deleted the file, resolving means deleting it.
  Future<void> resolveWith(String filePath, {required bool ours}) =>
      _mutate(() async {
        final stages = await _conflictStages(filePath);
        if (!stages.contains(ours ? 2 : 3)) {
          await _run(['rm', '--quiet', '--', filePath]);
          return;
        }
        await _run(['checkout', ours ? '--ours' : '--theirs', '--', filePath]);
        await _run(['add', '--', filePath]);
      });

  /// Which versions of a conflicted file git has: 1 common ancestor,
  /// 2 current ("ours"), 3 incoming ("theirs").
  Future<Set<int>> _conflictStages(String filePath) async {
    final out = await _out(['ls-files', '-u', '-z', '--', filePath]);
    return {
      for (final e in out.split('\x00'))
        if (e.isNotEmpty) int.tryParse(e.split('\t').first.split(' ')[2]) ?? 0,
    };
  }

  Future<void> markResolved(List<String> paths) =>
      _mutate(() => _run(['add', '--all', '--', ...paths]));

  /// The working tree copy of [relPath] (null if it doesn't exist).
  Future<String?> readWorkingText(String relPath) async {
    final f = File(p.join(path, relPath));
    if (!f.existsSync()) return null;
    return utf8.decode(await f.readAsBytes(), allowMalformed: true);
  }

  Future<void> writeWorkingText(String relPath, String text) =>
      File(p.join(path, relPath)).writeAsString(text, flush: true);

  /// The commit message git prepared for the merge (or cherry-pick, revert)
  /// in progress, without its comment lines; null if there's none.
  Future<String?> preparedMessage() async {
    final f = File(p.join(await gitDir(), 'MERGE_MSG'));
    if (!f.existsSync()) return null;
    final text = const LineSplitter()
        .convert(f.readAsStringSync())
        .where((l) => !l.startsWith('#'))
        .join('\n')
        .trim();
    return text.isEmpty ? null : text;
  }

  /// What the operation in progress combines, by name: for the banner and
  /// to label the two sides of conflicts.
  Future<ConflictSides> conflictSides(RepoOperation op) async {
    final dir = await gitDir();
    String? read(String f) {
      final file = File(p.join(dir, f));
      return file.existsSync() ? file.readAsStringSync().trim() : null;
    }

    Future<String> commitLabel(String? sha) async {
      if (sha == null || sha.isEmpty) return 'the incoming commit';
      final r = await _run([
        'log',
        '-1',
        '--format=%h %s',
        sha,
      ], allowFailure: true);
      final t = r.stdout.trim();
      return t.isEmpty ? sha.substring(0, min(7, sha.length)) : t;
    }

    Future<String> refName(String? sha) async {
      if (sha == null || sha.isEmpty) return 'the base';
      final r = await _run([
        'for-each-ref',
        '--points-at=$sha',
        '--format=%(refname:short)',
        'refs/heads',
        'refs/remotes',
        'refs/tags',
      ], allowFailure: true);
      final names = const LineSplitter()
          .convert(r.stdout)
          .where((l) => l.isNotEmpty && !l.endsWith('/HEAD'))
          .toList();
      return names.isEmpty ? sha.substring(0, min(7, sha.length)) : names.first;
    }

    final head = (await _run([
      'symbolic-ref',
      '--short',
      '-q',
      'HEAD',
    ], allowFailure: true)).stdout.trim();
    final branch = head.isEmpty ? 'HEAD' : head;
    switch (op) {
      case RepoOperation.merge:
        final msg = read('MERGE_MSG') ?? '';
        final m = RegExp(
          r"^Merge (?:remote-tracking )?(?:branch|tag|commit) '([^']+)'",
        ).firstMatch(msg);
        final incoming =
            m?.group(1) ??
            (await commitLabel(read('MERGE_HEAD'))).split(' ').first;
        return ConflictSides(
          current: branch,
          incoming: incoming,
          description: 'Merging $incoming into $branch',
        );
      case RepoOperation.rebase:
        final d = FileSystemEntity.isDirectorySync(p.join(dir, 'rebase-merge'))
            ? 'rebase-merge'
            : 'rebase-apply';
        final rebased = (read('$d/head-name') ?? branch).replaceFirst(
          'refs/heads/',
          '',
        );
        final onto = await refName(read('$d/onto'));
        final stopped = read('REBASE_HEAD') ?? read('$d/stopped-sha');
        return ConflictSides(
          current: onto,
          incoming: rebased,
          incomingDetail: stopped == null ? null : await commitLabel(stopped),
          description: 'Rebasing $rebased onto $onto',
        );
      case RepoOperation.cherryPick:
        final c = await commitLabel(read('CHERRY_PICK_HEAD'));
        return ConflictSides(
          current: branch,
          incoming: c.split(' ').first,
          incomingDetail: c,
          description: 'Cherry-picking $c onto $branch',
        );
      case RepoOperation.revert:
        final c = await commitLabel(read('REVERT_HEAD'));
        return ConflictSides(
          current: branch,
          incoming: 'revert',
          incomingDetail: 'reverting $c',
          description: 'Reverting $c on $branch',
        );
      case RepoOperation.bisect:
      case RepoOperation.none:
        return ConflictSides(
          current: branch,
          incoming: 'stash',
          description: 'Applying a stash on $branch',
        );
    }
  }

  // ----------------------------------------------------------------- stash

  Future<void> stashPush({String? message, bool includeUntracked = true}) =>
      _mutate(
        () => _run([
          'stash',
          'push',
          if (includeUntracked) '--include-untracked',
          if (message != null && message.trim().isNotEmpty) ...['-m', message],
        ]),
      );

  /// Applies (or pops) a stash, restoring what was staged as staged. When
  /// that can't be done (the staged part conflicts), applies it all as
  /// unstaged changes instead, so conflicts can be resolved as usual.
  Future<void> stashApply(int index, {bool pop = false}) => _mutate(() async {
    final ref = 'stash@{$index}';
    final cmd = pop ? 'pop' : 'apply';
    final r = await _run(['stash', cmd, '--index', ref], allowFailure: true);
    if (r.ok) return;
    if (r.stderr.contains('Try without --index')) {
      await _run(['stash', cmd, ref]);
      return;
    }
    throw GitException.fromResult(r);
  });

  Future<void> stashPop(int index) => stashApply(index, pop: true);

  /// The uncommitted changes, staged and not, as a stash-like commit,
  /// leaving them as they are; null when there are none. Untracked files
  /// aren't in it (nothing removes them).
  Future<String?> snapshotWork() async {
    final sha = (await _out(['stash', 'create'])).trim();
    return sha.isEmpty ? null : sha;
  }

  /// Undoes applying the stash [stashSha] when it stopped on conflicts:
  /// drops what it brought, its untracked files too, and restores
  /// [snapshot] ([snapshotWork] before applying it). The stash stays.
  Future<void> abortStashApply(String stashSha, String? snapshot) =>
      _mutate(() async {
        await _run(['reset', '-q', '--hard', 'HEAD']);
        // Applying a stash never overwrites untracked files, so these
        // weren't there before.
        final untracked = await _run([
          'ls-tree',
          '-r',
          '-z',
          '--name-only',
          '$stashSha^3',
        ], allowFailure: true);
        if (untracked.ok) {
          for (final f in untracked.stdout.split('\x00')) {
            if (f.isEmpty) continue;
            final file = File(p.join(path, f));
            if (file.existsSync()) await file.delete();
          }
        }
        if (snapshot != null) {
          await _run(['stash', 'apply', '--index', snapshot]);
        }
      });

  Future<void> stashDrop(int index) =>
      _mutate(() => _run(['stash', 'drop', 'stash@{$index}']));

  // --------------------------------------------------------------- network

  /// Waits before retrying a fetch that ran into another git's lock.
  static const fetchRetryDelays = [Duration(seconds: 1), Duration(seconds: 3)];

  /// With [forceTags], tags moved on the remote (deploy tags, say) replace
  /// the local ones; without, git rejects them (see [movedTagsIn]).
  Future<void> fetch({
    String? remote,
    bool prune = true,
    bool forceTags = false,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        await _net([
          // Keep the commit-graph cache current so history loads stay fast.
          '-c',
          'fetch.writeCommitGraph=true',
          'fetch',
          if (remote == null) '--all' else remote,
          if (prune) '--prune',
          '--tags',
          // Remote-tracking branches are force-updated anyway: this only
          // changes what happens to tags.
          if (forceTags) '--force',
          // Not --quiet: its "Fetching <remote>" lines say which remote
          // failed.
        ]);
        return;
      } on GitException catch (e) {
        // Another git (an editor's auto-fetch, say) was updating the same
        // refs: fetching again is harmless, and usually works.
        if (attempt >= fetchRetryDelays.length || !isLockContention(e)) {
          rethrow;
        }
        await Future<void>.delayed(fetchRetryDelays[attempt]);
      }
    }
  }

  Future<void> pull(PullMode mode) => _net([
    'pull',
    switch (mode) {
      PullMode.ffOnly => '--ff-only',
      PullMode.merge => '--no-rebase',
      PullMode.rebase => '--rebase',
    },
  ]);

  /// Whether a failed push was rejected because the remote branch has
  /// commits the local one doesn't (a force push would overwrite them).
  /// Not true for a stale force-with-lease, which needs a fetch instead.
  static bool isNonFastForwardRejection(Object error) {
    if (error is! GitException) return false;
    final err = error.stderr;
    return err.contains('[rejected]') &&
        (err.contains('(non-fast-forward)') || err.contains('(fetch first)'));
  }

  /// Whether a tag push failed because the remote has a different tag of
  /// that name (a force push would replace it).
  static bool isTagExistsRejection(Object error) {
    if (error is! GitException) return false;
    final err = error.stderr;
    return err.contains('[rejected]') && err.contains('(already exists)');
  }

  /// Pushes [branch] (default: current). Sets upstream on [remote] when the
  /// branch has none.
  Future<void> push({
    required String branch,
    String? remote,
    String? remoteBranch,
    bool setUpstream = false,
    bool forceWithLease = false,
  }) => _net([
    'push',
    if (forceWithLease) '--force-with-lease',
    if (setUpstream) '--set-upstream',
    remote ?? 'origin',
    'refs/heads/$branch:refs/heads/${remoteBranch ?? branch}',
  ]);
}
