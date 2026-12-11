import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:path_provider/path_provider.dart';
import 'package:gallery_saver/gallery_saver.dart';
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

class _CameraScreenState extends State<CameraScreen> with WidgetsBindingObserver {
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
    _controller = CameraController(
      camera,
      ResolutionPreset.high,
      enableAudio: true,
      imageFormatGroup: ImageFormatGroup.jpeg,
    );
    try {
      await _controller!.initialize();
      _minZoom = await _controller!.getMinZoomLevel();
      _maxZoom = await _controller!.getMaxZoomLevel();
      // Samsung A05 often supports up to 10x digital zoom
      _maxZoom = _maxZoom > 10 ? 10.0 : _maxZoom;
      if (mounted) setState(() {});
    } catch (e) {
      debugPrint('Camera init error: $e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_controller == null || !_controller!.value.isInitialized) return;
    if (state == AppLifecycleState.inactive) {
      _controller?.dispose();
    } else if (state == AppLifecycleState.resumed) {
      _initCamera();
    }
  }

  Future<void> _switchCamera() async {
    _cameraIndex = (_cameraIndex + 1) % cameras.length;
    await _controller?.dispose();
    await _initCamera();
  }

  Future<void> _takePhoto() async {
    if (_controller == null || !_controller!.value.isInitialized) return;
    try {
      final file = await _controller!.takePicture();
      final enhanced = await _applyFilter(file.path);
      await GallerySaver.saveImage(enhanced.path);
      setState(() => _capturedPhotos.insert(0, enhanced.path));
      _showCaptureAnimation();
      _hapticFeedback();
    } catch (e) {
      debugPrint('Photo error: $e');
    }
  }

  Future<File> _applyFilter(String path) async {
    final bytes = await File(path).readAsBytes();
    img.Image? image = img.decodeImage(bytes);
    if (image == null) return File(path);
    
    switch (_filter) {
      case FilterType.vivid:
        image = img.adjustColor(image, saturation: 1.35, contrast: 1.15);
        break;
      case FilterType.dramatic:
        image = img.adjustColor(image, contrast: 1.4, brightness: -0.1, saturation: 0.9);
        break;
      case FilterType.noir:
        image = img.grayscale(img.adjustColor(image, contrast: 1.5));
        break;
      case FilterType.warmth:
        image = img.adjustColor(image, temperature: 0.25, tint: 0.1);
        break;
      case FilterType.cool:
        image = img.adjustColor(image, temperature: -0.2, tint: -0.1);
        break;
      case FilterType.vintage:
        image = img.adjustColor(image, saturation: 0.7, contrast: 1.1);
        image = img.adjustColor(image, temperature: 0.3);
        break;
      default:
        break;
    }
    
    final dir = await getTemporaryDirectory();
    final newPath = '${dir.path}/filtered_${DateTime.now().millisecondsSinceEpoch}.jpg';
    await File(newPath).writeAsBytes(img.encodeJpg(image, quality: 95));
    return File(newPath);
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
  }

  Future<void> _toggleRecording() async {
    if (_controller == null) return;
    _hapticFeedback();
    if (_isRecording) {
      try {
        final file = await _controller!.stopVideoRecording();
        // GallerySaver শুধু ছবি নয়, ভিডিওও সেভ করে
        await GallerySaver.saveVideo(file.path);
        setState(() => _capturedPhotos.insert(0, file.path));
      } catch (e) {
        debugPrint('Video stop error: $e');
      }
    } else {
      try {
        await _controller!.startVideoRecording();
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
              Container(width: 40, height: 4, decoration: BoxDecoration(color: Colors.white30, borderRadius: BorderRadius.circular(2))),
              const SizedBox(height: 20),
              const Text('Settings', style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w600)),
              const SizedBox(height: 20),
              _SettingsTile(
                title: 'Grid Lines',
                subtitle: 'Rule of thirds grid',
                value: _showGrid,
                onChanged: (v) => setState(() => _showGrid = v),
              ),
              _SettingsTile(
                title: 'HDR',
                subtitle: 'High dynamic range',
                value: true,
                onChanged: (v) {},
              ),
              _SettingsTile(
                title: 'Live Photo',
                subtitle: 'Capture motion before/after',
                value: false,
                onChanged: (v) {},
              ),
              _SettingsTile(
                title: 'ProRAW',
                subtitle: 'Raw format capture',
                value: false,
                onChanged: (v) {},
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
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_controller == null || !_controller!.value.isInitialized) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2)),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // Camera Preview
          Positioned.fill(
            child: GestureDetector(
              onScaleUpdate: _onZoomUpdate,
              onTapDown: _onTapToFocus,
              child: CameraPreview(_controller!),
            ),
          ),
          
          // Grid overlay
          if (_showGrid) _buildGrid(),
          
          // Top Bar
          _buildTopBar(),
          
          // Mode Selector
          _buildModeSelector(),
          
          // Bottom Controls
          _buildBottomControls(),
          
          // Filter Indicator
          if (_filter != FilterType.none) _buildFilterIndicator(),
          
          // Zoom Indicator
          if (_zoomLevel > 1.0) _buildZoomIndicator(),
        ],
      ),
    );
  }

  Widget _buildGrid() {
    return CustomPaint(
      painter: _GridPainter(),
      size: Size.infinite,
    );
  }

  Widget _buildTopBar() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            // Flash
            _IconButton(
              icon: _flashIcon,
              onTap: _toggleFlash,
              active: _flashMode != FlashMode.off,
              tooltip: _flashTooltip,
            ),
            // Filter
            _IconButton(
              icon: Icons.filter_vintage,
              onTap: _showFilterSheet,
              active: _filter != FilterType.none,
            ),
            // Settings
            _IconButton(
              icon: Icons.settings_outlined,
              onTap: _showSettings,
            ),
            // Gallery shortcut
            _IconButton(
              icon: Icons.photo_library,
              onTap: () {},
            ),
          ],
        ),
      ),
    );
  }

  IconData get _flashIcon {
    switch (_flashMode) {
      case FlashMode.torch: return Icons.flash_on;
      case FlashMode.auto: return Icons.flash_auto;
      default: return Icons.flash_off;
    }
  }

  String get _flashTooltip {
    switch (_flashMode) {
      case FlashMode.torch: return 'Flash On';
      case FlashMode.auto: return 'Flash Auto';
      default: return 'Flash Off';
    }
  }

  Widget _buildModeSelector() {
    final modes = [
      (CameraMode.timeLapse, 'Time-Lapse', Icons.timer),
      (CameraMode.sloMo, 'Slo-Mo', Icons.slow_motion_video),
      (CameraMode.video, 'Video', Icons.videocam),
      (CameraMode.photo, 'Photo', Icons.camera_alt),
      (CameraMode.portrait, 'Portrait', Icons.person),
      (CameraMode.panorama, 'Pano', Icons.panorama),
    ];
    
    return Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 100),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: modes.map((m) => _ModeButton(
                label: m.$2,
                icon: m.$3,
                selected: _mode == m.$1,
                onTap: () => setState(() => _mode = m.$1),
              )).toList(),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomControls() {
    return Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 24),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              // Switch camera
              _CircleButton(
                icon: Icons.flip_camera_ios,
                onTap: _switchCamera,
              ),
              // Shutter
              _ShutterButton(
                mode: _mode,
                isRecording: _isRecording,
                onTap: _mode == CameraMode.video || _mode == CameraMode.sloMo || _mode == CameraMode.timeLapse 
                    ? _toggleRecording 
                    : _takePhoto,
                onLongPress: _mode == CameraMode.photo ? _takeBurst : null,
              ),
              // Last photo thumbnail
              _LastPhotoThumbnail(photos: _capturedPhotos),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFilterIndicator() {
    return SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: Container(
          margin: const EdgeInsets.only(top: 60),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.7),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(
            _filter.name.toUpperCase(),
            style: const TextStyle(color: Colors.yellow, fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }

  Widget _buildZoomIndicator() {
    return SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: Container(
          margin: const EdgeInsets.only(top: _filter != FilterType.none ? 100 : 60),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.7),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${_zoomLevel.toStringAsFixed(1)}x',
                style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 80,
                child: SliderTheme(
                  data: SliderThemeData(
                    trackHeight: 2,
                    activeTrackColor: Colors.yellow,
                    inactiveTrackColor: Colors.white30,
                    thumbColor: Colors.yellow,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                  ),
                  child: Slider(
                    value: _zoomLevel,
                    min: _minZoom,
                    max: _maxZoom,
                    onChanged: (v) {
                      _controller?.setZoomLevel(v);
                      setState(() => _zoomLevel = v);
                    },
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

class _IconButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  final bool active;
  final String? tooltip;
  
  const _IconButton({
    required this.icon,
    required this.onTap,
    this.active = false,
    this.tooltip,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip ?? '',
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: active ? Colors.yellow : Colors.black.withOpacity(0.5),
            shape: BoxShape.circle,
            boxShadow: active ? [
              BoxShadow(color: Colors.yellow.withOpacity(0.5), blurRadius: 8, spreadRadius: 1)
            ] : null,
          ),
          child: Icon(icon, color: active ? Colors.black : Colors.white, size: 24),
        ),
      ),
    );
  }
}

class _CircleButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  
  const _CircleButton({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          color: Colors.black.withOpacity(0.5),
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white.withOpacity(0.3)),
        ),
        child: Icon(icon, color: Colors.white, size: 26),
      ),
    );
  }
}

