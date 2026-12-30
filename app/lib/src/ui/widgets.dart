import 'package:doener_models/doener_models.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../core/session.dart';
import 'avatar.dart';
import 'brand.dart';

export 'brand.dart';

ThemeData buildTheme(Brightness brightness) {
  final isDark = brightness == Brightness.dark;
  final accent = accentFor(brightness);
  final ground = isDark ? night : paper;
  final card = isDark ? nightRaised : brand.card;
  final text = isDark ? nightText : ink;
  final quiet = isDark ? nightMuted : muted;
  final line = isDark ? nightLine : hairline;
  final scheme = ColorScheme.fromSeed(seedColor: accent, brightness: brightness).copyWith(
    primary: accent,
    onPrimary: isDark ? ink : Colors.white,
    error: isDark ? errorGlow : errorDeep,
    surface: ground,
    onSurface: text,
    onSurfaceVariant: quiet,
    surfaceContainerLowest: card,
    surfaceContainerLow: card,
    surfaceContainer: card,
    surfaceContainerHigh: isDark ? const Color(0xFF1F1E25) : const Color(0xFFECEBE6),
    surfaceContainerHighest: isDark ? const Color(0xFF26252D) : const Color(0xFFE6E5E0),
    outline: quiet,
    outlineVariant: line,
    inverseSurface: text,
    onInverseSurface: ground,
    secondaryContainer: accent.withValues(alpha: 0.14),
    // Label of a selected chip, which is filled with the text colour.
    onSecondaryContainer: ground,
  );
  final base = ThemeData(colorScheme: scheme, useMaterial3: true, scaffoldBackgroundColor: ground, dividerColor: line);
  TextStyle? display(TextStyle? style) => style?.merge(displayStyle);
  final textTheme = base.textTheme;
  final radius = BorderRadius.circular(brand.buttonRadius);
  final selectedChip = WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.selected) ? text : null);
  return base.copyWith(
    textTheme: textTheme.copyWith(
      displayLarge: display(textTheme.displayLarge),
      displayMedium: display(textTheme.displayMedium),
      displaySmall: display(textTheme.displaySmall),
      headlineLarge: display(textTheme.headlineLarge),
      headlineMedium: display(textTheme.headlineMedium),
      headlineSmall: display(textTheme.headlineSmall),
      titleLarge: display(textTheme.titleLarge),
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: ground,
      foregroundColor: text,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      titleTextStyle: displayStyle.copyWith(fontSize: 28, color: text),
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(brand.cardRadius), side: BorderSide(color: line)),
    ),
    dividerTheme: DividerThemeData(color: line, space: 1, thickness: 1),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: isDark ? nightRaised : ground,
      surfaceTintColor: Colors.transparent,
      dragHandleColor: line,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: ground,
      surfaceTintColor: Colors.transparent,
      indicatorColor: Colors.transparent,
      height: 76,
      iconTheme: WidgetStateProperty.resolveWith((states) => IconThemeData(color: states.contains(WidgetState.selected) ? text : quiet)),
      labelTextStyle: WidgetStateProperty.resolveWith((states) => TextStyle(
            fontSize: 12,
            color: states.contains(WidgetState.selected) ? text : quiet,
            fontWeight: states.contains(WidgetState.selected) ? FontWeight.w600 : FontWeight.w400,
          )),
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: ground,
      indicatorColor: Colors.transparent,
      selectedIconTheme: IconThemeData(color: text),
      unselectedIconTheme: IconThemeData(color: quiet),
      selectedLabelTextStyle: TextStyle(fontSize: 12, color: text, fontWeight: FontWeight.w600),
      unselectedLabelTextStyle: TextStyle(fontSize: 12, color: quiet),
    ),
    // Selected segments are filled with the text colour like chips, so the label stays readable.
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        backgroundColor: selectedChip,
        foregroundColor: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.selected) ? ground : text),
        side: WidgetStatePropertyAll(BorderSide(color: line)),
      ),
    ),
    chipTheme: ChipThemeData(
      color: selectedChip,
      checkmarkColor: ground,
      side: BorderSide(color: line),
      shape: RoundedRectangleBorder(borderRadius: radius),
    ),
    // Main actions carry the gradient, with dark text on it.
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        backgroundColor: const WidgetStatePropertyAll(Colors.transparent),
        foregroundColor: WidgetStatePropertyAll(ink),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: radius)),
        minimumSize: const WidgetStatePropertyAll(Size(64, 46)),
        textStyle: const WidgetStatePropertyAll(TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
        backgroundBuilder: (context, states, child) => Opacity(
          opacity: states.contains(WidgetState.disabled) ? 0.5 : 1,
          child: DecoratedBox(decoration: BoxDecoration(gradient: actionGradient, borderRadius: radius), child: child),
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(foregroundColor: text, side: BorderSide(color: line), shape: RoundedRectangleBorder(borderRadius: radius)),
    ),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(foregroundColor: accent)),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: card,
      foregroundColor: text,
      elevation: 2,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
    ),
    badgeTheme: BadgeThemeData(backgroundColor: text, textColor: ground),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: accent),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: card,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: line)),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: line)),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: accent, width: 1.5)),
    ),
  );
}

