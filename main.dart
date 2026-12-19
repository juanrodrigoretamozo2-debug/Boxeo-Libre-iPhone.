
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const BoxeoLibreApp());
}

class BoxeoLibreApp extends StatelessWidget {
  const BoxeoLibreApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Boxeo Libre 3D Deluxe',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF10151C),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFFF5A1F),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const BoxingHome(),
    );
  }
}

enum BoxingMode {
  libre,
  tecnica,
  soga,
}

class BoxingHome extends StatefulWidget {
  const BoxingHome({super.key});

  @override
  State<BoxingHome> createState() => _BoxingHomeState();
}

class _BoxingHomeState extends State<BoxingHome> {
  CameraController? _camera;
  PoseDetector? _poseDetector;
  final FlutterTts _tts = FlutterTts();

  bool _cameraReady = false;
  bool _cameraBusy = false;
  bool _processingFrame = false;
  bool _gameStarted = false;
  bool _waitingForGuard = true;
  bool _guardDetected = false;
  bool _showSkeleton = true;
  bool _voiceEnabled = true;
  bool _initializing = true;

  BoxingMode _mode = BoxingMode.libre;

  String _status = 'Prepará la cámara';
  String _lastMove = 'Adoptá tu guardia';
  String _coachMessage = 'Colocá el cuerpo completo frente a la cámara.';

  int _score = 0;
  int _combo = 0;
  int _bestCombo = 0;
  int _level = 1;
  int _round = 1;
  int _jabCount = 0;
  int _crossCount = 0;
  int _upperCount = 0;
  int _dodgeCount = 0;
  int _jumpCount = 0;
  int _sessionSeconds = 0;

  double _bodyCenterX = 0.5;
  double _bodyCenterY = 0.5;
  double _bodyScale = 1.0;
  double _leftArmExtension = 0;
  double _rightArmExtension = 0;
  double _bodyLean = 0;

  DateTime _lastMoveTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastFrameTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _guardStartTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSpeechTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSessionTick = DateTime.now();

  Pose? _currentPose;
  Timer? _sessionTimer;
  Timer? _guardTimer;
  Timer? _countdownTimer;

  int _countdown = 0;
  bool _countingDown = false;

  final List<String> _history = [];

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      await _tts.setLanguage('es-AR');
      await _tts.setSpeechRate(0.48);
      await _tts.setVolume(1.0);

      _poseDetector = PoseDetector(
        options: PoseDetectorOptions(
          model: PoseDetectionModel.base,
          mode: PoseDetectionMode.stream,
        ),
      );

