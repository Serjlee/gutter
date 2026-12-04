import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gutter/git/parsers/worktree_parser.dart';
import 'package:gutter/git/repository.dart';
import 'package:path/path.dart' as p;

import '../support/temp_repo.dart';

void main() {
  test('worktrees, as `git worktree list --porcelain` lists them', () {
    final trees = parseWorktrees('''
worktree /work/gutter
HEAD c3bb6b77350390bee39444efd17a005910ed70d8
branch refs/heads/main

worktree /work/gutter-detached
HEAD c3bb6b77350390bee39444efd17a005910ed70d8
detached
locked on usb

worktree /work/gutter-feature
HEAD c3bb6b77350390bee39444efd17a005910ed70d8
branch refs/heads/feature/login

worktree /work/gone
HEAD c3bb6b77350390bee39444efd17a005910ed70d8
branch refs/heads/gone
prunable gitdir file points to non-existent location

''');
    expect(
      [for (final t in trees) t.name],
      ['gutter', 'gutter-detached', 'gutter-feature', 'gone'],
    );
    final [main, detached, feature, gone] = trees;
    expect((main.main, main.branch), (true, 'main'));
    expect((detached.main, detached.branch), (false, null));
    expect(detached.locked, 'on usb');
    expect(feature.branch, 'feature/login');
    expect(feature.locked, isNull);
    expect(gone.prunable, 'gitdir file points to non-existent location');
    // Locked without a reason.
    expect(
      parseWorktrees('worktree /a\nHEAD 1\nbranch refs/heads/x\nlocked\n')
          .single
          .locked,
      '',
    );
    expect(parseWorktrees(''), isEmpty);
  });

  test('a repository lists its worktrees, and shares its git folder', () async {
    final t = await TempRepo.create();
    final added = await Directory.systemTemp.createTemp('gutter_wt_');
    addTearDown(() {
      t.dispose();
      added.deleteSync(recursive: true);
    });
    t.commit('one', {'a.txt': '1\n'});
    final feature = p.join(added.resolveSymbolicLinksSync(), 'feature');
    t.git(['worktree', 'add', '-q', '-b', 'feature', feature]);

    final trees = await t.repo.worktrees();
    expect(
      [for (final w in trees) (w.path, w.branch, w.main)],
      [(t.path, 'main', true), (feature, 'feature', false)],
    );

    // Seen from the worktree: the same list, and the main git folder as
    // the shared one.
    final other = Repository(feature);
    expect(await other.worktrees(), trees);
    expect(await other.commonDir(), p.join(t.path, '.git'));
    expect(await other.gitDir(), isNot(p.join(t.path, '.git')));
    expect(await t.repo.commonDir(), p.join(t.path, '.git'));
    // Which repository it belongs to, without asking git.
    expect(other.mainWorktreePath, t.path);
    expect(t.repo.mainWorktreePath, isNull);
  });

  test('worktrees: added with a new branch, locked, removed', () async {
    final t = await TempRepo.create();
    final added = await Directory.systemTemp.createTemp('gutter_wt_');
    addTearDown(() {
      t.dispose();
      added.deleteSync(recursive: true);
    });
    t.commit('one', {'a.txt': '1\n'});
    final folder = p.join(added.resolveSymbolicLinksSync(), 'x');
    await t.repo.addWorktree(folder, 'x', newBranchFrom: 'HEAD');
    await t.repo.lockWorktree(folder, reason: 'away');
    final w = (await t.repo.worktrees()).last;
    expect((w.path, w.branch, w.locked), (folder, 'x', 'away'));
    await t.repo.unlockWorktree(folder);
    await t.repo.removeWorktree(folder);
    expect(await t.repo.worktrees(), hasLength(1));
    expect(Directory(folder).existsSync(), isFalse);
  });
}
