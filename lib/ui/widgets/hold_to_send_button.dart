/// 長押しで送るボタン（長押しの SOS、docs/04 §4.7a）。
///
/// 押している間だけ赤い帯が左から伸び、[holdDuration] 押し続けると [onConfirmed] を呼ぶ。
/// 途中で指を離すと元に戻る。ポケットの中などで間違って送らないため、1 回押しでは送らない。
/// 読み上げ（TalkBack・VoiceOver）では、ダブルタップして長押しする操作で送れる。
library;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/theme.dart';

class HoldToSendButton extends StatefulWidget {
  const HoldToSendButton({
    super.key,
    required this.label,
    required this.holdingLabel,
    required this.onConfirmed,
    this.hint,
    this.holdDuration = const Duration(seconds: 3),
  });

  /// ボタンの文言（例「助けて（SOS）」）。
  final String label;

  /// 押している間の文言（例「そのまま 押し続けて ください」）。
  final String holdingLabel;

  /// ボタンの下の小さな説明（例「3秒 押し続けると 送ります」）。
  final String? hint;

  final Duration holdDuration;
  final VoidCallback? onConfirmed;

  @override
  State<HoldToSendButton> createState() => _HoldToSendButtonState();
}

class _HoldToSendButtonState extends State<HoldToSendButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _progress = AnimationController(
    vsync: this,
    duration: widget.holdDuration,
  )..addStatusListener(_onStatus);

  /// 長押しと決まったあとに許す指のずれ。手が震えても送れるように、
  /// スクロールとの判定（18）より広くとる。
  static const double _driftLimit = 60;

  bool get _enabled => widget.onConfirmed != null;

  @override
  void didUpdateWidget(covariant HoldToSendButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    _progress.duration = widget.holdDuration;
    if (!_enabled || oldWidget.holdDuration != widget.holdDuration) {
      _progress.reset();
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) {
      return;
    }
    _progress.reset();
    if (!_enabled) {
      return;
    }
    HapticFeedback.heavyImpact();
    widget.onConfirmed?.call();
  }

  void _start(LongPressDownDetails details) {
    HapticFeedback.mediumImpact();
    _progress.forward(from: 0);
  }

  void _cancel() {
    if (_progress.isAnimating) {
      _progress.reverse();
    }
  }

  @override
  Widget build(BuildContext context) {
    final hint = widget.hint;
    final gestures = <Type, GestureRecognizerFactory>{
      if (_enabled)
        LongPressGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              // なぞったときは一覧のスクロールに譲って長押しをやめる。
              // 0.5 秒押し続けたら長押しと決め、以後は画面を動かさない。
              LongPressGestureRecognizer.new,
              (recognizer) {
                recognizer
                  ..onLongPressDown = _start
                  ..onLongPressCancel = _cancel
                  ..onLongPressMoveUpdate = (details) {
                    if (details.localOffsetFromOrigin.distance > _driftLimit) {
                      _cancel();
                    }
                  };
              },
            ),
    };
    return Semantics(
      button: true,
      enabled: _enabled,
      label: widget.label,
      hint: hint,
      onLongPress: widget.onConfirmed,
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Listener(
              onPointerUp: (_) => _cancel(),
              onPointerCancel: (_) => _cancel(),
              child: RawGestureDetector(
                excludeFromSemantics: true,
                gestures: gestures,
                child: AnimatedBuilder(
                  animation: _progress,
                  builder: (context, _) {
                    final holding = _progress.value > 0;
                    return ClipRRect(
                      borderRadius: BorderRadius.circular(KairanSizes.radius),
                      child: SizedBox(
                        height: 72,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            ColoredBox(
                              color: _enabled
                                  ? KairanColors.dangerText
                                  : KairanColors.disabled,
                            ),
                            FractionallySizedBox(
                              alignment: Alignment.centerLeft,
                              widthFactor: _progress.value,
                              child: const ColoredBox(color: Color(0xFF7A0000)),
                            ),
                            Center(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                // 文字を大きくしても、枠に入る大きさで全部見せる。
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    holding ? widget.holdingLabel : widget.label,
                                    style: const TextStyle(
                                      fontSize: 24,
                                      fontWeight: FontWeight.bold,
                                      height: 1.3,
                                      color: KairanColors.card,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
            if (hint != null) ...[
              const SizedBox(height: 4),
              Text(hint, style: KairanTextStyles.meta, textAlign: TextAlign.center),
            ],
          ],
        ),
      ),
    );
  }
}
