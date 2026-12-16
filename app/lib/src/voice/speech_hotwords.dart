import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// Offline speech recognition model tier.
enum SpeechModelKind {
  qwen3Asr(
    id: 'qwen3_asr',
    title: 'Qwen3-ASR 0.6B（高精度·支持热词）',
    shortLabel: 'Qwen3-ASR 0.6B',
    description: '中英混说更准确，支持注入专有词热词（约 838 MB）',
    folderName: 'qwen3-asr-0.6b-int8-2026-03-25',
    downloadBytes: 878702423,
    supportsHotwords: true,
  ),
  senseVoice(
    id: 'sensevoice',
    title: 'SenseVoice Small（轻量）',
    shortLabel: 'SenseVoice Small',
    description: '体积小、识别快，适合节省手机空间，不支持热词（约 229 MB）',
    folderName: 'sensevoice-int8-2024-07-17',
    downloadBytes: 239233841 + 315894,
    supportsHotwords: false,
  );

  const SpeechModelKind({
    required this.id,
    required this.title,
    required this.shortLabel,
    required this.description,
    required this.folderName,
    required this.downloadBytes,
    required this.supportsHotwords,
  });

  final String id;
  final String title;
  final String shortLabel;
  final String description;
  final String folderName;
  final int downloadBytes;
  final bool supportsHotwords;

  static SpeechModelKind? tryFromId(String? raw) {
    final normalized = (raw ?? '').trim().toLowerCase();
    return switch (normalized) {
      'qwen3_asr' || 'qwen3-asr-0.6b' || 'qwen3-asr' => SpeechModelKind.qwen3Asr,
      'sensevoice' => SpeechModelKind.senseVoice,
      _ => null,
    };
  }

  /// Windows defaults to Qwen3-ASR 0.6B; Android defaults to SenseVoice Small
  /// to save phone storage while letting users switch freely.
  static SpeechModelKind defaultForPlatform({bool? isWindows}) {
    return (isWindows ?? Platform.isWindows)
        ? SpeechModelKind.qwen3Asr
        : SpeechModelKind.senseVoice;
  }
}

final _hanWordRegExp = RegExp(r'^[\u4e00-\u9fff]+$');
final _asciiProperRegExp = RegExp(r'^[A-Za-z0-9_-]+$');
final _asciiUpperRegExp = RegExp(r'[A-Z]');
final _digitsOnlyRegExp = RegExp(r'^\d+$');
final _asciiAlnumRegExp = RegExp(r'^[A-Za-z0-9]$');
const _edgeParticles = {'的', '了', '和', '与', '在', '是', '着', '过'};
const _replacementSeparators = ['=>', '->', '→', '\t', '＝＞', '－＞', '＝>', '=＞'];

String _trimRuleEdgePunct(String text) {
  return text.replaceAll(
    RegExp(r'^[\s。，！？；：、.,!?;:]+|[\s。，！？；：、.,!?;:]+$'),
    '',
  );
}

(String, String)? _splitReplacement(String line) {
  for (final sep in _replacementSeparators) {
    final idx = line.indexOf(sep);
    if (idx <= 0) continue;
    final left = _trimRuleEdgePunct(line.substring(0, idx));
    final right = _trimRuleEdgePunct(line.substring(idx + sep.length));
    if (left.isNotEmpty && right.isNotEmpty) {
      return (left, right);
    }
    return null;
  }
  return null;
}

bool _isHanProperNoun(String word, {required int minLen, required int maxLen}) {
  final len = word.runes.length;
  if (len < minLen || len > maxLen) return false;
  return _hanWordRegExp.hasMatch(word);
}

bool _isAsciiProperNoun(String word) {
  if (word.length < 2 || word.length > 24) return false;
  return _asciiProperRegExp.hasMatch(word) && _asciiUpperRegExp.hasMatch(word);
}

bool _isNoisyHotwordFragment(String word) {
  final runes = word.runes.toList(growable: false);
  if (runes.length <= 4 && runes.isNotEmpty) {
    final first = String.fromCharCode(runes.first);
    final last = String.fromCharCode(runes.last);
    if (_edgeParticles.contains(first) || _edgeParticles.contains(last)) {
      return true;
    }
  }
  return false;
}

