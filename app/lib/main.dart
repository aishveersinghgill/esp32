import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:http/http.dart' as http;
import 'package:multicast_dns/multicast_dns.dart';
import 'package:offline_face_recognition/offline_face_recognition.dart';
import 'package:permission_handler/permission_handler.dart';

import 'models/sensor_reading.dart';
import 'speech_alert_queue.dart';

const _sensorServiceId = '4d4f0001-8f52-4f3d-b8a1-6a273e219101';
const _sensorCharacteristicId = '4d4f0002-8f52-4f3d-b8a1-6a273e219101';
const _volumeCharacteristicId = '4d4f0003-8f52-4f3d-b8a1-6a273e219101';
const _nativeChannel = MethodChannel('com.walkaid/sensor_service');

void main() {
  runApp(const WalkAidApp());
}

class WalkAidApp extends StatelessWidget {
  const WalkAidApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'WalkAid',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff146b62)),
        useMaterial3: true,
      ),
      home: const WalkAidHomePage(),
    );
  }
}

class WalkAidHomePage extends StatefulWidget {
  const WalkAidHomePage({super.key});

  @override
  State<WalkAidHomePage> createState() => _WalkAidHomePageState();
}

class _WalkAidHomePageState extends State<WalkAidHomePage> {
  final FlutterTts _tts = FlutterTts();
  final TextRecognizer _textRecognizer = TextRecognizer();
  final http.Client _cameraClient = http.Client();
  final TextEditingController _cameraUrlController = TextEditingController(
    text: 'http://esp32cam.local',
  );
  final TextEditingController _personNameController = TextEditingController();
  late final SpeechAlertQueue _speechQueue;

  StreamSubscription<List<ScanResult>>? _scanSubscription;
  StreamSubscription<BluetoothConnectionState>? _connectionSubscription;
  StreamSubscription<List<int>>? _sensorSubscription;
  BluetoothCharacteristic? _volumeCharacteristic;
  BluetoothDevice? _sensorDevice;
  OfflineFaceRecognition? _faceRecognition;
  Timer? _cameraTimer;
  Uint8List? _latestCameraFrame;
  File? _latestCameraFrameFile;
  SensorReading? _reading;
  String _bleStatus = 'Not connected';
  String _cameraAddress = 'Not discovered';
  String _cameraStatus = 'Camera stopped';
  String _recognizedText = '';
  String _faceStatus = 'Loading on-device face recognizer';
  List<FaceTemplate> _enrolledFaces = const [];
  List<String> _recognizedPeople = const [];
  String? _lastAnnouncedState;
  String? _lastSpokenOcr;
  String? _lastSpokenPeople;
  DateTime? _lastCameraSpeechAt;
  bool _busy = false;
  bool _connecting = false;
  bool _sensorLinkActive = false;
  bool _cameraActive = false;
  bool _processingCameraFrame = false;
  bool _enrollingFace = false;
  bool _navigationMode = true;
  bool _a2dpRouteActive = false;
  double _volumePercent = 35;

  @override
  void initState() {
    super.initState();
    _speechQueue = SpeechAlertQueue(
      _tts,
      (error) => _showMessage('Speech playback failed: $error'),
    );
    _speechQueue.navigationMode = _navigationMode;
    unawaited(
      _speechQueue.initialize().catchError((Object error) {
        _showMessage('Could not configure phone speech: $error');
      }),
    );
    unawaited(_initializeFaceRecognition());
  }

  @override
  void dispose() {
    _scanSubscription?.cancel();
    _connectionSubscription?.cancel();
    _sensorSubscription?.cancel();
    _sensorDevice?.disconnect();
    FlutterBluePlus.stopScan();
    _cameraTimer?.cancel();
    _cameraClient.close();
    _textRecognizer.close();
    _cameraUrlController.dispose();
    _personNameController.dispose();
    unawaited(_disposeFaceRecognition());
    unawaited(_deleteTemporaryFrame(_latestCameraFrameFile));
    super.dispose();
  }

  Future<void> _disposeFaceRecognition() async {
    try {
      await _faceRecognition?.dispose();
    } on Exception catch (error) {
      debugPrint('Face recognizer cleanup failed: $error');
    }
  }

  Future<void> _deleteTemporaryFrame(File? file) async {
    if (file == null) {
      return;
    }
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException catch (error) {
      debugPrint('Camera image cleanup failed: $error');
    }
  }

