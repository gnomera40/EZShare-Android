import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:ezshare/services/transfer_directory.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'shared_directory_page.dart';
import 'qr_scan_page.dart';

class ConnectPage extends StatefulWidget {
  const ConnectPage({super.key});
  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  final TextEditingController _ipController = TextEditingController();
  List<Map<String, String>> _recentIps = [];

  @override
  void initState() {
    super.initState();
    _loadRecentIps();
  }

  Future<void> _loadRecentIps() async {
    final prefs = await SharedPreferences.getInstance();
    final recentJsonList = prefs.getStringList('recent_ips') ?? [];
    final entries = <Map<String, String>>[];
    for (final item in recentJsonList) {
      try {
        final decoded = jsonDecode(item);
        if (decoded is Map) entries.add(Map<String, String>.from(decoded));
      } on FormatException {
        // Older versions also stored plain addresses in this list.
      } on TypeError {
        // Ignore entries with unexpected values.
      }
    }
    if (mounted) setState(() => _recentIps = entries);
  }

  Future<void> _deleteRecentIp(Map<String, String> entry) async {
    final prefs = await SharedPreferences.getInstance();
    final List<Map<String, String>> recent = List.from(_recentIps);

    recent.removeWhere((e) => e['ip'] == entry['ip']);

    final updatedJsonList = recent.map((e) => jsonEncode(e)).toList();
    await prefs.setStringList('recent_ips', updatedJsonList);

    if (mounted) setState(() => _recentIps = recent);
  }

  bool _connecting = false;

  Future<void> _connectToIp(String address) async {
    if (_connecting) return;
    final link = parseSharingLink(address, defaultPort: 8080);
    if (link == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter a valid sharing link')),
      );
      return;
    }
    setState(() => _connecting = true);
    final client = http.Client();
    try {
      final request = http.Request(
        'GET',
        link.replace(path: '${link.path}/info'),
      )..followRedirects = false;
      final response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) throw const FormatException();
      final data = jsonDecode(response.body);
      final serverName = data['serverName'] as String? ?? 'EZShare';
      if (!mounted) return;
      final entry = {'ip': link.toString(), 'name': serverName};
      final recent =
          [
            entry,
            ..._recentIps.where((e) => e['ip'] != entry['ip']),
          ].take(10).toList();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('recent_ips', recent.map(jsonEncode).toList());
      if (!mounted) return;
      setState(() => _recentIps = recent);
      Navigator.push(
        context,
        MaterialPageRoute(
          builder:
              (_) => SharedDirectoryPage(
                baseUrl: link.toString(),
                serverName: serverName,
              ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not connect. Check the current sharing link.'),
        ),
      );
    } finally {
      client.close();
      if (mounted) setState(() => _connecting = false);
    }
  }

  Future<void> _scanQRCode() async {
    final link = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const QRScanPage()),
    );
    if (mounted && link != null) await _connectToIp(link);
  }

  @override
  void dispose() {
    _ipController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text("Connect"),
        backgroundColor: const Color(0xFF895020),
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(Icons.wifi_tethering, size: 80, color: Color(0xFF895020)),
              const SizedBox(height: 20),
              Text(
                "Paste the sharing link or scan its QR code",
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w500),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 30),
              TextField(
                controller: _ipController,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Sharing link',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.link),
                ),
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed:
                      _connecting
                          ? null
                          : () => _connectToIp(_ipController.text),
                  icon: Icon(Icons.link),
                  label: Text("Connect", style: TextStyle(color: Colors.white)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Color(0xFFed8627),
                    padding: EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    textStyle: TextStyle(fontSize: 16),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _connecting ? null : _scanQRCode,
                  icon: Icon(Icons.qr_code),
                  label: Text("Scan QR"),
                  style: OutlinedButton.styleFrom(
                    padding: EdgeInsets.symmetric(vertical: 14),
                    side: BorderSide(color: Color(0xFF895020)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    foregroundColor: Color(0xFF895020),
                    textStyle: TextStyle(fontSize: 16),
                  ),
                ),
              ),
              const SizedBox(height: 30),
              if (_recentIps.isNotEmpty)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      "Recent Connections",
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 10),
                    ..._recentIps.map(
                      (entry) => ListTile(
                        title: Text(entry['name'] ?? 'Unknown Server'),
                        subtitle: Text(
                          parseSharingLink(
                                entry['ip'] ?? '',
                                defaultPort: 8080,
                              )?.authority ??
                              '',
                        ),
                        trailing: IconButton(
                          icon: Icon(Icons.delete_outline),
                          tooltip: 'Delete',
                          onPressed: () => _deleteRecentIp(entry),
                        ),
                        onTap: () => _connectToIp(entry['ip'] ?? ''),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
