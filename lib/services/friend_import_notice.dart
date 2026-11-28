import 'dart:async';
import 'package:flutter/material.dart';

/// Root-overlay notification independent of the friend profile's lifetime.
/// Dismissing a notice never cancels the import.
class FriendImportNotice {
  FriendImportNotice._(this._overlay, this._message);

  static final List<FriendImportNotice> _visible = [];
  final OverlayState _overlay;
  String _message;
  bool _busy = true;
  bool _failed = false;
  OverlayEntry? _entry;
  Timer? _timer;
  double _top = 90;
  double _left = 12;

  static FriendImportNotice start(BuildContext context, String message) {
    final notice = FriendImportNotice._(
      Overlay.of(context, rootOverlay: true), message,
    );
    notice._show();
    return notice;
  }

  void complete(String message) => _finish(message, failed: false);
  void fail(String message) => _finish(message, failed: true);

  void _finish(String message, {required bool failed}) {
    _message = message;
    _busy = false;
    _failed = failed;
    _timer?.cancel();
    _show(); // Show the result even if the progress notice was dismissed.
    _entry?.markNeedsBuild();
    if (!failed) _timer = Timer(const Duration(seconds: 6), dismiss);
  }

  void _show() {
    if (_entry != null || !_overlay.mounted) return;
    _visible.removeWhere((notice) => !notice._overlay.mounted);
    _top = 90.0 + 100.0 * _visible.length;
    _visible.add(this);
    final entry = OverlayEntry(builder: (context) {
      final screen = MediaQuery.sizeOf(context);
      final width = (screen.width - 24).clamp(0.0, 440.0).toDouble();
      final maxLeft = (screen.width - width).clamp(0.0, double.infinity);
      final maxTop = (screen.height - 140).clamp(0.0, double.infinity);
      return Positioned(
        top: _top.clamp(0.0, maxTop).toDouble(),
        left: _left.clamp(0.0, maxLeft).toDouble(),
        width: width,
        child: SafeArea(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanUpdate: (details) {
              _top = (_top + details.delta.dy).clamp(0.0, maxTop).toDouble();
              _left = (_left + details.delta.dx).clamp(0.0, maxLeft).toDouble();
              _entry?.markNeedsBuild();
            },
            child: Material(
              color: const Color(0xFF211832),
              elevation: 10,
              borderRadius: BorderRadius.circular(14),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(children: [
                  if (_busy)
                    const SizedBox(width: 20, height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  else
                    Icon(_failed ? Icons.error_outline : Icons.check_circle_outline,
                      color: _failed ? Colors.redAccent : Colors.greenAccent),
                  const SizedBox(width: 12),
                  Expanded(child: Text(_message,
                    style: const TextStyle(color: Colors.white, fontSize: 13))),
                  const Icon(Icons.drag_indicator, color: Colors.white54, size: 18),
                  IconButton(tooltip: 'Dismiss', onPressed: dismiss,
                    icon: const Icon(Icons.close, color: Colors.white)),
                ]),
              ),
            ),
          ),
        ),
      );
    });
    _entry = entry;
    _overlay.insert(entry);
  }

  void dismiss() {
    _timer?.cancel();
    _timer = null;
    final entry = _entry;
    _entry = null;
    _visible.remove(this);
    if (entry != null) {
      entry.remove();
      entry.dispose();
    }
  }
}
