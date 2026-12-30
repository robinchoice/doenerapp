import 'package:doener_models/doener_models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api.dart';
import '../../core/app_data.dart';
import '../../core/location.dart';
import '../../core/maps.dart';
import '../../core/reminders.dart';
import '../../core/session.dart';
import '../../ui/avatar.dart';
import '../../ui/widgets.dart';
import '../inbox/inbox.dart';
import '../news/news.dart';
import '../place/place_detail.dart';
import '../place/review_sheet.dart';
import '../ranking/city_picker.dart';
import '../social/friends.dart';
import '../social/comments.dart';
import '../social/discover.dart';
import '../social/invite.dart';
import '../social/moderation.dart';
import '../social/reactions.dart';
import '../profile/profile_view.dart';

/// Moving further than this loads the area around the new position.
const _reloadDistance = 1000.0;

/// Best places and trends around, then what friends and people nearby ate.
/// Until they've done it, new users get two tasks to get going.
class StartScreen extends StatefulWidget {
  final VoidCallback onCheckIn;
  final VoidCallback onOpenMap;
  final VoidCallback onOpenRanking;
  const StartScreen({super.key, required this.onCheckIn, required this.onOpenMap, required this.onOpenRanking});

  @override
  State<StartScreen> createState() => _StartScreenState();
}

class _StartScreenState extends State<StartScreen> {
  List<PlaceDto> _top = [];
  List<PlaceDto> _trending = [];
  NewPlacesDto _news = const NewPlacesDto();
  List<LiveStatusDto> _live = [];
  bool _areaLoaded = false;
  final _items = <FeedItem>[];
  String? _cursor;
  bool _hasMore = true;
  bool _loading = false;
  String? _error;
  bool _friendsOnly = false;

  /// Bumped on every reload, so a page still on its way for the old filter is dropped.
  int _feedGeneration = 0;

  /// Where the shown data was loaded for — the user's position, a city they
  /// look around in, or Freiburg.
  LatLng? _center;
  String? _loadedFor;

  /// A pull to refresh loads the news card anew as well.
  Key _newsKey = UniqueKey();

  /// Where a newer APK waits, for Android outside Play.
  String? _apkUrl;

  Future<void> _refresh() async {
    setState(() => _newsKey = UniqueKey());
    _center = context.read<LocationService>().center;
    await Future.wait([_loadArea(), _loadLive(), _reloadFeed(), _loadApk()]);
  }

