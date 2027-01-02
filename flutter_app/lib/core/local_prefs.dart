import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String kAppVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: '3.0.2',
);
const String kGithubRepo = String.fromEnvironment(
  'GITHUB_REPO',
  defaultValue: '18566268089/Anime-aggregator',
);
const String _kDefaultApiToken = String.fromEnvironment(
  'DEFAULT_API_TOKEN',
  defaultValue: 'change-me-to-a-strong-random-token',
);
const String _kDefaultLanEndpoint = String.fromEnvironment(
  'DEFAULT_LAN_ENDPOINT',
  defaultValue: 'http://192.168.1.100:8000',
);
const String _kDefaultTailscaleEndpoint = String.fromEnvironment(
  'DEFAULT_TAILSCALE_ENDPOINT',
  defaultValue: 'http://100.64.0.1:8000',
);

class ClientConfig {
  final List<String> endpoints;
  final String apiToken;
  final String windowsSaveDir;
  final String windowsSaveTemplate;
  final bool androidFlagSecure;
  final bool androidBiometricLock;
  final bool androidBiometricForPrivacy;
  final int desktopColumns;
  final int mobileColumns;

  const ClientConfig({
    required this.endpoints,
    required this.apiToken,
    required this.windowsSaveDir,
    required this.windowsSaveTemplate,
    required this.androidFlagSecure,
    this.androidBiometricLock = false,
    this.androidBiometricForPrivacy = false,
    required this.desktopColumns,
    required this.mobileColumns,
  });

  static List<String> defaultEndpoints() {
    if (!kIsWeb && Platform.isWindows) {
      return [
        'http://127.0.0.1:8000',
        _kDefaultLanEndpoint,
      ];
    }
    return [
      _kDefaultLanEndpoint,
      _kDefaultTailscaleEndpoint,
    ];
  }

  static ClientConfig defaults() => ClientConfig(
        endpoints: defaultEndpoints(),
        apiToken: _kDefaultApiToken,
        windowsSaveDir: r'D:\AnimeGallery',
        windowsSaveTemplate: '{rating}/{artist}/{source}_{id}.{ext}',
        androidFlagSecure: false,
        androidBiometricLock: false,
        androidBiometricForPrivacy: false,
        desktopColumns: 5,
        mobileColumns: 2,
      );

  ClientConfig copyWith({
    List<String>? endpoints,
    String? apiToken,
    String? windowsSaveDir,
    String? windowsSaveTemplate,
    bool? androidFlagSecure,
    bool? androidBiometricLock,
    bool? androidBiometricForPrivacy,
    int? desktopColumns,
    int? mobileColumns,
  }) {
    return ClientConfig(
      endpoints: endpoints ?? this.endpoints,
      apiToken: apiToken ?? this.apiToken,
      windowsSaveDir: windowsSaveDir ?? this.windowsSaveDir,
      windowsSaveTemplate: windowsSaveTemplate ?? this.windowsSaveTemplate,
      androidFlagSecure: androidFlagSecure ?? this.androidFlagSecure,
      androidBiometricLock:
          androidBiometricLock ?? this.androidBiometricLock,
      androidBiometricForPrivacy:
          androidBiometricForPrivacy ?? this.androidBiometricForPrivacy,
      desktopColumns: desktopColumns ?? this.desktopColumns,
      mobileColumns: mobileColumns ?? this.mobileColumns,
    );
  }
}

class LocalPrefsStore {
  static const _kEndpoints = 'ag_endpoints';
  static const _kApiToken = 'ag_api_token';
  static const _kWinSaveDir = 'ag_win_save_dir';
  static const _kWinSaveTpl = 'ag_win_save_tpl';
  static const _kFlagSecure = 'ag_android_flag_secure';
  static const _kBioLock = 'ag_android_bio_lock';
  static const _kBioPrivacy = 'ag_android_bio_privacy';
  static const _kDesktopCols = 'ag_desktop_cols';
  static const _kMobileCols = 'ag_mobile_cols';

  Future<ClientConfig> load() async {
    final prefs = await SharedPreferences.getInstance();
    final def = ClientConfig.defaults();
    final savedEndpoints = prefs.getStringList(_kEndpoints);
    return ClientConfig(
      endpoints: (savedEndpoints != null && savedEndpoints.isNotEmpty)
          ? savedEndpoints
          : def.endpoints,
      apiToken: prefs.getString(_kApiToken) ?? def.apiToken,
      windowsSaveDir: prefs.getString(_kWinSaveDir) ?? def.windowsSaveDir,
      windowsSaveTemplate:
          prefs.getString(_kWinSaveTpl) ?? def.windowsSaveTemplate,
      androidFlagSecure:
          prefs.getBool(_kFlagSecure) ?? def.androidFlagSecure,
      androidBiometricLock:
          prefs.getBool(_kBioLock) ?? def.androidBiometricLock,
      androidBiometricForPrivacy:
          prefs.getBool(_kBioPrivacy) ?? def.androidBiometricForPrivacy,
      desktopColumns: prefs.getInt(_kDesktopCols) ?? def.desktopColumns,
      mobileColumns: prefs.getInt(_kMobileCols) ?? def.mobileColumns,
    );
  }

  Future<void> save(ClientConfig cfg) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kEndpoints, cfg.endpoints);
    await prefs.setString(_kApiToken, cfg.apiToken);
    await prefs.setString(_kWinSaveDir, cfg.windowsSaveDir);
    await prefs.setString(_kWinSaveTpl, cfg.windowsSaveTemplate);
    await prefs.setBool(_kFlagSecure, cfg.androidFlagSecure);
    await prefs.setBool(_kBioLock, cfg.androidBiometricLock);
    await prefs.setBool(_kBioPrivacy, cfg.androidBiometricForPrivacy);
    await prefs.setInt(_kDesktopCols, cfg.desktopColumns);
    await prefs.setInt(_kMobileCols, cfg.mobileColumns);
  }
}
