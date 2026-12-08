import 'dart:async';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';

import 'state.dart';
import 'widgets.dart';

/// Search shows once the list is this long, design.md §3.5.
const tailscaleSearchThreshold = 8;

/// Below this the 系统 column goes first; 归属 then gives up width.
const _systemMinWidth = 600.0;
const _columnGap = 12.0;
const _copyWidth = 40.0;
const _copyGap = 6.0;
const _copyGlyph = 14.0;
const _copyTarget = 24.0;

/// The 6 runs from the text to the glyph, not to the wider tap target.
const _copySpacing = _copyGap - (_copyTarget - _copyGlyph) / 2;
const _copiedFor = Duration(milliseconds: 1200);

/// How far the address column grows past the freed width to fit names.
const _addressMaxShare = 0.36;

/// Below this content width the header stacks into title, owners and caption.
const _compactMaxWidth = 720.0;
const _compactSearchMinWidth = 160.0;
const _compactSearchMaxWidth = 220.0;
const _chipSpacing = 6.0;
const _infoButtonWidth = 28.0;

var _loggedMissingOwners = 0;

/// One width definition for the header and every row, so they never drift
/// apart (user msg 1965). The address column also takes the width the old
/// status and copy columns held.
class _TableLayout {
  const _TableLayout({
    required this.showSystem,
    required this.addressWidth,
    this.pingWidth = 0,
    this.stacked = false,
  });

  final bool showSystem;
  final double addressWidth;

  /// The column of the latency test right of the name, 0 without tests.
  final double pingWidth;

  /// Each device as lines of its own, when the columns would not fit.
  final bool stacked;
}

/// The least the columns of a row take before the table stacks instead.
const _nameMinWidth = 96.0;
const _ownerMinWidth = 80.0;
const _avatarWidth = 40.0;

double _textWidth(BuildContext context, String text, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: 1,
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final width = painter.width.ceilToDouble();
  painter.dispose();
  return width;
}

class _TableRow extends StatelessWidget {
  const _TableRow({
    required this.layout,
    required this.name,
    required this.address,
    required this.owner,
    required this.system,
    this.ping,
    this.minHeight = 52,
    this.padding = EdgeInsets.zero,
  });

  final Widget? ping;
  final EdgeInsets padding;
  final _TableLayout layout;
  final Widget name;
  final Widget address;
  final Widget owner;
  final Widget system;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: Padding(
        padding: padding,
        child: Row(
          spacing: _columnGap,
          children: [
            Expanded(flex: 200, child: name),
            if (layout.pingWidth > 0)
              SizedBox(
                width: layout.pingWidth,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: ping,
                ),
              ),
            SizedBox(width: layout.addressWidth, child: address),
            Expanded(flex: 160, child: owner),
            if (layout.showSystem) Expanded(flex: 80, child: system),
          ],
        ),
      ),
    );
  }
}

typedef TailscaleConflict = ({String tag, TailscaleRouteTarget target});

/// The conflict of [peer]: 地址冲突 while one of its addresses awaits a
/// choice, 归属冲突 while its name does.
TailscaleConflict? tailscaleConflictOf(
  BuildContext context,
  TailscaleRoutes routes,
  TailscalePeer peer,
) {
  final appLocalizations = context.appLocalizations;
  final dnsName = peer.dnsName.endsWith('.')
      ? peer.dnsName.substring(0, peer.dnsName.length - 1)
      : peer.dnsName;
  for (final target in routes.pending) {
    final value = target.target.value;
    if (target.target.kind == tailscaleTargetIp &&
        peer.addresses.any((address) => address.split('/').first == value)) {
      return (tag: appLocalizations.tsAddressConflict, target: target.target);
    }
    if (target.target.kind != tailscaleTargetIp &&
        dnsName.isNotEmpty &&
        dnsName.toLowerCase() == value.toLowerCase()) {
      return (tag: appLocalizations.tsRoutingConflict, target: target.target);
    }
  }
  return null;
}

/// The owner filter's label for a group: real names, with the account when
/// two groups share a name, so users are never merged by name.
String tailscaleOwnerLabel(
  BuildContext context,
  TailscaleOwner owner, {
  Set<String> sharedNames = const {},
}) {
  final appLocalizations = context.appLocalizations;
  return switch (owner) {
    TailscaleOwnerMe() => appLocalizations.tsOwnerMine,
    TailscaleOwnerUser(:final user) => () {
      final name = user.displayName.takeFirstValid([user.loginName]);
      if (name.isEmpty) {
        return appLocalizations.tsOwnerUnknown;
      }
      return sharedNames.contains(name) && user.loginName.isNotEmpty
          ? '$name（${user.loginName}）'
          : name;
    }(),
    TailscaleOwnerTags(:final tags) => tags.join(', '),
    TailscaleOwnerUnknown() => appLocalizations.tsOwnerUnknown,
  };
}

