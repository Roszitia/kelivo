import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../../core/models/instruction_injection.dart';
import '../../../core/models/world_book.dart';

/// Import result for a single SillyTavern preset file.
class WorldBookImportSummary {
  final String presetName;
  final int injectionCount;
  final int depthCount;
  final int disabledCount;
  final double? temperature;
  final double? topP;
  final int? maxTokens;
  final List<String> warnings;

  const WorldBookImportSummary({
    required this.presetName,
    required this.injectionCount,
    required this.depthCount,
    required this.disabledCount,
    required this.temperature,
    required this.topP,
    required this.maxTokens,
    required this.warnings,
  });
}

/// Import result for a single SillyTavern preset file.
class StPresetImportResult {
  /// Injections created from relative prompts (injection_position == 0).
  final List<InstructionInjection> injections;

  /// World book built from absolute/depth prompts (injection_position == 1).
  /// Null when the preset has no depth prompts.
  final WorldBook? worldBook;

  /// Sampling parameters found in the preset (null = not specified).
  final double? temperature;
  final double? topP;
  final int? maxTokens;

  /// Human-oriented notes about skipped/ignored parts.
  final List<String> warnings;

  /// Prompt names that were imported as injections, in order.
  final List<String> injectionNames;

  /// Prompt names imported as depth entries, in order.
  final List<String> depthNames;

  /// Number of prompts explicitly disabled in prompt_order. They are still
  /// imported (inactive) so nothing is silently lost.
  final int disabledCount;

  const StPresetImportResult({
    required this.injections,
    required this.worldBook,
    required this.temperature,
    required this.topP,
    required this.maxTokens,
    required this.warnings,
    required this.injectionNames,
    required this.depthNames,
    required this.disabledCount,
  });
}

/// Parses SillyTavern "OpenAI Settings" presets into Kelivo structures.
///
/// Supported preset shape (SillyTavern presets saved from the AI Response
/// Configuration screen, a.k.a. 酒馆预设):
///
/// ```json
/// {
///   "temperature": 0.9, "top_p": 1, "openai_max_tokens": 500,
///   "prompts": [
///     {"name": "Main Prompt", "identifier": "main", "role": "system",
///      "content": "...", "injection_position": 0},
///     {"name": "Chat History", "identifier": "chatHistory", "marker": true},
///     {"name": "Depth", "identifier": "depth", "role": "user",
///      "content": "...", "injection_position": 1, "injection_depth": 2}
///   ],
///   "prompt_order": [{"character_id": 100001, "order": [
///     {"identifier": "main", "enabled": true}, ...
///   ]}]
/// }
/// ```
class StPresetParser {
  static const Set<String> _markerIdentifiers = <String>{
    'chatHistory',
    'charDescription',
    'charPersonality',
    'scenario',
    'dialogueExamples',
    'personaDescription',
    'worldInfoBefore',
    'worldInfoAfter',
  };

  /// Returns true when [raw] looks like a SillyTavern preset.
  static bool isStPreset(dynamic raw) {
    if (raw is! Map) return false;
    final prompts = raw['prompts'];
    if (prompts is! List || prompts.isEmpty) return false;
    // A preset's prompts are objects with identifier/name/content keys.
    return prompts.whereType<Map>().any((p) {
      return p.containsKey('identifier') ||
          p.containsKey('injection_position') ||
          (p.containsKey('name') && p.containsKey('role'));
    });
  }

