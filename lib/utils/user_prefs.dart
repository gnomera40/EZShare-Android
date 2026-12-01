import 'package:shared_preferences/shared_preferences.dart';



Future<String> loadUserName() async {
  final prefs = await SharedPreferences.getInstance();
  return prefs.getString('username') ?? 'Unknown';
}
