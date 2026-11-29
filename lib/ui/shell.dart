import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/adb_device.dart';
import '../providers.dart';
import 'device_visuals.dart';
import '../services/agent/mcp_server.dart';
import 'pages/apps_page.dart';
import 'pages/assistant_page.dart';
import 'pages/devices_page.dart';
import 'pages/files_page.dart';
import 'pages/logcat_page.dart';
import 'pages/screen_page.dart';
import 'pages/settings_page.dart';
import 'pages/shell_page.dart';
import 'pages/wireless_page.dart';

class DroidDeckShell extends ConsumerStatefulWidget {
  const DroidDeckShell({super.key});

  @override
  ConsumerState<DroidDeckShell> createState() => _DroidDeckShellState();
}

class _DroidDeckShellState extends ConsumerState<DroidDeckShell> {
  // Startup tab override for development/screenshot tooling (an index into
  // the base tabs, which never move).
  late String _tab = () {
    final i = int.tryParse(Platform.environment['DROIDDECK_TAB'] ?? '') ?? 0;
    return _sections[(i >= 0 && i < _sections.length) ? i : 0].label;
  }();
  bool _scrcpyHintDismissed = false;

  static const _assistant = (icon: Icons.auto_awesome_outlined, label: 'Assistant');

  static const _sections = [
    (icon: Icons.devices, label: 'Devices'),
    (icon: Icons.subject, label: 'Logcat'),
    (icon: Icons.apps, label: 'Apps'),
    (icon: Icons.folder_outlined, label: 'Files'),
    (icon: Icons.screenshot_monitor, label: 'Screen'),
    (icon: Icons.wifi, label: 'Wireless'),
    (icon: Icons.terminal, label: 'Shell'),
    (icon: Icons.settings_outlined, label: 'Settings'),
  ];

  static const _pages = <String, Widget>{
    'Devices': DevicesPage(),
    'Logcat': LogcatPage(),
    'Apps': AppsPage(),
    'Files': FilesPage(),
    'Screen': ScreenPage(),
    'Wireless': WirelessPage(),
    'Shell': ShellPage(),
    'Assistant': AssistantPage(),
    'Settings': SettingsPage(),
  };

  // IndexedStack wraps each child in an unkeyed Visibility, so plain keys
  // never reach its children; GlobalKeys move a page's state when the
  // Assistant tab appears or disappears before it.
  final _pageKeys = {
    for (final l in _pages.keys) l: GlobalKey(debugLabel: l),
  };

  void _go(String label) => setState(() => _tab = label);