extension Accent on BuildContext {
  /// Links, rating marks and small hints: deep on light, glow on dark.
  Color get accent => Theme.of(this).colorScheme.primary;
}

class GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final Color? color;
  const GlassCard({super.key, required this.child, this.padding = const EdgeInsets.all(16), this.onTap, this.color});

  @override
  Widget build(BuildContext context) => Card(
        color: color,
        clipBehavior: Clip.antiAlias,
        child: InkWell(onTap: onTap, child: Padding(padding: padding, child: child)),
      );
}

/// 1–5 rating in half steps shown as fork-and-knife icons; averages show
/// rounded to half steps. Tapping the left half of an icon gives the half step;
/// dragging sideways across the icons changes the value as it goes.
class DoenerRating extends StatelessWidget {
  final double value;
  final double size;
  final ValueChanged<double>? onChanged;
  final String? label;
  const DoenerRating({super.key, required this.value, this.size = 16, this.onChanged, this.label});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final inactive = onChanged == null ? colors.outlineVariant : colors.outline;
    final shown = value.halfStep;
    final padding = size * 0.08;
    final cell = size + 2 * padding;
    // Several drag updates can arrive before the rebuild, so compare with the last one sent.
    var last = value;
    void select(double dx) {
      final i = (dx / cell).floor().clamp(0, 4);
      final v = i > 0 && dx - i * cell < padding + size / 2 ? i + 0.5 : i + 1.0;
      if (v == last) return;
      last = v;
      onChanged!(v);
    }

    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 1; i <= 5; i++)
          Padding(
            padding: EdgeInsets.symmetric(horizontal: padding),
            child: AnimatedScale(
              scale: onChanged != null && (i == shown || i - 0.5 == shown) ? 1.12 : 1,
              duration: const Duration(milliseconds: 200),
              child: i - 0.5 == shown
                  ? Stack(children: [
                      Icon(Icons.restaurant_outlined, size: size, color: inactive),
                      ClipRect(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          widthFactor: 0.5,
                          child: Icon(Icons.restaurant, size: size, color: context.accent),
                        ),
                      ),
                    ])
                  : Icon(
                      i <= shown ? Icons.restaurant : Icons.restaurant_outlined,
                      size: size,
                      color: i <= shown ? context.accent : inactive,
                    ),
            ),
          ),
      ],
    );
    if (onChanged == null) return row;
    final up = value == 0 ? 1.0 : value + 0.5;
    final down = value - 0.5;
    String describe(double score) {
      final text = score == 0 ? 'Nicht bewertet' : '${formatRating(score)} von 5';
      // Flutter Web labels the wrapper, but the nested range input only gets the value.
      return kIsWeb && label != null ? '$label, $text' : text;
    }

    void increase() => onChanged!(up);
    void decrease() => onChanged!(down);

    return Focus(
      onKeyEvent: (_, event) {
        if (event is KeyUpEvent) return KeyEventResult.ignored;
        final key = event.logicalKey;
        if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.arrowUp) {
          if (value < 5) increase();
        } else if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowDown) {
          if (value > 1) decrease();
        } else {
          return KeyEventResult.ignored;
        }
        return KeyEventResult.handled;
      },
      child: Semantics(
        slider: true,
        label: label,
        value: describe(value),
        increasedValue: value < 5 ? describe(up) : null,
        decreasedValue: value > 1 ? describe(down) : null,
        onIncrease: value < 5 ? increase : null,
        onDecrease: value > 1 ? decrease : null,
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTapUp: (d) => select(d.localPosition.dx),
          onHorizontalDragStart: (d) => select(d.localPosition.dx),
          onHorizontalDragUpdate: (d) => select(d.localPosition.dx),
          child: Builder(
            builder: (context) => Container(
              constraints: const BoxConstraints(minHeight: 44),
              foregroundDecoration: Focus.of(context).hasFocus
                  ? BoxDecoration(border: Border.all(color: context.accent, width: 2), borderRadius: BorderRadius.circular(8))
                  : null,
              child: row,
            ),
          ),
        ),
      ),
    );
  }
}

