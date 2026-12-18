import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import '../../app/app_controller.dart';
import '../../app/avatars.dart';
import '../../app/tab_groups.dart';
import '../../git/git_errors.dart';
import '../../git/conflict.dart';
import '../../git/git_runner.dart';
import '../../git/models.dart';
import '../../git/parsers/diff_parser.dart';
import '../../git/parsers/log_parser.dart';
import '../../git/patch_builder.dart';
import '../../git/rebase_plan.dart';
import '../../git/repository.dart';
import '../../graph/graph_layout.dart';
import '../widgets/common.dart' show relativeTime;
import 'auto_fetch.dart';

enum PushOutcome {
  pushed,

  /// The remote has commits the branch doesn't (or, for a tag, another
  /// tag by that name): a force push would overwrite them.
  rejected,
  failed,
}

/// The remote branch a local branch pushes to.
class PushTarget {
  const PushTarget(this.remote, this.branch, {required this.setUpstream});
  final String remote;
  final String branch;

  /// The branch has no upstream yet: the push sets this one.
  final bool setUpstream;

  @override
  String toString() => '$remote/$branch';
}

/// A stash applied (or popped) with conflicts.
class StashConflict {
  const StashConflict(this.sha, {required this.pop, this.snapshot});
  final String sha;
  final bool pop;

  /// The changes there were before applying it, to restore on abort.
  final String? snapshot;
}

/// Sha used for the pseudo "work in progress" row.
const wipSha = '__WIP__';

/// Commits plus their graph layout. When [hasWip] the first row is the WIP
/// pseudo-commit. Stashes are pseudo-commits among the others (see
/// [stashAt]), linked to the commit they were made on.
class GraphData {
  GraphData(
    this.commits,
    this.layout, {
    required this.hasWip,
    List<Commit>? history,
    this.stashes = const {},
    this.truncated = false,
  }) : history = history ?? commits;

  static final empty = GraphData(const [], GraphLayout.empty, hasWip: false);

  /// Rows after the WIP row: [history] with the stashes merged in.
  final List<Commit> commits;
  final GraphLayout layout;
  final bool hasWip;

  /// The loaded history (no stashes).
  final List<Commit> history;

  /// Stashes shown in the graph, by sha.
  final Map<String, StashEntry> stashes;

  /// The stash shown at [row], if that row is a stash.
  StashEntry? stashAt(int row) {
    if (stashes.isEmpty) return null;
    final c = commitAt(row);
    return c == null ? null : stashes[c.sha];
  }

  /// More history exists than was loaded.
  final bool truncated;

  int get rowCount => layout.rowCount;

  /// The commit at [row], or null for the WIP row.
  Commit? commitAt(int row) {
    if (hasWip) return row == 0 ? null : commits[row - 1];
    return commits[row];
  }

  Map<String, int>? _rows;

  /// Row index of a commit sha.
  int? rowOf(String sha) {
    if (sha == wipSha) return hasWip ? 0 : null;
    _rows ??= {
      for (var i = 0; i < commits.length; i++)
        commits[i].sha: i + (hasWip ? 1 : 0),
    };
    return _rows![sha];
  }

  String? _historyOf;
  Set<String> _history = const {};

  /// Whether [sha] is [head] or one of its ancestors, as far as the loaded
  /// history goes.
  bool inHistoryOf(String head, String sha) {
    if (head != _historyOf) {
      final parents = {for (final c in history) c.sha: c.parents};
      final seen = <String>{};
      final todo = [head];
      while (todo.isNotEmpty) {
        final c = todo.removeLast();
        if (seen.add(c)) todo.addAll(parents[c] ?? const []);
      }
      _history = seen;
      _historyOf = head;
    }
    return _history.contains(sha);
  }
}

/// What the diff area shows.
sealed class DiffTarget {
  const DiffTarget();
  String get path;
}

class CommitFileTarget extends DiffTarget {
  const CommitFileTarget(this.commit, this.file);
  final Commit commit;
  final FileChange file;
  @override
  String get path => file.path;
}

class WorkingFileTarget extends DiffTarget {
  const WorkingFileTarget(this.entry, {required this.staged});
  final StatusEntry entry;
  final bool staged;
  @override
  String get path => entry.path;
}

/// An interactive rebase being prepared: its editor is docked under the
/// graph, and the tab is read-only until the rebase is started or
/// cancelled. Notifies when the plan changes (the graph shows it).
class RebaseSession extends ChangeNotifier {
  RebaseSession({
    required this.base,
    required this.baseLabel,
    required this.branch,
    required this.head,
    this.headBranch,
    required this.steps,
    required this.hasMerges,
    this.initialSelection = const {},
  });

  /// What the commits are rebased onto (null: the root).
  final String? base;
  final String baseLabel;
  final String branch;

  /// HEAD when the editor opened: the plan is for the commits up to it.
  final String? head;

  /// The branch checked out then (null: detached): the plan is for it.
  final String? headBranch;

  /// Oldest first.
  final List<RebaseStep> steps;
  final bool hasMerges;
  final Set<String> initialSelection;

  /// Starting: what's in the way (uncommitted changes) may be dealt with.
  bool starting = false;

  // The editor's state, kept while it's collapsed or the tab isn't shown.

  /// The steps newest first, as the editor shows them (and reorders them).
  late final List<RebaseStep> rows = steps.reversed.toList();

  /// Rows the actions apply to.
  final selection = <RebaseStep>{};

  /// The highlighted row (its message is shown), and where a Shift range
  /// starts.
  RebaseStep? cursor;
  RebaseStep? anchor;

  /// Why the plan can't run, shown until it changes.
  String? error;

  /// The editor is folded into a one-line summary.
  bool collapsed = false;

  /// The editor has set its initial selection.
  bool shown = false;

  late final _bySha = {for (final s in steps) s.sha: s};

  /// The step of commit [sha], if it's being rebased.
  RebaseStep? stepOf(String sha) => _bySha[sha];

  /// Tells who shows the plan that it changed.
  void changed() => notifyListeners();

  /// The plan as arranged (oldest first).
  RebasePlan get plan => RebasePlan(rows.reversed.toList());

  /// Why [plan] can't run, or null.
  String? check() {
    try {
      plan.validate();
    } on RebasePlanError catch (e) {
      return e.message;
    }
    if (rows.every((s) => s.action == RebaseAction.drop)) {
      return 'At least one commit must be kept.';
    }
    return null;
  }

  /// "9 commits: 2 squashed, 1 dropped".
  String get summary {
    int count(bool Function(RebaseAction) test) =>
        rows.where((s) => test(s.action)).length;
    final changes = [
      for (final (n, what) in [
        (count((a) => a.folds), 'squashed'),
        (count((a) => a == RebaseAction.reword), 'reworded'),
        (count((a) => a == RebaseAction.edit), 'to edit'),
        (count((a) => a == RebaseAction.drop), 'dropped'),
      ])
        if (n > 0) '$n $what',
    ];
    final moved = !listEquals(
      [for (final r in rows) r.sha],
      [for (final s in steps.reversed) s.sha],
    );
    final all = [...changes, if (moved) 'reordered'];
    final n = rows.length;
    return '$n commit${n == 1 ? '' : 's'}'
        '${all.isEmpty ? ', unchanged' : ': ${all.join(', ')}'}';
  }
}

