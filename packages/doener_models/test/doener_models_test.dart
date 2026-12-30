import 'package:doener_models/doener_models.dart';
import 'package:test/test.dart';

void main() {
  test('post comments round-trip independently of shop reviews', () {
    final comment = PostCommentDto(id: 'c', user: const UserDto(id: 'u', displayName: 'Robin'),
        text: 'Guten Appetit!', createdAt: DateTime.utc(2026, 11, 19));
    final page = PostCommentsPage(comments: [comment], cursor: 'next', hasMore: true);
    final back = PostCommentsPage.fromJson(page.toJson());
    expect(back.comments.single.text, comment.text);
    expect(back.comments.single.createdAt, comment.createdAt);
    expect((back.cursor, back.hasMore), ('next', true));
  });

  test('place closures round-trip while older place JSON remains readable', () {
    const closed = PlaceDto(placeId: 'closed', name: 'Closed', latitude: 48, longitude: 7.85, isClosed: true);
    expect(PlaceDto.fromJson(closed.toJson()).isClosed, isTrue);
    final older = closed.toJson()..remove('isClosed');
    expect(PlaceDto.fromJson(older).isClosed, isFalse);
  });

  test('profile pictures: an own photo stays until an icon is picked, unknown icons stay readable', () {
    const account = AccountDto(id: 'u', displayName: 'Robin', avatar: Avatar.chili, photoId: 'p');
    final back = AccountDto.fromJson(account.toJson());
    expect((back.avatar, back.photoId), (Avatar.chili, 'p'));
    final renamed = account.applying(const UpdateMeRequest(displayName: 'Neu'));
    expect((renamed.avatar, renamed.photoId), (Avatar.chili, 'p'));
    final picked = account.applying(const UpdateMeRequest(avatar: Avatar.ayran));
    expect((picked.avatar, picked.photoId), (Avatar.ayran, null));
    expect(UserDto.fromJson({...account.toJson(), 'avatar': 'baklava'}).avatar, Avatar.doener);
    expect(UserDto.fromJson(const {'id': 'u', 'displayName': 'Alt'}).avatar, Avatar.doener);
  });

  test('tier by reviewed places', () {
    expect(Tier.forReviewedPlaces(0), Tier.doenerneuling);
    expect(Tier.forReviewedPlaces(2), Tier.doenerneuling);
    expect(Tier.forReviewedPlaces(3), Tier.doenerfreund);
    expect(Tier.forReviewedPlaces(99), Tier.doenermeister);
    expect(Tier.forReviewedPlaces(500), Tier.doenerlegende);
    expect(Tier.doenerlegende.next, isNull);
    expect(const UserDto(id: 'u', displayName: 'U', reviewedPlaces: 10).tier, Tier.doenerfan);
  });

  test('vegans skip places where most found nothing vegan, everyone else sees them', () {
    const nothingVegan = PlaceDto(placeId: 'p', name: 'Laden', latitude: 48, longitude: 7.8, veganOptions: false);
    const unknown = PlaceDto(placeId: 'q', name: 'Laden', latitude: 48, longitude: 7.8);
    expect(nothingVegan.suits(Diet.vegan), isFalse);
    expect(nothingVegan.suits(Diet.vegetarian), isTrue);
    expect(nothingVegan.suits(Diet.all), isTrue);
    expect(unknown.suits(Diet.vegan), isTrue);
  });

  test('a settings change replaces what it sets and keeps the rest of the account', () {
    final paused = DateTime.utc(2026, 11, 18, 20);
    const account = AccountDto(id: 'u', displayName: 'Robin', admin: true, expertMode: true, quietStart: 60);
    final changed = account.applying(UpdateMeRequest(diet: Diet.vegan, pushFriends: false, pushPausedUntil: paused, quietEnd: 420));
    expect(changed.toJson(), {
      ...account.toJson(),
      'diet': 'vegan',
      'pushFriends': false,
      'pushPausedUntil': paused.toIso8601String(),
      'quietEnd': 420,
    });
    expect(account.applying(const UpdateMeRequest()).toJson(), account.toJson());
    // Every field a change can set must reach the account.
    const all = UpdateMeRequest(
      displayName: 'Neu', diet: Diet.vegetarian, expertMode: false, pushFriends: false, pushNewPlaces: false,
      pushFriendRequests: false, pushReactions: false, updateMails: true, quietHours: false, quietDays: 3,
      quietStart: 120, quietEnd: 300, avatar: Avatar.chili,
    );
    final everything = account.applying(all).toJson();
    for (final MapEntry(:key, :value) in all.toJson().entries) {
      if (value != null) expect(everything[key], value, reason: key);
    }
  });

  group('Validation', () {
    test('email', () {
      expect(Validation.isValidEmail(' Robin@Example.org '), isTrue);
      expect(Validation.normalizeEmail(' Robin@Example.org '), 'robin@example.org');
      expect(Validation.isValidEmail('no-at-sign'), isFalse);
      expect(Validation.isValidEmail('a@b'), isFalse);
    });

    test('regression: display names can be up to 60 characters long', () {
      expect(Validation.displayNameError('a' * 60), isNull);
      expect(Validation.displayNameError('a' * 61), isNotNull);
    });

    test('display name and ratings', () {
      expect(Validation.displayNameError(' R '), isNotNull);
      expect(Validation.displayNameError('Robin'), isNull);
      expect(Validation.isGeneratedName(' Döner-Fan-4821 '), isTrue);
      expect(Validation.isGeneratedName('Döner-Fan-Robin'), isFalse);
      expect(Validation.displayNameError('Döner-Fan-4821'), isNotNull, reason: 'the placeholder is not a chosen name');
      expect(Validation.isValidRating(null), isTrue);
      expect(Validation.isValidRating(0), isFalse);
      expect(Validation.isValidRating(5), isTrue);
      expect(Validation.isValidRating(4.5), isTrue);
      expect(Validation.isValidRating(4.2), isFalse, reason: 'half steps only');
      expect((13 / 3).halfStep, 4.5);
      expect(Validation.clean('  '), isNull);
    });

    test('photo types', () {
      expect(Validation.photoType([0xff, 0xd8, 0xff, 0xe0]), 'image/jpeg');
      expect(Validation.photoType([0x89, 0x50, 0x4e, 0x47, 0x0d]), 'image/png');
      expect(Validation.photoType([...'RIFF'.codeUnits, 0, 0, 0, 0, ...'WEBP'.codeUnits]), 'image/webp');
      expect(Validation.photoType('GIF89a'.codeUnits), isNull);
      expect(Validation.photoType([0xff]), isNull);
    });
  });

  test('DTO JSON roundtrip', () {
    final item = FeedItem(
      id: '1',
      type: FeedItemType.review,
      user: const UserDto(id: 'u', displayName: 'Robin'),
      place: const PlaceDto(placeId: 'p', name: 'Laden', latitude: 48, longitude: 7.8, avgRating: 4),
      timestamp: DateTime.utc(2026, 9, 1, 12, 0, 0, 123, 456),
      fromFriend: true,
      ratings: const {RatingItem.sauce: 5, RatingItem.falafel: 4},
      photoId: 'photo',
      onSite: true,
    );
    final page = FeedPage.fromJson(FeedPage(items: [item], cursor: 'c', hasMore: true).toJson());
    expect(page.items.single.timestamp, item.timestamp);
    expect(page.items.single.place.avgRating, 4.0);
    expect(page.items.single.type, FeedItemType.review);
    expect(page.items.single.fromFriend, isTrue);
    expect(page.items.single.ratings, item.ratings);
    expect((page.items.single.photoId, page.items.single.onSite), ('photo', true));

    final ranking = RankingDto.fromJson(RankingDto(
      city: 'Freiburg im Breisgau',
      by: const RankBy.item(RatingItem.sauce),
      entries: [
        RankingEntryDto(
          place: item.place,
          average: 4,
          count: 2,
          friends: [FriendRatingDto(user: item.user, rating: 5)],
        ),
      ],
    ).toJson());
    expect(ranking.by, const RankBy.item(RatingItem.sauce));
    expect(ranking.entries.single.average, 4.0);
    expect(ranking.entries.single.friends.single.user.displayName, 'Robin');
  });

  test('weighted rating pulls places with few reviews towards the mean', () {
    const mean = 3.5;
    final single = weightedRating(5, 1, mean);
    final many = weightedRating(4.5, 10, mean);
    expect(single, closeTo((5 + 3 * mean) / 4, 1e-9));
    expect(many, greaterThan(single), reason: 'ten 4.5s beat a single 5');
    expect(weightedRating(mean, 7, mean), closeTo(mean, 1e-9));
  });

  group('menu', () {
    test('diets eat what suits them', () {
      expect(Diet.all.allows(Diet.all), isTrue);
      expect(Diet.vegetarian.allows(RatingItem.halloumi.diet), isTrue);
      expect(Diet.vegetarian.allows(RatingItem.fleisch.diet), isFalse);
      expect(Diet.vegan.allows(RatingItem.ayran.diet), isFalse);
      expect(Diet.vegan.allows(RatingItem.hummus.diet), isTrue);
      expect(FoodItem.forDiet(Diet.vegan).map((f) => f.id), ['falafel', 'veganDoener', 'pommes']);
    });

    test('main scores need the dish they are about', () {
      const ratings = {RatingItem.sauce: 5.0, RatingItem.fleisch: 4.0, RatingItem.brot: 3.0, RatingItem.ayran: 1.0};
      expect(Diet.all.score(ratings), 4, reason: 'ayran is no part of the Döner');
      expect(Diet.vegan.score(ratings), isNull);
      expect(Diet.all.score(const {RatingItem.brot: 5}), isNull, reason: 'bread alone is no Döner rating');
      expect(Diet.vegan.score(const {RatingItem.falafel: 4.0, RatingItem.hummus: 5.0, RatingItem.brot: 3.0}), 4);
      expect(Diet.vegetarian.score(const {RatingItem.halloumi: 5.0, RatingItem.sauce: 3.0}), 4);
      expect(Diet.all.score(const {RatingItem.sauce: 5.0, RatingItem.fleisch: 4.0, RatingItem.salat: 2.0, RatingItem.brot: 3.0}), 3.5,
          reason: 'the salad is part of the Döner');
      expect(Diet.all.score(const {RatingItem.salat: 5}), isNull, reason: 'salad alone is no Döner rating');
    });

    test('headline falls back to what the review is about', () {
      const vegan = {RatingItem.veganDoener: 5.0, RatingItem.brot: 3.0};
      expect(Diet.all.headline(vegan), 4, reason: 'no Döner score, so the vegan one');
      expect(Diet.all.headline(const {RatingItem.pizza: 2.0, RatingItem.ayran: 5.0}), 2, reason: 'drinks only count alone');
      expect(Diet.all.headline(const {RatingItem.ayran: 5.0}), 5);
      expect(Diet.vegan.headline(const {}), isNull);
      expect(Diet.vegan.headline(const {RatingItem.sauce: 5.0, RatingItem.fleisch: 4.0}), isNull, reason: 'nothing vegan in it');
      expect(Diet.vegetarian.headline(const {RatingItem.fleisch: 2, RatingItem.sauce: 4}), 4, reason: 'only the sauce fits');
    });

    test('reviews from before the single items keep their overall score', () {
      final legacy = ReviewDto(
        id: 'r',
        userId: 'u',
        userName: 'Robin',
        placeId: 'p',
        placeName: 'Laden',
        rating: 4,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );
      expect(legacy.headline(Diet.all), 4);
      expect(legacy.headline(Diet.vegan), isNull, reason: 'an overall score was about the Döner');

      final setByHand = ReviewDto(
        id: 'r',
        userId: 'u',
        userName: 'Robin',
        placeId: 'p',
        placeName: 'Laden',
        rating: 5,
        ratings: const {RatingItem.sauce: 3, RatingItem.fleisch: 3},
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );
      expect(setByHand.headline(Diet.all), 5, reason: 'the score that counts for the place and the ranking');
    });

    test('regression: a falafel Döner without a score shows no meat-based Döner score', () {
      final review = ReviewDto(
        id: 'r',
        userId: 'u',
        userName: 'Robin',
        placeId: 'p',
        placeName: 'Laden',
        ratings: const {RatingItem.fleisch: 1, RatingItem.pizza: 5},
        filling: RatingItem.falafel,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );
      expect(review.headline(Diet.all), 3, reason: 'no Döner score with falafel, so the average of the dishes');
    });

    test('regression: a falafel Döner without a score shows no meat-based Döner score in the feed', () {
      final item = FeedItem.fromJson(FeedItem(
        id: 'r',
        type: FeedItemType.review,
        user: const UserDto(id: 'u', displayName: 'Robin'),
        place: const PlaceDto(placeId: 'p', name: 'Laden', latitude: 48, longitude: 7.8),
        timestamp: DateTime.utc(2026),
        fromFriend: true,
        ratings: const {RatingItem.fleisch: 1, RatingItem.pizza: 5},
        filling: RatingItem.falafel,
      ).toJson());
      expect(item.headline(Diet.all), 3, reason: 'no Döner score with falafel, so the average of the dishes');
    });

    test('regression: an unknown filling from a newer server does not break parsing', () {
      final json = ReviewDto(
        id: 'r',
        userId: 'u',
        userName: 'Robin',
        placeId: 'p',
        placeName: 'Laden',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ).toJson()
        ..['filling'] = 'tofu';
      expect(ReviewDto.fromJson(json).filling, RatingItem.fleisch);
    });

    test('rankings per diet', () {
      expect(RankBy.forDiet(Diet.vegan).first, const RankBy.score(Diet.vegan));
      expect(RankBy.forDiet(Diet.vegetarian).map((r) => r.key), isNot(contains('fleisch')));
      expect(RankBy.forDiet(Diet.all).first.key, 'overall', reason: 'the key older apps send');
      for (final diet in Diet.values) {
        for (final by in RankBy.forDiet(diet)) {
          expect(RankBy.parse(by.key), by);
        }
      }
      expect(RankBy.parse('zwiebel'), isNull);
      expect(RankBy.parse('all'), isNull);
    });
  });

  test('cheese uses newIngredients and meat distribution round-trips without a score', () {
    const request = UpsertReviewRequest(ingredients: [Ingredient.feta, Ingredient.kaese], meatDistribution: MeatDistribution.distributed);
    final json = request.toJson();
    expect(json['ingredients'], ['feta']);
    expect(json['newIngredients'], ['kaese']);
    final back = UpsertReviewRequest.fromJson(json);
    expect(back.ingredients, [Ingredient.feta, Ingredient.kaese]);
    expect(back.meatDistribution, MeatDistribution.distributed);
    expect(back.ratings, isEmpty);
    expect(UpsertReviewRequest.fromJson({...json, 'newIngredients': ['future-ingredient', 'kaese']}).ingredients,
        [Ingredient.feta, Ingredient.kaese]);
  });

  test('review JSON keeps sauce, meat and bread where older apps read them', () {
    final review = ReviewDto(
      id: 'r',
      userId: 'u',
      userName: 'Robin',
      placeId: 'p',
      placeName: 'Laden',
      rating: 4.5,
      ratings: const {RatingItem.sauce: 4.5, RatingItem.brot: 3, RatingItem.ayran: 5},
      ayranHomemade: true,
      ingredients: const [Ingredient.roteZwiebel, Ingredient.mais, Ingredient.granatapfel],
      meats: const [Meat.kalb, Meat.haehnchen],
      createdAt: DateTime.utc(2026, 10, 4),
      updatedAt: DateTime.utc(2026, 10, 4),
    );
    final json = review.toJson();
    expect(json['sauceRating'], 5, reason: 'older apps read whole numbers');
    expect(json['items'], {'ayran': 5});
    expect(json['rating'], 5);
    expect(json['ingredients'], ['mais', 'granatapfel'], reason: 'older apps fail on new ingredients');
    expect(json['newIngredients'], ['roteZwiebel']);
    expect(json['meat'], 'kalb', reason: 'older apps know one meat');
    final back = ReviewDto.fromJson(json);
    expect(back.ratings, review.ratings);
    expect(back.rating, 4.5);
    expect(back.ingredients, review.ingredients);
    expect(back.meats, [Meat.kalb, Meat.haehnchen]);

    final legacy = ReviewDto.fromJson({...json}..remove('items')..remove('ratings')..remove('score')..remove('ingredients')..remove('meats'));
    expect(legacy.ratings, {RatingItem.sauce: 5, RatingItem.brot: 3}, reason: 'reviews stored by older builds');
    expect(legacy.rating, 5);
    expect(legacy.ingredients, [Ingredient.roteZwiebel]);
    expect(legacy.meats, [Meat.kalb], reason: 'older apps send one meat');
    expect(UpsertReviewRequest.fromJson(const {}).meats, isNull);
    expect(UpsertReviewRequest.fromJson({'newerRatings': {'zwiebel': 3}}).ratings, isEmpty, reason: 'items of later builds are skipped');
  });

  test('salad and price stay out of what older apps read', () {
    const request = UpsertReviewRequest(ratings: {RatingItem.sauce: 4, RatingItem.salat: 3.5, RatingItem.falafel: 5}, price: 750);
    final json = request.toJson();
    expect(json['items'], {'falafel': 5}, reason: 'older apps fail on item names they do not know');
    expect((json['ratings'] as Map).keys, ['sauce', 'falafel']);
    expect(json['newRatings'], {'salat': 3.5});
    final back = UpsertReviewRequest.fromJson(json);
    expect(back.ratings, request.ratings);
    expect(back.price, 750);

    const summary = PlaceSummaryDto(items: {RatingItem.salat: ItemAverage(4, 2), RatingItem.ayran: ItemAverage(5, 1)}, price: 700);
    final summaryJson = summary.toJson();
    expect((summaryJson['items'] as Map).keys, ['ayran']);
    final summaryBack = PlaceSummaryDto.fromJson(summaryJson);
    expect(summaryBack.items.keys, {RatingItem.salat, RatingItem.ayran});
    expect(summaryBack.price, 700);
  });

  test('size and halal stay out of what apps up to 1.0.9 read', () {
    const request = UpsertReviewRequest(ratings: {RatingItem.sauce: 4, RatingItem.salat: 3.5, RatingItem.groesse: 4.5}, halal: true);
    final json = request.toJson();
    expect((json['ratings'] as Map).keys, ['sauce']);
    expect(json['newRatings'], {'salat': 3.5}, reason: 'apps up to 1.0.9 fail on unknown names here too');
    expect(json['newerRatings'], {'groesse': 4.5});
    expect(json['items'], isEmpty);
    final back = UpsertReviewRequest.fromJson(json);
    expect(back.ratings, request.ratings);
    expect(back.halal, isTrue);

    const summary = PlaceSummaryDto(items: {RatingItem.groesse: ItemAverage(4, 2), RatingItem.salat: ItemAverage(3, 1)}, halal: false);
    final summaryJson = summary.toJson();
    expect((summaryJson['items'] as Map).keys, isEmpty);
    expect((summaryJson['newItems'] as Map).keys, ['salat']);
    expect((summaryJson['newerItems'] as Map).keys, ['groesse']);
    final summaryBack = PlaceSummaryDto.fromJson(summaryJson);
    expect(summaryBack.items.keys.toSet(), {RatingItem.groesse, RatingItem.salat});
    expect(summaryBack.halal, isFalse);
  });

  test('the size alone is no score', () {
    expect(Diet.all.headline({RatingItem.groesse: 5}), isNull);
    expect(Diet.all.headline({RatingItem.groesse: 5, RatingItem.sauce: 3}), 3);
    expect(Diet.vegan.headline({RatingItem.groesse: 5, RatingItem.brot: 4}), 4);
  });

  test('rankings per euro have keys of their own', () {
    expect([for (final d in Diet.values) RankBy.value(d).key], ['value', 'vegetarianValue', 'veganValue']);
    for (final key in RankBy.keys) {
      expect(RankBy.parse(key)!.key, key);
    }
    expect(RankBy.parse('value'), isNot(RankBy.overall));
    expect(RankBy.parse('value')!.label, 'Preis-Leistung');
    for (final diet in Diet.values) {
      expect(RankBy.forDiet(diet).take(2), [diet == Diet.all ? RankBy.overall : RankBy.score(diet), RankBy.value(diet)]);
    }
    const ranking = RankingDto(by: RankBy.value(Diet.vegan), entries: [], cityPrice: 750, cityPriceReports: 6);
    final back = RankingDto.fromJson(ranking.toJson());
    expect((back.by, back.cityPrice, back.cityPriceReports), (const RankBy.value(Diet.vegan), 750, 6));
    expect(RankingDto.fromJson(const {'by': 'overall', 'entries': []}).cityPriceReports, 0, reason: 'older servers');
  });

  test('account settings default for profiles cached by older builds', () {
    final account = AccountDto.fromJson(const {'id': 'u', 'displayName': 'Robin'});
    expect(account.diet, Diet.all);
    expect(account.expertMode, isFalse);
    expect(account.admin, isFalse);
    expect([account.quietHours, account.quietDays, account.quietStart, account.quietEnd], [true, 127, 1320, 480]);
    expect(account.pushPaused, isFalse);
    expect(const UpdateMeRequest(diet: Diet.vegan).toJson(), {'diet': 'vegan'});
  });

  test('the bell counts what came after it was last opened', () {
    final seen = DateTime.utc(2026, 10, 26, 8);
    InboxItemDto item(int hour) => InboxItemDto(type: 'news', id: '$hour', timestamp: DateTime.utc(2026, 10, 26, hour), title: 'x');
    final inbox = InboxDto.fromJson(InboxDto(items: [item(9), item(7)], seenAt: seen).toJson());
    expect(inbox.unread, 1);
    expect(InboxDto(items: [item(9), item(7)]).unread, 2, reason: 'never opened');
  });

  test('login requests from shipped clients carry no invite code', () {
    expect(LoginRequest.fromJson(const {'email': 'a@b.de'}).inviteCode, isNull);
    expect(const LoginRequest(email: 'a@b.de').toJson(), {'email': 'a@b.de'});
    expect(const LoginRequest(email: 'a@b.de', inviteCode: 'x').toJson(), {'email': 'a@b.de', 'inviteCode': 'x'});
  });

  test('best-of lists round-trip and stay optional for older payloads', () {
    const award = AwardDto(year: 2026, city: 'Freiburg', category: BestOfCategory.vegan, rank: 1, average: 4.8, count: 16, path: '/bestenliste/freiburg/2026');
    final summary = PlaceSummaryDto.fromJson(const PlaceSummaryDto(awards: [award]).toJson());
    expect(summary.awards.single.category, BestOfCategory.vegan);
    expect(summary.awards.single.path, '/bestenliste/freiburg/2026');
    expect(PlaceSummaryDto.fromJson(const PlaceSummaryDto().toJson()..remove('awards')).awards, isEmpty);

    const bestOf = BestOfDto(year: 2026, city: 'Freiburg', category: BestOfCategory.overall, path: '/bestenliste/freiburg/2026', entries: [
      BestOfEntryDto(rank: 1, placeId: 'p1', name: 'Bosporus Grill'),
    ]);
    final ranking = RankingDto.fromJson(const RankingDto(by: RankBy.overall, entries: [], bestOf: bestOf).toJson());
    expect(ranking.bestOf!.entries.single.name, 'Bosporus Grill');
    expect(RankingDto.fromJson(const RankingDto(by: RankBy.overall, entries: []).toJson()).bestOf, isNull);
  });
}
