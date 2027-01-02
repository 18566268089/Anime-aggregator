import 'package:material_ui/material_ui.dart';

class AppColors {
  static const bgObsidian = Color(0xFF0D0F14);
  static const bgSurface = Color(0xFF12151E);
  static const bgCard = Color(0xFF161922);
  static const bgElevated = Color(0xFF1D2130);
  static const bgInput = Color(0xFF171A24);
  static const borderSubtle = Color(0x18FFFFFF);
  static const textPrimary = Color(0xFFF4F4F5);
  static const textSecondary = Color(0xFFA1A1AA);
  static const textMuted = Color(0xFF71717A);

  static const violet = Color(0xFF8B7CFF);
  static const violetLight = Color(0xFFA599FF);
  static const violetSoft = Color(0x288B7CFF);
  static const emerald = Color(0xFF34D399);
  static const amber = Color(0xFFFBBF24);
  static const rose = Color(0xFFF43F5E);
}

ThemeData buildObsidianTheme() {
  final base = ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: const ColorScheme.dark(
      primary: AppColors.violet,
      onPrimary: Colors.white,
      secondary: Color(0xFFA599FF),
      surface: AppColors.bgCard,
      onSurface: AppColors.textPrimary,
      surfaceContainerHighest: AppColors.bgInput,
      outline: AppColors.borderSubtle,
      error: AppColors.rose,
    ),
  );

  return base.copyWith(
    scaffoldBackgroundColor: AppColors.bgObsidian,
    canvasColor: AppColors.bgObsidian,
    appBarTheme: const AppBarTheme(
      backgroundColor: AppColors.bgObsidian,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      titleTextStyle: TextStyle(
        color: AppColors.textPrimary,
        fontSize: 17,
        fontWeight: FontWeight.w700,
      ),
    ),
    cardTheme: CardThemeData(
      color: AppColors.bgCard,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: AppColors.borderSubtle),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: AppColors.bgSurface,
      surfaceTintColor: Colors.transparent,
      indicatorColor: AppColors.violetSoft,
      height: 62,
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          fontSize: 11,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          color: selected ? const Color(0xFFA599FF) : AppColors.textMuted,
        );
      }),
    ),
    navigationRailTheme: const NavigationRailThemeData(
      backgroundColor: AppColors.bgSurface,
      indicatorColor: AppColors.violetSoft,
      selectedIconTheme: IconThemeData(color: Color(0xFFA599FF)),
      unselectedIconTheme: IconThemeData(color: AppColors.textMuted),
      selectedLabelTextStyle: TextStyle(
        color: Color(0xFFA599FF),
        fontSize: 11,
        fontWeight: FontWeight.w600,
      ),
      unselectedLabelTextStyle: TextStyle(
        color: AppColors.textMuted,
        fontSize: 11,
      ),
    ),
    dividerTheme: const DividerThemeData(
      color: AppColors.borderSubtle,
      thickness: 1,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: AppColors.bgCard,
      contentTextStyle: const TextStyle(color: AppColors.textPrimary),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.borderSubtle),
      ),
      behavior: SnackBarBehavior.floating,
    ),
  );
}
