import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gutter/app/app_controller.dart';
import 'package:gutter/app/settings_store.dart';
import 'package:gutter/app/theme.dart';
import 'package:gutter/git/models.dart' show Commit;
import 'package:gutter/git/rebase_plan.dart';
import 'package:gutter/git/repository.dart';
import 'package:gutter/ui/dialogs/interactive_rebase_dialog.dart';
import 'package:gutter/ui/repo/repo_actions.dart';
import 'package:gutter/ui/repo/repo_tab_controller.dart';
import 'package:gutter/ui/widgets/common.dart' show showContextMenu;

import '../support/temp_repo.dart';

/// main: one, two, three; feature (from one): f1, f2.
void main() {
  late TempRepo t;
  late String one, mainTip, featureTip;
  late RepoTabController tab;
  late List<String> messages;

  setUp(() async {
    t = await TempRepo.create();
    one = t.commit('one', {'a.txt': '1\n'});
    t.git(['checkout', '-q', '-b', 'feature']);
    t.commit('f1', {'f.txt': '1\n'});
    featureTip = t.commit('f2', {'f.txt': '2\n'});
    t.git(['checkout', '-q', 'main']);
    t.commit('two', {'a.txt': '2\n'});
    mainTip = t.commit('three', {'a.txt': '3\n'});
  });
  tearDown(() => t.dispose());

  String sha(String ref) => t.git(['rev-parse', ref]).trim();

  Future<BuildContext> pump(WidgetTester tester) async {
    await tester.runAsync(() async {
      tab = RepoTabController(t.repo, AppController(null, Settings()));
      await tab.load();
    });
    addTearDown(tab.dispose);
    messages = [];
    final sub = tab.app.messages.listen((m) => messages.add(m.text));
    addTearDown(sub.cancel);
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: Builder(
            builder: (c) {
              context = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    return context;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  Future<void> done(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  }

  /// The labels of [entries], shown as a context menu.
  Future<List<String>> labels(
    WidgetTester tester,
    BuildContext context,
    List<PopupMenuEntry<VoidCallback>> entries,
  ) async {
    unawaited(showContextMenu(context, Offset.zero, entries));
    await tester.pumpAndSettle();
    final out = [
      for (final e in find.byType(Text).evaluate())
        (e.widget as Text).data ?? '',
    ];
    await tester.tapAt(const Offset(790, 590));
    await tester.pumpAndSettle();
    return out;
  }

  /// Starts the prepared interactive rebase, every commit picked.
  Future<void> start(WidgetTester tester, BuildContext context) async {
    final session = tab.rebaseSession.value!;
    unawaited(startInteractiveRebase(context, tab, RebasePlan(session.steps)));
    await settle(tester);
  }

  testWidgets('an interactive rebase onto another branch\'s commit lands on '
      'that commit; "from here" is for the current branch\'s own', (
    tester,
  ) async {
    final context = await pump(tester);
    final actions = RepoActions(context, tab);
    Commit commit(String sha) =>
        tab.graph.history.firstWhere((c) => c.sha == sha);

    // What each offers.
    final own = await labels(tester, context, actions.commitMenu(commit(one)));
    expect(own, contains('Interactive rebase main from here…'));
    expect(own, isNot(contains('Interactive rebase main onto this…')));
    final other = await labels(
      tester,
      context,
      actions.commitMenu(commit(featureTip)),
    );
    expect(other, contains('Interactive rebase main onto this…'));
    expect(other, isNot(contains('Interactive rebase main from here…')));
    // Side by side.
    expect(
      other.indexOf('Interactive rebase main onto this…'),
      other.indexOf('Rebase main onto this…') + 1,
    );

    // "From here" on another branch's commit would land on its parent.
    await tester.runAsync(
      () => actions.interactiveRebaseIncluding(commit(featureTip)),
    );
    expect(tab.rebaseSession.value, isNull);
    await tester.pump();
    expect(messages.single, contains("isn't in the history of main"));

    // Onto it: main's own commits, on top of exactly that one.
    await tester.runAsync(
      () => actions.interactiveRebaseOnto(featureTip, 'f2'),
    );
    final session = tab.rebaseSession.value!;
    expect([for (final s in session.steps) s.subject], ['two', 'three']);
    expect((session.branch, session.baseLabel), ('main', 'f2'));
    await start(tester, context);
    expect(sha('main~2'), featureTip);
    expect(sha('feature'), featureTip);
    expect(t.subjects(), ['three', 'two', 'f2', 'f1', 'one']);
    await done(tester);
  });

  testWidgets('another branch checked out while the rebase editor is open: '
      'it is not rebased', (tester) async {
    final context = await pump(tester);
    await tester.runAsync(
      () => showInteractiveRebase(context, tab, one, baseLabel: 'one'),
    );
    final session = tab.rebaseSession.value!;
    // Same commit, another branch: the commit check alone misses it.
    t.git(['checkout', '-q', '-b', 'copy']);
    for (final s in session.steps) {
      s.action = RebaseAction.drop;
    }
    final plan = RebasePlan(session.steps);
    unawaited(startInteractiveRebase(context, tab, plan));
    await settle(tester);
    expect(tab.rebaseSession.value, isNull);
    expect((sha('main'), sha('copy')), (mainTip, mainTip));
    expect(messages.last, contains('HEAD is on copy now'));
    await done(tester);
  });

  testWidgets('a branch\'s menu rebases either one onto the other, and '
      'says which is rewritten', (tester) async {
    final context = await pump(tester);
    final actions = RepoActions(context, tab);
    final feature = tab.refs.firstWhere(
      (r) => r.fullName == 'refs/heads/feature',
    );
    unawaited(showContextMenu(context, Offset.zero, actions.refMenu(feature)));
    await tester.pumpAndSettle();
    expect(find.text('Rebase main onto feature…'), findsOneWidget);
    expect(find.text('Rebase feature onto main…'), findsOneWidget);
    expect(find.text('Interactive rebase main onto feature…'), findsOneWidget);
    expect(find.text('Interactive rebase feature onto main…'), findsOneWidget);
    await tester.tapAt(const Offset(790, 590));
    await tester.pumpAndSettle();

    // The checked-out one onto it: what moves, and what stays.
    unawaited(actions.rebaseOnto('feature', 'feature'));
    await settle(tester);
    expect(find.text('Rebase main onto feature?'), findsOneWidget);
    expect(
      find.textContaining("The 2 commits of main that feature doesn't have"),
      findsOneWidget,
    );
    expect(
      find.textContaining('main is rewritten; feature stays as it is'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect((sha('main'), sha('feature')), (mainTip, featureTip));

    // It onto the checked-out one: checked out, and rebased.
    unawaited(actions.rebaseBranchOntoCurrent(feature));
    await settle(tester);
    expect(find.text('Rebase feature onto main?'), findsOneWidget);
    expect(
      find.textContaining('feature is rewritten; main stays as it is'),
      findsOneWidget,
    );
    await tester.tap(find.text('Rebase feature'));
    await settle(tester);
    expect(sha('main'), mainTip);
    expect(sha('feature~2'), mainTip);
    expect(t.git(['branch', '--show-current']).trim(), 'feature');
    expect(t.subjects(), ['f2', 'f1', 'three', 'two', 'one']);
    await done(tester);
  });

  test(
    'rebase, merge and reset refuse when HEAD moved since confirmed',
    () async {
      final confirmed = await t.repo.head();
      expect(confirmed, (branch: 'main', sha: mainTip));
      t.git(['checkout', '-q', 'feature']);
      for (final run in [
        () => t.repo.rebase('main', expect: confirmed),
        () => t.repo.merge('main', expect: confirmed),
        () => t.repo.reset(one, ResetMode.hard, expect: confirmed),
      ]) {
        await expectLater(run(), throwsA(isA<HeadMovedException>()));
      }
      expect((sha('main'), sha('feature')), (mainTip, featureTip));
      // Where it was confirmed, it runs.
      await t.repo.rebase('main', expect: await t.repo.head());
      expect(sha('feature~2'), mainTip);
    },
  );

  testWidgets('interactive rebase of another branch onto the current one: '
      'checked out, then edited', (tester) async {
    final context = await pump(tester);
    final feature = tab.refs.firstWhere(
      (r) => r.fullName == 'refs/heads/feature',
    );
    await tester.runAsync(
      () =>
          RepoActions(context, tab).interactiveRebaseBranchOntoCurrent(feature),
    );
    await settle(tester);
    final session = tab.rebaseSession.value!;
    expect((session.branch, session.baseLabel), ('feature', 'main'));
    expect([for (final s in session.steps) s.subject], ['f1', 'f2']);
    await start(tester, context);
    expect(sha('main'), mainTip);
    expect(sha('feature~2'), mainTip);
    expect(t.subjects(), ['f2', 'f1', 'three', 'two', 'one']);
    await done(tester);
  });
}
