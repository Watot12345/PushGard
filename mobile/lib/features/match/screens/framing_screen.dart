import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/widgets/pushgard_button.dart';
import '../../../spike/native_camera_controller.dart';
import '../../../spike/skeleton_overlay_painter.dart';
import 'battle_active_screen.dart';

/// Matches Page 4 of `Pushgard — Logo & App Icon.pdf`:
/// "GET READY / Prop your phone side-on" with dashed Volt guide,
/// Whole body visible / Side-on view / Lighting status pills, and privacy notice.
class FramingScreen extends StatefulWidget {
  final bool isBattle;
  final int? serverMatchId;

  const FramingScreen({super.key, this.isBattle = true, this.serverMatchId});

  @override
  State<FramingScreen> createState() => FramingScreenState();
}

class FramingScreenState extends State<FramingScreen> {
  final NativeCameraController _cameraController = NativeCameraController();
  bool _isCameraReady = false;
  bool _handedOffToBattle = false;
  String? _cameraError;
  bool _permissionPermanentlyDenied = false;
  String _lensFacing = 'back';
  PoseFrame? _lastFrame;
  StreamSubscription? _subscription;
  Timer? _frameWatchdogTimer;
  bool _noFramesDetected = false;

  bool _bodyInFrame = true;
  bool _sideOnOrientation = true;
  bool _lightingPassed = true;

  int _countdownSeconds = 3;
  bool _autoStartEnabled = false;
  int? _plankHoldStartMs;

  @override
  void initState() {
    super.initState();
    _startCalibration();
  }