  @override
  Widget build(BuildContext context) {
    final assistantOn =
        ref.watch(aiSettingsProvider.select((s) => s.assistantEnabled));
    // The Assistant tab exists only while the assistant is on, just above
    // Settings.
    final sections = [
      ..._sections.take(_sections.length - 1),
      if (assistantOn) _assistant,
      _sections.last,
    ];
    var index = sections.indexWhere((s) => s.label == _tab);
    if (index < 0) index = 0;
    return Scaffold(
      appBar: AppBar(
        title: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.android),
            SizedBox(width: 10),
            Text('DroidDeck'),
          ],
        ),
        actions: [
          _AgentBridgeChip(onTap: () => _go('Settings')),
          const SizedBox(width: 8),
          const _DeviceSelector(),
          const SizedBox(width: 12),
        ],
      ),
      body: Column(
        children: [
          _toolBanner(),
          Expanded(
            child: Row(
              children: [
                NavigationRail(
                  selectedIndex: index,
                  onDestinationSelected: (i) => _go(sections[i].label),
                  labelType: NavigationRailLabelType.all,
                  destinations: [
                    for (final s in sections)
                      NavigationRailDestination(
                        icon: Icon(s.icon),
                        label: Text(s.label),
                      ),
                  ],
                ),
                const VerticalDivider(width: 1, thickness: 1),
                Expanded(
                  child: IndexedStack(
                    index: index,
                    children: [
                      for (final s in sections)
                        KeyedSubtree(
                            key: _pageKeys[s.label]!, child: _pages[s.label]!),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolBanner() {
    final status = ref.watch(toolStatusProvider);
    final scheme = Theme.of(context).colorScheme;
    return status.when(
      loading: () => const LinearProgressIndicator(minHeight: 2),
      error: (e, _) => _banner(
        color: scheme.errorContainer,
        fg: scheme.onErrorContainer,
        icon: Icons.error_outline,
        text: 'Tool detection failed: $e',
      ),
      data: (s) {
        if (!s.adb.found) {
          return _banner(
            color: scheme.errorContainer,
            fg: scheme.onErrorContainer,
            icon: Icons.error_outline,
            text:
                'adb not found — install Android platform-tools or set its path in Settings.',
            action: TextButton(
              onPressed: () => _go('Settings'),
              child: const Text('Open Settings'),
            ),
          );
        }
        if (!s.scrcpy.found && !_scrcpyHintDismissed) {
          return _banner(
            color: scheme.surfaceContainerHighest,
            fg: scheme.onSurfaceVariant,
            icon: Icons.info_outline,
            text:
                'scrcpy not found — screen mirroring will be unavailable. Install it with:  sudo apt install scrcpy',
            action: IconButton(
              icon: const Icon(Icons.close, size: 18),
              onPressed: () => setState(() => _scrcpyHintDismissed = true),
            ),
          );
        }
        return const SizedBox.shrink();
      },
    );
  }

  Widget _banner({
    required Color color,
    required Color fg,
    required IconData icon,
    required String text,
    Widget? action,
  }) {
    return Material(
      color: color,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Row(
          children: [
            Icon(icon, size: 18, color: fg),
            const SizedBox(width: 12),
            Expanded(child: Text(text, style: TextStyle(color: fg))),
            ?action,
          ],
        ),
      ),
    );
  }
}

/// Global device picker shown in the app bar.
class _DeviceSelector extends ConsumerWidget {
  const _DeviceSelector();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final devices = ref.watch(devicesProvider).value ?? const <AdbDevice>[];
    final selected = ref.watch(selectedSerialProvider);
    final scheme = Theme.of(context).colorScheme;

    if (devices.isEmpty) {
      return Chip(
        avatar: Icon(Icons.phonelink_off,
            size: 16, color: scheme.onSurfaceVariant),
        label: const Text('No devices'),
        visualDensity: VisualDensity.compact,
      );
    }

    final value = devices.any((d) => d.serial == selected) ? selected : null;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: value,
          hint: const Text('Select device'),
          borderRadius: BorderRadius.circular(12),
          items: [
            for (final d in devices)
              DropdownMenuItem(
                value: d.serial,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(stateIcon(d.state),
                        size: 16, color: stateColor(scheme, d.state)),
                    const SizedBox(width: 8),
                    Text(d.displayName),
                    const SizedBox(width: 8),
                    Text(
                      d.serial,
                      style: TextStyle(
                          fontSize: 12, color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
          ],
          onChanged: (v) =>
              ref.read(selectedSerialProvider.notifier).select(v),
        ),
      ),
    );
  }
}

/// App-bar indicator shown while the agent bridge is on, so it is never
/// running unnoticed. Shows the last thing an agent did.
class _AgentBridgeChip extends ConsumerWidget {
  final VoidCallback onTap;
  const _AgentBridgeChip({required this.onTap});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final server = ref.watch(agentBridgeProvider);
    if (server == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: server,
      builder: (context, _) {
        final last = server.activity.isEmpty ? null : server.activity.first;
        final color = server.error != null
            ? scheme.error
            : (server.running ? Colors.greenAccent.shade400 : scheme.outline);
        return Tooltip(
          message: server.error ??
              (last == null
                  ? 'Agent bridge listening on ${'127.0.0.1:${server.port}'}'
                  : 'Last: ${last.tool} ${last.summary}'),
          child: ActionChip(
            key: const ValueKey('agentBridge.chip'),
            avatar: Icon(Icons.hub_outlined, size: 16, color: color),
            label: Text(server.error != null
                ? 'Agent bridge error'
                : (last != null && _recent(last)
                    ? (last.tool == 'connect'
                        ? 'Agent connected'
                        : 'Agent: ${last.tool}')
                    : 'Agent bridge')),
            visualDensity: VisualDensity.compact,
            onPressed: onTap,
          ),
        );
      },
    );
  }

  static bool _recent(AgentActivity a) =>
      DateTime.now().difference(a.at) < const Duration(seconds: 30);
}
