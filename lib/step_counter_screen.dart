import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

// ─────────────────────────────────────────────────────────────────────────────
// App state
// ─────────────────────────────────────────────────────────────────────────────

enum _AppState { idle, calibrating, running, stopped }

// ─────────────────────────────────────────────────────────────────────────────
// Screen widget
// ─────────────────────────────────────────────────────────────────────────────

class StepCounterScreen extends StatefulWidget {
  const StepCounterScreen({super.key});

  @override
  State<StepCounterScreen> createState() => _StepCounterScreenState();
}

class _StepCounterScreenState extends State<StepCounterScreen>
    with WidgetsBindingObserver {
  // ── Camera ─────────────────────────────────────────────────────────────────
  CameraController? _camera;
  bool _cameraReady = false;
  String? _cameraError;

  // ── Session state ───────────────────────────────────────────────────────────
  _AppState _state = _AppState.idle;
  int _stepCount = 0;
  double _stepsPerSec = 0;
  double _sensitivity = 0.08; // normalised brightness-diff threshold (0.01–0.30)

  // ── Calibration ─────────────────────────────────────────────────────────────
  //
  // Captures ~2 seconds of "both feet planted" frames to establish per-zone
  // baseline brightness.  Any later deviation > _sensitivity triggers a lift.
  static const int _calibTarget = 60; // ~2 s at 30 fps
  int _calibDone = 0;
  final List<double> _calibLeft = [];
  final List<double> _calibRight = [];
  double _baseLeft = 0;
  double _baseRight = 0;
  int _calibCountdown = 3;

  // ── Lift / ground counters (temporal smoothing) ─────────────────────────────
  //
  // Require _minLift consecutive "active" frames to register a lift, and
  // _minGround consecutive "quiet" frames before the same side can fire again.
  // Eliminates spurious double-counts from vibration or micro-movements.
  static const int _minLift = 2;
  static const int _minGround = 4;

  int _lLiftF = 0, _rLiftF = 0;
  int _lGndF = 99, _rGndF = 99; // start high so first lift can register
  bool _lWasLifted = false, _rWasLifted = false;

  // ── Frequency (rolling window) ──────────────────────────────────────────────
  final List<int> _stepTimesMs = [];
  static const int _freqWindowMs = 3000;

  // ── Processing guard ────────────────────────────────────────────────────────
  //
  // Skips a new frame if the previous one is still being processed.
  // The pixel loop takes < 1 ms at medium resolution, so frames are almost
  // never skipped, but this guard prevents queuing if the Dart event loop stacks
  // callbacks.
  bool _busy = false;

  // ── Lifecycle ───────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initCamera();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _camera?.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) {
      _stopSession(silent: true);
    } else if (state == AppLifecycleState.resumed && !_cameraReady) {
      _initCamera();
    }
  }

  // ── Camera init ─────────────────────────────────────────────────────────────

  Future<void> _initCamera() async {
    final status = await Permission.camera.request();
    if (!status.isGranted) {
      if (mounted) setState(() => _cameraError = 'Camera permission denied.');
      return;
    }

    List<CameraDescription> cameras;
    try {
      cameras = await availableCameras();
    } catch (e) {
      if (mounted) setState(() => _cameraError = 'Camera error: $e');
      return;
    }

    if (cameras.isEmpty) {
      if (mounted) setState(() => _cameraError = 'No cameras found.');
      return;
    }

    final cam = cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );

    // ResolutionPreset.medium gives ~720p or 480p — fast enough to process
    // while retaining detail for ground-zone pixel analysis.
    final ctrl = CameraController(
      cam,
      ResolutionPreset.medium,
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.yuv420,
    );

    try {
      await ctrl.initialize();
    } catch (e) {
      if (mounted) setState(() => _cameraError = 'Init failed: $e');
      ctrl.dispose();
      return;
    }

    if (!mounted) {
      ctrl.dispose();
      return;
    }

    await _camera?.dispose();
    setState(() {
      _camera = ctrl;
      _cameraReady = true;
      _cameraError = null;
    });
  }

  // ── Session control ─────────────────────────────────────────────────────────

  Future<void> _startSession() async {
    if (!_cameraReady || _camera == null) return;

    _resetDetectionState();
    await WakelockPlus.enable();

    setState(() {
      _state = _AppState.calibrating;
      _stepCount = 0;
      _stepsPerSec = 0;
      _stepTimesMs.clear();
      _calibDone = 0;
      _calibCountdown = 3;
      _calibLeft.clear();
      _calibRight.clear();
      _baseLeft = 0;
      _baseRight = 0;
    });

    await _camera!.startImageStream(_onFrame);
  }

  Future<void> _stopSession({bool silent = false}) async {
    try {
      await _camera?.stopImageStream();
    } catch (_) {}
    await WakelockPlus.disable();
    if (mounted) {
      setState(() => _state = silent ? _AppState.idle : _AppState.stopped);
    }
  }

  void _resetCounter() {
    setState(() {
      _stepCount = 0;
      _stepsPerSec = 0;
      _stepTimesMs.clear();
    });
    _resetDetectionState();
  }

  void _resetDetectionState() {
    _lLiftF = 0;
    _rLiftF = 0;
    _lGndF = 99;
    _rGndF = 99;
    _lWasLifted = false;
    _rWasLifted = false;
    _busy = false;
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // FRAME PROCESSING
  //
  // The camera plugin delivers CameraImage callbacks on the main Dart isolate.
  // The pixel loop is deliberately lightweight (≈0.3–0.8 ms per frame at medium
  // resolution with step=4 sampling), so no isolate/compute() is needed.
  // ─────────────────────────────────────────────────────────────────────────────

  void _onFrame(CameraImage img) {
    if (_busy) return;
    if (_state != _AppState.calibrating && _state != _AppState.running) return;

    _busy = true;
    try {
      final (double lMean, double rMean) = _groundZoneMeans(img);
      if (_state == _AppState.calibrating) {
        _onCalibFrame(lMean, rMean);
      } else {
        _onDetectFrame(lMean, rMean);
      }
    } finally {
      _busy = false;
    }
  }

  // ── Ground-zone mean brightness ─────────────────────────────────────────────
  //
  // Sensor orientation handling
  // ─────────────────────────────
  // Android back-camera sensors are almost always landscape.  The CameraPreview
  // widget rotates the *display* to portrait automatically, but the raw YUV
  // frames remain in sensor orientation.
  //
  // For sensorOrientation == 90 (most common Android back camera):
  //   • Portrait-bottom (floor) ↔ raw LEFT columns  (col ∈ [0 .. W×gf])
  //   • Portrait-left   (L foot) ↔ raw TOP rows     (row ∈ [0 .. H/2])
  //   • Portrait-right  (R foot) ↔ raw BOTTOM rows  (row ∈ [H/2 .. H])
  //
  // For sensorOrientation == 270:
  //   • Portrait-bottom ↔ raw RIGHT columns (col ∈ [W×(1-gf) .. W])
  //   • L/R mapping is inverted vs SO=90.
  //
  // For sensorOrientation == 0 / 180 (rare, some front cameras):
  //   • Portrait-bottom ↔ raw BOTTOM (or TOP) rows.
  //
  // We sample every `step`-th pixel in both dimensions to keep the loop ≪ 1 ms.

  (double, double) _groundZoneMeans(CameraImage img) {
    final plane = img.planes[0]; // Y channel — luminance, no chroma needed
    final bytes = plane.bytes;
    final stride = plane.bytesPerRow;
    final w = img.width;
    final h = img.height;
    final so = _camera!.description.sensorOrientation;

    double lSum = 0, rSum = 0;
    int lCnt = 0, rCnt = 0;
    const int step = 4; // downsample factor
    const double gf = 0.28; // ground-zone fraction from the nearest floor edge

    if (w > h) {
      // ── Landscape raw frame (SO = 90 or 270) ─────────────────────────────
      final int halfRow = h ~/ 2;

      if (so == 90) {
        // Ground zone = leftmost columns
        final int gEnd = (w * gf).toInt();
        for (int row = 0; row < h; row += step) {
          final int ro = row * stride;
          for (int col = 0; col < gEnd; col += step) {
            final int v = bytes[ro + col];
            if (row < halfRow) {
              lSum += v;
              lCnt++;
            } else {
              rSum += v;
              rCnt++;
            }
          }
        }
      } else {
        // SO = 270 — ground zone = rightmost columns
        final int gStart = w - (w * gf).toInt();
        for (int row = 0; row < h; row += step) {
          final int ro = row * stride;
          for (int col = gStart; col < w; col += step) {
            final int v = bytes[ro + col];
            if (row >= halfRow) {
              lSum += v;
              lCnt++;
            } else {
              rSum += v;
              rCnt++;
            }
          }
        }
      }
    } else {
      // ── Portrait raw frame (SO = 0 or 180) ───────────────────────────────
      final int halfCol = w ~/ 2;
      final bool flipped = so == 180;
      final int gRowStart = flipped ? 0 : (h * (1.0 - gf)).toInt();
      final int gRowEnd = flipped ? (h * gf).toInt() : h;

      for (int row = gRowStart; row < gRowEnd; row += step) {
        final int ro = row * stride;
        for (int col = 0; col < w; col += step) {
          final int v = bytes[ro + col];
          final bool isLeft = flipped ? col >= halfCol : col < halfCol;
          if (isLeft) {
            lSum += v;
            lCnt++;
          } else {
            rSum += v;
            rCnt++;
          }
        }
      }
    }

    return (
      lCnt > 0 ? lSum / lCnt : 0.0,
      rCnt > 0 ? rSum / rCnt : 0.0,
    );
  }

  // ── Calibration ─────────────────────────────────────────────────────────────

  void _onCalibFrame(double lMean, double rMean) {
    _calibLeft.add(lMean);
    _calibRight.add(rMean);
    _calibDone++;

    // Countdown 3 → 0
    final int newCD =
        (3 - (_calibDone / (_calibTarget / 3))).ceil().clamp(0, 3);
    if (newCD != _calibCountdown) setState(() => _calibCountdown = newCD);

    if (_calibDone >= _calibTarget) {
      _baseLeft =
          _calibLeft.reduce((a, b) => a + b) / _calibLeft.length;
      _baseRight =
          _calibRight.reduce((a, b) => a + b) / _calibRight.length;
      setState(() => _state = _AppState.running);
    }
  }

  // ── Step detection ───────────────────────────────────────────────────────────

  void _onDetectFrame(double lMean, double rMean) {
    // Normalise brightness deviation to 0–1.
    final double lDiff = (lMean - _baseLeft).abs() / 255.0;
    final double rDiff = (rMean - _baseRight).abs() / 255.0;

    // Only register *asymmetric* movement: one side active, the other stable.
    // Symmetric change (both sides at once) is ignored — usually camera shake
    // or ambient lighting shift, not a step.
    final bool lLifting = lDiff > _sensitivity && rDiff <= _sensitivity;
    final bool rLifting = rDiff > _sensitivity && lDiff <= _sensitivity;

    // Update consecutive-frame counters.
    if (lLifting) {
      _lLiftF++;
      _lGndF = 0;
    } else {
      _lGndF++;
      _lLiftF = 0;
    }
    if (rLifting) {
      _rLiftF++;
      _rGndF = 0;
    } else {
      _rGndF++;
      _rLiftF = 0;
    }

    bool stepped = false;

    // Left foot: confirm lift, then wait for reset.
    if (!_lWasLifted && _lLiftF >= _minLift) {
      _lWasLifted = true;
      stepped = true;
    }
    if (_lWasLifted && _lGndF >= _minGround) _lWasLifted = false;

    // Right foot: same.
    if (!_rWasLifted && _rLiftF >= _minLift) {
      _rWasLifted = true;
      stepped = true;
    }
    if (_rWasLifted && _rGndF >= _minGround) _rWasLifted = false;

    if (!stepped) return;

    // ── Count & rolling-window frequency ────────────────────────────────────
    final int now = DateTime.now().millisecondsSinceEpoch;
    _stepTimesMs.add(now);

    // Drop timestamps older than the rolling window.
    final int cutoff = now - _freqWindowMs;
    _stepTimesMs.removeWhere((t) => t < cutoff);

    final double freq = _stepTimesMs.length / (_freqWindowMs / 1000.0);

    setState(() {
      _stepCount++;
      _stepsPerSec = freq;
    });
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // BUILD
  // ─────────────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.light);
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          _cameraLayer(),
          if (_cameraReady) _zoneOverlay(),
          _statsOverlay(),
          _bottomControls(),
          if (_state == _AppState.calibrating) _calibOverlay(),
        ],
      ),
    );
  }

  // ── Camera layer ────────────────────────────────────────────────────────────

  Widget _cameraLayer() {
    if (_cameraError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.videocam_off_outlined,
                  color: Colors.white38, size: 72),
              const SizedBox(height: 20),
              Text(
                _cameraError!,
                style: const TextStyle(color: Colors.white60),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                icon: const Icon(Icons.refresh),
                label: const Text('Retry'),
                onPressed: _initCamera,
              ),
            ],
          ),
        ),
      );
    }

    if (!_cameraReady) {
      return const Center(
        child: CircularProgressIndicator(color: Colors.orange),
      );
    }

    return CameraPreview(_camera!);
  }

  // ── Ground-zone overlay ─────────────────────────────────────────────────────
  //
  // Drawn in portrait screen-space so it visually matches the detection zones
  // (CameraPreview already handles portrait rotation of the raw sensor image).

  Widget _zoneOverlay() {
    return IgnorePointer(
      child: CustomPaint(
        painter: _ZonePainter(
          active:
              _state == _AppState.calibrating || _state == _AppState.running,
          calibrating: _state == _AppState.calibrating,
        ),
      ),
    );
  }

  // ── Stats overlay ───────────────────────────────────────────────────────────

  Widget _statsOverlay() {
    if (_state == _AppState.idle) return const SizedBox.shrink();

    return Positioned(
      top: 48,
      left: 0,
      right: 0,
      child: Column(
        children: [
          Text(
            '$_stepCount',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 108,
              fontWeight: FontWeight.w900,
              height: 1.0,
              shadows: [
                Shadow(
                    offset: Offset(0, 2),
                    blurRadius: 16,
                    color: Colors.black),
              ],
            ),
          ),
          const SizedBox(height: 4),
          if (_state == _AppState.running) ...[
            Text(
              '${_stepsPerSec.toStringAsFixed(1)} steps/s',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 22,
                fontWeight: FontWeight.w600,
                shadows: [Shadow(blurRadius: 10, color: Colors.black)],
              ),
            ),
            Text(
              '${(_stepsPerSec * 60).round()} spm',
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 16,
                shadows: [Shadow(blurRadius: 8, color: Colors.black)],
              ),
            ),
          ],
          if (_state == _AppState.stopped)
            const Text(
              'Session ended',
              style: TextStyle(color: Colors.white60, fontSize: 18),
            ),
        ],
      ),
    );
  }

  // ── Bottom controls ─────────────────────────────────────────────────────────

  Widget _bottomControls() {
    return Positioned(
      bottom: 0,
      left: 0,
      right: 0,
      child: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [Color(0xDD000000), Color(0x00000000)],
          ),
        ),
        padding: const EdgeInsets.fromLTRB(20, 32, 20, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Sensitivity slider
            Row(
              children: [
                const Icon(Icons.tune, color: Colors.white54, size: 18),
                const SizedBox(width: 8),
                const Text(
                  'Sensitivity',
                  style: TextStyle(color: Colors.white54, fontSize: 13),
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: Colors.orange,
                      thumbColor: Colors.orange,
                      inactiveTrackColor: Colors.white24,
                      overlayColor:
                          Colors.orange.withValues(alpha: 0.2),
                    ),
                    child: Slider(
                      value: _sensitivity,
                      min: 0.01,
                      max: 0.30,
                      divisions: 58,
                      onChanged: (v) => setState(() => _sensitivity = v),
                    ),
                  ),
                ),
                SizedBox(
                  width: 34,
                  child: Text(
                    _sensitivity.toStringAsFixed(2),
                    style: const TextStyle(
                        color: Colors.white38, fontSize: 11),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // Buttons
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                  label: const Text('Reset'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Colors.white30),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 22, vertical: 12),
                  ),
                  onPressed: (_state == _AppState.running ||
                          _state == _AppState.stopped)
                      ? _resetCounter
                      : null,
                ),
                _startStopButton(),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _startStopButton() {
    final bool active =
        _state == _AppState.running || _state == _AppState.calibrating;
    return ElevatedButton.icon(
      icon: Icon(
        active ? Icons.stop_rounded : Icons.play_arrow_rounded,
        size: 26,
      ),
      label: Text(
        active ? 'Stop' : 'Start',
        style: const TextStyle(
            fontSize: 17, fontWeight: FontWeight.bold),
      ),
      style: ElevatedButton.styleFrom(
        backgroundColor:
            active ? Colors.red.shade700 : Colors.green.shade600,
        foregroundColor: Colors.white,
        padding:
            const EdgeInsets.symmetric(horizontal: 40, vertical: 14),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14)),
      ),
      onPressed: !_cameraReady
          ? null
          : active
              ? () => _stopSession()
              : _startSession,
    );
  }

  // ── Calibration overlay ─────────────────────────────────────────────────────

  Widget _calibOverlay() {
    return Positioned.fill(
      child: Container(
        color: Colors.black.withValues(alpha: 0.55),
        child: Center(
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 40),
            padding: const EdgeInsets.fromLTRB(28, 28, 28, 32),
            decoration: BoxDecoration(
              color: const Color(0xEE0A0A0A),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                  color: Colors.orange.withValues(alpha: 0.5),
                  width: 1.5),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'CALIBRATING',
                  style: TextStyle(
                    color: Colors.orange,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 4,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  '$_calibCountdown',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 80,
                    fontWeight: FontWeight.bold,
                    height: 1.0,
                  ),
                ),
                const SizedBox(height: 16),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: _calibDone / _calibTarget,
                    minHeight: 6,
                    backgroundColor: Colors.white12,
                    valueColor: const AlwaysStoppedAnimation<Color>(
                        Colors.orange),
                  ),
                ),
                const SizedBox(height: 22),
                const Text(
                  'Stand still with both feet\nflat on the ground',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      color: Colors.white60,
                      fontSize: 15,
                      height: 1.5),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Ground-zone overlay painter