  void _cancelPoseSubscription() {
    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((_) {}));
    }
  }

  void _cancelFrameWatchdog() {
    _frameWatchdogTimer?.cancel();
    _frameWatchdogTimer = null;
  }

  void _startFrameWatchdog() {
    _cancelFrameWatchdog();
    if (_lastFrame != null) return;
    _frameWatchdogTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || _lastFrame != null) return;
      setState(() {
        _noFramesDetected = true;
      });
    });
  }

  Future<void> _startCalibration() async {
    _cancelFrameWatchdog();
    if (mounted) {
      setState(() {
        _cameraError = null;
        _permissionPermanentlyDenied = false;
        _noFramesDetected = false;
      });
    }

    try {
      final status = await Permission.camera.request();
      if (!mounted) return;
      if (!status.isGranted) {
        setState(() {
          _isCameraReady = false;
          _noFramesDetected = false;
          _permissionPermanentlyDenied = status.isPermanentlyDenied;
          _cameraError = status.isPermanentlyDenied
              ? 'Camera permission permanently denied. Enable it in App Settings.'
              : 'Camera permission is required to verify your push-up form.';
        });
        return;
      }
    } catch (_) {
      // Headless unit test environments without permission_handler channel
    }

    try {
      _cancelPoseSubscription();
      final textureId = await _cameraController.startCamera(
        targetResolution: '480p',
        lensFacing: _lensFacing,
      );

      if (!mounted) return;
      if (textureId != null) {
        _subscription = _cameraController.poseStream.listen(
          _evaluateFraming,
          onError: (_) {},
        );
        setState(() {
          _isCameraReady = true;
          _cameraError = null;
          _noFramesDetected = false;
        });
        if (_lastFrame == null) {
          _startFrameWatchdog();
        }
      } else {
        setState(() {
          _isCameraReady = false;
          _noFramesDetected = false;
          _cameraError = 'Live camera tracking requires the Android APK. Download the latest release to train with live form checks.';
        });
      }
    } catch (e) {
      if (!mounted) return;
      final String message;
      if (e is MissingPluginException) {
        message = 'Live camera tracking requires the Android APK. Download the latest release to train with live form checks.';
      } else if (e is PlatformException) {
        message = e.message ?? e.code;
      } else {
        message = e.toString();
      }
      setState(() {
        _isCameraReady = false;
        _noFramesDetected = false;
        _cameraError = message;
      });
    }
  }

  Future<void> _toggleCameraLens() async {
    _cancelFrameWatchdog();
    setState(() {
      _lensFacing = _lensFacing == 'back' ? 'front' : 'back';
      _isCameraReady = false;
      _lastFrame = null;
      _noFramesDetected = false;
      _plankHoldStartMs = null;
    });
    _cancelPoseSubscription();
    await _cameraController.stopCamera();
    await _startCalibration();
  }

  void _startBattleCountdown() {
    if (_handedOffToBattle) return;
    _handedOffToBattle = true;
    _plankHoldStartMs = null;
    _cancelFrameWatchdog();
    _cancelPoseSubscription();
    // Enqueue stopCamera on the FIFO MethodChannel BEFORE BattleActiveScreen starts its camera,
    // and prevent dispose() from stopping BattleActiveScreen's camera after transition.
    unawaited(_cameraController.stopCamera());
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => BattleActiveScreen(
          isBattle: widget.isBattle,
          initialLensFacing: _lensFacing,
          initialCountdownSeconds: _countdownSeconds,
          serverMatchId: widget.serverMatchId,
        ),
      ),
    );
  }

  void _evaluateFraming(PoseFrame frame) {
    if (!mounted) return;
    _cancelFrameWatchdog();

    final landmarks = frame.landmarks;
    final keys = ['SHOULDER', 'ELBOW', 'WRIST', 'HIP', 'KNEE', 'ANKLE'];

    double getConf(String prefix, String joint) {
      final pt = landmarks['${prefix}_$joint'];
      return (pt != null && pt.length >= 4) ? pt[3] : 0.0;
    }

    final minLeft = keys
        .map((k) => getConf('LEFT', k))
        .reduce((a, b) => a < b ? a : b);
    final minRight = keys
        .map((k) => getConf('RIGHT', k))
        .reduce((a, b) => a < b ? a : b);
    final isRight = minRight >= minLeft;
    final activePrefix = isRight ? 'RIGHT' : 'LEFT';
    final activeMinConf = isRight ? minRight : minLeft;

    final shoulder = landmarks['${activePrefix}_SHOULDER'];
    final wrist = landmarks['${activePrefix}_WRIST'];
    final ankle = landmarks['${activePrefix}_ANKLE'];

    bool inBounds(List<double>? pt) {
      if (pt == null || pt.isEmpty) return false;
      final x = pt[0] / frame.imageWidth;
      final y = pt[1] / frame.imageHeight;
      return x >= 0.05 && x <= 0.95 && y >= 0.05 && y <= 0.95;
    }

    final allInBounds =
        inBounds(shoulder) && inBounds(wrist) && inBounds(ankle);
    final isProne = (shoulder != null && ankle != null)
        ? (shoulder[0] - ankle[0]).abs() > (shoulder[1] - ankle[1]).abs() * 0.8
        : false;

    setState(() {
      _lastFrame = frame;
      _noFramesDetected = false;
      _bodyInFrame = allInBounds;
      _sideOnOrientation = isProne;
      _lightingPassed = activeMinConf >= 0.60;
    });

    if (_autoStartEnabled && _isReady && !_handedOffToBattle) {
      _plankHoldStartMs ??= frame.timestampMs;
      if (frame.timestampMs - _plankHoldStartMs! >= 2000) {
        _startBattleCountdown();
      }
    } else {
      _plankHoldStartMs = null;
    }
  }

  @visibleForTesting
  void evaluateFramingForTesting(PoseFrame frame) => _evaluateFraming(frame);

  @visibleForTesting
  void setFramingChecksForTesting({
    bool? bodyInFrame,
    bool? sideOnOrientation,
    bool? lightingPassed,
  }) {
    setState(() {
      if (bodyInFrame != null) _bodyInFrame = bodyInFrame;
      if (sideOnOrientation != null) _sideOnOrientation = sideOnOrientation;
      if (lightingPassed != null) _lightingPassed = lightingPassed;
    });
  }

  bool get _isReady => _bodyInFrame && _sideOnOrientation && _lightingPassed;

  @override
  void dispose() {
    _cancelFrameWatchdog();
    _subscription?.cancel();
    if (!_handedOffToBattle) {
      _cameraController.stopCamera();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    // Header + 3 framing checks need ~270px at normal font.
                    // The preview fills the rest (min 180px); on compact phones
                    // or large font scales this top section scrolls instead
                    // of overflowing, while the controls below stay pinned.
                    final previewHeight = (constraints.maxHeight - 270).clamp(
                      180.0,
                      560.0,
                    );
                    return SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Top Back & GET READY label (Page 4 of PDF)
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                'GET READY',
                                style: AppTypography.trackedLabel(
                                  color: AppColors.volt,
                                  fontSize: 12,
                                ),
                              ),
                              GestureDetector(
                                onTap: () => Navigator.of(context).pop(),
                                child: Text(
                                  'CANCEL',
                                  style: AppTypography.telemetryCode(
                                    color: AppColors.textMuted,
                                    fontSize: 11,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Text(
                            'Prop your phone side-\non',
                            style: AppTypography.heroTitle(color: Colors.white)
                                .copyWith(fontSize: 36, height: 1.12),
                          ),
                          const SizedBox(height: 20),

                          // Dashed Volt Lime Camera Preview Box (Page 4 of PDF)
                          SizedBox(
                            height: previewHeight,
                            child: CustomPaint(
                              foregroundPainter: _DashedVoltBorderPainter(
                                color: AppColors.volt,
                                radius: 22,
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(22),
                                child: Container(
                                  width: double.infinity,
                                  color: AppColors.surface,
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      if (_isCameraReady &&
                                          _cameraController.textureId != null)
                                        Texture(
                                          textureId:
                                              _cameraController.textureId!,
                                        ),
                                      if (_lastFrame != null)
                                        CustomPaint(
                                          painter: SkeletonOverlayPainter(
                                            landmarks: _lastFrame!.landmarks,
                                            imageWidth: _lastFrame!.imageWidth,
                                            imageHeight:
                                                _lastFrame!.imageHeight,
                                            isFrontCamera:
                                                _lensFacing == 'front',
                                          ),
                                        ),
                                      if (!_isCameraReady)
                                        Center(
                                          child: SingleChildScrollView(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 24,
                                            ),
                                            child: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  _cameraError ?? 'Camera preview: whole body inside the\nguide, seen from the side',
                                                  textAlign: TextAlign.center,
                                                  style: AppTypography.body(
                                                    color: _cameraError != null
                                                        ? AppColors.coralFix
                                                        : AppColors
                                                              .textSecondary,
                                                    fontSize: 14,
                                                  ),
                                                ),
                                                if (_cameraError != null) ...[
                                                  const SizedBox(height: 8),
                                                  Wrap(
                                                    spacing: 8,
                                                    runSpacing: 4,
                                                    alignment:
                                                        WrapAlignment.center,
                                                    children: [
                                                      TextButton(
                                                        onPressed:
                                                            _startCalibration,
                                                        child: Text(
                                                          'RETRY CAMERA',
                                                          style:
                                                              AppTypography.telemetryCode(
                                                                color: AppColors
                                                                    .volt,
                                                                fontSize: 12,
                                                              ),
                                                        ),
                                                      ),
                                                      if (_permissionPermanentlyDenied)
                                                        TextButton(
                                                          onPressed:
                                                              openAppSettings,
                                                          child: Text(
                                                            'OPEN SETTINGS',
                                                            style:
                                                                AppTypography.telemetryCode(
                                                                  color: Colors
                                                                      .white,
                                                                  fontSize: 12,
                                                                ),
                                                          ),
                                                        ),
                                                    ],
                                                  ),
                                                ],
                                              ],
                                            ),
                                          ),
                                        ),
                                      if (_isCameraReady &&
                                          _noFramesDetected &&
                                          _lastFrame == null)
                                        Center(
                                          child: SingleChildScrollView(
                                            child: Container(
                                              margin:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 20,
                                                  ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 16,
                                                    vertical: 10,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: AppColors.background
                                                    .withValues(alpha: 0.84),
                                                borderRadius:
                                                    BorderRadius.circular(14),
                                                border: Border.all(
                                                  color: AppColors.coralFix
                                                      .withValues(alpha: 0.6),
                                                ),
                                              ),
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Text(
                                                    'No camera frames yet — tap Retry or Flip',
                                                    textAlign: TextAlign.center,
                                                    style: AppTypography.body(
                                                      color: AppColors.coralFix,
                                                      fontSize: 13,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 6),
                                                  TextButton(
                                                    onPressed:
                                                        _startCalibration,
                                                    child: Text(
                                                      'RETRY CAMERA',
                                                      style:
                                                          AppTypography.telemetryCode(
                                                            color:
                                                                AppColors.volt,
                                                            fontSize: 12,
                                                          ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      if (_lastFrame != null)
                                        Positioned(
                                          top: 10,
                                          left: 10,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 5,
                                            ),
                                            decoration: BoxDecoration(
                                              color: AppColors.background
                                                  .withValues(alpha: 0.72),
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Container(
                                                  width: 7,
                                                  height: 7,
                                                  decoration:
                                                      const BoxDecoration(
                                                        color: AppColors.volt,
                                                        shape: BoxShape.circle,
                                                      ),
                                                ),
                                                const SizedBox(width: 6),
                                                Text(
                                                  'LIVE · ${_lastFrame!.inferenceMs}ms',
                                                  style:
                                                      AppTypography.telemetryCode(
                                                        color: AppColors.volt,
                                                        fontSize: 11,
                                                      ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      Positioned(
                                        top: 10,
                                        right: 10,
                                        child: Tooltip(
                                          message: 'Flip camera',
                                          child: Material(
                                            color: AppColors.background
                                                .withValues(alpha: 0.72),
                                            shape: const CircleBorder(),
                                            child: IconButton(
                                              icon: const Icon(
                                                Icons.cameraswitch_rounded,
                                                color: AppColors.volt,
                                                size: 20,
                                              ),
                                              onPressed: _toggleCameraLens,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),

                          const SizedBox(height: 12),

                          // 3 Framing Check Rows (Page 4 of PDF: Whole body visible, Side-on view, Lighting)
                          _buildFramingStatusPill(
                            label: 'Whole body visible',
                            passed: _bodyInFrame,
                            fixText: 'FIX: step back',
                          ),
                          const SizedBox(height: 8),
                          _buildFramingStatusPill(
                            label: 'Side-on view',
                            passed: _sideOnOrientation,
                            fixText: 'FIX: rotate 90°',
                          ),
                          const SizedBox(height: 8),
                          _buildFramingStatusPill(
                            label: 'Lighting',
                            passed: _lightingPassed,
                            fixText: 'FIX: brighter light',
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),

              const SizedBox(height: 12),

              // Pinned controls: always visible without scrolling, even on
              // compact phones / large font scales.
              // Compact Walk-Back Countdown Selector (3s/5s/8s) + Hands-Free Plank Auto-Start Toggle
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final secs in const [3, 5, 8])
                    _buildSelectorChip(
                      label: '${secs}s',
                      selected: _countdownSeconds == secs,
                      onTap: () => setState(() => _countdownSeconds = secs),
                    ),
                  _buildSelectorChip(
                    label: 'AUTO-START',
                    selected: _autoStartEnabled,
                    onTap: () {
                      setState(() {
                        _autoStartEnabled = !_autoStartEnabled;
                        _plankHoldStartMs = null;
                      });
                    },
                  ),
                ],
              ),

              const SizedBox(height: 14),

              // START COUNTDOWN Button (Page 4 of PDF)
              PushGardButton(
                text: 'START COUNTDOWN',
                variant: _isReady
                    ? ButtonVariant.primary
                    : ButtonVariant.secondary,
                height: 58,
                onPressed: _isReady ? _startBattleCountdown : null,
              ),
              const SizedBox(height: 12),
              Center(
                child: Text(
                  'Video stays on your phone. Only joint data is sent.',
                  textAlign: TextAlign.center,
                  style: AppTypography.body(
                    color: AppColors.textMuted,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSelectorChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: selected
              ? AppColors.volt.withValues(alpha: 0.16)
              : AppColors.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected
                ? AppColors.volt
                : Colors.white.withValues(alpha: 0.12),
            width: 1.2,
          ),
        ),
        child: Text(
          label,
          style: AppTypography.telemetryCode(
            color: selected ? AppColors.volt : AppColors.textSecondary,
            fontSize: 11,
          ),
        ),
      ),
    );
  }

  Widget _buildFramingStatusPill({
    required String label,
    required bool passed,
    required String fixText,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(
              label,
              style: AppTypography.body(color: Colors.white, fontSize: 15),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              passed ? 'PASS' : fixText,
              textAlign: TextAlign.right,
              style: AppTypography.bodyBold(
                color: passed ? AppColors.volt : AppColors.coralFix,
                fontSize: 15,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DashedVoltBorderPainter extends CustomPainter {
  final Color color;
  final double radius;

  _DashedVoltBorderPainter({required this.color, required this.radius});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(radius),
    );
    final path = Path()..addRRect(rrect);

    const dashWidth = 7.0;
    const dashSpace = 5.0;
    for (final metric in path.computeMetrics()) {
      double distance = 0.0;
      while (distance < metric.length) {
        final next = (distance + dashWidth).clamp(0.0, metric.length);
        canvas.drawPath(metric.extractPath(distance, next), paint);
        distance += dashWidth + dashSpace;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedVoltBorderPainter oldDelegate) {
    return oldDelegate.color != color || oldDelegate.radius != radius;
  }
}