/// Parses user-entered hotwords (supports comma/newline separation and
/// `wrong => right` rules).
List<String> parseUserHotwords(String raw) {
  final out = <String>[];
  for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final replacement = _splitReplacement(line);
    if (replacement != null) {
      final right = replacement.$2;
      if (right.isNotEmpty) out.add(right);
      continue;
    }
    for (final piece in line.split(RegExp(r'[,，、;；]+'))) {
      final trimmed = piece.trim();
      if (trimmed.isNotEmpty) out.add(trimmed);
    }
  }
  return out;
}

/// Merges user hotwords (priority) and extra hotwords, deduplicating case-
/// insensitively and enforcing length/count caps.
List<String> prepareHotwords({
  String userHotwords = '',
  List<String> extraHotwords = const [],
  int limit = 40,
  int maxChars = 360,
}) {
  if (limit <= 0 || maxChars <= 0) return const [];
  final candidates = <String>[...parseUserHotwords(userHotwords), ...extraHotwords];
  final out = <String>[];
  final seen = <String>{};
  var totalChars = 0;

  for (final raw in candidates) {
    final cleaned = raw
        .replaceAll(RegExp(r'[\r\n\t,，\x00]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final len = cleaned.runes.length;
    if (len < 2 || len > 24 || _digitsOnlyRegExp.hasMatch(cleaned)) {
      continue;
    }
    final key = cleaned.toLowerCase();
    if (!seen.add(key)) continue;
    if (out.length >= limit || (out.isNotEmpty && totalChars + len > maxChars)) {
      break;
    }
    out.add(cleaned);
    totalChars += len;
  }
  return out;
}

class QingjianHotwordsSnapshot {
  const QingjianHotwordsSnapshot({
    required this.available,
    required this.hotwords,
  });

  final bool available;
  final List<String> hotwords;
}

/// Read-only extractor for Qingjian IME (`%APPDATA%\Qingjian`) user lexicons.
/// Never creates, modifies, or locks any external files.
class QingjianLexiconReader {
  const QingjianLexiconReader({this.directoryOverride});

  final Directory? directoryOverride;

  Directory? _resolveDirectory() {
    final override = directoryOverride;
    if (override != null) return override;
    if (!Platform.isWindows || Platform.environment.containsKey('FLUTTER_TEST')) {
      return null;
    }
    final appData = Platform.environment['APPDATA'];
    if (appData == null || appData.trim().isEmpty) return null;
    return Directory(p.join(appData, 'Qingjian'));
  }

  Future<String?> _readLossy(File file) async {
    try {
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  Future<QingjianHotwordsSnapshot> load({int limit = 40}) async {
    final dir = _resolveDirectory();
    if (dir == null) {
      return const QingjianHotwordsSnapshot(available: false, hotwords: []);
    }
    try {
      if (!await dir.exists()) {
        return const QingjianHotwordsSnapshot(available: false, hotwords: []);
      }
    } catch (_) {
      return const QingjianHotwordsSnapshot(available: false, hotwords: []);
    }

    final collected = <String>[];
    final seen = <String>{};

    void addWord(String raw) {
      if (collected.length >= limit) return;
      final cleaned = raw.replaceAll(RegExp(r'[\r\n\t,，\x00]+'), '').trim();
      final len = cleaned.runes.length;
      if (len < 2 || len > 16 || _digitsOnlyRegExp.hasMatch(cleaned)) return;
      if (_isNoisyHotwordFragment(cleaned)) return;
      if (seen.add(cleaned.toLowerCase())) {
        collected.add(cleaned);
      }
    }

    void extractLexiconText(String text, {bool allowSingleLine = true}) {
      for (final rawLine in text.split(RegExp(r'\r?\n'))) {
        final line = rawLine.trim();
        if (line.isEmpty || line.startsWith('#')) continue;
        final replacement = _splitReplacement(line);
        if (replacement != null) {
          addWord(replacement.$2);
          continue;
        }
        if (!allowSingleLine) continue;
        if (_isHanProperNoun(line, minLen: 2, maxLen: 16) ||
            _isAsciiProperNoun(line)) {
          addWord(line);
        }
      }
    }

    // 1. voice-lexicon.txt
    final voiceLexiconText = await _readLossy(
      File(p.join(dir.path, 'voice-lexicon.txt')),
    );
    if (voiceLexiconText != null) {
      extractLexiconText(voiceLexiconText);
    }

    // 2. voice-learned.tsv (wrong\tright\tcount\tday)
    final voiceLearnedText = await _readLossy(
      File(p.join(dir.path, 'voice-learned.tsv')),
    );
    if (voiceLearnedText != null && collected.length < limit) {
      final rawEntries = <({String wrong, String right, int count, int day})>[];
      for (final rawLine in voiceLearnedText.split(RegExp(r'\r?\n'))) {
        final line = rawLine.trim();
        if (line.isEmpty || line.startsWith('#')) continue;
        final parts = line.split('\t');
        if (parts.length < 3) continue;
        final wrong = parts[0].trim();
        final right = parts[1].trim();
        final count = int.tryParse(parts[2].trim()) ?? 0;
        final day = parts.length >= 4 ? (int.tryParse(parts[3].trim()) ?? 0) : 0;
        if (wrong.isEmpty || right.isEmpty || wrong == right || count <= 0) {
          continue;
        }
        rawEntries.add((wrong: wrong, right: right, count: count, day: day));
      }

      final sanitized = rawEntries.where((entry) {
        final wrongRunes = entry.wrong.runes.toList(growable: false);
        final rightRunes = entry.right.runes.toList(growable: false);
        if (wrongRunes.length <= 1 || rightRunes.length <= 1) return false;
        if (entry.count <= 1 &&
            wrongRunes.length == rightRunes.length &&
            wrongRunes
                .sublist(0, wrongRunes.length - 1)
                .toString() ==
                rightRunes
                    .sublist(0, rightRunes.length - 1)
                    .toString()) {
          return false;
        }
        final hasStrongerReverse = rawEntries.any(
          (other) =>
              other.wrong == entry.right &&
              other.right == entry.wrong &&
              other.count >= entry.count,
        );
        return !hasStrongerReverse;
      }).toList()
        ..sort((a, b) {
          final byCount = b.count.compareTo(a.count);
          if (byCount != 0) return byCount;
          return b.day.compareTo(a.day);
        });

      for (final entry in sanitized) {
        if (!entry.right.contains(RegExp(r'\s'))) {
          addWord(entry.right);
        }
      }
    }

    // 3. phrases.json / phrase-sync-v2.json / phrase-sync.json
    if (collected.length < limit) {
      final hiddenIds = <String>{};
      final hiddenText = await _readLossy(
        File(p.join(dir.path, 'phrase-sync-hidden.json')),
      );
      if (hiddenText != null) {
        try {
          final decoded = jsonDecode(hiddenText);
          if (decoded is List) {
            for (final item in decoded) {
              if (item is String && item.isNotEmpty) hiddenIds.add(item);
            }
          }
        } catch (_) {}
      }

      final voiceGroupTexts = <String>[];
      final otherPhraseTexts = <String>[];

      void collectPhraseMap(Map<String, dynamic> map) {
        if (map['deleted'] == true) return;
        if (map['enabled'] == false) return;
        final id = map['id'];
        if (id is String && hiddenIds.contains(id)) return;
        final text = (map['text'] as String?)?.trim() ?? '';
        if (text.isEmpty) return;
        final group = (map['group'] as String?)?.trim() ?? '';
        final code = (map['code'] as String?)?.trim() ?? '';
        if (group == '语音校准' || code.isEmpty) {
          voiceGroupTexts.add(text);
        } else {
          otherPhraseTexts.add(text);
        }
      }

      for (final fileName in const [
        'phrases.json',
        'phrase-sync-v2.json',
        'phrase-sync.json',
      ]) {
        final raw = await _readLossy(File(p.join(dir.path, fileName)));
        if (raw == null) continue;
        try {
          final decoded = jsonDecode(raw);
          if (decoded is List) {
            for (final item in decoded) {
              if (item is Map<String, dynamic>) {
                collectPhraseMap(item);
              } else if (item is Map) {
                collectPhraseMap(item.cast<String, dynamic>());
              }
            }
          }
        } catch (_) {}
      }

      for (final text in voiceGroupTexts) {
        extractLexiconText(text);
      }
      for (final text in otherPhraseTexts) {
        extractLexiconText(text);
      }
    }

    // 4. user-words.tsv + user.tsv
    if (collected.length < limit) {
      final freqMap = <String, int>{};
      final userFreqText = await _readLossy(File(p.join(dir.path, 'user.tsv')));
      if (userFreqText != null) {
        for (final rawLine in userFreqText.split(RegExp(r'\r?\n'))) {
          final line = rawLine.trim();
          if (line.isEmpty || line.startsWith('#')) continue;
          final parts = line.split('\t');
          if (parts.length < 2) continue;
          final word = parts[0].trim();
          final freq = int.tryParse(parts[1].trim()) ?? 0;
          if (word.isNotEmpty && freq > 0) {
            freqMap[word] = freq;
          }
        }
      }

      final userWordsText = await _readLossy(
        File(p.join(dir.path, 'user-words.tsv')),
      );
      if (userWordsText != null) {
        final ranked = <({String word, int freq})>[];
        for (final rawLine in userWordsText.split(RegExp(r'\r?\n'))) {
          final line = rawLine.trim();
          if (line.isEmpty || line.startsWith('#')) continue;
          final parts = line.split('\t');
          if (parts.isEmpty) continue;
          final word = parts[0].trim();
          if (!_isHanProperNoun(word, minLen: 2, maxLen: 8)) continue;
          if (_isNoisyHotwordFragment(word)) continue;
          ranked.add((word: word, freq: freqMap[word] ?? 0));
        }
        ranked.sort((a, b) {
          final byFreq = b.freq.compareTo(a.freq);
          if (byFreq != 0) return byFreq;
          return a.word.compareTo(b.word);
        });
        for (final item in ranked) {
          addWord(item.word);
        }
      }
    }

    // 5. user-english.tsv (word\tcount)
    if (collected.length < limit) {
      final enText = await _readLossy(
        File(p.join(dir.path, 'user-english.tsv')),
      );
      if (enText != null) {
        final rankedEn = <({String word, int count})>[];
        for (final rawLine in enText.split(RegExp(r'\r?\n'))) {
          final line = rawLine.trim();
          if (line.isEmpty || line.startsWith('#')) continue;
          final parts = line.split('\t');
          if (parts.length < 2) continue;
          final word = parts[0].trim();
          final count = int.tryParse(parts[1].trim()) ?? 0;
          if (count >= 2 && _isAsciiProperNoun(word)) {
            rankedEn.add((word: word, count: count));
          }
        }
        rankedEn.sort((a, b) {
          final byCount = b.count.compareTo(a.count);
          if (byCount != 0) return byCount;
          return a.word.compareTo(b.word);
        });
        for (final item in rankedEn) {
          addWord(item.word);
        }
      }
    }

    return QingjianHotwordsSnapshot(available: true, hotwords: collected);
  }
}

/// Checks whether [samples] contains actual speech (not silence or a single
/// 20ms click), preventing Qwen3-ASR from hallucinating injected hotwords.
bool hasSpeechSamples(Float32List samples, int sampleRate) {
  if (samples.isEmpty || sampleRate <= 0) return false;
  final frame = math.max(1, sampleRate ~/ 50); // 20ms
  var maxPeak = 0.0;
  var voicedFrames = 0;
  var totalFrames = 0;
  for (var idx = 0; idx + frame <= samples.length; idx += frame) {
    totalFrames++;
    var peak = 0.0;
    for (var j = 0; j < frame; j++) {
      final v = samples[idx + j].abs();
      if (v > peak) peak = v;
    }
    if (peak > maxPeak) maxPeak = peak;
    if (peak >= 0.0025) voicedFrames++;
  }
  if (totalFrames == 0) {
    for (final s in samples) {
      final v = s.abs();
      if (v > maxPeak) maxPeak = v;
    }
    return maxPeak >= 0.006;
  }
  if (maxPeak < 0.003) return false;
  if (totalFrames < 4) return maxPeak >= 0.006;
  return voicedFrames * 20 >= 60;
}

/// Gently amplifies low-gain recordings (such as distant phone mics) so
/// recognition stays accurate without clipping.
Float32List normalizeLowGainSamples(Float32List samples) {
  if (samples.isEmpty) return samples;
  var peak = 0.0;
  for (final s in samples) {
    final v = s.abs();
    if (v > peak) peak = v;
  }
  if (peak < 0.003 || peak >= 0.12) return samples;
  final gain = math.min(12.0, 0.30 / peak);
  final out = Float32List(samples.length);
  for (var i = 0; i < samples.length; i++) {
    out[i] = (samples[i] * gain).clamp(-0.98, 0.98);
  }
  return out;
}

/// Splits long audio at quietest 0.1s pauses within [minCutSeconds, maxSegmentSeconds].
List<Float32List> splitAudioOnQuietPoints(
  Float32List samples,
  int sampleRate, {
  required int minCutSeconds,
  required int maxSegmentSeconds,
}) {
  if (samples.isEmpty || sampleRate <= 0) return const [];
  final maxLen = maxSegmentSeconds * sampleRate;
  final minCut = minCutSeconds * sampleRate;
  final frame = math.max(1, sampleRate ~/ 10);
  if (samples.length <= maxLen || minCut >= maxLen) {
    return [samples];
  }
  final segments = <Float32List>[];
  var pos = 0;
  while (pos < samples.length) {
    final remaining = samples.length - pos;
    if (remaining <= maxLen) {
      segments.add(Float32List.sublistView(samples, pos));
      break;
    }
    final from = pos + minCut;
    final to = pos + maxLen;
    var bestEnergy = double.infinity;
    var bestCut = to;
    for (var start = from; start + frame <= to; start += frame) {
      var energy = 0.0;
      for (var j = 0; j < frame; j++) {
        final v = samples[start + j];
        energy += v * v;
      }
      if (energy < bestEnergy) {
        bestEnergy = energy;
        bestCut = start + frame ~/ 2;
      }
    }
    if (bestCut <= pos) {
      bestCut = pos + maxLen;
    }
    segments.add(Float32List.sublistView(samples, pos, bestCut));
    pos = bestCut;
  }
  return segments;
}

/// Joins recognized segments, adding a space between adjacent ASCII words.
String joinRecognizedSegments(String head, String tail) {
  final h = head.trim();
  final t = tail.trim();
  if (h.isEmpty) return t;
  if (t.isEmpty) return h;
  final lastChar = String.fromCharCode(h.runes.last);
  final firstChar = String.fromCharCode(t.runes.first);
  if (_asciiAlnumRegExp.hasMatch(lastChar) &&
      _asciiAlnumRegExp.hasMatch(firstChar)) {
    return '$h $t';
  }
  return '$h$t';
}

/// Intercepts autoregressive LLM hotword-recitation hallucinations on quiet or
/// near-silent segments (ported from qingjian-voice-offline & mengren-learning).
bool isHotwordEcho(String text, double audioSeconds, List<String> hotwords) {
  final trimmed = text.trim();
  if (hotwords.length < 3 || trimmed.isEmpty) return false;
  final chars = trimmed.runes.length;
  final clampedSecs = audioSeconds < 0.5 ? 0.5 : audioSeconds;
  final maxReasonable = math.max(24, (clampedSecs * 12.0).floor());
  final lower = trimmed.toLowerCase();
  var hits = 0;
  for (final w in hotwords) {
    if (lower.contains(w.toLowerCase())) hits++;
  }
  final hwLower = {for (final w in hotwords) w.toLowerCase()};
  var tokenHits = 0;
  for (final rawTok in trimmed.split(RegExp(r'\s+'))) {
    final clean = rawTok.replaceAll(
      RegExp(r'^[\.,!\?;:，。！？；：、\(\)（）"\x27]+|[\.,!\?;:，。！？；：、\(\)（）"\x27]+$'),
      '',
    );
    if (clean.isNotEmpty && hwLower.contains(clean.toLowerCase())) {
      tokenHits++;
    }
  }
  return (hits >= 4 && chars > maxReasonable) || tokenHits >= 6;
}
