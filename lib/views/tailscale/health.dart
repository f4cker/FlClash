import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter/widgets.dart';

import 'widgets.dart';

int _rankOf(TailscaleHealthWarning warning) => switch (warning.severity) {
  'high' => 0,
  'medium' => 1,
  _ => 2,
};

/// The warnings of one read, most severe first and each code once.
List<TailscaleHealthWarning> tailscaleHealthOf(TailscaleStatus? status) {
  final node = status?.node;
  if (node == null || !node.healthKnown) {
    return const [];
  }
  final seen = <String>{};
  final warnings = [
    for (final warning in node.healthWarnings)
      if (warning.code.isNotEmpty && seen.add(warning.code)) warning,
  ];
  return warnings..sort((a, b) {
    final rank = _rankOf(a).compareTo(_rankOf(b));
    if (rank != 0) {
      return rank;
    }
    if (a.impactsConnectivity != b.impactsConnectivity) {
      return a.impactsConnectivity ? -1 : 1;
    }
    return a.code.compareTo(b.code);
  });
}

/// Our own wording for the codes we know; the core's text otherwise.
String tailscaleHealthReason(
  BuildContext context,
  TailscaleHealthWarning warning,
) {
  final appLocalizations = context.appLocalizations;
  return switch (warning.code) {
    'network-status' => appLocalizations.tsHealthNetwork,
    'not-in-map-poll' ||
    'mapresponse-timeout' => appLocalizations.tsHealthControl,
    'no-derp-home' ||
    'no-derp-connection' ||
    'derp-timed-out' ||
    'derp-region-error' => appLocalizations.tsHealthRelay,
    'tls-connection-failed' => appLocalizations.tsHealthTls,
    'dns-forward-failing' => appLocalizations.tsHealthDns,
    'magicsock-receive-func-error' => appLocalizations.tsHealthUdp,
    _ when warning.title.isNotEmpty => warning.title,
    _ when warning.text.isNotEmpty => warning.text,
    _ => appLocalizations.tsHealthUnknown,
  };
}

/// The most severe warning, with the others behind 另有 N 项.
class TailscaleHealthBanner extends StatefulWidget {
  const TailscaleHealthBanner({super.key, required this.warnings});

  final List<TailscaleHealthWarning> warnings;

  @override
  State<TailscaleHealthBanner> createState() => _TailscaleHealthBannerState();
}

class _TailscaleHealthBannerState extends State<TailscaleHealthBanner> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final reasons = <String>{
      for (final warning in widget.warnings)
        tailscaleHealthReason(context, warning),
    }.toList();
    final more = reasons.length - 1;
    final shown = _expanded ? reasons : reasons.take(1);
    return Semantics(
      expanded: more > 0 ? _expanded : null,
      child: TailscaleBanner(
        level: TailscaleBannerLevel.warn,
        text: shown.join('\n'),
        actionLabel: more > 0 && !_expanded
            ? appLocalizations.tsHealthMore(more)
            : null,
        actionSemanticLabel: appLocalizations.tsHealthMoreSpoken(more),
        onAction: () => setState(() => _expanded = true),
      ),
    );
  }
}