  Future<void> _loadApk() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final api = context.read<Session>().api;
    try {
      final info = await PackageInfo.fromPlatform();
      // Installs from Play get their updates there.
      if (info.installerStore == 'com.android.vending') return;
      final json = await api.get('/android') as Map<String, dynamic>;
      final build = json['build'] as int?;
      final installed = int.tryParse(info.buildNumber);
      if (mounted && build != null && installed != null && build > installed) setState(() => _apkUrl = json['url'] as String);
    } catch (_) {
      // Checked again on the next refresh.
    }
  }

  Future<void> _loadArea() async {
    final data = context.read<AppData>();
    final center = _center!;
    final diet = context.read<Session>().diet;
    final (top, trending, news) = await (
      data.topNearby(center.latitude, center.longitude, diet).catchError((_) => _top),
      data.trending(center.latitude, center.longitude).catchError((_) => _trending),
      data.newPlaces(center.latitude, center.longitude).catchError((_) => _news),
    ).wait;
    if (!mounted) return;
    setState(() {
      _top = top;
      _trending = trending;
      _news = news;
      _areaLoaded = true;
    });
  }

  Future<void> _loadLive() async {
    try {
      final json = await context.read<Session>().api.get('/feed/live') as List;
      if (mounted) setState(() => _live = [for (final l in json) LiveStatusDto.fromJson(l as Map<String, dynamic>)]);
    } catch (_) {
      // Live status is a nice-to-have.
    }
  }

  Future<void> _reloadFeed() {
    _feedGeneration++;
    _items.clear();
    _cursor = null;
    _hasMore = true;
    _loading = false;
    return _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || !_hasMore) return;
    final generation = _feedGeneration;
    final center = _center!;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // Without a position the server sends friends only.
      final json = await context.read<Session>().api.get('/feed', query: {
        'limit': '20',
        'cursor': ?_cursor,
        if (!_friendsOnly) ...{'lat': '${center.latitude}', 'lon': '${center.longitude}'},
      });
      if (generation != _feedGeneration) return;
      final page = FeedPage.fromJson(json as Map<String, dynamic>);
      _items.addAll(page.items);
      _cursor = page.cursor;
      _hasMore = page.hasMore;
    } on ApiException catch (e) {
      if (generation == _feedGeneration) _error = e.message;
    } on OfflineException catch (e) {
      if (generation == _feedGeneration) _error = e.toString();
    } finally {
      if (mounted && generation == _feedGeneration) setState(() => _loading = false);
    }
  }

  Future<void> _review(String placeId) async {
    try {
      final place = await context.read<AppData>().place(placeId);
      if (mounted) await showAppSheet(context, (_) => ReviewSheet(place: place));
    } on OfflineException catch (e) {
      if (mounted) showMessage(context, e.toString());
    } on ApiException catch (e) {
      if (mounted) showMessage(context, e.message);
    }
  }

  _Task _toReviewTask(AppData data, LocalVisit visit, Diet diet) {
    final (title, message) = reminderText(visit.dto.placeName, data.reviews[visit.dto.placeId]?.dto.headline(diet));
    return _Task(
      icon: Icons.rate_review_outlined,
      title: title,
      message: message,
      onTap: () => _review(visit.dto.placeId),
      onClose: () => data.dismissToReview(visit),
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<Session>();
    final user = session.user!;
    final diet = session.diet;
    final location = context.watch<LocationService>();
    final visiting = location.visiting;
    final data = context.watch<AppData>();
    final friends = context.watch<Friends>();

    final center = _center;
    final moved = center == null ||
        Geolocator.distanceBetween(center.latitude, center.longitude, location.center.latitude, location.center.longitude) >
            _reloadDistance;
    // Top places depend on the diet, so a new one loads them again.
    if (_loadedFor != '${user.id}/${diet.name}/${visiting?.name}' || moved) {
      _loadedFor = '${user.id}/${diet.name}/${visiting?.name}';
      _center = location.center;
      WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
    }

    // Check-ins without a review since, from every device of the account.
    final tasks = [
      if (_apkUrl case final url?)
        _Task(
          icon: Icons.system_update,
          title: 'Neue Version der App',
          message: 'Laden und installieren, deine Daten bleiben.',
          onTap: () => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
        ),
      if (visiting != null)
        _Task(
          icon: Icons.travel_explore,
          title: 'Du schaust dich in ${visiting.name} um 👀',
          message: 'Tipp für eine andere Stadt, ✕ bringt dich zurück in deine Gegend.',
          onTap: () => showCityPicker(context),
          onClose: () => location.visit(null),
        ),
      for (final visit in data.toReview(DateTime.now()).take(3)) _toReviewTask(data, visit, diet),
      if (data.reviews.isEmpty)
        _Task(
          icon: Icons.restaurant,
          title: 'Bewerte deinen Stammladen',
          message: switch (diet) {
            Diet.all => 'Such ihn auf der Karte und gib Soße, Füllung, Salat und Brot eine Note.',
            Diet.vegetarian => 'Such ihn auf der Karte und bewerte Falafel, Halloumi, Soße und Brot.',
            Diet.vegan => 'Such ihn auf der Karte und bewerte, was es dort Veganes gibt.',
          },
          onTap: widget.onOpenMap,
        ),
      if (friends.accepted.isEmpty)
        canSearchContacts
            ? _Task(
                icon: Icons.contacts_outlined,
                title: 'Finde deine Kontakte',
                message: 'Wer aus deinem Adressbuch ist schon dabei? Dann siehst du, wo sie gerade Döner essen.',
                onTap: () => openContactSearch(context),
              )
            : _Task(
                icon: Icons.qr_code_2,
                title: 'Hol deine Kontakte per QR-Code',
                message: 'Dann siehst du, wo sie gerade Döner essen.',
                onTap: () => showAppSheet(context, (_) => const InviteSheet()),
              ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Row(children: [BrandTile(size: 30), SizedBox(width: 10), Flexible(child: Text('Lieblingsdöner', overflow: TextOverflow.ellipsis))]),
        actions: const [InboxButton(), SizedBox(width: 8)],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: RefreshIndicator(
              onRefresh: _refresh,
              child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  if (n.metrics.extentAfter < 400) _loadMore();
                  return false;
                },
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Container(
                      margin: const EdgeInsets.only(bottom: 16), padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(gradient: actionGradient, borderRadius: BorderRadius.circular(14)),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(Localizations.localeOf(context).languageCode == 'en' ? 'Where are you eating today?' : 'Wo isst du heute?',
                          style: Theme.of(context).textTheme.titleLarge?.copyWith(color: ink)),
                        const SizedBox(height: 6),
                        Text(Localizations.localeOf(context).languageCode == 'en' ? 'Check in. Let your friends know.' : 'Einchecken. Deine Kontakte wissen Bescheid.',
                          style: TextStyle(color: ink)),
                        const SizedBox(height: 12),
                        TextButton(onPressed: widget.onCheckIn,
                          style: TextButton.styleFrom(backgroundColor: ink, foregroundColor: Colors.white, minimumSize: const Size(64, 46)),
                          child: Text(Localizations.localeOf(context).languageCode == 'en' ? 'Check in now' : 'Jetzt einchecken')),
                      ]),
                    ),
                    if (_live.isNotEmpty) ...[
                      SizedBox(
                        height: 96,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: _live.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 10),
                          itemBuilder: (context, i) => SizedBox(width: 170, child: _LiveChip(status: _live[i])),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                    NewsCard(key: _newsKey),
                    for (final task in tasks) Padding(padding: const EdgeInsets.only(bottom: 10), child: task),
                    if (_news.opened.isNotEmpty || _news.upcoming.isNotEmpty) ...[
                      _NewPlacesCard(news: _news),
                      const SizedBox(height: 10),
                    ],
                    if (tasks.isNotEmpty) const SizedBox(height: 10),
                    SectionTitle(
                      title: switch (diet) { Diet.all => 'Top 3 hier', Diet.vegetarian => 'Top 3 ohne Fleisch', Diet.vegan => 'Top 3 vegan' },
                      trailing: CityButton(label: visiting?.name ?? (location.position == null ? 'Freiburg' : 'Andere Stadt')),
                    ),
                    if (!_areaLoaded)
                      const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
                    else if (_top.isEmpty)
                      GlassCard(
                        onTap: widget.onOpenMap,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Hier kennt die App noch keine Döner-Läden. Schau auf der Karte, was es in der Nähe gibt.'),
                            TextButton.icon(
                              icon: const Icon(Icons.travel_explore),
                              label: const Text('Oder schau, wo man anderswo am besten isst'),
                              onPressed: () => showCityPicker(context),
                            ),
                          ],
                        ),
                      )
                    else ...[
                      const Divider(),
                      for (final (i, place) in _top.indexed) _TopTile(rank: i + 1, place: place, diet: diet),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: widget.onOpenRanking,
                          icon: const Icon(Icons.arrow_forward),
                          iconAlignment: IconAlignment.end,
                          label: const Text('Ganze Rangliste'),
                        ),
                      ),
                    ],
                    if (_trending.where((p) => p.suits(diet)).toList() case final trending
                        when trending.isNotEmpty) ...[
                      const SizedBox(height: 24),
                      const SectionTitle(title: 'Gerade im Trend'),
                      SizedBox(
                        height: 118,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: trending.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 12),
                          itemBuilder: (context, i) => SizedBox(width: 170, child: _PlaceCard(place: trending[i], diet: diet)),
                        ),
                      ),
                    ],
                    const SizedBox(height: 24),
                    SectionTitle(
                      title: _friendsOnly ? 'Deine Kontakte' : visiting == null ? 'In deiner Gegend' : 'In ${visiting.name}',
                      trailing: FilterChip(
                        label: const Text('Nur Kontakte'),
                        selected: _friendsOnly,
                        onSelected: (value) {
                          setState(() => _friendsOnly = value);
                          _reloadFeed();
                        },
                      ),
                    ),
                    for (final item in _items)
                      ActivityCard(
                          type: item.type,
                          framed: true,
                          placeName: item.place.name,
                          title: item.user.displayName,
                          user: item.user,
                          tier: item.user.tier,
                          onTitleTap: () => showUserProfile(context, item.user),
                          subtitle: Localizations.localeOf(context).languageCode == 'en'
                            ? (item.type == FeedItemType.visit ? 'Checked in at' : 'Reviewed')
                            : (item.type == FeedItemType.visit ? 'Eingecheckt bei' : 'Bewertet'),
                          timestamp: item.timestamp,
                          score: item.headline(diet),
                          ratings: item.ratings,
                          diet: diet,
                          text: item.text,
                          foodType: item.foodType,
                          photoId: item.photoId,
                          onSite: item.onSite,
                          regular: item.regular,
                          highlight: item.fromFriend,
                          footer: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            const Divider(),
                            if (item.fromFriend) ReactionBar(
                              key: ValueKey(item.id),
                              path: '/${item.type == FeedItemType.visit ? 'visits' : 'reviews'}/${item.id}',
                              reactions: item.reactions, mine: item.myReaction, reactors: item.reactors,
                            ),
                            CommentsButton(type: item.type, postId: item.id, author: item.user.displayName,
                              placeName: item.place.name, text: item.text, allowed: item.fromFriend,
                              count: item.fromFriend ? item.commentCount : null),
                          ]),
                        onTap: () => showPlaceDetail(context, item.place),
                        menu: ContentMenu(
                          user: item.user,
                          reviewId: item.type == FeedItemType.review ? item.id : null,
                          onBlocked: () => setState(() => _items.removeWhere((i) => i.user.id == item.user.id)),
                          onRemoved: () => setState(() => _items.remove(item)),
                        ),
                      ),
                    if (_loading)
                      const Center(child: Padding(padding: EdgeInsets.all(16), child: CircularProgressIndicator()))
                    else if (_error != null && _items.isEmpty)
                      EmptyState(
                        icon: Icons.cloud_off,
                        title: 'Nicht geladen',
                        message: _error!,
                        action: OutlinedButton(onPressed: _reloadFeed, child: const Text('Erneut versuchen')),
                      )
                    else if (_items.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Column(
                          children: [
                            Text(
                              _friendsOnly
                                  ? 'Deine Kontakte haben noch nichts eingecheckt oder bewertet.'
                                  : 'In deiner Gegend hat noch niemand bewertet. Fang du an!',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Theme.of(context).colorScheme.outline),
                            ),
                            if (_friendsOnly) ...[
                              const SizedBox(height: 12),
                              FilledButton.icon(
                                icon: const Icon(Icons.group_add),
                                label: const Text('Kontakte einladen'),
                                onPressed: () => showAppSheet(context, (_) => const InviteSheet()),
                              ),
                            ],
                          ],
                        ),
                      ),
                    const GoogleAttribution(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Task extends StatelessWidget {
  final IconData icon;
  final String title;
  final String message;
  final VoidCallback onTap;
  final VoidCallback? onClose;
  const _Task({required this.icon, required this.title, required this.message, required this.onTap, this.onClose});

  @override
  Widget build(BuildContext context) => GlassCard(
        onTap: onTap,
        color: Theme.of(context).colorScheme.secondaryContainer,
        child: Row(
          children: [
            Icon(icon, color: context.accent, size: 28),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
                  Text(message, style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
            if (onClose != null)
              IconButton(icon: const Icon(Icons.close), tooltip: 'Ausblenden', onPressed: onClose)
            else
              const Icon(Icons.chevron_right),
          ],
        ),
      );
}

class _TopTile extends StatelessWidget {
  final int rank;
  final PlaceDto place;
  final Diet diet;
  const _TopTile({required this.rank, required this.place, required this.diet});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final score = place.score(diet);
    return HairlineRow(
      onTap: () => showPlaceDetail(context, place),
      child: Row(
        children: [
          RankBadge(rank: rank),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(place.name, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15.5), maxLines: 1, overflow: TextOverflow.ellipsis),
                if (place.address != null) Text(place.address!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline), maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          if (score.average == null)
            Text('noch unbewertet', style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.outline))
          else
            ScoreBlock(average: score.average!, count: score.count),
        ],
      ),
    );
  }
}