class TailscaleDeviceSection extends StatelessWidget {
  const TailscaleDeviceSection({
    super.key,
    required this.status,
    required this.readFailed,
    required this.reading,
    required this.ownerKey,
    required this.query,
    required this.onOwnerChanged,
    required this.onQueryChanged,
    required this.searchController,
    required this.onRefresh,
    required this.onCopy,
    this.onCopyName,
    this.conflictOf,
    this.onAssign,
    this.pingOf,
    this.onPing,
  });

  final TailscalePeerPing? Function(TailscalePeer peer)? pingOf;

  /// Null where the rows offer no test.
  final ValueChanged<TailscalePeer>? onPing;

  /// The conflict of a device, when its routing has one.
  final TailscaleConflict? Function(TailscalePeer peer)? conflictOf;
  final ValueChanged<TailscaleRouteTarget>? onAssign;
  final TailscaleStatus? status;
  final bool readFailed;
  final bool reading;
  final String? ownerKey;
  final String query;
  final ValueChanged<String?> onOwnerChanged;
  final ValueChanged<String> onQueryChanged;
  final TextEditingController searchController;
  final VoidCallback onRefresh;
  final ValueChanged<String> onCopy;

  /// Copies a MagicDNS name; [onCopy] when null.
  final ValueChanged<String>? onCopyName;

