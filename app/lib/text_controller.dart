import 'package:flutter/material.dart';

/// A text field controller that shows final text in white and the words that
/// are still being processed in another color.
class DictationEditingController extends TextEditingController {
  /// Number of leading characters that are final.
  int committedLength = 0;
  final Color pendingColor;

  DictationEditingController({
    this.pendingColor = const Color(0xFFF2B45C),
  });

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final value = text;
    final len = committedLength < 0
        ? 0
        : (committedLength > value.length ? value.length : committedLength);
    return TextSpan(
      style: style,
      children: [
        if (len > 0) TextSpan(text: value.substring(0, len)),
        if (len < value.length)
          TextSpan(
            text: value.substring(len),
            style: TextStyle(color: pendingColor),
          ),
      ],
    );
  }
}
