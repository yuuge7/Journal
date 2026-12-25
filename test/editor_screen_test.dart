import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:journal/data/database.dart';
import 'package:journal/main.dart';
import 'package:journal/providers.dart';
import 'package:journal/screens/editor_screen.dart';
import 'package:journal/screens/feed_screen.dart';
import 'package:journal/services/attachment_service.dart';
import 'package:journal/theme/app_theme.dart';
import 'package:journal/widgets/entry_link_sheet.dart';
import 'package:journal/widgets/entry_row.dart';

class _NoAttachments extends AttachmentService {
  @override
  Future<void> sweep(Set<String> referenced) async {}
}

/// One test per bug that shipped, on the screens where it showed.
void main() {
  late AppDatabase db;
  late GlobalKey<NavigatorState> navigator;

  Future<int> seed(
    String text, {
    String title = '',
    String? json,
    DateTime? date,
    bool draft = false,
  }) async => db.insertEntry(
    EntriesCompanion.insert(
      journalId: (await db.select(db.journals).get()).first.id,
      title: Value(title),
      contentJson:
          json ??
          jsonEncode([
            {'insert': '$text\n'},
          ]),
      plainText: Value(text),
      wordCount: Value(countWords(text)),
      entryDate: date ?? DateTime(2026, 3, 4),
      updatedAt: Value(DateTime(2026, 3, 4)),
      isDraft: Value(draft),
    ),
  );

  void phone(WidgetTester tester) {
    tester.view.physicalSize = const Size(600, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 120));
    }
  }

  Future<void> pump(WidgetTester tester, {Widget? home}) async {
    phone(tester);
    navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          attachmentServiceProvider.overrideWithValue(_NoAttachments()),
        ],
        child: MaterialApp(
          navigatorKey: navigator,
          theme: buildTheme(brightness: Brightness.light),
          localizationsDelegates:
              FlutterQuillLocalizations.localizationsDelegates,
          home: home ?? const Scaffold(body: Text('home')),
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> open(WidgetTester tester, [int? id]) async {
    navigator.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => EditorScreen(entryId: id)),
    );
    await settle(tester);
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 7));
    var closed = false;
    db.close().then((_) => closed = true);
    for (var i = 0; i < 20 && !closed; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  QuillController quill(WidgetTester tester) =>
      tester.widget<QuillEditor>(find.byType(QuillEditor).last).controller;

  void type(WidgetTester tester, String text) {
    final q = quill(tester);
    final at = q.selection.baseOffset;
    q.replaceText(
      at,
      0,
      text,
      TextSelection.collapsed(offset: at + text.length),
    );
  }

  setUp(() => db = AppDatabase.withExecutor(NativeDatabase.memory()));

  testWidgets('leaving an untouched template files nothing', (tester) async {
    await db.setSetting(
      'default_template',
      '[{"insert":"How was my day?\\n"}]',
    );
    await pump(tester);
    await open(tester);
    expect(quill(tester).document.toPlainText(), 'How was my day?\n');
    await navigator.currentState!.maybePop();
    await settle(tester);
    expect(find.text('home'), findsOneWidget);
    expect(await db.select(db.entries).get(), isEmpty);
    await finish(tester);
  });

  testWidgets('what is added to a template is kept', (tester) async {
    await db.setSetting(
      'default_template',
      '[{"insert":"How was my day?\\n"}]',
    );
    await pump(tester);
    await open(tester);
    type(tester, 'Fine. ');
    await settle(tester);
    await navigator.currentState!.maybePop();
    await settle(tester);
    final saved = (await db.select(db.entries).get()).single;
    expect(saved.plainText, 'Fine. How was my day?');
    expect(saved.isDraft, isFalse);
    await finish(tester);
  });

  testWidgets('reading an old entry does not change when it was written', (
    tester,
  ) async {
    final id = await seed('An old page');
    await pump(tester);
    await open(tester, id);
    await navigator.currentState!.maybePop();
    await settle(tester);
    final after = (await db.getEntry(id))!;
    expect(after.updatedAt, DateTime(2026, 3, 4));
    expect(after.plainText, 'An old page');
    await finish(tester);
  });

  testWidgets('editing a finished entry is not announced as a recovery', (
    tester,
  ) async {
    final id = await seed('A finished page');
    await pump(tester);
    await open(tester, id);
    type(tester, 'More. ');
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect((await db.getEntry(id))!.isDraft, isTrue);
    expect(find.textContaining('Recovered writing'), findsNothing);
    await finish(tester);
  });

  testWidgets('an entry whose formatting cannot be read still opens', (
    tester,
  ) async {
    final id = await seed('The words survive', json: '[]');
    await pump(tester);
    await open(tester, id);
    expect(quill(tester).document.toPlainText(), 'The words survive\n');
    await finish(tester);
  });

  testWidgets('deleting from the menu keeps unsaved text and offers Undo', (
    tester,
  ) async {
    await pump(tester);
    await open(tester);
    type(tester, 'Not saved yet');
    await tester.pump();
    await tester.tap(find.byTooltip('Entry actions'));
    await settle(tester);
    await tester.tap(find.text('Move to recently deleted'));
    await settle(tester);
    final binned = (await db.select(db.entries).get()).single;
    expect(binned.deletedAt, isNotNull);
    expect(binned.plainText, 'Not saved yet');
    await tester.tap(find.text('Undo'));
    await settle(tester);
    expect((await db.getEntry(binned.id))!.deletedAt, isNull);
    await finish(tester);
  });

  testWidgets('a template asks before it replaces writing', (tester) async {
    final id = await seed('Do not lose this');
    await pump(tester);
    await open(tester, id);
    Future<void> pick() async {
      await tester.tap(find.byTooltip('Entry actions'));
      await settle(tester);
      await tester.tap(find.text('Start from a template'));
      await settle(tester);
      await tester.tap(find.text('Daily Reflection'));
      await settle(tester);
    }

    await pick();
    await tester.tap(find.text('Keep writing'));
    await settle(tester);
    expect(quill(tester).document.toPlainText(), 'Do not lose this\n');
    await pick();
    await tester.tap(find.text('Replace'));
    await settle(tester);
    expect(quill(tester).document.toPlainText(), contains('How was my day?'));
    await finish(tester);
  });

  group('shortcuts', () {
    testWidgets('apply when typed, and Undo gives the text back', (
      tester,
    ) async {
      await pump(tester);
      await open(tester);
      type(tester, '# ');
      await settle(tester);
      final q = quill(tester);
      expect(q.document.toDelta().toJson().toString(), contains('header'));
      while (q.hasUndo &&
          q.document.toDelta().toJson().toString().contains('header')) {
        q.undo();
        await settle(tester);
      }
      expect(
        q.document.toDelta().toJson().toString(),
        isNot(contains('header')),
      );
      await finish(tester);
    });

    testWidgets('moving the cursor does not rewrite a line', (tester) async {
      final id = await seed('- a plain line');
      await pump(tester);
      await open(tester, id);
      quill(tester).updateSelection(
        const TextSelection.collapsed(offset: 2),
        ChangeSource.local,
      );
      await settle(tester);
      expect(quill(tester).document.toPlainText(), '- a plain line\n');
      await finish(tester);
    });

    testWidgets('[[ opens the link sheet once, not again on every tap', (
      tester,
    ) async {
      await seed('Somewhere else', title: 'Other');
      await pump(tester);
      await open(tester);
      type(tester, '[');
      await settle(tester);
      type(tester, '[');
      await settle(tester);
      expect(find.text('Link an entry'), findsOneWidget);
      expect(find.text('Other'), findsOneWidget);
      expect(find.text('Untitled entry'), findsNothing); // this very page
      navigator.currentState!.pop();
      await settle(tester);
      final q = quill(tester);
      q.updateSelection(
        const TextSelection.collapsed(offset: 0),
        ChangeSource.local,
      );
      await settle(tester);
      q.updateSelection(
        const TextSelection.collapsed(offset: 2),
        ChangeSource.local,
      );
      await settle(tester);
      expect(find.text('Link an entry'), findsNothing);
      await finish(tester);
    });
  });

  testWidgets('a link opens its entry, and an older copy never wins', (
    tester,
  ) async {
    final first = await seed('First text', title: 'First');
    final second = await seed('Second text', title: 'Second');
    Future<String> link(int id) async =>
        'journal://entry/${(await db.getEntry(id))!.stableId}';
    await pump(tester);
    await open(tester, first);
    final config = tester.widget<QuillEditor>(find.byType(QuillEditor)).config;
    expect(config.customLinkPrefixes, contains('journal://'));

    config.onLaunchUrl!(await link(second));
    await settle(tester);
    expect(quill(tester).document.toPlainText(), 'Second text\n');
    // …and from there back to the first, which is now open twice.
    tester
        .widget<QuillEditor>(find.byType(QuillEditor).last)
        .config
        .onLaunchUrl!(await link(first));
    await settle(tester);
    type(tester, 'Newer. ');
    await settle(tester);
    for (var i = 0; i < 3; i++) {
      await navigator.currentState!.maybePop();
      await settle(tester);
    }
    expect(find.text('home'), findsOneWidget);
    expect((await db.getEntry(first))!.plainText, 'Newer. First text');
    await finish(tester);
  });

  testWidgets('a pending autosave never runs behind a linked entry', (
    tester,
  ) async {
    final first = await seed('First text', title: 'First');
    final second = await seed('Second text', title: 'Second');
    final link = 'journal://entry/${(await db.getEntry(second))!.stableId}';
    await pump(tester);
    await open(tester, first);
    type(tester, 'More. ');
    await tester.pump(const Duration(milliseconds: 50));
    tester.widget<QuillEditor>(find.byType(QuillEditor)).config.onLaunchUrl!(
      link,
    );
    await settle(tester);
    // Another copy of the first entry saves something newer.
    await db.updateEntry(
      first,
      const EntriesCompanion(plainText: Value('Newer'), isDraft: Value(false)),
    );
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect((await db.getEntry(first))!.plainText, 'Newer');
    await finish(tester);
  });

  testWidgets('tapping the title is not an edit', (tester) async {
    final id = await seed('Some text', title: 'A title');
    await pump(tester);
    await open(tester, id);
    await tester.tap(find.widgetWithText(TextField, 'A title'));
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    final entry = (await db.getEntry(id))!;
    expect(entry.isDraft, isFalse);
    expect(entry.updatedAt, DateTime(2026, 3, 4));
    await finish(tester);
  });

  testWidgets('closing while a recording starts stops the recording', (
    tester,
  ) async {
    const channel = MethodChannel('journal/platform');
    final calls = <String>[];
    final started = Completer<String?>();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'startRecording' ? started.future : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final id = await seed('Some text');
    await pump(tester);
    await open(tester, id);
    await tester.tap(find.byType(PopupMenuButton<String>));
    await settle(tester);
    await tester.tap(find.text('Record voice note'));
    await settle(tester);
    await tester.tap(find.text('Done'));
    await settle(tester);
    started.complete('voice.m4a');
    await settle(tester);
    expect(calls, containsAllInOrder(['startRecording', 'stopRecording']));
    expect(find.text('home'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('a tag typed but not added is applied', (tester) async {
    final id = await seed('Text');
    await pump(tester);
    await open(tester, id);
    await tester.tap(find.text('Add tags'));
    await settle(tester);
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      '#garden',
    );
    await tester.tap(find.text('Apply'));
    await settle(tester);
    expect((await db.tagsForEntry(id)).single.name, 'garden');
    await finish(tester);
  });

  group('feed', () {
    testWidgets('no entry disappears where the collapsed weeks begin', (
      tester,
    ) async {
      // A week that has days on both sides of the 90-day line, whatever day
      // of the week the test runs on.
      final now = DateTime.now();
      for (var ago = 84; ago <= 98; ago++) {
        await seed(
          'Text $ago',
          title: 'Day $ago',
          date: DateTime(now.year, now.month, now.day - ago, 12),
        );
      }
      await pump(tester, home: const FeedScreen());
      tester.view.physicalSize = const Size(600, 9000);
      await settle(tester);
      for (final tile in find.byType(ExpansionTile).evaluate().toList()) {
        await tester.tap(find.byWidget(tile.widget));
        await settle(tester);
      }
      for (var ago = 84; ago <= 98; ago++) {
        expect(
          find.descendant(
            of: find.byType(EntryRow),
            matching: find.text('Day $ago'),
          ),
          findsOneWidget,
          reason: '$ago days ago',
        );
      }
      await finish(tester);
    });

    testWidgets('typing in search keeps the same field on screen', (
      tester,
    ) async {
      await seed('A walk', date: DateTime.now());
      await pump(tester, home: const FeedScreen());
      await tester.tap(find.byTooltip('Search entries'));
      await settle(tester);
      final before = tester.state(find.byType(EditableText));
      await tester.enterText(find.byType(TextField), 'wal');
      await tester.pump();
      expect(find.byType(EditableText), findsOneWidget);
      expect(tester.state(find.byType(EditableText)), same(before));
      await settle(tester);
      expect(tester.state(find.byType(EditableText)), same(before));
      await finish(tester);
    });
  });

  testWidgets('the link sheet field survives typing', (tester) async {
    await seed('A walk', title: 'Walk');
    await pump(tester);
    showEntryLinkSheet(navigator.currentContext!);
    await settle(tester);
    await tester.enterText(find.byType(TextField), 'wal');
    await settle(tester);
    expect(find.text('Walk'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('Back and the keyboard cannot reach behind the lock', (
    tester,
  ) async {
    phone(tester);
    const channel = MethodChannel('journal/platform');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'authenticate' ? true : null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await db.setSetting('app_lock', 'true');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          attachmentServiceProvider.overrideWithValue(_NoAttachments()),
        ],
        child: const JournalApp(),
      ),
    );
    await settle(tester);
    await tester.tap(find.text('Unlock Journal'));
    await settle(tester);
    await tester.tap(find.text('Write').last);
    await settle(tester);
    await tester.enterText(find.byType(TextField).first, 'Private');
    await settle(tester);
    expect(find.byType(EditorScreen), findsOneWidget);

    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await settle(tester);
    expect(find.text('Your private notebook'), findsOneWidget);
    expect(tester.testTextInput.isVisible, isFalse);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(EditorScreen, skipOffstage: false), findsOneWidget);
    await finish(tester);
  });
}
