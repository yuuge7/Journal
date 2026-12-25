import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:rxdart/rxdart.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/database.dart';
import '../data/templates.dart';
import '../services/platform_service.dart';
import '../providers.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../widgets/formatting.dart';
import '../widgets/mood_meter.dart';
import '../widgets/template_sheet.dart';
import '../widgets/entry_link_sheet.dart';
import '../widgets/undo_snack_bar.dart';

class EditorScreen extends ConsumerStatefulWidget {
  const EditorScreen({
    super.key,
    this.entryId,
    this.initialDate,
    this.journalId,
  });

  /// null = new entry.
  final int? entryId;
  final DateTime? initialDate;
  final int? journalId;

  @override
  ConsumerState<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends ConsumerState<EditorScreen>
    with WidgetsBindingObserver {
  QuillController? _quill;
  final _titleController = TextEditingController();
  final _editorFocus = FocusNode();

  int? _entryId;
  int? _journalId;
  late DateTime _entryDate;
  int? _mood;
  bool _isDraft = true;
  int _savedWritingSeconds = 0;
  List<Tag> _tags = [];

  /// Fires on any edit; debounced into the auto-save.
  final _dirty = PublishSubject<void>();
  StreamSubscription? _autoSaveSub;
  StreamSubscription? _docSub;
  final _stopwatch = Stopwatch();
  final _wordCount = ValueNotifier<int>(0);
  DateTime? _lastSavedAt;
  Timer? _ticker;
  bool _focusMode = false;
  bool _saveFailed = false;
  int _revision = 0;
  int _savedRevision = -1;
  bool _hasEdited = false;
  StreamSubscription? _dirtySub;
  bool _closing = false;

  /// The entry was a draft when it was opened, so the last session on it did
  /// not end cleanly. Autosave marks every entry a draft while it is edited;
  /// that is not a recovery and must not be announced as one.
  bool _recovered = false;

  /// Text of the template a new entry started from. Until something is added
  /// to it there is nothing of the writer's own to keep.
  String? _templateText;

  /// The app is in front, and no other full screen covers this one.
  bool _foreground = true;
  bool _uncovered = true;
  Future<void>? _voiceTask;
  bool _recording = false;
  bool _hasAttachments = false;
  late final AppDatabase _database;
  String? _location;
  String? _inlineTag;
  bool _shortcutBusy = false;
  DateTime _createdAt = DateTime.now();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncClock();
    if (!_foreground) {
      if (_recording && !_closing) _voice();
      // A covered page was saved before it was left, and may be older than the
      // copy open on top of it.
      if (_quill != null && _uncovered && !_isUntouched && !_closing) {
        _persist(draft: _isDraft || _hasEdited).catchError((Object e) {});
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Tickers are muted for a route that another full screen covers, and for
    // everything behind the app lock. Neither is time spent at this page.
    _uncovered = TickerMode.valuesOf(context).enabled;
    _syncClock();
  }

  void _syncClock() {
    if (_foreground && _uncovered && !_closing) {
      _stopwatch.start();
    } else {
      _stopwatch.stop();
    }
  }

  /// The text between the start of the line and the cursor.
  (int, String)? _linePrefix() {
    final q = _quill!;
    final offset = q.selection.baseOffset;
    final plain = q.document.toPlainText();
    if (offset < 0 || offset > plain.length) return null;
    final start = plain.lastIndexOf('\n', offset > 0 ? offset - 1 : 0) + 1;
    return (start, plain.substring(start.clamp(0, offset), offset));
  }

  void _updateInlineTag() {
    if (_shortcutBusy || _quill == null || !mounted) return;
    final line = _linePrefix();
    if (line == null) return;
    final tag = RegExp(
      r'(?:^|\s)#([\p{L}\p{N}\p{M}_-]*)$',
      unicode: true,
    ).firstMatch(line.$2)?.group(1);
    if (_inlineTag != tag) setState(() => _inlineTag = tag);
  }

  /// Applies `# `, `- `, `[[` and the like, right after they are typed.
  ///
  /// Only ever called for typing. Reacting to the cursor alone turned a line
  /// that already began with "- " into a list when it was tapped, undid every
  /// Undo of a shortcut, and reopened the link sheet as soon as it was closed.
  void _documentShortcuts() {
    if (_shortcutBusy || _quill == null) return;
    final q = _quill!;
    final line = _linePrefix();
    if (line == null) return;
    final (start, prefix) = line;
    final markers = <String, Attribute>{
      '# ': Attribute.h1,
      '## ': Attribute.h2,
      '- ': Attribute.ul,
      '1. ': Attribute.ol,
      '> ': Attribute.blockQuote,
    };
    final attribute = markers[prefix];
    if (attribute != null) {
      _shortcutBusy = true;
      q.replaceText(
        start,
        prefix.length,
        '',
        TextSelection.collapsed(offset: start),
      );
      q.formatSelection(attribute);
      _shortcutBusy = false;
    }
    if (prefix.endsWith('[[') && !_shortcutBusy) {
      _shortcutBusy = true;
      _linkEntry().whenComplete(() => _shortcutBusy = false);
    }
  }

  Future<void> _linkEntry() async {
    if (_entryId == null && !_isUntouched) {
      // The sheet leaves this entry out by its id, so it needs to have one.
      try {
        await _persist(draft: true);
      } catch (_) {
        // The footer says the save failed; linking still works.
      }
      if (!mounted || _closing) return;
    }
    final chosen = await showEntryLinkSheet(context, excludeId: _entryId);
    if (chosen == null || _quill == null || !mounted) return;
    final q = _quill!;
    final plain = q.document.toPlainText();
    // No cursor yet when the menu is used before the page is tapped.
    final last = plain.isEmpty ? 0 : plain.length - 1;
    final cursor = q.selection.baseOffset;
    final offset = cursor < 0 || cursor > last ? last : cursor;
    final remove = offset >= 2 && plain.substring(offset - 2, offset) == '[['
        ? 2
        : 0;
    final label = chosen.title.isEmpty
        ? DateFormat.yMMMd().format(chosen.entryDate)
        : chosen.title;
    q.replaceText(
      offset - remove,
      remove,
      label,
      TextSelection.collapsed(offset: offset - remove + label.length),
    );
    q.formatText(
      offset - remove,
      label.length,
      LinkAttribute('journal://entry/${chosen.stableId}'),
    );
  }

  Future<void> _saveTemplate() async {
    final db = ref.read(databaseProvider);
    final name = _titleController.text.trim().isEmpty
        ? 'My template'
        : _titleController.text.trim();
    final templates = jsonDecode(await db.setting('templates') ?? '[]') as List;
    templates.removeWhere((t) => t['name'] == name);
    templates.add({
      'name': name,
      'delta': jsonEncode(_quill!.document.toDelta().toJson()),
    });
    await db.setSetting('templates', jsonEncode(templates));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Saved as a writing template')),
      );
    }
  }

