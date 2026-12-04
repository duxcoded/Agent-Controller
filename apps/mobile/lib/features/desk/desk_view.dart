// Zoom and pan of the remote desktop picture (docs/remote-desktop/14: pinch to zoom, direct touch).
// Screen position = unzoomed position * zoom + pan. The unzoomed picture is the display fitted into
// the box (letterboxed). All touch mapping goes through here, so a touch lands on the PC exactly
// where it is drawn, whatever the zoom.
import 'dart:ui';

class DeskView {
  double zoom = 1;
  Offset pan = Offset.zero;
  static const maxZoom = 5.0;

  bool get zoomed => zoom > 1.0001;

  /// Where the picture is drawn, given its fitted, unzoomed rectangle.
  Rect shown(Rect base) => Rect.fromLTWH(base.left * zoom + pan.dx, base.top * zoom + pan.dy, base.width * zoom, base.height * zoom);

  /// Pinch: [newZoom] around [focal] (screen), keeping the point under the fingers in place.
  void zoomAt(double newZoom, Offset focal, Rect base, Size box) {
    final p = (focal - pan) / zoom;
    zoom = newZoom.clamp(1.0, maxZoom);
    pan = focal - p * zoom;
    clamp(base, box);
  }

  void panBy(Offset delta, Rect base, Size box) {
    pan += delta;
    clamp(base, box);
  }

  /// Zoomed: the picture covers the box on each axis where it is larger, and stays centred where it
  /// is smaller. At zoom 1: back to the plain fitted picture.
  void clamp(Rect base, Size box) {
    if (!zoomed) {
      zoom = 1;
      pan = Offset.zero;
      return;
    }
    final s = shown(base);
    double fix(double start, double end, double size) {
      final len = end - start;
      if (len <= size) return (size - len) / 2 - start;
      if (start > 0) return -start;
      if (end < size) return size - end;
      return 0;
    }
    pan += Offset(fix(s.left, s.right, box.width), fix(s.top, s.bottom, box.height));
  }

  /// A screen point as 0..1 across the PC display; null outside the picture.
  Offset? toDisplay(Offset screen, Rect base) {
    final s = shown(base);
    if (s.width <= 0 || s.height <= 0 || !s.contains(screen)) return null;
    return Offset(((screen.dx - s.left) / s.width).clamp(0.0, 1.0), ((screen.dy - s.top) / s.height).clamp(0.0, 1.0));
  }

  /// A display position (0..1) on the screen.
  Offset toScreen(double x, double y, Rect base) {
    final s = shown(base);
    return Offset(s.left + x * s.width, s.top + y * s.height);
  }

  /// Zoomed: pans so the pointer stays at least [margin] inside the box.
  void keepVisible(double x, double y, Rect base, Size box, {double margin = 48}) {
    if (!zoomed) return;
    final p = toScreen(x, y, base);
    var d = Offset.zero;
    if (p.dx < margin) d = Offset(margin - p.dx, d.dy);
    if (p.dx > box.width - margin) d = Offset(box.width - margin - p.dx, d.dy);
    if (p.dy < margin) d = Offset(d.dx, margin - p.dy);
    if (p.dy > box.height - margin) d = Offset(d.dx, box.height - margin - p.dy);
    if (d != Offset.zero) panBy(d, base, box);
  }

  void reset() {
    zoom = 1;
    pan = Offset.zero;
  }

  /// With the phone's keyboard up ([inset] px at the bottom, [bar] px of toolbar above it): how far
  /// to lift the picture so the point at [pointerY] (where the tap put the caret) stays visible, plus
  /// [below] px for the line being typed. Never lower than [current] while the keyboard stays up, so
  /// the picture does not jump back while typing; 0 once the keyboard is gone.
  static double keyboardLift({required double pointerY, required double boxHeight, required double inset,
      double bar = 0, double below = 48, double current = 0}) {
    if (inset <= 0) return 0;
    final visibleBottom = boxHeight - inset - bar;
    final need = (pointerY + below - visibleBottom).clamp(0.0, inset + bar);
    return need > current ? need : current;
  }
}
