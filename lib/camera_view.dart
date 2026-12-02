import 'dart:io' show Platform;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';

/// Opens a camera for Li-Fi: small frames for a steady frame rate, no audio.
Future<CameraController> openLiFiCamera(CameraLensDirection direction) async {
  final cameras = await availableCameras();
  if (cameras.isEmpty) throw CameraException('none', 'No camera found');
  final cam = cameras.firstWhere(
    (c) => c.lensDirection == direction,
    orElse: () => cameras.first,
  );
  final controller = CameraController(
    cam,
    ResolutionPreset.low,
    enableAudio: false,
    imageFormatGroup: Platform.isIOS ? ImageFormatGroup.bgra8888 : ImageFormatGroup.yuv420,
  );
  await controller.initialize();
  try {
    await controller.setFlashMode(FlashMode.off);
  } catch (_) {} // front cameras usually have no flash
  return controller;
}

/// Average brightness (0-255) of the centre 30% of the frame — aim the light at the box.
double frameBrightness(CameraImage image) {
  final plane = image.planes[0];
  final bytes = plane.bytes;
  final w = image.width, h = image.height;
  final stride = plane.bytesPerRow;
  final bgra = image.format.group == ImageFormatGroup.bgra8888;
  final px = bgra ? 4 : (plane.bytesPerPixel ?? 1);

  final x0 = (w * 0.35).floor(), x1 = (w * 0.65).ceil();
  final y0 = (h * 0.35).floor(), y1 = (h * 0.65).ceil();
  const step = 3;
  var sum = 0.0;
  var n = 0;
  for (var y = y0; y < y1; y += step) {
    final row = y * stride;
    for (var x = x0; x < x1; x += step) {
      final i = row + x * px;
      if (bgra) {
        if (i + 2 >= bytes.length) continue;
        sum += 0.114 * bytes[i] + 0.587 * bytes[i + 1] + 0.299 * bytes[i + 2];
      } else {
        if (i >= bytes.length) continue;
        sum += bytes[i]; // Y (luma) plane
      }
      n++;
    }
  }
  return n == 0 ? 0 : sum / n;
}

/// Camera preview with a green box showing the area that is measured.
class AimedCameraPreview extends StatelessWidget {
  const AimedCameraPreview({super.key, required this.controller});

  final CameraController controller;

  @override
  Widget build(BuildContext context) {
    final size = controller.value.previewSize;
    return Stack(
      fit: StackFit.expand,
      children: [
        FittedBox(
          fit: BoxFit.cover,
          clipBehavior: Clip.hardEdge,
          child: SizedBox(
            width: size?.height ?? 300,
            height: size?.width ?? 400,
            child: CameraPreview(controller),
          ),
        ),
        Center(
          child: FractionallySizedBox(
            widthFactor: 0.3,
            heightFactor: 0.3,
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(color: Colors.greenAccent, width: 2),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