class DimensionChip extends StatelessWidget {
  final String label;
  final double value;
  const DimensionChip({super.key, required this.label, required this.value});

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: Theme.of(context).textTheme.labelSmall),
          const SizedBox(width: 3),
          DoenerRating(value: value, size: 11),
        ],
      );
}

/// What a review rated, as small chips — only the food [diet] eats.
class RatingChips extends StatelessWidget {
  final Map<RatingItem, double> ratings;
  final Diet diet;
  const RatingChips({super.key, required this.ratings, required this.diet});

  @override
  Widget build(BuildContext context) {
    final items = [for (final item in RatingItem.values) if (ratings[item] != null && diet.allows(item.diet)) item];
    if (items.isEmpty) return const SizedBox.shrink();
    return Wrap(spacing: 12, runSpacing: 4, children: [
      for (final item in items) DimensionChip(label: item.isDoener ? item.label : '${item.emoji} ${item.label}', value: ratings[item]!),
    ]);
  }
}

/// A check-in or review, framed in the feed and compact in profiles. [highlight] marks friends. Reviews show
/// [score] and the rated items [diet] eats.
class ActivityCard extends StatelessWidget {
  final FeedItemType type;
  final bool framed;
  final String? placeName;
  final String title;

  /// The author, for the profile picture; without one, an icon for the [type].
  final UserDto? user;

  /// The author's tier, in front of [subtitle]. A tap on [title] opens [onTitleTap].
  final Tier? tier;
  final VoidCallback? onTitleTap;
  final String? subtitle;
  final DateTime timestamp;
  final double? score;
  final Map<RatingItem, double> ratings;
  final Diet diet;
  final String? text;
  final String? foodType;
  final String? photoId;
  final Uint8List? photo;
  final bool onSite;
  final bool regular;
  final bool pending;
  final bool highlight;
  final VoidCallback? onTap;

  /// [ContentMenu] on someone else's activity.
  final Widget? menu;

  /// Below the post, e.g. friends' reactions.
  final Widget? footer;

  const ActivityCard({
    super.key,
    required this.type,
    this.framed = false,
    this.placeName,
    required this.title,
    this.user,
    this.tier,
    this.onTitleTap,
    this.subtitle,
    required this.timestamp,
    this.score,
    this.ratings = const {},
    this.diet = Diet.all,
    this.text,
    this.foodType,
    this.photoId,
    this.photo,
    this.onSite = false,
    this.regular = false,
    this.pending = false,
    this.highlight = false,
    this.onTap,
    this.menu,
    this.footer,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isVisit = type == FeedItemType.visit;
    final food = FoodItem.byId(foodType);
    final visitLabel = food == null ? 'Check-in' : '${food.emoji} ${food.label}';
    final body = Padding(
      padding: framed ? const EdgeInsets.all(16) : const EdgeInsets.fromLTRB(12, 14, 0, 14),
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (user case final user?) GestureDetector(onTap: onTitleTap, child: AvatarView(user, radius: 18)) else CircleAvatar(
                  radius: 18,
                  backgroundColor: theme.colorScheme.onSurface.withValues(alpha: 0.06),
                  child: isVisit && foodType != null
                      ? Text(foodEmoji(foodType), style: const TextStyle(fontSize: 18))
                      : Icon(isVisit ? Icons.check_circle : Icons.restaurant, size: 18, color: context.accent),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        Flexible(child: NameLink(title, onTap: onTitleTap)),
                        if (highlight) ...[
                          const SizedBox(width: 6),
                          Icon(Icons.group, size: 14, color: context.accent, semanticLabel: 'Kontakt'),
                        ],
                        if (onSite) ...[const SizedBox(width: 8), OnSiteBadge(regular: regular)],
                      ]),
                      // The tier leads the second line, so a long name can't cut it short.
                      if (tier != null || subtitle != null)
                        Text.rich(
                          TextSpan(children: [
                            if (tier != null)
                              TextSpan(text: tier!.displayName, style: TextStyle(color: context.accent, fontWeight: FontWeight.w600)),
                            if (tier != null && subtitle != null) const TextSpan(text: ' · '),
                            if (subtitle != null) TextSpan(text: subtitle),
                          ]),
                          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
                        ),
                    ],
                  ),
                ),
                if (pending) const Padding(padding: EdgeInsets.only(right: 6), child: Icon(Icons.cloud_upload_outlined, size: 16)),
                const SizedBox(width: 8),
                Text(relativeTime(timestamp), style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.outline)),
                ?menu,
              ],
            ),
            if (placeName != null) ...[
              const SizedBox(height: 12),
              Text(placeName!, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              Text(Localizations.localeOf(context).languageCode == 'en'
                ? (isVisit ? '$visitLabel · Friends only' : highlight ? 'Public review · Contact' : 'Public review · Nearby')
                : (isVisit ? '$visitLabel · Nur Kontakte' : highlight ? 'Öffentliche Bewertung · Kontakt' : 'Öffentliche Bewertung · Im Umkreis'), style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.outline)),
            ],
            if (score != null) ...[const SizedBox(height: 8), DoenerRating(value: score!, size: 14)],
            if (ratings.isNotEmpty) ...[const SizedBox(height: 6), RatingChips(ratings: ratings, diet: diet)],
            if (text != null && text!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(text!, style: TextStyle(color: theme.colorScheme.onSurfaceVariant)),
            ],
            if (photo != null || photoId != null) ...[const SizedBox(height: 10), ReviewPhoto(photoId: photoId, bytes: photo)],
            if (footer != null) ...[const SizedBox(height: 10), footer!],
          ],
        ),
    );
    final card = InkWell(onTap: onTap, borderRadius: framed ? BorderRadius.circular(14) : null, child: body);
    if (!framed) {
      return DecoratedBox(decoration: BoxDecoration(border: Border(
        bottom: BorderSide(color: theme.dividerColor),
        left: BorderSide(color: highlight ? context.accent : Colors.transparent, width: 3),
      )), child: card);
    }
    return Padding(padding: const EdgeInsets.only(bottom: 16), child: Material(
      color: theme.cardTheme.color, clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: theme.dividerColor)),
      child: card,
    ));
  }
}

