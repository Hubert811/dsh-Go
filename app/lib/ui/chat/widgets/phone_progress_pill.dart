// Fork: in-chat switch for the iOS phone-progress Picture-in-Picture card.
// The pill turns the window on before or while the agent operates the phone;
// with no phone task running nothing floats.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';

class PhoneProgressPill extends StatefulWidget {
  const PhoneProgressPill({super.key});

  @override
  State<PhoneProgressPill> createState() => _PhoneProgressPillState();
}

class _PhoneProgressPillState extends State<PhoneProgressPill> {
  static const _channel = MethodChannel('dsh/phone');
  bool? _enabled;
  bool _busy = false;
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(_refresh()));
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('progressOverlayStatus');
      if (!mounted) return;
      setState(() => _enabled = map != null && map['supported'] != false ? map['enabled'] == true : null);
    } on MissingPluginException {
      if (mounted) setState(() => _enabled = null);
    } on PlatformException {
      // Older native or another platform: no progress card there.
      if (mounted) setState(() => _enabled = null);
    }
  }

  Future<void> _toggle() async {
    final next = !(_enabled ?? false);
    setState(() {
      _enabled = next;
      _busy = true;
    });
    try {
      final map = await _channel.invokeMapMethod<Object?, Object?>('setProgressOverlay', {'enabled': next});
      if (!mounted) return;
      if (map != null) setState(() => _enabled = map['enabled'] == true);
    } on MissingPluginException {
      if (mounted) setState(() => _enabled = null);
    } on PlatformException {
      if (mounted) unawaited(_refresh());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled;
    if (enabled == null) return const SizedBox.shrink();
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final fg = enabled ? theme.colorScheme.onPrimaryContainer : theme.colorScheme.onSurfaceVariant;
    final bg = enabled
        ? theme.colorScheme.primaryContainer
        : Color.alphaBlend(theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.85), theme.colorScheme.surface);
    final side = enabled
        ? theme.colorScheme.primary.withValues(alpha: 0.5)
        : theme.colorScheme.outlineVariant;
    final hint = enabled ? l10n.iosPhoneProgressOnHint : l10n.iosPhoneProgressOffHint;
    return Tooltip(
      message: hint,
      child: Semantics(
        button: true,
        toggled: enabled,
        label: hint,
        excludeSemantics: true,
        child: Material(
          color: bg,
          shape: StadiumBorder(side: BorderSide(color: side, width: 0.5)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: _busy ? null : () { Feel.tick(); unawaited(_toggle()); },
            child: SizedBox(
              height: 34,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(
                    enabled ? Icons.picture_in_picture_alt_rounded : Icons.picture_in_picture_alt_outlined,
                    size: 16,
                    color: fg,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    l10n.iosPhoneProgressPill,
                    maxLines: 1,
                    style: theme.textTheme.labelMedium?.copyWith(color: fg),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
