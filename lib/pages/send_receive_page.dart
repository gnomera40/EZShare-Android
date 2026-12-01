// lib/pages/send_receive_page.dart
import 'package:ezshare/pages/send_page.dart';
import 'package:flutter/material.dart';
import 'receive_page.dart';

class SendReceivePage extends StatefulWidget {
  const SendReceivePage({super.key});

  @override
  State<SendReceivePage> createState() => _SendReceivePageState();
}

class _SendReceivePageState extends State<SendReceivePage> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: [
          // Fixed top row/header (if you want to add)

          // Centered main content, takes remaining space
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24.0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.swap_horiz,
                      size: 72,
                      color: Color(0xFFed8627),
                    ),
                    const SizedBox(height: 20),
                    const Text(
                      'Send files to nearby devices or receive files here.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 18, color: Colors.white70),
                    ),
                    const SizedBox(height: 40),

                    // Buttons aligned full width
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ElevatedButton.icon(
                          icon: const Icon(Icons.file_upload),
                          label: const Text('Send Files'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFFed8627),
                            foregroundColor: Colors.black,
                            padding: const EdgeInsets.symmetric(
                              vertical: 14,
                              horizontal: 24,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          onPressed: () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => const SendPage(),
                              ),
                            );
                          },
                        ),

                        const SizedBox(height: 10),

                        ElevatedButton.icon(
                          icon: const Icon(Icons.file_download),
                          label: const Text('Receive Files'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFFed8627),
                            foregroundColor: Colors.black,
                            padding: const EdgeInsets.symmetric(
                              vertical: 14,
                              horizontal: 24,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          onPressed: () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => const ReceivePage(),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