/// The tier next to someone's name, see [Tier].
class TierLabel extends StatelessWidget {
  final Tier tier;
  const TierLabel(this.tier, {super.key});

  @override
  Widget build(BuildContext context) => Text(
        tier.displayName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: context.accent, fontWeight: FontWeight.w600),
      );
}

/// Someone's name; a tap opens their profile.
class NameLink extends StatelessWidget {
  final String name;
  final VoidCallback? onTap;
  const NameLink(this.name, {super.key, this.onTap});

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Text(name, style: const TextStyle(fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
        ),
      );
}

/// The reviewer checked in at the place: "vor Ort", or "Stammgast" on [regularVisits] days or more.
class OnSiteBadge extends StatelessWidget {
  final bool regular;
  const OnSiteBadge({super.key, this.regular = false});

  @override
  Widget build(BuildContext context) => Tooltip(
        message: regular ? 'Hat hier an $regularVisits oder mehr Tagen eingecheckt' : 'Hat hier eingecheckt',
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(regular ? Icons.workspace_premium : Icons.verified, size: 14, color: Colors.green.shade600),
          const SizedBox(width: 3),
          Text(regular ? 'Stammgast' : 'vor Ort',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(color: Colors.green.shade600, fontWeight: FontWeight.w600)),
        ]),
      );
}

/// A review photo: [bytes] while it waits for upload, otherwise loaded by
/// [photoId]. A tap shows it whole.
class ReviewPhoto extends StatelessWidget {
  final String? photoId;
  final Uint8List? bytes;
  final double height;
  final double width;
  const ReviewPhoto({super.key, this.photoId, this.bytes, this.height = 180, this.width = double.infinity});

  @override
  Widget build(BuildContext context) {
    final image = bytes != null ? MemoryImage(bytes!) : NetworkImage('${context.read<Session>().apiBase}/photos/$photoId') as ImageProvider;
    return GestureDetector(
      onTap: () => showDialog<void>(
        context: context,
        builder: (context) => GestureDetector(
          onTap: () => Navigator.of(context).pop(),
          child: InteractiveViewer(child: Image(image: image, fit: BoxFit.contain)),
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image(
          image: image,
          height: height,
          width: width,
          fit: BoxFit.cover,
          errorBuilder: (context, _, _) => Container(
            height: height,
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: Icon(Icons.broken_image_outlined, color: Theme.of(context).colorScheme.outline),
          ),
        ),
      ),
    );
  }
}

/// Place number in a ranking, big; the podium in full colour.
class RankBadge extends StatelessWidget {
  final int rank;
  const RankBadge({super.key, required this.rank});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: 40,
      child: Text('$rank', style: numberStyle.copyWith(fontSize: rank < 10 ? 44 : 34, color: rank <= 3 ? scheme.onSurface : scheme.outline)),
    );
  }
}

