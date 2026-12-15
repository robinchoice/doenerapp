import 'dart:async';

import 'package:doener_models/doener_models.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';

import '../../core/api.dart';
import '../../core/app_data.dart';
import '../../core/location.dart';
import '../../core/maps.dart';
import '../../ui/widgets.dart';

/// Searches the shops on the device and every shop the server knows, nearest
/// first. Pops the chosen place.
class PlaceSearchSheet extends StatefulWidget {
  /// Offered under the results, for a shop the app doesn't know yet; gets the query.
  final ValueChanged<String>? onReport;
  const PlaceSearchSheet({super.key, this.onReport});

  @override
  State<PlaceSearchSheet> createState() => _PlaceSearchSheetState();
}

class _PlaceSearchSheetState extends State<PlaceSearchSheet> {
  final _search = TextEditingController();
  Timer? _debounce;
  bool _searching = false;
  bool _failed = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _changed() {
    _debounce?.cancel();
    final query = _search.text.trim();
    setState(() {
      _searching = query.length >= 2;
      _failed = false;
    });
    if (!_searching) return;
    _debounce = Timer(const Duration(milliseconds: 300), () async {
      var failed = false;
      final position = context.read<LocationService>().position;
      try {
        // The results land in the app's places, the list below shows them.
        await context.read<AppData>().searchPlaces(query, lat: position?.latitude, lon: position?.longitude);
      } on OfflineException {
        failed = true;
      } on ApiException {
        failed = true;
      } finally {
        if (mounted && _search.text.trim() == query) {
          setState(() {
            _searching = false;
            _failed = failed;
          });
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final query = _search.text.trim().toLowerCase();
    final terms = query.split(RegExp(r'\s+'));
    final en = Localizations.localeOf(context).languageCode == 'en';
    final position = context.watch<LocationService>().position;
    double distance(PlaceDto p) =>
        Geolocator.distanceBetween(position!.latitude, position.longitude, p.latitude, p.longitude);
    final places = query.isEmpty
        ? <PlaceDto>[]
        : (context.watch<AppData>().activePlaces.where((p) {
            final text = '${p.name} ${p.city ?? ''}'.toLowerCase();
            return terms.every(text.contains);
          }).toList()
          ..sort(position == null ? (a, b) => a.name.compareTo(b.name) : (a, b) => distance(a).compareTo(distance(b))));

    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      children: [
        TextField(
          controller: _search,
          autofocus: true,
          onChanged: (_) => _changed(),
          decoration: InputDecoration(hintText: en ? 'Shop name or city' : 'Ladenname oder Ort', prefixIcon: const Icon(Icons.search)),
        ),
        const SizedBox(height: 12),
        if (query.length == 1 && places.isEmpty)
          const Text('Gib mindestens zwei Zeichen ein.')
        else if (_failed)
          Semantics(
            liveRegion: true,
            child: const Text('Online-Suche fehlgeschlagen. Du siehst nur gespeicherte Läden. Versuch es später erneut.'),
          )
        else if (query.isNotEmpty && places.isEmpty)
          _searching
              ? const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()))
              : EmptyState(
                  icon: Icons.search_off,
                  title: en ? 'No results' : 'Nichts gefunden',
                  message: en
                      ? 'Try another shop name or city, or zoom in on the map.'
                      : 'Prüfe den Ladennamen und den Ort. Du kannst auch auf der Karte näher heranzoomen.',
                ),
        for (final p in places.take(30))
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: GlassCard(
              onTap: () => Navigator.of(context).pop(p),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(p.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                        if (p.city != null) Text(p.city!, style: Theme.of(context).textTheme.bodySmall),
                      ],
                    ),
                  ),
                  if (p.avgRating != null) ScoreBlock(average: p.avgRating!, count: p.reviewCount, size: 26),
                ],
              ),
            ),
          ),
        if (query.length >= 2 && widget.onReport != null && !_searching && !_failed)
          Center(
            child: TextButton.icon(
              icon: const Icon(Icons.add_location_alt_outlined),
              label: const Text('Laden fehlt? Melden'),
              onPressed: () {
                Navigator.of(context).pop();
                widget.onReport!(_search.text.trim());
              },
            ),
          ),
        if (places.isNotEmpty) const GoogleAttribution(),
      ],
    );
  }
}
