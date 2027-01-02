part of '../main.dart';

const _customerBrandProject = 'dfb41cea-a812-46f2-b511-7a60bd3d78af';
const _customerBrandCache = 'branding:cliente:v1';
final ValueNotifier<Map<String, String>> _customerBrandAssets =
    ValueNotifier(const {});
const _customerBrandKeys = ['exterior', 'logo', 'startup', 'mascot'];

Map<String, String> _validCustomerBrandPaths(Object? value) {
  if (value is! Map) return const {};
  final valid = <String, String>{};
  for (final key in _customerBrandKeys) {
    final path = value[key];
    if (path is! String) continue;
    final pattern = key == 'exterior'
        ? RegExp('^$_customerBrandProject/favicon-[0-9a-fA-F-]{36}\\.png\$')
        : RegExp('^$_customerBrandProject/logo-[0-9a-fA-F-]{36}\\.(png|webp)\$');
    if (pattern.hasMatch(path)) valid[key] = path;
  }
  return valid;
}

void _publishCustomerBrandPaths(SupabaseClient client, Object? paths) {
  final valid = _validCustomerBrandPaths(paths);
  final urls = <String, String>{
    for (final entry in valid.entries)
      entry.key: client.storage.from('project-branding').getPublicUrl(entry.value),
  };
  if (!mapEquals(urls, _customerBrandAssets.value)) {
    _customerBrandAssets.value = Map.unmodifiable(urls);
  }
  customer_brand_web.applyCustomerBrandToWeb(urls);
}

Future<void> _refreshCustomerBrandAfterFirstFrame(SupabaseClient client) async {
  try {
    final value = await client.rpc('get_public_app_brand_assets_v1', params: {
      'target_project_id': _customerBrandProject, 'target_app_key': 'cliente',
    }).timeout(const Duration(seconds: 4));
    if (value is! List) return;
    final paths = _validCustomerBrandPaths({
      for (final row in value)
        if (row is Map) row['asset_key']: row['object_path'],
    });
    await Hive.box(_metaBox).put(_customerBrandCache, paths);
    _publishCustomerBrandPaths(client, paths);
  } catch (_) {
    // Preserve the last known identity offline or if the optional RPC is not installed.
  }
}

class _CustomerBrandMascot extends StatelessWidget {
  const _CustomerBrandMascot();
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Map<String, String>>(
    valueListenable: _customerBrandAssets,
    builder: (context, assets, child) {
      final mascot = assets['mascot'];
      if (mascot == null) return const SizedBox.shrink();
      return Padding(padding: const EdgeInsets.only(right: 8),
        child: Image.network(mascot, width: 34, height: 34, fit: BoxFit.contain,
          excludeFromSemantics: true, errorBuilder: (_, __, ___) => const SizedBox.shrink()));
    },
  );
}