/// State of one repository tab.
class RepoTabController extends ChangeNotifier {
  RepoTabController(this.repo, this.app);

  final Repository repo;
  final AppController app;

  GraphData graph = GraphData.empty;
  List<GitRef> refs = const [];
  Map<String, List<GitRef>> refsBySha = const {};
  WorkingTreeStatus status = WorkingTreeStatus.empty;
  List<StashEntry> stashes = const [];

  /// The repository's working trees, its own first (see [Worktree]).
  List<Worktree> worktrees = const [];

  /// This tab's own working tree among [worktrees].
  Worktree? get worktree =>
      worktrees.where((w) => p.equals(w.path, repo.path)).firstOrNull;

  /// The worktree other than this one where [branch] is checked out, if any.
  Worktree? worktreeOf(String branch) => worktrees
      .where((w) => w.branch == branch && !p.equals(w.path, repo.path))
      .firstOrNull;
  List<RemoteInfo> remotes = const [];
  RepoOperation operation = RepoOperation.none;
  String? rebaseProgress;

  /// While there are conflicts (or an operation is in progress): what is
  /// being combined, by name.
  ConflictSides? conflictSides;

  /// The most conflicted files seen since the conflicts started, to show
  /// progress ("1 of 3 resolved").
  int conflictTotal = 0;

  /// A stash applied with conflicts, until the user is done with them.
  StashConflict? stashConflict;

  /// The prepared message put in the commit box, and for which operation.
  String? _preparedMessage;

  /// The last commit's message, as ticking "Amend" put it in the box.
  String? _amendMessage;
  String? headSha;

  /// Whether the repository is loading. A tab restored from the last
  /// session waits to be shown first ([started]).
  bool loading = true;
  bool started = false;
  String? loadError;

  /// The tab group it's in, if any (managed by [AppController]).
  TabGroup? group;
  bool loadingLog = false;
  int maxCommits = 0;

  /// Label of the operation currently running (for the toolbar spinner).
  String? busy;

  // Selection.
  String? selectedSha; // wipSha for the WIP row

  /// Commits selected together (Shift/Ctrl-click); empty unless two or
  /// more are. The WIP row and stashes can't be part of it.
  Set<String> multiSelection = const {};

  /// Whether the details panel is shown. It can be closed to give the graph
  /// more room; clicking a commit or a stash, or opening a file, shows it
  /// again.
  bool detailsOpen = true;

  void toggleDetails() => setDetailsOpen(!detailsOpen);

  /// Shows or hides the sidebar (a setting shared by the tabs).
  void toggleSidebar() {
    app.toggleSidebar();
    _notify();
  }

  void setDetailsOpen(bool open) {
    if (detailsOpen == open) return;
    detailsOpen = open;
    _notify();
  }

  /// Start of a Shift range.
  String? _anchor;

  bool isSelected(String sha) => multiSelection.isEmpty
      ? selectedSha == sha
      : multiSelection.contains(sha);

  /// The multi-selected commits, oldest first (bottom to top in the graph).
  List<Commit> get selectedCommits {
    final rows = [for (final sha in multiSelection) ?graph.rowOf(sha)]
      ..sort((a, b) => b.compareTo(a));
    return [for (final r in rows) graph.commitAt(r)!];
  }

  CommitDetails? details;
  List<FileChange> commitFiles = const [];

  /// The commit (or stash) [details] describes.
  Commit? detailsCommit;
  bool detailsLoading = false;

  /// The interactive rebase being prepared, if any: the tab can't be changed
  /// meanwhile (browsing and fetching still work).
  final rebaseSession = ValueNotifier<RebaseSession?>(null);

  /// Changes are refused: an interactive rebase is being prepared.
  bool get locked => rebaseSession.value?.starting == false;

  void openRebase(RebaseSession session) {
    rebaseSession.value = session;
    _notify();
  }

  void closeRebase() {
    rebaseSession.value = null;
    _notify();
  }

  /// Folds the rebase editor into a summary, or shows it again.
  void setRebaseCollapsed(bool collapsed) {
    final session = rebaseSession.value;
    if (session == null) return;
    session.collapsed = collapsed;
    _notify();
  }

  DiffTarget? diffTarget;
  FileDiff? diff;
  bool diffLoading = false;
  String? diffError;

  // Commit composer.
  final commitMessage = TextEditingController();
  bool amend = false;

  /// Collapsed folders of the staging tree, as `section:path` keys.
  final collapsedDirs = <String>{};

  void toggleDir(String key) {
    if (!collapsedDirs.remove(key)) collapsedDirs.add(key);
    _notify();
  }

  // Search.
  String search = '';
  List<int> searchHits = const [];
  Set<int> searchHitSet = const {};

  // Fetch.
  DateTime? lastFetch;

  /// Why the last fetch failed (readable), and the failed command.
  String? fetchError;
  GitLogEntry? fetchErrorEntry;
  bool fetching = false;

  /// Tags the last fetch didn't move: they point elsewhere on the remote.
  List<String> movedTags = const [];
  String? _movedTagsAsked;

  /// Whether to offer Force Tag Fetch for [movedTags] now: once for each
  /// set of tags, and again after a fetch the user asked for.
  bool takeMovedTagsPrompt() {
    if (movedTags.isEmpty || !_active) return false;
    final key = movedTags.join('\n');
    if (key == _movedTagsAsked) return false;
    _movedTagsAsked = key;
    return true;
  }

  bool _active = false;
  bool _disposed = false;
  Timer? _pollTimer;
  Timer? _fetchTimer;
  Timer? _watchDebounce;
  final _watchers = <StreamSubscription<FileSystemEvent>>[];
  String _refsSignature = '';

  /// What the last refresh found ([_refreshFingerprint]): a refresh that
  /// finds the same has nothing new to show, and doesn't rebuild the view.
  String? _refreshState;
  Future<void>? _refreshing;
  bool _refreshQueued = false;
  int _selectToken = 0;
  int _diffToken = 0;

  /// Requests the graph to scroll to a row (consumed by the view).
  final scrollToRow = ValueNotifier<int?>(null);

  /// The repository's name; a linked worktree's tells which one it is.
  String get name => repoTitle(repo.path, main: repo.mainWorktreePath);

  String? get currentBranch => status.branch.head;

  /// Where HEAD is, as last seen: what a confirmation names.
  HeadState get head => (branch: currentBranch, sha: headSha);
  bool get isDirty => !status.isClean;

  GitRef? get headRef {
    for (final r in refs) {
      if (r.isHead) return r;
    }
    return null;
  }

  bool _notifyQueued = false;