  void _logMissingOwners(TailscaleStatus status) {
    final missing = tailscaleMissingOwnerCount(status);
    if (missing == _loggedMissingOwners) {
      return;
    }
    _loggedMissingOwners = missing;
    if (missing > 0) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => commonPrint.log(
          'tailscale devices: $missing owner ids not in the status user list',
          logLevel: LogLevel.debug,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final status = this.status;
    final devices = status == null
        ? const <TailscaleDevice>[]
        : tailscaleDevicesOf(status);
    if (status != null) {
      _logMissingOwners(status);
    }
    final groups = tailscaleOwnerGroupsOf(devices);
    final showFilter = groups.length >= 2;
    final ownerKey =
        showFilter && groups.any((g) => g.owner.filterKey == this.ownerKey)
        ? this.ownerKey
        : null;
    final shown = filterTailscaleDevices(
      devices,
      ownerKey: ownerKey,
      query: query,
    );
    final showSearch = devices.length >= tailscaleSearchThreshold;
    final names = <String, int>{};
    for (final group in groups) {
      if (group.owner case TailscaleOwnerUser(:final user)) {
        final name = user.displayName.takeFirstValid([user.loginName]);
        names[name] = (names[name] ?? 0) + 1;
      }
    }
    final sharedNames = {
      for (final entry in names.entries)
        if (entry.value > 1) entry.key,
    };
    final choices = [
      _OwnerChoice(
        key: null,
        label: '${appLocalizations.tsOwnerAll} ${devices.length}',
      ),
      for (final group in groups)
        _OwnerChoice(
          key: group.owner.filterKey,
          label:
              '${tailscaleOwnerLabel(context, group.owner, sharedNames: sharedNames)} ${group.count}',
          tooltip: switch (group.owner) {
            TailscaleOwnerMe(:final user) ||
            TailscaleOwnerUser(:final user) => tailscaleUserDescription(user),
            _ => '',
          },
        ),
    ];
    Widget chipOf(_OwnerChoice choice) {
      final chip = Chip(
        label: choice.label,
        selected: ownerKey == choice.key,
        onPressed: () => onOwnerChanged(choice.key),
      );
      return choice.tooltip.isEmpty
          ? chip
          : Tooltip(message: choice.tooltip, child: chip);
    }

    final filtered = ownerKey != null || query.trim().isNotEmpty;
    final titleStyle = AppTextStyle.title3.of(context, emphasized: true);
    final title = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        Text(appLocalizations.tsDevices, style: titleStyle),
        InfoButton(paragraphs: [appLocalizations.tsDevicesScope]),
      ],
    );
    final countLine = filtered && devices.isNotEmpty
        ? Text(
            appLocalizations.tsDevicesFiltered(shown.length, devices.length),
            style: AppTextStyle.caption1
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          )
        : null;
    final header = Wrap(
      spacing: 12,
      runSpacing: 10,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        title,
        if (showFilter)
          Semantics(
            label: appLocalizations.tsOwnerFilter,
            container: true,
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [for (final choice in choices) chipOf(choice)],
            ),
          ),
      ],
    );
    final Widget body;
    if (status == null && readFailed) {
      body = TailscaleBanner(
        level: TailscaleBannerLevel.error,
        text: appLocalizations.tsDevicesFailed,
        actionLabel: appLocalizations.tsRefreshDevices,
        onAction: reading ? null : onRefresh,
      );
    } else if (devices.isEmpty) {
      body = _Empty(
        title: appLocalizations.tsDevicesEmpty,
        description: appLocalizations.tsDevicesEmptyTip,
      );
    } else if (shown.isEmpty) {
      body = ownerKey != null
          ? _Empty(
              title: query.trim().isEmpty
                  ? appLocalizations.tsOwnerFilterEmpty
                  : appLocalizations.tsFilterEmpty,
              actionLabel: appLocalizations.tsClearOwnerFilter,
              onAction: () => onOwnerChanged(null),
            )
          : _Empty(title: appLocalizations.tsSearchEmpty);
    } else {
      final network = status?.tailnet?.name ?? '';
      body = _Table(
        devices: shown,
        magicDns: status?.tailnet?.magicDnsEnabled ?? false,
        network: network.isEmpty ? null : network,
        onCopy: onCopy,
        onCopyName: onCopyName ?? onCopy,
        conflictOf: conflictOf,
        onAssign: onAssign,
        pingOf: pingOf,
        onPing: onPing,
      );
    }
    final staleBanner = status != null && readFailed
        ? TailscaleBanner(
            level: TailscaleBannerLevel.warn,
            text: appLocalizations.tsDevicesStale,
            actionLabel: appLocalizations.tsRefreshDevices,
            onAction: reading ? null : onRefresh,
          )
        : null;
    final wide = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 12,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 16,
          children: [
            Expanded(child: header),
            if (showSearch)
              SizedBox(
                width: 220,
                child: SearchField(
                  controller: searchController,
                  height: 34,
                  fill: DashboardColors.of(context).card,
                  style: AppTextStyle.footnote.of(context),
                  hintText: appLocalizations.tsSearchHint,
                  onChanged: onQueryChanged,
                ),
              ),
          ],
        ),
        ?staleBanner,
        ?countLine,
        TailscaleCard(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
          child: body,
        ),
      ],
    );
    Widget compactOf(double width) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          spacing: 16,
          children: [
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: title,
              ),
            ),
            if (showSearch)
              SizedBox(
                width:
                    (width -
                            16 -
                            4 -
                            _infoButtonWidth -
                            _textWidth(
                              context,
                              appLocalizations.tsDevices,
                              titleStyle,
                            ))
                        .clamp(_compactSearchMinWidth, _compactSearchMaxWidth),
                child: SearchField(
                  controller: searchController,
                  height: 32,
                  fill: DashboardColors.of(context).card,
                  style: AppTextStyle.footnote.of(context),
                  hintText: appLocalizations.tsSearchHint,
                  onChanged: onQueryChanged,
                ),
              ),
          ],
        ),
        if (showFilter) ...[
          const SizedBox(height: 10),
          Semantics(
            label: appLocalizations.tsOwnerFilter,
            container: true,
            child: _OwnerStrip(
              choices: choices,
              pinned: groups.first.owner is TailscaleOwnerMe ? 2 : 1,
              selected: ownerKey,
              chipOf: chipOf,
              onSelected: onOwnerChanged,
            ),
          ),
        ],
        if (countLine != null) ...[const SizedBox(height: 8), countLine],
        if (staleBanner != null) ...[const SizedBox(height: 12), staleBanner],
        const SizedBox(height: 12),
        TailscaleCard(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
          child: body,
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) => constraints.maxWidth < _compactMaxWidth
          ? PopupBounds(child: compactOf(constraints.maxWidth))
          : wide,
    );
  }
}

class _OwnerChoice {
  const _OwnerChoice({
    required this.key,
    required this.label,
    this.tooltip = '',
  });

  final String? key;
  final String label;
  final String tooltip;
}

const _chipPadding = EdgeInsets.symmetric(horizontal: 16);
const _moreChipPadding = EdgeInsets.only(left: 16, right: 12);
const _moreGlyphSize = 16.0;
const _moreGap = 6.0;

/// The owner chips on one line: 全部 and 我的, then the owners that fit and a
/// "+N" chip for the rest. A chosen owner from the rest takes the last slot,
/// as the proxies page brings its current group into view, and stays checked
/// in the menu.
class _OwnerStrip extends StatelessWidget {
  const _OwnerStrip({
    required this.choices,
    required this.pinned,
    required this.selected,
    required this.chipOf,
    required this.onSelected,
  });

