import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import '../services/logger_service.dart';

enum _LogFilter { all, error, warn, info, debug }

class LogViewerScreen extends StatefulWidget {
  const LogViewerScreen({super.key});

  @override
  State<LogViewerScreen> createState() => _LogViewerScreenState();
}

class _LogViewerScreenState extends State<LogViewerScreen> {
  String _rawLog = '';
  String _filePath = '';
  _LogFilter _filter = _LogFilter.all;
  Timer? _refreshTimer;
  final _scrollController = ScrollController();
  bool _autoScroll = true;

  @override
  void initState() {
    super.initState();
    _loadLog();
    // Refresh every 2 seconds while screen is open so new events appear live.
    _refreshTimer = Timer.periodic(const Duration(seconds: 2), (_) => _loadLog());
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadLog() async {
    final path = await AppLog.getLogFilePath();
    if (path == null) return;
    final file = File(path);
    if (!file.existsSync()) return;
    final content = await file.readAsString();
    if (!mounted) return;
    final wasAtBottom = _scrollController.hasClients &&
        _scrollController.position.pixels >=
            _scrollController.position.maxScrollExtent - 80;
    setState(() {
      _rawLog = content;
      _filePath = path;
    });
    if (_autoScroll && wasAtBottom) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients) {
          _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
        }
      });
    }
  }

  Future<void> _shareLog() async {
    if (_filePath.isEmpty) return;
    await Share.shareXFiles(
      [XFile(_filePath)],
      subject: 'offmusic debug log',
    );
  }

  Future<void> _clearLog() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Clear log?'),
        content: const Text('This will permanently delete all log entries.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Clear')),
        ],
      ),
    );
    if (confirm == true) {
      await AppLog.clear();
      await _loadLog();
    }
  }

  List<_LogLine> get _filteredLines {
    final lines = _rawLog.split('\n').where((l) => l.trim().isNotEmpty).toList();
    if (_filter == _LogFilter.all) return lines.map(_LogLine.parse).toList();
    final levelChar = switch (_filter) {
      _LogFilter.error => 'E',
      _LogFilter.warn  => 'W',
      _LogFilter.info  => 'I',
      _LogFilter.debug => 'D',
      _LogFilter.all   => '',
    };
    return lines
        .where((l) => l.contains('| $levelChar |'))
        .map(_LogLine.parse)
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lines = _filteredLines;

    return Scaffold(
      appBar: AppBar(
        title: Text('Debug Log', style: theme.textTheme.headlineMedium),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh_rounded),
            tooltip: 'Refresh',
            onPressed: _loadLog,
          ),
          IconButton(
            icon: const Icon(Icons.share_rounded),
            tooltip: 'Share log file',
            onPressed: _filePath.isEmpty ? null : _shareLog,
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline_rounded),
            tooltip: 'Clear log',
            onPressed: _clearLog,
          ),
          IconButton(
            icon: const Icon(Icons.copy_rounded),
            tooltip: 'Copy to clipboard',
            onPressed: () {
              Clipboard.setData(ClipboardData(text: _rawLog));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Log copied to clipboard')),
              );
            },
          ),
        ],
      ),
      body: Column(
        children: [
          // ── Filter bar ─────────────────────────────────────────────
          Container(
            color: theme.colorScheme.surface,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: _LogFilter.values.map((f) {
                        final label = f.name.toUpperCase();
                        final selected = _filter == f;
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: FilterChip(
                            label: Text(label,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: selected
                                      ? _filterColor(f, theme)
                                      : theme.colorScheme.onSurfaceVariant,
                                )),
                            selected: selected,
                            onSelected: (_) => setState(() => _filter = f),
                            selectedColor:
                                _filterColor(f, theme).withOpacity(0.18),
                            checkmarkColor: _filterColor(f, theme),
                            side: BorderSide(
                              color: selected
                                  ? _filterColor(f, theme).withOpacity(0.6)
                                  : Colors.transparent,
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ),
                ),
                // Auto-scroll toggle
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('Auto-scroll',
                        style: theme.textTheme.labelSmall
                            ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                    Switch(
                      value: _autoScroll,
                      onChanged: (v) => setState(() => _autoScroll = v),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ],
                ),
              ],
            ),
          ),
          // ── Stats bar ──────────────────────────────────────────────
          Container(
            width: double.infinity,
            color: theme.colorScheme.surfaceContainerHighest,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Text(
              '${lines.length} lines  •  file: ${_filePath.split('/').last}',
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
          // ── Log content ────────────────────────────────────────────
          Expanded(
            child: _rawLog.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.article_outlined, size: 48, color: Colors.white24),
                        const SizedBox(height: 12),
                        Text('No log entries yet',
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(color: Colors.white38)),
                      ],
                    ),
                  )
                : ListView.builder(
                    controller: _scrollController,
                    padding: const EdgeInsets.fromLTRB(0, 4, 0, 80),
                    itemCount: lines.length,
                    itemBuilder: (_, i) => _LogLineWidget(line: lines[i]),
                  ),
          ),
        ],
      ),
    );
  }

  Color _filterColor(_LogFilter f, ThemeData theme) => switch (f) {
    _LogFilter.error => Colors.red.shade300,
    _LogFilter.warn  => Colors.orange.shade300,
    _LogFilter.info  => Colors.blue.shade300,
    _LogFilter.debug => Colors.grey.shade400,
    _LogFilter.all   => theme.colorScheme.primary,
  };
}

