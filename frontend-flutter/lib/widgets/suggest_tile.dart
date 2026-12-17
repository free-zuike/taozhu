import 'dart:async';

import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';

import '../theme.dart';

/// 联想候选列表面板：整体标记为文本框点按区域。
/// 点候选时不会触发 TextField.onTapOutside（否则列表会先被收起，点击落空——
/// 首次联想点不上的另一条竞态路径）。
class SuggestPanel extends StatelessWidget {
  const SuggestPanel({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return TextFieldTapRegion(
      child: Container(
        decoration: BoxDecoration(
          color: c.card,
          border: Border.all(color: c.primary.withOpacity(0.35)),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: children),
      ),
    );
  }
}

/// 单条联想候选：原始指针抬起选中。
/// 输入法/焦点变化会吞掉 InkWell.onTap（首次联想点不上、重新输入后再点才行）；
/// pointer 事件不参与手势竞争，抬起即选中。按下时锁定当条候选的回调，
/// 按住期间候选列表刷新/重排也不会选错。InkWell.onTap 保留为双通道，
/// 页面侧的选中逻辑需幂等。
class SuggestTile extends StatefulWidget {
  const SuggestTile({
    super.key,
    required this.title,
    this.subtitle = '',
    required this.onPick,
  });

  final String title;
  final String subtitle;
  final Future<void> Function() onPick;

  @override
  State<SuggestTile> createState() => _SuggestTileState();
}

class _SuggestTileState extends State<SuggestTile> {
  Offset? _downAt;
  bool _dragged = false;
  Future<void> Function()? _pressed;
  /// 本次手势已由指针抬起选中：随后 InkWell.onTap 不再重复回调
  bool _pointerPicked = false;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).extension<TaozhuColors>()!;
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        _downAt = e.position;
        _dragged = false;
        _pointerPicked = false;
        _pressed = widget.onPick; // 锁定按下时的那条候选
      },
      onPointerMove: (e) {
        final d = _downAt;
        // 阈值与 Flutter 触摸滑动常量对齐：Flutter 仍判定为点击的抖动范围内都算点选，
        // 超过才视为滚动（此前 8px 偏小，手指微抖会漏掉 pointer-up 通道）
        if (d != null && (e.position - d).distance > kTouchSlop) _dragged = true;
      },
      onPointerUp: (_) {
        final pick = _pressed;
        final dragged = _dragged;
        _downAt = null;
        _pressed = null;
        _dragged = false;
        if (!dragged && pick != null) {
          _pointerPicked = true;
          unawaited(pick());
        }
      },
      onPointerCancel: (_) {
        _downAt = null;
        _pressed = null;
        _dragged = false;
      },
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          if (_pointerPicked) {
            _pointerPicked = false;
            return;
          }
          unawaited(widget.onPick());
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: Row(children: [
            Icon(Icons.inventory_2_outlined, size: 14, color: c.primary.withOpacity(0.8)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(widget.title,
                  style: TextStyle(fontSize: 13, color: c.textMain),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
            ),
            if (widget.subtitle.isNotEmpty)
              Text(widget.subtitle, style: TextStyle(fontSize: 11, color: c.textSub)),
          ]),
        ),
      ),
    );
  }
}
