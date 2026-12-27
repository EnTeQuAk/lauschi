import 'package:flutter/material.dart';
import 'package:lauschi/core/theme/app_theme.dart';

/// Label colours, warm and dark enough for white text. Neighbours in a
/// grid of up to five columns never share one.
const labelColors = [
  AppColors.primary,
  Color(0xFFB4552D),
  Color(0xFF356A92),
  Color(0xFF8F6410),
  Color(0xFF7B4A73),
  Color(0xFF23777C),
];

const maxLabelFontSize = 17.0;
const minLabelFontSize = 11.0;

/// An episode's title on a coloured strip, joined to the bottom of its
/// picture like the label of a cassette. ARD Sounds often gives many
/// episodes the same picture and never prints the title on it, so the
/// title and colour are what tells them apart.
class TitleLabel extends StatelessWidget {
  const TitleLabel({required this.title, required this.color, super.key});

  static const height = 76.0;
  static const _padding = EdgeInsets.symmetric(horizontal: 12, vertical: 5);

  final String title;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      color: color,
      padding: _padding,
      alignment: Alignment.centerLeft,
      child: LayoutBuilder(
        builder:
            (context, constraints) => Text(
              title,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
              style: labelTextStyle(
                labelFontSize(
                  title,
                  box: constraints.biggest,
                  textScaler: MediaQuery.textScalerOf(context),
                ),
              ),
            ),
      ),
    );
  }
}

/// Sets the letter spacing too, so the theme can't make the text wider than
/// [labelFontSize] measured it.
TextStyle labelTextStyle(double fontSize) => TextStyle(
  fontFamily: 'Nunito',
  fontWeight: FontWeight.w800,
  fontSize: fontSize,
  height: 1.18,
  letterSpacing: 0,
  color: AppColors.textOnPrimary,
);

/// The biggest size at which [title] fits [box] without breaking a word,
/// or [minLabelFontSize] when none does.
double labelFontSize(
  String title, {
  required Size box,
  required TextScaler textScaler,
}) {
  final painter = TextPainter(
    textDirection: TextDirection.ltr,
    textScaler: textScaler,
  );
  try {
    for (var size = maxLabelFontSize; size > minLabelFontSize; size -= 0.5) {
      painter
        ..text = TextSpan(text: title, style: labelTextStyle(size))
        ..layout();
      // On one line, before a narrow layout could break it.
      final longestWord = painter.minIntrinsicWidth;
      painter.layout(maxWidth: box.width);
      if (longestWord <= box.width && painter.height <= box.height) {
        return size;
      }
    }
    return minLabelFontSize;
  } finally {
    painter.dispose();
  }
}