//
// Draws two labelled boxes over the bottom 28 % of the screen (the "floor
// zone") — cyan for the left foot, amber for the right foot.  These boxes
// are purely informational so the user can see which screen half is monitored.
// They visually match the raw-frame zones via CameraPreview's rotation.
// ─────────────────────────────────────────────────────────────────────────────

class _ZonePainter extends CustomPainter {
  final bool active;
  final bool calibrating;

  const _ZonePainter({required this.active, required this.calibrating});

  @override
  void paint(Canvas canvas, Size size) {
    if (!active) return;

    const double gf = 0.28; // must match the fraction used in _groundZoneMeans
    final double zoneTop = size.height * (1.0 - gf);
    final double mid = size.width / 2;
    final double op = calibrating ? 0.95 : 0.55;

    void box(Rect r, Color c) {
      canvas.drawRect(
        r,
        Paint()
          ..color = c.withValues(alpha: op * 0.18)
          ..style = PaintingStyle.fill,
      );
      canvas.drawRect(
        r,
        Paint()
          ..color = c.withValues(alpha: op)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }

    box(Rect.fromLTRB(4, zoneTop, mid - 2, size.height - 4),
        Colors.cyanAccent);
    box(Rect.fromLTRB(mid + 2, zoneTop, size.width - 4, size.height - 4),
        Colors.amberAccent);

    // Centre divider
    canvas.drawLine(
      Offset(mid, zoneTop),
      Offset(mid, size.height - 4),
      Paint()
        ..color = Colors.white.withValues(alpha: op * 0.4)
        ..strokeWidth = 1,
    );

    // Labels
    _label(canvas, 'L', Offset(10, zoneTop + 6),
        Colors.cyanAccent.withValues(alpha: op));
    _label(canvas, 'R', Offset(mid + 8, zoneTop + 6),
        Colors.amberAccent.withValues(alpha: op));
  }

  void _label(Canvas canvas, String text, Offset pos, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
            color: color, fontSize: 14, fontWeight: FontWeight.bold),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, pos);
  }

  @override
  bool shouldRepaint(_ZonePainter old) =>
      old.active != active || old.calibrating != calibrating;
}
