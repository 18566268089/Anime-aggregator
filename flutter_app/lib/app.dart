import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'core/providers.dart';
import 'core/theme.dart';
import 'features/artists/artists_page.dart';
import 'features/diagnostics/diagnostics_sheet.dart';
import 'features/favorites/favorites_page.dart';
import 'features/galleries/galleries_page.dart';
import 'features/search/search_page.dart';
import 'features/settings/settings_page.dart';

const _bioChannel = MethodChannel('anime_aggregator/privacy');

class AnimeAggregatorApp extends StatelessWidget {
  const AnimeAggregatorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Anime Aggregator',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      theme: buildObsidianTheme(),
      darkTheme: buildObsidianTheme(),
      home: const HomeShell(),
    );
  }
}

class HomeShell extends ConsumerStatefulWidget {
  const HomeShell({super.key});

  @override
  ConsumerState<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends ConsumerState<HomeShell> {
  int _index = 0;
  bool _unlocked = false;
  bool _bioPrompting = false;
  bool _checkedInitialLock = false;

  static const _pages = [
    SearchPage(),
    ArtistsPage(),
    GalleriesPage(),
    FavoritesPage(),
    SettingsPage(),
  ];

  Future<void> _promptBiometricUnlock() async {
    if (_bioPrompting) return;
    setState(() => _bioPrompting = true);
    try {
      final ok = await _bioChannel.invokeMethod<bool>(
        'authenticateBiometric',
        {
          'title': '解锁 Anime Aggregator',
          'subtitle': '请验证指纹、面容或设备锁密码以进入应用',
        },
      );
      if (mounted && ok == true) {
        setState(() => _unlocked = true);
      }
    } catch (_) {
      // Allow retry via unlock button
    } finally {
      if (mounted) setState(() => _bioPrompting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final isAndroid = !kIsWeb && Platform.isAndroid;

    if (isAndroid && conn.config.androidBiometricLock && !_unlocked) {
      if (!_checkedInitialLock) {
        _checkedInitialLock = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _promptBiometricUnlock();
        });
      }
      return Scaffold(
        backgroundColor: AppColors.bgObsidian,
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    color: AppColors.violet.withValues(alpha: 0.16),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.fingerprint_rounded,
                    size: 40,
                    color: AppColors.violetLight,
                  ),
                ),
                const SizedBox(height: 18),
                const Text(
                  '应用已锁定',
                  style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                const Text(
                  '已开启生物识别保护，请验证身份后继续浏览',
                  style: TextStyle(
                    fontSize: 13,
                    color: AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 22),
                FilledButton.icon(
                  onPressed: _bioPrompting ? null : _promptBiometricUnlock,
                  icon: const Icon(Icons.lock_open_rounded, size: 18),
                  label: Text(_bioPrompting ? '等待验证...' : '指纹 / 设备锁解锁'),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.violet,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 22,
                      vertical: 12,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final width = MediaQuery.sizeOf(context).width;
    final useRail = width >= 820 ||
        (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS));

    if (useRail) {
      final online = conn.probe?.reachable == true;
      return Scaffold(
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: _index,
              onDestinationSelected: (i) => setState(() => _index = i),
              labelType: NavigationRailLabelType.all,
              trailing: Expanded(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: InkWell(
                      onTap: () => showNetworkDiagnosticsSheet(context),
                      borderRadius: BorderRadius.circular(14),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: (online ? AppColors.emerald : AppColors.rose)
                              .withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color:
                                    online ? AppColors.emerald : AppColors.rose,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              online ? '${conn.probe!.latencyMs}ms' : '离线',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: online
                                    ? AppColors.emerald
                                    : AppColors.rose,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              destinations: const [
                NavigationRailDestination(
                  icon: Icon(Icons.explore_outlined),
                  selectedIcon: Icon(Icons.explore_rounded),
                  label: Text('探索'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.brush_outlined),
                  selectedIcon: Icon(Icons.brush_rounded),
                  label: Text('追更'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.menu_book_outlined),
                  selectedIcon: Icon(Icons.menu_book_rounded),
                  label: Text('图集'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.favorite_outline_rounded),
                  selectedIcon: Icon(Icons.favorite_rounded),
                  label: Text('收藏'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.settings_outlined),
                  selectedIcon: Icon(Icons.settings_rounded),
                  label: Text('设置'),
                ),
              ],
            ),
            const VerticalDivider(width: 1),
            Expanded(
              child: IndexedStack(index: _index, children: _pages),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      body: IndexedStack(index: _index, children: _pages),
      bottomNavigationBar: Container(
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: AppColors.borderSubtle)),
        ),
        child: NavigationBar(
          selectedIndex: _index,
          onDestinationSelected: (i) => setState(() => _index = i),
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.explore_outlined),
              selectedIcon: Icon(Icons.explore_rounded),
              label: '探索',
            ),
            NavigationDestination(
              icon: Icon(Icons.brush_outlined),
              selectedIcon: Icon(Icons.brush_rounded),
              label: '追更',
            ),
            NavigationDestination(
              icon: Icon(Icons.menu_book_outlined),
              selectedIcon: Icon(Icons.menu_book_rounded),
              label: '图集',
            ),
            NavigationDestination(
              icon: Icon(Icons.favorite_outline_rounded),
              selectedIcon: Icon(Icons.favorite_rounded),
              label: '收藏',
            ),
            NavigationDestination(
              icon: Icon(Icons.settings_outlined),
              selectedIcon: Icon(Icons.settings_rounded),
              label: '设置',
            ),
          ],
        ),
      ),
    );
  }
}
