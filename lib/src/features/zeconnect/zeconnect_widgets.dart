/// Rows, cards and the theme of the zeconnect screens.
library;

import 'package:flutter/material.dart';

import '../../core/theme/app_theme.dart';
import '../../core/widgets/app_button.dart';
import '../../core/widgets/app_icon.dart';
import '../../core/widgets/review_info_row.dart';

/// A rounded row on the raised surface, tappable when [onTap] is given.
class RowCard extends StatelessWidget {
  const RowCard({
    super.key,
    required this.child,
    this.onTap,
    this.color,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
  });

  final Widget child;
  final VoidCallback? onTap;

  /// The fill, when the row carries a warning or an error.
  final Color? color;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Material(
      color: color ?? Theme.of(context).colorScheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(padding: padding, child: child),
      ),
    ),
  );
}

/// A row inside a [RowCard]: a title over a line of detail, a figure on the
/// right, and a chevron when the row leads somewhere.
class CardLine extends StatelessWidget {
  const CardLine({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
    this.chevron = false,
  });

  final String title;

  final Widget? subtitle;
  final String? trailing;
  final bool chevron;

  /// The narrowest a title is squeezed to beside a figure that needs the room.
  static const double _titleFloor = 48;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, box) => _row(context, text, scheme, box.maxWidth),
    );
  }

  Widget _row(
    BuildContext context,
    TextTheme text,
    ColorScheme scheme,
    double width,
  ) {
    final figure = trailing;
    final style = DefaultTextStyle.of(context).style.merge(text.bodyLarge);
    final titleStyle = text.bodyMedium;
    final chosen = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    // The chevron is a 24-wide icon.
    final sides = chevron ? 28 : 0;
    var scaler = chosen;
    var cap = width * 0.45;
    var below = false;
    if (figure != null) {
      // The box is never narrower than the figure's widest word, so the
      // line breaks between words and never inside the digits; the title
      // wraps instead. A word wider than the row allows is drawn smaller.
      (scaler, cap) = _fitFigure(
        figure,
        style,
        chosen,
        direction,
        room: width - sides - 12 - _titleFloor,
        cap: cap,
      );
      // Beside the figure the title must still hold its widest word, or it
      // breaks inside one. When it cannot, the figure goes under it.
      final drawn = _lineWidth(figure, style, scaler, direction);
      final titleWidest = _widestWord(
        title,
        DefaultTextStyle.of(context).style.merge(titleStyle),
        chosen,
        direction,
      );
      if (titleWidest > width - sides - 12 - (drawn < cap ? drawn : cap)) {
        below = true;
        (scaler, _) = _fitFigure(
          figure,
          style,
          chosen,
          direction,
          room: width - sides,
          cap: width - sides,
        );
      }
    }
    final figureText = figure == null
        ? null
        : Text(
            figure,
            style: text.bodyLarge,
            textAlign: TextAlign.end,
            textScaler: scaler,
          );
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(title, style: titleStyle),
              if (subtitle != null)
                DefaultTextStyle.merge(
                  style: text.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                  child: subtitle!,
                ),
              if (below && figureText != null)
                Align(alignment: Alignment.centerRight, child: figureText),
            ],
          ),
        ),
        // At its own width against the right edge, and no more than 45% of
        // the row unless its figure needs more: a figure that cannot shrink
        // otherwise crushes the name beside it to a letter a line.
        if (!below && figureText != null) ...[
          const SizedBox(width: 12),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: cap),
            child: figureText,
          ),
        ],
        if (chevron) ...[
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right),
        ],
      ],
    );
  }
}

/// The scale [figure] is drawn at and the widest its box may be, given
/// [room] across and a box no wider than [cap] unless its widest word needs
/// more.
(TextScaler, double) _fitFigure(
  String figure,
  TextStyle style,
  TextScaler scaler,
  TextDirection direction, {
  required double room,
  required double cap,
}) {
  var widest = _widestWord(figure, style, scaler, direction);
  if (widest > room && room > 0) {
    // Re-measured after each step: letter spacing does not scale with the
    // text, so one proportional step can leave the word too wide.
    final size = style.fontSize ?? 14;
    for (var i = 0; i < 4 && widest > room; i++) {
      final shown = scaler.scale(size) * room / widest;
      scaler = TextScaler.linear(shown / size);
      widest = _widestWord(figure, style, scaler, direction);
    }
    return (scaler, room);
  }
  return (scaler, widest > cap ? widest : cap);
}

