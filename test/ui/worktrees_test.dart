import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gutter/app/app_controller.dart';
import 'package:gutter/app/settings_store.dart';
import 'package:gutter/app/theme.dart';
import 'package:gutter/git/repository.dart';
import 'package:gutter/ui/repo/repo_tab_controller.dart';
import 'package:gutter/ui/shell/home_tab.dart';
import 'package:gutter/ui/sidebar/sidebar.dart';
import 'package:path/path.dart' as p;

import '../support/temp_repo.dart';

void main() {
  late TempRepo t;
  late Directory added;
  late String feature, review, gone;

  setUp(() async {
    t = await TempRepo.create();
    added = Directory(
      (await Directory.systemTemp.createTemp('gutter_wt_'))
          .resolveSymbolicLinksSync(),
    );
    feature = p.join(added.path, 'feature');
    review = p.join(added.path, 'review');
    gone = p.join(added.path, 'gone');
    t.commit('one', {'a.txt': '1\n'});
    t.commit('two', {'a.txt': '2\n'});
  });
  tearDown(() {
    t.dispose();
    added.deleteSync(recursive: true);
  });

  Future<RepoTabController> pumpSidebar(WidgetTester tester) async {
    late RepoTabController tab;
    await tester.runAsync(() async {
      tab = RepoTabController(t.repo, AppController(null, Settings()));
      await tab.load();
    });
    addTearDown(tab.dispose);
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: ListenableBuilder(
              listenable: tab,
              builder: (_, _) => Sidebar(tab: tab),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return tab;
  }

  Finder row(String path) => find.byKey(ValueKey('worktree:$path'));

  testWidgets('one working tree: no section', (tester) async {
    await pumpSidebar(tester);
    expect(find.text('WORKTREES'), findsNothing);
  });

  testWidgets('worktrees: listed with what they have checked out; a double '
      'click opens one', (tester) async {
    t.git(['worktree', 'add', '-q', '-b', 'feature', feature]);
    t.git(['worktree', 'add', '-q', '--detach', review, 'HEAD~1']);
    t.git(['worktree', 'lock', '--reason', 'on usb', review]);
    t.git(['worktree', 'add', '-q', '-b', 'old', gone]);
    Directory(gone).deleteSync(recursive: true);
    final tab = await pumpSidebar(tester);

    expect(find.text('WORKTREES'), findsOneWidget);
    for (final path in [t.path, feature, review, gone]) {
      expect(row(path), findsOneWidget, reason: path);
    }
    // What each has: a branch, or a detached commit (and a lock).
    String? trailing(String path) => tester
        .widgetList<Text>(
          find.descendant(of: row(path), matching: find.byType(Text)),
        )
        .last
        .data;
    expect(trailing(t.path), 'main');
    expect(trailing(feature), 'feature');
    expect(trailing(review), startsWith('detached '));
    expect(
      find.descendant(
        of: row(review),
        matching: find.byIcon(Icons.lock_outline),
      ),
      findsOneWidget,
    );
    // The current one, checked; a missing one, marked so.
    expect(
      find.descendant(of: row(t.path), matching: find.byIcon(Icons.check)),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: row(gone),
        matching: find.byIcon(Icons.folder_off_outlined),
      ),
      findsOneWidget,
    );

    // A click: its commit in the graph.
    await tester.tap(row(review));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tab.selectedSha, t.git(['rev-parse', 'HEAD~1']).trim());

    // The menu: open it, in apps, or copy its path.
    await tester.tap(row(feature), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsOneWidget);
    expect(find.text('Copy path'), findsOneWidget);
    await tester.tapAt(const Offset(1100, 850));
    await tester.pumpAndSettle();

    // A double click: open in a tab of its own.
    await tester.tap(row(feature));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(row(feature));
    await tester.pump();
    // (Git answers in real time; what it starts, on the test's clock.)
    for (var i = 0; i < 20 && tab.app.tabs.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect([for (final o in tab.app.tabs) o.repo.path], [feature]);

    // (Its timers go with it.)
    tab.app.closeTabs(List.of(tab.app.tabs));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a branch checked out in another worktree: marked, and its '
      'checkout opens that worktree', (tester) async {
    t.git(['worktree', 'add', '-q', '-b', 'feature', feature]);
    final tab = await pumpSidebar(tester);
    expect(find.byKey(const ValueKey('in-worktree-feature')), findsOneWidget);
    expect(find.byKey(const ValueKey('in-worktree-main')), findsNothing);

    Future<void> doubleClick(Finder f) async {
      await tester.tap(f);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    // Instead of git's refusal, the worktree: kept here, when cancelled.
    final branch = find.byKey(const ValueKey('refs/heads/feature'));
    await doubleClick(branch);
    expect(find.text('feature is in another worktree'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tab.app.tabs, isEmpty);
    expect(t.git(['branch', '--show-current']).trim(), 'main');

    await doubleClick(branch);
    await tester.tap(find.text('Open feature'));
    for (var i = 0; i < 20 && tab.app.tabs.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect([for (final o in tab.app.tabs) o.repo.path], [feature]);

    tab.app.closeTabs(List.of(tab.app.tabs));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a worktree tab is named after its repository, too', (
    tester,
  ) async {
    final sibling = '${t.path}-login';
    addTearDown(() => Directory(sibling).deleteSync(recursive: true));
    t.git(['worktree', 'add', '-q', '-b', 'feature', feature]);
    t.git(['worktree', 'add', '-q', '-b', 'login', sibling]);
    final repoName = p.basename(t.path);
    Future<String> nameOf(String path) async {
      final tab = RepoTabController(
        Repository(path),
        AppController(null, Settings()),
      );
      await tab.load();
      tab.dispose();
      return tab.name;
    }

    await tester.runAsync(() async {
      expect(await nameOf(t.path), repoName);
      expect(await nameOf(feature), '$repoName · feature');
      // (Not "repo · repo-login".)
      expect(await nameOf(sibling), '$repoName · login');
    });
  });

  testWidgets('worktrees: made from a branch, removed (changes only when '
      'confirmed again), and pruned', (tester) async {
    final sibling = '${t.path}-feature';
    addTearDown(() {
      if (Directory(sibling).existsSync()) {
        Directory(sibling).deleteSync(recursive: true);
      }
    });
    t.git(['branch', 'feature']);
    t.git(['worktree', 'add', '-q', '-b', 'old', gone]);
    Directory(gone).deleteSync(recursive: true);
    final tab = await pumpSidebar(tester);

    /// Lets git answer, then shows what it said.
    Future<void> settle() async {
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
    }

    Future<void> menu(Finder f, String item) async {
      await tester.tap(f, buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text(item));
      await tester.pumpAndSettle();
    }

    // From a branch's menu: a folder beside this one, named after it.
    await menu(
      find.byKey(const ValueKey('refs/heads/feature')),
      'Check out in a new worktree…',
    );
    expect(find.text('Check out feature in a new worktree'), findsOneWidget);
    expect(find.text(sibling), findsOneWidget);
    await tester.tap(find.text('Create worktree'));
    await settle();
    expect(Directory(sibling).existsSync(), isTrue);
    expect(tab.worktreeOf('feature')?.path, sibling);
    expect([for (final o in tab.app.tabs) o.repo.path], [sibling]);

    // Removed: its tab goes too; with changes, only when asked again.
    File(p.join(sibling, 'new.txt')).writeAsStringSync('x\n');
    await menu(row(sibling), 'Remove…');
    expect(
      find.text('Remove the worktree ${p.basename(sibling)}?'),
      findsOneWidget,
    );
    await tester.tap(find.text('Remove'));
    await settle();
    expect(tab.app.tabs, isEmpty);
    expect(find.text('${p.basename(sibling)} has changes'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle();
    expect(Directory(sibling).existsSync(), isTrue);
    await menu(row(sibling), 'Remove…');
    await tester.tap(find.text('Remove'));
    await settle();
    await tester.tap(find.text('Remove anyway'));
    await settle();
    expect(Directory(sibling).existsSync(), isFalse);
    expect(row(sibling), findsNothing);
    // (The branch stays.)
    expect(t.git(['branch', '--list', 'feature']), contains('feature'));

    // The ones whose folders are gone: pruned from the header.
    expect(row(gone), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('prune-worktrees')));
    await settle();
    expect(row(gone), findsNothing);
    expect(find.text('WORKTREES'), findsNothing);

    tab.app.closeTabs(List.of(tab.app.tabs));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('the dashboard lists worktrees under their repository', (
    tester,
  ) async {
    final sibling = '${t.path}-login';
    addTearDown(() => Directory(sibling).deleteSync(recursive: true));
    t.git(['worktree', 'add', '-q', '-b', 'feature', feature]);
    t.git(['worktree', 'add', '-q', '-b', 'login', sibling]);
    // An unrelated one, in between by name.
    final other = await tester.runAsync(TempRepo.create);
    addTearDown(other!.dispose);
    final app = AppController(
      null,
      Settings()
        ..knownRepos = [feature, sibling, other.path, t.path]
        ..recentRepos = [sibling],
    );
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(body: HomeTab(app: app)),
      ),
    );
    await tester.pump();

    final repoName = p.basename(t.path);
    double top(String path) =>
        tester.getTopLeft(find.byKey(ValueKey('repo:$path')).last).dy;
    double left(String path) => tester
        .getTopLeft(
          find
              .descendant(
                of: find.byKey(ValueKey('repo:$path')).last,
                matching: find.byType(Icon),
              )
              .first,
        )
        .dx;
    // Its worktrees right after it, indented, by folder.
    final order = [t.path, feature, sibling]
      ..sort((a, b) => top(a).compareTo(top(b)));
    expect(order, [t.path, feature, sibling]);
    expect(top(sibling) - top(t.path), lessThan(100));
    expect(left(feature), greaterThan(left(t.path)));
    expect(left(other.path), left(t.path));
    expect(find.text(p.basename(sibling)), findsOneWidget);
    expect(find.text('ALL REPOSITORIES (2)'), findsOneWidget);
    // In recents, named after both.
    expect(find.text('$repoName · login'), findsOneWidget);
  });
}