// ── Data model ─────────────────────────────────────────────────────────────

class _LogLine {
  final String timestamp;
  final String level;
  final String tag;
  final String message;
  final String raw;

  const _LogLine({
    required this.timestamp,
    required this.level,
    required this.tag,
    required this.message,
    required this.raw,
  });

  static _LogLine parse(String raw) {
    // Format: "2026-05-18 14:23:45.123 (+12345ms) | I | Tag | message"
    final parts = raw.split(' | ');
    if (parts.length >= 4) {
      return _LogLine(
        timestamp: parts[0].trim(),
        level:     parts[1].trim(),
        tag:       parts[2].trim(),
        message:   parts.sublist(3).join(' | ').trim(),
        raw:       raw,
      );
    }
    return _LogLine(timestamp: '', level: 'I', tag: '', message: raw, raw: raw);
  }

  Color color(ThemeData theme) => switch (level) {
    'E' => Colors.red.shade300,
    'W' => Colors.orange.shade300,
    'D' => Colors.grey.shade500,
    _   => theme.colorScheme.onSurface,
  };
}

// ── Log line widget ─────────────────────────────────────────────────────────

class _LogLineWidget extends StatelessWidget {
  final _LogLine line;
  const _LogLineWidget({required this.line, super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = line.color(theme);

    // Background tint for errors/warnings
    Color? bg;
    if (line.level == 'E') bg = Colors.red.withOpacity(0.08);
    if (line.level == 'W') bg = Colors.orange.withOpacity(0.05);

    return InkWell(
      onLongPress: () {
        Clipboard.setData(ClipboardData(text: line.raw));
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Line copied'),
            duration: Duration(milliseconds: 1200),
          ),
        );
      },
      child: Container(
        color: bg,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Level badge
            Container(
              width: 16,
              alignment: Alignment.center,
              margin: const EdgeInsets.only(top: 1, right: 8),
              child: Text(
                line.level,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: color,
                  fontFamily: 'monospace',
                ),
              ),
            ),
            // Tag + message
            Expanded(
              child: RichText(
                text: TextSpan(
                  children: [
                    if (line.tag.isNotEmpty)
                      TextSpan(
                        text: '[${line.tag}] ',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: color.withOpacity(0.85),
                          fontFamily: 'monospace',
                        ),
                      ),
                    TextSpan(
                      text: line.message,
                      style: TextStyle(
                        fontSize: 11,
                        color: color.withOpacity(0.9),
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
