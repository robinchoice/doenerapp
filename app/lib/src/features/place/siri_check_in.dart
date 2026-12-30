import 'package:doener_models/doener_models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/api.dart';
import '../../core/app_data.dart';
import '../../core/location.dart';
import 'check_in_sheet.dart';

/// The app's side of "Hey Siri, checke beim Döner ein": `ios/Runner/CheckInIntent.swift`
/// asks for the shops around and checks in at the one Siri settled on. Error
/// codes are the cases of `CheckInError` there, which holds what Siri says.
class SiriCheckIn {
  static const channel = MethodChannel('com.robinchoice.doener/check_in');

  static bool get supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  final AppData _data;
  final LocationService _location;

  SiriCheckIn(this._data, this._location);

  /// Siri may have started the app and waits for `ready`.
  Future<void> init() async {
    channel.setMethodCallHandler((call) async => switch (call.method) {
          'nearby' => [
              for (final p in await _nearby()) {'id': p.placeId, 'name': p.name, 'address': p.address ?? ''},
            ],
          'checkIn' => await _checkIn(call.arguments as String),
          _ => throw MissingPluginException(),
        });
    await channel.invokeMethod<void>('ready');
  }

  Future<List<PlaceDto>> _nearby() async {
    if (!_data.session.isLoggedIn) throw PlatformException(code: 'signedOut');
    final position = await _location.current();
    if (position == null) throw PlatformException(code: 'noLocation');
    var offline = false;
    try {
      // Siri doesn't wait long: after that, shops cached earlier have to do.
      await _data.loadAround(position.latitude, position.longitude).timeout(const Duration(seconds: 8), onTimeout: () => offline = true);
    } on OfflineException {
      offline = true;
    } on ApiException {
      offline = true;
    }
    final nearby = _data.placesWithin(position.latitude, position.longitude, checkInRadius);
    if (nearby.isEmpty) throw PlatformException(code: offline ? 'offline' : 'noShop');
    return nearby;
  }

  /// Without a food: the user named none.
  Future<void> _checkIn(String placeId) async {
    if (!_data.session.isLoggedIn) throw PlatformException(code: 'signedOut');
    await _data.checkIn(_data.places[placeId]!);
  }
}
