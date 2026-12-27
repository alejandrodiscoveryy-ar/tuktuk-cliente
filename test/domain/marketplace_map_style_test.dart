import 'package:flutter_test/flutter_test.dart';
import 'package:tuktuk_cliente/main.dart';

void main() {
  const style = 'alejandrodiscoveryy/cmuxhqa9v00ez01rwegq7703v';
  test('customer uses custom Mapbox style from Admin instead of dark-v11', () {
    final accepted = MarketplaceMapService.applyPublicVisualCapability({
      'capability': 'map_visual',
      'enabled': true,
      'provider_code': 'mapbox',
      'public_token': 'pk.test',
      'config': {
        'style': 'mapbox://styles/$style',
        'tile_size': 256,
      },
    });
    expect(accepted, isTrue);
    expect(MarketplaceMapService.tileUrlTemplate,
        contains('/styles/v1/$style/tiles/256/{z}/{x}/{y}'));
  });

  test('malformed or nonpublic style is rejected', () {
    expect(marketplaceMapboxStylePath('mapbox/dark-v11'), 'mapbox/dark-v11');
    expect(marketplaceMapboxStylePath('mapbox://styles/owner/style'),
        'owner/style');
    expect(marketplaceMapboxStylePath('https://example.test/style'), isNull);
    expect(marketplaceMapboxStylePath('../../secret'), isNull);
    expect(
        MarketplaceMapService.applyPublicVisualCapability({
          'capability': 'map_visual',
          'enabled': false,
          'provider_code': 'mapbox',
          'public_token': 'pk.test',
        }),
        isFalse);
  });
  test('public cosmetic cache expires and rejects future or disabled entries', () {
    final now = DateTime.utc(2026, 12, 27, 12);
    Map<String, Object?> cache(Duration age, {bool enabled = true}) => {
      'saved_at': now.subtract(age).toIso8601String(),
      'capability': {
        'capability': 'map_visual', 'enabled': enabled,
        'provider_code': 'mapbox', 'public_token': 'pk.test',
        'config': {'style': 'mapbox/dark-v11', 'tile_size': 256},
      },
    };
    expect(MarketplaceMapService.freshPublicVisualCache(
        cache(const Duration(minutes: 9, seconds: 59)), now), isNotNull);
    expect(MarketplaceMapService.freshPublicVisualCache(
        cache(const Duration(minutes: 10)), now), isNull);
    expect(MarketplaceMapService.freshPublicVisualCache(
        cache(const Duration(seconds: -1)), now), isNull);
    expect(MarketplaceMapService.freshPublicVisualCache(
        cache(Duration.zero, enabled: false), now), isNull);
    expect(MarketplaceMapService.freshPublicVisualCache({}, now), isNull);
  });
}