/// The width of [line] drawn on one line, rounded up.
double _lineWidth(
  String line,
  TextStyle style,
  TextScaler scaler,
  TextDirection direction,
) {
  final painter = TextPainter(
    text: TextSpan(text: line, style: style),
    textDirection: direction,
    textScaler: scaler,
    maxLines: 1,
  )..layout();
  final width = painter.width.ceilToDouble() + 1;
  painter.dispose();
  return width;
}

/// The width of the widest space-separated word of [line], as drawn.
double _widestWord(
  String line,
  TextStyle style,
  TextScaler scaler,
  TextDirection direction,
) {
  var widest = 0.0;
  for (final word in line.split(' ')) {
    if (word.isEmpty) continue;
    final painter = TextPainter(
      text: TextSpan(text: word, style: style),
      textDirection: direction,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    // Rounded up: a box exactly as wide as the word can still wrap it on
    // a fractional pixel.
    if (painter.width.ceilToDouble() + 1 > widest) {
      widest = painter.width.ceilToDouble() + 1;
    }
    painter.dispose();
  }
  return widest;
}

/// [text] on as many lines as it needs, broken between words and never
/// inside one.
///
/// A word wider than the line, as a long figure is at a large text size on a
/// narrow phone, would otherwise be broken inside its digits. The whole text
/// is drawn smaller until its widest word fits instead.
class WholeWords extends StatelessWidget {
  const WholeWords(this.text, {super.key, this.style});

  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final drawn = DefaultTextStyle.of(context).style.merge(style);
      final direction = Directionality.of(context);
      var scaler = MediaQuery.textScalerOf(context);
      var widest = _widestWord(text, drawn, scaler, direction);
      final room = box.maxWidth;
      if (room.isFinite && room > 0 && widest > room) {
        // Re-measured after each step: letter spacing does not scale with
        // the text, so one proportional step can leave the word too wide.
        final size = drawn.fontSize ?? 14;
        for (var i = 0; i < 4 && widest > room; i++) {
          final shown = scaler.scale(size) * room / widest;
          scaler = TextScaler.linear(shown / size);
          widest = _widestWord(text, drawn, scaler, direction);
        }
      }
      return Text(text, style: style, textScaler: scaler);
    },
  );
}

/// A heading over a group, bold in the secondary text colour.
class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key, this.trailing});

  final String text;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyMedium?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: style?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          if (trailing != null) Text(trailing!, style: style),
        ],
      ),
    );
  }
}

/// A message on the raised surface, tinted for a warning or an error.
class NoticeCard extends StatelessWidget {
  const NoticeCard({super.key, required this.message, this.error = false});

  final String message;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return RowCard(
      color: error ? scheme.errorContainer : null,
      child: Text(
        message,
        style: TextStyle(color: error ? scheme.onErrorContainer : null),
      ),
    );
  }
}

/// [child] under the wallet's [AppTheme], which the wallet's own widgets read
/// their colours from: the one the wallet provides where there is one, and
/// otherwise one matching the Material brightness, so a screen built from
/// those widgets also renders under a bare `MaterialApp`.
class WalletThemed extends StatelessWidget {
  const WalletThemed({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (context.getInheritedWidgetOfExactType<AppTheme>() != null) return child;
    return AppTheme(
      data: Theme.of(context).brightness == Brightness.dark
          ? AppThemeData.dark
          : AppThemeData.light,
      child: child,
    );
  }
}

/// One "Review Info" row — leading slot, small label, serif value, bottom
/// line — drawn with [ReviewInfoRow]'s tokens and at least its height, and
/// taller when what it carries needs the room.
///
/// [ReviewInfoRow] pins its height and its slots and cuts its value and
/// bottom line to one line each, which ellipsizes an amount, a name or an
/// address on a narrow phone or at a large text size.
class ReviewFitRow extends StatelessWidget {
  const ReviewFitRow({
    super.key,
    required this.label,
    required this.value,
    required this.leading,
    this.oneLine = false,
    this.bottom,
    this.actionLabel,
    this.actionKey,
    this.onAction,
  });

  /// Small secondary label above the value ("Amount", "To").
  final String label;

  /// The serif headline value.
  final String value;

  /// 32×32 leading slot: the coin image or an avatar.
  final Widget leading;

