import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../discovery/discovered_device.dart';

/// The LAN address a peer was last reached at.
///
/// Discovery broadcasts are not always delivered on Wi-Fi: the device falls out
/// of the list for seconds or minutes and comes back later. A user-initiated
/// send must not wait for the next announcement - it can try the address the
/// peer used a moment ago, which is almost always still valid.
class PeerAddress {
  const PeerAddress({
    required this.address,
    required this.port,
    required this.lastSeen,
  });

  final String address;
  final int port;
  final DateTime lastSeen;

  PeerAddress seenAt(DateTime at) =>
      PeerAddress(address: address, port: port, lastSeen: at);

  Map<String, Object?> toJson() => {
    'address': address,
    'port': port,
    'lastSeen': lastSeen.toUtc().toIso8601String(),
  };

  static PeerAddress? tryFromJson(Object? value) {
    if (value is! Map) return null;
    final address = value['address'];
    final port = value['port'];
    final seen = DateTime.tryParse(value['lastSeen']?.toString() ?? '');
    if (address is! String || port is! int || port < 1 || port > 65535) {
      return null;
    }
    return PeerAddress(
      address: address,
      port: port,
      lastSeen: seen ?? DateTime.now(),
    );
  }
}

/// Remembers the last LAN address of every peer so sends and announcements
/// survive discovery gaps. Only addresses are stored, never chat content.
class KnownPeerAddressStore {
  static const _key = 'known_peer_addresses_v1';
  static const maxEntries = 200;

  Future<Map<String, PeerAddress>> load() async {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(_key);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final result = <String, PeerAddress>{};
      for (final entry in decoded.entries) {
        final key = entry.key;
        final parsed = PeerAddress.tryFromJson(entry.value);
        if (key is String && parsed != null) result[key] = parsed;
      }
      return result;
    } on FormatException {
      return {};
    }
  }

  Future<void> save(Map<String, PeerAddress> values) async {
    final entries = values.entries.toList()
      ..sort(
        (left, right) => left.value.lastSeen.compareTo(right.value.lastSeen),
      );
    final kept = entries.length > maxEntries
        ? entries.sublist(entries.length - maxEntries)
        : entries;
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(
      _key,
      jsonEncode({for (final entry in kept) entry.key: entry.value.toJson()}),
    );
  }
}

/// The device to try for a user send: the freshly discovered one, or the
/// address that peer last used. Returns null only when neither is known, so the
/// caller queues the message as before.
DiscoveredDevice? fallbackDeviceForSend({
  required DiscoveredDevice requested,
  required DiscoveredDevice? online,
  required PeerAddress? remembered,
}) {
  if (online != null) return online;
  if (remembered == null) return null;
  return DiscoveredDevice(
    deviceId: requested.deviceId,
    displayName: requested.displayName,
    platform: requested.platform,
    address: InternetAddress(remembered.address),
    transferPort: remembered.port,
    lastSeen: requested.lastSeen,
    connectionMode: DeviceConnectionMode.direct,
  );
}