  final List<_OwnerChoice> choices;
  final int pinned;
  final String? selected;
  final Widget Function(_OwnerChoice choice) chipOf;
  final ValueChanged<String?> onSelected;

  double _widthOf(BuildContext context, String label, EdgeInsets padding) {
    final style = AppTextStyle.subheadline.of(context, emphasized: true);
    return math.max(
      Card.minimumOf(context).minWidth,
      _textWidth(context, label, style) +
          Card.paddingOf(context, padding).horizontal,
    );
  }

  double _moreWidthOf(BuildContext context, int count) =>
      _widthOf(context, '+$count', _moreChipPadding) +
      _moreGap +
      _moreGlyphSize;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final widths = [
          for (final choice in choices)
            _widthOf(context, choice.label, _chipPadding),
        ];
        final others = choices.length - pinned;
        final chosen = choices.indexWhere(
          (choice) => selected != null && choice.key == selected,
        );
        List<int> visibleFor(int shownOthers) {
          final visible = [for (var i = 0; i < pinned + shownOthers; i++) i];
          if (shownOthers > 0 && chosen >= pinned + shownOthers) {
            visible.last = chosen;
          }
          return visible;
        }

        double spanOf(List<int> visible) {
          final hidden = choices.length - visible.length;
          final items = visible.length + (hidden > 0 ? 1 : 0);
          return visible.map((i) => widths[i]).sum +
              (hidden > 0 ? _moreWidthOf(context, hidden) : 0) +
              _chipSpacing * (items - 1);
        }

