import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'navigation_glass.dart';

class TheaterNavigation extends StatelessWidget {
  const TheaterNavigation({
    super.key,
    required this.mode,
    required this.index,
    required this.select,
  });

  final Glass mode;
  final int index;
  final ValueChanged<int> select;

  static double _height(BuildContext context) =>
      54 + MediaQuery.textScalerOf(context).scale(12);

  static double contentInset(BuildContext context) => _height(context) + 22;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final material = MediaQuery.highContrastOf(context) ? Glass.solid : mode;
    final theme = NavigationBarTheme.of(context).copyWith(
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return Theme.of(context).textTheme.labelMedium?.copyWith(
          color: colors.onSurface,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          letterSpacing: 0,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          size: 24,
          color: states.contains(WidgetState.selected)
              ? colors.onSecondaryContainer
              : colors.onSurface,
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: NavigationGlass(
          material: material,
          child: NavigationBarTheme(
            data: theme,
            child: NavigationBar(
              selectedIndex: index,
              onDestinationSelected: (next) {
                selectionFeedback();
                select(next);
              },
              height: _height(context),
              backgroundColor: Colors.transparent,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              indicatorColor: colors.secondaryContainer,
              indicatorShape: material == Glass.aero
                  ? RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: BorderSide(
                        color: colors.onSecondaryContainer.withValues(
                          alpha: .20,
                        ),
                      ),
                    )
                  : const StadiumBorder(),
              labelPadding: const EdgeInsets.only(top: 3),
              animationDuration: TheaterMotion.duration(
                context,
                Durations.short4,
              ),
              destinations: [
                NavigationDestination(
                  label: context.tr('剧场', '劇場', 'Theater'),
                  icon: const Icon(Icons.movie_outlined),
                  selectedIcon: const Icon(Icons.movie_rounded),
                ),
                NavigationDestination(
                  label: context.tr('历史纪录', '歷史紀錄', 'History'),
                  icon: const Icon(Icons.history_rounded),
                ),
                NavigationDestination(
                  label: context.tr('收藏', '收藏', 'Favorites'),
                  icon: const Icon(Icons.bookmarks_outlined),
                  selectedIcon: const Icon(Icons.bookmarks_rounded),
                ),
                NavigationDestination(
                  label: context.tr('设置', '設定', 'Settings'),
                  icon: const Icon(Icons.settings_outlined),
                  selectedIcon: const Icon(Icons.settings_rounded),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
