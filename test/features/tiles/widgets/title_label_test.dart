import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lauschi/core/theme/app_theme.dart';
import 'package:lauschi/features/tiles/widgets/title_label.dart';

void main() {
  setUpAll(() async {
    final nunito = File('fonts/Nunito-Variable.ttf').readAsBytesSync();
    await (FontLoader('Nunito')
      ..addFont(Future.value(ByteData.sublistView(nunito)))).load();
  });

  double size(String title, {double scale = 1}) => labelFontSize(
    title,
    box: const Size(130, 58),
    textScaler: TextScaler.linear(scale),
  );

  double widthOf(String word, double fontSize) {
    final painter = TextPainter(
      text: TextSpan(text: word, style: labelTextStyle(fontSize)),
      textDirection: TextDirection.ltr,
    )..layout();
    addTearDown(painter.dispose);
    return painter.width;
  }

  test('a short title gets the biggest size', () {
    expect(size('Der Geist'), maxLabelFontSize);
  });

  test('a long word shrinks the title instead of breaking', () {
    const title = 'Pumuckl und die Christbaumkugeln';

    final fitted = size(title);

    expect(fitted, lessThan(maxLabelFontSize));
    expect(widthOf('Christbaumkugeln', fitted), lessThanOrEqualTo(130));
  });

  test('a title that never fits stays at the smallest readable size', () {
    expect(size('Ein sehr langer Titel ' * 8), minLabelFontSize);
  });

  test("the phone's bigger text shrinks to the label as well", () {
    const title = 'Meister Eder bekommt Besuch';

    expect(size(title, scale: 1.6), lessThan(size(title)));
  });

  for (final scale in [1.0, 2.0, 3.0]) {
    testWidgets('a long title at text size $scale ends inside the label', (
      tester,
    ) async {
      const width = 110.0;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: const Align(
              child: SizedBox(
                width: width,
                child: TitleLabel(
                  title:
                      'Ein Glücksschwein für Paulo: Ein Geschenk des Himmels',
                  color: AppColors.primary,
                ),
              ),
            ),
          ),
        ),
      );

      final text = tester.renderObject<RenderParagraph>(find.byType(RichText));
      expect(
        text.textSize.height,
        lessThanOrEqualTo(text.constraints.maxHeight),
      );
      if (scale == 1) expect(text.didExceedMaxLines, isFalse);
    });
  }

  test('a colour comes back two rows later at the earliest', () {
    expect(
      labelColors.toSet().length,
      greaterThan(2 * maxLabelledGridColumns - 1),
    );
  });

  test('white text is readable on every label colour', () {
    for (final color in labelColors) {
      final contrast = 1.05 / (color.computeLuminance() + 0.05);
      expect(contrast, greaterThanOrEqualTo(4.5), reason: '$color');
    }
  });

  for (final title in [
    'Ein Glücksschwein für Paulo: Ein Geschenk des Himmels',
    'Der Hut des Zauberers: Seltsame Verwandlungen',
    'Unser Sandmännchen: Geschichten und Lieder 52',
  ]) {
    testWidgets('shows all of "$title"', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 180,
                child: TitleLabel(title: title, color: labelColors.first),
              ),
            ),
          ),
        ),
      );

      final text = tester.renderObject<RenderParagraph>(find.text(title));
      expect(text.didExceedMaxLines, isFalse);
      expect(
        text.getMaxIntrinsicHeight(text.size.width),
        lessThanOrEqualTo(text.constraints.maxHeight),
      );
    });
  }
}