        final least = chosen >= pinned ? 1 : 0;
        var shownOthers = others;
        while (shownOthers > least &&
            spanOf(visibleFor(shownOthers)) > constraints.maxWidth) {
          shownOthers--;
        }
        final visible = visibleFor(shownOthers);
        final fits = spanOf(visible) <= constraints.maxWidth;
        final swapped = chosen >= pinned + shownOthers;
        final hidden = [
          for (var i = 0; i < choices.length; i++)
            if (!visible.contains(i)) choices[i],
        ];
        final menu = [
          for (var i = 0; i < choices.length; i++)
            if (!visible.contains(i) || (swapped && i == chosen)) choices[i],
        ];
        return Row(
          spacing: _chipSpacing,
          children: [
            for (final i in visible)
              if (!fits && i == visible.last)
                Flexible(child: chipOf(choices[i]))
              else
                chipOf(choices[i]),
            if (hidden.isNotEmpty)
              PopupAnchor(
                placement: PopupPlacement.belowAnchorStart,
                targetBuilder: (open) => Tooltip(
                  message: context.appLocalizations.tsOwnerFilter,
                  child: _MoreOwnersChip(count: hidden.length, onPressed: open),
                ),
                popupBuilder: (_) => PopupMenu(
                  maxVisibleItems: 7,
                  items: [
                    for (final choice in menu)
                      PopupMenuItem(
                        label: choice.label,
                        checked: choice.key == selected,
                        onPressed: () => onSelected(choice.key),
                      ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

class _MoreOwnersChip extends StatelessWidget {
  const _MoreOwnersChip({required this.count, required this.onPressed});

  final int count;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return SizedBox(
      height: TonalButtonSize.section.button,
      child: Card(
        shape: AppShape.full,
        padding: _moreChipPadding,
        onPressed: onPressed,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: _moreGap,
          children: [
            Text(
              '+$count',
              maxLines: 1,
              style: AppTextStyle.subheadline
                  .of(context, emphasized: true)
                  .copyWith(color: colorScheme.onSurface),
            ),
            GlyphIcon(
              AppGlyphs.chevronDown,
              size: _moreGlyphSize,
              color: colorScheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({
    required this.title,
    this.description,
    this.actionLabel,
    this.onAction,
  });

  final String title;
  final String? description;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final description = this.description;
    final actionLabel = this.actionLabel;
    return Padding(
      padding: const EdgeInsets.all(26),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            Text(
              title,
              textAlign: TextAlign.center,
              style: AppTextStyle.headline.of(context),
            ),
            if (description != null)
              Text(
                description,
                textAlign: TextAlign.center,
                style: AppTextStyle.footnote
                    .of(context)
                    .copyWith(color: context.colorScheme.onSurfaceVariant),
              ),
            if (actionLabel != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: TonalButton(label: actionLabel, onPressed: onAction),
              ),
          ],
        ),
      ),
    );
  }
}

class _Table extends StatelessWidget {
  const _Table({
    required this.devices,
    required this.magicDns,
    required this.network,
    required this.onCopy,
    required this.onCopyName,
    this.conflictOf,
    this.onAssign,
    this.pingOf,
    this.onPing,
  });

  final TailscaleConflict? Function(TailscalePeer peer)? conflictOf;
  final ValueChanged<TailscaleRouteTarget>? onAssign;
  final TailscalePeerPing? Function(TailscalePeer peer)? pingOf;
  final ValueChanged<TailscalePeer>? onPing;
  final List<TailscaleDevice> devices;
  final bool magicDns;

  /// The 所在网络 the device card shows, for owners the status leaves out.
  final String? network;
  final ValueChanged<String> onCopy;
  final ValueChanged<String> onCopyName;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final headerStyle = AppTextStyle.caption1
        .of(context, emphasized: true)
        .copyWith(color: context.colorScheme.onSurfaceVariant);
    Widget headerCell(String text) => Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: headerStyle,
    );
    final separator = Padding(
      padding: const EdgeInsetsDirectional.only(start: 40),
      child: Container(height: 0.5, color: context.colorScheme.outlineVariant),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final footnote = AppTextStyle.footnote.of(context);
        double widest(TextStyle style, Iterable<String> texts) =>
            texts.map((text) => _textWidth(context, text, style)).max;
        final address = math.max(
          widest(headerStyle, [appLocalizations.tsAddress]),
          widest(footnote.toTabular, [
            appLocalizations.tsAddressMissing,
            for (final device in devices) ?device.address,
          ]),
        );
        final status = math.max(
          widest(headerStyle, [appLocalizations.tsStatus]),
          widest(footnote, [
            appLocalizations.tsOnline,
            appLocalizations.tsOffline,
          ]),
        );
        final names = [
          for (final device in devices)
            ?tailscaleMagicDnsName(device.peer, enabled: magicDns),
        ];
        final named = names.isEmpty
            ? 0.0
            : widest(AppTextStyle.caption2.of(context).toJetBrainsMono, names) +
                  _copySpacing +
                  _copyTarget;
        final freed = address + status + _copyWidth + _columnGap * 2;
        final ping = onPing == null ? 0.0 : _PingButton.size;
        final columns =
            _avatarWidth +
            _nameMinWidth +
            (ping > 0 ? ping + _columnGap : 0) +
            _columnGap +
            freed +
            _columnGap +
            _ownerMinWidth;
        final layout = _TableLayout(
          showSystem: constraints.maxWidth >= _systemMinWidth,
          addressWidth: math.max(
            freed,
            math.min(named, constraints.maxWidth * _addressMaxShare),
          ),
          pingWidth: ping,
          stacked: constraints.maxWidth < columns,
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!layout.stacked)
              _TableRow(
                layout: layout,
                minHeight: 36,
                name: headerCell(appLocalizations.tsDeviceName),
                address: headerCell(appLocalizations.tsAddress),
                owner: headerCell(appLocalizations.tsOwner),
                system: headerCell(appLocalizations.tsSystem),
              ),
            for (final (index, device) in devices.indexed) ...[
              if (index > 0) separator,
              _DeviceRow(
                key: ValueKey(device.peer.id),
                device: device,
                layout: layout,
                dnsName: tailscaleMagicDnsName(device.peer, enabled: magicDns),
                network: network,
                onCopy: onCopy,
                onCopyName: onCopyName,
                conflict: conflictOf?.call(device.peer),
                onAssign: onAssign,
                ping: pingOf?.call(device.peer),
                onPing: onPing,
              ),
            ],
          ],
        );
      },
    );
  }
}

class _DeviceRow extends StatefulWidget {
  const _DeviceRow({
    super.key,
    required this.device,
    required this.layout,
    required this.dnsName,
    required this.network,
    required this.onCopy,
    required this.onCopyName,
    this.conflict,
    this.onAssign,
    this.ping,
    this.onPing,
  });

  final TailscaleConflict? conflict;
  final ValueChanged<TailscaleRouteTarget>? onAssign;
  final TailscalePeerPing? ping;
  final ValueChanged<TailscalePeer>? onPing;
  final TailscaleDevice device;
  final _TableLayout layout;
  final String? dnsName;
  final String? network;
  final ValueChanged<String> onCopy;
  final ValueChanged<String> onCopyName;

  @override
  State<_DeviceRow> createState() => _DeviceRowState();
}

class _DeviceRowState extends State<_DeviceRow> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final device = widget.device;
    final conflict = widget.conflict;
    final peer = device.peer;
    final address = device.address;
    final dnsName = widget.dnsName;
    final online = peer.online;
    final muted = AppTextStyle.footnote
        .of(context)
        .copyWith(color: colorScheme.onSurfaceVariant);
    final name = device.name;
    final onPing = widget.onPing;
    final ping = widget.ping;
    final measured = online && onPing != null;
    final quality = measured
        ? tailscaleConnectionParts(context, peer, ping)
        : null;
    final pingButton = measured
        ? _PingButton(
            ping: ping,
            device: name ?? appLocalizations.tsNameMissing,
            onPressed: () => onPing(peer),
          )
        : null;
    final colors = DashboardColors.of(context);
    final nameStyle = AppTextStyle.subheadline.of(context, emphasized: true);
    final avatar = SizedBox.square(
      dimension: 30,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: colors.tone,
                shape: AppShape.all(8),
              ),
              child: Center(
                child: GlyphIcon(
                  AppGlyphs.devices,
                  size: 16,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
          Positioned(
            right: -2,
            bottom: -2,
            child: Container(
              width: 10,
              height: 10,
              decoration: ShapeDecoration(
                color: online ? colors.online : colorScheme.outline,
                shape: CircleBorder(
                  side: BorderSide(color: colors.card, width: 2),
                ),
              ),
            ),
          ),
        ],
      ),
    );
    // The name keeps the line; the tag goes under it when both don't fit.
    final nameLine = Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          name ?? appLocalizations.tsNameMissing,
          maxLines: widget.layout.stacked ? 3 : 1,
          overflow: TextOverflow.ellipsis,
          style: name == null
              ? muted
              : online
              ? nameStyle
              : nameStyle.copyWith(color: colorScheme.onSurfaceVariant),
        ),
        if (peer.exitNodeOption)
          TailscaleTag(label: appLocalizations.tsExitCapable),
        if (conflict case final conflict?)
          TailscaleTag(label: conflict.tag, warn: true),
      ],
    );
    final qualityLine = quality == null
        ? null
        : Wrap(
            spacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final (index, part) in quality.indexed)
                Text(
                  index == 0 ? part : '· $part',
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: AppTextStyle.footnote
                      .of(context)
                      .toTabular
                      .copyWith(color: colorScheme.onSurfaceVariant),
                ),
            ],
          );
    final nameCell = Row(
      spacing: 10,
      children: [
        avatar,
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 3,
            children: [nameLine, ?qualityLine],
          ),
        ),
      ],
    );
    final showCopy = _hovered || _focused;
    final addressStyle = AppTextStyle.footnote.of(context).toTabular;
    final Widget addressCell = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (address == null)
          Text(
            appLocalizations.tsAddressMissing,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: muted,
          )
        else
          _CopyLine(
            text: address,
            style: online
                ? addressStyle
                : addressStyle.copyWith(color: colorScheme.onSurfaceVariant),
            label: appLocalizations.tsCopyAddress,
            showCopy: showCopy,
            onCopy: () => widget.onCopy(address),
          ),
        if (dnsName != null)
          _CopyLine(
            text: dnsName,
            style: AppTextStyle.caption2
                .of(context)
                .toJetBrainsMono
                .copyWith(color: colorScheme.onSurfaceVariant),
            label: appLocalizations.tsCopyName,
            showCopy: showCopy,
            tooltip: true,
            onCopy: () => widget.onCopyName(dnsName),
          ),
      ],
    );
    final ownerCell = _OwnerCell(device: device, network: widget.network);
    final osCell = Text(
      peer.os.isEmpty
          ? appLocalizations.tsSystemMissing
          : tailscaleSystemName(peer.os),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: muted,
    );
    final onAssign = widget.onAssign;
    return ContextMenuRegion(
      openAtPress: true,
      menuItems: conflict?.target.kind != tailscaleTargetIp || onAssign == null
          ? null
          : [
              PopupMenuItem(
                glyph: AppGlyphs.account,
                label: appLocalizations.tsChooseAccountFor,
                onPressed: () => onAssign(conflict!.target),
              ),
            ],
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onFocusChange: (value) => setState(() => _focused = value),
          child: Semantics(
            container: true,
            label: [
              name ?? appLocalizations.tsNameMissing,
              address ?? appLocalizations.tsAddressMissing,
              online ? appLocalizations.tsOnline : appLocalizations.tsOffline,
              if (measured)
                tailscaleConnectionLine(context, peer, ping, spoken: true),
            ].join('，'),
            child: widget.layout.stacked
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 4,
                      children: [
                        Row(
                          spacing: 10,
                          children: [
                            avatar,
                            Expanded(child: nameLine),
                            Text(
                              online
                                  ? appLocalizations.tsOnline
                                  : appLocalizations.tsOffline,
                              style: muted,
                            ),
                          ],
                        ),
                        for (final line in [
                          addressCell,
                          if (qualityLine != null)
                            Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [qualityLine, ?pingButton],
                            ),
                          ownerCell,
                          osCell,
                        ])
                          Padding(
                            padding: const EdgeInsetsDirectional.only(
                              start: _avatarWidth,
                            ),
                            child: line,
                          ),
                      ],
                    ),
                  )
                : _TableRow(
                    layout: widget.layout,
                    minHeight: dnsName == null ? 52 : 60,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    name: nameCell,
                    ping: pingButton,
                    address: addressCell,
                    owner: ownerCell,
                    system: osCell,
                  ),
          ),
        ),
      ),
    );
  }
}