  Future<void> _initializeFaceRecognition() async {
    try {
      final recognizer = await OfflineFaceRecognition.create();
      final faces = await recognizer.listTemplates();
      if (!mounted) {
        await recognizer.dispose();
        return;
      }
      setState(() {
        _faceRecognition = recognizer;
        _enrolledFaces = faces;
        _faceStatus = 'Ready; ${faces.length} enrolled';
      });
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _faceStatus = 'Face recognition unavailable: $error');
      }
    }
  }

  Future<bool> _requestBluetoothPermissions() async {
    final sdk = await _nativeChannel.invokeMethod<int>('getAndroidSdkInt');
    final granted = sdk != null && sdk >= 31
        ? (await Permission.bluetoothScan.request()).isGranted &&
              (await Permission.bluetoothConnect.request()).isGranted
        : (await Permission.locationWhenInUse.request()).isGranted;
    await Permission.notification.request();
    if (granted) {
      return true;
    }
    _showMessage(
      'Bluetooth permissions are needed to find and connect to the sensor. '
      'Grant them in Android Settings if previously denied.',
    );
    return false;
  }

  Future<void> _startSensorLink() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _bleStatus = 'Requesting permissions';
    });
    try {
      if (!await _requestBluetoothPermissions()) {
        return;
      }
      await _nativeChannel.invokeMethod<void>('startSensorService');
      _sensorLinkActive = true;
      setState(() => _bleStatus = 'Searching for WalkAid-Sensor');
      await _scanSubscription?.cancel();
      _scanSubscription = FlutterBluePlus.scanResults.listen(
        (results) {
          for (final result in results) {
            if (!_connecting && _connectionSubscription == null) {
              unawaited(_connectToSensor(result.device));
              break;
            }
          }
        },
        onError: (Object error) {
          if (mounted) {
            setState(() => _bleStatus = 'BLE scan failed: $error');
          }
        },
      );
      await FlutterBluePlus.startScan(
        withServices: [Guid(_sensorServiceId)],
        timeout: const Duration(seconds: 30),
      );
    } on PlatformException catch (error) {
      _showMessage(
        'Could not start the BLE foreground service: ${error.message}',
      );
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _stopSensorLink() async {
    await FlutterBluePlus.stopScan();
    await _scanSubscription?.cancel();
    await _sensorSubscription?.cancel();
    await _connectionSubscription?.cancel();
    await _sensorDevice?.disconnect();
    _scanSubscription = null;
    _sensorSubscription = null;
    _connectionSubscription = null;
    _sensorDevice = null;
    _volumeCharacteristic = null;
    _connecting = false;
    _sensorLinkActive = false;
    try {
      await _nativeChannel.invokeMethod<void>('stopSensorService');
    } on PlatformException catch (error) {
      _showMessage(
        'Could not stop the BLE foreground service: ${error.message}',
      );
    }
    if (mounted) {
      setState(() {
        _reading = null;
        _bleStatus = 'Not connected';
      });
    }
  }

  Future<void> _connectToSensor(BluetoothDevice device) async {
    _connecting = true;
    await FlutterBluePlus.stopScan();
    await _scanSubscription?.cancel();
    if (!mounted) {
      _connecting = false;
      return;
    }
    _sensorDevice = device;
    setState(() => _bleStatus = 'Connecting to ${device.platformName}');
    _connectionSubscription = device.connectionState.listen(
      (state) {
        if (!mounted) {
          return;
        }
        if (state == BluetoothConnectionState.connected) {
          setState(() => _bleStatus = 'Connected to ${device.platformName}');
          _connecting = false;
          unawaited(_discoverSensorCharacteristics(device));
        } else if (state == BluetoothConnectionState.disconnected) {
          if (_connecting) {
            return;
          }
          setState(() {
            _bleStatus = 'Sensor disconnected';
            _reading = null;
            _volumeCharacteristic = null;
          });
          _lastAnnouncedState = null;
        }
      },
      onError: (Object error) {
        if (mounted) {
          setState(() => _bleStatus = 'BLE connection failed: $error');
        }
        _connectionSubscription = null;
        _connecting = false;
      },
    );
    try {
      await device.connect(autoConnect: true, mtu: null);
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _bleStatus = 'BLE connection failed: $error');
      }
      await _connectionSubscription?.cancel();
      _connectionSubscription = null;
      _connecting = false;
    }
  }

  Future<void> _discoverSensorCharacteristics(BluetoothDevice device) async {
    try {
      final services = await device.discoverServices();
      final service = services.where(
        (candidate) => candidate.serviceUuid == Guid(_sensorServiceId),
      );
      if (service.isEmpty) {
        throw StateError('WalkAid sensor GATT service is missing');
      }
      final characteristics = service.first.characteristics;
      final sensor = characteristics.where(
        (candidate) =>
            candidate.characteristicUuid == Guid(_sensorCharacteristicId),
      );
      final volume = characteristics.where(
        (candidate) =>
            candidate.characteristicUuid == Guid(_volumeCharacteristicId),
      );
      if (sensor.isEmpty || volume.isEmpty) {
        throw StateError('WalkAid sensor characteristics are incomplete');
      }
      _volumeCharacteristic = volume.first;
      await volume.first.write(
        ascii.encode(_volumePercent.round().toString()),
        withoutResponse: false,
      );
      await sensor.first.setNotifyValue(true);
      await _sensorSubscription?.cancel();
      _sensorSubscription = sensor.first.onValueReceived.listen(
        _onSensorBytes,
        onError: (Object error) {
          if (mounted) {
            _showMessage('Sensor notification failed: $error');
          }
        },
      );
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _bleStatus = 'GATT setup failed: $error');
      }
    }
  }

  void _onSensorBytes(List<int> bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected a sensor JSON object');
      }
      final reading = SensorReading.fromJson(decoded);
      if (!mounted) {
        return;
      }
      setState(() => _reading = reading);
      _announceDangerTransition(reading.state);
    } on FormatException catch (error) {
      _showMessage('Invalid sensor update: ${error.message}');
    }
  }

  void _announceDangerTransition(String state) {
    if (state == _lastAnnouncedState) {
      return;
    }
    _lastAnnouncedState = state;
    if (state == 'danger') {
      _speechQueue
        ..navigationMode = _navigationMode
        ..enqueue('Obstacle close ahead', highPriority: true);
    }
  }

  Future<void> _setVolume(double value) async {
    setState(() => _volumePercent = value);
    final characteristic = _volumeCharacteristic;
    if (characteristic == null) {
      return;
    }
    try {
      await characteristic.write(
        ascii.encode(value.round().toString()),
        withoutResponse: false,
      );
    } on Exception catch (error) {
      _showMessage('Could not set speaker volume: $error');
    }
  }

  Future<void> _verifyA2dpRoute() async {
    if (!await _requestBluetoothPermissions()) {
      return;
    }
    try {
      final active = await _nativeChannel.invokeMethod<bool>(
        'isA2dpRouteActive',
      );
      if (!mounted) {
        return;
      }
      setState(() => _a2dpRouteActive = active ?? false);
      _showMessage(
        _a2dpRouteActive
            ? 'A Bluetooth A2DP output is connected. Confirm WalkAid-Speaker '
                  'is selected in Android’s media output panel.'
            : 'No A2DP output is connected. Select WalkAid-Speaker in Android '
                  'Bluetooth/audio settings.',
      );
    } on PlatformException catch (error) {
      _showMessage('Could not check the audio route: ${error.message}');
    }
  }

  Future<void> _openBluetoothSettings() async {
    try {
      await _nativeChannel.invokeMethod<void>('openBluetoothSettings');
    } on PlatformException catch (error) {
      _showMessage('Could not open Bluetooth settings: ${error.message}');
    }
  }

  Future<void> _discoverCamera() async {
    setState(() => _cameraAddress = 'Searching for esp32cam.local');
    final client = MDnsClient();
    try {
      await client.start();
      final records = await client
          .lookup<IPAddressResourceRecord>(
            ResourceRecordQuery.addressIPv4('esp32cam.local'),
          )
          .timeout(const Duration(seconds: 5))
          .toList();
      if (!mounted) {
        return;
      }
      if (records.isEmpty) {
        setState(() => _cameraAddress = 'Not found; check hotspot/mDNS');
        return;
      }
      setState(() {
        _cameraAddress = 'http://${records.first.address.address}';
        _cameraUrlController.text = _cameraAddress;
      });
    } on TimeoutException {
      if (mounted) {
        setState(() => _cameraAddress = 'Not found; check hotspot/mDNS');
      }
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _cameraAddress = 'Discovery failed: $error');
      }
    } finally {
      client.stop();
    }
  }

  Future<void> _startCameraLive() async {
    final baseUrl = _cameraUrlController.text.trim().replaceFirst(
      RegExp(r'/$'),
      '',
    );
    final uri = Uri.tryParse(baseUrl);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      _showMessage('Enter a camera URL such as http://esp32cam.local');
      return;
    }

    setState(() {
      _cameraActive = true;
      _cameraStatus = 'Connecting to $baseUrl';
    });
    unawaited(_processCameraFrame());
    _cameraTimer?.cancel();
    _cameraTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(_processCameraFrame()),
    );
  }

  Future<void> _stopCameraLive() async {
    _cameraTimer?.cancel();
    _cameraTimer = null;
    if (mounted) {
      setState(() {
        _cameraActive = false;
        _cameraStatus = 'Camera stopped';
      });
    }
  }

  Future<void> _processCameraFrame() async {
    if (!_cameraActive || _processingCameraFrame || _enrollingFace) {
      return;
    }
    _processingCameraFrame = true;
    try {
      final baseUrl = _cameraUrlController.text.trim().replaceFirst(
        RegExp(r'/$'),
        '',
      );
      final response = await _cameraClient
          .get(Uri.parse('$baseUrl/capture'))
          .timeout(const Duration(seconds: 8));
      if (!mounted || !_cameraActive) {
        return;
      }
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Camera returned HTTP ${response.statusCode}',
          uri: Uri.parse('$baseUrl/capture'),
        );
      }
      if (response.bodyBytes.isEmpty ||
          response.bodyBytes.length > 800 * 1024) {
        throw const FormatException('Camera image is empty or too large');
      }

      final frameFile = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'walkaid-camera-${DateTime.now().microsecondsSinceEpoch}.jpg',
      );
      final previousFrameFile = _latestCameraFrameFile;
      await frameFile.writeAsBytes(response.bodyBytes, flush: true);
      _latestCameraFrameFile = frameFile;
      unawaited(_deleteTemporaryFrame(previousFrameFile));
      if (mounted) {
        setState(() {
          _latestCameraFrame = response.bodyBytes;
          _cameraStatus = 'Live; reading frames every 3 seconds';
        });
      }

      final ocrResult = await _textRecognizer.processImage(
        InputImage.fromFilePath(frameFile.path),
      );
      final text = ocrResult.text.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (mounted) {
        setState(() => _recognizedText = text);
      }
      _announceOcrChange(text);
      await _recognizePeople(frameFile);
    } on TimeoutException {
      if (mounted) {
        setState(
          () => _cameraStatus = 'Camera timed out. Check that the phone and camera share a network.',
        );
      }
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _cameraStatus = 'Camera processing failed: $error');
      }
    } finally {
      _processingCameraFrame = false;
    }
  }

  Future<void> _recognizePeople(File frameFile) async {
    final recognizer = _faceRecognition;
    if (recognizer == null) {
      return;
    }
    try {
      final results = await recognizer.recognizeMultiple(
        image: frameFile,
        limit: 3,
      );
      final people =
          results
              .where((result) => result.isMatch)
              .map(
                (result) =>
                    result.template?.label ??
                    result.template?.id ??
                    'Known person',
              )
              .toSet()
              .toList()
            ..sort();
      if (!mounted) {
        return;
      }
      setState(() {
        _recognizedPeople = people;
        _faceStatus = people.isEmpty
            ? 'Face detected; no enrolled match'
            : 'Recognized: ${people.join(', ')}';
      });
      _announcePeopleChange(people);
    } on FaceDetectionException catch (error) {
      if (mounted) {
        setState(() {
          _recognizedPeople = const [];
          _faceStatus = error.message;
        });
      }
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _faceStatus = 'Face recognition failed: $error');
      }
    }
  }

  void _announceOcrChange(String text) {
    if (text.isEmpty || text == _lastSpokenOcr) {
      return;
    }
    _lastSpokenOcr = text;
    final shortText = text.length > 120 ? '${text.substring(0, 120)}…' : text;
    _enqueueCameraSpeech('Text: $shortText');
  }

  void _announcePeopleChange(List<String> people) {
    if (people.isEmpty) {
      _lastSpokenPeople = null;
      return;
    }
    final names = people.join(', ');
    if (names == _lastSpokenPeople) {
      return;
    }
    _lastSpokenPeople = names;
    _enqueueCameraSpeech(
      people.length == 1
          ? 'Recognized ${people.single}'
          : 'Recognized ${people.join(' and ')}',
    );
  }

  void _enqueueCameraSpeech(String message) {
    final now = DateTime.now();
    if (_lastCameraSpeechAt != null &&
        now.difference(_lastCameraSpeechAt!) < const Duration(seconds: 12)) {
      return;
    }
    _lastCameraSpeechAt = now;
    _speechQueue
      ..navigationMode = _navigationMode
      ..enqueue(message, highPriority: false);
  }

  void _speakDetectedText() {
    if (_recognizedText.isEmpty) {
      _showMessage('No text is currently visible to read.');
      return;
    }
    if (_navigationMode) {
      _showMessage(
        'Text reading is paused during navigation to avoid overlapping Maps.',
      );
      return;
    }
    final text = _recognizedText.length > 240
        ? '${_recognizedText.substring(0, 240)}…'
        : _recognizedText;
    _speechQueue
      ..navigationMode = false
      ..enqueue('Text: $text', highPriority: false);
  }

  Future<void> _enrollCurrentFace() async {
    final recognizer = _faceRecognition;
    final frameFile = _latestCameraFrameFile;
    final name = _personNameController.text.trim();
    if (recognizer == null || frameFile == null) {
      _showMessage('Start the camera and wait for an image before enrolling.');
      return;
    }
    if (name.isEmpty) {
      _showMessage('Enter the person’s name before enrolling.');
      return;
    }
    if (_processingCameraFrame) {
      _showMessage('Wait for the current camera frame to finish processing.');
      return;
    }

    _enrollingFace = true;
    try {
      final id =
          '${name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-')}-'
          '${DateTime.now().microsecondsSinceEpoch}';
      await recognizer.register(
        image: frameFile,
        id: id,
        label: name,
        metadata: const {'source': 'esp32cam'},
      );
      _personNameController.clear();
      await _refreshEnrolledFaces();
      if (mounted) {
        _showMessage('$name enrolled on this phone.');
      }
    } on FaceRegistrationException catch (error) {
      _showMessage('Could not enroll face: ${error.message}');
    } on Exception catch (error) {
      _showMessage('Face enrollment failed: $error');
    } finally {
      _enrollingFace = false;
    }
  }

  Future<void> _refreshEnrolledFaces() async {
    final recognizer = _faceRecognition;
    if (recognizer == null) {
      return;
    }
    try {
      final faces = await recognizer.listTemplates();
      if (mounted) {
        setState(() {
          _enrolledFaces = faces;
          _faceStatus = 'Ready; ${faces.length} enrolled';
        });
      }
    } on Exception catch (error) {
      if (mounted) {
        setState(() => _faceStatus = 'Could not load enrolled faces: $error');
      }
    }
  }

  Future<void> _deleteEnrolledFace(FaceTemplate face) async {
    try {
      await _faceRecognition?.deleteTemplate(face.id);
      await _refreshEnrolledFaces();
    } on Exception catch (error) {
      _showMessage('Could not remove ${face.label ?? face.id}: $error');
    }
  }

  void _showMessage(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _formatDistance(double? value) =>
      value == null ? '-- cm' : '${value.toStringAsFixed(0)} cm';

  @override
  Widget build(BuildContext context) {
    final reading = _reading;
    final state = reading?.state ?? 'waiting';
    final stateColor = switch (state) {
      'danger' => Colors.red,
      'warning' => Colors.orange,
      'clear' => Colors.green,
      _ => Colors.grey,
    };

    return Scaffold(
      appBar: AppBar(title: const Text('WalkAid companion')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Bluetooth speaker',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Pair WalkAid-Speaker in Android Bluetooth settings. '
                    'Then check that Android routes media audio to it.',
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonal(
                        onPressed: _openBluetoothSettings,
                        child: const Text('Pair speaker'),
                      ),
                      OutlinedButton(
                        onPressed: _verifyA2dpRoute,
                        child: const Text('Verify A2DP route'),
                      ),
                    ],
                  ),
                  Text(
                    _a2dpRouteActive
                        ? 'A2DP route active'
                        : 'Route not verified',
                  ),
                ],
              ),
            ),
          ),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Obstacle sensors',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 8),
                  Text(_bleStatus),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _DistanceValue(
                        label: 'Left',
                        value: _formatDistance(reading?.leftCm),
                      ),
                      _DistanceValue(
                        label: 'Right',
                        value: _formatDistance(reading?.rightCm),
                      ),
                      _DistanceValue(
                        label: 'Down',
                        value: _formatDistance(reading?.downCm),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'State: ${state.toUpperCase()}',
                    style: TextStyle(
                      color: stateColor,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton(
                    onPressed: _busy
                        ? null
                        : _sensorLinkActive
                        ? _stopSensorLink
                        : _startSensorLink,
                    child: Text(
                      !_sensorLinkActive
                          ? 'Connect sensor over BLE'
                          : _connectionSubscription == null
                          ? 'Stop sensor search'
                          : 'Disconnect sensor',
                    ),
                  ),
                  Text('Speaker volume: ${_volumePercent.round()}%'),
                  Slider(
                    min: 0,
                    max: 60,
                    divisions: 60,
                    value: _volumePercent,
                    label: '${_volumePercent.round()}%',
                    onChanged: (value) {
                      setState(() => _volumePercent = value);
                    },
                    onChangeEnd: _setVolume,
                  ),
                ],
              ),
            ),
          ),
          Card(
            child: SwitchListTile(
              title: const Text('Navigation mode'),
              subtitle: const Text(
                'While navigating, only brief high-priority safety alerts are '
                'spoken. Google Maps voice remains enabled.',
              ),
              value: _navigationMode,
              onChanged: (enabled) {
                setState(() => _navigationMode = enabled);
                _speechQueue.navigationMode = enabled;
              },
            ),
          ),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'ESP32-CAM',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Enter its address or discover esp32cam.local. Live images '
                    'are processed on this phone for text and enrolled faces.',
                  ),
                  Text(_cameraAddress),
                  TextField(
                    controller: _cameraUrlController,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: 'Camera URL',
                      hintText: 'http://esp32cam.local',
                    ),
                  ),
                  Wrap(
                    spacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: _discoverCamera,
                        child: const Text('Find esp32cam.local'),
                      ),
                      FilledButton.tonal(
                        onPressed: _cameraActive
                            ? _stopCameraLive
                            : _startCameraLive,
                        child: Text(
                          _cameraActive
                              ? 'Stop live reading'
                              : 'Start live reading',
                        ),
                      ),
                    ],
                  ),
                  Text(_cameraStatus),
                  if (_latestCameraFrame != null) ...[
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.memory(
                        _latestCameraFrame!,
                        height: 190,
                        width: double.infinity,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Text(
                    'OCR: ${_recognizedText.isEmpty ? 'No text yet' : _recognizedText}',
                  ),
                  OutlinedButton.icon(
                    onPressed: _speakDetectedText,
                    icon: const Icon(Icons.volume_up),
                    label: const Text('Read detected text'),
                  ),
                  const Divider(),
                  Text('Face recognition: $_faceStatus'),
                  Text(
                    _recognizedPeople.isEmpty
                        ? 'No enrolled person matched'
                        : 'In view: ${_recognizedPeople.join(', ')}',
                  ),
                  TextField(
                    controller: _personNameController,
                    textCapitalization: TextCapitalization.words,
                    decoration: const InputDecoration(
                      labelText: 'Name to enroll from current camera frame',
                    ),
                  ),
                  FilledButton.tonal(
                    onPressed: _enrollCurrentFace,
                    child: const Text('Enroll person'),
                  ),
                  if (_enrolledFaces.isNotEmpty)
                    ExpansionTile(
                      title: Text('Enrolled people (${_enrolledFaces.length})'),
                      children: [
                        for (final face in _enrolledFaces)
                          ListTile(
                            title: Text(face.label ?? face.id),
                            trailing: IconButton(
                              tooltip: 'Remove enrolled face',
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () => _deleteEnrolledFace(face),
                            ),
                          ),
                      ],
                    ),
                  const Text(
                    'Face templates stay in this phone’s app storage. '
                    'Recognition can be wrong; use consented enrollments and '
                    'do not rely on it for safety-critical decisions.',
                  ),
                ],
              ),
            ),
          ),
          const _SetupGuide(),
        ],
      ),
    );
  }
}

class _DistanceValue extends StatelessWidget {
  const _DistanceValue({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Text(label),
      Text(value, style: Theme.of(context).textTheme.titleMedium),
    ],
  );
}

class _SetupGuide extends StatelessWidget {
  const _SetupGuide();

  @override
  Widget build(BuildContext context) => const Card(
    child: Padding(
      padding: EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Google Maps audio setup', style: TextStyle(fontSize: 20)),
          SizedBox(height: 8),
          Text(
            'In Google Maps open Settings > Navigation settings > '
            'Play voice over Bluetooth and turn it on. Keep the navigation '
            'voice level on. Also select WalkAid-Speaker as the phone’s '
            'Bluetooth media output.',
          ),
          SizedBox(height: 8),
          Text(
            'Phone speech uses Android navigation/media audio attributes. '
            'Keep alerts short; navigation mode suppresses routine speech '
            'so safety messages do not compete with Maps.',
          ),
        ],
      ),
    ),
  );
}