class _ModeButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  
  const _ModeButton({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        margin: const EdgeInsets.symmetric(horizontal: 6),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? Colors.white : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18, color: selected ? Colors.black : Colors.white),
            const SizedBox(width: 6),
            Text(label, style: TextStyle(
              color: selected ? Colors.black : Colors.white,
              fontSize: 15,
              fontWeight: FontWeight.w500,
            )),
          ],
        ),
      ),
    );
  }
}

class _ShutterButton extends StatelessWidget {
  final CameraMode mode;
  final bool isRecording;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  
  const _ShutterButton({
    required this.mode,
    required this.isRecording,
    required this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final isVideoMode = mode == CameraMode.video || mode == CameraMode.sloMo || mode == CameraMode.timeLapse;
    
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        width: isVideoMode && isRecording ? 64 : 76,
        height: isVideoMode && isRecording ? 64 : 76,
        decoration: BoxDecoration(
          shape: isVideoMode && isRecording ? BoxShape.rectangle : BoxShape.circle,
          borderRadius: isVideoMode && isRecording ? BorderRadius.circular(16) : null,
          border: Border.all(color: Colors.white, width: isVideoMode && isRecording ? 0 : 4),
          color: isVideoMode && isRecording ? Colors.red : Colors.transparent,
          boxShadow: isVideoMode && isRecording ? [
            BoxShadow(color: Colors.red.withOpacity(0.5), blurRadius: 16, spreadRadius: 2)
          ] : null,
        ),
        child: isVideoMode && isRecording
            ? null
            : Center(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  width: 56,
                  height: 56,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                  ),
                ),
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
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withOpacity(0.3)),
          color: Colors.grey[900],
        ),
        child: photos.isNotEmpty && photos.first.toLowerCase().endsWith('.jpg')
            ? ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.file(File(photos.first), fit: BoxFit.cover),
              )
            : photos.isNotEmpty
                ? const Icon(Icons.videocam, color: Colors.white54, size: 26)
                : const Icon(Icons.photo_library, color: Colors.white54, size: 26),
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
          Container(width: 40, height: 4, decoration: BoxDecoration(color: Colors.white30, borderRadius: BorderRadius.circular(2))),
          const SizedBox(height: 20),
          const Text('Filters', style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w600)),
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
          const SizedBox(height: 20),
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
            child: Icon(icon, color: selected ? Colors.yellow : accentColor, size: 30),
          ),
          const SizedBox(height: 8),
          Text(label, style: TextStyle(
            color: selected ? Colors.yellow : Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.w500,
          )),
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
      title: Text(title, style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w500)),
      subtitle: Text(subtitle, style: const TextStyle(color: Colors.white54, fontSize: 13)),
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
      ..color = Colors.white.withOpacity(0.3)
      ..strokeWidth = 1;
    
    final thirdW = size.width / 3;
    final thirdH = size.height / 3;
    
    // Vertical lines
    for (int i = 1; i < 3; i++) {
      canvas.drawLine(Offset(thirdW * i, 0), Offset(thirdW * i, size.height), paint);
    }
    // Horizontal lines
    for (int i = 1; i < 3; i++) {
      canvas.drawLine(Offset(0, thirdH * i), Offset(size.width, thirdH * i), paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ===== Enums =====

enum CameraMode { 
  timeLapse, sloMo, video, photo, portrait, panorama 
}

enum FilterType { 
  none, vivid, dramatic, noir, warmth, cool, vintage 
}