  void _notify() {
    if (_disposed) return;
    // Not while a frame is building or tearing down widgets, when nothing
    // may be marked for rebuild: a gesture can fire then (a tap left
    // pending by a double-click detector that goes away). Right after it.
    if (_inFrame) {
      if (_notifyQueued) return;
      _notifyQueued = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _notifyQueued = false;
        if (!_disposed) notifyListeners();
      });
      return;
    }
    notifyListeners();
  }

  static bool get _inFrame {
    try {
      return SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks;
    } catch (_) {
      return false; // no binding (plain unit tests)
    }
  }

  // --------------------------------------------------------------- loading

  /// Loads the repository unless that has started already.
  Future<void> ensureLoaded() async {
    if (!started) await load();
  }

  Future<void> load() async {
    started = true;
    maxCommits = app.settings.maxCommits;
    loading = true;
    _notify();
    try {
      await refresh(forceLog: true);
      loadError = null;
      unawaited(_loadRemotes());
      unawaited(_startWatching());
      unawaited(_ensureCommitGraph());
    } catch (e) {
      loadError = e is GitException ? e.message : e.toString();
    } finally {
      loading = false;
      _notify();
    }
    _scheduleTimers();
  }

  /// Keeps [conflictSides], [conflictTotal], [stashConflict] and the
  /// prepared commit message in step with the repository.
  Future<void> _updateConflictState(WorkingTreeStatus newStatus) async {
    final conflicted = newStatus.conflicted.length;
    final active =
        (operation != RepoOperation.none &&
            operation != RepoOperation.bisect) ||
        conflicted > 0 ||
        stashConflict != null;
    if (!active) {
      conflictSides = null;
      conflictTotal = 0;
    } else {
      try {
        conflictSides = await repo.conflictSides(operation);
      } catch (_) {}
      conflictTotal = max(conflictTotal, conflicted);
    }
    // A merge, cherry-pick or revert that stopped comes with the message
    // git prepared: show it in the commit box, and take it away with the
    // operation if it wasn't edited.
    final prepares =
        operation == RepoOperation.merge ||
        operation == RepoOperation.cherryPick ||
        operation == RepoOperation.revert;
    if (prepares && _preparedMessage == null) {
      final msg = await repo.preparedMessage();
      if (msg != null && commitMessage.text.trim().isEmpty) {
        commitMessage.text = msg;
        _preparedMessage = msg;
      }
    } else if (!prepares && _preparedMessage != null) {
      if (commitMessage.text.trim() == _preparedMessage) commitMessage.clear();
      _preparedMessage = null;
    }
  }

  /// Whether a stopped operation is waiting for a commit (merge,
  /// cherry-pick, revert): committing finishes it.
  bool get commitFinishesOperation =>
      operation == RepoOperation.merge ||
      operation == RepoOperation.cherryPick ||
      operation == RepoOperation.revert;

  Future<void> _ensureCommitGraph() async {
    try {
      if (graph.commits.length < 2000) return;
      await repo.ensureCommitGraph();
    } catch (_) {
      // Only an optimization.
    }
  }

  Future<void> _loadRemotes() async {
    try {
      remotes = await repo.remotes();
      _notify();
      _fetchSoonIfDue(); // first fetch once we know there are remotes
    } catch (_) {}
  }

  /// Re-reads refs, status, stashes and operation state; reloads history
  /// when refs moved. Concurrent calls coalesce.
  Future<void> refresh({bool forceLog = false}) async {
    if (_refreshing != null) {
      _refreshQueued = true;
      if (forceLog) _refsSignature = '';
      return _refreshing;
    }
    // Logged as background commands: they run every few seconds.
    final f = CommandLog.background(() => _doRefresh(forceLog));
    _refreshing = f;
    try {
      await f;
    } finally {
      _refreshing = null;
    }
    if (_refreshQueued && !_disposed) {
      _refreshQueued = false;
      await refresh();
    }
  }

  Future<void> _doRefresh(bool forceLog) async {
    final results = await Future.wait([
      repo.refs(),
      repo.status(),
      repo.stashes(),
      repo.operation(),
      repo.headSha(),
      repo.worktrees().catchError((_) => const <Worktree>[]),
    ]);
    if (_disposed) return;
    final newRefs = results[0] as List<GitRef>;
    final newStatus = results[1] as WorkingTreeStatus;
    final newStashes = results[2] as List<StashEntry>;
    final stashesChanged =
        newStashes.map((s) => s.sha).join() != stashes.map((s) => s.sha).join();
    stashes = newStashes;
    operation = results[3] as RepoOperation;
    headSha = results[4] as String?;
    final newWorktrees = results[5] as List<Worktree>;
    final worktreesChanged = !listEquals(newWorktrees, worktrees);
    worktrees = newWorktrees;
    rebaseProgress = operation == RepoOperation.rebase
        ? await repo.rebaseProgress()
        : null;
    if (operation == RepoOperation.none) {
      unawaited(repo.cleanupRebaseFiles().catchError((_) {}));
    }
    await _updateConflictState(newStatus);

    final sig = StringBuffer(headSha ?? '')..write('|');
    for (final r in newRefs) {
      sig
        ..write(r.fullName)
        ..write(r.sha);
    }
    final signature = sig.toString();
    final refsChanged = signature != _refsSignature;
    final dirtyChanged = newStatus.isClean == graph.hasWip;
    final fingerprint = _refreshFingerprint(newRefs, newStatus, newStashes);
    // Whether this refresh changes what's shown (the rest is decided below).
    var changed =
        forceLog ||
        refsChanged ||
        dirtyChanged ||
        stashesChanged ||
        worktreesChanged ||
        fingerprint != _refreshState;
    _refreshState = fingerprint;

    refs = newRefs;
    status = newStatus;
    final bySha = <String, List<GitRef>>{};
    for (final r in refs) {
      if (r.isRemoteHead) continue;
      (bySha[r.sha] ??= []).add(r);
    }
    refsBySha = bySha;

    if (forceLog || refsChanged) {
      _refsSignature = signature;
      await _reloadLog();
    } else if (dirtyChanged || stashesChanged) {
      await _relayout();
    }
    if (_disposed) return;

    if (multiSelection.isNotEmpty) {
      final kept = multiSelection.where((s) => graph.rowOf(s) != null).toSet();
      final now = kept.length > 1 ? kept : const <String>{};
      if (now.length != multiSelection.length) changed = true;
      multiSelection = now;
    }
    // Keep the WIP selection / diff in sync with the working tree.
    if (selectedSha == wipSha && !graph.hasWip && diffTarget == null) {
      selectedSha = null;
      changed = true;
    }
    final t = diffTarget;
    if (t is WorkingFileTarget) {
      final e = status.entries.where((e) => e.path == t.entry.path).firstOrNull;
      final stillThere = e != null && (t.staged ? e.hasStaged : e.hasUnstaged);
      if (t.entry.conflicted &&
          e?.conflicted != true &&
          status.conflicted.isNotEmpty) {
        // Resolved elsewhere (e.g. `git add` in a terminal): on to the
        // next conflict.
        diffTarget = WorkingFileTarget(status.conflicted.first, staged: false);
        unawaited(_loadDiff(quiet: true));
        changed = true;
      } else if (!stillThere) {
        closeDiff(notify: false);
        changed = true;
      } else {
        // Its diff tells the view when its lines changed.
        diffTarget = WorkingFileTarget(e, staged: t.staged);
        unawaited(_loadDiff(quiet: true));
      }
    }
    if (selectedSha != null &&
        selectedSha != wipSha &&
        graph.rowOf(selectedSha!) == null) {
      selectedSha = null;
      details = null;
      commitFiles = const [];
      changed = true;
    }
    // Nothing selected and nothing to commit (just opened, or just
    // committed): show the checked-out commit rather than an empty panel;
    // the changes again once there are some.
    if (_autoSelected && !status.isClean && multiSelection.isEmpty) {
      _autoSelected = false;
      selectedSha = null;
      details = null;
      detailsCommit = null;
      commitFiles = const [];
      changed = true;
    }
    final head = headSha;
    if (selectedSha == null &&
        multiSelection.isEmpty &&
        status.isClean &&
        head != null &&
        graph.rowOf(head) != null) {
      unawaited(select(head));
      _autoSelected = true;
      changed = true;
    }
    _updateSearchHits();
    if (changed) _notify();
  }

  /// Everything a refresh shows, as text: the refs, the working tree, the
  /// stashes, the operation in progress and its conflicts. The poll runs
  /// every few seconds, and rebuilding a big repository's view for nothing
  /// costs more than a frame.
  String _refreshFingerprint(
    List<GitRef> refs,
    WorkingTreeStatus status,
    List<StashEntry> stashes,
  ) {
    const sep = '\u0000';
    final b = StringBuffer()
      ..writeAll([
        headSha,
        operation.index,
        rebaseProgress,
        conflictTotal,
        conflictSides?.current,
        conflictSides?.incoming,
        conflictSides?.incomingDetail,
        conflictSides?.description,
        // The fetch button's tooltip says how long ago.
        lastFetch == null ? '' : relativeTime(lastFetch!),
      ], sep)
      ..write('\n');
    final br = status.branch;
    b
      ..writeAll([br.head, br.oid, br.upstream, br.ahead, br.behind], sep)
      ..write('\n');
    for (final e in status.entries) {
      b
        ..writeAll([
          e.path,
          e.oldPath,
          e.index?.index,
          e.worktree?.index,
          e.conflicted,
          e.conflictCode,
        ], sep)
        ..write('\n');
    }
    for (final r in refs) {
      b
        ..writeAll([
          r.fullName,
          r.sha,
          r.upstream,
          r.ahead,
          r.behind,
          r.upstreamGone,
          r.isHead,
          r.subject,
        ], sep)
        ..write('\n');
    }
    for (final st in stashes) {
      b
        ..writeAll([st.index, st.sha, st.message, st.time], sep)
        ..write('\n');
    }
    return b.toString();
  }

  Future<void> _reloadLog() async {
    loadingLog = true;
    _notify();
    try {
      final bytes = await repo.logBytes(maxCount: maxCommits);
      final wipParent = status.isClean ? null : headSha;
      final stashList = stashes;
      final max = maxCommits;
      graph = await Isolate.run(
        () => _buildGraph(bytes, wipParent, stashList, max),
      );
    } finally {
      loadingLog = false;
    }
  }

  /// Whether the repository has a GitHub remote: its authors get their
  /// GitHub pictures.
  bool get onGitHub => remotes.any((r) => githubRepoOf(r.fetchUrl) != null);

  /// The GitHub picture of the author with [email], when there is one.
  ui.Image? avatarFor(String email) =>
      onGitHub ? app.avatars.imageFor(email) : null;

  Future<void> _relayout() async {
    final history = graph.history;
    final wipParent = status.isClean ? null : headSha;
    final stashList = stashes;
    final truncated = graph.truncated;
    GraphData layout() => layoutGraph(
      history,
      wipParent: wipParent,
      stashes: stashList,
      truncated: truncated,
    );
    graph = history.length < 5000 ? layout() : await Isolate.run(layout);
  }

  Future<void> loadMore() async {
    if (!graph.truncated || loadingLog) return;
    maxCommits += app.settings.maxCommits;
    await _reloadLog();
    _notify();
  }

  // ----------------------------------------------------------- lifecycle

  void setActive(bool active) {
    if (_active == active) return;
    _active = active;
    if (active && !loading) {
      unawaited(refresh());
      _fetchSoonIfDue();
    }
    _scheduleTimers();
  }

  void onAppFocused() {
    if (!_active) return; // background tabs catch up when activated
    if (!loading) unawaited(refresh());
    _fetchSoonIfDue();
  }

  /// Fetches shortly if the active tab's auto-fetch is overdue.
  void _fetchSoonIfDue() {
    if (!_fetchDue()) return;
    Timer(const Duration(milliseconds: 300), () {
      if (!_disposed && _fetchDue()) unawaited(fetch(auto: true));
    });
  }

  bool _fetchDue() => isAutoFetchDue(
    now: DateTime.now(),
    active: _active,
    lastFetch: lastFetch,
    intervalMinutes: app.settings.fetchIntervalMinutes,
    focused: app.focused.value,
    hasRemotes: remotes.isNotEmpty,
    fetching: fetching,
  );

  /// Status polling and auto-fetch only run for the active tab.
  void _scheduleTimers() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _fetchTimer?.cancel();
    _fetchTimer = null;
    if (!_active || _disposed) return;
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (app.focused.value && busy == null && _refreshing == null) {
        unawaited(refresh().catchError((_) {}));
      }
    });
    _fetchTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (!_disposed && _fetchDue()) unawaited(fetch(auto: true));
    });
  }

  Future<void> _startWatching() async {
    try {
      final gitDir = await repo.gitDir();
      void onEvent(FileSystemEvent e) {
        final rel = p.relative(e.path, from: gitDir);
        if (rel.endsWith('.lock') ||
            rel.startsWith('logs') ||
            rel.startsWith('objects') ||
            rel.startsWith('gutter-rebase') ||
            rel == 'FETCH_HEAD') {
          return;
        }
        _watchDebounce?.cancel();
        _watchDebounce = Timer(const Duration(milliseconds: 250), () {
          if (!_disposed && busy == null) {
            unawaited(refresh().catchError((_) {}));
          }
        });
      }

      _watchers.add(Directory(gitDir).watch().listen(onEvent, onError: (_) {}));
      // In a worktree added to the repository, its git folder holds HEAD
      // and the index, the shared one the branches (refs, packed-refs).
      final common = await repo.commonDir();
      void onCommonEvent(FileSystemEvent e) {
        final rel = p.relative(e.path, from: common);
        if (rel == 'refs' || rel.startsWith('refs') || rel == 'packed-refs') {
          onEvent(e);
        }
      }

      if (common != gitDir) {
        _watchers.add(
          Directory(common).watch().listen(onCommonEvent, onError: (_) {}),
        );
      }
      final refsDir = Directory(p.join(common, 'refs'));
      if (refsDir.existsSync()) {
        _watchers.add(
          refsDir.watch(recursive: true).listen(onEvent, onError: (_) {}),
        );
      }
    } catch (_) {
      // Watching is an optimization; polling still keeps us fresh.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    rebaseSession.dispose();
    _pollTimer?.cancel();
    _fetchTimer?.cancel();
    _watchDebounce?.cancel();
    for (final w in _watchers) {
      unawaited(w.cancel());
    }
    commitMessage.dispose();
    scrollToRow.dispose();
    outputFocus.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------ selection

  /// Whether [sha] can be part of a multi-selection.
  bool _multiSelectable(String sha) =>
      sha != wipSha &&
      !graph.stashes.containsKey(sha) &&
      graph.rowOf(sha) != null;

  /// Ctrl/Cmd-click: adds [sha] to the selection or removes it.
  void toggleSelect(String sha) {
    if (!_multiSelectable(sha)) return;
    final set = {if (multiSelection.isEmpty) ?selectedSha, ...multiSelection}
      ..removeWhere((s) => !_multiSelectable(s));
    if (!set.remove(sha)) set.add(sha);
    _anchor = sha;
    _setMulti(set);
  }

  /// Shift-click: selects every commit between the anchor and [sha].
  void selectRange(String sha) {
    final from = graph.rowOf(_anchor ?? selectedSha ?? sha);
    final to = graph.rowOf(sha);
    if (from == null || to == null || !_multiSelectable(sha)) return;
    final set = <String>{
      for (var r = min(from, to); r <= max(from, to); r++)
        if (graph.commitAt(r)?.sha case final s? when _multiSelectable(s)) s,
    };
    _setMulti(set);
  }

  void _setMulti(Set<String> set) {
    if (set.length <= 1) {
      multiSelection = const {};
      if (set.isNotEmpty) {
        final only = set.single;
        selectedSha = null; // force a reload of its details
        unawaited(select(only, keepAnchor: true));
        return;
      }
      _notify();
      return;
    }
    multiSelection = set;
    closeDiff(notify: false);
    _notify();
  }

  void clearMultiSelection() {
    if (multiSelection.isEmpty) return;
    multiSelection = const {};
    _notify();
  }

  /// Whether the selection was made for the user: the checked-out commit,
  /// shown while there was nothing to commit. It gives way to the changes
  /// when some show up.
  bool _autoSelected = false;

  Future<void> select(String sha, {bool keepAnchor = false}) async {
    _autoSelected = false;
    if (!keepAnchor) _anchor = sha;
    if (multiSelection.isNotEmpty) {
      multiSelection = const {};
      _notify();
    }
    if (selectedSha == sha && (sha == wipSha || details?.sha == sha)) return;
    selectedSha = sha;
    closeDiff(notify: false);
    final token = ++_selectToken;
    if (sha == wipSha) {
      details = null;
      detailsCommit = null;
      commitFiles = const [];
      _notify();
      return;
    }
    detailsLoading = true;
    _notify();
    final row = graph.rowOf(sha);
    final commit = row == null ? null : graph.commitAt(row);
    final stash = stashes.where((s) => s.sha == sha).firstOrNull;
    try {
      final d = await repo.commitDetails(sha);
      final files = stash != null
          ? await repo.stashFiles(stash)
          : commit == null
          ? <FileChange>[]
          : await repo.commitFiles(commit);
      if (token != _selectToken) return;
      details = d;
      // Stashes whose base isn't loaded have no graph row: their files
      // still open, through a commit made from the details.
      detailsCommit =
          commit ??
          Commit(
            sha: d.sha,
            parents: d.parents.take(1).toList(),
            authorName: d.authorName,
            authorEmail: d.authorEmail,
            authorTime: d.authorTime,
            commitTime: d.committerTime,
            subject: d.subject,
          );
      commitFiles = files;
    } catch (e) {
      if (token != _selectToken) return;
      details = null;
      detailsCommit = null;
      commitFiles = const [];
      _reportError(e);
    } finally {
      if (token == _selectToken) {
        detailsLoading = false;
        _notify();
      }
    }
  }

  void selectRelative(int delta) {
    if (graph.rowCount == 0) return;
    final cur = selectedSha == null ? -1 : (graph.rowOf(selectedSha!) ?? -1);
    final next = (cur + delta).clamp(0, graph.rowCount - 1);
    final c = graph.commitAt(next);
    unawaited(select(c?.sha ?? wipSha));
    scrollToRow.value = next;
  }

  void jumpToHead() {
    final h = headSha;
    if (h == null) return;
    final row = graph.rowOf(h);
    if (row == null) return;
    unawaited(select(h));
    scrollToRow.value = row;
  }

  /// Shows [stash]: its row when it's in the graph, else just its details
  /// (when the commit it was made on isn't loaded).
  void showStash(StashEntry stash) {
    detailsOpen = true;
    final row = graph.rowOf(stash.sha);
    if (row != null) {
      jumpToSha(stash.sha);
    } else {
      unawaited(select(stash.sha));
    }
  }

  void jumpToSha(String sha) {
    final row = graph.rowOf(sha);
    if (row == null) {
      app.notify(
        'Commit ${sha.substring(0, min(7, sha.length))} is not loaded',
      );
      return;
    }
    unawaited(select(sha));
    scrollToRow.value = row;
  }

  void openCommitFile(Commit commit, FileChange file) {
    detailsOpen = true;
    diffTarget = CommitFileTarget(commit, file);
    unawaited(_loadDiff());
  }

  void openWorkingFile(StatusEntry entry, {required bool staged}) {
    detailsOpen = true;
    if (selectedSha != wipSha) {
      selectedSha = wipSha;
      details = null;
      commitFiles = const [];
    }
    diffTarget = WorkingFileTarget(entry, staged: staged);
    unawaited(_loadDiff());
  }

  /// Esc or the mouse's back button: closes the open file, else the
  /// details panel.
  void back() {
    if (diffTarget != null) {
      closeDiff();
    } else {
      setDetailsOpen(false);
    }
  }

  void closeDiff({bool notify = true}) {
    diffTarget = null;
    diff = null;
    diffError = null;
    diffLoading = false;
    _diffToken++;
    if (notify) _notify();
  }

  Future<void> _loadDiff({bool quiet = false}) async {
    final target = diffTarget;
    if (target == null) return;
    final token = ++_diffToken;
    var changed = false;
    if (!quiet) {
      diffLoading = true;
      diff = null;
      diffError = null;
      _notify();
    }
    try {
      final FileDiff? d = switch (target) {
        final CommitFileTarget t => await repo.commitFileDiff(t.commit, t.file),
        final WorkingFileTarget t => await repo.workingDiff(
          t.entry,
          staged: t.staged,
        ),
      };
      if (token != _diffToken) return;
      // Keep the same object when nothing changed so line selections in
      // the view survive background refreshes.
      if (!quiet || _diffSignature(d) != _diffSignature(diff)) {
        diff = d;
        changed = true;
      }
      if (diffError != null) changed = true;
      diffError = null;
    } catch (e) {
      if (token != _diffToken) return;
      final message = e is GitException ? e.message : e.toString();
      changed = changed || message != diffError;
      diffError = message;
    } finally {
      if (token == _diffToken) {
        if (diffLoading) changed = true;
        diffLoading = false;
        // A background reload that finds the same diff has nothing to show.
        if (changed || !quiet) _notify();
      }
    }
  }

  /// File bytes for the preview: at the commit, or the working tree file.
  Future<Uint8List?> previewBytes() async {
    final t = diffTarget;
    switch (t) {
      case CommitFileTarget(:final commit, :final file):
        if (file.kind == ChangeKind.deleted) {
          return commit.parents.isEmpty
              ? null
              : repo.fileContent(
                  commit.parents.first,
                  file.oldPath ?? file.path,
                );
        }
        return repo.fileContent(file.source ?? commit.sha, file.path);
      case WorkingFileTarget(:final entry, :final staged):
        return staged
            ? repo.fileContent('', entry.path) // ":path" = index
            : repo.fileContent(null, entry.path);
      case null:
        return null;
    }
  }

  /// The whole file before and after the change shown in [target] (null
  /// for a side that doesn't exist or can't be read as text): the diff is
  /// highlighted from them, so every line gets the colors it has in its
  /// file.
  Future<(String?, String?)> diffFileTexts(DiffTarget target) async {
    Future<String?> text(String? rev, String? path) async {
      if (path == null) return null;
      try {
        final bytes = await repo.fileContent(rev, path);
        if (bytes == null || bytes.contains(0)) return null;
        return utf8.decode(bytes, allowMalformed: true);
      } catch (_) {
        return null;
      }
    }

    switch (target) {
      case CommitFileTarget(:final commit, :final file):
        final parent = commit.parents.isEmpty ? null : commit.parents.first;
        return (
          file.kind == ChangeKind.added || parent == null
              ? null
              : await text(parent, file.oldPath ?? file.path),
          file.kind == ChangeKind.deleted
              ? null
              : await text(file.source ?? commit.sha, file.path),
        );
      case WorkingFileTarget(:final entry, :final staged):
        final oldPath = entry.oldPath ?? entry.path;
        return staged
            // HEAD against the index (":path").
            ? (await text('HEAD', oldPath), await text('', entry.path))
            // The index against the working tree.
            : (
                entry.isUntracked ? null : await text('', entry.path),
                await text(null, entry.path),
              );
    }
  }

  // --------------------------------------------------------------- search

  void setSearch(String q) {
    search = q;
    _updateSearchHits();
    _notify();
  }

  void _updateSearchHits() {
    final q = search.trim().toLowerCase();
    if (q.isEmpty) {
      searchHits = const [];
      searchHitSet = const {};
      return;
    }
    final hits = <int>[];
    final off = graph.hasWip ? 1 : 0;
    for (var i = 0; i < graph.commits.length; i++) {
      final c = graph.commits[i];
      if (c.subject.toLowerCase().contains(q) ||
          c.sha.startsWith(q) ||
          c.authorName.toLowerCase().contains(q) ||
          c.authorEmail.toLowerCase().contains(q)) {
        hits.add(i + off);
      }
    }
    searchHits = hits;
    searchHitSet = hits.toSet();
  }

  void searchStep(int delta) {
    if (searchHits.isEmpty) return;
    final cur = selectedSha == null ? -1 : (graph.rowOf(selectedSha!) ?? -1);
    int target;
    if (delta > 0) {
      target = searchHits.firstWhere(
        (r) => r > cur,
        orElse: () => searchHits.first,
      );
    } else {
      target = searchHits.lastWhere(
        (r) => r < cur,
        orElse: () => searchHits.last,
      );
    }
    final c = graph.commitAt(target);
    if (c != null) unawaited(select(c.sha));
    scrollToRow.value = target;
  }

  // ------------------------------------------------------------- commands

  void _reportError(Object e, [String? action]) {
    final entry = e is GitException ? e.entry : null;
    app.notifyError(
      e,
      action: action,
      onDetails: entry == null ? null : () => showOutput(entry),
    );
  }

  // Output panel.

  /// Whether the output panel (the log of this tab's git commands) is open.
  bool outputOpen = false;
  double outputHeight = 220;

  /// Whether the panel lists the background refreshes too.
  bool outputShowsBackground = false;

  /// The entry the panel should reveal and expand.
  final outputFocus = ValueNotifier<int?>(null);

  void toggleOutput() {
    outputOpen = !outputOpen;
    _notify();
  }

  /// Opens the output panel, revealing [entry] if given.
  void showOutput([GitLogEntry? entry]) {
    outputOpen = true;
    if (entry != null) {
      if (entry.background) outputShowsBackground = true;
      outputFocus.value = entry.id;
    }
    _notify();
  }

  /// Runs a git command with busy indication, error reporting and a refresh.
  ///
  /// [onError] may take over an error (return true) so it isn't reported.
  Future<bool> run(
    String label,
    Future<void> Function() action, {
    String? success,
    bool Function(Object error)? onError,
  }) async {
    if (locked) {
      app.notify(
        'Start or cancel the interactive rebase first: '
        '${rebaseSession.value!.branch} is read-only meanwhile.',
        warning: true,
      );
      return false;
    }
    busy = label;
    _notify();
    var ok = true;
    Object? error;
    final conflictsBefore = status.conflicted.length;
    try {
      await action();
      if (success != null) app.notify(success);
    } catch (e) {
      ok = false;
      if (onError == null || !onError(e)) error = e;
    } finally {
      busy = null;
      try {
        await refresh();
      } catch (_) {}
      if (error != null) {
        // Stopping on conflicts isn't a failure: it's the next step.
        if (_stoppedOnConflicts(error, conflictsBefore)) {
          _reportConflicts(label);
        } else {
          _reportError(error, label);
        }
      }
      _notify();
    }
    return ok;
  }

  bool _stoppedOnConflicts(Object e, int conflictsBefore) {
    final now = status.conflicted.length;
    if (now == 0) return false;
    if (now > conflictsBefore) return true;
    final text = e is GitException ? '${e.stderr}\n${e.stdout}' : '';
    return text.contains('CONFLICT') || text.contains('could not apply');
  }

  /// Says the operation stopped on conflicts and opens the first one.
  void _reportConflicts(String label) {
    final files = status.conflicted;
    final n = files.length;
    app.notify(
      '$label stopped: $n file${n == 1 ? ' has' : 's have'} conflicts. '
      'Resolve them, then continue.',
      warning: true,
    );
    openWorkingFile(files.first, staged: false);
  }

  /// Applies (or pops) [stash]. Conflicts leave a [stashConflict] until
  /// the user is done with them.
  Future<void> applyStash(StashEntry stash, {required bool pop}) async {
    String? snapshot;
    try {
      snapshot = await repo.snapshotWork();
    } catch (_) {}
    final ok = await run(
      pop ? 'Pop stash' : 'Apply stash',
      () => repo.stashApply(stash.index, pop: pop),
    );
    if (!ok && status.conflicted.isNotEmpty) {
      stashConflict = StashConflict(stash.sha, pop: pop, snapshot: snapshot);
      conflictTotal = status.conflicted.length;
      try {
        conflictSides = await repo.conflictSides(RepoOperation.none);
      } catch (_) {}
      _notify();
    }
  }

  /// After the conflicts of an applied stash are resolved: the changes
  /// become ordinary (unstaged) changes again, and a popped stash is
  /// dropped, as a clean pop would have.
  Future<void> finishStashConflict() async {
    final sc = stashConflict;
    if (sc == null) return;
    await run('Finish stash', () async {
      await repo.unstageAll();
      if (sc.pop) {
        final i = stashes.indexWhere((s) => s.sha == sc.sha);
        if (i >= 0) await repo.stashDrop(stashes[i].index);
      }
    });
    stashConflict = null;
    _notify();
  }

  /// Gives up on the conflicts of an applied stash: the working tree goes
  /// back to how it was before, and the stash stays.
  Future<void> abortStashConflict() async {
    final sc = stashConflict;
    if (sc == null) return;
    if (await run('Abort', () => repo.abortStashApply(sc.sha, sc.snapshot))) {
      stashConflict = null;
      conflictSides = null;
      conflictTotal = 0;
      _notify();
    }
  }

  /// Continues the operation in progress. A merge (cherry-pick, revert)
  /// is committed with the message in the commit box, when there is one.
  Future<void> continueOperation() async {
    final op = operation;
    if (commitFinishesOperation && commitMessage.text.trim().isNotEmpty) {
      await commit();
      return;
    }
    await run('Continue', () => repo.continueOperation(op));
  }

  /// Whether the working copy of [path] still has conflict markers.
  Future<bool> hasConflictMarkers(String path) async {
    final text = await repo.readWorkingText(path);
    return text != null && ConflictedText.hasMarkers(text);
  }

  /// Opens the next conflicted file after [path] (or the first), or
  /// closes the diff when none are left.
  void openNextConflict([String? path]) {
    final files = status.conflicted;
    if (files.isEmpty) {
      closeDiff();
      return;
    }
    final i = files.indexWhere((e) => e.path == path);
    openWorkingFile(files[(i + 1) % files.length], staged: false);
  }

  /// Fetches all remotes. With [forceTags] (or the setting), tags that
  /// moved on the remote replace the local ones; otherwise they're listed
  /// in [movedTags].
  Future<void> fetch({bool auto = false, bool forceTags = false}) async {
    if (fetching) return;
    fetching = true;
    _notify();
    try {
      await repo.fetch(forceTags: forceTags || app.settings.forceTagFetch);
      fetchError = null;
      fetchErrorEntry = null;
      movedTags = const [];
    } catch (e) {
      if (e is GitException && onlyTagsMoved(e)) {
        // Everything else was fetched: not a failure.
        fetchError = null;
        fetchErrorEntry = null;
        movedTags = movedTagsIn(e);
        // A fetch the user asked for offers Force Tag Fetch again.
        if (!auto) _movedTagsAsked = null;
        return;
      }
      fetchError = summarizeGitError(e);
      fetchErrorEntry = e is GitException ? e.entry : null;
      if (!auto) _reportError(e, 'Fetch');
    } finally {
      lastFetch = DateTime.now();
      fetching = false;
      if (!_disposed) {
        try {
          await refresh();
        } catch (_) {}
        _notify();
      }
    }
  }

  Future<void> pull(PullMode mode) => run('Pull', () => repo.pull(mode));

  /// Where [branch] pushes to: its upstream, or else the same name on the
  /// default remote, which the push then sets as its upstream. Null when
  /// there's no remote.
  PushTarget? pushTarget(String branch) {
    String? upstream;
    for (final r in refs) {
      if (r.type == RefType.localBranch && r.name == branch) {
        upstream = r.upstream;
        break;
      }
    }
    if (upstream == null && branch == currentBranch) {
      final u = status.branch.upstream; // e.g. origin/main
      if (u != null) upstream = 'refs/remotes/$u';
    }
    const prefix = 'refs/remotes/';
    if (upstream != null && upstream.startsWith(prefix)) {
      final short = upstream.substring(prefix.length);
      // The longest remote name that prefixes it: remote names can hold
      // slashes too.
      String? remote;
      for (final r in remotes) {
        if (short.startsWith('${r.name}/') &&
            (remote == null || r.name.length > remote.length)) {
          remote = r.name;
        }
      }
      remote ??= short.contains('/')
          ? short.substring(0, short.indexOf('/'))
          : null;
      if (remote != null) {
        return PushTarget(
          remote,
          short.substring(remote.length + 1),
          setUpstream: false,
        );
      }
    }
    final remote = remotes.any((r) => r.name == 'origin')
        ? 'origin'
        : (remotes.isEmpty ? null : remotes.first.name);
    if (remote == null) return null;
    // A branch tracking something that isn't a remote branch keeps it.
    return PushTarget(remote, branch, setUpstream: upstream == null);
  }

  /// Pushes [branch] (default: the current one). A plain push the remote
  /// rejects as non-fast-forward returns [PushOutcome.rejected] without
  /// reporting an error, so the caller can offer a force push.
  Future<PushOutcome> push({String? branch, bool force = false}) async {
    branch ??= currentBranch;
    if (branch == null) {
      app.notify('Cannot push: HEAD is detached', error: true);
      return PushOutcome.failed;
    }
    final target = pushTarget(branch);
    if (target == null) {
      app.notify('No remote configured', error: true);
      return PushOutcome.failed;
    }
    var rejected = false;
    final ok = await run(
      force ? 'Force push' : 'Push',
      () => repo.push(
        branch: branch!,
        remote: target.remote,
        remoteBranch: target.branch,
        setUpstream: target.setUpstream,
        forceWithLease: force,
      ),
      success: 'Pushed $branch to $target',
      onError: (e) =>
          rejected = !force && Repository.isNonFastForwardRejection(e),
    );
    if (ok) return PushOutcome.pushed;
    return rejected ? PushOutcome.rejected : PushOutcome.failed;
  }

  /// Pushes tag [name] to [remote]; [force] replaces a different tag of the
  /// same name there. A plain push the remote rejects because it has
  /// another tag by that name returns [PushOutcome.rejected] quietly.
  Future<PushOutcome> pushTag(
    String name,
    String remote, {
    bool force = false,
  }) async {
    var rejected = false;
    final ok = await run(
      force ? 'Force push tag' : 'Push tag',
      () => repo.pushTag(remote, name, force: force),
      success: 'Pushed tag $name to $remote',
      onError: (e) => rejected = !force && Repository.isTagExistsRejection(e),
    );
    if (ok) return PushOutcome.pushed;
    return rejected ? PushOutcome.rejected : PushOutcome.failed;
  }

  // Staging.

  Future<void> stageEntries(List<StatusEntry> entries) =>
      run('Stage', () => repo.stage(entries.map((e) => e.path).toList()));

  Future<void> unstageEntries(List<StatusEntry> entries) => run(
    'Unstage',
    () => repo.unstage([
      for (final e in entries) ...[e.path, ?e.oldPath],
    ]),
  );

  Future<void> discardEntries(List<StatusEntry> entries) =>
      run('Discard', () => repo.discard(entries));

  /// Applies the selected hunks/lines of the open working diff:
  /// stage (unstaged diff), unstage (staged diff) or discard (unstaged diff).
  Future<void> applySelection(
    Map<int, Set<int>?> selection, {
    bool discard = false,
  }) async {
    final t = diffTarget;
    final d = diff;
    if (t is! WorkingFileTarget || d == null) return;
    await run(discard ? 'Discard' : (t.staged ? 'Unstage' : 'Stage'), () async {
      var fileDiff = d;
      if (!t.staged && t.entry.isUntracked) {
        if (discard) {
          throw GitException(
            const [],
            1,
            'Use "Discard file" to delete an untracked file.',
          );
        }
        // Stage part of a new file: mark intent-to-add, then diff again.
        await repo.intentToAdd(t.entry.path);
        final tracked = StatusEntry(
          path: t.entry.path,
          index: ChangeKind.added,
          worktree: ChangeKind.modified,
        );
        fileDiff = await repo.workingDiff(tracked, staged: false) ?? d;
      }
      if (t.staged) {
        final patch = PatchBuilder.build(
          fileDiff,
          selection: selection,
          reverse: true,
        );
        if (patch == null) return;
        await repo.applyPatch(patch, cached: true, reverse: true);
      } else if (discard) {
        final patch = PatchBuilder.build(
          fileDiff,
          selection: selection,
          reverse: true,
        );
        if (patch == null) return;
        await repo.applyPatch(patch, cached: false, reverse: true);
      } else {
        final patch = PatchBuilder.build(fileDiff, selection: selection);
        if (patch == null) return;
        await repo.applyPatch(patch, cached: true);
      }
    });
  }

  /// Why [commit] can't go ahead now, if it can't.
  String? get commitProblem {
    if (commitMessage.text.trim().isEmpty) return 'Enter a commit message';
    if (!amend && status.staged.isEmpty && !commitFinishesOperation) {
      return 'Nothing staged to commit';
    }
    return null;
  }

  /// Whether [branch] is the repository's main line: main or master.
  static bool isMainBranch(String? branch) =>
      branch == 'main' || branch == 'master';

  Future<bool> commit() async {
    final msg = commitMessage.text.trim();
    if (commitProblem case final problem?) {
      app.notify(problem, error: true);
      return false;
    }
    final ok = await run(
      amend ? 'Amend' : 'Commit',
      () => repo.commit(msg, amend: amend),
    );
    if (ok) {
      commitMessage.clear();
      _preparedMessage = null;
      _amendMessage = null;
      amend = false;
      _notify();
    }
    return ok;
  }

  Future<void> setAmend(bool value) async {
    amend = value;
    _notify(); // ticked at once: the message follows
    if (value && commitMessage.text.trim().isEmpty) {
      try {
        commitMessage.text = _amendMessage = await repo.lastCommitMessage();
      } catch (_) {}
    } else if (!value) {
      // The message it filled in goes with it, unless edited since.
      if (commitMessage.text == _amendMessage) commitMessage.clear();
      _amendMessage = null;
    }
    _notify();
  }
}

int _diffSignature(FileDiff? d) {
  if (d == null) return 0;
  return Object.hashAll([
    d.path,
    d.isBinary,
    for (final h in d.hunks) ...[
      h.header,
      for (final l in h.lines) Object.hash(l.type, l.text),
    ],
  ]);
}

GraphData _buildGraph(
  Uint8List bytes,
  String? wipParent,
  List<StashEntry> stashes,
  int maxCount,
) {
  final commits = parseLog(bytes);
  return layoutGraph(
    commits,
    wipParent: wipParent,
    stashes: stashes,
    truncated: maxCount > 0 && commits.length >= maxCount,
  );
}

/// Lays out [history] with the WIP row (when [wipParent] is set) and the
/// [stashes] as pseudo-commits.
@visibleForTesting
GraphData layoutGraph(
  List<Commit> history, {
  String? wipParent,
  List<StashEntry> stashes = const [],
  bool truncated = false,
}) {
  final commits = mergeStashes(history, stashes);
  final stashBySha = {
    for (final s in stashes)
      if (s.base != null) s.sha: s,
  };
  final hasWip = wipParent != null;
  final off = hasWip ? 1 : 0;
  final layout = GraphLayout.computeFromParents(
    commits.length + off,
    (i) => hasWip && i == 0 ? wipSha : commits[i - off].sha,
    (i) => hasWip && i == 0 ? [wipParent] : commits[i - off].parents,
    isDashed: stashBySha.isEmpty
        ? (i) => hasWip && i == 0
        : (i) =>
              (hasWip && i == 0) ||
              stashBySha.containsKey(commits[i - off].sha),
  );
  return GraphData(
    commits,
    layout,
    hasWip: hasWip,
    history: history,
    stashes: stashBySha,
    truncated: truncated,
  );
}

/// [history] with a pseudo-commit per stash, placed right above the commit
/// it was made on whatever its date, so its line to that commit stays
/// short. Stashes on commits that aren't loaded go at the end. The
/// pseudo-commit's only parent is that commit (its index/untracked parents
/// aren't part of the history).
@visibleForTesting
List<Commit> mergeStashes(List<Commit> history, List<StashEntry> stashes) {
  if (stashes.isEmpty) return history;
  final bases = {
    for (final s in stashes)
      if (s.base != null) s.base!,
  };
  final baseRow = <String, int>{};
  for (var i = 0; i < history.length && baseRow.length < bases.length; i++) {
    if (bases.contains(history[i].sha)) baseRow[history[i].sha] = i;
  }
  final placed = <(int, int, Commit)>[]; // (position, order, pseudo-commit)
  for (final s in stashes) {
    final base = s.base;
    if (base == null) continue;
    final pos = baseRow[base] ?? history.length;
    placed.add((
      pos,
      placed.length,
      Commit(
        sha: s.sha,
        parents: [base],
        authorName: s.authorName,
        authorEmail: s.authorEmail,
        authorTime: s.time,
        subject: s.message,
      ),
    ));
  }
  // Same position: newer stashes (lower index) first.
  placed.sort(
    (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
  );
  final out = <Commit>[];
  var k = 0;
  for (var i = 0; i <= history.length; i++) {
    while (k < placed.length && placed[k].$1 == i) {
      out.add(placed[k++].$3);
    }
    if (i < history.length) out.add(history[i]);
  }
  return out;
}

/// A name for the repository at [path]: its folder's; for a linked
/// worktree of [main], "repo · folder" (the folder without a leading
/// "repo-").
String repoTitle(String path, {String? main}) {
  final name = p.basename(path);
  if (main == null) return name;
  final repoName = p.basename(main);
  var folder = name;
  for (final sep in ['-', '_', '.']) {
    if (folder.startsWith('$repoName$sep') &&
        folder.length > repoName.length + 1) {
      folder = folder.substring(repoName.length + 1);
      break;
    }
  }
  return '$repoName · $folder';
}