/// A value cut at its end with its copy button always beside it, shown only
/// while the row is hovered or focused, or just copied.
class _CopyLine extends StatefulWidget {
  const _CopyLine({
    required this.text,
    required this.style,
    required this.label,
    required this.showCopy,
    required this.onCopy,
    this.tooltip = false,
  });

  final String text;
  final TextStyle style;
  final String label;
  final bool showCopy;
  final VoidCallback onCopy;

  /// Whether hovering the text shows it whole.
  final bool tooltip;

  @override
  State<_CopyLine> createState() => _CopyLineState();
}

class _CopyLineState extends State<_CopyLine> {
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _copy() {
    widget.onCopy();
    _timer?.cancel();
    setState(() {
      _timer = Timer(_copiedFor, () {
        if (mounted) {
          setState(() => _timer = null);
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final copied = _timer != null;
    Widget text = Text(
      widget.text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: widget.style,
    );
    if (widget.tooltip) {
      text = Tooltip(message: widget.text, child: text);
    }
    return Row(
      spacing: _copySpacing,
      children: [
        Flexible(child: text),
        Opacity(
          opacity: widget.showCopy || copied ? 1 : 0,
          alwaysIncludeSemantics: true,
          child: SizedBox.square(
            dimension: _copyTarget,
            child: IconButton(
              tooltip: widget.label,
              padding: EdgeInsets.zero,
              style: ButtonStyle.from(
                minimumSize: const Size.square(_copyTarget),
                fixedSize: const Size.square(_copyTarget),
                tapTargetSize: TapTargetSize.shrinkWrap,
              ),
              onPressed: _copy,
              icon: GlyphIcon(
                copied ? AppGlyphs.check : AppGlyphs.copy,
                size: _copyGlyph,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// "我" for the signed-in user by stable ID only, the account kept in the
/// tooltip; other users by their real text; the sharer apart from the owner.
class _OwnerCell extends StatelessWidget {
  const _OwnerCell({required this.device, this.network});

  final TailscaleDevice device;
  final String? network;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final muted = AppTextStyle.footnote
        .of(context)
        .copyWith(color: colorScheme.onSurfaceVariant);
    final owner = device.owner;
    final Widget main;
    String? description;
    switch (owner) {
      case TailscaleOwnerMe(:final user):
        description = tailscaleUserDescription(user);
        main = Row(
          spacing: 6,
          children: [
            TailscaleAvatar(
              name: user.displayName.takeFirstValid([user.loginName]),
              pictureUrl: user.profilePicUrl,
              isMe: true,
              size: 18,
            ),
            Text(
              appLocalizations.tsOwnerMe,
              style: AppTextStyle.footnote.of(context),
            ),
          ],
        );
      case TailscaleOwnerUser(:final user):
        description = tailscaleUserDescription(user);
        final name = tailscaleUserName(user);
        main = Row(
          spacing: 6,
          children: [
            TailscaleAvatar(
              name: user.displayName.takeFirstValid([name]),
              pictureUrl: user.profilePicUrl,
              size: 18,
            ),
            Flexible(
              child: Text(
                name.isEmpty ? appLocalizations.tsOwnerUnknown : name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTextStyle.footnote.of(context),
              ),
            ),
          ],
        );
      case TailscaleOwnerTags(:final tags):
        description = tags.join(', ');
        main = Text(
          description,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppTextStyle.footnote.of(context),
        );
      case TailscaleOwnerUnknown():
        description = network?.trim();
        main = Text(
          description ?? '',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: muted,
        );
    }
    final sharer = device.sharer;
    final shareLine = sharer != null
        ? appLocalizations.tsSharedBy(
            sharer.displayName.takeFirstValid([sharer.loginName]),
          )
        : device.peer.shareeNode
        ? appLocalizations.tsShared
        : null;
    Widget cell = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        main,
        if (shareLine != null)
          Text(
            shareLine,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTextStyle.caption2
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          ),
      ],
    );
    if (description != null && description.isNotEmpty) {
      cell = Tooltip(
        message: description,
        child: Semantics(
          label: owner is TailscaleOwnerUnknown
              ? description
              : '${appLocalizations.tsOwner} $description',
          child: cell,
        ),
      );
    }
    return cell;
  }
}

/// What the row knows of the way to a device: the path and the latency are
/// separate observations, and neither is guessed from the other.
String tailscaleConnectionLine(
  BuildContext context,
  TailscalePeer peer,
  TailscalePeerPing? ping, {
  bool spoken = false,
}) => tailscaleConnectionParts(
  context,
  peer,
  ping,
  spoken: spoken,
).join(spoken ? '，' : ' · ');

List<String> tailscaleConnectionParts(
  BuildContext context,
  TailscalePeer peer,
  TailscalePeerPing? ping, {
  bool spoken = false,
  DateTime? now,
}) {
  final appLocalizations = context.appLocalizations;
  final tested = ping?.result?.path;
  final result = tested != null && peer.path != null && tested != peer.path
      ? null
      : ping?.result;
  final path = tailscalePathOf(
    peer,
    TailscalePeerPing(result: result),
    now: now,
  );
  final region = path == TailscalePath.relay && result?.path == path
      ? result!.derpRegion
      : '';
  final pathText = switch (path) {
    TailscalePath.direct => appLocalizations.tsPathDirect,
    TailscalePath.relay when region.isNotEmpty =>
      appLocalizations.tsPathRelayRegion(region),
    TailscalePath.relay ||
    TailscalePath.peerRelay => appLocalizations.tsPathRelay,
    null => null,
  };
  final latency = switch (result?.outcome) {
    TailscalePingOutcome.ok => () {
      final ms = result!.latencyMs.round();
      if (spoken) {
        return ms < 1
            ? appLocalizations.tsLatencyUnder1Spoken
            : appLocalizations.tsLatencySpoken(ms);
      }
      return '${ms < 1 ? '<1' : ms}\u00A0ms';
    }(),
    TailscalePingOutcome.timeout => appLocalizations.tsPingTimeout,
    TailscalePingOutcome.failed => appLocalizations.tsPingFailed,
    null => null,
  };
  if (pathText == null && latency == null) {
    return [appLocalizations.tsNoConnectionData];
  }
  final age = tailscalePingAgeOf(result, now: now);
  return [
    ?pathText,
    ?latency,
    if (result?.outcome == TailscalePingOutcome.ok && age != null)
      spoken
          ? appLocalizations.tsPingAgeSpoken(age)
          : appLocalizations.tsPingAge(age),
  ];
}

/// The proxies' delay test glyph, with their running and queued marks.
class _PingButton extends StatelessWidget {
  const _PingButton({
    required this.ping,
    required this.device,
    required this.onPressed,
  });

  final TailscalePeerPing? ping;
  final String device;
  final VoidCallback onPressed;

  static const size = 44.0;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final measuring = ping?.measuring ?? false;
    final queued = !measuring && (ping?.queued ?? false);
    final (tooltip, label) = measuring
        ? (appLocalizations.tsPinging, appLocalizations.tsPingingOf(device))
        : queued
        ? (
            appLocalizations.tsPingQueued,
            appLocalizations.tsPingCancelOf(device),
          )
        : (
            ping?.result == null
                ? appLocalizations.tsPing
                : appLocalizations.tsPingAgain,
            appLocalizations.tsPingOf(device),
          );
    return Semantics(
      container: true,
      label: label,
      excludeSemantics: true,
      button: true,
      child: SizedBox.square(
        dimension: size,
        child: IconButton(
          tooltip: tooltip,
          padding: EdgeInsets.zero,
          style: ButtonStyle.from(
            minimumSize: const Size.square(size),
            fixedSize: const Size.square(size),
            tapTargetSize: TapTargetSize.shrinkWrap,
          ),
          onPressed: measuring ? () {} : onPressed,
          icon: measuring
              ? const ActivityIndicator(size: 20)
              : queued
              ? GlyphIcon(
                  AppGlyphs.clock,
                  color: context.colorScheme.onSurfaceVariant,
                )
              : const GlyphIcon(AppGlyphs.bolt),
        ),
      ),
    );
  }
}
