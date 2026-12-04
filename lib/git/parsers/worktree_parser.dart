import '../models.dart';

/// The worktrees in `git worktree list --porcelain` output: blank-line
/// separated records, the main working tree first.
List<Worktree> parseWorktrees(String out) {
  final trees = <Worktree>[];
  for (final record in out.split(RegExp(r'\n\s*\n'))) {
    String? path, head, branch, locked, prunable;
    var bare = false;
    for (final line in record.split('\n')) {
      final space = line.indexOf(' ');
      final key = space < 0 ? line : line.substring(0, space);
      final value = space < 0 ? '' : line.substring(space + 1);
      switch (key) {
        case 'worktree':
          path = value;
        case 'HEAD':
          head = value;
        case 'branch':
          branch = value.startsWith('refs/heads/')
              ? value.substring('refs/heads/'.length)
              : value;
        case 'bare':
          bare = true;
        case 'locked':
          locked = value;
        case 'prunable':
          prunable = value;
      }
    }
    if (path == null) continue;
    trees.add(
      Worktree(
        path: path,
        head: head,
        branch: branch,
        bare: bare,
        main: trees.isEmpty,
        locked: locked,
        prunable: prunable,
      ),
    );
  }
  return trees;
}