class _PlaceCard extends StatelessWidget {
  final PlaceDto place;
  final Diet diet;
  const _PlaceCard({required this.place, required this.diet});

  @override
  Widget build(BuildContext context) {
    final score = place.score(diet);
    return GlassCard(
        padding: const EdgeInsets.all(12),
        onTap: () => showPlaceDetail(context, place),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(place.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
            if (place.city != null) Text(place.city!, style: Theme.of(context).textTheme.bodySmall),
            const Spacer(),
            if (score.average != null)
              Row(children: [
                DoenerRating(value: score.average!, size: 12),
                const SizedBox(width: 4),
                Text(formatRating(score.average!), style: numberStyle.copyWith(color: context.accent, fontSize: 15)),
                Text(' (${score.count})', style: Theme.of(context).textTheme.labelSmall),
              ]),
          ],
        ),
      );
  }
}

/// Places that opened lately around, and openings Google announced.
class _NewPlacesCard extends StatelessWidget {
  final NewPlacesDto news;
  const _NewPlacesCard({required this.news});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final city = (news.opened.isEmpty ? news.upcoming : news.opened).first.city;
    return GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('🎉 Neu in ${city ?? 'der Gegend'}', style: const TextStyle(fontWeight: FontWeight.w600)),
          for (final place in news.opened)
            InkWell(
              onTap: () => showPlaceDetail(context, place),
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${place.name} hat am ${formatDay(place.openedOn!)} aufgemacht'),
                          if (place.address != null) Text(place.address!, style: theme.textTheme.bodySmall),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right),
                  ],
                ),
              ),
            ),
          for (final place in news.upcoming)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '🗓️ Bald: ${place.name}${place.address == null ? '' : ', ${place.address}'}'
                '${place.opensOn == null ? '' : '. Laut Google ${formatOpening(place.opensOn!)}'}',
                style: theme.textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }
}

class _LiveChip extends StatelessWidget {
  final LiveStatusDto status;
  const _LiveChip({required this.status});

  @override
  Widget build(BuildContext context) => GlassCard(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              AvatarView(status.user, radius: 10),
              const SizedBox(width: 6),
              Expanded(
                child: Text(status.user.displayName, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: FontWeight.w600, color: context.accent)),
              ),
            ]),
            Text('isst gerade bei ${status.placeName}', maxLines: 2, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
            if (FoodItem.byId(status.foodType) case final food?) Text('${food.emoji} ${food.label}', style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      );
}
