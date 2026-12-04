import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/preference/home_section_config.dart';
import 'package:moonfin/preference/preference_constants.dart';

List<String> enabledOrder(List<HomeSectionConfig> configs) {
  final enabled = configs.where((c) => c.enabled).toList()
    ..sort((a, b) => a.order.compareTo(b.order));
  return [for (final c in enabled) c.type.serializedName];
}

void main() {
  test('defaults put Continue Playlists right below Continue Watching', () {
    final defaults = HomeSectionConfig.defaults();
    expect(enabledOrder(defaults).take(4), [
      'smalllibrarytiles',
      'resume',
      'continueplaylists',
      'nextup',
    ]);
    final orders = defaults.map((c) => c.order).toList();
    expect(
      defaults.where((c) => c.type == HomeSectionType.continuePlaylists),
      hasLength(1),
    );
    expect(orders.where((o) => o == 2), hasLength(1));
  });

  test('a saved layout without it gains it below Continue Watching, '
      'keeping its own order', () {
    final saved = HomeSectionConfig.toJsonString([
      const HomeSectionConfig(type: HomeSectionType.latestMedia, order: 0),
      const HomeSectionConfig(type: HomeSectionType.nextUp, order: 1),
      const HomeSectionConfig(type: HomeSectionType.resume, order: 2),
      const HomeSectionConfig(
        type: HomeSectionType.genres,
        enabled: false,
        order: 3,
      ),
      const HomeSectionConfig(type: HomeSectionType.favoriteMovies, order: 4),
    ]);
    final merged = HomeSectionConfig.fromJsonString(saved);
    expect(enabledOrder(merged).take(5), [
      'latestmedia',
      'nextup',
      'resume',
      'continueplaylists',
      'favoritemovies',
    ]);
    final genres = merged.singleWhere((c) => c.type == HomeSectionType.genres);
    expect(genres.enabled, isFalse, reason: 'other choices are untouched');
  });

  test('a layout that already has it is left exactly as saved', () {
    final saved = HomeSectionConfig.toJsonString([
      const HomeSectionConfig(type: HomeSectionType.resume, order: 0),
      const HomeSectionConfig(type: HomeSectionType.nextUp, order: 1),
      const HomeSectionConfig(
        type: HomeSectionType.continuePlaylists,
        enabled: false,
        order: 2,
      ),
    ]);
    final merged = HomeSectionConfig.fromJsonString(saved);
    final cp = merged.singleWhere(
      (c) => c.type == HomeSectionType.continuePlaylists,
    );
    expect(cp.enabled, isFalse);
    expect(cp.order, 2);
    expect(
      merged.firstWhere((c) => c.type == HomeSectionType.nextUp).order,
      1,
    );
  });

  test('survives a round trip', () {
    final merged = HomeSectionConfig.fromJsonString(
      HomeSectionConfig.toJsonString(HomeSectionConfig.defaults()),
    );
    expect(enabledOrder(merged), enabledOrder(HomeSectionConfig.defaults()));
  });
}
