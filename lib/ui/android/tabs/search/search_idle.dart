part of 'android_search_tab.dart';

/// Shown while the field is empty: recent searches as chips, and a line on
/// what the search covers.
class _SearchIdle extends ConsumerStatefulWidget {
  const _SearchIdle();

  @override
  ConsumerState<_SearchIdle> createState() => _SearchIdleState();
}

class _SearchIdleState extends ConsumerState<_SearchIdle> {
  static const _clearedKey = AccountDataSync.searchClearedCacheKey;
  final Set<String> _dismissedAccountTerms = {};

  @override
  void initState() {
    super.initState();
    LocalJsonStore.read(_clearedKey).then((_) {
      if (mounted) setState(() {});
    });
  }

  /// Empties the whole card: this phone's searches, and hides the account's.
  void _clearAll(List<OnlineSuggestion> account) {
    ref.read(recentSearchesProvider.notifier).clear();
    if (account.isEmpty) return;
    LocalJsonStore.write(_clearedKey, [
      for (final s in account) s.text.toLowerCase(),
    ]);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final recent = ref.watch(recentSearchesProvider);
    final isConnected = ref.watch(isOnlineConnectedProvider);
    final accountRecents = isConnected
        ? (ref.watch(onlineAccountSearchRecentsProvider).value ??
              const <OnlineSuggestion>[])
        : const <OnlineSuggestion>[];
    final stored = LocalJsonStore.readSync(_clearedKey);
    final cleared = {
      if (stored is List) ...stored.whereType<String>(),
    };
    final visibleAccountRecents = [
      for (final s in newerThanCleared(accountRecents, (s) => s.text, cleared))
        if (!_dismissedAccountTerms.contains(s.text) &&
            !recent.any((r) => r.toLowerCase() == s.text.toLowerCase()))
          s,
    ];

    if (recent.isEmpty && visibleAccountRecents.isEmpty) {
      return _CenteredMessage(
        icon: LucideIcons.search,
        title: l10n.searchLibraryHint,
        detail: l10n.searchScopeHint,
      );
    }

    return ListView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.s16,
        AppSpacing.s8,
        AppSpacing.s16,
        180,
      ),
      children: [
        if (recent.isNotEmpty || visibleAccountRecents.isNotEmpty) ...[
          HomeSectionHeader(
            label: l10n.recentEyebrow,
            title: l10n.searchesTitle,
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s4,
              AppSpacing.s8,
              0,
              AppSpacing.s14,
            ),
            trailing: _Pill(
              label: l10n.clear,
              onTap: () => _clearAll(accountRecents),
            ),
          ),
          AnalyzeCard(
            padding: const EdgeInsets.all(AppSpacing.s10),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final term in recent)
                  _RecentChip(
                    term: term,
                    onTap: () {
                      AppHaptics.light();
                      ref.read(searchQueryProvider.notifier).set(term);
                    },
                    onRemove: () =>
                        ref.read(recentSearchesProvider.notifier).remove(term),
                  ),
                for (final s in visibleAccountRecents)
                  _RecentChip(
                    term: s.text,
                    icon: LucideIcons.cloud,
                    onTap: () {
                      AppHaptics.light();
                      ref.read(searchQueryProvider.notifier).set(s.text);
                    },
                    onRemove: () {
                      setState(() => _dismissedAccountTerms.add(s.text));
                      if (s.feedbackToken != null) {
                        unawaited(YtmActivity.sendFeedback(s.feedbackToken!));
                      }
                    },
                  ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.s16),
        ],
        Padding(
          padding: const EdgeInsets.only(left: AppSpacing.s4),
          child: Text(
            l10n.searchScopeHint,
            style: AppFonts.jostStyle(
              color: Colors.white.withValues(alpha: 0.4),
              fontSize: 13,
            ),
          ),
        ),
      ],
    );
  }
}

class _RecentChip extends StatelessWidget {
  final String term;
  final VoidCallback onTap;
  final VoidCallback? onRemove;
  final IconData icon;

  const _RecentChip({
    required this.term,
    required this.onTap,
    this.onRemove,
    this.icon = LucideIcons.history,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.white.withValues(alpha: 0.06),
      borderRadius: BorderRadius.circular(AppRadius.xxl),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.only(
            left: AppSpacing.s12,
            right: onRemove == null ? AppSpacing.s12 : 0,
            top: onRemove == null ? AppSpacing.s8 : 0,
            bottom: onRemove == null ? AppSpacing.s8 : 0,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 14,
                color: Colors.white.withValues(alpha: 0.5),
              ),
              const SizedBox(width: AppSpacing.s8),
              Flexible(
                child: Text(
                  term,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppFonts.jostStyle(color: Colors.white, fontSize: 14),
                ),
              ),
              if (onRemove != null)
                InkWell(
                  onTap: onRemove,
                  customBorder: const CircleBorder(),
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.s11),
                    child: Icon(
                      LucideIcons.x,
                      size: 14,
                      color: Colors.white.withValues(alpha: 0.5),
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

class _NoResults extends StatelessWidget {
  final String query;
  const _NoResults({required this.query});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return _CenteredMessage(
      icon: LucideIcons.searchX,
      title: l10n.noResultsFor(query),
      detail: l10n.searchTryDifferent,
    );
  }
}

/// An icon, a line and a quieter line, centred in the space above the
/// keyboard. Scrollable so a short viewport never overflows.
class _CenteredMessage extends StatelessWidget {
  final IconData icon;
  final String title;
  final String detail;

  const _CenteredMessage({
    required this.icon,
    required this.title,
    required this.detail,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s32,
          vertical: AppSpacing.s24,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: Colors.white.withValues(alpha: 0.18)),
            const SizedBox(height: AppSpacing.s16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: AppFonts.jostStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.s6),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: AppFonts.jostStyle(
                color: Colors.white.withValues(alpha: 0.45),
                fontSize: 13,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