/// A score with its number of reviews, big as the rank next to it.
class ScoreBlock extends StatelessWidget {
  final double average;
  final int count;
  final double size;
  const ScoreBlock({super.key, required this.average, required this.count, this.size = 32});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Text(formatRating(average), style: numberStyle.copyWith(fontSize: size, color: theme.colorScheme.onSurface)),
        const SizedBox(height: 2),
        Text('$count Bew.', style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.outline)),
      ],
    );
  }
}

/// A tappable row with a hairline below, for lists of places.
class HairlineRow extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  const HairlineRow({super.key, required this.child, this.onTap});

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: Theme.of(context).dividerColor))),
          child: child,
        ),
      );
}

class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String message;
  final Widget? action;
  const EmptyState({super.key, required this.icon, required this.title, required this.message, this.action});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: theme.colorScheme.outline),
            const SizedBox(height: 12),
            Text(title, style: theme.textTheme.titleMedium, textAlign: TextAlign.center),
            const SizedBox(height: 6),
            Text(message, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.outline), textAlign: TextAlign.center),
            if (action != null) ...[const SizedBox(height: 16), action!],
          ],
        ),
      ),
    );
  }
}

class SectionTitle extends StatelessWidget {
  final String title;
  final Widget? trailing;
  const SectionTitle({super.key, required this.title, this.trailing});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(
          children: [
            Expanded(child: Text(title, style: displayStyle.copyWith(fontSize: 22, color: Theme.of(context).colorScheme.onSurface))),
            ?trailing,
          ],
        ),
      );
}

class Pill extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  const Pill({super.key, required this.child, this.onTap});

  @override
  Widget build(BuildContext context) => Material(
        elevation: 3,
        shape: const StadiumBorder(),
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8), child: child),
        ),
      );
}

String formatRating(double value) => value.toStringAsFixed(1).replaceAll('.', ',');

/// Cents as "7,50 €".
String formatPrice(int cents) => '${(cents / 100).toStringAsFixed(2).replaceAll('.', ',')} €';

String formatDate(DateTime date) => DateFormat('d. MMM y', 'de').format(date.toLocal());

String formatDateTime(DateTime date) => DateFormat('d. MMM y, HH:mm', 'de').format(date.toLocal());

/// A calendar day like "2. Oktober" — dates without a time of day.
String formatDay(DateTime day) => DateFormat('d. MMMM', 'de').format(day);

/// An opening Google announced: "am 15. Oktober", or "im Oktober" when only the month is known.
String formatOpening(String opensOn) {
  final parts = opensOn.split('-').map(int.parse).toList();
  final date = DateTime(parts[0], parts[1], parts.length > 2 ? parts[2] : 1);
  return parts.length > 2 ? 'am ${formatDay(date)}' : 'im ${DateFormat('MMMM', 'de').format(date)}';
}

String relativeTime(DateTime date) {
  final diff = DateTime.now().difference(date);
  if (diff.inMinutes < 1) return 'gerade eben';
  if (diff.inMinutes < 60) return 'vor ${diff.inMinutes} Min.';
  if (diff.inHours < 24) return 'vor ${diff.inHours} Std.';
  if (diff.inDays == 1) return 'gestern';
  if (diff.inDays < 7) return 'vor ${diff.inDays} Tagen';
  return formatDate(date);
}

String foodEmoji(String? foodType) => FoodItem.byId(foodType)?.emoji ?? '✅';

void showMessage(BuildContext context, String message) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));

/// Consistent modal sheet used for all forms.
Future<T?> showAppSheet<T>(BuildContext context, WidgetBuilder builder) => showModalBottomSheet<T>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Tall sheets scroll instead of closing on a downward swipe, so the handle row gets a close button.
          SizedBox(
            height: 48,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  width: 32,
                  height: 4,
                  decoration: BoxDecoration(color: Theme.of(context).bottomSheetTheme.dragHandleColor, borderRadius: BorderRadius.circular(2)),
                ),
                Positioned(
                  right: 4,
                  child: IconButton(icon: const Icon(Icons.close), tooltip: 'Schließen', onPressed: () => Navigator.pop(context)),
                ),
              ],
            ),
          ),
          Flexible(child: builder(context)),
        ],
      ),
    ),
  ),
);

/// A sheet's form with its button pinned below, where an open keyboard can't hide it.
class SheetForm extends StatelessWidget {
  final List<Widget> children;
  final Widget action;
  const SheetForm({super.key, required this.children, required this.action});

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 0, 20, 8), children: children)),
          Padding(padding: const EdgeInsets.fromLTRB(20, 8, 20, 16), child: action),
        ],
      );
}
