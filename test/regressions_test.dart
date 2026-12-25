import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:journal/data/database.dart';
import 'package:journal/screens/calendar_screen.dart';
import 'package:journal/services/attachment_service.dart';
import 'package:journal/services/backup_service.dart';
import 'package:journal/services/readable_export_service.dart';
import 'package:journal/theme/tokens.dart';
import 'package:journal/widgets/formatting.dart';

/// One test per bug that shipped, below the level of a screen.
void main() {
  late AppDatabase db;
  late Directory temp;
  late AttachmentService attachments;
  late BackupService backup;
  late int journal;

  setUp(() async {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    temp = await Directory.systemTemp.createTemp('journal_regressions');
    attachments = AttachmentService(
      directory: await Directory('${temp.path}/attachments').create(),
    );
    backup = BackupService(db, attachments, tempDirectory: temp);
    journal = (await db.select(db.journals).get()).single.id;
  });
  tearDown(() async {
    await db.close();
    await temp.delete(recursive: true);
  });

  Future<int> entry(String text, {int? into}) => db.insertEntry(
    EntriesCompanion.insert(
      journalId: into ?? journal,
      contentJson: jsonEncode([
        {'insert': '$text\n'},
      ]),
      plainText: Value(text),
      entryDate: DateTime(2026, 10, 30),
    ),
  );

  group('notebooks', () {
    test('a new entry never defaults into a deleted notebook', () async {
      final travel = await db.createJournal('Travel', 1, 'T');
      await db.deleteJournal(journal);
      expect(await db.defaultJournalId(), travel);
      await db.archiveJournal(travel, true);
      final work = await db.createJournal('Work', 1, 'W');
      expect(await db.defaultJournalId(), work);
    });

    test(
      'there is a default notebook even when every one is deleted',
      () async {
        await db.deleteJournal(journal);
        final id = await db.defaultJournalId();
        expect(id, isNot(journal));
        expect((await db.watchJournals().first).single.id, id);
      },
    );

    test('a new notebook goes after a custom order', () async {
      final b = await db.createJournal('B', 1, 'B');
      final c = await db.createJournal('C', 1, 'C');
      await db.reorderJournals([c, b, journal]);
      final d = await db.createJournal('D', 1, 'D');
      expect((await db.watchJournals().first).map((j) => j.id), [
        c,
        b,
        journal,
        d,
      ]);
    });

    test('restoring an entry brings its deleted notebook back', () async {
      final id = await entry('Kept');
      await db.deleteEntry(id);
      await db.deleteJournal(journal);
      await db.restoreEntry(id);
      expect((await db.watchFeed().first).single.id, id);
    });

    test('names over the limit once emoji are counted are shortened', () async {
      final id = await db.createJournal('🌱' * 64, 1, 'J');
      final name = (await db.select(db.journals).get())
          .firstWhere((j) => j.id == id)
          .name;
      expect(name, '🌱' * 32);
    });
  });

  group('tags and search', () {
    test('% and _ in a search are characters, not wildcards', () async {
      final id = await entry('Nothing in common');
      await db.setEntryTags(id, [await db.ensureTag('garden')]);
      expect(await db.watchFeed(search: 'g_rden').first, isEmpty);
      expect(await db.watchFeed(search: 'g%n').first, isEmpty);
      expect(await db.watchFeed(search: 'garden').first, hasLength(1));
      await db.setEntryTags(id, [await db.ensureTag('to_do')]);
      expect(await db.watchFeed(search: 'to_do').first, hasLength(1));
    });

    test('words written with combining marks are found', () async {
      await entry('आज हिन्दी में लिखा');
      expect(await db.watchFeed(search: 'हिन्दी').first, hasLength(1));
    });

    test('bulk tagging drops the # the reader typed', () async {
      final id = await entry('A');
      await db.bulkTag({id}, ' #memory ');
      expect((await db.tagsForEntry(id)).single.name, 'memory');
    });

    test('the same tag twice on one entry is stored once', () async {
      final id = await entry('A');
      final tag = await db.ensureTag('x');
      await db.setEntryTags(id, [tag, tag]);
      expect(await db.tagsForEntry(id), hasLength(1));
    });
  });

  group('text on a row', () {
    TextSpan highlight(String text, String query) => highlightedPreview(
      text,
      query,
      const Color(0xFF000000),
      const Color(0xFFFFFFFF),
    );

    test('letters that change length in lower case do not break it', () {
      final span = highlight('İİİ abc', 'abc');
      expect(span.toPlainText(), 'İİİ abc');
      expect((span.children![1] as TextSpan).text, 'abc');
    });

    test('a preview never starts on half an emoji', () {
      for (var pad = 40; pad < 44; pad++) {
        final preview = entryPreview(
          '${'a' * pad}${'🌱' * 30} needle',
          query: 'needle',
        );
        expect(preview.runes.any((r) => r >= 0xD800 && r <= 0xDFFF), isFalse);
      }
    });

    test('one of something is not many', () {
      expect(formatGap(1), 'nothing for a day');
      expect(formatGap(35), 'nothing for a month');
      expect(
        formatBackfill(DateTime(2026, 1, 1), DateTime(2026, 2, 5)),
        'written a month later',
      );
      expect(
        formatBackfill(DateTime(2025, 1, 1), DateTime(2026, 1, 2)),
        'written a year later',
      );
      expect(
        formatBackfill(DateTime(2020, 1, 1), DateTime(2026, 1, 2)),
        'written years later',
      );
    });
  });

  test('dates stay readable however long was spent writing that day', () {
    for (final t in [JournalTokens.light, JournalTokens.dark]) {
      for (var i = 0; i <= 20; i++) {
        final fill = Color.lerp(t.spine, t.spineWeight, i / 20)!;
        final ink = readableOn(fill, [t.ink, t.ground]);
        final a = ink.computeLuminance(), b = fill.computeLuminance();
        final ratio = a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05);
        expect(ratio, greaterThanOrEqualTo(4.5), reason: 'step $i');
      }
    }
  });

  test('PDF blocks keep words and emoji whole', () {
    final words = List.generate(400, (i) => 'word$i').join(' ');
    expect(pdfBlocks(words).join(' '), words);
    expect(pdfBlocks(words).every((b) => b.length <= 800), isTrue);
    final emoji = 'a${'🌱' * 900}';
    expect(pdfBlocks(emoji).join(), emoji);
    for (final block in pdfBlocks(emoji)) {
      expect(block.runes.any((r) => r >= 0xD800 && r <= 0xDFFF), isFalse);
    }
    expect(pdfBlocks('one\n\n\ntwo'), ['one', 'two']);
  });

  group('backup', () {
    test('an empty journal can be backed up and restored', () async {
      final file = await backup.export('password one');
      expect(await backup.import(file, 'password one'), 0);
    });

    test('a lost photo is reported, and does not block the backup', () async {
      final id = await entry('Has a photo');
      await db.addAttachment(id, 'gone.jpg');
      await (await attachments.fileFor('here.jpg')).writeAsBytes([1, 2]);
      await db.addAttachment(id, 'here.jpg');
      var missing = 0;
      final file = await backup.export(
        'password one',
        onMissingFiles: (n) => missing = n,
      );
      expect(missing, 1);
      await db.updateEntry(id, const EntriesCompanion(title: Value('x')));
      expect(
        await backup.import(
          file,
          'password one',
          duplicates: DuplicatePolicy.replace,
        ),
        1,
      );
      expect(await db.attachmentsForEntry(id), hasLength(1));
    });

    test('two notebooks with one name survive a round trip', () async {
      final twin = await db.createJournal('Personal', 2, 'P');
      await entry('First');
      await entry('Second', into: twin);
      final file = await backup.export('password one');
      expect(await backup.import(file, 'password one'), 0);
      expect(await db.select(db.journals).get(), hasLength(2));

      final fresh = AppDatabase.withExecutor(NativeDatabase.memory());
      addTearDown(fresh.close);
      await BackupService(
        fresh,
        attachments,
        tempDirectory: temp,
      ).import(file, 'password one');
      expect(await fresh.select(fresh.journals).get(), hasLength(2));
      final entries = await fresh.watchFeed().first;
      expect(entries.map((e) => e.journalId).toSet(), hasLength(2));
    });

    test('restored entries are never hidden in a deleted notebook', () async {
      await entry('Wanted back');
      final file = await backup.export('password one');
      await db.deleteJournal(journal);
      await backup.import(file, 'password one');
      expect(await db.watchFeed().first, hasLength(1));
    });

    test('a deleted notebook in a backup stays deleted', () async {
      final travel = await db.createJournal('Travel', 1, 'T');
      await entry('Thrown away', into: travel);
      await db.deleteJournal(travel);
      final file = await backup.export('password one');

      final other = AppDatabase.withExecutor(NativeDatabase.memory());
      addTearDown(other.close);
      await other.createJournal('Travel', 1, 'T');
      await BackupService(
        other,
        attachments,
        tempDirectory: temp,
      ).import(file, 'password one');
      expect(await other.watchFeed().first, isEmpty);
      expect(await other.watchDeletedJournals().first, hasLength(1));
    });

    test('leftovers are cleared, other files and fresh ones are not', () async {
      final work = await Directory(
        '${temp.path}/journal-0f8fad5b-d9cb-469f-a165-70867728950e',
      ).create();
      await File('${work.path}/plain.zip').writeAsString('secret');
      final names = [
        'journal-1700000000000.pdf',
        'journal-1700000000000.md.zip',
        'import-1700000000000.mjbackup',
        'voice-1700000000000.m4a',
      ];
      for (final n in [...names, 'journal.sqlite', 'other.pdf']) {
        await File('${temp.path}/$n').writeAsString('x');
      }
      await BackupService.clearStaleFiles(temp);
      expect(await work.exists(), isTrue, reason: 'still fresh');
      await BackupService.clearStaleFiles(
        temp,
        olderThan: const Duration(seconds: -5),
      );
      expect(await work.exists(), isFalse);
      for (final n in names) {
        expect(await File('${temp.path}/$n').exists(), isFalse, reason: n);
      }
      expect(await File('${temp.path}/journal.sqlite').exists(), isTrue);
      expect(await File('${temp.path}/other.pdf').exists(), isTrue);
      expect(await Directory('${temp.path}/attachments').exists(), isTrue);
    });
  });
}
