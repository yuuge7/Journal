import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../data/database.dart';
import '../providers.dart';
import '../theme/app_theme.dart';
import '../theme/tokens.dart';
import '../widgets/entry_row.dart';
import '../widgets/formatting.dart';
import '../widgets/nav_bar.dart';
import '../widgets/time_spine.dart';
import '../widgets/year_grid.dart';
import '../data/templates.dart';
import 'editor_screen.dart';
import 'journals_screen.dart';

/// The feed.
///
/// Everything else in the app is a way back into this list, so this is the
/// surface that got rebuilt rather than re-skinned. Three things changed:
///
/// 1. Entries are grouped by the day they belong to and hung off a single
///    [SpineRail], instead of each carrying its own repeated date on its own
///    card. The day is stated once; the rows underneath only carry what differs.
/// 2. The spine is weighted by minutes written and broken by days missed, so
///    scrolling shows the shape of a month rather than a uniform stack.
/// 3. The header is the date and the state of today — not the app's own name,
///    which the person opening the app already knows.
class FeedScreen extends ConsumerStatefulWidget {
  const FeedScreen({super.key});

  @override
  ConsumerState<FeedScreen> createState() => _FeedScreenState();
}

class _FeedScreenState extends ConsumerState<FeedScreen> {
  bool _searching = false;
  final _scroll = ScrollController();
  final _selected = <int>{};
  bool _selecting = false;

