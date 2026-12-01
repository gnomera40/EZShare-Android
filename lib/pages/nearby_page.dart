import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../services/lan_presence.dart';
import '../services/background_nearby.dart';
import 'receive_page.dart';
import 'send_page.dart';

class NearbyPage extends StatelessWidget {
  const NearbyPage({super.key});

  Future<void> _pair(BuildContext context, LanPeer peer) async {
    final code = await showDialog<String>(
      context: context,
      builder: (_) => _PairDialog(peer: peer),
    );
    if (code == null || !context.mounted) return;
    try {
      await LanPresence.instance.pair(peer.id, code);
      if (context.mounted) {
        _message(context, 'Paired with ${peer.name}');
      }
    } catch (error) {
      if (!context.mounted) return;
      final response = error is DioException ? error.response?.data : null;
      _message(
        context,
        response is String && response.isNotEmpty
            ? response
            : 'Could not pair with ${peer.name}',
      );
    }
  }

  void _message(BuildContext context, String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _forget(BuildContext context, String id) async {
    try {
      await LanPresence.instance.forget(id);
    } catch (_) {
      if (context.mounted) _message(context, 'Could not forget this device');
    }
  }

  @override
  Widget build(BuildContext context) {
    final lan = LanPresence.instance;
    final background = BackgroundNearby.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([lan, background]),
      builder: (context, _) {
        final online = lan.online;
        final offline =
            lan.paired
              ..removeWhere((id, _) => online.any((peer) => peer.id == id));
        return ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Text(
              'Nearby devices',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            const Text('Connect both devices to the same local network.'),
            if (Platform.isAndroid)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Receive in background'),
                subtitle: const Text(
                  'Stay available to paired devices while EZShare is minimized.',
                ),
                value: background.enabled,
                onChanged:
                    background.changing
                        ? null
                        : (value) async {
                          try {
                            await background.setEnabled(value);
                          } catch (_) {
                            if (context.mounted) {
                              _message(
                                context,
                                'Could not change background receiving',
                              );
                            }
                          }
                        },
              ),
            if (Platform.isAndroid && background.enabled)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.battery_saver),
                title: const Text('Allow background activity'),
                subtitle: const Text(
                  'Adjust Android battery settings if this device disappears when minimized.',
                ),
                onTap: () async {
                  final setting = Permission.ignoreBatteryOptimizations;
                  if (await setting.isGranted) {
                    await openAppSettings();
                  } else {
                    await setting.request();
                  }
                },
              ),
            const SizedBox(height: 12),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.folder_open),
              title: const Text('Received files'),
              onTap:
                  () => Navigator.push<void>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const ReceivePage(inboxOnly: true),
                    ),
                  ),
            ),
            if (lan.error case final error?)
              ListTile(
                title: Text(error),
                trailing: TextButton(
                  onPressed: lan.start,
                  child: const Text('Retry'),
                ),
              )
            else if (lan.pairingCode case final code?)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.pin),
                title: SelectableText(
                  code,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                subtitle: const Text(
                  'Enter this code on the other device within 2 minutes.',
                ),
              )
            else
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: lan.running ? lan.enablePairing : null,
                  icon: const Icon(Icons.pin),
                  label: const Text('Show my pairing code'),
                ),
              ),
            const Divider(height: 32),
            if (online.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('No devices found on this network yet.'),
              ),
            for (final peer in online)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.devices),
                title: Text(peer.name),
                subtitle: Text(
                  '${lan.isPaired(peer.id) ? 'Paired · ' : ''}Online · ${peer.address.host}',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (lan.isPaired(peer.id)) ...[
                      FilledButton(
                        onPressed:
                            () => Navigator.push<void>(
                              context,
                              MaterialPageRoute(
                                builder: (_) => SendPage(nearbyPeer: peer),
                              ),
                            ),
                        child: const Text('Send'),
                      ),
                      PopupMenuButton<String>(
                        onSelected: (action) {
                          if (action == 'pair') {
                            _pair(context, peer);
                          } else {
                            _forget(context, peer.id);
                          }
                        },
                        itemBuilder:
                            (_) => const [
                              PopupMenuItem(
                                value: 'pair',
                                child: Text('Pair again'),
                              ),
                              PopupMenuItem(
                                value: 'forget',
                                child: Text('Forget device'),
                              ),
                            ],
                      ),
                    ] else
                      OutlinedButton(
                        onPressed: () => _pair(context, peer),
                        child: const Text('Pair'),
                      ),
                  ],
                ),
              ),
            for (final entry in offline.entries)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.devices),
                title: Text(entry.value),
                subtitle: const Text('Paired · Offline'),
                trailing: IconButton(
                  tooltip: 'Forget device',
                  onPressed: () => _forget(context, entry.key),
                  icon: const Icon(Icons.link_off),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _PairDialog extends StatefulWidget {
  const _PairDialog({required this.peer});

  final LanPeer peer;

  @override
  State<_PairDialog> createState() => _PairDialogState();
}

class _PairDialogState extends State<_PairDialog> {
  String _code = '';

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Pair with ${widget.peer.name}'),
      content: TextField(
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        maxLength: 6,
        decoration: const InputDecoration(
          labelText: 'Pairing code',
          helperText: 'Tap Show my pairing code on the other device.',
          helperMaxLines: 2,
        ),
        onChanged: (value) => setState(() => _code = value),
        onSubmitted: (_) {
          if (_code.length == 6) Navigator.pop(context, _code);
        },
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed:
              _code.length == 6 ? () => Navigator.pop(context, _code) : null,
          child: const Text('Pair'),
        ),
      ],
    );
  }
}
