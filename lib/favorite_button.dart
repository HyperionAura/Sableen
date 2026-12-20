import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'library.dart';

class FavoriteButton extends StatelessWidget {
  const FavoriteButton({
    super.key,
    required this.library,
    required this.id,
    this.dense = false,
  });

  final Library library;
  final String id;
  final bool dense;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: library.favorites,
    builder: (context, favorites, _) {
      final catalogId = library.catalogId(id);
      final saved = favorites.contains(catalogId);
      Future<void> toggle() async {
        try {
          await library.toggleFavorite(catalogId);
          selectionFeedback();
        } catch (_) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  context.tr('收藏未能保存', '收藏未能儲存', 'Could not save favorites'),
                ),
              ),
            );
          }
        }
      }

      if (dense) {
        return playerActionButton(
          context,
          tooltip: saved
              ? context.tr('取消收藏', '取消收藏', 'Remove from favorites')
              : context.tr('收藏剧目', '收藏劇目', 'Add to favorites'),
          selected: saved,
          icon: Icon(
            saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
          ),
          onPressed: toggle,
        );
      }
      final colors = Theme.of(context).colorScheme;
      final opaque = MediaQuery.highContrastOf(context);
      return IconButton.filledTonal(
        isSelected: saved,
        iconSize: 20,
        style: IconButton.styleFrom(
          minimumSize: const Size.square(36),
          fixedSize: const Size.square(36),
          tapTargetSize: MaterialTapTargetSize.padded,
          foregroundColor: saved ? colors.onPrimaryContainer : colors.onMedia,
          backgroundColor: saved
              ? colors.primaryContainer
              : (opaque ? colors.scrim : colors.mediaControl),
          animationDuration: TheaterMotion.duration(context, Durations.short3),
        ),
        icon: const Icon(Icons.bookmark_border_rounded),
        selectedIcon: const Icon(Icons.bookmark_rounded),
        tooltip: saved
            ? context.tr('取消收藏', '取消收藏', 'Remove from favorites')
            : context.tr('收藏剧目', '收藏劇目', 'Add to favorites'),
        onPressed: toggle,
      );
    },
  );
}