  /// Keeps [value] on one line, drawn smaller until it fits: an amount, whose
  /// digits are never broken across lines. Otherwise the value wraps between
  /// words and is drawn smaller only when one word is wider than the row.
  final bool oneLine;

  /// The line under the value: a fiat figure or an address.
  final String? bottom;

  /// The ghost action beside or under [bottom]; omitted when null.
  final String? actionLabel;
  final Key? actionKey;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final valueStyle = appSerifDisplayStyle(color: colors.text.accent);
    final secondary = AppTypography.labelSmall.copyWith(
      color: colors.text.secondary,
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: ReviewInfoRow.height),
      child: Row(
        children: [
          SizedBox(
            width: AppAssetSize.size,
            height: AppAssetSize.size,
            child: leading,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: AppSpacing.md),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(label, style: secondary),
                  ),
                ),
                const SizedBox(height: AppSpacing.xxs),
                if (oneLine)
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(value, maxLines: 1, style: valueStyle),
                  )
                else
                  WholeWords(value, style: valueStyle),
                if (bottom != null || actionLabel != null) ...[
                  const SizedBox(height: AppSpacing.xxs),
                  // The action moves under the line when both do not fit
                  // beside each other, rather than cutting the line.
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: AppSpacing.xs,
                    runSpacing: AppSpacing.xxs,
                    children: [
                      if (bottom case final line?)
                        WholeWords(line, style: secondary),
                      if (actionLabel case final action?)
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: AppButton(
                            key: actionKey,
                            onPressed: onAction,
                            variant: AppButtonVariant.ghost,
                            size: AppButtonSize.small,
                            growWithContent: true,
                            iconGap: 0,
                            leading: AppIcon(
                              AppIcons.eye,
                              color: colors.button.ghost.label,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: AppSpacing.xxs,
                              ),
                              child: Text(
                                action,
                                style: AppTypography.labelLarge,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A line the payer is warned by on the review: the warning glyph and the
/// sentence beside it, in the review's small type.
class ReviewNote extends StatelessWidget {
  const ReviewNote(
    this.message, {
    super.key,
    this.warning = true,
    this.iconName = AppIcons.warning,
    this.textKey,
  });

  final String message;

  /// Key on the sentence's [Text], so a test reads it as a line of text.
  final Key? textKey;

  /// Drawn in the warning colour; otherwise in the secondary text colour, for
  /// a fact the payer is told without alarm.
  final bool warning;

  final String iconName;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final style = AppTypography.bodySmall.copyWith(
      color: warning ? colors.text.warning : colors.text.secondary,
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: AppIcon(
            iconName,
            size: AppIconSize.medium,
            color: style.color,
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        Expanded(
          child: Text(message, key: textKey, style: style),
        ),
      ],
    );
  }
}

/// [base] restyled with the wallet's tokens.
ThemeData zeconnectTheme(ThemeData base, AppColors c) {
  final primary = c.button.primary;
  final secondary = c.button.secondary;
  final disabled = c.button.disabled;
  const pill = StadiumBorder();
  const pillPadding = EdgeInsets.symmetric(
    horizontal: AppSpacing.md,
    vertical: AppSpacing.s,
  );
  const minSize = Size(64, AppButtonSizing.largeHeight);
  final label = AppTypography.labelLarge;
  final rounded = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(AppRadii.large),
  );
  final field = OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadii.medium),
    borderSide: BorderSide.none,
  );

  final text = base.textTheme
      .apply(
        fontFamily: AppTypography.bodyMedium.fontFamily,
        bodyColor: c.text.primary,
        displayColor: c.text.primary,
      )
      .copyWith(
        titleLarge: AppTypography.headlineSmall.copyWith(color: c.text.primary),
        titleMedium: AppTypography.labelLarge.copyWith(color: c.text.primary),
        titleSmall: AppTypography.labelLarge.copyWith(color: c.text.secondary),
        bodyLarge: AppTypography.bodyLarge.copyWith(color: c.text.primary),
        bodyMedium: AppTypography.bodyMedium.copyWith(color: c.text.primary),
        bodySmall: AppTypography.bodySmall.copyWith(color: c.text.secondary),
      );

  return base.copyWith(
    textTheme: text,
    scaffoldBackgroundColor: c.background.window,
    canvasColor: c.background.window,
    colorScheme: base.colorScheme.copyWith(
      primary: primary.bg,
      onPrimary: primary.label,
      secondary: primary.bg,
      onSecondary: primary.label,
      surface: c.background.window,
      onSurface: c.text.primary,
      onSurfaceVariant: c.text.secondary,
      surfaceContainerLowest: c.background.ground,
      surfaceContainerLow: c.background.ground,
      surfaceContainer: c.background.ground,
      surfaceContainerHigh: c.background.ground,
      surfaceContainerHighest: c.background.ground,
      outline: c.border.regular,
      outlineVariant: c.border.subtle,
      error: c.text.destructive,
      errorContainer: c.background.utilityDestructiveSubtle,
      // The tint carries the alarm; the text stays at body contrast.
      onErrorContainer: c.text.primary,
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: c.background.window,
      foregroundColor: c.text.primary,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: true,
      titleTextStyle: AppTypography.headlineLarge.copyWith(
        color: c.text.primary,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: primary.bg,
        foregroundColor: primary.label,
        disabledBackgroundColor: disabled.bg,
        disabledForegroundColor: disabled.label,
        shape: pill,
        padding: pillPadding,
        minimumSize: minSize,
        textStyle: label,
        elevation: 0,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        backgroundColor: secondary.bg,
        foregroundColor: secondary.label,
        side: BorderSide.none,
        shape: pill,
        padding: pillPadding,
        minimumSize: minSize,
        textStyle: label,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: c.text.primary,
        shape: pill,
        textStyle: label,
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: primary.bg,
      foregroundColor: primary.label,
      elevation: 0,
      highlightElevation: 0,
      shape: pill,
      extendedTextStyle: label,
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(foregroundColor: c.icon.regular),
    ),
    cardTheme: CardThemeData(
      color: c.background.ground,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xxs,
      ),
      shape: rounded,
    ),
    listTileTheme: ListTileThemeData(
      titleTextStyle: AppTypography.labelLarge.copyWith(color: c.text.primary),
      subtitleTextStyle: AppTypography.bodyMedium.copyWith(
        color: c.text.secondary,
      ),
      leadingAndTrailingTextStyle: AppTypography.bodyMedium.copyWith(
        color: c.text.primary,
      ),
      iconColor: c.icon.regular,
      contentPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: c.background.ground,
      border: field,
      enabledBorder: field,
      focusedBorder: field.copyWith(
        borderSide: BorderSide(color: c.border.strong, width: 1.5),
      ),
      errorBorder: field.copyWith(
        borderSide: BorderSide(color: c.border.utilityDestructive),
      ),
      focusedErrorBorder: field.copyWith(
        borderSide: BorderSide(color: c.border.utilityDestructive, width: 1.5),
      ),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.sm,
      ),
      hintStyle: AppTypography.bodyMedium.copyWith(color: c.text.muted),
      labelStyle: AppTypography.bodyMedium.copyWith(color: c.text.secondary),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: c.background.ground,
      selectedColor: primary.bg,
      secondarySelectedColor: primary.bg,
      checkmarkColor: primary.label,
      // Resolved by state (chip.dart resolves the label colour), so a
      // selected FilterChip reads on the dark fill as a ChoiceChip does.
      labelStyle: AppTypography.bodyMedium.copyWith(
        color: WidgetStateColor.resolveWith(
          (s) =>
              s.contains(WidgetState.selected) ? primary.label : c.text.primary,
        ),
      ),
      secondaryLabelStyle: AppTypography.bodyMedium.copyWith(
        color: primary.label,
      ),
      side: BorderSide.none,
      shape: pill,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s,
        vertical: AppSpacing.xs,
      ),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: const CircleBorder(),
      fillColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected) ? primary.bg : null,
      ),
      checkColor: WidgetStatePropertyAll(primary.label),
    ),
    dividerTheme: DividerThemeData(color: c.border.subtle, space: 1),
    dialogTheme: DialogThemeData(
      backgroundColor: c.background.ground,
      surfaceTintColor: Colors.transparent,
      shape: rounded,
      titleTextStyle: AppTypography.headlineSmall.copyWith(
        color: c.text.primary,
      ),
      contentTextStyle: AppTypography.bodyMedium.copyWith(
        color: c.text.secondary,
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: c.background.inverse,
      contentTextStyle: AppTypography.bodyMedium.copyWith(
        color: c.text.inverse,
      ),
      shape: rounded,
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: primary.bg),
  );
}