      await _startCamera();
    } catch (e) {
      _setStatus('Error al iniciar');
      _coachMessage = 'No se pudo iniciar el sistema: $e';
    }

    if (mounted) {
      setState(() {
        _initializing = false;
      });
    }
  }

  Future<void> _startCamera() async {
    try {
      final cameras = await availableCameras();

      if (cameras.isEmpty) {
        _coachMessage = 'No se encontró ninguna cámara.';
        return;
      }

      CameraDescription selected = cameras.first;

      for (final camera in cameras) {
        if (camera.lensDirection == CameraLensDirection.front) {
          selected = camera;
          break;
        }
      }

      final controller = CameraController(
        selected,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );

      _camera = controller;

      await controller.initialize();

      if (!mounted) return;

      setState(() {
        _cameraReady = true;
        _status = 'Cámara preparada';
      });

      await controller.startImageStream(_processCameraImage);

      _say('Cámara preparada. Colocate frente a ella.');
    } catch (e) {
      _cameraReady = false;
      _coachMessage =
          'No se pudo activar la cámara. Revisá los permisos del celular. $e';
    }
  }

  void _processCameraImage(CameraImage image) {
    if (_processingFrame || _cameraBusy || _poseDetector == null) return;

    final now = DateTime.now();

    if (now.difference(_lastFrameTime).inMilliseconds < 100) return;

    _lastFrameTime = now;
    _processingFrame = true;

    _analyzeImage(image).whenComplete(() {
      _processingFrame = false;
    });
  }

  Future<void> _analyzeImage(CameraImage image) async {
    try {
      final camera = _camera;
      if (camera == null) return;

      final bytes = _yuv420ToNv21(image);

      final rotation = InputImageRotationValue.fromRawValue(
        camera.description.sensorOrientation,
      );

      if (rotation == null) return;

      final input = InputImage.fromBytes(
        bytes: bytes,
        metadata: InputImageMetadata(
          size: Size(image.width.toDouble(), image.height.toDouble()),
          rotation: rotation,
          format: InputImageFormat.nv21,
          bytesPerRow: image.width,
        ),
      );

      final poses = await _poseDetector!.processImage(input);

      if (poses.isEmpty) {
        if (mounted) {
          setState(() {
            _guardDetected = false;
            _status = 'Buscando cuerpo';
          });
        }
        return;
      }

      final pose = poses.first;

      if (!mounted) return;

      setState(() {
        _currentPose = pose;
        _updateBodyPosition(pose, image.width, image.height);
        _detectMovements(pose);
      });
    } catch (_) {
      // Se ignoran los errores aislados de un cuadro de cámara.
      // El procesamiento continúa con el siguiente cuadro.
    }
  }

  Uint8List _yuv420ToNv21(CameraImage image) {
    final width = image.width;
    final height = image.height;

    final yPlane = image.planes[0];
    final uPlane = image.planes[1];
    final vPlane = image.planes[2];

    final output = Uint8List(width * height + (width * height ~/ 2));

    int outputIndex = 0;

    // Copiar Y teniendo en cuenta el stride de cada fila.
    for (int row = 0; row < height; row++) {
      final rowStart = row * yPlane.bytesPerRow;

      for (int col = 0; col < width; col++) {
        final index = rowStart + col;

        if (index < yPlane.bytes.length) {
          output[outputIndex++] = yPlane.bytes[index];
        } else {
          output[outputIndex++] = 0;
        }
      }
    }

    // NV21 usa VU intercalado.
    final chromaWidth = width ~/ 2;
    final chromaHeight = height ~/ 2;

    for (int row = 0; row < chromaHeight; row++) {
      for (int col = 0; col < chromaWidth; col++) {
        final uIndex =
            row * uPlane.bytesPerRow + col * uPlane.bytesPerPixel!;

        final vIndex =
            row * vPlane.bytesPerRow + col * vPlane.bytesPerPixel!;

        output[outputIndex++] =
            vIndex < vPlane.bytes.length ? vPlane.bytes[vIndex] : 128;

        output[outputIndex++] =
            uIndex < uPlane.bytes.length ? uPlane.bytes[uIndex] : 128;
      }
    }

    return output;
  }

  PoseLandmark? _landmark(Pose pose, PoseLandmarkType type) {
    return pose.landmarks[type];
  }

  void _updateBodyPosition(Pose pose, int width, int height) {
    final leftShoulder = _landmark(pose, PoseLandmarkType.leftShoulder);
    final rightShoulder = _landmark(pose, PoseLandmarkType.rightShoulder);
    final leftHip = _landmark(pose, PoseLandmarkType.leftHip);
    final rightHip = _landmark(pose, PoseLandmarkType.rightHip);

    if (leftShoulder == null || rightShoulder == null) return;

    _bodyCenterX =
        ((leftShoulder.x + rightShoulder.x) / 2) / width;

    if (leftHip != null && rightHip != null) {
      _bodyCenterY =
          ((leftShoulder.y + rightShoulder.y + leftHip.y + rightHip.y) /
              4) /
          height;
    } else {
      _bodyCenterY =
          ((leftShoulder.y + rightShoulder.y) / 2) / height;
    }

    final shoulderWidth =
        (leftShoulder.x - rightShoulder.x).abs() / width;

    _bodyScale = (shoulderWidth * 5).clamp(0.5, 1.5);
  }

  void _detectMovements(Pose pose) {
    final leftWrist = _landmark(pose, PoseLandmarkType.leftWrist);
    final rightWrist = _landmark(pose, PoseLandmarkType.rightWrist);
    final leftShoulder = _landmark(pose, PoseLandmarkType.leftShoulder);
    final rightShoulder = _landmark(pose, PoseLandmarkType.rightShoulder);
    final leftElbow = _landmark(pose, PoseLandmarkType.leftElbow);
    final rightElbow = _landmark(pose, PoseLandmarkType.rightElbow);
    final leftHip = _landmark(pose, PoseLandmarkType.leftHip);
    final rightHip = _landmark(pose, PoseLandmarkType.rightHip);
    final leftKnee = _landmark(pose, PoseLandmarkType.leftKnee);
    final rightKnee = _landmark(pose, PoseLandmarkType.rightKnee);
    final leftAnkle = _landmark(pose, PoseLandmarkType.leftAnkle);
    final rightAnkle = _landmark(pose, PoseLandmarkType.rightAnkle);

    if (leftWrist == null ||
        rightWrist == null ||
        leftShoulder == null ||
        rightShoulder == null) {
      _guardDetected = false;
      return;
    }

    final shoulderY = (leftShoulder.y + rightShoulder.y) / 2;

    final guard =
        leftWrist.y < shoulderY + 100 &&
        rightWrist.y < shoulderY + 100 &&
        leftWrist.y < leftShoulder.y + 150 &&
        rightWrist.y < rightShoulder.y + 150;

    _guardDetected = guard;

    if (!_gameStarted && guard) {
      _guardStartTime = DateTime.now();

      if (_waitingForGuard) {
        _waitingForGuard = false;
        _coachMessage = '¡Excelente! Mantené la guardia.';
        _setStatus('Guardia detectada');
      }

      _startCountdownIfReady();
    } else if (!_gameStarted && !guard) {
      _waitingForGuard = true;
      _countingDown = false;
      _countdownTimer?.cancel();
      _countdown = 0;
    }

    if (!_gameStarted) return;

    final now = DateTime.now();

    if (now.difference(_lastMoveTime).inMilliseconds < 450) return;

    final leftExtension =
        (leftShoulder.x - leftWrist.x).abs();

    final rightExtension =
        (rightShoulder.x - rightWrist.x).abs();

    _leftArmExtension = leftExtension;
    _rightArmExtension = rightExtension;

    if (leftElbow != null &&
        leftExtension > 100 &&
        leftWrist.y < leftShoulder.y + 120) {
      _registerMove('Jab izquierdo', 10);
      _jabCount++;
      _lastMoveTime = now;
      return;
    }

    if (rightElbow != null &&
        rightExtension > 100 &&
        rightWrist.y < rightShoulder.y + 120) {
      _registerMove('Directo derecho', 12);
      _crossCount++;
      _lastMoveTime = now;
      return;
    }

    if (leftWrist.y < leftShoulder.y - 80 &&
        rightWrist.y < rightShoulder.y - 80) {
      _registerMove('Uppercut / elevación', 8);
      _upperCount++;
      _lastMoveTime = now;
      return;
    }

    if (leftHip != null &&
        rightHip != null &&
        leftKnee != null &&
        rightKnee != null &&
        leftAnkle != null &&
        rightAnkle != null) {
      final hipY = (leftHip.y + rightHip.y) / 2;
      final kneeY = (leftKnee.y + rightKnee.y) / 2;

      if (kneeY - hipY < 100) {
        _registerMove('Esquive bajo', 8);
        _dodgeCount++;
        _lastMoveTime = now;
        return;
      }

      if ((leftHip.y - leftShoulder.y).abs() > 160 &&
          (rightHip.y - rightShoulder.y).abs() > 160) {
        _registerMove('Desplazamiento / esquive', 5);
        _dodgeCount++;
        _lastMoveTime = now;
        return;
      }
    }

    if (_mode == BoxingMode.soga &&
        leftAnkle != null &&
        rightAnkle != null &&
        leftKnee != null &&
        rightKnee != null) {
      final ankleHeight = (leftAnkle.y + rightAnkle.y) / 2;
      final kneeHeight = (leftKnee.y + rightKnee.y) / 2;

      if (ankleHeight < kneeHeight + 30) {
        _registerMove('Salto de soga', 3);
        _jumpCount++;
        _lastMoveTime = now;
      }
    }

    if (guard) {
      _status = 'Guardia activa';
    } else {
      _status = '¡Movete y entrená!';
    }
  }

  void _startCountdownIfReady() {
    if (_countingDown || _gameStarted || !_guardDetected) return;

    _countingDown = true;
    _countdown = 3;

    _say('Tres');

    _countdownTimer?.cancel();

    _countdownTimer = Timer.periodic(
      const Duration(seconds: 1),
      (timer) {
        if (!mounted || !_guardDetected) {
          timer.cancel();
          _countingDown = false;
          _countdown = 0;
          return;
        }

        setState(() {
          _countdown--;

          if (_countdown == 2) {
            _say('Dos');
          } else if (_countdown == 1) {
            _say('Uno');
          } else if (_countdown <= 0) {
            timer.cancel();
            _countingDown = false;
            _gameStarted = true;
            _waitingForGuard = false;
            _status = '¡COMENZÁ A ENTRENAR!';
            _coachMessage = '¡Vamos! Movete, golpeá y esquivá.';
            _startSessionTimer();
            _say('¡Vamos! Entrenamiento iniciado.');
          }
        });
      },
    );
  }

  void _startSessionTimer() {
    _sessionTimer?.cancel();

    _lastSessionTick = DateTime.now();

    _sessionTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) {
        if (!mounted || !_gameStarted) return;

        setState(() {
          _sessionSeconds++;
          _lastSessionTick = DateTime.now();
        });
      },
    );
  }

  void _registerMove(String move, int points) {
    _lastMove = move;
    _score += points;
    _combo++;
    _bestCombo = math.max(_bestCombo, _combo);

    if (_score >= _level * 100) {
      _level++;
      _coachMessage = '¡Subiste al nivel $_level! Excelente trabajo.';
      _say('¡Nivel $_level!');
    } else if (_combo % 5 == 0) {
      _coachMessage = '¡Combo de $_combo! Seguí así.';
      _say('¡Combo!');
    } else {
      _coachMessage = _praiseForMove(move);
    }

    _history.insert(0, move);

    if (_history.length > 8) {
      _history.removeLast();
    }

    _status = move.toUpperCase();
  }

  String _praiseForMove(String move) {
    if (move.contains('Jab')) return '¡Buen jab! Volvé rápido a la guardia.';
    if (move.contains('Directo')) return '¡Excelente directo!';
    if (move.contains('Uppercut')) return '¡Buen uppercut!';
    if (move.contains('Esquive')) return '¡Buena esquiva!';
    if (move.contains('Salto')) return '¡Buen salto! Mantené el ritmo.';
    return '¡Muy bien! Seguí entrenando.';
  }

  void _say(String text) {
    if (!_voiceEnabled) return;

    final now = DateTime.now();

    if (now.difference(_lastSpeechTime).inMilliseconds < 900) return;

    _lastSpeechTime = now;

    _tts.stop();
    _tts.speak(text);
  }

  void _setStatus(String status) {
    if (!mounted) return;

    setState(() {
      _status = status;
    });
  }

  void _stopSession() {
    setState(() {
      _gameStarted = false;
      _waitingForGuard = true;
      _countingDown = false;
      _countdown = 0;
      _combo = 0;
      _status = 'Entrenamiento pausado';
      _coachMessage = 'Cuando estés listo, adoptá la guardia.';
    });

    _sessionTimer?.cancel();
    _countdownTimer?.cancel();

    _say('Entrenamiento pausado.');
  }

  void _resetSession() {
    setState(() {
      _score = 0;
      _combo = 0;
      _bestCombo = 0;
      _level = 1;
      _jabCount = 0;
      _crossCount = 0;
      _upperCount = 0;
      _dodgeCount = 0;
      _jumpCount = 0;
      _sessionSeconds = 0;
      _gameStarted = false;
      _waitingForGuard = true;
      _countingDown = false;
      _countdown = 0;
      _history.clear();
      _status = 'Nueva sesión';
      _coachMessage = 'Preparado para entrenar. Adoptá la guardia.';
    });

    _sessionTimer?.cancel();
    _countdownTimer?.cancel();

    _say('Nueva sesión. Preparado.');
  }

  void _changeMode(BoxingMode mode) {
    setState(() {
      _mode = mode;

      if (mode == BoxingMode.libre) {
        _coachMessage = 'Entrenamiento libre. ¡Movete!';
      } else if (mode == BoxingMode.tecnica) {
        _coachMessage = 'Trabajá técnica, guardia y precisión.';
      } else {
        _coachMessage = '¡Vamos con la soga! Saltá y mantené el ritmo.';
      }
    });

    _say(_coachMessage);
  }

  String _formatTime() {
    final minutes = _sessionSeconds ~/ 60;
    final seconds = _sessionSeconds % 60;

    return '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }

  @override
  void dispose() {
    _sessionTimer?.cancel();
    _guardTimer?.cancel();
    _countdownTimer?.cancel();

    _camera?.dispose();
    _poseDetector?.close();
    _tts.stop();

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              child: CustomPaint(
                painter: GymBackgroundPainter(),
              ),
            ),
            Column(
              children: [
                _buildHeader(),
                Expanded(
                  child: _buildTrainingArea(),
                ),
                _buildCoachPanel(),
                _buildControls(),
              ],
            ),
            if (_countingDown)
              Positioned.fill(
                child: Container(
                  color: Colors.black54,
                  child: Center(
                    child: Text(
                      _countdown.toString(),
                      style: const TextStyle(
                        fontSize: 120,
                        fontWeight: FontWeight.w900,
                        color: Colors.orange,
                      ),
                    ),
                  ),
                ),
              ),
            if (_initializing)
              const Positioned.fill(
                child: ColoredBox(
                  color: Colors.black87,
                  child: Center(
                    child: CircularProgressIndicator(),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [
            Color(0xFF202936),
            Color(0xFF10151C),
          ],
        ),
      ),
      child: Column(
        children: [
          Row(
            children: [
              const Icon(
                Icons.sports_mma,
                color: Colors.deepOrange,
                size: 32,
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'BOXEO LIBRE',
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 1.2,
                  ),
                ),
              ),
              Text(
                'DELUXE 3D',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: Colors.orange.shade300,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _statItem('PUNTOS', '$_score'),
              _statItem('COMBO', '$_combo'),
              _statItem('NIVEL', '$_level'),
              _statItem('TIEMPO', _formatTime()),
            ],
          ),
        ],
      ),
    );
  }

  Widget _statItem(String label, String value) {
    return Column(
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 10,
            color: Colors.white60,
          ),
        ),
        Text(
          value,
          style: const TextStyle(
            fontSize: 19,
            fontWeight: FontWeight.bold,
            color: Colors.orange,
          ),
        ),
      ],
    );
  }

  Widget _buildTrainingArea() {
    return Stack(
      fit: StackFit.expand,
      children: [
        if (_cameraReady && _camera != null)
          ClipRect(
            child: Transform(
              alignment: Alignment.center,
              transform: Matrix4.identity()
                ..scale(
                  _camera!.description.lensDirection ==
                          CameraLensDirection.front
                      ? -1.0
                      : 1.0,
                  1.0,
                ),
              child: CameraPreview(_camera!),
            ),
          )
        else
          const Center(
            child: Text('Cámara no disponible'),
          ),
        Positioned.fill(
          child: CustomPaint(
            painter: BoxingOverlayPainter(
              pose: _currentPose,
              imageWidth: _camera?.value.previewSize?.width ?? 480,
              imageHeight: _camera?.value.previewSize?.height ?? 640,
              showSkeleton: _showSkeleton,
              centerX: _bodyCenterX,
              centerY: _bodyCenterY,
              scale: _bodyScale,
              leftArm: _leftArmExtension,
              rightArm: _rightArmExtension,
              lean: _bodyLean,
            ),
          ),
        ),
        Positioned(
          left: 12,
          top: 12,
          child: _statusChip(
            _guardDetected ? 'GUARDIA OK' : 'BUSCANDO GUARDIA',
            _guardDetected ? Colors.green : Colors.orange,
          ),
        ),
        Positioned(
          right: 12,
          top: 12,
          child: _statusChip(
            _gameStarted ? 'ENTRENANDO' : 'EN ESPERA',
            _gameStarted ? Colors.red : Colors.blue,
          ),
        ),
        Positioned(
          bottom: 12,
          left: 12,
          right: 12,
          child: Row(
            children: [
              Expanded(
                child: _buildModeButton(
                  'LIBRE',
                  BoxingMode.libre,
                  Icons.sports_mma,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _buildModeButton(
                  'TÉCNICA',
                  BoxingMode.tecnica,
                  Icons.track_changes,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _buildModeButton(
                  'SOGA',
                  BoxingMode.soga,
                  Icons.sports,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _statusChip(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: 10,
        vertical: 7,
      ),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.65),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 10,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  Widget _buildModeButton(
    String text,
    BoxingMode mode,
    IconData icon,
  ) {
    final selected = _mode == mode;

    return ElevatedButton(
      onPressed: () => _changeMode(mode),
      style: ElevatedButton.styleFrom(
        backgroundColor:
            selected ? Colors.deepOrange : Colors.black87,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(vertical: 10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 19),
          const SizedBox(height: 3),
          Text(
            text,
            style: const TextStyle(fontSize: 10),
          ),
        ],
      ),
    );
  }

  Widget _buildCoachPanel() {
    return Container(
      margin: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF202936),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: Colors.orange.withOpacity(0.5),
        ),
      ),
      child: Row(
        children: [
          const CircleAvatar(
            radius: 22,
            backgroundColor: Colors.deepOrange,
            child: Icon(
              Icons.sports_mma,
              color: Colors.white,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _status,
                  style: const TextStyle(
                    color: Colors.orange,
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  _coachMessage,
                  style: const TextStyle(
                    fontSize: 12,
                  ),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: () {
              setState(() {
                _voiceEnabled = !_voiceEnabled;
              });
            },
            icon: Icon(
              _voiceEnabled ? Icons.volume_up : Icons.volume_off,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControls() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Row(
        children: [
          Expanded(
            child: ElevatedButton.icon(
              onPressed: _gameStarted ? _stopSession : _resetSession,
              icon: Icon(
                _gameStarted ? Icons.pause : Icons.play_arrow,
              ),
              label: Text(
                _gameStarted ? 'PAUSAR' : 'REINICIAR',
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.deepOrange,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
            ),
          ),
          const SizedBox(width: 10),
          IconButton(
            tooltip: 'Mostrar u ocultar esqueleto',
            onPressed: () {
              setState(() {
                _showSkeleton = !_showSkeleton;
              });
            },
            icon: Icon(
              _showSkeleton
                  ? Icons.accessibility_new
                  : Icons.person_outline,
            ),
          ),
          IconButton(
            tooltip: 'Estadísticas',
            onPressed: _showStats,
            icon: const Icon(Icons.analytics_outlined),
          ),
        ],
      ),
    );
  }

  void _showStats() {
    showDialog<void>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Estadísticas de entrenamiento'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Puntos: $_score'),
              Text('Nivel: $_level'),
              Text('Mejor combo: $_bestCombo'),
              Text('Jabs: $_jabCount'),
              Text('Directos: $_crossCount'),
              Text('Uppercuts: $_upperCount'),
              Text('Esquives: $_dodgeCount'),
              Text('Saltos: $_jumpCount'),
              Text('Tiempo: ${_formatTime()}'),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('CERRAR'),
            ),
          ],
        );
      },
    );
  }
}

class GymBackgroundPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final sky = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Color(0xFF171F2A),
          Color(0xFF2A3442),
          Color(0xFF11161C),
        ],
      ).createShader(
        Rect.fromLTWH(0, 0, size.width, size.height),
      );

    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width, size.height),
      sky,
    );

    final wall = Paint()
      ..color = const Color(0xFF303B48);

    final floor = Paint()
      ..color = const Color(0xFF121820);

    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width, size.height * 0.58),
      wall,
    );

    final floorPath = Path()
      ..moveTo(0, size.height * 0.58)
      ..lineTo(size.width, size.height * 0.58)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();

    canvas.drawPath(floorPath, floor);

    final grid = Paint()
      ..color = Colors.white.withOpacity(0.07)
      ..strokeWidth = 1;

    for (int i = 0; i < 12; i++) {
      final y = size.height * 0.58 + i * size.height * 0.045;

      canvas.drawLine(
        Offset(0, y),
        Offset(size.width, y),
        grid,
      );
    }

    for (int i = 0; i < 9; i++) {
      final x = size.width * i / 8;

      canvas.drawLine(
        Offset(size.width / 2, size.height * 0.58),
        Offset(x, size.height),
        grid,
      );
    }

    _drawBag(
      canvas,
      Offset(size.width * 0.16, size.height * 0.38),
      size.height * 0.19,
      0.65,
    );

    _drawBag(
      canvas,
      Offset(size.width * 0.84, size.height * 0.37),
      size.height * 0.22,
      0.8,
    );

    _drawRope(canvas, size);

    final ringPaint = Paint()
      ..color = Colors.red.withOpacity(0.7)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;

    canvas.drawRect(
      Rect.fromLTWH(
        size.width * 0.25,
        size.height * 0.63,
        size.width * 0.5,
        size.height * 0.22,
      ),
      ringPaint,
    );

    final lights = Paint()
      ..color = Colors.white.withOpacity(0.2);

    canvas.drawCircle(
      Offset(size.width * 0.15, size.height * 0.08),
      25,
      lights,
    );

    canvas.drawCircle(
      Offset(size.width * 0.85, size.height * 0.08),
      25,
      lights,
    );
  }

  void _drawBag(
    Canvas canvas,
    Offset center,
    double height,
    double widthFactor,
  ) {
    final width = height * widthFactor;

    final bagRect = Rect.fromCenter(
      center: center,
      width: width,
      height: height,
    );

    final bagPaint = Paint()
      ..shader = const LinearGradient(
        colors: [
          Color(0xFF7A2525),
          Color(0xFFB53A30),
          Color(0xFF441818),
        ],
      ).createShader(bagRect);

    canvas.drawRRect(
      RRect.fromRectAndRadius(
        bagRect,
        Radius.circular(width * 0.35),
      ),
      bagPaint,
    );

    final seam = Paint()
      ..color = Colors.white.withOpacity(0.15)
      ..strokeWidth = 2;

    canvas.drawLine(
      Offset(center.dx - width * 0.25, center.dy - height * 0.35),
      Offset(center.dx - width * 0.25, center.dy + height * 0.35),
      seam,
    );

    final chain = Paint()
      ..color = Colors.grey.shade400
      ..strokeWidth = 2;

    canvas.drawLine(
      Offset(center.dx, center.dy - height * 0.5),
      Offset(center.dx, center.dy - height * 0.8),
      chain,
    );
  }

  void _drawRope(Canvas canvas, Size size) {
    final rope = Paint()
      ..color = Colors.orange.withOpacity(0.65)
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;

    final path = Path()
      ..moveTo(size.width * 0.1, size.height * 0.48)
      ..quadraticBezierTo(
        size.width * 0.5,
        size.height * 0.68,
        size.width * 0.9,
        size.height * 0.48,
      );

    canvas.drawPath(path, rope);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class BoxingOverlayPainter extends CustomPainter {
  BoxingOverlayPainter({
    required this.pose,
    required this.imageWidth,
    required this.imageHeight,
    required this.showSkeleton,
    required this.centerX,
    required this.centerY,
    required this.scale,
    required this.leftArm,
    required this.rightArm,
    required this.lean,
  });

  final Pose? pose;
  final double imageWidth;
  final double imageHeight;
  final bool showSkeleton;
  final double centerX;
  final double centerY;
  final double scale;
  final double leftArm;
  final double rightArm;
  final double lean;

  @override
  void paint(Canvas canvas, Size size) {
    final shadow = Paint()
      ..color = Colors.black.withOpacity(0.25);

    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(size.width * centerX, size.height * 0.9),
        width: size.width * 0.3 * scale,
        height: 20,
      ),
      shadow,
    );

    if (pose == null || !showSkeleton) return;

    final landmarkPaint = Paint()
      ..color = Colors.cyanAccent
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;

    final bonePaint = Paint()
      ..color = Colors.cyanAccent.withOpacity(0.75)
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;

    final points = <PoseLandmarkType, Offset>{};

    for (final entry in pose!.landmarks.entries) {
      points[entry.key] = Offset(
        (entry.value.x / imageWidth) * size.width,
        (entry.value.y / imageHeight) * size.height,
      );
    }

    void bone(PoseLandmarkType a, PoseLandmarkType b) {
      final p1 = points[a];
      final p2 = points[b];

      if (p1 != null && p2 != null) {
        canvas.drawLine(p1, p2, bonePaint);
      }
    }

    bone(PoseLandmarkType.leftShoulder, PoseLandmarkType.rightShoulder);
    bone(PoseLandmarkType.leftShoulder, PoseLandmarkType.leftElbow);
    bone(PoseLandmarkType.leftElbow, PoseLandmarkType.leftWrist);
    bone(PoseLandmarkType.rightShoulder, PoseLandmarkType.rightElbow);
    bone(PoseLandmarkType.rightElbow, PoseLandmarkType.rightWrist);
    bone(PoseLandmarkType.leftShoulder, PoseLandmarkType.leftHip);
    bone(PoseLandmarkType.rightShoulder, PoseLandmarkType.rightHip);
    bone(PoseLandmarkType.leftHip, PoseLandmarkType.rightHip);
    bone(PoseLandmarkType.leftHip, PoseLandmarkType.leftKnee);
    bone(PoseLandmarkType.leftKnee, PoseLandmarkType.leftAnkle);
    bone(PoseLandmarkType.rightHip, PoseLandmarkType.rightKnee);
    bone(PoseLandmarkType.rightKnee, PoseLandmarkType.rightAnkle);

    for (final point in points.values) {
      canvas.drawCircle(point, 4, landmarkPaint);
    }
  }

  @override
  bool shouldRepaint(covariant BoxingOverlayPainter oldDelegate) {
    return oldDelegate.pose != pose ||
        oldDelegate.showSkeleton != showSkeleton ||
        oldDelegate.centerX != centerX ||
        oldDelegate.centerY != centerY ||
        oldDelegate.scale != scale ||
        oldDelegate.leftArm != leftArm ||
        oldDelegate.rightArm != rightArm;
  }
}
