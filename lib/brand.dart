import 'package:flutter/material.dart';

/// LaunchDarkly brand tokens (from the corporate design system).
class LD {
  static const gray950 = Color(0xFF181A1F);
  static const gray900 = Color(0xFF23252A);
  static const gray800 = Color(0xFF2D3239);
  static const gray500 = Color(0xFF6C727A);
  static const gray100 = Color(0xFFD8DDE3);
  static const blue500 = Color(0xFF425EFF);
  static const blue400 = Color(0xFF7084FF);
  static const blue950 = Color(0xFF0B144D);
  static const blue900 = Color(0xFF121D61);
  static const purple500 = Color(0xFFA636EC);
  static const purple950 = Color(0xFF2E004D);
  static const cyan = Color(0xFF3DD6F5);
  static const yellow = Color(0xFFEBFF38);
  static const pink = Color(0xFFFF35A2);
  static const black = Color(0xFF07080C);
}

/// Inter is the open-licensed stand-in for LD's Sohne so the font can ship on the web.
TextStyle ldBold(double size, {Color color = Colors.white}) => TextStyle(
    fontFamily: 'Inter', fontSize: size, color: color,
    fontWeight: FontWeight.w800, fontVariations: const [FontVariation('wght', 800)]);

ThemeData brandTheme() {
  final scheme = ColorScheme.fromSeed(
      seedColor: LD.blue500, brightness: Brightness.dark,
      surface: LD.gray900, primary: LD.blue400);
  return ThemeData(
    useMaterial3: true,
    fontFamily: 'Inter',
    colorScheme: scheme,
    scaffoldBackgroundColor: LD.gray950,
    bottomSheetTheme: const BottomSheetThemeData(backgroundColor: LD.gray900, surfaceTintColor: Colors.transparent),
    dividerColor: LD.gray800,
  );
}
