import 'package:flutter/material.dart';

import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../../core/ui/app_modals.dart';
import '../../core/util/haptics.dart';
import '../../l10n/l10n.dart';
import '../gallery/widgets/gallery_range_picker.dart';
import 'stats_breakdown.dart';

/// 统计页的时间段:名字、翻页条、跳转选择器。

/// 段的名字。本期和紧挨着的上一期用「本月 / 上月」这种叫法,并在 [caption]
/// 里补上具体日期;再往前就直接写日期,不再补。
({String title, String? caption}) periodLabel(
  BuildContext context,
  StatsPeriod p,
  DateTime now,
) {
  final l10n = context.l10n;
  final ml = MaterialLocalizations.of(context);
  final cur = StatsPeriod.of(p.span, now);
  final isCur = p == cur;
  final isPrev = p.span != StatsSpan.custom && p == cur.shift(-1);
  String md(DateTime d) =>
      d.year == now.year ? ml.formatShortMonthDay(d) : ml.formatShortDate(d);
  String span(DateTime a, DateTime b) => a == b ? md(a) : '${md(a)} – ${md(b)}';

  switch (p.span) {
    case StatsSpan.day:
      final date = p.start.year == now.year
          ? ml.formatMediumDate(p.start)
          : ml.formatShortDate(p.start);
      if (isCur) return (title: l10n.today, caption: date);
      if (isPrev) return (title: l10n.yesterday, caption: date);
      return (title: date, caption: null);
    case StatsSpan.week:
      final range = span(p.start, p.lastDay);
      if (isCur) return (title: l10n.rangeWeek, caption: range);
      if (isPrev) return (title: l10n.stLastWeek, caption: range);
      return (title: range, caption: null);
    case StatsSpan.month:
      final month = ml.formatMonthYear(p.start);
      if (isCur) return (title: l10n.rangeMonth, caption: month);
      if (isPrev) return (title: l10n.stLastMonth, caption: month);
      return (title: month, caption: null);
    case StatsSpan.year:
      final year = ml.formatYear(p.start);
      if (isCur) return (title: l10n.stThisYear, caption: year);
      if (isPrev) return (title: l10n.stLastYear, caption: year);
      return (title: year, caption: null);
    case StatsSpan.custom:
      return (title: span(p.start, p.lastDay), caption: l10n.stNDays(p.days));
  }
}

/// 概览卡标题里的范围词(「本月生图」「2026年10月生图」)。
String periodScope(BuildContext context, StatsPeriod p, DateTime now) {
  final cur = StatsPeriod.of(p.span, now);
  if (p.span == StatsSpan.day && p == cur) return context.l10n.rangeToday;
  return periodLabel(context, p, now).title;
}

/// 翻页条:‹ 段名 ›,段名可点(跳到任意一段)。往回翻过就在右边多一颗
/// 「回到本月」,一点回来。段名换的时候顺着翻的方向滑过去。
class PeriodBar extends StatelessWidget {
  const PeriodBar({
    super.key,
    required this.period,
    required this.now,
    required this.direction,
    required this.canBack,
    required this.canForward,
    required this.onShift,
    required this.onPick,
    required this.onReset,
  });

  final StatsPeriod period;
  final DateTime now;

  /// 上一次往哪翻:-1 往前、1 往后、0 原地(换粒度、跳转)。
  final int direction;
  final bool canBack;
  final bool canForward;
  final ValueChanged<int> onShift;
  final VoidCallback onPick;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final reduced = Motion.reduced(context);
    final label = periodLabel(context, period, now);
    final showReset = period.span != StatsSpan.custom && !period.isCurrent(now);
    final cur = StatsPeriod.of(period.span, now);

    Widget arrow(IconData icon, String tip, bool on, int dir) => IconButton(
      tooltip: tip,
      visualDensity: VisualDensity.compact,
      iconSize: 20,
      color: scheme.onSurfaceVariant,
      onPressed: on
          ? () {
              Haptics.selection();
              onShift(dir);
            }
          : null,
      icon: Icon(icon),
    );

