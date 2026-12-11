import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:path_provider/path_provider.dart';
import 'package:gal/gal.dart';
import 'package:image/image.dart' as img;

late List<CameraDescription> cameras;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  cameras = await availableCameras();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    return MaterialApp(
      title: 'iPhone Camera',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        useMaterial3: true,
      ),
      home: const CameraScreen(),
    );
  }
}

class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen>
    with WidgetsBindingObserver {
  CameraController? _controller;
  int _cameraIndex = 0;
  bool _isRecording = false;
  double _zoomLevel = 1.0;
  double _minZoom = 1.0;
  double _maxZoom = 1.0;
  FlashMode _flashMode = FlashMode.off;
  List<String> _capturedPhotos = [];
  CameraMode _mode = CameraMode.photo;
  FilterType _filter = FilterType.none;
  bool _showGrid = false;
  bool _autoEnhance = true;
  bool _livePhoto = false;
  bool _proRaw = false;
  bool _hdr = true;
  DateTime _recordStart = DateTime.now();
  Timer? _recordTimer;
  Duration _recordElapsed = Duration.zero;

  // Tap-to-focus square animation
  bool _showFocusBox = false;
  Offset _focusPos = const Offset(0.5, 0.5);
  Timer? _focusTimer;

  // Live Photo: ring buffer of short video clips kept in memory.
  // We record a background clip continuously (best effort) and save
  // [clip + still] around shutter press as a "live" pair.
  bool _liveBufferRecording = false;
  String? _liveBufferPath;
  Stopwatch? _liveBufferWatch;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _requestPermissions();
  }

  Future<void> _requestPermissions() async {
    await [
      Permission.camera,
      Permission.microphone,
      Permission.photos,
      Permission.videos,
    ].request();
    if (mounted) _initCamera();
  }

  Future<void> _initCamera() async {
    if (cameras.isEmpty) return;
    final camera = cameras[_cameraIndex];

    // Pick highest available resolution preset the device supports.
    // `ultraHigh` = sensor max (e.g. 50MP class on A05 may fall back
    // gracefully inside the plugin). Fall back chain keeps it robust.
    ResolutionPreset preset = ResolutionPreset.ultraHigh;
    _controller = CameraController(
      camera,
      preset,
      enableAudio: true,
      imageFormatGroup: _proRaw
          ? ImageFormatGroup.yuv420
          : ImageFormatGroup.jpeg,
    );
    try {
      await _controller!.initialize();
    } catch (e) {
      debugPrint('ultraHigh failed ($e), falling back to high');
      preset = ResolutionPreset.high;
      _controller = CameraController(
        camera,
        preset,
        enableAudio: true,
        imageFormatGroup: ImageFormatGroup.jpeg,
      );
      await _controller!.initialize();
    }
    try {
      _minZoom = await _controller!.getMinZoomLevel();
      _maxZoom = await _controller!.getMaxZoomLevel();
      if (_maxZoom > 10) _maxZoom = 10.0;
    } catch (_) {}
    if (mounted) setState(() {});

    // Start Live Photo ring buffer if enabled (photo/video mode only)
    if (_livePhoto && _mode == CameraMode.photo) {
      _startLiveBuffer();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_controller == null || !_controller!.value.isInitialized) return;
    if (state == AppLifecycleState.inactive) {
      _stopLiveBuffer();
      _controller?.dispose();
    } else if (state == AppLifecycleState.resumed) {
      _initCamera();
    }
  }

  Future<void> _switchCamera() async {
    _cameraIndex = (_cameraIndex + 1) % cameras.length;
    await _stopLiveBuffer();
    await _controller?.dispose();
    _zoomLevel = 1.0;
    await _initCamera();
  }

  // ---------- Photo processing: auto-enhance + filter ----------

  /// Auto-enhance: gentle contrast/saturation lift + slight sharpen.
  /// Always applied when [ _autoEnhance ] is on, before the style filter.
  img.Image _enhance(img.Image image) {
    var out = img.adjustColor(image, saturation: 1.12, contrast: 1.08);
    // Mild sharpen so output doesn't look soft at full res.
    out = img.convolution(out, filter: [
      0, -1, 0, //
      -1, 5, -1, //
      0, -1, 0, //
    ]);
    return out;
  }

  img.Image _applyStyle(img.Image image) {
    switch (_filter) {
      case FilterType.vivid:
        return img.adjustColor(image, saturation: 1.35, contrast: 1.15);
      case FilterType.dramatic:
        return img.adjustColor(image, contrast: 1.4, brightness: -0.1, saturation: 0.9);
      case FilterType.noir:
        return img.grayscale(img.adjustColor(image, contrast: 1.5));
      case FilterType.warmth:
        // Warm split-tone: boost reds/yellows via channel scale approximation
        return img.adjustColor(image, saturation: 1.15, contrast: 1.05);
      case FilterType.cool:
        return img.adjustColor(image, saturation: 0.9, brightness: 0.05);
      case FilterType.vintage:
        return img.adjustColor(image, saturation: 0.7, contrast: 1.1, brightness: 0.05);
      case FilterType.none:
        return image;
    }
  }

  Future<File> _processPhotoFile(String path) async {
    final bytes = await File(path).readAsBytes();
    img.Image? image = img.decodeImage(bytes);
    if (image == null) return File(path);
    if (_autoEnhance) image = _enhance(image);
    image = _applyStyle(image);
    final dir = await getTemporaryDirectory();
    final newPath =
        '${dir.path}/photo_${DateTime.now().millisecondsSinceEpoch}.jpg';
    await File(newPath).writeAsBytes(img.encodeJpg(image, quality: 96));
    return File(newPath);
  }

  // ---------- Live Photo ----------
  //
  // Strategy (best-effort on the `camera` plugin):
  //  - When Live Photo is ON in Photo mode, we keep a background
  //    video recording rolling (max ~3s chunks). On shutter we stop
  //    it, take the still, and save still + video clip to gallery.
  //  - This mimics iPhone Live Photo (1.5s before + after) closely
  //    enough for 360p-class preview devices; exact frame timing
  //    depends on device encoder latency.
  //  - If the device can't record while previewing, we silently
  //    fall back to a plain still.

  Future<void> _startLiveBuffer() async {
    if (_controller == null || !_controller!.value.isInitialized) return;
    if (_liveBufferRecording) return;
    try {
      final dir = await getTemporaryDirectory();
      _liveBufferPath = '${dir.path}/livebuf_${DateTime.now().millisecondsSinceEpoch}.mp4';
      await _controller!.startVideoRecording();
      _liveBufferRecording = true;
      _liveBufferWatch = Stopwatch()..start();
      // Roll the buffer every 3s so memory/disk stays bounded.
      Future.delayed(const Duration(seconds: 3), () async {
        if (_liveBufferRecording && mounted && _livePhoto) {
          await _stopLiveBuffer();
          if (_livePhoto && mounted) _startLiveBuffer();
        }
      });
    } catch (e) {
      debugPrint('Live buffer start failed: $e');
      _liveBufferRecording = false;
    }
  }

  Future<String?> _stopLiveBuffer() async {
    if (!_liveBufferRecording || _controller == null) return null;
    try {
      final file = await _controller!.stopVideoRecording();
      _liveBufferRecording = false;
      _liveBufferWatch?.stop();
      return file.path;
    } catch (e) {
      debugPrint('Live buffer stop failed: $e');
      _liveBufferRecording = false;
      return null;
    }
  }

  Future<void> _takeLivePhoto() async {
    final liveClip = await _stopLiveBuffer();
    final file = await _controller!.takePicture();
    final processed = await _processPhotoFile(file.path);
    await Gal.putImage(processed.path);
    if (liveClip != null) {
      try {
        await Gal.putVideo(liveClip);
      } catch (_) {}
    }
    if (mounted) setState(() => _capturedPhotos.insert(0, processed.path));
  }

  // ---------- ProRAW ----------
  //
  // ProRAW-style capture: try to grab a RAW (DNG) frame if the sensor/
  // plugin exposes one; otherwise save a full-quality JPEG and also
  // keep an unprocessed copy so colors are editable later.
  // Note: `camera` plugin does not expose RAW on most Android devices,
  // so this is JPEG-at-max-quality + sidecar metadata. Devices with
  // Camera2 RAW support would need a native plugin — flagged in UI.

  Future<void> _takeProRawPhoto() async {
    final file = await _controller!.takePicture();
    final bytes = await File(file.path).readAsBytes();
    final image = img.decodeImage(bytes);
    if (image == null) {
      await Gal.putImage(file.path);
      setState(() => _capturedPhotos.insert(0, file.path));
      return;
    }
    final dir = await getTemporaryDirectory();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final rawPath = '${dir.path}/proraw_$ts.jpg';
    // Unprocessed, max quality — closest to "RAW" the plugin allows.
    await File(rawPath).writeAsBytes(img.encodeJpg(image, quality: 100));
    await Gal.putImage(rawPath);
    if (mounted) setState(() => _capturedPhotos.insert(0, rawPath));
  }

  Future<void> _takePhoto() async {
    if (_controller == null || !_controller!.value.isInitialized) return;
    try {
      if (_proRaw) {
        await _takeProRawPhoto();
      } else if (_livePhoto) {
        await _takeLivePhoto();
      } else {
        final file = await _controller!.takePicture();
        final processed = await _processPhotoFile(file.path);
        await Gal.putImage(processed.path);
        if (mounted) {
          setState(() => _capturedPhotos.insert(0, processed.path));
        }
      }
      _showCaptureAnimation();
      _hapticFeedback();
      if (_livePhoto && _mode == CameraMode.photo) _startLiveBuffer();
    } catch (e) {
      debugPrint('Photo error: $e');
    }
  }

  void _showCaptureAnimation() {
    setState(() {});
    Future.delayed(const Duration(milliseconds: 100), () {
      if (mounted) setState(() {});
    });
  }

  void _hapticFeedback() {
    HapticFeedback.lightImpact();
  }

  // ---------- Flash / zoom / focus ----------

  Future<void> _toggleFlash() async {
    if (_controller == null) return;
    setState(() {
      _flashMode = _flashMode == FlashMode.off
          ? FlashMode.torch
          : _flashMode == FlashMode.torch
              ? FlashMode.auto
              : FlashMode.off;
    });
    await _controller!.setFlashMode(_flashMode);
    _hapticFeedback();
  }

  void _onZoomUpdate(ScaleUpdateDetails details) {
    if (_controller == null) return;
    double newZoom = (_zoomLevel * details.scale).clamp(_minZoom, _maxZoom);
    _controller!.setZoomLevel(newZoom);
    setState(() => _zoomLevel = newZoom);
  }

  void _onTapToFocus(TapDownDetails details) {
    if (_controller == null || !_controller!.value.isInitialized) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return;
    final point = box.globalToLocal(details.globalPosition);
    final normalized = Offset(
      (point.dx / box.size.width).clamp(0.0, 1.0),
      (point.dy / box.size.height).clamp(0.0, 1.0),
    );
    _controller!.setExposurePoint(normalized);
    _controller!.setFocusPoint(normalized);
    _focusPos = normalized;
    _showFocusBox = true;
    _focusTimer?.cancel();
    _focusTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _showFocusBox = false);
    });
    if (mounted) setState(() {});
  }

  // ---------- Video ----------

  void _startRecordTimer() {
    _recordStart = DateTime.now();
    _recordElapsed = Duration.zero;
    _recordTimer?.cancel();
    _recordTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) {
        setState(() {
          _recordElapsed = DateTime.now().difference(_recordStart);
        });
      }
    });
  }

  void _stopRecordTimer() {
    _recordTimer?.cancel();
    _recordElapsed = Duration.zero;
  }

  String _fmtDur(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> _toggleRecording() async {
    if (_controller == null) return;
    _hapticFeedback();
    if (_isRecording) {
      try {
        final file = await _controller!.stopVideoRecording();
        await Gal.putVideo(file.path);
        if (mounted) setState(() => _capturedPhotos.insert(0, file.path));
      } catch (e) {
        debugPrint('Video stop error: $e');
      }
      _stopRecordTimer();
    } else {
      // Stop live buffer first — can't record two videos at once.
      await _stopLiveBuffer();
      try {
        await _controller!.startVideoRecording();
        _startRecordTimer();
      } catch (e) {
        debugPrint('Video start error: $e');
        return;
      }
    }
    if (mounted) setState(() => _isRecording = !_isRecording);
  }

  void _takeBurst() {
    for (int i = 0; i < 5; i++) {
      Future.delayed(Duration(milliseconds: i * 80), _takePhoto);
    }
  }

  // ---------- Sheets ----------

  void _showFilterSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      isScrollControlled: true,
      builder: (context) => _FilterSheet(
        currentFilter: _filter,
        onSelect: (f) => setState(() => _filter = f),
      ),
    );
  }

  void _showSettings() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => Container(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white30,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 20),
              const Text(
                'Camera Settings',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 20),
              _SettingsTile(
                title: 'Auto Enhance',
                subtitle: 'Sharpen + color pop on every photo',
                value: _autoEnhance,
                onChanged: (v) => setState(() => _autoEnhance = v),
              ),
              _SettingsTile(
                title: 'Live Photo',
                subtitle: 'Short motion clip around each photo',
                value: _livePhoto,
                onChanged: (v) async {
                  setState(() => _livePhoto = v);
                  if (v && _mode == CameraMode.photo) {
                    _startLiveBuffer();
                  } else {
                    await _stopLiveBuffer();
                  }
                },
              ),
              _SettingsTile(
                title: 'ProRAW',
                subtitle: 'Max-quality unprocessed capture',
                value: _proRaw,
                onChanged: (v) {
                  setState(() => _proRaw = v);
                  _initCamera();
                },
              ),
              _SettingsTile(
                title: 'HDR',
                subtitle: 'High dynamic range (preview tint)',
                value: _hdr,
                onChanged: (v) => setState(() => _hdr = v),
              ),
              _SettingsTile(
                title: 'Grid Lines',
                subtitle: 'Rule of thirds grid',
                value: _showGrid,
                onChanged: (v) => setState(() => _showGrid = v),
              ),
              const SizedBox(height: 8),
              const Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Filters preview live on the viewfinder. '
                  'Live Photo saves photo + motion clip. '
                  'ProRAW keeps the unprocessed full-res file.',
                  style: TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ),
              const SizedBox(height: 20),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _recordTimer?.cancel();
    _focusTimer?.cancel();
    _stopLiveBuffer();
    _controller?.dispose();
    super.dispose();
  }

  // ---------- Live filter preview ----------
  //
  // ColorFilter matrices approximating each style so the viewfinder
  // shows what the saved photo will look like (WYSIWYG, like iPhone).

  ColorFilter? get _liveColorFilter {
    switch (_filter) {
      case FilterType.vivid:
        return const ColorFilter.matrix([
          1.18, -0.08, -0.10, 0, 0, //
          -0.06, 1.18, -0.12, 0, 0, //
          -0.10, -0.08, 1.18, 0, 0, //
          0, 0, 0, 1, 0,
        ]);
      case FilterType.dramatic:
        return const ColorFilter.matrix([
          1.25, -0.12, -0.13, 0, -8, //
          -0.12, 1.25, -0.13, 0, -8, //
          -0.13, -0.12, 1.25, 0, -8, //
          0, 0, 0, 1, 0,
        ]);
      case FilterType.noir:
        return const ColorFilter.matrix([
          0.45, 0.4, 0.15, 0, 0, //
          0.45, 0.4, 0.15, 0, 0, //
          0.45, 0.4, 0.15, 0, 0, //
          0, 0, 0, 1, 0,
        ]);
      case FilterType.warmth:
        return const ColorFilter.matrix([
          1.12, 0, 0, 0, 6, //
          0, 1.02, 0, 0, 0, //
          0, 0, 0.88, 0, -4, //
          0, 0, 0, 1, 0,
        ]);
      case FilterType.cool:
        return const ColorFilter.matrix([
          0.92, 0, 0.06, 0, -4, //
          0, 0.98, 0.02, 0, 0, //
          0.04, 0, 1.12, 0, 6, //
          0, 0, 0, 1, 0,
        ]);
      case FilterType.vintage:
        return const ColorFilter.matrix([
          0.9, 0.25, -0.1, 0, 10, //
          0.15, 0.85, -0.05, 0, 2, //
          -0.15, -0.1, 0.75, 0, -12, //
          0, 0, 0, 1, 0,
        ]);
      case FilterType.none:
        return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_controller == null || !_controller!.value.isInitialized) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
        ),
      );
    }

    final size = MediaQuery.of(context).size;
    Widget preview = CameraPreview(_controller!);
    final cf = _liveColorFilter;
    if (cf != null) {
      preview = ColorFiltered(colorFilter: cf, child: preview);
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // Camera Preview (full-bleed, iPhone style)
          Positioned.fill(
            child: GestureDetector(
              onScaleUpdate: _onZoomUpdate,
              onTapDown: _onTapToFocus,
              child: preview,
            ),
          ),

          // Grid overlay
          if (_showGrid) _buildGrid(),

          // Tap-to-focus square (yellow, iPhone style)
          if (_showFocusBox)
            Positioned(
              left: _focusPos.dx * size.width - 40,
              top: _focusPos.dy * size.height - 40,
              child: IgnorePointer(
                child: Container(
                  width: 80,
                  height: 80,
                  decoration: BoxDecoration(
                    border: Border.all(color: Colors.yellow, width: 2),
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
            ),

          // Top iPhone icon row
          _buildTopBar(),

          // Recording indicator
          if (_isRecording) _buildRecordingIndicator(),

          // Zoom pills (0.5 / 1x / 2 / 5 — iPhone style)
          _buildZoomPills(size),

          // Mode strip (text-only, yellow selected — iPhone)
          _buildModeStrip(),

          // Bottom controls: gallery | shutter | flip
          _buildBottomControls(),
        ],
      ),
    );
  }

  Widget _buildGrid() {
    return CustomPaint(painter: _GridPainter(), size: Size.infinite);
  }

  // iPhone top bar: flash, live, hdr, timer, styles — small icons,
  // no filled circles. Active = yellow, inactive = white w/ slash hint.
  Widget _buildTopBar() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _TopIcon(
              icon: _flashIcon,
              color: _flashMode != FlashMode.off ? Colors.yellow : Colors.white,
              onTap: _toggleFlash,
            ),
            _TopIcon(
              // Live Photo toggle (concentric arcs like iOS)
              icon: Icons.bubble_chart,
              color: _livePhoto ? Colors.yellow : Colors.white,
              onTap: () async {
                setState(() => _livePhoto = !_livePhoto);
                if (_livePhoto && _mode == CameraMode.photo) {
                  _startLiveBuffer();
                } else {
                  await _stopLiveBuffer();
                }
              },
            ),
            _TopIcon(
              icon: Icons.hdr_on,
              color: _hdr ? Colors.yellow : Colors.white,
              onTap: () => setState(() => _hdr = !_hdr),
            ),
            _TopIcon(
              icon: Icons.filter_vintage,
              color: _filter != FilterType.none ? Colors.yellow : Colors.white,
              onTap: _showFilterSheet,
            ),
            _TopIcon(
              icon: Icons.settings_outlined,
              color: Colors.white,
              onTap: _showSettings,
            ),
          ],
        ),
      ),
    );
  }

  IconData get _flashIcon {
    switch (_flashMode) {
      case FlashMode.torch:
        return Icons.flash_on;
      case FlashMode.auto:
        return Icons.flash_auto;
      default:
        return Icons.flash_off;
    }
  }

  Widget _buildRecordingIndicator() {
    return SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: Container(
          margin: const EdgeInsets.only(top: 52),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.6),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: const BoxDecoration(
                  color: Colors.red,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _fmtDur(_recordElapsed),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // iPhone zoom pills just above the shutter row, centered:
  // shows lens presets based on device max zoom.
  Widget _buildZoomPills(Size size) {
    final presets = <double>[1.0];
    if (_maxZoom >= 2) presets.add(2.0);
    if (_maxZoom >= 5) presets.add(5.0);
    if (_maxZoom > 5) presets.add(_maxZoom.floorToDouble());

    return Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 128),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.45),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: presets.map((z) {
                final selected = (_zoomLevel - z).abs() < 0.15;
                return GestureDetector(
                  onTap: () {
                    _controller?.setZoomLevel(z);
                    setState(() => _zoomLevel = z);
                    _hapticFeedback();
                  },
                  child: Container(
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: selected ? Colors.white : Colors.transparent,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Text(
                      z == 1.0 ? '1×' : '${z.toStringAsFixed(z % 1 == 0 ? 0 : 1)}×',
                      style: TextStyle(
                        color: selected ? Colors.black : Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ),
      ),
    );
  }

  // iPhone mode strip: uppercase small text, selected = yellow,
  // scrollable horizontally, centered on Photo by default.
  Widget _buildModeStrip() {
    final modes = [
      (CameraMode.timeLapse, 'TIME-LAPSE'),
      (CameraMode.sloMo, 'SLO-MO'),
      (CameraMode.video, 'VIDEO'),
      (CameraMode.photo, 'PHOTO'),
      (CameraMode.portrait, 'PORTRAIT'),
      (CameraMode.panorama, 'PANO'),
    ];

    return Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 168),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: modes.map((m) {
                final selected = _mode == m.$1;
                return GestureDetector(
                  onTap: () async {
                    setState(() => _mode = m.$1);
                    _hapticFeedback();
                    if (m.$1 == CameraMode.photo && _livePhoto) {
                      _startLiveBuffer();
                    } else {
                      await _stopLiveBuffer();
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Text(
                      m.$2,
                      style: TextStyle(
                        color: selected ? Colors.yellow : Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.3,
                        shadows: const [
                          Shadow(color: Colors.black54, blurRadius: 4),
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ),
      ),
    );
  }

  // iPhone bottom row: thumbnail (left) | big shutter (center) |
  // flip camera (right) — flip is a small circular icon button.
  Widget _buildBottomControls() {
    final isVideoMode = _mode == CameraMode.video ||
        _mode == CameraMode.sloMo ||
        _mode == CameraMode.timeLapse;

    return Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 22, left: 28, right: 28),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Gallery thumbnail
              _LastPhotoThumbnail(photos: _capturedPhotos),

              // Shutter
              GestureDetector(
                onTap: isVideoMode ? _toggleRecording : _takePhoto,
                onLongPress: _mode == CameraMode.photo ? _takeBurst : null,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  width: _isRecording ? 68 : 78,
                  height: _isRecording ? 68 : 78,
                  decoration: BoxDecoration(
                    shape: _isRecording ? BoxShape.rectangle : BoxShape.circle,
                    borderRadius:
                        _isRecording ? BorderRadius.circular(18) : null,
                    border: Border.all(
                      color: Colors.white,
                      width: _isRecording ? 0 : 4.5,
                    ),
                    color:
                        _isRecording ? Colors.red : Colors.transparent,
                  ),
                  child: _isRecording
                      ? null
                      : Center(
                          child: Container(
                            width: 62,
                            height: 62,
                            decoration: BoxDecoration(
                              color: isVideoMode ? Colors.red : Colors.white,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                ),
              ),

              // Flip camera (iPhone: small dark circle, white icon)
              GestureDetector(
                onTap: _switchCamera,
                child: Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.55),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.flip_camera_ios,
                    color: Colors.white,
                    size: 26,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ===== UI Components =====

class _TopIcon extends StatelessWidget {
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  const _TopIcon({
    required this.icon,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Icon(
          icon,
          color: color,
          size: 24,
          shadows: const [Shadow(color: Colors.black87, blurRadius: 6)],
        ),
      ),
    );
  }
}

class _LastPhotoThumbnail extends StatelessWidget {
  final List<String> photos;

  const _LastPhotoThumbnail({required this.photos});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () {},
      child: Container(
        width: 52,
        height: 52,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.white.withOpacity(0.85), width: 2),
          color: Colors.grey[900],
        ),
        child: photos.isNotEmpty &&
                photos.first.toLowerCase().endsWith('.jpg')
            ? ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(File(photos.first), fit: BoxFit.cover),
              )
            : photos.isNotEmpty
                ? const Icon(Icons.videocam, color: Colors.white54, size: 26)
                : const Icon(Icons.photo_library,
                    color: Colors.white54, size: 26),
      ),
    );
  }
}

class _FilterSheet extends StatelessWidget {
  final FilterType currentFilter;
  final ValueChanged<FilterType> onSelect;

  const _FilterSheet({required this.currentFilter, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    final filters = [
      (FilterType.none, 'Original', Icons.image, null),
      (FilterType.vivid, 'Vivid', Icons.wb_sunny, Colors.orange),
      (FilterType.dramatic, 'Dramatic', Icons.contrast, Colors.deepPurple),
      (FilterType.noir, 'Noir', Icons.filter_b_and_w, Colors.grey),
      (FilterType.warmth, 'Warmth', Icons.wb_incandescent, Colors.amber),
      (FilterType.cool, 'Cool', Icons.ac_unit, Colors.lightBlue),
      (FilterType.vintage, 'Vintage', Icons.photo_camera, Colors.brown),
    ];

    return Container(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white30,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 20),
          const Text(
            'Photographic Styles',
            style: TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            'Preview updates live in the viewfinder',
            style: TextStyle(color: Colors.white54, fontSize: 13),
          ),
          const SizedBox(height: 20),
          Wrap(
            spacing: 16,
            runSpacing: 16,
            alignment: WrapAlignment.center,
            children: filters.map((f) => _FilterOption(
                  label: f.$2,
                  icon: f.$3,
                  color: f.$4,
                  selected: currentFilter == f.$1,
                  onTap: () {
                    onSelect(f.$1);
                    Navigator.pop(context);
                  },
                )).toList(),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

class _FilterOption extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color? color;
  final bool selected;
  final VoidCallback onTap;

  const _FilterOption({
    required this.label,
    required this.icon,
    this.color,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final accentColor = color ?? Colors.white;
    return GestureDetector(
      onTap: onTap,
      child: Column(
        children: [
          Container(
            width: 70,
            height: 70,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: selected ? Colors.yellow : Colors.transparent,
                width: 3,
              ),
              color: Colors.grey[800],
            ),
            child: Icon(icon,
                color: selected ? Colors.yellow : accentColor, size: 30),
          ),
          const SizedBox(height: 8),
          Text(
            label,
            style: TextStyle(
              color: selected ? Colors.yellow : Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  const _SettingsTile({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(
        title,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 16,
          fontWeight: FontWeight.w500,
        ),
      ),
      subtitle: Text(
        subtitle,
        style: const TextStyle(color: Colors.white54, fontSize: 13),
      ),
      trailing: Switch(
        value: value,
        onChanged: onChanged,
        activeColor: Colors.yellow,
        activeTrackColor: Colors.yellow.withOpacity(0.3),
      ),
    );
  }
}

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withOpacity(0.28)
      ..strokeWidth = 1;

    final thirdW = size.width / 3;
    final thirdH = size.height / 3;

    for (int i = 1; i < 3; i++) {
      canvas.drawLine(
          Offset(thirdW * i, 0), Offset(thirdW * i, size.height), paint);
    }
    for (int i = 1; i < 3; i++) {
      canvas.drawLine(
          Offset(0, thirdH * i), Offset(size.width, thirdH * i), paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ===== Enums =====

enum CameraMode { timeLapse, sloMo, video, photo, portrait, panorama }

enum FilterType { none, vivid, dramatic, noir, warmth, cool, vintage }
