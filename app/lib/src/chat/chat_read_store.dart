import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// When each conversation was last opened, so a chat can mark the messages
/// that arrived since then with a WeChat-style "N 条新消息" bar while still
/// opening at the newest message.
///
/// Only timestamps are stored. A conversation that was never opened counts as
/// fully read, so installing this version does not suddenly show hundreds of
/// unread messages.
class ChatReadStore {
  static const _storageKey = 'chat_last_read_v1';

  Future<Map<String, DateTime>> load() async {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(_storageKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final result = <String, DateTime>{};
      for (final entry in decoded.entries) {
        final key = entry.key;
        final parsed = DateTime.tryParse(entry.value?.toString() ?? '');
        if (key is String && parsed != null) result[key] = parsed;
      }
      return result;
    } on FormatException {
      return {};
    }
  }

  Future<void> save(Map<String, DateTime> values) async {
    final preferences = await SharedPreferences.getInstance();
    final encoded = jsonEncode({
      for (final entry in values.entries)
        entry.key: entry.value.toUtc().toIso8601String(),
    });
    await preferences.setString(_storageKey, encoded);
  }
}
