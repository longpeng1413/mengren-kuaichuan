import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

const windowsDeltaManifestName = 'windows-delta.json';

/// Returns the retained files to recheck just before the updater applies.
Future<Map<String, String>> verifyWindowsDelta({
  required Directory staging,
  required Directory installed,
  required String fromVersion,
  required String toVersion,
}) async {
  final manifest = File(p.join(staging.path, windowsDeltaManifestName));
  final decoded = jsonDecode(await manifest.readAsString());
  if (decoded is! Map ||
      decoded['format'] != 1 ||
      decoded['fromVersion'] != fromVersion ||
      decoded['toVersion'] != toVersion ||
      decoded['reused'] is! Map) {
    throw const FormatException('精简包版本与当前安装不匹配');
  }
  final reused = <String, String>{};
  final names = <String>{};
  final invalidComponent = RegExp(r'[\\:*?"<>|\x00-\x1f]|[. ]$');
  final digestFormat = RegExp(r'^[0-9a-f]{64}$');
  for (final entry in (decoded['reused'] as Map).entries) {
    final name = entry.key;
    final digest = entry.value;
    if (name is! String ||
        digest is! String ||
        !digestFormat.hasMatch(digest) ||
        !names.add(name.toLowerCase())) {
      throw const FormatException('精简包文件清单无效');
    }
    final parts = name.split('/');
    if (parts.any((part) => part.isEmpty || invalidComponent.hasMatch(part)) ||
        name.toLowerCase() == windowsDeltaManifestName) {
      throw const FormatException('精简包文件路径无效');
    }
    final oldFile = File(p.joinAll([installed.path, ...parts]));
    final newFile = File(p.joinAll([staging.path, ...parts]));
    if (await newFile.exists() ||
        !await oldFile.exists() ||
        (await sha256.bind(oldFile.openRead()).single).toString() != digest) {
      throw const FormatException('缺少可复用的文件，或本机文件已改变');
    }
    reused[name] = digest;
  }
  const runtime = ['flutter_windows.dll', 'data/icudtl.dat'];
  for (final dependency in runtime) {
    if (!names.contains(dependency) &&
        !await File(p.joinAll([staging.path, ...dependency.split('/')]))
            .exists()) {
      throw const FormatException('精简包缺少 Flutter 运行库信息');
    }
  }
  await manifest.delete();
  return reused;
}