  Future<void> _jump() async {
    final month = await showYearJump(context);
    if (month == null || !mounted) return;
    ref
        .read(feedBeforeProvider.notifier)
        .set(DateTime(month.year, month.month + 1, 0, 23, 59, 59));
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _bulk(bool move) async {
    // Only what is still listed: a filter or a deletion may have taken
    // selected entries off the screen since they were ticked.
    final listed = {
      for (final e in ref.read(feedProvider).value ?? const <Entry>[]) e.id,
    };
    final ids = _selected.intersection(listed);
    if (ids.isEmpty) return;
    final db = ref.read(databaseProvider);
    if (move) {
      final journals = ref.read(journalsProvider).value ?? [];
      final id = await showModalBottomSheet<int>(
        context: context,
        builder: (context) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final j in journals)
                ListTile(
                  title: Text(j.name),
                  onTap: () => Navigator.pop(context, j.id),
                ),
            ],
          ),
        ),
      );
      // Cancelling keeps the selection, so it does not have to be made again.
      if (id == null) return;
      await db.bulkMove(ids, id);
    } else {
      final tag = await showDialog<String>(
        context: context,
        builder: (_) => const _BulkTagDialog(),
      );
      if (tag == null || cleanTagName(tag).isEmpty) return;
      await db.bulkTag(ids, tag);
    }
    if (mounted) {
      setState(() {
        _selected.clear();
        _selecting = false;
      });
    }
  }

  final _searchController = TextEditingController();

  @override
  void dispose() {
    _scroll.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _closeSearch() {
    setState(() => _searching = false);
    _searchController.clear();
    ref.read(searchQueryProvider.notifier).set('');
    ref.read(titlesOnlyProvider.notifier).reset();
    ref.read(thisYearProvider.notifier).reset();
  }

  void _write({DateTime? date}) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => EditorScreen(
          journalId: ref.read(selectedJournalProvider),
          initialDate: date,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final feed = ref.watch(feedProvider);
    final latestDraft = ref.watch(latestDraftProvider).value;
    final journals = ref.watch(journalsProvider).value ?? const <Journal>[];
    final selected = ref.watch(selectedJournalProvider);
    final query = ref.watch(searchQueryProvider);
    final before = ref.watch(feedBeforeProvider);
    final limit = ref.watch(feedLimitProvider);
    ref.watch(todayProvider);
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;

    return Scaffold(
      body: Stack(
        children: [
          SafeArea(
            bottom: false,
            child: feed.when(
              // Each letter typed into search and each "Load older" is a new
              // query. Swapping the list for a spinner meanwhile would rebuild
              // the search field and lose the scroll position.
              skipLoadingOnReload: true,
              loading: () => const _FeedLoading(),
              error: (e, st) {
                debugPrint('feed failed: $e\n$st');
                return _FeedError(onRetry: () => ref.invalidate(feedProvider));
              },
              data: (entries) => RefreshIndicator(
                onRefresh: () async {
                  ref.read(feedBeforeProvider.notifier).set(null);
                  if (_scroll.hasClients) {
                    if (MediaQuery.disableAnimationsOf(context)) {
                      _scroll.jumpTo(0);
                    } else {
                      await _scroll.animateTo(
                        0,
                        duration: const Duration(milliseconds: 190),
                        curve: Curves.easeOut,
                      );
                    }
                  }
                },
                child: CustomScrollView(
                  controller: _scroll,
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: [
                    SliverPersistentHeader(
                      pinned: true,
                      delegate: _TopBar(
                        onJump: _jump,
                        height: 56 * scale.clamp(1.0, 1.5),
                        ground: t.ground,
                        searching: _searching,
                        controller: _searchController,
                        // Not "All journals": the rail directly underneath already
                        // says that, and a pinned bar repeating the control below it
                        // is wasted. This says how much there is to read instead.
                        filterLabel: [
                          if (selected != null)
                            journals
                                    .where((j) => j.id == selected)
                                    .firstOrNull
                                    ?.name
                                    .toUpperCase() ??
                                '',
                          if (before != null)
                            'up to ${DateFormat.yMMM().format(before)}',
                          entries.length >= limit
                              ? '${formatNumber(entries.length)}+ entries'
                              : formatCount(entries.length, 'entry', 'entries'),
                        ].where((s) => s.isNotEmpty).join('  ·  '),
                        onQuery: (q) =>
                            ref.read(searchQueryProvider.notifier).set(q),
                        onOpenSearch: () {
                          // Search covers everything, not just what came
                          // before the month last jumped to.
                          ref.read(feedBeforeProvider.notifier).set(null);
                          setState(() => _searching = true);
                        },
                        onCloseSearch: _closeSearch,
                        onOpenJournals: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const JournalsScreen(),
                          ),
                        ),
                      ),
                    ),
                    SliverToBoxAdapter(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Row(
                          children: [
                            if (_searching) ...[
                              FilterChip(
                                label: const Text('Titles only'),
                                selected: ref.watch(titlesOnlyProvider),
                                onSelected: (_) => ref
                                    .read(titlesOnlyProvider.notifier)
                                    .toggle(),
                              ),
                              const SizedBox(width: 8),
                              FilterChip(
                                label: const Text('This year'),
                                selected: ref.watch(thisYearProvider),
                                onSelected: (_) => ref
                                    .read(thisYearProvider.notifier)
                                    .toggle(),
                              ),
                              if (journals.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(left: 8),
                                  child: FilterChip(
                                    label: const Text('This journal'),
                                    selected: selected != null,
                                    onSelected: (_) => ref
                                        .read(selectedJournalProvider.notifier)
                                        .select(
                                          selected == null
                                              ? journals.first.id
                                              : null,
                                        ),
                                  ),
                                ),
                            ],
                            if (before != null)
                              TextButton.icon(
                                onPressed: () => ref
                                    .read(feedBeforeProvider.notifier)
                                    .set(null),
                                icon: const Icon(Icons.today, size: 18),
                                label: const Text('Back to today'),
                              ),
                            if (entries.isNotEmpty)
                              TextButton.icon(
                                onPressed: () => setState(() {
                                  _selecting = !_selecting;
                                  _selected.clear();
                                }),
                                icon: Icon(
                                  _selecting ? Icons.close : Icons.checklist,
                                  size: 18,
                                ),
                                label: Text(
                                  _selecting ? 'Cancel selection' : 'Select',
                                ),
                              ),
                            if (_selecting) ...[
                              TextButton(
                                onPressed: () => _bulk(false),
                                child: Text(
                                  'Tag (${entries.where((e) => _selected.contains(e.id)).length})',
                                ),
                              ),
                              TextButton(
                                onPressed: () => _bulk(true),
                                child: const Text('Move'),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (!_searching)
                      const SliverToBoxAdapter(child: _FeedHeader()),
                    if (!_searching && latestDraft != null)
                      SliverToBoxAdapter(
                        child: ListTile(
                          leading: const Icon(Icons.history),
                          title: const Text('You left this unfinished'),
                          subtitle: const Text(
                            'Your writing was recovered. Continue where you left off.',
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) =>
                                  EditorScreen(entryId: latestDraft.id),
                            ),
                          ),
                        ),
                      ),
                    if (journals.length > 1 || selected != null)
                      SliverToBoxAdapter(
                        child: _JournalRail(
                          journals: journals,
                          selected: selected,
                          onSelect: (id) => ref
                              .read(selectedJournalProvider.notifier)
                              .select(id),
                        ),
                      ),
                    if (!_searching)
                      const SliverToBoxAdapter(child: _ThrowbackBand()),
                    ..._buildDays(entries, selected, journals.length),
                    if (entries.isEmpty && !_searching)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 8,
                          ),
                          child: Text(
                            'A prompt for today: ${writingTemplates[1 + DateTime.now().day % (writingTemplates.length - 1)].description}',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      ),
                    if (entries.isEmpty)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: _FeedEmpty(
                          query: query,
                          journalName: selected == null
                              ? null
                              : journals
                                    .where((j) => j.id == selected)
                                    .firstOrNull
                                    ?.name,
                          onClearSearch: _closeSearch,
                          onShowAll: () => ref
                              .read(selectedJournalProvider.notifier)
                              .select(null),
                          onWrite: _write,
                        ),
                      ),
                    if (entries.length >= limit)
                      SliverToBoxAdapter(
                        child: TextButton(
                          onPressed: () =>
                              ref.read(feedLimitProvider.notifier).more(),
                          child: const Text('Load older entries'),
                        ),
                      ),
                    const SliverToBoxAdapter(child: SizedBox(height: 108)),
                  ],
                ),
              ),
            ),
          ),
          // The writing runs under the Write button, so the last 96dp fade to
          // the ground. Without it the button sits on top of a half-covered
          // line of someone's prose, which is the one thing a reading surface
          // must not do.
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 96,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [t.ground.withValues(alpha: 0), t.ground],
                    stops: const [0, 0.62],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
      floatingActionButton: WriteButton(onPressed: _write),
    );
  }

  /// Flattens the feed into day headings, entry rows and the gaps between them.
  ///
  /// The provider already hands back entries newest-first, so a single pass
  /// keeps the day keys in order; the gap between two consecutive keys is
  /// measured with [dayOrdinal] rather than `Duration.inDays`, which reports a
  /// DST-shortened day as no day at all.
  List<Widget> _buildDays(
    List<Entry> entries,
    int? selected,
    int journalCount,
  ) {
    if (entries.isEmpty) return const [];
    final groups = <DateTime, List<Entry>>{};
    for (final e in entries) {
      groups.putIfAbsent(localDay(e.entryDate), () => []).add(e);
    }
    final days = groups.keys.toList();
    final today = dayOrdinal(DateTime.now());
    final showJournal = selected == null && journalCount > 1;

    final children = <Widget>[];
    for (var i = 0; i < days.length; i++) {
      final day = days[i];
      final dayEntries = groups[day]!;
      final seconds = dayEntries.fold<int>(
        0,
        (sum, e) => sum + e.writingSeconds,
      );
      // 45 minutes fills the segment. An hour left every ordinary day
      // drawing the same hairline, which defeats the point of weighting it.
      final weight = (seconds / 2700).clamp(0.0, 1.0);
      final isToday = dayOrdinal(day) == today;

      if (today - dayOrdinal(day) > 90) {
        final monday = DateTime(day.year, day.month, day.day - day.weekday + 1);
        // The 90-day line usually falls inside a week. Its newer days are
        // already listed one by one, so they are left out of the collapsed
        // week — and must not make it look as if the week was already drawn.
        bool collapsedHere(DateTime d) =>
            today - dayOrdinal(d) > 90 &&
            dayOrdinal(d) >= dayOrdinal(monday) &&
            dayOrdinal(d) < dayOrdinal(monday) + 7;
        if (i > 0 && collapsedHere(days[i - 1])) continue;
        final weekEntries = [
          for (final d in days.skip(i).takeWhile(collapsedHere)) ...groups[d]!,
        ];
        children.add(
          SliverToBoxAdapter(
            child: ExpansionTile(
              title: Text('Week of ${DateFormat.yMMMd().format(monday)}'),
              subtitle: Text(
                '${formatCount(weekEntries.length, 'entry', 'entries')} \u00b7 ${formatTotalTime(weekEntries.fold<int>(0, (s, e) => s + e.writingSeconds))}',
              ),
              leading: SizedBox(
                width: 10,
                height: 40,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: context.tokens.spineWeight,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              ),
              children: [
                for (final e in weekEntries)
                  Padding(
                    padding: const EdgeInsets.only(left: 20),
                    child: EntryRow(
                      entry: e,
                      dateLabel: DateFormat.MMMd().format(e.entryDate),
                      onSelect: _selecting
                          ? () => setState(
                              () => _selected.contains(e.id)
                                  ? _selected.remove(e.id)
                                  : _selected.add(e.id),
                            )
                          : null,
                      selected: _selected.contains(e.id),
                    ),
                  ),
              ],
            ),
          ),
        );
        continue;
      }
      children.add(
        SliverMainAxisGroup(
          slivers: [
            SliverPersistentHeader(
              pinned: true,
              delegate: _StickyDay(
                height:
                    52 *
                    (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
                      1,
                      2,
                    ),
                child: _DayHeading(
                  day: day,
                  seconds: seconds,
                  count: dayEntries.length,
                  isToday: isToday,
                  isFirst: i == 0,
                ),
              ),
            ),
            SliverList.builder(
              itemCount: dayEntries.length,
              itemBuilder: (context, j) => SpineRail(
                weight: weight,
                capBottom: i == days.length - 1 && j == dayEntries.length - 1,
                child: EntryRow(
                  entry: dayEntries[j],
                  showJournal: showJournal,
                  selected: _selected.contains(dayEntries[j].id),
                  onSelect: _selecting
                      ? () => setState(
                          () => _selected.contains(dayEntries[j].id)
                              ? _selected.remove(dayEntries[j].id)
                              : _selected.add(dayEntries[j].id),
                        )
                      : null,
                ),
              ),
            ),
          ],
        ),
      );

      if (i < days.length - 1) {
        final missing = dayOrdinal(day) - dayOrdinal(days[i + 1]) - 1;
        if (missing > 0) {
          children.add(SliverToBoxAdapter(child: _Gap(days: missing)));
        }
      }
    }
    return children;
  }
}

// ---------------------------------------------------------------------------
// Header
// ---------------------------------------------------------------------------

/// Pinned strip: what you are looking at, and the two ways to change it.
class _TopBar extends SliverPersistentHeaderDelegate {
  _TopBar({
    required this.height,
    required this.onJump,
    required this.ground,
    required this.searching,
    required this.controller,
    required this.filterLabel,
    required this.onQuery,
    required this.onOpenSearch,
    required this.onCloseSearch,
    required this.onOpenJournals,
  });

  final VoidCallback onJump;
  final double height;
  final Color ground;
  final bool searching;
  final TextEditingController controller;
  final String filterLabel;
  final ValueChanged<String> onQuery;
  final VoidCallback onOpenSearch, onCloseSearch, onOpenJournals;

  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlaps) {
    final text = Theme.of(context).textTheme;
    return Container(
      height: height,
      color: ground,
      padding: const EdgeInsets.only(left: 20, right: 8),
      child: Row(
        children: [
          Expanded(
            child: searching
                ? TextField(
                    controller: controller,
                    autofocus: true,
                    textInputAction: TextInputAction.search,
                    style: text.titleSmall,
                    decoration: const InputDecoration(
                      hintText: 'Search titles, writing and tags',
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      isDense: true,
                    ),
                    onChanged: onQuery,
                  )
                : InkWell(
                    onTap: onJump,
                    onLongPress: onJump,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        filterLabel.toUpperCase(),
                        style: text.utility,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
          ),
          IconButton(
            tooltip: searching ? 'Close search' : 'Search entries',
            icon: Icon(searching ? Icons.close : Icons.search, size: 21),
            onPressed: searching ? onCloseSearch : onOpenSearch,
          ),
          if (!searching)
            IconButton(
              tooltip: 'Manage journals',
              icon: const Icon(Icons.collections_bookmark_outlined, size: 20),
              onPressed: onOpenJournals,
            ),
        ],
      ),
    );
  }

  @override
  bool shouldRebuild(_TopBar old) =>
      old.height != height ||
      old.ground != ground ||
      old.searching != searching ||
      old.filterLabel != filterLabel;
}

/// Today's date and where you stand — the only place the accent is spent on
/// this screen besides today's bead on the spine.
class _FeedHeader extends ConsumerWidget {
  const _FeedHeader();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final text = Theme.of(context).textTheme;
    final now = ref.watch(todayProvider);
    final streak = ref.watch(streaksProvider).value;
    // Not the feed: that is filtered by notebook and month, and today's entry
    // is written whether or not the current filter shows it.
    final entries = ref.watch(insightsProvider).value ?? const <EntryInsight>[];
    final wroteToday = entries.any(
      (e) => dayOrdinal(e.entryDate) == dayOrdinal(now),
    );

    final facts = <String>[
      if (streak != null && streak.current > 0)
        '${streak.current}-day streak'
      else
        'no streak right now',
      wroteToday ? 'written today' : 'nothing yet today',
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            DateFormat('EEEE').format(now).toUpperCase(),
            style: text.utility,
          ),
          const SizedBox(height: 3),
          Text(
            DateFormat('d MMMM').format(now),
            style: MediaQuery.textScalerOf(context).scale(14) > 22
                ? text.displaySmall
                : text.displayLarge,
          ),
          const SizedBox(height: 9),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Today's bead, matching the one on the spine: a ring while the
              // day is still empty, filled once something is written.
              Padding(
                padding: const EdgeInsets.only(top: 4, right: 8),
                child: Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: wroteToday ? t.accent : Colors.transparent,
                    border: Border.all(color: t.accent, width: 1.5),
                  ),
                ),
              ),
              Expanded(
                child: Text(
                  facts.join('  ·  '),
                  style: text.meta.copyWith(color: t.inkDim),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Which notebook the feed is showing. Pills, not `FilterChip`s: the stock chip
/// is a 32dp lozenge with a checkmark that slides in, and four of them in a row
/// is the single most recognisable Material component on a screen.
class _JournalRail extends StatelessWidget {
  const _JournalRail({
    required this.journals,
    required this.selected,
    required this.onSelect,
  });

  final List<Journal> journals;
  final int? selected;
  final ValueChanged<int?> onSelect;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        children: [
          _Pill(
            label: 'All',
            selected: selected == null,
            onTap: () => onSelect(null),
          ),
          for (final j in journals)
            _Pill(
              label: j.name,
              color: Color(j.color),
              selected: selected == j.id,
              onTap: () => onSelect(selected == j.id ? null : j.id),
            ),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({
    required this.label,
    required this.selected,
    required this.onTap,
    this.color,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final text = Theme.of(context).textTheme;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: Radii.chip,
        // The visible pill is 32dp; the tap target around it is the full 48.
        child: Padding(
          padding: const EdgeInsets.only(right: 6),
          child: Center(
            child: Container(
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 11),
              // Selected is a page-white chip with an ink edge, not a solid
              // ink slab. Filling it made the filter the heaviest object on
              // the screen, and navigation is never allowed to outweigh the
              // writing or the one primary action.
              decoration: BoxDecoration(
                color: selected ? t.page : Colors.transparent,
                borderRadius: Radii.chip,
                border: Border.all(
                  color: selected ? t.ink : t.hairline,
                  width: selected ? 1.5 : 1,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (color != null) ...[
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: color,
                        borderRadius: const BorderRadius.all(
                          Radius.circular(1.5),
                        ),
                      ),
                    ),
                    const SizedBox(width: 7),
                  ],
                  Text(
                    label,
                    style: text.labelLarge!.copyWith(
                      fontSize: 13,
                      color: selected ? t.ink : t.inkDim,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Day structure
// ---------------------------------------------------------------------------

/// The date, said once, with the day's total time beside it.
class _DayHeading extends StatelessWidget {
  const _DayHeading({
    required this.day,
    required this.seconds,
    required this.count,
    required this.isToday,
    required this.isFirst,
  });

  final DateTime day;
  final int seconds;
  final int count;
  final bool isToday;
  final bool isFirst;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final text = Theme.of(context).textTheme;
    final thisYear = day.year == DateTime.now().year;
    final label = isToday
        ? 'Today'
        : DateFormat(thisYear ? 'EEE d MMM' : 'EEE d MMM yyyy').format(day);
    final time = formatWritingTime(seconds);

    return Semantics(
      header: true,
      child: Tooltip(
        excludeFromSemantics: true,
        message:
            '${formatCount(count, 'entry', 'entries')} \u00b7 ${formatTotalTime(seconds)} at the page',
        child: SpineRail(
          node: isToday ? SpineNode.today : SpineNode.day,
          weight: (seconds / 2700).clamp(0.0, 1.0),
          capTop: isFirst,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(0, 14, 20, 6),
            child: Wrap(
              spacing: 10,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  label.toUpperCase(),
                  style: text.utility.copyWith(
                    color: isToday ? t.accent : t.inkDim,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (time.isNotEmpty)
                  Text(time.toUpperCase(), style: text.utility),
                if (count > 1)
                  Text(
                    formatCount(count, 'entry', 'entries').toUpperCase(),
                    style: text.utility,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A run of days with nothing in it. Drawn, rather than closed up, because a
/// journal that hides its gaps cannot show a streak honestly.
class _Gap extends StatelessWidget {
  const _Gap({required this.days});
  final int days;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    return SpineRail(
      dotted: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(0, 11, 20, 11),
        child: Text(
          formatGap(days).toUpperCase(),
          style: Theme.of(
            context,
          ).textTheme.utility.copyWith(color: t.inkFaint),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// On this day
// ---------------------------------------------------------------------------

/// Entries from the same date in earlier years.
///
/// Previously a filled card containing more cards. It is now a band between two
/// rules: the same information, one level of nesting fewer, and it can sit
/// above the spine without competing with it.
class _ThrowbackBand extends ConsumerWidget {
  const _ThrowbackBand();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.tokens;
    final text = Theme.of(context).textTheme;
    final entries = ref.watch(throwbackProvider).value ?? const <Entry>[];
    final shown = {for (final e in entries) e.id};
    final week = (ref.watch(memoriesProvider('week')).value ?? const <Entry>[])
        .where((e) => !shown.contains(e.id))
        .toList();
    final first =
        (ref.watch(memoriesProvider('first')).value ?? const <Entry>[])
            .where(
              (e) => dayOrdinal(DateTime.now()) - dayOrdinal(e.entryDate) >= 7,
            )
            .toList();
    if (entries.isEmpty && week.isEmpty && first.isEmpty) {
      return const SizedBox.shrink();
    }

    return Container(
      margin: const EdgeInsets.only(top: 2, bottom: 2),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: t.hairline),
          bottom: BorderSide(color: t.hairline),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (entries.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 9, 20, 1),
              child: Text('ON THIS DAY', style: text.utility),
            ),
          for (final e in entries.take(3)) _ThrowbackRow(entry: e),
          if (week.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 9, 20, 1),
              child: Text('THIS WEEK LAST YEAR', style: text.utility),
            ),
          for (final e in week.take(2)) _ThrowbackRow(entry: e, dated: true),
          if (first.isNotEmpty && entries.isEmpty && week.isEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 9, 20, 1),
              child: Text('YOUR FIRST ENTRY', style: text.utility),
            ),
            _ThrowbackRow(entry: first.first),
          ],
          if (entries.length > 3)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 2, 20, 4),
              child: Text(
                '${entries.length - 3} more from this date'.toUpperCase(),
                style: text.utility,
              ),
            ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }
}

/// One line per memory. Deliberately set in the display face rather than the
/// reading face: this band is an index into older entries, not a place to read
/// them, and setting it as prose made it outrank today's writing underneath.
class _ThrowbackRow extends StatelessWidget {
  const _ThrowbackRow({required this.entry, this.dated = false});
  final Entry entry;

  /// Show the date rather than how many years ago it was.
  final bool dated;

  @override
  Widget build(BuildContext context) {
    final t = context.tokens;
    final text = Theme.of(context).textTheme;
    // Whole years: an entry from last December is not a year old in January.
    final now = DateTime.now(), day = entry.entryDate;
    final beforeAnniversary =
        now.month < day.month || (now.month == day.month && now.day < day.day);
    final years = dated ? 0 : now.year - day.year - (beforeAnniversary ? 1 : 0);
    final title = entry.title.trim().isNotEmpty
        ? entry.title.trim()
        : entryPreview(entry.plainText);

    return InkWell(
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => EditorScreen(entryId: entry.id)),
      ),
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 5),
        child: Row(
          children: [
            // Widens with the text scale rather than staying at 62dp, where
            // "1 year" wrapped onto two lines at the largest system font.
            SizedBox(
              width:
                  62 *
                  (MediaQuery.textScalerOf(context).scale(11) / 11).clamp(
                    1.0,
                    2.0,
                  ),
              child: Text(
                years == 0
                    ? DateFormat.MMMd().format(entry.entryDate)
                    : years == 1
                    ? '1 year'
                    : '$years years',
                style: text.meta.copyWith(color: t.inkFaint),
              ),
            ),
            Expanded(
              child: Text(
                title.isEmpty ? 'Empty entry' : title,
                style: text.titleSmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Icon(Icons.chevron_right, size: 16, color: t.inkFaint),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// States
// ---------------------------------------------------------------------------

class _FeedLoading extends StatelessWidget {
  const _FeedLoading();

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(),
          ),
          const SizedBox(height: 14),
          Text('OPENING YOUR JOURNAL', style: text.utility),
        ],
      ),
    );
  }
}

class _FeedError extends StatelessWidget {
  const _FeedError({required this.onRetry});
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text("Couldn't read your entries", style: text.titleLarge),
              const SizedBox(height: 8),
              Text(
                'Nothing has been lost — every entry is still in the database '
                'on this device. Try again, and if it keeps failing, close the '
                'app and reopen it.',
                style: text.bodySmall,
              ),
              const SizedBox(height: 18),
              FilledButton(onPressed: onRetry, child: const Text('Try again')),
            ],
          ),
        ),
      ),
    );
  }
}

class _FeedEmpty extends StatelessWidget {
  const _FeedEmpty({
    required this.query,
    required this.journalName,
    required this.onClearSearch,
    required this.onShowAll,
    required this.onWrite,
  });

  final String query;
  final String? journalName;
  final VoidCallback onClearSearch;
  final VoidCallback onShowAll;
  final VoidCallback onWrite;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final searching = query.trim().isNotEmpty;

    final (
      String title,
      String body,
      String action,
      VoidCallback onAction,
    ) = switch ((searching, journalName)) {
      (true, _) => (
        'No entry matches "${query.trim()}"',
        'Search looks at titles and the writing itself. A shorter word usually finds more.',
        'Clear search',
        onClearSearch,
      ),
      (false, final String name) => (
        'Nothing in $name yet',
        'This journal is empty. Write the first entry in it, or go back to all journals.',
        'Show all journals',
        onShowAll,
      ),
      _ => (
        'Nothing written yet',
        'A first entry does not have to be long. One line about today is a start, '
            'and it stays on this device.',
        'Write today',
        onWrite,
      ),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 40, 20, 40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: text.titleLarge),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Text(body, style: text.bodySmall),
          ),
          const SizedBox(height: 20),
          OutlinedButton(onPressed: onAction, child: Text(action)),
        ],
      ),
    );
  }
}

class _BulkTagDialog extends StatefulWidget {
  const _BulkTagDialog();

  @override
  State<_BulkTagDialog> createState() => _BulkTagDialogState();
}

class _BulkTagDialogState extends State<_BulkTagDialog> {
  // Owned by the dialog: it is still on screen, animating out, after
  // `showDialog` returns.
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Tag selected entries'),
    content: TextField(
      controller: _controller,
      maxLength: 32,
      decoration: const InputDecoration(labelText: 'Tag'),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context, _controller.text),
        child: const Text('Apply'),
      ),
    ],
  );
}

class _StickyDay extends SliverPersistentHeaderDelegate {
  _StickyDay({required this.child, required this.height});
  final double height;
  final Widget child;
  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;
  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => SizedBox.expand(
    child: ColoredBox(color: context.tokens.ground, child: child),
  );
  @override
  bool shouldRebuild(covariant _StickyDay oldDelegate) => true;
}