  /// Starts or stops a voice note. Closing the editor waits for a stop that is
  /// already under way, so its write cannot land after the final save and
  /// leave the entry marked unfinished.
  Future<void> _voice() => _voiceTask ??= _toggleVoice().whenComplete(() {
    _voiceTask = null;
  });

  /// Waits for the recorder to be idle and any note to be stored. Starting can
  /// still be under way, in which case there is a recording to stop after it.
  Future<void> _finishVoice() async {
    while (_recording || _voiceTask != null) {
      await _voice();
    }
  }

  Future<void> _toggleVoice() async {
    final files = ref.read(attachmentServiceProvider);
    try {
      if (_recording) {
        final String? path;
        try {
          path = await PlatformService.stopRecording();
        } finally {
          _recording = false;
          if (mounted) setState(() {});
        }
        if (path != null) {
          final name = await files.storeRecording(path);
          await _persist(draft: _isDraft || _hasEdited);
          await _database.addAttachment(_entryId!, name);
          _hasAttachments = true;
          if (mounted) setState(() {});
        }
      } else {
        final path = await PlatformService.startRecording();
        if (path == null) return;
        if (mounted && !_closing) {
          setState(() => _recording = true);
        } else {
          // The page closed while Android was asking for the microphone.
          await PlatformService.stopRecording();
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Voice note unavailable: $e')));
      }
    }
  }

  Future<void> _menu(String action) async {
    switch (action) {
      case 'focus':
        setState(() => _focusMode = !_focusMode);
      case 'template':
        await _pickTemplate();
      case 'saveTemplate':
        await _saveTemplate();
      case 'photo':
        await _attachImage();
      case 'voice':
        await _voice();
      case 'link':
        await _linkEntry();
      case 'location':
        try {
          final location = await PlatformService.location();
          if (mounted && location != null) {
            setState(() => _location = location);
            _dirty.add(null);
          }
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text('Location unavailable: $e')));
          }
        }
      case 'clearLocation':
        setState(() => _location = null);
        _dirty.add(null);
      case 'delete':
        await _deleteAndClose();
    }
  }

  Future<void> _deleteAndClose() async {
    if (_closing) return;
    await _finishVoice();
    if (!mounted || _closing) return;
    final messenger = ScaffoldMessenger.of(context);
    final db = _database;
    _closing = true;
    _syncClock();
    try {
      await _persistQueue;
      if (!_isBlank || _entryId != null) {
        // Save first, so what lands in the bin is what was on the page — even
        // if the autosave had not run yet.
        await _persist(draft: false);
        final id = _entryId!;
        await db.deleteEntry(id);
        messenger.showSnackBar(
          undoSnackBar('Moved to recently deleted', () => db.restoreEntry(id)),
        );
      }
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      _closing = false;
      _syncClock();
      messenger.showSnackBar(
        const SnackBar(content: Text("Couldn't delete this entry. Try again.")),
      );
    }
  }

  /// Follows a `[[` link to another entry.
  Future<void> _openLinked(String stableId) async {
    final target = await _database.getEntryByStableId(stableId);
    if (!mounted) return;
    if (target == null || target.id == _entryId) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            target == null
                ? 'That entry is no longer in your journal'
                : 'You are already in that entry',
          ),
        ),
      );
      return;
    }
    if (!_isUntouched) {
      try {
        await _persist(draft: _isDraft || _hasEdited);
      } catch (_) {
        return; // The footer already says the save failed.
      }
    }
    final id = _entryId;
    final before = id == null ? null : await _database.getEntry(id);
    if (!mounted) return;
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => EditorScreen(entryId: target.id)));
    if (id == null || !mounted) return;
    // Links can lead back here, to a second editor on this same entry. If that
    // changed it, this copy is out of date and must not be saved over it.
    final after = await _database.getEntry(id);
    if (!mounted) return;
    if (after == null || after.deletedAt != null) {
      _closing = true;
      Navigator.of(context).pop();
    } else if (after != before) {
      _closing = true;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => EditorScreen(entryId: id)),
      );
    } else {
      final tags = await _database.tagsForEntry(id);
      if (mounted) setState(() => _tags = tags);
    }
  }

  @override
  void initState() {
    super.initState();
    _entryDate = widget.initialDate ?? DateTime.now();
    _journalId = widget.journalId;
    _entryId = widget.entryId;
    _database = ref.read(databaseProvider);
    WidgetsBinding.instance.addObserver(this);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _stopwatch.isRunning) setState(() {});
    });
    _load();
  }

  Future<void> _load() async {
    final db = ref.read(databaseProvider);
    Document doc;
    if (_entryId != null) {
      final entry = await db.getEntry(_entryId!);
      if (entry != null) {
        _createdAt = entry.createdAt;
        _location = entry.location;
        _titleController.text = entry.title;
        _journalId = entry.journalId;
        _entryDate = entry.entryDate;
        _mood = entry.mood;
        _isDraft = entry.isDraft;
        _recovered = entry.isDraft;
        _savedWritingSeconds = entry.writingSeconds;
        _lastSavedAt = entry.updatedAt;
        _tags = await db.tagsForEntry(entry.id);
        _hasAttachments = (await db.attachmentsForEntry(entry.id)).isNotEmpty;
        doc = _readDocument(entry);
      } else {
        // Purged since it was listed. Writing goes into a new entry; updates
        // to a row that is gone would disappear without an error.
        _entryId = null;
        doc = Document();
      }
    } else {
      doc = Document();
    }
    _journalId ??= await db.defaultJournalId();

    if (!mounted) return;
    setState(() {
      _quill = QuillController(
        document: doc,
        selection: const TextSelection.collapsed(offset: 0),
      );
    });
    _quill!.addListener(_updateInlineTag);
    _recountWords();

    // Auto-save draft: debounce edits (2s quiet period) before hitting the DB.
    _bindDocument();
    // The controller also reports cursor moves, which are not edits.
    var title = _titleController.text;
    _titleController.addListener(() {
      if (_titleController.text == title) return;
      title = _titleController.text;
      _dirty.add(null);
    });
    _autoSaveSub = _dirty.debounceTime(const Duration(seconds: 2)).listen((_) {
      // Already saved means there is nothing to do. Saving again from behind a
      // linked entry could overwrite a newer copy of this one.
      if (!_closing && !_isUntouched && _savedRevision != _revision) {
        _persist(draft: true).catchError((Object e) {});
      }
    });
    _savedRevision = _revision;
    _dirtySub = _dirty.listen((_) {
      _hasEdited = true;
      if (mounted) setState(() => _revision++);
    });

    if (widget.entryId == null) {
      final saved = await db.setting('default_template');
      if (saved != null && mounted && _isBlank) {
        _quill!.document = Document.fromJson(jsonDecode(saved) as List);
        _templateText = _text;
        _bindDocument();
        _recountWords();
      }
    }
  }

  /// The stored document, or its plain-text mirror if the rich version cannot
  /// be read. An entry must open whatever state its formatting is in.
  static Document _readDocument(Entry entry) {
    try {
      return Document.fromJson(jsonDecode(entry.contentJson) as List);
    } catch (_) {
      final doc = Document();
      if (entry.plainText.isNotEmpty) doc.insert(0, entry.plainText);
      return doc;
    }
  }

  /// Subscribes to the *current* document.
  ///
  /// `QuillController.document = doc` swaps in a new [Document], and each one
  /// owns its own `changes` stream — a subscription taken before the swap goes
  /// silent, which is how loading a template used to freeze the word count.
  /// Every place that replaces the document calls this again.
  void _bindDocument() {
    _docSub?.cancel();
    final document = _quill!.document;
    _docSub = document.changes.listen((change) {
      _recountWords();
      _dirty.add(null);
      final inserted = change.change
          .toList()
          .where((op) => op.isInsert)
          .map((op) => op.data)
          .lastOrNull;
      // An undo also arrives as a local insert; it is the one kind that leaves
      // something to redo.
      final typed =
          inserted is String &&
          (inserted.endsWith(' ') || inserted.endsWith('[')) &&
          !document.hasRedo;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (typed) _documentShortcuts();
        _updateInlineTag();
      });
    });
  }

  void _recountWords() {
    _wordCount.value = countWords(_quill!.document.toPlainText());
  }

  String get _text => _quill!.document.toPlainText().trim();

  /// Nothing on the page at all.
  bool get _isBlank =>
      _titleController.text.trim().isEmpty && _text.isEmpty && !_hasAttachments;

  /// Nothing the writer added: a blank page, or a new entry that still holds
  /// only its template. Leaving one of these must not file an entry — it would
  /// count towards the streak without a word having been written.
  bool get _isUntouched =>
      _isBlank ||
      (widget.entryId == null &&
          _titleController.text.trim().isEmpty &&
          !_hasAttachments &&
          _mood == null &&
          _location == null &&
          _tags.isEmpty &&
          _text == _templateText);

  /// Serializes writes: the debounced auto-save can fire while an attachment
  /// or tag edit is still persisting, and two overlapping runs would both see
  /// a null `_entryId` and insert the entry twice.
  Future<void> _persistQueue = Future.value();

  Future<void> _persist({required bool draft}) {
    if (_quill == null || _journalId == null) return Future.value();
    // Capture the document before predictive back removes this route. The
    // queued write owns its data and never reads a disposed controller or ref.
    final plain = _text;
    final revision = _revision;
    final seconds = _savedWritingSeconds + _stopwatch.elapsed.inSeconds;
    // Reading an entry adds to the time spent on it and changes nothing else:
    // its text stays as stored and "last written" stays the day it was written.
    final value = _entryId != null && !_hasEdited
        ? EntriesCompanion(
            writingSeconds: Value(seconds),
            isDraft: Value(draft),
          )
        : EntriesCompanion(
            journalId: Value(_journalId!),
            title: Value(_titleController.text.trim()),
            contentJson: Value(jsonEncode(_quill!.document.toDelta().toJson())),
            plainText: Value(plain),
            entryDate: Value(_entryDate),
            updatedAt: Value(DateTime.now()),
            wordCount: Value(countWords(plain)),
            writingSeconds: Value(seconds),
            mood: Value(_mood),
            location: Value(_location),
            isDraft: Value(draft),
          );
    final next = _persistQueue
        .then((_) async {
          if (_entryId == null) {
            _entryId = await _database.insertEntry(value);
          } else {
            await _database.updateEntry(_entryId!, value);
          }
          _isDraft = draft;
          _saveFailed = false;
          _savedRevision = revision;
          if (mounted) setState(() => _lastSavedAt = DateTime.now());
        })
        .catchError((Object e) {
          if (mounted) setState(() => _saveFailed = true);
          throw e;
        });
    _persistQueue = next.catchError((_) {});
    return next;
  }

  /// Done keeps whatever is on the page, a bare template included; Back keeps
  /// only what the writer added.
  Future<void> _saveAndClose({bool done = false}) async {
    if (_closing) return;
    await _finishVoice();
    if (!mounted || _closing) return;
    _closing = true;
    _syncClock();
    try {
      if (done ? _isBlank : _isUntouched) {
        await _discard();
      } else {
        await _persist(draft: false);
      }
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      _closing = false;
      _syncClock();
      if (mounted) setState(() => _saveFailed = true);
    }
  }

  /// Drops the row behind a page that ended up with nothing on it. An entry
  /// that was only opened and looked at is left alone.
  Future<void> _discard() async {
    if (widget.entryId != null && !_hasEdited) return;
    await _persistQueue;
    final id = _entryId;
    if (id != null) {
      await _database.deleteEntry(id);
      _entryId = null;
    }
  }

  Future<bool> _confirmReplace() async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Replace your writing?'),
          content: const Text(
            'A template starts the page over. What you have written here will be removed.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Keep writing'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Replace'),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _pickTemplate() async {
    final db = ref.read(databaseProvider);
    final custom = jsonDecode(await db.setting('templates') ?? '[]') as List;
    if (!mounted) return;
    final template = await showTemplateSheet(
      context,
      custom: [
        for (final t in custom)
          WritingTemplate(
            name: t['name'] as String,
            description: 'Your writing template',
            emoji: '📄',
            deltaJson: t['delta'] as String,
          ),
      ],
    );
    if (template == null || !mounted) return;
    if (_text.isNotEmpty && _text != _templateText) {
      if (!await _confirmReplace() || !mounted) return;
    }
    await db.setSetting('default_template', template.deltaJson);
    if (!mounted) return;
    final doc = Document.fromJson(jsonDecode(template.deltaJson) as List);
    _quill!.document = doc;
    _templateText = _text;
    _bindDocument();
    _recountWords();
    _dirty.add(null);
    _editorFocus.requestFocus();
  }

  Future<void> _attachImage() async {
    final source = await showModalBottomSheet<bool>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('From gallery'),
              onTap: () => Navigator.pop(context, false),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('Take photo'),
              onTap: () => Navigator.pop(context, true),
            ),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final name = await ref
          .read(attachmentServiceProvider)
          .pickImage(fromCamera: source);
      if (name == null) return;
      // Attachments need a row to point at — make sure the draft exists.
      if (_entryId == null) await _persist(draft: _isDraft);
      if (_entryId != null) {
        await _database.addAttachment(_entryId!, name);
        _hasAttachments = true;
        if (mounted) setState(() {});
      }
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Photo could not be added: $e')),
      );
    }
  }

  Future<void> _editTags() async {
    final db = ref.read(databaseProvider);
    final all = await db.select(db.tags).get();
    if (!mounted) return;
    final result = await showDialog<List<Tag>>(
      context: context,
      builder: (context) => _TagPickerDialog(allTags: all, selected: _tags),
    );
    if (result == null || !mounted) return;
    setState(() => _tags = result);
    if (_entryId == null) await _persist(draft: _isDraft);
    if (_entryId != null) {
      await db.setEntryTags(_entryId!, result.map((t) => t.id).toList());
    }
  }

  Future<void> _pickDate() async {
    // An imported entry can lie outside the usual range, and the picker
    // refuses to open on a date it does not contain.
    final first = DateTime(2000);
    final last = lastSelectableDay(DateTime.now());
    final picked = await showDatePicker(
      context: context,
      initialDate: _entryDate,
      firstDate: _entryDate.isBefore(first) ? _entryDate : first,
      lastDate: _entryDate.isAfter(last) ? _entryDate : last,
    );
    if (picked == null || !mounted) return;
    setState(
      () => _entryDate = DateTime(
        picked.year,
        picked.month,
        picked.day,
        _entryDate.hour,
        _entryDate.minute,
      ),
    );
    _dirty.add(null);
  }

  @override
  void dispose() {
    _autoSaveSub?.cancel();
    _docSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
    if (_recording) PlatformService.stopRecording();
    _dirty.close();
    _dirtySub?.cancel();
    _stopwatch.stop();
    _titleController.dispose();
    _editorFocus.dispose();
    _wordCount.dispose();
    _quill?.removeListener(_updateInlineTag);
    _quill?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final quill = _quill;
    if (quill == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    // The entry's own notebook is listed even when it is archived; otherwise
    // the picker would show no name for it.
    final journals = (ref.watch(allJournalsProvider).value ?? <Journal>[])
        .where((j) => !j.archived || j.id == _journalId)
        .toList();
    final theme = Theme.of(context);
    final t = context.tokens;

    final compact =
        MediaQuery.sizeOf(context).height -
                MediaQuery.viewInsetsOf(context).bottom <
            520 ||
        _focusMode;
    return PopScope(
      canPop:
          !_recording &&
          !_saveFailed &&
          _voiceTask == null &&
          (_isUntouched || _savedRevision == _revision),
      onPopInvokedWithResult: (didPop, _) async {
        if (_closing) return;
        if (!didPop) {
          await _saveAndClose();
          return;
        }
        _closing = true;
        _syncClock();
        final finishing = _isUntouched ? _discard() : _persist(draft: false);
        await _autoSaveSub?.cancel();
        try {
          await finishing;
        } catch (_) {
          // The text itself was already saved, or this route could not have
          // closed. It stays a draft and the feed offers to continue it.
        }
      },
      child: Scaffold(
        backgroundColor: t.page,
        appBar: _focusMode
            ? null
            : AppBar(
                backgroundColor: t.page,
                title: journals.isEmpty
                    ? null
                    : _JournalPicker(
                        journals: journals,
                        journalId: _journalId,
                        onChanged: (v) {
                          setState(() => _journalId = v);
                          _dirty.add(null);
                        },
                      ),
                titleSpacing: 4,
                actions: [
                  PopupMenuButton<String>(
                    tooltip: 'Entry actions',
                    onSelected: _menu,
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'focus',
                        child: Text('Focus mode'),
                      ),
                      const PopupMenuItem(
                        value: 'template',
                        child: Text('Start from a template'),
                      ),
                      const PopupMenuItem(
                        value: 'saveTemplate',
                        child: Text('Save as template'),
                      ),
                      const PopupMenuItem(
                        value: 'photo',
                        child: Text('Add a photo'),
                      ),
                      PopupMenuItem(
                        value: 'voice',
                        child: Text(
                          _recording ? 'Stop voice note' : 'Record voice note',
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'link',
                        child: Text('Link another entry'),
                      ),
                      const PopupMenuItem(
                        value: 'location',
                        child: Text('Add current location'),
                      ),
                      if (_location != null)
                        const PopupMenuItem(
                          value: 'clearLocation',
                          child: Text('Remove location'),
                        ),
                      const PopupMenuItem(
                        value: 'delete',
                        child: Text('Move to recently deleted'),
                      ),
                    ],
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    onPressed: () => _saveAndClose(done: true),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(64, 40),
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                    ),
                    child: const Text('Done'),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
        body: SafeArea(
          top: _focusMode,
          child: Column(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // The date reads as a letterhead on the page, and tapping it
                    // is how an old memory gets filed under the day it happened.
                    if (!compact)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 20, 0),
                        child: TextButton.icon(
                          onPressed: _pickDate,
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, 44),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            foregroundColor: t.inkDim,
                          ),
                          icon: const Icon(Icons.event_outlined, size: 16),
                          label: Text(
                            DateFormat(
                              'd MMMM yyyy',
                            ).format(_entryDate).toUpperCase(),
                            style: theme.textTheme.utility.copyWith(
                              color: t.inkDim,
                            ),
                          ),
                        ),
                      ),
                    if (!compact &&
                        dayOrdinal(DateTime.now()) - dayOrdinal(_entryDate) > 1)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Text(
                          'Filed under ${DateFormat.MMMd().format(_entryDate)} \u00b7 written ${dayOrdinal(_createdAt) == dayOrdinal(DateTime.now()) ? "today" : DateFormat.yMMMd().format(_createdAt)}',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    if (!compact && _location != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Text(
                          _location!,
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    if (!compact && _recovered)
                      const Padding(
                        padding: EdgeInsets.all(12),
                        child: Text(
                          'Recovered writing \u00b7 your last autosave is here.',
                        ),
                      ),
                    if (!compact)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 2, 20, 0),
                        child: TextField(
                          controller: _titleController,
                          style: theme.textTheme.displayMedium,
                          maxLines: null,
                          textCapitalization: TextCapitalization.sentences,
                          decoration: InputDecoration(
                            hintText: 'Title',
                            hintStyle: theme.textTheme.displayMedium!.copyWith(
                              color: t.inkFaint,
                            ),
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 6,
                            ),
                          ),
                        ),
                      ),
                    if (!compact) _TagRow(tags: _tags, onEdit: _editTags),
                    if (!compact && _entryId != null)
                      _AttachmentStrip(
                        entryId: _entryId!,
                        onChanged: (hasAttachments) {
                          _hasEdited = true;
                          _hasAttachments = hasAttachments;
                          if (mounted) setState(() {});
                        },
                      ),
                    if (_inlineTag != null && !compact)
                      SizedBox(
                        height: 44,
                        child: ListView(
                          scrollDirection: Axis.horizontal,
                          children: [
                            for (final tag
                                in (ref.watch(tagsProvider).value ?? <Tag>[])
                                    .where(
                                      (t) => t.name.toLowerCase().startsWith(
                                        _inlineTag!.toLowerCase(),
                                      ),
                                    ))
                              TextButton(
                                onPressed: () async {
                                  final q = _quill!;
                                  final offset = q.selection.baseOffset;
                                  final start = offset - _inlineTag!.length;
                                  q.replaceText(
                                    start,
                                    _inlineTag!.length,
                                    '${tag.name} ',
                                    TextSelection.collapsed(
                                      offset: start + tag.name.length + 1,
                                    ),
                                  );
                                  if (!_tags.any((t) => t.id == tag.id)) {
                                    _tags = [..._tags, tag];
                                  }
                                  _hasEdited = true;
                                  try {
                                    await _persist(draft: true);
                                    await _database.setEntryTags(
                                      _entryId!,
                                      _tags.map((t) => t.id).toList(),
                                    );
                                  } catch (_) {
                                    // The footer offers to retry the save.
                                  }
                                },
                                child: Text('#${tag.name}'),
                              ),
                          ],
                        ),
                      ),
                    Expanded(
                      // Quill derives every style from the ambient DefaultTextStyle,
                      // so the reading face is set once here rather than per block.
                      child: DefaultTextStyle(
                        style: theme.textTheme.bodyLarge!,
                        child: QuillEditor.basic(
                          controller: quill,
                          focusNode: _editorFocus,
                          config: QuillEditorConfig(
                            // Without this Quill takes a journal:// link for a
                            // bare host name and puts https:// in front of it.
                            customLinkPrefixes: const ['journal://'],
                            onLaunchUrl: (url) async {
                              final uri = Uri.tryParse(url);
                              if (uri == null) return;
                              if (uri.scheme != 'journal' ||
                                  uri.host != 'entry') {
                                if ([
                                  'http',
                                  'https',
                                  'mailto',
                                ].contains(uri.scheme)) {
                                  await launchUrl(
                                    uri,
                                    mode: LaunchMode.externalApplication,
                                  );
                                }
                                return;
                              }
                              if (uri.pathSegments.isEmpty) return;
                              await _openLinked(uri.pathSegments.last);
                            },
                            placeholder: 'Write about today',
                            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                            customStyles: DefaultStyles(
                              paragraph: DefaultTextBlockStyle(
                                theme.textTheme.bodyLarge!,
                                const HorizontalSpacing(0, 0),
                                const VerticalSpacing(0, 8),
                                VerticalSpacing.zero,
                                null,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (!compact)
                _MoodStrip(
                  mood: _mood,
                  onChanged: (m) {
                    setState(() => _mood = m);
                    _dirty.add(null);
                  },
                ),
              if (!compact)
                Container(
                  decoration: BoxDecoration(
                    color: t.ground,
                    border: Border(top: BorderSide(color: t.hairline)),
                  ),
                  child: QuillSimpleToolbar(
                    controller: quill,
                    config: QuillSimpleToolbarConfig(
                      multiRowsDisplay: false,
                      showFontFamily: false,
                      showFontSize: false,
                      showSubscript: false,
                      showSuperscript: false,
                      showSearchButton: false,
                      showAlignmentButtons: false,
                      showIndent: false,
                      showDividers: false,
                      showBackgroundColorButton: false,
                      toolbarIconAlignment: WrapAlignment.start,
                      buttonOptions: QuillSimpleToolbarButtonOptions(
                        base: QuillToolbarBaseButtonOptions(
                          iconSize: 17,
                          iconTheme: QuillIconTheme(
                            iconButtonUnselectedData: IconButtonData(
                              color: t.inkDim,
                              highlightColor: Colors.transparent,
                            ),
                            iconButtonSelectedData: IconButtonData(
                              color: t.ink,
                              style: IconButton.styleFrom(
                                backgroundColor: t.pageEdge,
                                shape: const RoundedRectangleBorder(
                                  borderRadius: Radii.chip,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              InkWell(
                onTap: _focusMode
                    ? () => setState(() => _focusMode = false)
                    : null,
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 10,
                  ),
                  color: t.ground,
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 4,
                    children: [
                      Text(
                        formatWords(_wordCount.value),
                        style: theme.textTheme.labelSmall,
                      ),
                      if (!_focusMode)
                        Text(
                          '${formatTotalTime(_stopwatch.elapsed.inSeconds)} this session \u00b7 ${formatTotalTime(_savedWritingSeconds + _stopwatch.elapsed.inSeconds)} total',
                          style: theme.textTheme.labelSmall,
                        ),
                      if (_saveFailed)
                        TextButton(
                          onPressed: () =>
                              _persist(draft: true).catchError((Object e) {}),
                          child: Text(
                            'Save failed · retry',
                            style: TextStyle(color: t.danger),
                          ),
                        )
                      else if (!_focusMode)
                        Text(
                          _lastSavedAt == null
                              ? 'Not saved yet'
                              : _savedRevision != _revision
                              ? 'Waiting to save'
                              : 'Saved on device',
                          style: theme.textTheme.labelSmall,
                        ),
                      if (_focusMode) const Text('Tap to show controls'),
                      if (_recording)
                        TextButton(
                          onPressed: _voice,
                          child: const Text('Stop recording'),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Which notebook this entry belongs to.
class _JournalPicker extends StatelessWidget {
  const _JournalPicker({
    required this.journals,
    required this.journalId,
    required this.onChanged,
  });

  final List<Journal> journals;
  final int? journalId;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final text = Theme.of(context).textTheme;
    final current = journals.where((j) => j.id == journalId).firstOrNull;
    return PopupMenuButton<int>(
      tooltip: 'Change journal',
      color: t.page,
      position: PopupMenuPosition.under,
      onSelected: onChanged,
      itemBuilder: (context) => [
        for (final j in journals)
          PopupMenuItem(
            value: j.id,
            child: Row(
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: Color(j.color),
                    borderRadius: const BorderRadius.all(Radius.circular(1.5)),
                  ),
                ),
                const SizedBox(width: 10),
                Text('${j.emoji} ${j.name}', style: text.titleSmall),
              ],
            ),
          ),
      ],
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (current != null) ...[
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: Color(current.color),
                  borderRadius: const BorderRadius.all(Radius.circular(1.5)),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  current.name.toUpperCase(),
                  style: text.utility.copyWith(color: t.inkDim),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
            Icon(Icons.expand_more, size: 16, color: t.inkFaint),
          ],
        ),
      ),
    );
  }
}

/// How the day felt, asked once, at the foot of the page.
class _MoodStrip extends StatelessWidget {
  const _MoodStrip({required this.mood, required this.onChanged});

  final int? mood;
  final ValueChanged<int?> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: t.page,
        border: Border(top: BorderSide(color: t.hairline)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: MoodPicker(mood: mood, onChanged: onChanged),
      ),
    );
  }
}

class _TagRow extends StatelessWidget {
  const _TagRow({required this.tags, required this.onEdit});
  final List<Tag> tags;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final text = Theme.of(context).textTheme;
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        children: [
          for (final tag in tags)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(right: 10),
                child: Text(
                  '#${tag.name}',
                  style: text.meta.copyWith(color: t.inkDim),
                ),
              ),
            ),
          Center(
            child: TextButton.icon(
              onPressed: onEdit,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 44),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                foregroundColor: t.inkDim,
              ),
              icon: Icon(Icons.sell_outlined, size: 15, color: t.inkDim),
              label: Text(
                tags.isEmpty ? 'Add tags' : 'Edit tags',
                style: text.meta.copyWith(color: t.inkDim),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AttachmentStrip extends ConsumerWidget {
  const _AttachmentStrip({required this.entryId, required this.onChanged});
  final int entryId;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final db = ref.watch(databaseProvider);
    final service = ref.watch(attachmentServiceProvider);
    final items =
        ref.watch(attachmentsForEntryProvider(entryId)).value ?? <Attachment>[];
    if (items.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      height: 88,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        itemCount: items.length,
        itemBuilder: (context, i) {
          final a = items[i];
          return FutureBuilder<File>(
            future: service.fileFor(a.fileName),
            builder: (context, fileSnap) {
              final file = fileSnap.data;
              if (file == null) return const SizedBox.shrink();
              if (a.fileName.endsWith('.m4a')) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed: () async {
                          final messenger = ScaffoldMessenger.of(context);
                          try {
                            await PlatformService.play(file.path);
                          } catch (_) {
                            messenger.showSnackBar(
                              const SnackBar(
                                content: Text("Couldn't play this voice note"),
                              ),
                            );
                          }
                        },
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('Voice note'),
                      ),
                      IconButton(
                        tooltip: 'Remove voice note',
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => _remove(context, db, a),
                      ),
                    ],
                  ),
                );
              }
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: GestureDetector(
                  onTap: () =>
                      _showFull(context, file, () => _remove(context, db, a)),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.file(
                      file,
                      width: 76,
                      height: 76,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) =>
                          const Icon(Icons.broken_image_outlined),
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Future<void> _remove(
    BuildContext context,
    AppDatabase db,
    Attachment a,
  ) async {
    // Taken first: removing the last attachment takes this strip, and its
    // context, off the screen before the message can be shown.
    final messenger = ScaffoldMessenger.of(context);
    await db.removeAttachment(a.id);
    onChanged((await db.attachmentsForEntry(entryId)).isNotEmpty);
    messenger.showSnackBar(
      undoSnackBar(
        a.fileName.endsWith('.m4a') ? 'Voice note removed' : 'Photo removed',
        () async {
          await db.addAttachment(entryId, a.fileName);
          onChanged(true);
        },
      ),
    );
  }

  void _showFull(
    BuildContext context,
    File file,
    Future<void> Function() onDelete,
  ) {
    showDialog(
      context: context,
      builder: (context) => Dialog(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Flexible, so a tall photo shrinks to leave room for the buttons.
            Flexible(
              child: ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(12),
                ),
                child: Image.file(
                  file,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => const Padding(
                    padding: EdgeInsets.all(40),
                    child: Icon(Icons.broken_image_outlined),
                  ),
                ),
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Remove'),
                  onPressed: () async {
                    await onDelete();
                    if (context.mounted) Navigator.pop(context);
                  },
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Close'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _TagPickerDialog extends ConsumerStatefulWidget {
  const _TagPickerDialog({required this.allTags, required this.selected});
  final List<Tag> allTags;
  final List<Tag> selected;

  @override
  ConsumerState<_TagPickerDialog> createState() => _TagPickerDialogState();
}

class _TagPickerDialogState extends ConsumerState<_TagPickerDialog> {
  late List<Tag> _all = [...widget.allTags];
  late final Set<int> _selectedIds = widget.selected.map((t) => t.id).toSet();
  final _newTagController = TextEditingController();

  @override
  void dispose() {
    _newTagController.dispose();
    super.dispose();
  }

  Future<void> _createTag() async {
    final name = cleanTagName(_newTagController.text);
    if (name.isEmpty) return;
    final db = ref.read(databaseProvider);
    final id = await db.ensureTag(name);
    if (!mounted) return;
    _newTagController.clear();
    setState(() {
      if (!_all.any((t) => t.id == id)) {
        _all = [..._all, Tag(id: id, name: name)];
      }
      _selectedIds.add(id);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Tags'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _newTagController,
              maxLength: 32,
              decoration: InputDecoration(
                hintText: 'New tag…',
                counterText: '',
                suffixIcon: IconButton(
                  icon: const Icon(Icons.add),
                  onPressed: _createTag,
                ),
              ),
              onSubmitted: (_) => _createTag(),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final t in _all)
                      FilterChip(
                        label: Text('#${t.name}'),
                        selected: _selectedIds.contains(t.id),
                        onSelected: (sel) => setState(
                          () => sel
                              ? _selectedIds.add(t.id)
                              : _selectedIds.remove(t.id),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () async {
            // A tag typed but not added with + is still meant to be applied.
            await _createTag();
            if (!context.mounted) return;
            Navigator.pop(
              context,
              _all.where((t) => _selectedIds.contains(t.id)).toList(),
            );
          },
          child: const Text('Apply'),
        ),
      ],
    );
  }
}
