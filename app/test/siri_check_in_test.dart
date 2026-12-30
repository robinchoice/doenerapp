import 'dart:convert';

import 'package:doener_app/src/core/app_data.dart';
import 'package:doener_app/src/core/location.dart';
import 'package:doener_app/src/core/session.dart';
import 'package:doener_app/src/features/place/siri_check_in.dart';
import 'package:doener_models/doener_models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sembast/sembast_memory.dart';

const _here = LatLng(48, 7.85);
const _near = PlaceDto(placeId: 'near', name: 'Kebap Haus', latitude: 48.0002, longitude: 7.85, address: 'Hauptstr. 1');
const _next = PlaceDto(placeId: 'next', name: 'Yufka Eck', latitude: 48.0008, longitude: 7.85);
const _far = PlaceDto(placeId: 'far', name: 'Weit Weg', latitude: 48.002, longitude: 7.85);

class _Location extends LocationService {
  LatLng? here = _here;
  @override
  Future<LatLng?> current() async => here;
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late List<PlaceDto> shops;
  late bool online;
  late bool ready;
  late AppData data;
  late Session session;
  late _Location location;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    shops = [_far, _next, _near];
    online = true;
    ready = false;
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/auth/verify')) {
        return http.Response(
          jsonEncode(const AuthResponse(token: 't', user: AccountDto(id: 'u1', displayName: 'Robin'), isNewUser: false).toJson()), 200);
      }
      if (!online || path.endsWith('/visits')) throw http.ClientException('offline');
      return http.Response(jsonEncode(path.endsWith('/places') ? [for (final p in shops) p.toJson()] : []), 200);
    });
    final db = await newDatabaseFactoryMemory().openDatabase('siri.db');
    session = Session(db, httpClient: client);
    data = AppData(db, session);
    await session.verify(const VerifyRequest(email: 'r@example.org', code: '123456'));
    location = _Location();
    messenger.setMockMethodCallHandler(SiriCheckIn.channel, (call) async {
      ready = call.method == 'ready';
      return null;
    });
    await SiriCheckIn(data, location).init();
  });

  /// Calls the app as CheckInIntent.swift does.
  Future<Object?> siri(String method, [Object? arguments]) async {
    const codec = StandardMethodCodec();
    ByteData? reply;
    await messenger.handlePlatformMessage(
        SiriCheckIn.channel.name, codec.encodeMethodCall(MethodCall(method, arguments)), (r) => reply = r);
    return codec.decodeEnvelope(reply!);
  }

  Matcher fails(String code) => throwsA(isA<PlatformException>().having((e) => e.code, 'code', code));

  test('tells Siri when it can ask', () => expect(ready, isTrue));

  test('offers only shops on site, nearest first', () async {
    expect(await siri('nearby'), [
      {'id': 'near', 'name': 'Kebap Haus', 'address': 'Hauptstr. 1'},
      {'id': 'next', 'name': 'Yufka Eck', 'address': ''},
    ]);
  });

  test('checks in at the chosen shop, offline through the queue', () async {
    await siri('nearby');
    await siri('checkIn', 'next');
    await data.sync();
    expect(data.visits.single.dto.placeId, 'next');
    expect(data.visits.single.dto.foodType, isNull);
    expect(data.pendingCount, 1);
  });

  test('says why it does not work', () async {
    shops = [_far];
    await expectLater(siri('nearby'), fails('noShop'));
    location.here = null;
    await expectLater(siri('nearby'), fails('noLocation'));
    await session.logout();
    await expectLater(siri('nearby'), fails('signedOut'));
  });

  test('offline it knows only shops loaded earlier', () async {
    online = false;
    await expectLater(siri('nearby'), fails('offline'));
    online = true;
    await siri('nearby');
    online = false;
    expect(await siri('nearby'), hasLength(2));
  });
}