  /// Parses a preset JSON string. Throws [FormatException] on invalid JSON.
  static StPresetImportResult? tryParse(
    String source, {
    required String presetName,
  }) {
    dynamic raw;
    try {
      raw = jsonDecode(source);
    } catch (_) {
      return null;
    }
    if (!isStPreset(raw)) return null;

    final map = Map<String, dynamic>.from(raw);
    final warnings = <String>[];

    // ---- Sampling parameters ---------------------------------------------
    final temperature = _readDouble(map, 'temperature');
    final topP = _readDouble(map, 'top_p');
    final maxTokens = _readInt(map, 'openai_max_tokens');
    if (_hasAny(map, const ['frequency_penalty', 'presence_penalty'])) {
      warnings.add('frequency_penalty/presence_penalty are not supported');
    }
    if (_hasAny(map, const ['openai_max_context'])) {
      warnings.add('openai_max_context is ignored (context is limited by '
          'message count in Kelivo)');
    }
    final topK = _readInt(map, 'top_k');
    if (topK != null && topK > 0) {
      warnings.add('top_k is not supported');
    }

    // ---- Prompt entries ----------------------------------------------------
    final List<Map<String, dynamic>> prompts = [];
    final rawPrompts = map['prompts'];
    if (rawPrompts is List) {
      for (final p in rawPrompts) {
        if (p is Map) prompts.add(Map<String, dynamic>.from(p));
      }
    }
    final byIdentifier = <String, Map<String, dynamic>>{};
    for (final p in prompts) {
      final id = (p['identifier'] as String?)?.trim();
      if (id != null && id.isNotEmpty) byIdentifier[id] = p;
    }

    // ---- Enabled order (prompt_order) ---------------------------------------
    final enabled = <String, bool>{};
    final orderedIdentifiers = <String>[];
    final rawOrders = map['prompt_order'];
    if (rawOrders is List && rawOrders.isNotEmpty) {
      // Prefer the default (dummy) character entry, otherwise the first one.
      Map? chosen;
      for (final o in rawOrders) {
        if (o is! Map) continue;
        final cid = o['character_id'];
        if (cid == 100001 || cid == 100000 || cid == 1000001) {
          chosen = o;
          break;
        }
      }
      chosen ??= rawOrders.firstWhere((o) => o is Map, orElse: () => null)
          as Map?;
      if (chosen != null) {
        final rawOrder = chosen['order'];
        if (rawOrder is List) {
          for (final e in rawOrder) {
            if (e is! Map) continue;
            final id = (e['identifier'] as String?)?.trim();
            if (id == null || id.isEmpty) continue;
            orderedIdentifiers.add(id);
            enabled[id] = (e['enabled'] as bool?) ?? false;
          }
        }
      }
    }
    final usesOrder = orderedIdentifiers.isNotEmpty;
    if (!usesOrder) {
      for (final p in prompts) {
        final id = (p['identifier'] as String?)?.trim();
        if (id != null && id.isNotEmpty) orderedIdentifiers.add(id);
      }
    }

    // ---- Build Kelivo objects ---------------------------------------------
    final injections = <InstructionInjection>[];
    final injectionNames = <String>[];
    final depthEntries = <WorldBookEntry>[];
    final depthNames = <String>[];
    var disabledCount = 0;
    final group = presetName;

    Iterable<Map<String, dynamic>> orderedPrompts() sync* {
      final seen = <String>{};
      for (final id in orderedIdentifiers) {
        final p = byIdentifier[id];
        if (p == null || !seen.add(id)) continue;
        yield p;
      }
      // Prompts absent from prompt_order go last, in file order.
      for (final p in prompts) {
        final id = (p['identifier'] as String?)?.trim() ?? '';
        if (id.isEmpty || seen.contains(id)) continue;
        seen.add(id);
        yield p;
      }
    }

    for (final p in orderedPrompts()) {
      final identifier = (p['identifier'] as String?)?.trim() ?? '';
      final isMarker = (p['marker'] as bool?) == true ||
          _markerIdentifiers.contains(identifier);
      // Prompts listed in prompt_order follow its enabled flag. Prompts that
      // never appear in prompt_order are imported enabled, appended last, so
      // hand-made or partial presets do not silently lose content.
      final isEnabled = usesOrder ? (enabled[identifier] ?? true) : true;
      if (isMarker) {
        if (usesOrder && isEnabled && identifier != 'chatHistory') {
          warnings.add('Skipped marker prompt "${p['name'] ?? identifier}"');
        }
        continue;
      }
      if (!isEnabled) disabledCount++;

      final content = ((p['content'] as String?) ?? '').trim();
      if (content.isEmpty) continue;
      final name = ((p['name'] as String?) ?? identifier).trim();
      if (name.isEmpty) continue;
      final role = _normalizeRole(p['role']);
      final position = p['injection_position'];
      final depth = ((p['injection_depth'] as int?) ?? 4).clamp(0, 64);
      final forbid = (p['forbid_overrides'] as bool?) ?? false;

      if (position == 1) {
        // Absolute/in-chat injection -> world book entry at depth. Entries
        // disabled in the preset keep enabled: false so the user can turn
        // them on later without re-importing.
        depthEntries.add(
          WorldBookEntry(
            id: const Uuid().v4(),
            name: name,
            enabled: isEnabled,
            priority: 100 - depth.clamp(0, 100),
            position: WorldBookInjectionPosition.atDepth,
            content: content,
            injectDepth: depth,
            role: role == 'assistant'
                ? WorldBookInjectionRole.assistant
                : WorldBookInjectionRole.user,
            keywords: const <String>[],
            constantActive: true,
          ),
        );
        depthNames.add(name);
      } else {
        // Relative prompt -> instruction injection (appended to system prompt).
        injections.add(
          InstructionInjection(
            id: const Uuid().v4(),
            title: name,
            prompt: content,
            group: group,
          ),
        );
        injectionNames.add(name);
        if (forbid && role != 'user') {
          warnings.add('Prompt "$name" forbids overrides; imported as a plain '
              'injection');
        }
      }
    }

    WorldBook? worldBook;
    if (depthEntries.isNotEmpty) {
      worldBook = WorldBook(
        id: const Uuid().v4(),
        name: presetName,
        description: 'Imported from SillyTavern preset',
        enabled: true,
        entries: depthEntries,
      );
    }

    if (injections.isEmpty && depthEntries.isEmpty) {
      warnings.add('No importable prompts found in this preset');
    }

    return StPresetImportResult(
      injections: injections,
      worldBook: worldBook,
      temperature: temperature,
      topP: topP,
      maxTokens: maxTokens,
      warnings: warnings,
      injectionNames: injectionNames,
      depthNames: depthNames,
      disabledCount: disabledCount,
    );
  }

  static String _normalizeRole(dynamic role) {
    final v = (role ?? '').toString().trim().toLowerCase();
    return v == 'assistant' ? 'assistant' : 'user';
  }

  static double? _readDouble(Map<String, dynamic> map, String key) {
    final v = map[key];
    if (v is num) return v.toDouble();
    if (v is String) {
      final parsed = double.tryParse(v.trim());
      if (parsed != null) return parsed;
    }
    return null;
  }

  static int? _readInt(Map<String, dynamic> map, String key) {
    final v = map[key];
    if (v is num) return v.toInt();
    if (v is String) {
      final parsed = int.tryParse(v.trim());
      if (parsed != null) return parsed;
    }
    return null;
  }

  static bool _hasAny(Map<String, dynamic> map, List<String> keys) {
    return keys.any(
      (k) => map[k] != null && map[k].toString().trim().isNotEmpty,
    );
  }
}
