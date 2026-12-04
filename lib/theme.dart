import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// Centralized FindMy theme using shadcn_ui's ShadThemeData.
class FindMyTheme {
  static const Color orange = Color(0xFFFF6B00);
  static const Color orangeHover = Color(0xFFE55F00);
  static const Color green = Color(0xFF16A34A);
  static const Color greenBright = Color(0xFF22C55E);
  static const Color amber = Color(0xFFD97706);

  static ShadThemeData light() {
    return ShadThemeData(
      brightness: Brightness.light,
      radius: BorderRadius.circular(10),
      colorScheme: const ShadOrangeColorScheme.light(
        background: Color(0xFFF6F7F9),
        foreground: Color(0xFF111827),
        card: Color(0xFFFFFFFF),
        cardForeground: Color(0xFF111827),
        popover: Color(0xFFFFFFFF),
        popoverForeground: Color(0xFF111827),
        primary: orange,
        primaryForeground: Color(0xFFFFFFFF),
        secondary: Color(0xFFF1F3F5),
        secondaryForeground: Color(0xFF1F2937),
        muted: Color(0xFFF3F4F6),
        mutedForeground: Color(0xFF6B7280),
        accent: Color(0xFFFFF3E8),
        accentForeground: Color(0xFFC2410C),
        border: Color(0xFFE5E7EB),
        input: Color(0xFFE5E7EB),
        ring: orange,
      ),
    );
  }

  static ShadThemeData dark() {
    return ShadThemeData(
      brightness: Brightness.dark,
      radius: BorderRadius.circular(10),
      colorScheme: const ShadOrangeColorScheme.dark(
        background: Color(0xFF121316),
        foreground: Color(0xFFF9FAFB),
        card: Color(0xFF1B1D22),
        cardForeground: Color(0xFFF9FAFB),
        popover: Color(0xFF1E2026),
        popoverForeground: Color(0xFFF9FAFB),
        primary: orange,
        primaryForeground: Color(0xFFFFFFFF),
        secondary: Color(0xFF262930),
        secondaryForeground: Color(0xFFF3F4F6),
        muted: Color(0xFF262930),
        mutedForeground: Color(0xFF9CA3AF),
        accent: Color(0xFF2D2118),
        accentForeground: Color(0xFFFDBA74),
        border: Color(0xFF2B2E36),
        input: Color(0xFF2B2E36),
        ring: orange,
      ),
    );
  }
}