    final title = Semantics(
      button: true,
      label: context.l10n.stJumpTo,
      child: InkWell(
        onTap: onPick,
        borderRadius: Corners.all(Corners.full),
        child: SizedBox(
          height: 36,
          child: ClipRect(
            child: AnimatedSwitcher(
              duration: reduced ? Duration.zero : Motion.medium,
              switchInCurve: Motion.emphasized,
              switchOutCurve: Motion.standard,
              transitionBuilder: (child, anim) {
                // 新的从翻去的方向进来,旧的往反方向退
                final incoming = child.key == ValueKey(period);
                final dx = direction == 0
                    ? 0.0
                    : (incoming ? direction : -direction) * .35;
                return FadeTransition(
                  opacity: anim,
                  child: SlideTransition(
                    position: Tween(
                      begin: Offset(dx, 0),
                      end: Offset.zero,
                    ).animate(anim),
                    child: child,
                  ),
                );
              },
              child: Row(
                key: ValueKey(period),
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Flexible(
                    child: Text(
                      label.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.texts.titleSmall!.copyWith(
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  if (label.caption case final c?) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        c,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.outline,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 2),
                  Icon(
                    Icons.arrow_drop_down,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return Row(
      children: [
        Expanded(
          child: Container(
            height: 36,
            decoration: BoxDecoration(
              color: context.pageControlFill,
              borderRadius: Corners.all(Corners.full),
            ),
            child: Row(
              children: [
                arrow(Icons.chevron_left, context.l10n.stEarlier, canBack, -1),
                Expanded(child: title),
                arrow(Icons.chevron_right, context.l10n.stLater, canForward, 1),
              ],
            ),
          ),
        ),
        // 「回到本月」:翻走了才长出来,回来就收起
        AnimatedSize(
          duration: reduced ? Duration.zero : Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.centerLeft,
          child: AnimatedSwitcher(
            duration: reduced ? Duration.zero : Motion.fast,
            switchInCurve: Motion.standard,
            switchOutCurve: Motion.standard,
            transitionBuilder: (child, anim) => FadeTransition(
              opacity: anim,
              child: ScaleTransition(
                scale: Tween(begin: .85, end: 1.0).animate(anim),
                child: child,
              ),
            ),
            child: showReset
                ? Padding(
                    key: const ValueKey('reset'),
                    padding: const EdgeInsets.only(left: 8),
                    child: ActionChip(
                      avatar: Icon(
                        Icons.restore,
                        size: 16,
                        color: scheme.primary,
                      ),
                      label: Text(
                        context.l10n.stBackTo(periodScope(context, cur, now)),
                      ),
                      labelStyle: context.texts.labelMedium!.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                      shape: const StadiumBorder(),
                      side: BorderSide.none,
                      backgroundColor: scheme.primary.withValues(alpha: .12),
                      visualDensity: VisualDensity.compact,
                      onPressed: () {
                        Haptics.selection();
                        onReset();
                      },
                    ),
                  )
                : const SizedBox(key: ValueKey('none'), height: 36),
          ),
        ),
      ],
    );
  }
}

/// 点段名跳转:日 / 周用日历挑一天(落在哪段就去哪段),月挑年月,年挑年份,
/// 自选挑起止日期。[floor] 是最早能看到的那天。取消返回 null。
Future<StatsPeriod?> pickStatsPeriod(
  BuildContext context, {
  required StatsSpan span,
  required StatsPeriod current,
  required DateTime floor,
  required DateTime now,
}) async {
  final today = DateTime(now.year, now.month, now.day);
  final first = floor.isAfter(today) ? today : floor;
  DateTime clamp(DateTime d) =>
      d.isBefore(first) ? first : (d.isAfter(today) ? today : d);

  switch (span) {
    case StatsSpan.day:
    case StatsSpan.week:
      final day = await showDatePicker(
        context: context,
        firstDate: first,
        lastDate: today,
        initialDate: clamp(current.isCurrent(now) ? today : current.lastDay),
        helpText: span == StatsSpan.week
            ? context.l10n.stPickWeek
            : context.l10n.selectDate,
        cancelText: context.l10n.cancel,
        confirmText: context.l10n.applyLabel,
        fieldLabelText: context.l10n.dateLabel,
        fieldHintText: context.l10n.dateFieldHint,
      );
      return day == null ? null : StatsPeriod.of(span, day);
    case StatsSpan.month:
    case StatsSpan.year:
      return showAppSheet<StatsPeriod>(
        context: context,
        showDragHandle: true,
        builder: (_) => _MonthYearSheet(
          span: span,
          current: current,
          first: first,
          today: today,
        ),
      );
    case StatsSpan.custom:
      final init = current.span == StatsSpan.custom
          ? DateTimeRange(
              start: clamp(current.start),
              end: clamp(current.lastDay),
            )
          : DateTimeRange(start: clamp(addDays(today, -29)), end: today);
      final range = await showAppDialog<DateTimeRange>(
        context: context,
        builder: (_) => GalleryRangePicker(
          firstDate: first,
          lastDate: today,
          currentDate: today,
          initialRange: init,
        ),
      );
      return range == null ? null : StatsPeriod.custom(range.start, range.end);
  }
}

/// 挑月份(年份可左右翻)或年份的底部弹层。最早到 [first] 那个月 / 年,
/// 最晚到这个月 / 今年;当前看的那格高亮。
class _MonthYearSheet extends StatefulWidget {
  const _MonthYearSheet({
    required this.span,
    required this.current,
    required this.first,
    required this.today,
  });

  final StatsSpan span;
  final StatsPeriod current;
  final DateTime first;
  final DateTime today;

  @override
  State<_MonthYearSheet> createState() => _MonthYearSheetState();
}

class _MonthYearSheetState extends State<_MonthYearSheet> {
  late int _year = widget.current.start.year;
  int _dir = 0;

  bool get _months => widget.span == StatsSpan.month;

  @override
  Widget build(BuildContext context) {
    final ml = MaterialLocalizations.of(context);
    final reduced = Motion.reduced(context);
    final first = widget.first, today = widget.today;

    Widget cell(String text, bool selected, bool enabled, VoidCallback onTap) =>
        _Cell(text: text, selected: selected, enabled: enabled, onTap: onTap);

    final Widget grid;
    if (_months) {
      final cur = widget.current;
      grid = AnimatedSwitcher(
        duration: reduced ? Duration.zero : Motion.medium,
        switchInCurve: Motion.emphasized,
        switchOutCurve: Motion.standard,
        transitionBuilder: (child, anim) {
          final incoming = child.key == ValueKey(_year);
          final dx = (incoming ? _dir : -_dir) * .25;
          return FadeTransition(
            opacity: anim,
            child: SlideTransition(
              position: Tween(
                begin: Offset(dx, 0),
                end: Offset.zero,
              ).animate(anim),
              child: child,
            ),
          );
        },
        child: GridView.count(
          key: ValueKey(_year),
          crossAxisCount: 4,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 8,
          crossAxisSpacing: 8,
          childAspectRatio: 2.1,
          children: [
            for (var m = 1; m <= 12; m++)
              () {
                final d = DateTime(_year, m);
                final on =
                    !d.isAfter(today) && DateTime(_year, m + 1).isAfter(first);
                return cell(
                  context.l10n.stMonthShort('$m'),
                  cur.start == d,
                  on,
                  () => Navigator.pop(
                    context,
                    StatsPeriod.of(StatsSpan.month, d),
                  ),
                );
              }(),
          ],
        ),
      );
    } else {
      grid = GridView.count(
        crossAxisCount: 4,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
        childAspectRatio: 2.1,
        children: [
          for (var y = today.year; y >= first.year; y--)
            cell(
              ml.formatYear(DateTime(y)),
              widget.current.start.year == y,
              true,
              () => Navigator.pop(
                context,
                StatsPeriod.of(StatsSpan.year, DateTime(y)),
              ),
            ),
        ],
      );
    }

    void flip(int d) => setState(() {
      _dir = d;
      _year += d;
      Haptics.selection();
    });

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    _months
                        ? context.l10n.stPickMonth
                        : context.l10n.stPickYear,
                    style: context.texts.titleMedium!.emphasized,
                  ),
                ),
                if (_months) ...[
                  IconButton(
                    tooltip: context.l10n.stEarlier,
                    onPressed: _year > first.year ? () => flip(-1) : null,
                    icon: const Icon(Icons.chevron_left),
                  ),
                  SizedBox(
                    width: 72,
                    child: Text(
                      ml.formatYear(DateTime(_year)),
                      textAlign: TextAlign.center,
                      style: context.texts.titleSmall!.copyWith(
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: context.l10n.stLater,
                    onPressed: _year < today.year ? () => flip(1) : null,
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 12),
            ClipRect(child: grid),
          ],
        ),
      ),
    );
  }
}

/// 月份 / 年份格:胶囊,选中的实心主色;不能选的淡掉。
class _Cell extends StatelessWidget {
  const _Cell({
    required this.text,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final String text;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final fg = selected
        ? scheme.onPrimary
        : (enabled
              ? scheme.onSurface
              : scheme.onSurface.withValues(alpha: .32));
    return Material(
      color: selected ? scheme.primary : context.pageControlFill,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? onTap : null,
        child: Center(
          child: Text(
            text,
            maxLines: 1,
            style: context.texts.labelLarge!.copyWith(
              color: fg,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }
}
