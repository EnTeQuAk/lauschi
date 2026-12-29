import 'package:flutter/material.dart';
import 'package:lauschi/core/theme/app_theme.dart';

/// Label colours, warm and dark enough for white text. In a grid of up to
/// [maxLabelledGridColumns] columns a colour stays at least two rows away from
/// itself, and similar ones such as blue and teal stand apart.
const labelColors = [
  AppColors.primary,
  Color(0xFFB03A5B),
  Color(0xFF356A92),
  Color(0xFF8F6410),
  Color(0xFF7A55B0),
  Color(0xFFB4552D),
  Color(0xFF3D4A8A),
  Color(0xFF5F6F1E),
  Color(0xFF7B4A73),
  Color(0xFF23777C),
  Color(0xFF6B4230),
];

const maxLabelFontSize = 17.0;
const minLabelFontSize = 11.0;

/// An episode's title on a coloured strip, joined to the bottom of its
/// picture like the label of a cassette. ARD Sounds often gives many
/// episodes the same picture and never prints the title on it, so the
/// title and colour are what tells them apart.
class TitleLabel extends StatelessWidget {
  const TitleLabel({
    required this.title,
    required this.color,
    super.key,
    this.onRead,
    this.isReading = false,
  });

  static const height = 76.0;
  static const _padding = EdgeInsets.symmetric(horizontal: 12, vertical: 5);

  final String title;
  final Color color;

  /// Reads the title aloud on a tap. Null hides the speech bubble, and a tap then
  /// goes to the tile.
  final VoidCallback? onRead;
  final bool isReading;

  @override
  Widget build(BuildContext context) {
    final onRead = this.onRead;
    final text = LayoutBuilder(
      builder:
          (context, constraints) => Align(
            alignment: Alignment.centerLeft,
            child: Text(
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
    if (onRead == null) {
      return Container(
        height: height,
        color: color,
        padding: _padding,
        child: text,
      );
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onRead,
      child: Container(
        height: height,
        color: color,
        padding: _padding.copyWith(right: 6),
        child: Row(
          children: [
            Expanded(child: text),
            const SizedBox(width: 2),
            _SpeechBubble(color: color, isReading: isReading),
          ],
        ),
      ),
    );
  }
}

/// Lights up while the title is read. A speaker would look like it plays
/// the story.
class _SpeechBubble extends StatelessWidget {
  const _SpeechBubble({required this.color, required this.isReading});

  final Color color;
  final bool isReading;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: isReading ? AppColors.textOnPrimary : null,
        shape: BoxShape.circle,
      ),
      child: Icon(
        Icons.chat_rounded,
        size: 22,
        color: isReading ? color : AppColors.textOnPrimary,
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
