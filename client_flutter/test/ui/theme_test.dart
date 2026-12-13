import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('深色主题使用墨蓝背景，浅色主题使用暖白', () {
    expect(AppTheme.dark.scaffoldBackgroundColor, AppTheme.darkBackground);
    expect(AppTheme.light.scaffoldBackgroundColor, AppTheme.lightBackground);
    expect(AppTheme.dark.brightness, Brightness.dark);
    expect(AppTheme.light.brightness, Brightness.light);

    expect(AppTheme.dark.useMaterial3, isTrue);
    expect(AppTheme.light.useMaterial3, isTrue);
    expect(AppTheme.light.visualDensity, VisualDensity.compact);
  });

  test('强调色不是 Material 默认紫色', () {
    const defaultPurple = Color(0xFF6750A4);
    expect(AppTheme.light.colorScheme.primary, isNot(defaultPurple));
    expect(AppTheme.dark.colorScheme.primary, isNot(defaultPurple));

    final lightPrimary = AppTheme.light.colorScheme.primary;
    // 墨水蓝：蓝色分量应高于红色分量。
    expect(lightPrimary.b, greaterThan(lightPrimary.r));
  });

  test('ThemeModeStore 持久化三种模式', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = ThemeModeStore(preferences: prefs);

    expect(await store.load(), ThemeMode.system);

    await store.save(ThemeMode.dark);
    expect(prefs.getString(ThemeModeStore.storageKey), 'dark');
    expect(await store.load(), ThemeMode.dark);

    await store.save(ThemeMode.light);
    expect(await store.load(), ThemeMode.light);

    expect(ThemeModeStore.decode(null), ThemeMode.system);
    expect(ThemeModeStore.decode('system'), ThemeMode.system);
  });

  test('主题模式中文标签与图标', () {
    expect(themeModeLabel(ThemeMode.system), '跟随系统');
    expect(themeModeLabel(ThemeMode.light), '浅色');
    expect(themeModeLabel(ThemeMode.dark), '深色');
    expect(themeModeIcon(ThemeMode.dark), Icons.dark_mode_outlined);
  });
}
