import 'dart:convert';

import 'package:doener_models/doener_models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../../core/app_data.dart';
import '../../core/haptics.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';

enum _Answer { yes, no, unknown }

/// What the card at the top rates: the Döner, or the food without meat.
List<RatingItem> _mainItems(Diet diet, RatingItem filling) => switch (diet) {
      Diet.all => diet.scoreItems(filling),
      Diet.vegetarian => const [RatingItem.falafel, RatingItem.halloumi, RatingItem.sauce, RatingItem.salat, RatingItem.brot],
      Diet.vegan => const [
          RatingItem.veganDoener,
          RatingItem.falafel,
          RatingItem.veganSauce,
          RatingItem.hummus,
          RatingItem.salat,
          RatingItem.brot,
        ],
    };

/// Pops `true` when a review was saved. Experts start from what others said
/// "mit allem" means here ([summary]).
class ReviewSheet extends StatefulWidget {
  final PlaceDto place;
  final PlaceSummaryDto? summary;
  const ReviewSheet({super.key, required this.place, this.summary});

  @override
  State<ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends State<ReviewSheet> {
  late final LocalReview? _local = context.read<AppData>().reviews[widget.place.placeId];
  late final ReviewDto? _existing = _local?.dto;
  late final _visit = context.read<AppData>().visitsAt(widget.place.placeId).firstOrNull?.dto;
  late final bool _checkedIn = (_existing?.onSite ?? false) || _visit != null;
  late RatingItem _filling = _existing?.filling ?? _initialFilling();

  RatingItem _initialFilling() {
    final visit = _visit;
    if (_diet != Diet.all || visit == null || DateTime.now().difference(visit.visitedAt) > toReviewWindow) return RatingItem.fleisch;
    return RatingItem.fillings.asNameMap()[visit.foodType] ?? RatingItem.fleisch;
  }

  late final Diet _diet = context.read<Session>().diet;
  late final bool _expert = context.read<Session>().expertMode;
  late final _text = TextEditingController(text: _existing?.text);
  late final _price = TextEditingController(text: _existing?.price == null ? '' : formatPrice(_existing!.price!).replaceAll(' €', ''));
  late final _ratings = {...?_existing?.ratings};
  late final _extras = {for (final item in RatingItem.extraItems) if (_ratings.containsKey(item)) item};
  late _Answer? _vegan = _answer(_existing?.veganOptions);
  late _Answer? _ayran = _answer(_existing?.ayranHomemade);
  late _Answer? _halal = _answer(_existing?.halal);
  late final _ingredients = <Ingredient>{...?(_existing?.ingredients ?? widget.summary?.ingredients)};
  late final _meats = <Meat>{...?(_existing?.meats ?? widget.summary?.meats)};
  late Skewer? _skewer = _existing?.skewer ?? widget.summary?.skewer;
  late MeatDistribution? _meatDistribution = _existing != null ? _existing.meatDistribution : widget.summary?.meatDistribution;
  late Bread? _bread = _existing?.bread ?? widget.summary?.bread;

  /// Prefilled from the others, the expert part only counts once it's touched.
  late bool _expertTouched = _existing?.ingredients != null;

  /// Picked now or still waiting for upload; replaces the photo on the server.
  late Uint8List? _photo = _local?.photo;
  bool _removePhoto = false;
  String? _photoError;

  bool get _hasPhoto => _photo != null || (_existing?.photoId != null && !_removePhoto);

  static _Answer? _answer(bool? value) => value == null ? null : (value ? _Answer.yes : _Answer.no);
  static bool? _bool(_Answer? answer) => switch (answer) { _Answer.yes => true, _Answer.no => false, _ => null };

  /// The entered price in cents, null if empty or not a number.
  int? get _cents => switch (double.tryParse(_price.text.trim().replaceAll(',', '.'))) {
        final euros? => (euros * 100).round(),
        null => null,
      };

  String? get _priceError {
    if (_price.text.trim().isEmpty) return null;
    final cents = _cents;
    return cents == null || cents < Validation.priceMin || cents > Validation.priceMax ? 'Zwischen 1 und 30 €' : null;
  }

  bool get _canSave =>
      _priceError == null &&
      (_ratings.isNotEmpty ||
          _cents != null ||
      _bool(_vegan) != null ||
      _bool(_ayran) != null ||
      _bool(_halal) != null ||
      _expertTouched ||
          _hasPhoto ||
          Validation.clean(_text.text) != null);

  @override
  void dispose() {
    _text.dispose();
    _price.dispose();
    super.dispose();
  }

  void _rate(RatingItem item, double value) {
    Haptics.tick();
    setState(() {
        if (value == 0) {
          _ratings.remove(item);
          return;
        }
        _ratings[item] = value;
        // Rating vegan food or ayran answers the question.
        if (RatingItem.veganItems.contains(item)) _vegan = _Answer.yes;
        if (item == RatingItem.ayran) _ayran = _Answer.yes;
      });
  }

  void _toggleExtra(RatingItem item) => setState(() {
        if (_extras.remove(item)) {
          _ratings.remove(item);
        } else {
          _extras.add(item);
        }
      });

  void _answerVegan(_Answer? answer) => setState(() {
        _vegan = answer;
        if (answer != _Answer.yes) RatingItem.veganItems.forEach(_ratings.remove);
      });

  void _answerAyran(_Answer? answer) => setState(() {
        _ayran = answer;
        if (answer != _Answer.yes) _ratings.remove(RatingItem.ayran);
      });

  void _expertChange(VoidCallback change) => setState(() {
        change();
        _expertTouched = true;
      });

  Future<void> _pickPhoto(ImageSource source) async {
    final file = await ImagePicker().pickImage(source: source, maxWidth: 1600, maxHeight: 1600, imageQuality: 75);
    if (file == null) return;
    final bytes = await file.readAsBytes();
    setState(() {
      if (Validation.photoType(bytes) == null) {
        _photoError = 'Das Foto muss ein JPEG, PNG oder WebP sein.';
      } else if (bytes.length > Validation.reviewPhotoMaxBytes) {
        _photoError = 'Das Foto ist zu groß.';
      } else {
        _photo = bytes;
        _photoError = null;
      }
    });
  }

  void _dropPhoto() => setState(() {
        _photo = null;
        _removePhoto = true;
      });

  Future<void> _save() async {
    await context.read<AppData>().saveReview(
          widget.place,
          UpsertReviewRequest(
            ratings: Map.of(_ratings),
            filling: _filling,
            veganOptions: _bool(_vegan),
            ayranHomemade: _bool(_ayran),
            halal: _bool(_halal),
            price: _cents,
            // Without expert mode, earlier answers stay as they were.
            ingredients: _expertTouched ? (_ingredients.toList()..sort((a, b) => a.index.compareTo(b.index))) : _existing?.ingredients,
            meats: _expertTouched ? (_meats.toList()..sort((a, b) => a.index.compareTo(b.index))) : _existing?.meats,
            skewer: _expertTouched ? _skewer : _existing?.skewer,
            meatDistribution: _expertTouched ? _meatDistribution : _existing?.meatDistribution,
            bread: _expertTouched ? _bread : _existing?.bread,
            text: Validation.clean(_text.text),
            photoBase64: _photo == null ? null : base64.encode(_photo!),
            removePhoto: _removePhoto && _photo == null,
          ),
        );
    Haptics.success();
    if (mounted) Navigator.of(context).pop(true);
  }

  String _itemLabel(RatingItem item) =>
      item == RatingItem.nudeln && Localizations.localeOf(context).languageCode == 'en' ? 'Pasta' : item.label;

  Widget _row(RatingItem item) {
    final value = _ratings[item] ?? 0;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_itemLabel(item)),
                if (item.hint != null) Text(item.hint!, style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.outline)),
              ],
            ),
          ),
          DoenerRating(value: value, label: item.label, size: 28, onChanged: (v) => _rate(item, v)),
          // Fixed slot so the row height doesn't jump when the clear button appears.
          SizedBox.square(
            dimension: 44,
            child: value > 0
                ? IconButton(
                    tooltip: '${item.label} zurücksetzen',
                    icon: const Icon(Icons.cancel, size: 18),
                    onPressed: () => _rate(item, 0),
                  )
                : null,
          ),
        ],
      ),
    );
  }

  Widget _question(String title, _Answer? value, ValueChanged<_Answer?> onChanged, List<RatingItem> items) {
    final theme = Theme.of(context);
    return GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: theme.textTheme.titleSmall),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final (answer, label) in const [(_Answer.yes, 'Ja'), (_Answer.no, 'Nein'), (_Answer.unknown, 'Weiß nicht')])
                ChoiceChip(label: Text(label), selected: value == answer, onSelected: (on) => onChanged(on ? answer : null)),
            ],
          ),
          if (value == _Answer.yes && items.isNotEmpty) ...[
            const SizedBox(height: 4),
            for (final item in items) _row(item),
            Text('Nur bewerten, was du probiert hast. „Ja“ allein hilft auch.',
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline)),
          ],
        ],
      ),
    );
  }

  Widget _expertCard() {
    final theme = Theme.of(context);
    Widget label(String text) => Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 6),
          child: Text(text, style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.outline)),
        );
    Widget pick<T>(List<T> values, T? selected, String Function(T) labelOf, void Function(T?) onPicked) => Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final v in values)
              ChoiceChip(label: Text(labelOf(v)), selected: selected == v, onSelected: (on) => _expertChange(() => onPicked(on ? v : null))),
          ],
        );
    final hint = _existing?.ingredients != null
        ? 'Deine Angaben vom letzten Mal.'
        : (widget.summary?.experts ?? 0) > 0
            ? 'Vorausgefüllt mit dem, was andere angekreuzt haben. Tipp an, was fehlte oder dazukam.'
            : 'Tipp an, was mit drin war.';
    return GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('🔎 Mit allem heißt hier …', style: theme.textTheme.titleSmall),
          Text(hint, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline)),
          for (final group in IngredientGroup.values) ...[
            label(switch (group) {
              IngredientGroup.special => '${group.label} ✨',
              IngredientGroup.sauce => '${group.label} · mehrere möglich',
              IngredientGroup.salad => group.label,
            }),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final i in Ingredient.values.where((i) => i.group == group))
                  FilterChip(
                    label: Text(Localizations.localeOf(context).languageCode == 'en' ? i.labelEn : i.label),
                    selected: _ingredients.contains(i),
                    onSelected: (on) => _expertChange(() => on ? _ingredients.add(i) : _ingredients.remove(i)),
                  ),
              ],
            ),
          ],
          if (_diet == Diet.all) ...[
            label('Fleisch · mehrere möglich'),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final m in Meat.values)
                  FilterChip(
                    label: Text(m.label),
                    selected: _meats.contains(m),
                    onSelected: (on) => _expertChange(() => on ? _meats.add(m) : _meats.remove(m)),
                  ),
              ],
            ),
            label(Localizations.localeOf(context).languageCode == 'en' ? 'Meat distribution' : 'Fleischverteilung'),
            pick(MeatDistribution.values, _meatDistribution,
                (m) => Localizations.localeOf(context).languageCode == 'en' ? m.labelEn : m.label, (m) => _meatDistribution = m),
            label('Spieß'),
            pick(Skewer.values, _skewer, (s) => s.label, (s) => _skewer = s),
          ],
          label('Brot'),
          pick(Bread.values, _bread, (b) => b.label, (b) => _bread = b),
        ],
      ),
    );
  }

  static const _labels = ['', 'Schlecht', 'Naja', 'Okay', 'Gut', 'Ausgezeichnet'];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final main = _mainItems(_diet, _filling);
    final extras = [for (final item in RatingItem.extraItems) if (_diet.allows(item.diet) && !main.contains(item)) item];
    final score = (_diet == Diet.all ? ReviewDto.doenerScore(_ratings, _filling, _existing) : _diet.score(_ratings)?.halfStep) ?? 0;
    final english = Localizations.localeOf(context).languageCode == 'en';
    return SheetForm(
      action: FilledButton(onPressed: _canSave ? _save : null, child: const Text('Speichern')),
      children: [
        Text(_existing == null ? 'Bewerten' : 'Bewertung bearbeiten', style: theme.textTheme.titleLarge, textAlign: TextAlign.center),
        Text(widget.place.name, textAlign: TextAlign.center, style: TextStyle(color: theme.colorScheme.outline)),
        const SizedBox(height: 16),
        GlassCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(switch (_diet) {
                Diet.all => english ? '🥙 Döner with' : '🥙 Döner mit',
                Diet.vegetarian => '🧆 Ohne Fleisch',
                Diet.vegan => '🌱 Vegan',
              }, style: theme.textTheme.titleSmall),
              if (_diet == Diet.all)
                Wrap(
                  spacing: 6,
                  children: [
                    for (final item in RatingItem.fillings)
                      ChoiceChip(
                        label: Text(english && item == RatingItem.fleisch ? 'Meat' : item.label),
                        selected: _filling == item,
                        onSelected: (_) => setState(() {
                          if (_ratings.containsKey(_filling)) _extras.add(_filling);
                          _filling = item;
                        }),
                      ),
                  ],
                ),
              for (final item in main) _row(item),
              const Divider(height: 20),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('Gesamt', style: theme.textTheme.titleSmall),
                  DoenerRating(value: score, size: 22),
                  if (score > 0)
                    Text(
                      _labels[score.round()],
                      style: TextStyle(color: context.accent, fontWeight: FontWeight.w600),
                    ),
                ],
              ),
              const Divider(height: 20),
              _row(RatingItem.groesse),
              Row(
                children: [
                  const Expanded(child: Text('💶 Was hast du bezahlt?')),
                  SizedBox(
                    width: 110,
                    child: TextField(
                      controller: _price,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      textAlign: TextAlign.end,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(hintText: '7,50', suffixText: '€', errorText: _priceError, isDense: true),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (_diet == Diet.vegan)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => _answerVegan(_vegan == _Answer.no ? null : _Answer.no),
              child: Text(_vegan == _Answer.no ? '✓ Hier gibt’s nichts Veganes' : 'Hier gibt’s nichts Veganes'),
            ),
          ),
        if (extras.isNotEmpty) ...[
          const SizedBox(height: 12),
          GlassCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Was gab’s noch?', style: theme.textTheme.titleSmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final item in extras)
                      FilterChip(
                        avatar: Text(item.emoji),
                        label: Text(_itemLabel(item)),
                        selected: _extras.contains(item),
                        onSelected: (_) => _toggleExtra(item),
                      ),
                  ],
                ),
                if (_diet == Diet.all && _filling != RatingItem.fleisch && _ratings.containsKey(RatingItem.fleisch)) _row(RatingItem.fleisch),
                for (final item in extras)
                  if (_extras.contains(item)) _row(item),
              ],
            ),
          ),
        ],
        if (_diet != Diet.vegan) ...[
          const SizedBox(height: 12),
          _question('🌱 Vegane Optionen?', _vegan, _answerVegan, RatingItem.veganItems),
          const SizedBox(height: 12),
          _question('🥛 Selbstgemachter Ayran?', _ayran, _answerAyran, const [RatingItem.ayran]),
        ],
        if (_diet == Diet.all) ...[
          const SizedBox(height: 12),
          _question('Fleisch halal?', _halal, (answer) => setState(() => _halal = answer), const []),
        ],
        if (_expert) ...[const SizedBox(height: 12), _expertCard()],
        const SizedBox(height: 16),
        if (_hasPhoto) ...[
          ReviewPhoto(photoId: _existing?.photoId, bytes: _photo),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(onPressed: _dropPhoto, icon: const Icon(Icons.delete_outline), label: const Text('Foto entfernen')),
          ),
        ] else
          Row(
            children: [
              if (!kIsWeb) ...[
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => _pickPhoto(ImageSource.camera),
                    icon: const Icon(Icons.photo_camera_outlined),
                    label: const Text('Foto machen'),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _pickPhoto(ImageSource.gallery),
                  icon: const Icon(Icons.photo_library_outlined),
                  label: const Text(kIsWeb ? 'Foto hinzufügen' : 'Aus Galerie'),
                ),
              ),
            ],
          ),
        if (_photoError != null) Text(_photoError!, style: TextStyle(color: theme.colorScheme.error)),
        const SizedBox(height: 12),
        TextField(
          controller: _text,
          minLines: 3,
          maxLines: 6,
          maxLength: Validation.reviewTextMax,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(hintText: 'Was war gut, was nicht? (optional)'),
        ),
        if (!_checkedIn)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'Checke vor Ort ein, dann trägt deine Bewertung das Häkchen „vor Ort“.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
            ),
          ),
      ],
    );
  }
}
