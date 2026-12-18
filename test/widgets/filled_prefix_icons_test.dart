import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/glyph_finders.dart';
import '../helpers/host_scaffold.dart';
import '../helpers/test_app.dart';

void main() {
  late ProviderContainer container;

  setUp(() {
    container = ProviderContainer();
    globalState.container = container;
    container.read(viewSizeProvider.notifier).value = const Size(420, 600);
  });

  tearDown(() => container.dispose());

  Future<void> pumpRows(WidgetTester tester) async {
    tester.view.physicalSize = const Size(420, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          child: HostScaffold(
            body: Column(
              children: [
                ListItem(
                  leading: GlyphIcon(AppGlyphs.language),
                  title: Text('plain'),
                ),
                ListItem(
                  leading: GlyphIcon(AppGlyphs.logs, size: 24),
                  title: Text('sized'),
                ),
                ListItem(
                  leading: GlyphIcon(
                    AppGlyphs.wrench,
                    color: Color(0xFFFF0000),
                  ),
                  title: Text('colored'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('rows keep their line icons until the setting is on', (
    tester,
  ) async {
    void checkLine() {
      final box = tester.getRect(find.byGlyph(AppGlyphs.language));
      expect(box.size, const Size.square(22));
      const bare = 2.25 * 22 / 24;
      expect(box.left + bare, 20);
      expect(tester.getTopLeft(find.text('plain')).dx - (box.right - bare), 14);
    }

    void checkOverrides() {
      final sized = tester.getRect(find.byGlyph(AppGlyphs.logs));
      expect(sized.size, const Size.square(24));
      expect(
        tester.getTopLeft(find.text('sized')).dx - (sized.right - 2.25),
        16,
      );
      expect(
        tester.getSize(find.byGlyph(AppGlyphs.wrench)),
        const Size.square(24),
      );
    }

    await pumpRows(tester);
    checkLine();
    checkOverrides();
    expect(find.byType(GlyphBadge), findsNothing);

    container
        .read(themeSettingProvider.notifier)
        .update((state) => state.copyWith(filledPrefixIcons: true));
    await tester.pump();
    checkOverrides();
    expect(tester.getSize(find.byType(GlyphBadge)), const Size.square(30));
    expect(
      tester.getSize(find.byGlyph(AppGlyphs.language)),
      const Size.square(20),
    );
    expect(
      tester.getTopLeft(find.text('plain')).dx -
          tester.getTopRight(find.byType(GlyphBadge)).dx,
      12,
    );

    container
        .read(themeSettingProvider.notifier)
        .update((state) => state.copyWith(filledPrefixIcons: false));
    await tester.pump();
    expect(find.byType(GlyphBadge), findsNothing);
    checkLine();
    checkOverrides();
  });

  for (final grouped in [false, true]) {
    testWidgets('prefix changes keep state and focus (grouped: $grouped)', (
      tester,
    ) async {
      Future<void> showRow({bool icon = true, bool filled = false}) async {
        final item = ListItem(
          leading: icon ? const GlyphIcon(AppGlyphs.logs) : null,
          title: const Focus(key: Key('title'), child: Text('title')),
          trailing: const Focus(key: Key('tail'), child: Text('tail')),
        );
        await tester.pumpWidget(
          TestApp(
            child: HostScaffold(
              body: ListLeadingStyle(
                toneOf: filled ? glyphToneOf : null,
                child: grouped ? generateGroup([item]) : item,
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await showRow(icon: false);
      for (final slot in ['title', 'tail']) {
        final focus = Focus.of(tester.element(find.text(slot)));
        final state = tester.state(find.byKey(Key(slot)));
        focus.requestFocus();
        await tester.pump();
        expect(focus.hasPrimaryFocus, isTrue);
        for (final (icon, filled) in [
          (true, false),
          (true, true),
          (false, false),
        ]) {
          await showRow(icon: icon, filled: filled);
          expect(tester.state(find.byKey(Key(slot))), same(state));
          expect(focus.hasPrimaryFocus, isTrue);
        }
      }
    });
  }

  test('a glyph keeps its functional group across pages', () {
    expect(glyphToneOf(AppGlyphs.language), GlyphTone.settings);
    expect(glyphToneOf(AppGlyphs.wrench), GlyphTone.connection);
    expect(glyphToneOf(AppGlyphs.cloudSync), GlyphTone.data);
    expect(glyphToneOf(AppGlyphs.gavel), GlyphTone.system);
  });
}
