import 'package:flutter/widgets.dart';

/// The same artwork as the OS/installer icon, used inside the app so the
/// title bar and connect screen do not fall back to a generic gesture glyph.
class AppLogo extends StatelessWidget {
  const AppLogo({super.key, this.size = 26});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      'assets/brand/app_icon.png',
      width: size,
      height: size,
      filterQuality: FilterQuality.high,
      gaplessPlayback: true,
      semanticLabel: 'Vessel PDF',
    );
  }
}
