import 'package:flutter/material.dart';

class UserHeader extends StatelessWidget {
  final String username;
  final VoidCallback onSettingsTap;

  const UserHeader({
    super.key,
    required this.username,
    required this.onSettingsTap,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                username,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
          ElevatedButton(
            onPressed: onSettingsTap,
            style: ElevatedButton.styleFrom(
              padding: const EdgeInsets.all(12),
              shape: const CircleBorder(),
              minimumSize: const Size(40, 40),
            ),
            child: const Icon(Icons.settings),
          ),
        ],
      ),
    );
  }
}
